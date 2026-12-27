#!/bin/bash
# dracut module "kicoruki-switches": show the T480s device-switch state before the
# disk passphrase prompt. See kicoruki-switches.sh for the checks.

check() {
    return 0
}

depends() {
    echo systemd bash
    return 0
}

installkernel() {
    # Not loaded on the running system, so include it even in hostonly mode.
    hostonly='' instmods memconsole-coreboot
}

install() {
    inst_script "$moddir/kicoruki-switches.sh" /usr/bin/kicoruki-switches
    inst_simple "$moddir/kicoruki-switches.service" "$systemdsystemunitdir/kicoruki-switches.service"
    inst_multiple udevadm modprobe sleep cat rm mkdir
    $SYSTEMCTL -q --root "$initdir" enable kicoruki-switches.service
}
