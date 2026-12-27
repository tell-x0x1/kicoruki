#!/bin/bash
# check-tree.sh - compare this patch collection with a coreboot build tree.
#
# Usage:
#
#     ./check-tree.sh [COREBOOT_TREE]        default: work/coreboot, where build.sh puts it
#
# It checks whether the source in the given tree is exactly 
# "pinned upstream + the patches in this folder".
# 
# It does the same for the EDK2 checkout inside the tree, and it notes the 
# things the patches do not carry: build configuration, flash layout, hashes 
# of the descriptor/ME/GbE files, submodule versions.
#
# It does no changes to the tree.
#
# All git work happens in a temporary folder (git may refresh the time stamp
# of object files it reads); the only thing written is the folder "report"
# next to this script.

set -u
export LC_ALL=C
export GIT_OPTIONAL_LOCKS=0      # "git status" must not rewrite the index

EDK2_SUB=payloads/external/edk2/workspace/mrchromebox

HERE=$(cd "$(dirname "$0")" && pwd)
. "$HERE/pins"
CB_BASE=$CB_PIN
EDK2_BASE=$EDK2_PIN
TREE=${1:-$HERE/work/coreboot}
REPORT=$HERE/report
problems=0

say()  { printf '%s\n' "$*"; }
good() { printf '  ok    %s\n' "$*"; }
bad()  { printf '  DIFF  %s\n' "$*"; problems=$((problems + 1)); }
note() { printf '  note  %s\n' "$*"; }

command -v git >/dev/null       || { say "git is not installed"; exit 2; }
[ -d "$TREE/.git" ] || [ -f "$TREE/.git" ] || { say "$TREE is not a git checkout (give the coreboot folder as argument)"; exit 2; }

TMP=$(mktemp -d) || exit 2
trap 'rm -rf -- "${TMP:?}"' EXIT
mkdir -p "$REPORT"
for f in "$REPORT"/*; do [ -f "$f" ] && unlink "$f"; done

# compare REPO BASE PATCHDIR NAME
# Builds two snapshots without touching the repository:
#   "series" = BASE with every patch of PATCHDIR applied
#   "yours"  = everything in the working folder, committed or not
# and reports how they differ.  Submodules are left out of both.
compare() {
    local repo=$1 base=$2 patches=$3 name=$4 objs excl p series yours rc
    objs=$(cd "$repo" && cd "$(git rev-parse --git-path objects)" && pwd)
    mkdir -p "$TMP/$name/objects"
    excl=()
    while read -r _ p; do [ -n "$p" ] && excl+=(":(exclude)$p"); done \
        < <(git -C "$repo" config -f .gitmodules --get-regexp '\.path$' 2>/dev/null)

    g() { GIT_OBJECT_DIRECTORY="$TMP/$name/objects" GIT_ALTERNATE_OBJECT_DIRECTORIES="$objs" \
          GIT_INDEX_FILE="$TMP/$name/$IDX" git -C "$repo" "$@"; }

    if ! git -C "$repo" cat-file -e "$base^{commit}" 2>/dev/null; then
        bad "$name: commit ${base:0:12} is not in this repository, cannot compare"
        return
    fi

    IDX=series.idx
    g read-tree "$base" || { bad "$name: cannot read the base commit"; return; }
    for p in "$patches"/*.patch; do
        if ! g apply --cached "$p" 2>"$TMP/$name/apply.err"; then
            bad "$name: $(basename "$p") does not apply on ${base:0:12}"
            sed 's/^/        /' "$TMP/$name/apply.err" | head -5
            return
        fi
    done
    series=$(g write-tree)

    IDX=yours.idx
    g read-tree HEAD
    g add -A -- . "${excl[@]}" 2>"$TMP/$name/add.err"
    yours=$(g write-tree)

    # Files that exist only in the working folder and are not source code
    # (ROM images, patch files, notes) are listed but not counted.
    IDX=series.idx
    g diff --no-renames --name-status "$series" "$yours" -- . "${excl[@]}" ${EXTRA_EXCLUDE:+"$EXTRA_EXCLUDE"} >"$TMP/$name/names"
    git -C "$repo" ls-files --others --exclude-standard | grep -vE "^(src|util|payloads|[A-Z][A-Za-z]*Pkg)/" \
        | sed 's/^/A\t/' >"$TMP/$name/untracked"
    grep -Fxf "$TMP/$name/untracked" "$TMP/$name/names" >"$TMP/$name/extra"
    grep -vFxf "$TMP/$name/extra" "$TMP/$name/names" >"$TMP/$name/real"

    if [ -s "$TMP/$name/real" ]; then
        bad "$name: source differs from base + patches in $(wc -l <"$TMP/$name/real") file(s):"
        sed 's/^/        /' "$TMP/$name/real" | head -40
        g diff --no-renames "$series" "$yours" -- $(cut -f2 "$TMP/$name/real") >"$REPORT/$name-difference.diff" 2>/dev/null
        note "full difference saved as report/$name-difference.diff (series -> your tree)"
    else
        good "$name: source is identical to ${base:0:12} + $(ls "$patches"/*.patch | wc -l) patches"
    fi
    if [ -s "$TMP/$name/extra" ]; then
        note "$name: $(wc -l <"$TMP/$name/extra") other file(s) lie in the folder, not part of the source:"
        cut -f2 "$TMP/$name/extra" | head -15 | sed 's/^/        /'
    fi
}

# ---- 2. coreboot -----------------------------------------------------------
say "1. coreboot source  ($TREE)"
head=$(git -C "$TREE" rev-parse HEAD)
branch=$(git -C "$TREE" rev-parse --abbrev-ref HEAD)
note "branch $branch, at ${head:0:12}"
{
    echo "# coreboot: branch $branch at $head"
    echo "# commits on top of $CB_BASE:"
    git -C "$TREE" log --format='%h %ad %an | %s' --date=short "$CB_BASE..HEAD" 2>&1
    echo "# changes not committed:"
    git -C "$TREE" status --short --ignore-submodules=all 2>&1
} >"$REPORT/coreboot-state.txt"
u=$(git -C "$TREE" status --short --ignore-submodules=all --untracked-files=no | wc -l)
if git -C "$TREE" merge-base --is-ancestor "$CB_BASE" HEAD 2>/dev/null; then
    note "$(git -C "$TREE" rev-list --count "$CB_BASE..HEAD") commit(s) on top of ${CB_BASE:0:12}, $u changed file(s) not committed"
else
    note "the pin ${CB_BASE:0:12} is not in this branch's history; $u changed file(s) not committed"
fi
# Which upstream commit does the branch really sit on?
cbase=$CB_BASE
for r in origin/main origin/master; do
    git -C "$TREE" rev-parse -q --verify "$r" >/dev/null 2>&1 || continue
    up=$(git -C "$TREE" merge-base HEAD "$r" 2>/dev/null) \
        || { note "could not work out which upstream commit the branch sits on; comparing against the pin"; break; }
    if [ "$up" = "$CB_BASE" ]; then
        good "branch sits on upstream commit ${CB_BASE:0:12}, the pin of this collection"
    else
        bad "branch sits on upstream commit ${up:0:12}, this collection pins ${CB_BASE:0:12}; comparing against yours"
        echo "# upstream commit under the branch: $up" >>"$REPORT/coreboot-state.txt"
        cbase=$up
    fi
    break
done
EXTRA_EXCLUDE=
compare "$TREE" "$cbase" "$HERE/coreboot" coreboot

git -C "$TREE" submodule status >"$REPORT/coreboot-submodules.txt" 2>&1
moved=$(grep -c '^+' "$REPORT/coreboot-submodules.txt")
if [ "$moved" -gt 0 ]; then
    note "$moved submodule(s) are not at the version upstream pins (see report/coreboot-submodules.txt):"
    grep '^+' "$REPORT/coreboot-submodules.txt" | awk '{print "        " $2 " at " substr($1,2,12)}'
else
    good "submodules in use are at the versions upstream pins"
fi

# ---- 3. EDK2 ---------------------------------------------------------------
say
say "2. EDK2 payload source  ($TREE/$EDK2_SUB)"
E=$TREE/$EDK2_SUB
if [ -d "$E/.git" ]; then
    ehead=$(git -C "$E" rev-parse HEAD)
    {
        echo "# edk2 checkout at $ehead"
        git -C "$E" log -1 --format='# %h %ad %an | %s' --date=short
        echo "# remote: $(git -C "$E" config remote.origin.url)"
        echo "# changes not committed:"
        git -C "$E" status --short --ignore-submodules=all 2>&1
    } >"$REPORT/edk2-state.txt"
    ebase=$EDK2_BASE
    if [ "$ehead" = "$EDK2_BASE" ]; then
        good "checkout is at ${EDK2_BASE:0:12}, the commit the patches sit on"
    elif git -C "$E" branch -r --contains "$ehead" 2>/dev/null | grep -q .; then
        # an upstream commit, but another one than this collection assumes
        bad "checkout is at upstream commit ${ehead:0:12}, this collection assumes ${EDK2_BASE:0:12}; comparing against yours"
        ebase=$ehead
    elif git -C "$E" merge-base --is-ancestor "$EDK2_BASE" "$ehead" 2>/dev/null; then
        note "checkout has $(git -C "$E" rev-list --count "$EDK2_BASE..$ehead") local commit(s) on top of ${EDK2_BASE:0:12}"
    else
        bad "checkout is at ${ehead:0:12}, which is neither upstream nor on top of ${EDK2_BASE:0:12}"
    fi
    # The coreboot build copies the boot logo over this tracked file.
    EXTRA_EXCLUDE=':(exclude)MdeModulePkg/Logo/Logo.bmp'
    compare "$E" "$ebase" "$HERE/edk2" edk2
    EXTRA_EXCLUDE=
else
    bad "no EDK2 checkout at $EDK2_SUB"
fi

# ---- 4. what the patches do not carry --------------------------------------
say
say "3. Configuration, layout and input files"
cfg=$TREE/.config
hashline() { # label file
    if [ -f "$2" ]; then
        printf '%-12s %s  %s bytes  %s\n' "$1" "$(sha256sum "$2" | cut -d' ' -f1)" "$(stat -c %s "$2")" "$2"
    else
        printf '%-12s missing: %s\n' "$1" "$2"
    fi
}
if [ -f "$cfg" ]; then
    cp "$cfg" "$REPORT/dot-config.txt"
    if [ -f "$TREE/defconfig" ]; then
        cp "$TREE/defconfig" "$REPORT/defconfig.txt"
        if cmp -s "$TREE/defconfig" "$HERE/defconfig"; then
            good "defconfig in the tree is the defconfig of this collection"
        else
            bad "defconfig in the tree differs from the defconfig here (copied to report/)"
        fi
    else
        bad "no file named defconfig in the tree"
    fi
    # kconfig drops a setting whose dependencies are not met, without an error
    lost=$(grep -vxFf "$cfg" "$HERE/defconfig")
    if [ -z "$lost" ]; then
        good ".config has every setting of the defconfig here"
    else
        bad ".config lacks $(printf '%s\n' "$lost" | wc -l) setting(s) of the defconfig here:"
        printf '%s\n' "$lost" | sed 's/^/        /'
    fi
    val() { sed -n "s/^CONFIG_$1=\"\\{0,1\\}\\([^\"]*\\)\"\\{0,1\\}\$/\\1/p" "$cfg" | head -1; }
    abs() { case "$1" in /*) echo "$1";; *) echo "$TREE/$1";; esac; }
    fmd=$(val FMDFILE)
    {
        echo "# sha256, size and path of the files the build takes in (the files themselves are not copied)"
        [ -n "$fmd" ] && hashline layout "$(abs "$fmd")"
        for k in IFD_BIN_PATH ME_BIN_PATH GBE_BIN_PATH; do
            v=$(val "$k"); [ -n "$v" ] && hashline "$k" "$(abs "$v")"
        done
        echo "# payload settings"
        grep -E '^CONFIG_EDK2_(REPOSITORY|TAG_OR_REV)=' "$cfg"
        echo "# ROM files"
        for r in "$TREE"/build/coreboot.rom "$TREE"/*.rom "$TREE"/../*.rom; do [ -f "$r" ] && hashline rom "$r"; done
        echo "# what build/ was made from"
        grep -hE 'COREBOOT_(VERSION|ORIGIN_GIT_REVISION|BUILD) ' "$TREE/build/build.h" 2>/dev/null
        echo "# compiler"
        for g in "$TREE"/util/crossgcc/xgcc/bin/x86_64-elf-gcc "$TREE"/util/crossgcc/xgcc/bin/i386-elf-gcc; do
            [ -x "$g" ] && { "$g" --version | head -1; break; }
        done
    } >"$REPORT/inputs.txt"
    if [ -n "$fmd" ] && [ -f "$(abs "$fmd")" ]; then
        if cmp -s "$(abs "$fmd")" "$HERE/t480s-locked.fmd"; then
            good "flash layout in use ($fmd) is the t480s-locked.fmd of this collection"
        else
            bad "flash layout in use ($fmd) differs from t480s-locked.fmd here"
            cp "$(abs "$fmd")" "$REPORT/layout-in-use.fmd"
        fi
    else
        bad "the configuration names no flash layout file, or the file is missing (CONFIG_FMDFILE=\"$fmd\")"
    fi
    rev=$(val EDK2_TAG_OR_REV)
    case "$rev" in
        origin/*|"") note "payload version is set as \"$rev\", a branch name that moves; the checkout stays where it is only while it has uncommitted changes" ;;
        *)           good "payload version is set as $rev" ;;
    esac
    [ -f "$TREE/build/coreboot.rom" ] && note "build/coreboot.rom is $(sha256sum "$TREE/build/coreboot.rom" | cut -c1-16)..."
else
    bad "no .config in the tree"
fi

say
if [ "$problems" -eq 0 ]; then
    say "RESULT: the tree matches this collection."
else
    say "RESULT: $problems point(s) marked DIFF above."
fi
say "Details are in $REPORT/ (no keys, no firmware files; .config holds folder names from this machine)."
exit $((problems > 0))
