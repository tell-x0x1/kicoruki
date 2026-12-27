#!/bin/bash
# dracut module kicoruki-disk: unlock with the daily passphrase and the TPM.
# Included once 'kicoruki-disk setup' has run.

CONF=/etc/kicoruki/disk

check() {
    [ -e "$CONF/config" ] && [ -e "$CONF/disk.priv" ] || return 1
    require_binaries cryptsetup systemd-ask-password sed head tail sleep mkdir rm || return 1
    return 0
}

depends() {
    # kicoruki-tpm brings the helper and the slips
    echo systemd bash crypt kicoruki-tpm
    return 0
}

install() {
    local f
    inst_multiple cryptsetup systemd-ask-password sed head tail sleep mkdir rm
    # the blob needs this TPM in an approved boot; its secret needs the daily passphrase
    for f in config disk.pub disk.priv; do
        inst_simple "$CONF/$f" "$CONF/$f"
    done
    inst_script "$moddir/kicoruki-disk-unlock.sh" /usr/bin/kicoruki-disk-unlock
    inst_simple "$moddir/kicoruki-disk-unlock.service" "$systemdsystemunitdir/kicoruki-disk-unlock.service"
    $SYSTEMCTL -q --root "$initdir" enable kicoruki-disk-unlock.service
}
