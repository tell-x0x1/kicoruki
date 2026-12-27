# Firmware

Upstream coreboot and MrChromebox EDK2 payload at the versions in `pins`, plus the patches here, for the T480s.

## Build

    ./build.sh BLOBS

`BLOBS` is a folder with `ifd.bin`, `me.bin` and `gbe.bin`, prepared as in coreboot docs (`Documentation/mainboard/lenovo/skylake.md` in its tree).
The result is `work/coreboot/build/coreboot.rom`.

`check-tree.sh` compares the source trees with pins and patches. It is run by `build.sh` before building.

## Flash

Use Pi Pico. On a machine that already runs this layout, write only the locked region, so the firmware settings (Secure Boot keys, boot entries) stay:

    flashrom -p PROGRAMMER --fmap-file coreboot.rom -i RO_LOCKED -w coreboot.rom

## coreboot patches

| Patch | Function |
|---|---|
| `01-skylake-stack-overflow-debug-off` | build setting, from Libreboot |
| `02-thunderbolt-support-reverted` | Thunderbolt controller stays unpowered, from Libreboot |
| `03-thunderbolt-root-port-off` | Thunderbolt's PCIe root port off |
| `04-flash-lock-named-region` | write-protects the region `RO_LOCKED`; settings stay writable |
| `05-vtd-always-on` | VT-d cannot be switched off |
| `06-tpm-reset-pin-lock` | mitigate TPM GPIO Reset in software |
| `07-tpm-platform-hierarchy-off` | TPM platform hierarchy disabled before the payload |
| `08-device-switches` | extended device switches in the setup menu |
| `09-bluetooth-switch-usb-port` | the Bluetooth switch also cuts the card's USB port |

## EDK2 patches

| Patch | Function |
|---|---|
| `01-thinkpad-battery-status` | fix battery state |
| `02-measure-started-programs` | make EDK2 measure every started program (PCR 4) and the partition table (PCR 5) |
| `03-no-clock-page` | remove clock page from setup menu |
| `04-no-tpm-pages` | remove TPM pages from setup menu |
| `05-secure-boot-page-switch-only` | trim Secure Boot page down to on/off switch |
| `06-no-default-keys` | remove built-in Secure Boot keys |

The ROM has no Secure Boot keys of its own. They are loaded with `kicoruki-sb-keys`
from `system/`.
