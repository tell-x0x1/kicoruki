#!/bin/bash
# Copy the kicoruki tools, boot modules and apt hook into place. Run as root.
# Build the helper first: see tpm/ in the README.
set -eu

SRC=$(cd "$(dirname "$0")" && pwd)
D=${DESTDIR:-}
[ -n "$D" ] || [ "$(id -u)" = 0 ] || { echo "install.sh: run as root" >&2; exit 1; }
[ -x "$SRC/tpm/kicoruki-tpm" ] || { echo "install.sh: tpm/kicoruki-tpm is not built yet" >&2; exit 1; }

for t in build sign approve code disk sb-keys; do
  install -D -m 755 "$SRC/$t/kicoruki-$t" "$D/usr/local/sbin/kicoruki-$t"
done
install -D -m 755 "$SRC/tpm/kicoruki-tpm"         "$D/usr/local/lib/kicoruki/kicoruki-tpm"
install -D -m 755 "$SRC/sign/dkms-sign-later"     "$D/usr/local/lib/kicoruki/dkms-sign-later"
install -D -m 644 "$SRC/sign/dkms-kicoruki-sign.conf" "$D/etc/dkms/framework.conf.d/kicoruki-sign.conf"

for m in tpm/70kicoruki-tpm switches/71kicoruki-switches code/72kicoruki-code disk/73kicoruki-disk; do
  for f in "$SRC/$m"/*; do
    case "$f" in *.sh) mode=755 ;; *) mode=644 ;; esac
    install -D -m "$mode" "$f" "$D/usr/lib/dracut/modules.d/${m#*/}/${f##*/}"
  done
done

# rebuild and re-approve the boot images after every package operation
mkdir -p "$D/etc/apt/apt.conf.d"
echo 'DPkg::Post-Invoke { "if [ -x /usr/local/sbin/kicoruki-build ]; then /usr/local/sbin/kicoruki-build; fi"; };' \
  >"$D/etc/apt/apt.conf.d/99kicoruki-build"

echo "install.sh: done"
