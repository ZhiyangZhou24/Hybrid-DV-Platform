#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
rev=$(git rev-parse :third_party/qemu)
test "$(git -C third_party/qemu rev-parse HEAD)" = "$rev" || { echo 'Initialize pinned submodules first' >&2; exit 1; }
mkdir -p build
if [[ ! -e build/shared && ! -L build/shared ]]; then ln -s ../shared build/shared; fi
[[ build/shared -ef shared ]] || { echo 'Unexpected build/shared' >&2; exit 1; }
dest=build/qemu
if [[ ! -e $dest && ! -L $dest ]]; then
    git clone --quiet --shared --no-checkout third_party/qemu "$dest"
    git -C "$dest" checkout --quiet --detach "$rev"
fi
[[ -d $dest/.git && ! -L $dest && $(git -C "$dest" rev-parse HEAD) = "$rev" ]] || { echo 'Preserve existing build/qemu and move it aside first' >&2; exit 1; }
patch="$PWD/patches/qemu.patch"
if ! git -C "$dest" apply --reverse --check "$patch" 2>/dev/null; then
    git -C "$dest" apply --check "$patch"
    git -C "$dest" apply "$patch"
fi
for f in hw/misc/bridge_{abi.h,client.c,client.h} include/hw/misc/bridge_{abi.h,client.h}; do
    [[ $dest/$f -ef shared/${f##*/} ]] || exit 1
done
echo "QEMU ready at $dest ($rev)"
