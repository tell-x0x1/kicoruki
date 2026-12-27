#!/bin/bash
# dracut module kicoruki-code: the boot code before the disk passphrase prompt.
# Included once 'kicoruki-code setup' has run.

CONF=/etc/kicoruki/code           # the code key

check() {
    [ -e "$CONF/totp.priv" ] || return 1
    require_binaries date sleep cat mkdir rm || return 1
    return 0
}

depends() {
    # kicoruki-tpm brings the helper, the approval key blob and the slips
    echo systemd bash kicoruki-tpm
    return 0
}

install() {
    local f
    inst_multiple date sleep cat mkdir rm

    # the code key: a TPM-bound blob that works only in an approved boot
    for f in totp.pub totp.priv; do
        inst_simple "$CONF/$f" "$CONF/$f"
    done

    inst_script "$moddir/kicoruki-code-show.sh" /usr/bin/kicoruki-code-show
    inst_simple "$moddir/kicoruki-code-first.service" "$systemdsystemunitdir/kicoruki-code-first.service"
    inst_simple "$moddir/kicoruki-code-refresh.service" "$systemdsystemunitdir/kicoruki-code-refresh.service"
    $SYSTEMCTL -q --root "$initdir" enable kicoruki-code-first.service kicoruki-code-refresh.service
}
