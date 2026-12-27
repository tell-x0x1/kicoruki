/*
 * kicoruki-tpm: use one TPM object in an approved boot.
 *
 * Finds the slip that matches this boot, has the TPM verify it, then uses OBJECT.
 *
 *   kicoruki-tpm code APPROVALDIR SLIPS OBJECT STEP [STEP...]
 *       OBJECT is an HMAC-SHA1 key. Prints "<step> <6-digit code>" per STEP (TOTP).
 *   kicoruki-tpm check APPROVALDIR SLIPS
 *       No object. The exit status says whether this boot is approved.
 *   kicoruki-tpm mix APPROVALDIR SLIPS OBJECT
 *       OBJECT is a sealed secret. Reads one line from standard input and prints
 *       HMAC-SHA256(secret, line) as 64 hex digits.
 *
 *   APPROVALDIR  key.pub, key.priv, nv-index (approval key and counter)
 *   SLIPS        lines "<generation> <policy hex> <tag hex> ..."
 *   OBJECT       path without ending; OBJECT.pub and OBJECT.priv are read
 *
 * Exit status: 0 done
 *              2 no slip matches this boot: not approved
 *              3 the TPM does not load the keys or the object
 *              4 the counter cannot be read
 *              5 no usable line in SLIPS
 *              6 the TPM kept refusing the session
 *              1 anything else
 *
 * Sessions are not encrypted: the "mix" secret crosses the TPM bus in the clear.
 * A policy session fails if any PCR is extended meanwhile (the kernel extends PCR 10
 * when it loads a module); such a use is retried. On success, timings go to stderr.
 *
 * Build: gcc -O2 -Wall -Wextra -o kicoruki-tpm kicoruki-tpm.c \
 *            -ltss2-esys -ltss2-tctildr -ltss2-mu
 */
#include <errno.h>
#include <inttypes.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#include <tss2/tss2_esys.h>
#include <tss2/tss2_mu.h>
#include <tss2/tss2_tctildr.h>

#define MAX_APPROVALS 64
#define MAX_TRIES 8
#define MAX_TEXT 1024                 /* longest line accepted by "mix" */

static const int PCR_LIST[] = { 0, 2, 4, 5, 7, 9, 11, 12, 13, 14 };

struct approval {
    uint64_t gen;
    uint8_t policy[32];
    uint8_t tag[32];
};

static ESYS_CONTEXT *esys;
static TSS2_TCTI_CONTEXT *tcti;

/* ------------------------------------------------------------------ SHA-256 (FIPS 180-4)
 * To pick the slip and for "mix". The checks that count are done by the TPM. */
struct sha256 {
    uint32_t h[8];
    uint8_t block[64];
    size_t fill;
    uint64_t total;
};

static const uint32_t SHA_K[64] = {
    0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
    0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
    0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
    0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
    0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
    0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
    0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
    0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2
};

static uint32_t rotr(uint32_t x, int n) { return x >> n | x << (32 - n); }

static void sha256_block(struct sha256 *c, const uint8_t *p)
{
    uint32_t w[64], v[8];

    for (int i = 0; i < 16; i++)
        w[i] = (uint32_t)p[4 * i] << 24 | (uint32_t)p[4 * i + 1] << 16 | (uint32_t)p[4 * i + 2] << 8 | p[4 * i + 3];
    for (int i = 16; i < 64; i++) {
        uint32_t s0 = rotr(w[i - 15], 7) ^ rotr(w[i - 15], 18) ^ (w[i - 15] >> 3);
        uint32_t s1 = rotr(w[i - 2], 17) ^ rotr(w[i - 2], 19) ^ (w[i - 2] >> 10);
        w[i] = w[i - 16] + s0 + w[i - 7] + s1;
    }
    memcpy(v, c->h, sizeof(v));
    for (int i = 0; i < 64; i++) {
        uint32_t s1 = rotr(v[4], 6) ^ rotr(v[4], 11) ^ rotr(v[4], 25);
        uint32_t ch = (v[4] & v[5]) ^ (~v[4] & v[6]);
        uint32_t t1 = v[7] + s1 + ch + SHA_K[i] + w[i];
        uint32_t s0 = rotr(v[0], 2) ^ rotr(v[0], 13) ^ rotr(v[0], 22);
        uint32_t maj = (v[0] & v[1]) ^ (v[0] & v[2]) ^ (v[1] & v[2]);
        uint32_t t2 = s0 + maj;
        v[7] = v[6]; v[6] = v[5]; v[5] = v[4]; v[4] = v[3] + t1;
        v[3] = v[2]; v[2] = v[1]; v[1] = v[0]; v[0] = t1 + t2;
    }
    for (int i = 0; i < 8; i++)
        c->h[i] += v[i];
}

static void sha256_init(struct sha256 *c)
{
    static const uint32_t iv[8] = { 0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a,
                                    0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19 };
    memcpy(c->h, iv, sizeof(iv));
    c->fill = 0;
    c->total = 0;
}

static void sha256_add(struct sha256 *c, const void *data, size_t len)
{
    const uint8_t *p = data;

    c->total += len;
    while (len) {
        size_t take = 64 - c->fill;
        if (take > len)
            take = len;
        memcpy(c->block + c->fill, p, take);
        c->fill += take;
        p += take;
        len -= take;
        if (c->fill == 64) {
            sha256_block(c, c->block);
            c->fill = 0;
        }
    }
}

static void sha256_end(struct sha256 *c, uint8_t out[32])
{
    uint64_t bits = c->total * 8;
    uint8_t pad[72] = { 0x80 };
    size_t padlen = (c->fill < 56 ? 56 : 120) - c->fill;

    for (int i = 0; i < 8; i++)
        pad[padlen + i] = (uint8_t)(bits >> (56 - 8 * i));
    sha256_add(c, pad, padlen + 8);
    for (int i = 0; i < 8; i++) {
        out[4 * i] = (uint8_t)(c->h[i] >> 24);
        out[4 * i + 1] = (uint8_t)(c->h[i] >> 16);
        out[4 * i + 2] = (uint8_t)(c->h[i] >> 8);
        out[4 * i + 3] = (uint8_t)c->h[i];
    }
}

static long now_ms(void)
{
    struct timespec t;

    clock_gettime(CLOCK_MONOTONIC, &t);
    return (long)(t.tv_sec * 1000 + t.tv_nsec / 1000000);
}

static void finish(int code)
{
    if (esys)
        Esys_Finalize(&esys);
    if (tcti)
        Tss2_TctiLdr_Finalize(&tcti);
    exit(code);
}

static void fail(int code, const char *what, TSS2_RC rc)
{
    if (rc)
        fprintf(stderr, "kicoruki-tpm: %s (TPM response 0x%x)\n", what, (unsigned)rc);
    else
        fprintf(stderr, "kicoruki-tpm: %s\n", what);
    finish(code);
}

/* read a small file; returns the length or -1 */
static long slurp(const char *dir, const char *name, uint8_t *buf, size_t max)
{
    char path[512];
    FILE *f;
    size_t n;

    if (dir)
        snprintf(path, sizeof(path), "%s/%s", dir, name);
    else
        snprintf(path, sizeof(path), "%s", name);
    f = fopen(path, "rb");
    if (!f)
        return -1;
    n = fread(buf, 1, max, f);
    if (ferror(f) || !feof(f)) {      /* error, or the file is larger than max */
        fclose(f);
        return -1;
    }
    fclose(f);
    return (long)n;
}

static int hexval(char c)
{
    if (c >= '0' && c <= '9') return c - '0';
    if (c >= 'a' && c <= 'f') return c - 'a' + 10;
    return -1;
}

/* exactly 2*n lowercase hex digits, then end, space or newline */
static int unhex(const char *s, uint8_t *out, size_t n)
{
    for (size_t i = 0; i < n; i++) {
        int a = hexval(s[2 * i]);
        int b = a < 0 ? -1 : hexval(s[2 * i + 1]);
        if (a < 0 || b < 0)
            return -1;
        out[i] = (uint8_t)(a << 4 | b);
    }
    return 0;
}

/* lines "<gen> <64 hex> <72 hex>[ anything]"; everything else is ignored */
static int read_approvals(const char *path, struct approval *list, int max)
{
    FILE *f = fopen(path, "r");
    char line[512];
    int n = 0;

    if (!f)
        return 0;
    while (n < max && fgets(line, sizeof(line), f)) {
        char *p = line;
        uint64_t gen = 0;
        int digits = 0;
        uint8_t tag[36];

        if (!strchr(line, '\n') && !feof(f)) {     /* overlong line: skip the rest of it */
            int c;
            while ((c = fgetc(f)) != EOF && c != '\n')
                ;
            continue;
        }
        while (*p >= '0' && *p <= '9' && digits < 18) {
            gen = gen * 10 + (uint64_t)(*p - '0');
            p++;
            digits++;
        }
        if (digits == 0 || *p != ' ')
            continue;
        p++;
        if (strlen(p) < 64 + 1 + 72 || unhex(p, list[n].policy, 32) || p[64] != ' ')
            continue;
        p += 65;
        if (unhex(p, tag, 36) || (p[72] != ' ' && p[72] != '\n' && p[72] != '\0'))
            continue;
        /* TPMT_SIGNATURE: sigAlg HMAC (0005), hash SHA-256 (000b), 32 bytes */
        if (tag[0] != 0x00 || tag[1] != 0x05 || tag[2] != 0x00 || tag[3] != 0x0b)
            continue;
        memcpy(list[n].tag, tag + 4, 32);
        list[n].gen = gen;
        n++;
    }
    fclose(f);
    return n;
}

/* load OBJECT.pub and OBJECT.priv under the storage parent */
static ESYS_TR load_object(ESYS_TR parent, const char *object)
{
    char path[512];
    uint8_t buf[2048];
    long len;
    size_t off;
    TPM2B_PUBLIC inpub;
    TPM2B_PRIVATE inpriv;
    ESYS_TR handle = ESYS_TR_NONE;
    TSS2_RC rc;

    memset(&inpub, 0, sizeof(inpub));
    memset(&inpriv, 0, sizeof(inpriv));
    snprintf(path, sizeof(path), "%s.pub", object);
    len = slurp(NULL, path, buf, sizeof(buf));
    off = 0;
    if (len <= 0 || Tss2_MU_TPM2B_PUBLIC_Unmarshal(buf, (size_t)len, &off, &inpub)) {
        fprintf(stderr, "kicoruki-tpm: cannot read %s\n", path);
        finish(3);
    }
    snprintf(path, sizeof(path), "%s.priv", object);
    len = slurp(NULL, path, buf, sizeof(buf));
    off = 0;
    if (len <= 0 || Tss2_MU_TPM2B_PRIVATE_Unmarshal(buf, (size_t)len, &off, &inpriv)) {
        fprintf(stderr, "kicoruki-tpm: cannot read %s\n", path);
        finish(3);
    }
    rc = Esys_Load(esys, parent, ESYS_TR_PASSWORD, ESYS_TR_NONE, ESYS_TR_NONE, &inpriv, &inpub, &handle);
    if (rc) {
        fprintf(stderr, "kicoruki-tpm: the TPM does not load %s (TPM response 0x%x)\n", object, (unsigned)rc);
        finish(3);
    }
    return handle;
}

/* the storage parent, as "tpm2_createprimary -C o -G ecc256:aes128cfb -a
 * restricted|decrypt|fixedtpm|fixedparent|sensitivedataorigin|userwithauth|noda" makes it */
static ESYS_TR create_parent(void)
{
    TPM2B_SENSITIVE_CREATE sens;
    TPM2B_PUBLIC pub;
    TPM2B_DATA outside;
    TPML_PCR_SELECTION nopcr;
    ESYS_TR handle = ESYS_TR_NONE;
    TSS2_RC rc;

    memset(&sens, 0, sizeof(sens));
    memset(&pub, 0, sizeof(pub));
    memset(&outside, 0, sizeof(outside));
    memset(&nopcr, 0, sizeof(nopcr));
    pub.publicArea.type = TPM2_ALG_ECC;
    pub.publicArea.nameAlg = TPM2_ALG_SHA256;
    pub.publicArea.objectAttributes = TPMA_OBJECT_RESTRICTED | TPMA_OBJECT_DECRYPT | TPMA_OBJECT_FIXEDTPM |
                                      TPMA_OBJECT_FIXEDPARENT | TPMA_OBJECT_SENSITIVEDATAORIGIN |
                                      TPMA_OBJECT_USERWITHAUTH | TPMA_OBJECT_NODA;
    pub.publicArea.parameters.eccDetail.symmetric.algorithm = TPM2_ALG_AES;
    pub.publicArea.parameters.eccDetail.symmetric.keyBits.aes = 128;
    pub.publicArea.parameters.eccDetail.symmetric.mode.aes = TPM2_ALG_CFB;
    pub.publicArea.parameters.eccDetail.scheme.scheme = TPM2_ALG_NULL;
    pub.publicArea.parameters.eccDetail.curveID = TPM2_ECC_NIST_P256;
    pub.publicArea.parameters.eccDetail.kdf.scheme = TPM2_ALG_NULL;
    rc = Esys_CreatePrimary(esys, ESYS_TR_RH_OWNER, ESYS_TR_PASSWORD, ESYS_TR_NONE, ESYS_TR_NONE,
                            &sens, &pub, &outside, &nopcr, &handle, NULL, NULL, NULL, NULL);
    if (rc)
        fail(3, "the TPM does not create the storage parent", rc);
    return handle;
}

static void be64(uint64_t v, uint8_t *out)
{
    for (int i = 7; i >= 0; i--) {
        out[i] = (uint8_t)(v & 0xff);
        v >>= 8;
    }
}

#define NPCR (sizeof(PCR_LIST) / sizeof(PCR_LIST[0]))

static void pcr_selection(TPML_PCR_SELECTION *sel)
{
    memset(sel, 0, sizeof(*sel));
    sel->count = 1;
    sel->pcrSelections[0].hash = TPM2_ALG_SHA256;
    sel->pcrSelections[0].sizeofSelect = 3;
    for (size_t i = 0; i < NPCR; i++)
        sel->pcrSelections[0].pcrSelect[PCR_LIST[i] / 8] |= (BYTE)(1 << (PCR_LIST[i] % 8));
}

/* current values of the PCRs in PCR_LIST, in order (the TPM returns at most 8 per call).
 * Returns 0 or -1. */
static int read_pcrs(uint8_t values[][32])
{
    TPML_PCR_SELECTION want;
    int left = (int)NPCR;

    pcr_selection(&want);
    while (left > 0) {
        TPML_PCR_SELECTION *got = NULL;
        TPML_DIGEST *vals = NULL;
        uint32_t k = 0;
        TSS2_RC rc;

        rc = Esys_PCR_Read(esys, ESYS_TR_NONE, ESYS_TR_NONE, ESYS_TR_NONE, &want, NULL, &got, &vals);
        if (rc || got->count != 1 || got->pcrSelections[0].hash != TPM2_ALG_SHA256 || vals->count == 0) {
            Esys_Free(got);
            Esys_Free(vals);
            return -1;
        }
        for (size_t i = 0; i < NPCR && k < vals->count; i++) {
            int p = PCR_LIST[i];
            BYTE bit = (BYTE)(1 << (p % 8));

            if (p / 8 >= got->pcrSelections[0].sizeofSelect || !(got->pcrSelections[0].pcrSelect[p / 8] & bit))
                continue;
            if (!(want.pcrSelections[0].pcrSelect[p / 8] & bit) || vals->digests[k].size != 32) {
                Esys_Free(got);
                Esys_Free(vals);
                return -1;
            }
            memcpy(values[i], vals->digests[k].buffer, 32);
            k++;
            want.pcrSelections[0].pcrSelect[p / 8] &= (BYTE)~bit;
            left--;
        }
        Esys_Free(got);
        Esys_Free(vals);
        if (k == 0)
            return -1;
    }
    return 0;
}

/* policy digest after PolicyPCR (PCR_LIST, these values) and PolicyNV (counter <= gen),
 * computed here. Same as policy_digest() in kicoruki-approve. Only selects the slip. */
static void soft_policy(uint8_t values[][32], uint64_t gen, const TPM2B_NAME *nvname, uint8_t out[32])
{
    static const uint8_t cc_pcr[4] = { 0x00, 0x00, 0x01, 0x7f }, cc_nv[4] = { 0x00, 0x00, 0x01, 0x49 };
    static const uint8_t nv_args[4] = { 0x00, 0x00, 0x00, 0x09 };   /* offset 0, operation "unsigned <=" */
    uint8_t selhead[7] = { 0, 0, 0, 1, 0x00, 0x0b, 3 }, sel[3] = { 0, 0, 0 };
    uint8_t pcrdig[32], args[32], d[32], g[8];
    struct sha256 c;

    for (size_t i = 0; i < NPCR; i++)
        sel[PCR_LIST[i] / 8] |= (uint8_t)(1 << (PCR_LIST[i] % 8));
    sha256_init(&c);
    for (size_t i = 0; i < NPCR; i++)
        sha256_add(&c, values[i], 32);
    sha256_end(&c, pcrdig);

    memset(d, 0, sizeof(d));
    sha256_init(&c);
    sha256_add(&c, d, 32);
    sha256_add(&c, cc_pcr, 4);
    sha256_add(&c, selhead, 7);
    sha256_add(&c, sel, 3);
    sha256_add(&c, pcrdig, 32);
    sha256_end(&c, d);

    be64(gen, g);
    sha256_init(&c);
    sha256_add(&c, g, 8);
    sha256_add(&c, nv_args, 4);
    sha256_end(&c, args);

    sha256_init(&c);
    sha256_add(&c, d, 32);
    sha256_add(&c, cc_nv, 4);
    sha256_add(&c, args, 32);
    sha256_add(&c, nvname->name, nvname->size);
    sha256_end(&c, out);
}

/* policy session with the PCRs and "counter <= gen" checked. Returns 0 and the session,
 * 1 if the counter check fails; exits on other errors. */
static int open_session(ESYS_TR nv, uint64_t gen, ESYS_TR *session)
{
    TPMT_SYM_DEF sym = { .algorithm = TPM2_ALG_NULL };
    TPML_PCR_SELECTION sel;
    TPM2B_DIGEST nodigest = { .size = 0 };
    TPM2B_OPERAND operand = { .size = 8 };
    TSS2_RC rc;

    pcr_selection(&sel);
    be64(gen, operand.buffer);

    rc = Esys_StartAuthSession(esys, ESYS_TR_NONE, ESYS_TR_NONE, ESYS_TR_NONE, ESYS_TR_NONE, ESYS_TR_NONE,
                               NULL, TPM2_SE_POLICY, &sym, TPM2_ALG_SHA256, session);
    if (rc)
        fail(1, "the TPM does not start a session", rc);
    rc = Esys_PolicyPCR(esys, *session, ESYS_TR_NONE, ESYS_TR_NONE, ESYS_TR_NONE, &nodigest, &sel);
    if (rc)
        fail(1, "PolicyPCR failed", rc);
    rc = Esys_PolicyNV(esys, nv, nv, *session, ESYS_TR_PASSWORD, ESYS_TR_NONE, ESYS_TR_NONE,
                       &operand, 0, TPM2_EO_UNSIGNED_LE);
    if (rc) {                                  /* the counter has passed this generation */
        Esys_FlushContext(esys, *session);
        *session = ESYS_TR_NONE;
        return 1;
    }
    return 0;
}

/* HMAC-SHA256 (RFC 2104); key at most one block */
static void hmac_sha256(const uint8_t *key, size_t keylen, const uint8_t *msg, size_t msglen, uint8_t out[32])
{
    struct sha256 c;
    uint8_t pad[64], inner[32];

    memset(pad, 0x36, sizeof(pad));
    for (size_t i = 0; i < keylen && i < sizeof(pad); i++)
        pad[i] ^= key[i];
    sha256_init(&c);
    sha256_add(&c, pad, sizeof(pad));
    sha256_add(&c, msg, msglen);
    sha256_end(&c, inner);
    memset(pad, 0x5c, sizeof(pad));
    for (size_t i = 0; i < keylen && i < sizeof(pad); i++)
        pad[i] ^= key[i];
    sha256_init(&c);
    sha256_add(&c, pad, sizeof(pad));
    sha256_add(&c, inner, sizeof(inner));
    sha256_end(&c, out);
    explicit_bzero(pad, sizeof(pad));
    explicit_bzero(inner, sizeof(inner));
    explicit_bzero(&c, sizeof(c));
}

/* one line from standard input without its line end. Returns the length, or 0 if it is
 * empty, too long or contains a zero byte. */
static size_t read_text(uint8_t *text, size_t max)
{
    size_t len = fread(text, 1, max, stdin);

    if (ferror(stdin) || len == max)           /* max includes one byte of headroom */
        return 0;
    while (len > 0 && (text[len - 1] == '\n' || text[len - 1] == '\r'))
        len--;
    if (memchr(text, 0, len))
        return 0;
    return len;
}

static void usage(void)
{
    fprintf(stderr, "usage: kicoruki-tpm check APPROVALDIR SLIPS\n"
                    "       kicoruki-tpm code  APPROVALDIR SLIPS OBJECT STEP [STEP...]\n"
                    "       kicoruki-tpm mix   APPROVALDIR SLIPS OBJECT   (text on standard input)\n");
    exit(1);
}

int main(int argc, char **argv)
{
    const char *conf, *object = NULL, *tcti_conf;
    static uint8_t text[MAX_TEXT + 1];         /* "mix": what the caller's user typed */
    size_t textlen = 0;
    char keypath[512];
    int mix = 0, check = 0;
    struct approval list[MAX_APPROVALS];
    int n, found = 0;
    uint8_t buf[64];
    long len;
    char *end;
    unsigned long nvnum;
    uint64_t counter = 0, gens[MAX_APPROVALS];
    int ngens = 0;
    ESYS_TR parent, key, obj = ESYS_TR_NONE, nv = ESYS_TR_NONE, session = ESYS_TR_NONE;
    TPM2B_NAME *keyname = NULL, *nvname = NULL;
    uint8_t values[NPCR][32];
    long t0, t1, t2;
    TPM2B_MAX_NV_BUFFER *nvdata = NULL;
    TPM2B_DIGEST approved = { .size = 0 };
    TPMT_TK_VERIFIED *ticket = NULL;
    TPM2B_NONCE noref = { .size = 0 };
    uint64_t gen = 0;
    TSS2_RC rc;

    if (argc == 4 && !strcmp(argv[1], "check"))
        check = 1;
    else if (argc == 5 && !strcmp(argv[1], "mix"))
        mix = 1;
    else if (argc < 6 || strcmp(argv[1], "code"))
        usage();
    conf = argv[2];
    if (!check)
        object = argv[4];
    /* check the input before touching the TPM */
    for (int a = 5; a < argc; a++) {
        errno = 0;
        (void)strtoull(argv[a], &end, 10);
        if (errno || *end || end == argv[a] || argv[a][0] == '-')
            fail(1, "STEP is not a number", 0);
    }
    if (mix) {
        textlen = read_text(text, sizeof(text));
        if (textlen == 0)
            fail(1, "no text on standard input (or it is longer than 1024 bytes)", 0);
    }

    n = read_approvals(argv[3], list, MAX_APPROVALS);
    if (n == 0)
        fail(5, "no usable slip in the slips file", 0);

    len = slurp(conf, "nv-index", buf, sizeof(buf) - 1);
    if (len <= 0)
        fail(1, "cannot read nv-index", 0);
    buf[len] = 0;
    errno = 0;
    nvnum = strtoul((char *)buf, &end, 16);
    if (errno || end == (char *)buf || (nvnum >> 24) != 0x01)
        fail(1, "nv-index is not an NV index", 0);

    tcti_conf = getenv("TPM2TOOLS_TCTI");
    if (!tcti_conf || !*tcti_conf)
        tcti_conf = "device:/dev/tpmrm0";
    rc = Tss2_TctiLdr_Initialize(tcti_conf, &tcti);
    if (rc)
        fail(1, "cannot reach the TPM", rc);
    rc = Esys_Initialize(&esys, tcti, NULL);
    if (rc)
        fail(1, "cannot initialize the TPM library", rc);

    /* Keep few objects loaded: through /dev/tpmrm0 the kernel saves and reloads every
     * loaded object and session around each command. */
    t0 = now_ms();
    rc = Esys_TR_FromTPMPublic(esys, (TPM2_HANDLE)nvnum, ESYS_TR_NONE, ESYS_TR_NONE, ESYS_TR_NONE, &nv);
    if (rc)
        fail(4, "the TPM counter does not exist", rc);
    rc = Esys_NV_Read(esys, nv, nv, ESYS_TR_PASSWORD, ESYS_TR_NONE, ESYS_TR_NONE, 8, 0, &nvdata);
    if (rc || nvdata->size != 8)
        fail(4, "cannot read the TPM counter", rc);
    for (int i = 0; i < 8; i++)
        counter = counter << 8 | nvdata->buffer[i];
    Esys_Free(nvdata);

    /* generations that are not revoked, lowest first, each once */
    for (int i = 0; i < n; i++) {
        int j, dup = 0;
        if (list[i].gen < counter)
            continue;
        for (j = 0; j < ngens; j++)
            if (gens[j] == list[i].gen)
                dup = 1;
        if (dup)
            continue;
        for (j = ngens; j > 0 && gens[j - 1] > list[i].gen; j--)
            gens[j] = gens[j - 1];
        gens[j] = list[i].gen;
        ngens++;
    }
    if (ngens == 0)
        fail(2, "every slip is revoked", 0);

    /* 1. Pick the slip: compute the policy digest from the PCR values. If no slip fits,
     *    ask the TPM for the digest (slower), in case the computation here is wrong. */
    rc = Esys_TR_GetName(esys, nv, &nvname);
    if (!rc && nvname->size == 34 && read_pcrs(values) == 0) {
        for (int g = 0; g < ngens && !found; g++) {
            uint8_t d[32];

            soft_policy(values, gens[g], nvname, d);
            for (int i = 0; i < n && !found; i++)
                if (list[i].gen == gens[g] && !memcmp(list[i].policy, d, 32)) {
                    memcpy(approved.buffer, d, 32);
                    gen = gens[g];
                    found = 1;
                }
        }
    }
    Esys_Free(nvname);
    for (int g = 0; g < ngens && !found; g++) {
        TPM2B_DIGEST *now = NULL;

        if (open_session(nv, gens[g], &session))
            continue;
        rc = Esys_PolicyGetDigest(esys, session, ESYS_TR_NONE, ESYS_TR_NONE, ESYS_TR_NONE, &now);
        Esys_FlushContext(esys, session);
        session = ESYS_TR_NONE;
        if (rc || now->size != 32)
            fail(1, "cannot read the policy digest", rc);
        for (int i = 0; i < n && !found; i++)
            if (list[i].gen == gens[g] && !memcmp(list[i].policy, now->buffer, 32)) {
                memcpy(approved.buffer, now->buffer, 32);
                gen = gens[g];
                found = 1;
                fprintf(stderr, "kicoruki-tpm: slip found by asking the TPM for the digest (slow path)\n");
            }
        Esys_Free(now);
    }
    if (!found)
        fail(2, "this kernel, initramfs or firmware state is not approved", 0);
    approved.size = 32;
    t1 = now_ms();

    /* 2. The TPM verifies the slip's tag with the approval key and issues a ticket.
     *    The tag is over SHA-256(policy digest), as tpm2_sign made it. */
    parent = create_parent();
    snprintf(keypath, sizeof(keypath), "%s/key", conf);
    key = load_object(parent, keypath);
    rc = Esys_TR_GetName(esys, key, &keyname);
    if (rc)
        fail(3, "cannot get the name of the approval key", rc);
    found = 0;
    for (int i = 0; i < n && !found; i++) {
        TPM2B_DIGEST hash = { .size = 32 };
        TPMT_SIGNATURE sig;
        struct sha256 c;

        if (list[i].gen != gen || memcmp(list[i].policy, approved.buffer, 32))
            continue;
        sha256_init(&c);
        sha256_add(&c, approved.buffer, 32);
        sha256_end(&c, hash.buffer);
        memset(&sig, 0, sizeof(sig));
        sig.sigAlg = TPM2_ALG_HMAC;
        sig.signature.hmac.hashAlg = TPM2_ALG_SHA256;
        memcpy(sig.signature.hmac.digest.sha256, list[i].tag, 32);
        rc = Esys_VerifySignature(esys, key, ESYS_TR_NONE, ESYS_TR_NONE, ESYS_TR_NONE, &hash, &sig, &ticket);
        if (rc) {                              /* bad tag: try the next line */
            ticket = NULL;
            continue;
        }
        found = 1;
    }
    Esys_FlushContext(esys, key);
    if (!found)
        fail(2, "this kernel, initramfs or firmware state is not approved (no valid tag)", 0);
    if (!check)
        obj = load_object(parent, object);
    Esys_FlushContext(esys, parent);
    t2 = now_ms();

    /* 3. Per use of the object: a fresh session in which the TPM checks the PCRs, the
     *    counter and the ticket. */
    for (int a = mix ? argc - 1 : 5; !check && a < argc; a++) {
        uint64_t step = 0;
        TPM2B_MAX_BUFFER msg = { .size = 8 };
        TPM2B_DIGEST *mac = NULL;
        TPM2B_SENSITIVE_DATA *secret = NULL;
        int done = 0;

        if (!mix) {
            errno = 0;
            step = strtoull(argv[a], &end, 10);
            if (errno || *end || end == argv[a])
                fail(1, "STEP is not a number", 0);
            be64(step, msg.buffer);
        }

        for (int attempt = 0; attempt < MAX_TRIES && !done; attempt++) {
            if (open_session(nv, gen, &session))
                fail(2, "the slip was revoked meanwhile", 0);
            rc = Esys_PolicyAuthorize(esys, session, ESYS_TR_NONE, ESYS_TR_NONE, ESYS_TR_NONE,
                                      &approved, &noref, keyname, ticket);
            if (!rc && mix)
                rc = Esys_Unseal(esys, obj, session, ESYS_TR_NONE, ESYS_TR_NONE, &secret);
            else if (!rc)
                rc = Esys_HMAC(esys, obj, session, ESYS_TR_NONE, ESYS_TR_NONE, &msg, TPM2_ALG_SHA1, &mac);
            Esys_FlushContext(esys, session);
            session = ESYS_TR_NONE;
            if (!rc) {
                done = 1;
            } else {
                /* usually a PCR was extended in between: try again */
                struct timespec nap = { 0, 20 * 1000 * 1000 };
                fprintf(stderr, "kicoruki-tpm: attempt %d refused (TPM response 0x%x)\n", attempt + 1, (unsigned)rc);
                nanosleep(&nap, NULL);
            }
        }
        if (!done)
            fail(6, "the TPM kept refusing the session", rc);
        if (mix) {
            uint8_t out[32];

            if (secret->size < 16 || secret->size > 64) {
                explicit_bzero(secret, sizeof(*secret));
                fail(1, "the object is not a secret of 16 to 64 bytes", 0);
            }
            hmac_sha256(secret->buffer, secret->size, text, textlen, out);
            explicit_bzero(secret, sizeof(*secret));
            Esys_Free(secret);
            explicit_bzero(text, sizeof(text));
            for (int i = 0; i < 32; i++)
                printf("%02x", out[i]);
            printf("\n");
            explicit_bzero(out, sizeof(out));
            continue;
        }
        if (mac->size != 20) {
            Esys_Free(mac);
            fail(1, "unexpected HMAC size", 0);
        }
        {
            unsigned off = mac->buffer[19] & 0x0f;
            uint32_t bin = ((uint32_t)(mac->buffer[off] & 0x7f) << 24) | ((uint32_t)mac->buffer[off + 1] << 16) |
                           ((uint32_t)mac->buffer[off + 2] << 8) | (uint32_t)mac->buffer[off + 3];
            printf("%" PRIu64 " %06u\n", step, (unsigned)(bin % 1000000));
        }
        Esys_Free(mac);
    }

    Esys_Free(ticket);
    Esys_Free(keyname);
    if (!check)
        Esys_FlushContext(esys, obj);
    fprintf(stderr, "kicoruki-tpm: ms: find slip %ld, keys and tag %ld, use %ld\n",
            t1 - t0, t2 - t1, now_ms() - t2);
    fflush(stdout);
    finish(0);
    return 0;
}
