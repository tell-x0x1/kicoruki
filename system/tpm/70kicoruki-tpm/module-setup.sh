#!/bin/bash
# dracut module kicoruki-tpm: the TPM helper and the slips, for kicoruki-code and
# kicoruki-disk

HELPER=/usr/local/lib/kicoruki/kicoruki-tpm
APPROVAL=/etc/kicoruki/approve          # public files of the approval scope

check() {
    [ -x "$HELPER" ] && [ -e "$APPROVAL/key.priv" ] && [ -e "$APPROVAL/nv-index" ] || return 1
    require_binaries mount umount head tr cat sleep mkdir rm rmdir mv chmod || return 1
    return 0
}

depends() {
    echo systemd bash
    return 0
}

installkernel() {
    # the slips are on the EFI partition (FAT): include its drivers even in hostonly mode
    local m
    for m in vfat nls_cp437 nls_ascii nls_utf8 nls_iso8859-1; do
        modinfo -k "$kernel" "$m" >/dev/null 2>&1 && hostonly='' instmods "$m"
    done
    instmods =drivers/char/tpm
}

install() {
    local f uuid
    inst_multiple mount umount head tr cat sleep mkdir rm rmdir mv chmod
    inst_libdir_file 'libtss2-tcti-device.so*'
    inst_binary "$HELPER" /usr/bin/kicoruki-tpm

    # approval key blob and counter number: bound to this TPM, useless without the passphrase
    for f in key.pub key.priv nv-index; do
        inst_simple "$APPROVAL/$f" "$APPROVAL/$f"
    done
    uuid=$(findmnt -no UUID /boot/efi) || uuid=""
    [ -n "$uuid" ] || dfatal "kicoruki-tpm: cannot find the UUID of the EFI partition at /boot/efi"
    mkdir -p "$initdir/etc/kicoruki/tpm"
    printf '%s\n' "$uuid" >"$initdir/etc/kicoruki/tpm/esp-uuid"

    inst_script "$moddir/kicoruki-tpm-slips.sh" /usr/bin/kicoruki-tpm-slips
    inst_simple "$moddir/kicoruki-tpm-slips.service" "$systemdsystemunitdir/kicoruki-tpm-slips.service"
    $SYSTEMCTL -q --root "$initdir" enable kicoruki-tpm-slips.service
}
