#!/bin/bash
# kicoruki-code-show: show the boot code (TOTP, computed in the TPM) in the initramfs,
# before the disk passphrase prompt.
#
#   kicoruki-code-show first     show the first code, or why there is none
#   kicoruki-code-show refresh   keep the code current until the disk is unlocked
#   kicoruki-code-show cleanup   give the screen back
#
# The code line stays fixed near the top of the screen; the prompt scrolls below it.
umask 077

CONF=${KICORUKI_CODE_DIR:-/etc/kicoruki/code}                    # the code key: totp.pub totp.priv
APPROVE=${KICORUKI_CODE_APPROVAL_DIR:-/etc/kicoruki/approve}    # approval key blob and counter number
W=${KICORUKI_CODE_RUN:-/run/kicoruki/code}
CONSOLE=${KICORUKI_CODE_CONSOLE:-/dev/console}
STOP=${KICORUKI_CODE_STOP:-/sys/block/dm-0}          # exists once the disk is unlocked
HELPER=${KICORUKI_CODE_HELPER:-/usr/bin/kicoruki-tpm}    # does all TPM steps
SLIPS=${KICORUKI_TPM_RUN:-/run/kicoruki/tpm}              # the slips, fetched from the EFI partition by kicoruki-tpm-slips
PCRFS=${KICORUKI_CODE_PCRFS:-/sys/class/tpm/tpm0/pcr-sha256}

# rows kept fixed at the top of the console (shared with kicoruki-switches)
PINNED=${KICORUKI_CODE_PINNED:-/run/kicoruki/console-pinned}

RED=$'\e[1;31m' RST=$'\e[0m'

# write the code line at its fixed row, in one write so other writers cannot split it
draw() {
  local row
  read -r row <row 2>/dev/null && [[ $row =~ ^[0-9]{1,3}$ ]] || return 0
  # \e[?7l ... \e[?7h: no line wrapping, so a long line cannot spill into the next row
  printf '\e7\e[%d;1H\e[?7l%s\e[K\e[?7h\e8' "$row" "$1" >>"$CONSOLE" 2>/dev/null
}
draw_code() { draw "$(printf 'kicoruki-code   %s UTC: %s' "$(date -u -d "@$(( $1 * 30 ))" '+%F %T')" "$2")"; }
draw_fail() { draw "${RED}kicoruki-code   NO CODE: $1${RST}"; }

# reserve one more fixed row below those already fixed (the device check) and restrict
# scrolling to the rows below. Leaves the row number in ./row.
reserve_row() {
  local i p=0
  if [ -x /usr/bin/kicoruki-switches ] || [ -n "${KICORUKI_CODE_WAIT_SWITCHES:-}" ]; then
    # the device check prints its block first
    for ((i = 0; i < 200; i++)); do [ -e "${KICORUKI_CODE_SWITCHES_DONE:-/run/kicoruki/switches.summary}" ] && break; sleep 0.1; done
  fi
  [ -r "$PINNED" ] && read -r p <"$PINNED"
  [[ $p =~ ^[0-9]{1,3}$ ]] || p=0
  printf '\n\e[1A\e7\e[r\e[%d;1H\e[1L\e[%dr\e8\e[1B' "$((p + 1))" "$((p + 2))" >row.screen
  cat row.screen >>"$CONSOLE" 2>/dev/null
  rm -f row.screen
  echo "$((p + 1))" >row
  echo "$((p + 1))" >"$PINNED"
}

# give the whole screen back to normal scrolling
release_screen() {
  [ -e "$PINNED" ] || return 0
  rm -f "$PINNED"
  printf '\e7\e[r\e8' >>"$CONSOLE" 2>/dev/null
}

# take the slips fetched by kicoruki-tpm-slips (./approvals, ./approvals.info);
# sets REASON on failure
read_approvals() {
  local i state=""
  : >approvals
  : >approvals.info
  for ((i = 0; i < 100; i++)); do [ -e "$SLIPS/slips.status" ] && break; sleep 0.1; done
  { read -r state <"$SLIPS/slips.status"; } 2>/dev/null || state="the slips were not fetched (kicoruki-tpm-slips did not run)"
  [ "$state" = ok ] || { REASON=$state; return 1; }
  cat "$SLIPS/slips" >approvals 2>/dev/null
  cat "$SLIPS/slips.info" >approvals.info 2>/dev/null
  [ -s approvals ] || { REASON="no approvals on the EFI partition"; return 1; }
}

stamp() {     # note in the log how many seconds after power-on a stage was reached
  local up rest
  read -r up rest </proc/uptime 2>/dev/null && echo "at ${up}s: $1" >>log
}

pcr_now() {   # PCR number -> its value in lower-case hex
  local v
  v=$(cat "$PCRFS/$1" 2>/dev/null) || return 1
  v=${v,,}
  [[ $v =~ ^[0-9a-f]{64}$ ]] && echo "$v"
}

# name the part that differs from what was approved, using the notes in the slips file.
# The notes are not protected: a hint only. Sets REASON if it can tell.
diagnose() {
  local kind a b c v p4 p9 p11 bad="" ukis=0 seen=0 full=0 ok4=0
  [ -s approvals.info ] || return 0
  p4=$(pcr_now 4) && p9=$(pcr_now 9) && p11=$(pcr_now 11) || return 0
  while read -r kind a b c; do
    case $kind in
      fw)  v=$(pcr_now "$a") || continue
           [ "$v" = "$b" ] && continue
           case $a in
             0|2) [[ $bad == *coreboot* ]] || bad+=", coreboot" ;;
             5)   bad+=", boot configuration" ;;
             7)   bad+=", Secure Boot" ;;
             12)  bad+=", kernel options" ;;
             13)  bad+=", system extensions" ;;
             14)  bad+=", MOK keys" ;;
             *)   bad+=", PCR $a" ;;
           esac ;;
      uki) ukis=1
           [ "$c" = "$p11" ] || continue
           seen=1
           [ "$a" = "$p4" ] && ok4=1
           [ "$a" = "$p4" ] && [ "$b" = "$p9" ] && full=1 ;;
    esac
  done <approvals.info
  if [ -n "$bad" ]; then REASON="changed since the approval: ${bad#, }"
  elif [ "$ukis" = 0 ]; then return 0
  elif [ "$seen" = 0 ]; then REASON="this kernel, initramfs or command line is not an approved one"
  elif [ "$full" = 1 ]; then REASON="all parts match, but the approval is revoked or damaged"
  elif [ "$ok4" = 0 ]; then REASON="systemd-boot or the UKI's loader differ, or the firmware menu or another boot entry ran first"
  else REASON="the kernel was handed another initrd or command line"
  fi
}

wait_tpm() {
  local i
  for ((i = 0; i < 100; i++)); do [ -e /dev/tpmrm0 ] && break; sleep 0.1; done
}

# helper_code <step>: one code from kicoruki-tpm; 0 and sets c, or 1 and sets REASON
helper_code() {
  local out rc
  c=""
  out=$("$HELPER" code "$APPROVE" approvals "$CONF/totp" "$1" 2>>log); rc=$?
  case $rc in
    0) c=${out#* }
       [[ $c =~ ^[0-9]{6}$ ]] && return 0
       c=""; REASON="kicoruki-tpm gave no code" ;;
    2) REASON="this kernel, initramfs or firmware state is not approved"; diagnose ;;
    3) REASON="the TPM does not load the keys" ;;
    4) REASON="cannot read the TPM counter" ;;
    5) REASON="no approvals on the EFI partition" ;;
    6) REASON="the TPM kept refusing the session" ;;
    *) REASON="kicoruki-tpm failed (status $rc)" ;;
  esac
  return 1
}

NV=$(cat "$APPROVE/nv-index" 2>/dev/null) || NV=""

case ${1:-} in
  first)
    mkdir -p "$W" && cd "$W" || exit 0
    rm -f ok row
    : >log
    c=""; REASON=""
    step=$(( $(date +%s) / 30 ))
    stamp "started"
    if [ ! -x "$HELPER" ]; then REASON="kicoruki-tpm is missing"
    elif [ -z "$NV" ]; then REASON="not set up"
    else
      wait_tpm
      if [ ! -e /dev/tpmrm0 ]; then REASON="no TPM"
      elif read_approvals; then
        stamp "approvals read from the EFI partition"
        helper_code "$step" || true
        stamp "helper finished"
      fi
    fi
    # a code computed just before its 30 seconds ran out would be shown stale
    now=$(( $(date +%s) / 30 ))
    if [ -n "$c" ] && [ "$now" != "$step" ]; then
      step=$now
      helper_code "$step" || true
    fi
    reserve_row
    stamp "drawing"
    if [ -n "$c" ]; then
      draw_code "$step" "$c"; echo "$step" >ok
    else
      draw_fail "${REASON:-no code}"
      echo "kicoruki-code: no code: ${REASON:-unknown reason}" >&2      # also in the journal
    fi
    exit 0 ;;
  refresh)
    cd "$W" 2>/dev/null || exit 0
    trap 'exit 0' TERM INT
    if [ ! -e ok ]; then
      # no code to refresh; stay until the disk is unlocked, so cleanup runs at the same moment
      while [ ! -e "$STOP" ]; do sleep 1; done
      exit 0
    fi
    while [ ! -e "$STOP" ]; do
      now=$(date +%s); step=$(( now / 30 )); next=$(( (step + 1) * 30 ))
      # compute the next code a few seconds early
      while [ "$(date +%s)" -lt $(( next - 4 )) ]; do [ -e "$STOP" ] && break 2; sleep 1; done
      REASON=""
      helper_code $(( step + 1 )) || true
      while [ "$(date +%s)" -lt "$next" ]; do [ -e "$STOP" ] && break 2; sleep 0.2; done
      [ -e "$STOP" ] && break
      if [ -n "$c" ]; then draw_code $(( step + 1 )) "$c"; else draw_fail "${REASON:-no code}"; fi
    done
    exit 0 ;;
  cleanup)
    release_screen
    exit 0 ;;
  *) echo "usage: kicoruki-code-show first|refresh|cleanup" >&2; exit 1 ;;
esac
