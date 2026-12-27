#!/bin/bash
# kicoruki-disk-unlock: open the disk in the initramfs, after the boot code is shown.
#
# In an approved boot the typed text is tried twice:
#   1. mixed with the TPM secret  -> the daily slot
#   2. as it is                   -> every other slot (recovery key)
# In a boot that is not approved it says so before asking, and tries 2 only.
#
# If this step gives up, the standard disk prompt follows; that one knows 2 only.
umask 077

CONF=${KICORUKI_DISK_DIR:-/etc/kicoruki/disk}               # config disk.pub disk.priv
APPROVAL=${KICORUKI_DISK_APPROVAL_DIR:-/etc/kicoruki/approve}  # approval key blob and counter number, for kicoruki-tpm
SLIPS=${KICORUKI_TPM_RUN:-/run/kicoruki/tpm}                # the slips, fetched by kicoruki-tpm-slips
RUN=${KICORUKI_DISK_RUN:-/run/kicoruki/disk}
CONSOLE=${KICORUKI_DISK_CONSOLE:-/dev/console}
HELPER=${KICORUKI_DISK_HELPER:-/usr/bin/kicoruki-tpm}
TRIES=5
: "${TPM2TOOLS_TCTI:=device:/dev/tpmrm0}"; export TPM2TOOLS_TCTI

say() { printf 'kicoruki-disk: %s\n' "$1" >>"$CONSOLE" 2>/dev/null; printf 'kicoruki-disk: %s\n' "$1" >&2; }
# the last words before the standard prompt takes over
give_up() {
  say "$1"
  say "The standard disk prompt follows. It takes the recovery key, not the daily passphrase."
  exit 0
}
ask() { systemd-ask-password --no-tty --timeout=0 "$1"; }
# open_with KEY [cryptsetup options]: the key goes in through a pipe
open_with() {
  local key=$1; shift
  # shellcheck disable=SC2086
  printf '%s' "$key" | ${KICORUKI_DISK_OPEN:-cryptsetup open} --key-file - "$@" $OPTIONS "$dev" "$NAME" 2>>"$RUN/log"
}

mkdir -p "$RUN" && : >"$RUN/log" || exit 0
rm -f "$RUN/opened"
UUID="" NAME="" DAILY="" OPTIONS=""
while read -r key value; do
  case $key in
    device-uuid)  UUID=$value ;;
    name)         NAME=$value ;;
    daily-slot)   DAILY=$value ;;
    open-options) OPTIONS=$value ;;
  esac
done 2>/dev/null <"$CONF/config"
[[ $UUID =~ ^[0-9a-f-]{36}$ && $NAME =~ ^[A-Za-z0-9_.-]+$ && $DAILY =~ ^[0-9]{1,2}$ && $OPTIONS =~ ^[a-z_\ -]*$ ]] ||
  give_up "its settings ($CONF/config) are missing or damaged."

dev=${KICORUKI_DISK_DEVICE:-/dev/disk/by-uuid/$UUID}
for ((i = 0; i < 300; i++)); do [ -e "$dev" ] && break; sleep 0.1; done
[ -e "$dev" ] || give_up "the disk $UUID did not appear within 30 seconds."
[ -e "/dev/mapper/$NAME" ] && exit 0               # open already

# every slot except the daily one takes the typed text as it is
others=$(cryptsetup luksDump "$dev" 2>>"$RUN/log" | sed -n '/^Keyslots:/,/^Tokens:/s/^  \([0-9]\+\): luks2.*/\1/p')
state="the slips were not fetched"
for ((i = 0; i < 100; i++)); do [ -e "$SLIPS/slips.status" ] && break; sleep 0.1; done
{ read -r state <"$SLIPS/slips.status"; } 2>/dev/null

# approved? say so before asking
why=""
if [ "$state" != ok ]; then
  why="There are no approvals to show the TPM ($state)"
else
  for ((i = 0; i < 100; i++)); do [ -e /dev/tpmrm0 ] || [ "$TPM2TOOLS_TCTI" != device:/dev/tpmrm0 ] && break; sleep 0.1; done
  "$HELPER" check "$APPROVAL" "$SLIPS/slips" 2>>"$RUN/log"
  case $? in
    0) ;;
    2) why="This boot is NOT approved" ;;
    *) why="The TPM step failed ($(tail -n 1 "$RUN/log" | head -c 80))" ;;
  esac
fi
prompt="Disk passphrase (or recovery key):"
if [ -n "$why" ]; then
  say "$why."
  say "The daily passphrase cannot open the disk now. Do not type it."
  say "If you changed the firmware or Secure Boot yourself, type the recovery key."
  prompt="Recovery key:"
fi

for ((try = 1; try <= TRIES; try++)); do
  entry=$(ask "$prompt") || give_up "the prompt did not work."
  [ -n "$entry" ] || continue

  # 1. mixed with the TPM secret
  if [ -z "$why" ]; then
    mixed=$(printf '%s' "$entry" | "$HELPER" mix "$APPROVAL" "$SLIPS/slips" "$CONF/disk" 2>>"$RUN/log")
    if [ $? = 0 ] && [[ $mixed =~ ^[0-9a-f]{64}$ ]] && open_with "$mixed" --key-slot "$DAILY"; then
      entry="" mixed=""
      echo "tpm $DAILY" >"$RUN/opened"
      exit 0
    fi
    mixed=""
  fi

  # 2. as it is
  for slot in $others; do
    [ "$slot" = "$DAILY" ] && continue
    if open_with "$entry" --key-slot "$slot"; then
      entry=""
      echo "plain $slot" >"$RUN/opened"
      exit 0
    fi
  done
  left=$((TRIES - try))
  (( left > 1 )) && say "not accepted ($left more tries)."
  (( left == 1 )) && say "not accepted (1 more try)."
done
entry=""
give_up "not accepted $TRIES times."
