#!/bin/bash
# kicoruki-switches: show the state of the device switches before the disk passphrase
# prompt and warn for every device that is on while expected off.
#
# Sources: coreboot's boot log (through memconsole-coreboot) and PCI and USB sysfs.
#
# Test on the running system: sudo ./kicoruki-switches.sh --stdout

SYS=${KICORUKI_SWITCHES_SYSROOT:-/sys}
LOG=${KICORUKI_SWITCHES_LOG:-$SYS/firmware/log}
RUN=${KICORUKI_SWITCHES_RUN:-/run/kicoruki}
CONSOLE=${KICORUKI_SWITCHES_CONSOLE:-/dev/console}
# rows kept fixed at the top of the console (shared with kicoruki-code-show)
PINNED=${KICORUKI_SWITCHES_PINNED:-/run/kicoruki/console-pinned}

# give the whole screen back to normal scrolling
if [[ $1 == --unpin ]]; then
	[[ -e $PINNED ]] || exit 0
	rm -f "$PINNED"
	printf '\e7\e[r\e8' >"$CONSOLE" 2>/dev/null
	exit 0
fi

# name | expected | coreboot log line after "Devices: " | hardware check
#   pci-class:CCCC  any PCI function of that class      (absent = off)
#   pci-id:VVVV:DDDD  that PCI device                   (absent = off)
#   usb-int:PORTS   internal device on root-hub port(s) (absent = off)
#   usb-ext:PORTS   external port(s): only a plugged device shows
#   audio           follows the HD Audio controller
SWITCHES=(
	"ethernet|off|Ethernet disabled|pci-class:0200"
	"audio|off|HD Audio disabled|pci-class:0403"
	"internal_mic|off|internal microphone marked not connected|audio"
	"speakers|off|speakers marked not connected|audio"
	"webcam|off|webcam disabled|usb-int:1-8"
	"ir_camera|off|IR camera disabled|usb-int:1-5"
	"fingerprint|off|fingerprint reader disabled|usb-int:1-9"
	"smartcard|off|smartcard reader disabled|usb-int:1-3"
	"card_reader|off|SD card reader disabled|usb-int:2-3"
	"bluetooth|off|Bluetooth disabled|usb-int:1-7"
	"wwan|off||usb-int:1-6"
	"tb3_root_port|off||pci-id:8086:9d14"
	"usb_a_always_on|off|USB-A (always-on) disabled|usb-ext:1-1,2-1"
	"usb_c_data|off|USB-C data disabled|usb-ext:1-4,2-4"
	"usb_a|on|USB-A disabled|usb-ext:1-2,2-2"
	"wlan|on||pci-id:8086:24fd"
)

[[ $1 == --stdout ]] || exec >"$CONSOLE" 2>&1
mkdir -p "$RUN" "${PINNED%/*}" 2>/dev/null

RED=$'\e[1;31m' GRN=$'\e[1;32m' YEL=$'\e[1;33m' RST=$'\e[0m'
warnings=()

# --- wait until USB devices have been enumerated -----------------------------
for ((i = 0; i < 100; i++)); do
	[[ -e $SYS/bus/usb/devices/usb1 && -e $SYS/bus/usb/devices/usb2 ]] && break
	sleep 0.1
done
if [[ -z $KICORUKI_SWITCHES_SYSROOT ]]; then
	udevadm settle --timeout=10 >/dev/null 2>&1
	sleep 2
	udevadm settle --timeout=5 >/dev/null 2>&1
fi

# --- coreboot's log of this boot ---------------------------------------------
loaded=0
if [[ -z $KICORUKI_SWITCHES_LOG && ! -r $LOG ]] && modprobe memconsole-coreboot 2>/dev/null; then
	loaded=1
	for ((i = 0; i < 20; i++)); do [[ -r $LOG ]] && break; sleep 0.1; done
fi
cblines=()
have_log=0
if [[ -r $LOG ]]; then
	# the console can hold earlier boots: keep the lines after the last banner
	while IFS= read -r line; do
		if [[ $line == *"bootblock starting (log level"* ]]; then
			cblines=()
			have_log=1
		elif [[ $line == *"Devices: "* ]]; then
			cblines+=("${line##*Devices: }")
		fi
	done <"$LOG"
fi
((loaded)) && modprobe -r memconsole-coreboot 2>/dev/null

logged() {
	local l
	for l in "${cblines[@]}"; do [[ $l == "$1" ]] && return 0; done
	return 1
}

# --- hardware probes: print present / absent ----------------------------------
pci_class() {
	local f
	for f in "$SYS"/bus/pci/devices/*/class; do
		[[ -r $f && $(<"$f") == 0x$1* ]] && { echo present; return; }
	done
	echo absent
}
pci_id() {
	local d
	for d in "$SYS"/bus/pci/devices/*; do
		[[ -r $d/vendor && $(<"$d/vendor") == 0x$1 && $(<"$d/device") == 0x$2 ]] &&
			{ echo present; return; }
	done
	echo absent
}
usb_ports() {
	local p
	for p in ${1//,/ }; do
		[[ -e $SYS/bus/usb/devices/$p ]] && { echo present; return; }
	done
	echo absent
}

# collected in $out and written in one write, so other writers cannot land inside
out=""
line() {	# name state colour note
	local s
	printf -v s '  %-16s %s%-8s%s %s\n' "$1" "$3" "$2" "$RST" "$4"
	out+=$s
}

out+=$'=== Device switches ===\n'
((have_log)) || {
	warnings+=("coreboot log")
	line "coreboot log" "MISSING" "$RED" "WARNING: switch settings cannot be confirmed"
}

audio_hw=$(pci_class 0403)
for entry in "${SWITCHES[@]}"; do
	IFS='|' read -r name expect logline check <<<"$entry"
	kind=${check%%:*} arg=${check#*:}
	case $kind in
	pci-class) hw=$(pci_class "$arg") ;;
	pci-id) hw=$(pci_id "${arg%%:*}" "${arg#*:}") ;;
	usb-int | usb-ext) hw=$(usb_ports "$arg") ;;
	audio) hw=$audio_hw ;;
	esac
	disabled=0
	[[ -n $logline ]] && logged "$logline" && disabled=1

	if [[ $expect == on ]]; then
		if [[ $kind == usb-ext ]]; then
			((disabled)) && line "$name" "off" "" "(expected on)" || line "$name" "on" "" ""
		else
			[[ $hw == present ]] && line "$name" "on" "" "" || line "$name" "absent" "" "(expected on)"
		fi
		continue
	fi

	# expected off
	if [[ $kind == audio && $audio_hw == absent ]]; then
		line "$name" "off" "$GRN" "(audio controller off)"
	elif [[ $hw == present && $kind != audio ]]; then
		warnings+=("$name")
		line "$name" "ON" "$RED" "WARNING: expected off, device is present"
	elif [[ $kind == usb-ext || $kind == audio ]]; then
		# hardware cannot show it is off: rely on coreboot's log
		if ((disabled)); then
			line "$name" "off" "$GRN" "(per coreboot)"
		else
			warnings+=("$name")
			line "$name" "ON?" "$RED" "WARNING: expected off, coreboot did not disable it"
		fi
	elif [[ -n $logline ]] && ((have_log)) && ! ((disabled)); then
		line "$name" "off" "$YEL" "(absent, but coreboot did not disable it: not fitted?)"
	else
		line "$name" "off" "$GRN" ""
	fi
done

if ((${#warnings[@]})); then
	summary="DEVICE CHECK: ${#warnings[@]} warning(s): ${warnings[*]}"
	out+="${RED}${summary}${RST}"$'\n'
else
	summary="DEVICE CHECK: all expected-off devices are off"
	out+="${GRN}${summary}${RST}"$'\n'
fi

# Keep the block at the top: make room below the cursor, push the screen down, write the
# block into the gap, then restrict scrolling to the rows below. kicoruki-code-show adds
# its line the same way; $PINNED holds the number of fixed rows. One write(), so another
# writer cannot split it.
if [[ $1 == --stdout ]]; then
	printf '%s' "$out"
else
	out=${out%$'\n'}
	nl=${out//[^$'\n']/}
	n=$((${#nl} + 1))
	p=0
	[[ -r $PINNED ]] && read -r p <"$PINNED"
	[[ $p =~ ^[0-9]{1,3}$ ]] || p=0
	room=""
	for ((i = 0; i < n; i++)); do room+=$'\n'; done
	# \e[?7l ... \e[?7h: no line wrapping, so a long line is cut off and cannot shift rows
	printf '%s\e[%dA\e7\e[r\e[%d;1H\e[%dL\e[?7l%s\e[K\e[?7h\e[%dr\e8\e[%dB' \
		"$room" "$n" "$((p + 1))" "$n" "${out//$'\n'/$'\e[K\r\n'}" "$((p + n + 1))" "$n" >"$RUN/switches.screen"
	cat "$RUN/switches.screen"
	rm -f "$RUN/switches.screen"
	echo "$((p + n))" >"$PINNED"
fi
# one-line result for other boot-time displays
printf '%s\n' "$summary" >"$RUN/switches.summary"
if command -v plymouth >/dev/null 2>&1 && plymouth --ping 2>/dev/null; then
	plymouth display-message --text="$summary"
fi
exit 0
