#!/bin/bash
# Build ROM: pinned coreboot and EDK2 plus the patches here.
#
#   ./build.sh BLOBS [WORK]
#
#   BLOBS   folder with ifd.bin, me.bin, gbe.bin
#   WORK    source trees go here (default: ./work)
#
# Needs coreboot's compiler: build it in the tree (make crossgcc-i386) or set XGCCPATH.
set -eu

HERE=$(cd "$(dirname "$0")" && pwd)
. "$HERE/pins"
[ $# -ge 1 ] || { sed -n '4,7p' "$0"; exit 2; }
BLOBS=$(cd "$1" && pwd)
WORK=${2:-$HERE/work}
T=$WORK/coreboot
E=$T/payloads/external/edk2/workspace/mrchromebox
ID=(-c user.name=kicoruki -c user.email=kicoruki@localhost)

say() { printf 'build.sh: %s\n' "$*"; }
die() { printf 'build.sh: ERROR: %s\n' "$*" >&2; exit 1; }

for f in ifd.bin me.bin gbe.bin; do [ -f "$BLOBS/$f" ] || die "$BLOBS/$f is missing"; done
mkdir -p "$WORK"

if [ ! -d "$T/.git" ]; then
  say "fetching coreboot"
  git clone "$CB_URL" "$T"
  git -C "$T" checkout -q -b kicoruki "$CB_PIN"
  git -C "$T" "${ID[@]}" am -q "$HERE"/coreboot/*.patch
else
  say "using the coreboot tree that is already in $T"
fi

if [ ! -d "$E/.git" ]; then
  say "fetching the EDK2 payload"
  git clone "$EDK2_URL" "$E"
  git -C "$E" checkout -q --detach "$EDK2_PIN"
  git -C "$E" apply "$HERE"/edk2/*.patch
else
  say "using the EDK2 checkout that is already in $E"
fi

# defconfig plus the local file paths
cp "$HERE/defconfig" "$T/defconfig"
{
  cat "$HERE/defconfig"
  echo "CONFIG_IFD_BIN_PATH=\"$BLOBS/ifd.bin\""
  echo "CONFIG_ME_BIN_PATH=\"$BLOBS/me.bin\""
  echo "CONFIG_GBE_BIN_PATH=\"$BLOBS/gbe.bin\""
  echo "CONFIG_FMDFILE=\"$HERE/t480s-locked.fmd\""
} >"$WORK/defconfig.build"
make -C "$T" defconfig KBUILD_DEFCONFIG="$WORK/defconfig.build" >/dev/null

bash "$HERE/check-tree.sh" "$T" || die "check-tree.sh found differences (see above). Nothing was built."

if [ -z "${XGCCPATH:-}" ] && [ ! -x "$T/util/crossgcc/xgcc/bin/i386-elf-gcc" ]; then
  die "no coreboot compiler. Run: make -C $T crossgcc-i386 CPUS=$(nproc)   (or set XGCCPATH)"
fi

say "building"
make -C "$T" -j"$(nproc)"
rom=$T/build/coreboot.rom
[ "$(stat -c %s "$rom")" = 16777216 ] || die "$rom is not 16 MB"
say "done: $rom"
sha256sum "$rom"
