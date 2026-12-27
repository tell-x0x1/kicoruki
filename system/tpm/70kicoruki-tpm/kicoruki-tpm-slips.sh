#!/bin/bash
# kicoruki-tpm-slips: copy the slips from the EFI partition to /run/kicoruki/tpm, once per
# boot, in the initramfs. Slips are public and each one is checked by the TPM.
#   /run/kicoruki/tpm/slips         lines "<generation> <policy> <tag>"
#   /run/kicoruki/tpm/slips.info    notes about what was approved (a hint only)
#   /run/kicoruki/tpm/slips.status  "ok", or why there are no slips
umask 077

CONF=${KICORUKI_TPM_DIR:-/etc/kicoruki/tpm}                 # holds esp-uuid
OUT=${KICORUKI_TPM_RUN:-/run/kicoruki/tpm}
REL=EFI/kicoruki/kicoruki.slips
SRC=${KICORUKI_TPM_SLIPS:-}                            # test rig: read this file instead of the EFI partition

mkdir -p "$OUT" && cd "$OUT" || exit 0
rm -f slips.status
: >slips
: >slips.info
status() { echo "$1" >slips.status.new && mv slips.status.new slips.status; exit 0; }

mounted=0
if [ -z "$SRC" ]; then
  uuid=$(cat "$CONF/esp-uuid" 2>/dev/null) || uuid=""
  [ -n "$uuid" ] || status "the initramfs does not know the EFI partition"
  dev=/dev/disk/by-uuid/$uuid
  for ((i = 0; i < 100; i++)); do [ -e "$dev" ] && break; sleep 0.1; done
  [ -e "$dev" ] || status "EFI partition $uuid not found"
  mkdir -p esp || status "cannot create a mount point"
  mount -t vfat -o ro,nodev,nosuid,noexec "$dev" esp 2>mount.err ||
    status "cannot mount the EFI partition: $(tr -d '\n' <mount.err | head -c 60)"
  mounted=1
  SRC=esp/$REL
fi
if [ -f "$SRC" ]; then
  # at most 64 KiB, and only "<generation> <64 hex> <72 hex>" survives
  head -c 65536 "$SRC" 2>/dev/null | while read -r g pol sig rest; do
    [[ $g =~ ^[0-9]{1,18}$ && $pol =~ ^[0-9a-f]{64}$ && $sig =~ ^[0-9a-f]{72}$ ]] && echo "$g $pol $sig"
  done >slips
  head -c 65536 "$SRC" 2>/dev/null | while read -r a b c d e f g h rest; do
    [ "$a" = "#" ] || continue
    if [ "$b" = fw ] && [[ $c =~ ^[0-9]{1,2}$ && $d =~ ^[0-9a-f]{64}$ ]]; then
      echo "fw $c $d"
    elif [ "$b" = uki ] && [[ $e =~ ^[0-9a-f]{64}$ && $f =~ ^[0-9a-f]{64}$ && $g =~ ^[0-9a-f]{64}$ ]]; then
      echo "uki $e $f $g"
    fi
  done >slips.info
fi
[ "$mounted" = 1 ] && { umount esp 2>/dev/null; rmdir esp 2>/dev/null; }
rm -f mount.err
chmod 644 slips slips.info 2>/dev/null
[ -s slips ] || status "no approvals on the EFI partition"
status ok
