# System

Tools for Kicksecure 18 (Debian 13) T480s that runs patched coreboot from `firmware/`.

| Folder | What it does | Settings |
|---|---|---|
| `build/` | `kicoruki-build`: builds, signs, approves and installs the UKI boot images | |
| `sign/` | `kicoruki-sign`: using the signing key in the TPM | `/etc/kicoruki/sign` |
| `approve/` | `kicoruki-approve`: using the approval HMAC key in the TPM; adjusts counter; gets slips | `/etc/kicoruki/approve` |
| `code/` | `kicoruki-code`: the six-digit boot code | `/etc/kicoruki/code` |
| `tpm/` | `kicoruki-tpm`: talks to the TPM at boot for `code` and `disk` | |
| `disk/` | `kicoruki-disk`: disk passphrase bound to the TPM, recovery key | `/etc/kicoruki/disk` |
| `switches/` | shows the firmware's device switches at boot from initrd | |
| `sb-keys/` | `kicoruki-sb-keys`: lists and changes the firmware's Secure Boot keys | |

## Install

Packages: `dracut systemd-boot-efi systemd-ukify sbsigntool efibootmgr tpm2-tools
tpm2-openssl qrencode efi-shell-x64`. For building the helper: `gcc libtss2-dev`.

    cd tpm && gcc -O2 -o kicoruki-tpm kicoruki-tpm.c -ltss2-esys -ltss2-tctildr -ltss2-mu && cd ..
    sudo ./install.sh

## First setup

Just a sketch. Not tested on a fresh machine yet.

    kicoruki-sign setup
    kicoruki-sb-keys add-cert /etc/kicoruki/sign/sign.der
    # no systemd-boot yet: start shellx64.efi from the firmware menu
    # (Boot Maintenance Manager > Boot From File)
    kicoruki-approve setup
    kicoruki-code setup
    dracut -f --regenerate-all && kicoruki-build
    # reboot into systemd-boot, then:
    kicoruki-sb-keys freeze                                   # shell from the boot menu
    # switch Secure Boot on in the setup menu, then:
    kicoruki-sb-keys clean
    kicoruki-build
    # reboot, then:
    kicoruki-disk recovery-key
    kicoruki-disk setup
    dracut -f --regenerate-all && kicoruki-build
    # after some good boots:
    kicoruki-disk finish

Each tool explains itself when run without arguments.

## Updates

After anything that changes a file the boot image carries (new code key, `kicoruki-disk
setup`, new approval key): `dracut -f --regenerate-all`, then `kicoruki-build`.

Package updates run `kicoruki-build` by themselves (`apt`-hook).

## `kicoruki-tpm`

The TPM talking sessions are unencrypted. Thus, vulnerable to bus sniffing.
