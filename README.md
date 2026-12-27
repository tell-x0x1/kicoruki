# kicoruki

Boot integrity for ThinkPad T480s using Kicksecure, (patched) coreboot and UKI.

The firmware in the SPI flash and the TPM (Infineon SLB 9670, TPM 2.0) are the roots of
trust. The rest is a protocol built from primitives that coreboot, EDK2, the TPM, systemd
and LUKS provide.

- `firmware/`: patches and a build script for the ROM. Runs on build machine.
- `system/`: tools for T480s itself. Needs the firmware from `firmware/`.

## Overview:

- **Boot path.** Replace shim and GRUB with systemd-boot and UKI.
- **Secure Boot with a TPM-bound db key.** Remove the default (Microsoft) keys from the
  firmware. PK and KEK no longer act as update keys: the private key of PK is discarded and
  there is no KEK, so no key can sign a change of the lists. The only db entry is the key
  that signs systemd-boot and the UKIs; it is bound to the TPM and protected by a passphrase.
- **Measured Boot.** Identify a boot by as many as ten PCRs (0, 2, 4, 5, 7, 9, 11, 12, 13,
  14). They cover the firmware and every program it starts (systemd-boot, the UKI, the setup
  menu if entered), the Secure Boot state and key lists, the partition table, and the
  command line and initramfs of the UKI.
- **PCR Prediction & Approval.** Whenever a UKI is built or updated, predict the PCR values
  its boot will produce and approve them with a second TPM-bound, passphrase-protected key.
  The approval produces a slip: it cannot be forged without the approval passphrase, is
  valid only for these PCR values and only in the initramfs, and is revoked by the next
  update. Only in a boot with a valid slip, the TPM releases a secret that is combined with
  the disk passphrase to derive the daily slot credential. It shows a TOTP code as proof
  before the passphrase is typed.
- **Firmware.** Patch coreboot and the EDK2 payload to fix security gaps. See `firmware/`.

## Non-goals

Running coreboot on this board requires bypassing Intel Boot Guard. This removes the hardware
root of trust: nothing verifies the flash content before it runs. Thus, the changes here cannot
protect against an attacker who can flash a purpose-crafted image using an external programmer.
Protecting against this requires physical measures. The design assumes they are applied.

Updating the firmware from the running system is not supported. The locked part of the flash
cannot be written by software, so every firmware update is a reflash with an external
programmer. Verified boot (vboot) with signed, writable firmware slots would allow in-system
updates, but a fully locked firmware is preferred here.

## Boot chain

<img src="docs/boot-chain.svg" alt="Boot chain" width="360">

Two independent mechanisms apply. Secure Boot decides whether a file may start. Approval
decides whether the TPM releases its keys afterwards. They use separate keys and separate
passphrases.

In the initramfs the TPM is queried before the passphrase prompt. If the PCRs match an
approved state, the TOTP code is shown and the disk secret is available. Otherwise the
reason is shown and only the recovery key opens the disk.

Even though shim and GRUB are removed from the boot path, GRUB stays installed because
Kicksecure defines its boot modes in `grub.cfg`; `kicoruki-build` reads the kernel command
lines from there and builds one UKI per kernel and boot mode.

## Flash layout

      offset     region            size       writable at runtime by
    0x000000  +----------------+
              | SI_DESC        |    4 KiB     nobody                        (1)
    0x001000  +----------------+
              | SI_GBE         |    8 KiB     see note
    0x003000  +----------------+
              | SI_ME          | 1092 KiB     nobody                        (1)
    0x114000  +----------------+
              | (unused)       |   48 KiB
    0x120000  +----------------+ ---------------- BIOS region ----------------
              | RW_MRC_CACHE   |   64 KiB     firmware (SMM) only           (3)
    0x130000  +----------------+
              | SMMSTORE       |  512 KiB     firmware (SMM) only           (3)
    0x1B0000  +================+
              | RO_LOCKED      | 14.3 MiB     nobody until reset            (2)
              |   FMAP         |
              |   COREBOOT     |              coreboot, EDK2 payload
    0x1000000 +================+

1. **Flash descriptor**, locked at build time (`CONFIG_LOCK_MANAGEMENT_ENGINE`). The
   chipset rejects host writes to the descriptor and ME regions.
2. **Protected range.** coreboot sets a protected-range register of the SPI controller to
   `RO_LOCKED` and locks the controller configuration until reset. This also applies to
   SMM. `coreboot/04` adds the option to protect a single named FMAP region. Visible in the
   boot log as `BM-LOCKDOWN`.
3. **SMM-only writes** (`CONFIG_BOOTMEDIA_SMM_BWP`). The remaining BIOS region is writable
   from SMM only.

Note on `SI_GBE` (network controller settings, no code): the descriptor grants the host
write access and no protected range covers it. Flash write enable is chip-wide and under
(3) can only be set from SMM, so direct writes from the OS are expected to fail. Not
verified on hardware.

`RW_MRC_CACHE` holds memory training data. `SMMSTORE` holds the UEFI variables: boot
entries, device switches, Secure Boot key lists. The payload writes them through coreboot's
SMM handler, which is reachable at runtime, so the variable store is assumed writable by a
compromised kernel. Changes to the Secure Boot lists are detected through PCR 7.

Firmware updates require an external programmer. Writing only `RO_LOCKED` preserves the
settings and keys.

## Measured state

A boot is identified by ten SHA-256 PCRs.

| PCR | Extended by | Content |
|---|---|---|
| 0, 2 | coreboot, EDK2 | firmware code |
| 4 | EDK2 (`edk2/02`) | EFI programs started by the firmware: systemd-boot, UKI, and the setup menu if entered |
| 5 | EDK2, systemd-boot | partition table, `loader.conf` |
| 7 | EDK2 | Secure Boot state and key lists |
| 9 | Linux EFI stub (part of the kernel) | command line and initramfs passed to the kernel |
| 11 | systemd-stub | UKI sections, boot phase |
| 12 | systemd-stub | command line overrides, credentials (expected: none) |
| 13 | systemd-stub | system extensions (expected: none) |
| 14 | shim | MOK list (unused, stays zero) |

Without `edk2/02` the payload verifies the first program but does not measure it. With it,
a boot that passed through the firmware menu, or tried another boot entry first, yields a
different PCR 4 and is not approved.

PCR 10 is excluded: the kernel extends it at runtime.

## Approval

**Approval key.** HMAC key created in the TPM, protected by the approval passphrase.

**Slip.** For each UKI, `kicoruki-approve` determines the PCR values of a boot: PCRs 0, 2,
5, 7, 12, 13, 14 are read from the running system; PCRs 4, 9, 11 are computed from
systemd-boot and the UKI file. It builds the policy "PCRs have these values and the counter
does not exceed generation G" and has the approval key authenticate the policy digest.
Policy and tag form the slip. Slips are public and stored next to the UKIs. The computation
of PCRs 9 and 11 follows systemd-stub 257 (Debian 13).

**Protected objects.** The TOTP key and the disk secret carry the policy
PolicyAuthorize(approval key): usable under any policy authenticated by that key. At boot,
`kicoruki-tpm` selects the slip matching the current PCRs, satisfies its policy in a TPM
session and has the TPM verify the tag. The TPM then computes the code or releases the
secret.

After a kernel, initramfs or firmware change, `kicoruki-build` runs both steps:

| | Signing | Approval |
|---|---|---|
| Tool | `kicoruki-sign` | `kicoruki-approve` |
| Key | RSA, TPM-bound | HMAC, TPM-bound |
| Passphrase | signing passphrase | approval passphrase |
| Result | signature on systemd-boot and each UKI | one slip per UKI: expected PCRs + maximum counter value |
| Verified by | firmware (Secure Boot) | TPM, at disk unlock |

- **Revocation.** The counter is a TPM NV index that only the approval passphrase can
  increment. It is incremented after new UKIs are installed, which invalidates all older
  slips.
- **Initramfs only.** PCR 11 includes the boot phase, and slips are issued for the
  initramfs phase only. The running system, including root, cannot use the protected
  objects.
- **No emergency shell.** `kicoruki-build` rejects a command line without `rd.shell=0` and
  `rd.emergency=halt` (or `rd.emergency=reboot`).
- **Trust in the approving boot.** The firmware PCRs are read from the running system. The
  first approval is trust on first use. On later approvals the tool reports which firmware
  PCRs differ from the previous approval before asking for the passphrase.

An unapproved boot still starts if its signatures verify. It shows the reason instead of a
code, and the daily passphrase does not open the disk.

## Secure Boot keys

    PK    one certificate, private key discarded       KEK cannot be updated
    KEK   empty                                        db cannot be updated
    db    one certificate: the signing key             systemd-boot, UKIs

**Signing key.** RSA key generated in the TPM by `kicoruki-sign`, not exportable, protected
by the signing passphrase. It signs systemd-boot, the UKIs and DKMS modules. Its
self-signed certificate is the only db entry.

**No default keys.** The ROM contains no built-in keys (`edk2/06`). An erased variable
store results in no keys and Secure Boot off. db therefore starts empty;
`kicoruki-sb-keys add-cert` appends to it and removes nothing.

**Frozen lists.** `kicoruki-sb-keys freeze` prepares the enrolment file for a PK whose
private key is discarded; KEK stays empty. Once it is installed from the UEFI Shell, no
signed update of any list can be produced. The setup menu offers only the Secure Boot
on/off switch (`edk2/05`).

The lists can still be written by a pre-OS program. `kicoruki-sb-keys` uses a UEFI Shell
for this, also for the initial enrolment. The shell starts only if signed with the signing
key or if Secure Boot is switched off. Both cases change PCR 7; the next boot is not
approved.

## Setup menu

The firmware setup menu is reduced so that nothing in it changes keys, the TPM or the clock.

| Change | Patch |
|---|---|
| Time and date page removed | `edk2/03` |
| TPM pages removed (device selection, clear, PCR bank changes) | `edk2/04` |
| Secure Boot page reduced to the on/off switch | `edk2/05` |
| VT-d option removed, VT-d always on | `coreboot/05` |
| Device switches added to the Devices page | `coreboot/08`, `coreboot/09` |

The device switches cover Ethernet, audio, microphone, speakers, cameras, fingerprint,
smartcard and SD card readers, Bluetooth and the USB ports. A switched-off device is not
visible to the OS. Exception: microphone and speakers are marked as not connected in the
audio codec, which the OS follows but can override.

All settings of the menu are stored in `SMMSTORE`. They do not share the trust level of the
firmware code: `RO_LOCKED` cannot be written at runtime, `SMMSTORE` can, by a compromised
kernel (see Flash layout). A setting that matters for security is therefore either removed
from the menu (VT-d, TPM) or measured (Secure Boot, PCR 7). The device switches are
neither; the switch table at boot shows their effect.

## Disk

The LUKS volume has two key slots:

| Slot | Slot passphrase | TPM |
|---|---|---|
| daily | HMAC-SHA256(TPM secret, typed passphrase), as 64 hex digits. The TPM releases the secret in an approved boot only. | required |
| recovery | recovery key (40 letters, kept separately), used as it is | not involved |

LUKS treats both as ordinary slot passphrases: it derives the slot key from them (Argon2)
and unwraps the volume key, which is not affected by any of this.

At the prompt, the input is first combined with the TPM secret and tried on the daily slot,
then tried unchanged on the other slots.

Neither the passphrase nor the TPM secret opens the disk alone. In an unapproved boot the
prompt states this before input. The recovery key is intended only for the boot after
a deliberate firmware modification (firmware update, Secure Boot change), until the new
state is approved.

The TOTP code is not redundant with the TPM-bound slot. It shows, before the passphrase is
typed, that the initramfs was able to use the TPM-protected objects, which the TPM allows in
an approved boot only. A modified initramfs can imitate the prompt but not the code.

## Components

![Components](docs/architecture.svg)

## First run

Outline only, not tested from scratch. Commands are in `firmware/README.md` and
`system/README.md`.

1. **ROM.** Build it with `firmware/build.sh` and write it with an external programmer. It
   starts with no Secure Boot keys and Secure Boot off.
2. **Tools.** Install Kicksecure, then run `system/install.sh`.
3. **Signing key.** `kicoruki-sign setup` creates it in the TPM. `kicoruki-sb-keys add-cert`
   puts its certificate into db through the UEFI Shell.
4. **Approval key and code.** `kicoruki-approve setup`, then `kicoruki-code setup`; scan the
   QR code with an authenticator app.
5. **Boot images.** `kicoruki-build` builds, signs, approves and installs systemd-boot and
   the UKIs. Reboot into them.
6. **Secure Boot.** `kicoruki-sb-keys freeze` prepares the enrolment file for the PK.
   Installation requires a separate UEFI Shell operation. Switch Secure Boot on in the setup
   menu, then run `kicoruki-build` again to approve the changed state.
7. **Disk.** `kicoruki-disk recovery-key` (write it down), `kicoruki-disk setup` for the
   TPM-bound passphrase, rebuild. After a few good boots, `kicoruki-disk finish` removes
   every slot except the daily and recovery slots.

## Limits

- The root of trust is the flash chip. A chip rewritten with a programmer is not detected.
- A discrete TPM can be reset by physical means with the case open; its measurements can 
  then be replayed. This releases the disk secret and the TOTP seed (both useless without 
  the disk passphrase) but not the approval or signing keys.
- TPM sessions are not encrypted. Bus probing reveals the disk secret (useless without the
  passphrase) and the codes.
- The TOTP code is checked by the user.
- Signing and approval run inside the installed system. An attacker with lasting root
  access can capture both passphrases at the next update, then sign and approve their own
  UKI. The same attacker also controls what the regular build puts into the initramfs.
- Firmware settings other than Secure Boot, such as the device switches, are not measured.
  The switch table at boot shows their effect.
- The contents of the encrypted disk are not verified.

## TPM firmware

The TPM model is Infineon SLB 9670. The firmware version may differ between units.

The signing key is an RSA key generated inside the TPM, so ROCA (CVE-2017-15361) is
relevant: RSA keys generated by firmware 7.10, 7.40, 7.60 and 7.61 of this chip are weak.
The fix is in 7.62. To check the version:

    tpm2_getcap properties-fixed | grep -A1 TPM2_PT_FIRMWARE_VERSION_1    # 0x7003e is 7.62

Two later flaws in the TPM 2.0 reference code also depend on the firmware version:
CVE-2025-2884 (out-of-bounds read in HMAC signing) and CVE-2026-6726 (forged attestations).
Both need access to the TPM device, which Debian gives to root and to the `tss` user and
group. For the latter, Lenovo names 7.67 and 7.87 as the fixed versions of this chip.
Attestations to third parties are not used here. What the out-of-bounds read can reach on
this chip is not public, so it is unclear whether this setup is affected.

TPM firmware updates come from the machine vendor and need the platform hierarchy, which
`coreboot/07` disables. An update may erase the keys held by the TPM.
