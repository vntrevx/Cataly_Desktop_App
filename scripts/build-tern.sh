#!/bin/sh
# Build the complete desktop, not a plugin for the user's installed Tern.
set -eu
unset CDPATH
root=$(cd -P "$(dirname -- "$0")/.." && pwd)
fail() { printf '%s\n' "$*" >&2; exit 1; }
profile=release
if [ "${1-}" = --dev ]; then profile=dev; shift; fi
[ "$#" -eq 1 ] && [ -n "$1" ] || fail "Usage: $0 [--dev] NEW_DIRECTORY"
case $1 in /*) dest=$1 ;; *) dest=$PWD/$1 ;; esac
[ ! -e "$dest" ] && [ ! -L "$dest" ] || fail 'Choose an unused output directory.'
cd "$root"
upstream=$root/target/upstream
mkdir -p "$upstream"
# The SDK, plugin API and runtime now ship together at one revision.
read -r name revision tree < tern/sources.lock
[ "$name" = tern ] || fail 'Expected the Tern source pin.'
dir=$upstream/tern
if [ ! -d "$dir" ]; then
    git init -q "$dir"
    git -C "$dir" remote add origin https://github.com/stencil-hq/tern.git
    git -C "$dir" fetch --depth 1 origin "$revision"
    git -C "$dir" checkout -q --detach "$revision"
fi
[ "$(git -C "$dir" rev-parse HEAD)" = "$revision" ] &&
    [ "$(git -C "$dir" rev-parse 'HEAD^{tree}')" = "$tree" ] &&
    [ -z "$(git -C "$dir" status --porcelain --untracked-files=normal)" ] ||
    fail "Expected a clean pinned Tern checkout at $dir. Move local work aside before rebuilding."

# Build in an isolated source tree. Never patch the user's pinned checkout.
# A stable path keeps Cargo's fingerprints reusable. Acquire it exclusively
# before registering cleanup so we never remove an existing tree.
work=$upstream/tern-desktop-build
mkdir -m 700 "$work" || fail "Build directory in use: $work"
trap 'rm -rf -- "$work"' EXIT
trap 'exit 1' HUP INT TERM
git -C "$upstream/tern" archive HEAD --output="$work/source.tar"
tar -xf "$work/source.tar" -C "$work"
(cd "$work" && patch -f -F0 -p1 < "$root/tern/window-controls.patch" &&
    patch -f -F0 -p1 < "$root/tern/omp-offer.patch" &&
    patch -f -F0 -p1 < "$root/tern/linux-desktop.patch" &&
    patch -f -F0 -p1 < "$root/tern/workspace-drop.patch" &&
    cargo build --locked --profile "$profile" --target-dir "$upstream/tern/target" \
        -p tern --bin tern --no-default-features --features workplane,devtools)
rm -rf -- "$work"
trap - EXIT HUP INT TERM
cargo build --locked --profile "$profile" -p cataly-host -p cataly-tern --bin cataly-files --bin cataly-tern
out=$profile
if [ "$profile" = dev ]; then out=debug; fi
umask 022
stage=$(mktemp -d "${dest%/*}/.cataly.XXXXXXXX")
trap 'if [ -n "$stage" ]; then rm -rf -- "$stage"; fi' EXIT
trap 'exit 1' HUP INT TERM
mkdir -p "$stage/lib" "$stage/workspace/bin" "$stage/sdk"
cp "$upstream/tern/target/$out/tern" "$upstream/tern/LICENSE" "$upstream/tern/THIRD-PARTY-NOTICES.txt" "$stage/lib/"
# Fail closed on skew between the runtime's plugin API and the pinned SDK.
TERN_CONFIG_DIR="$stage/sdk" "$stage/lib/tern" plugin types "$stage/sdk"
cmp "$stage/sdk/tern.d.luau" "$dir/app/tern-plugins/types/tern.d.luau" || fail 'Incompatible Tern plugin SDK.'
cp "$dir/sdk/LICENSE" "$stage/lib/TERN-SDK-LICENSE"
cp tern/sources.lock tern/settings.json build/icon.png "$stage/lib/"
cp tern/cataly/*.luau tern/cataly/*.css tern/cataly/plugin.toml "$stage/workspace/"
cp "target/$out/cataly-tern" "target/$out/cataly-files" "$stage/workspace/bin/"
if command -v strip >/dev/null; then strip -S "$stage/lib/tern" "$stage/workspace/bin/"*; fi
cp tern/launch.sh "$stage/cataly"
chmod 755 "$stage/cataly"
[ ! -e "$dest" ] && [ ! -L "$dest" ] || fail 'Output directory already exists.'
if [ "$(uname -s)" = Linux ]; then
    . "$root/scripts/tern-linux-bundle.sh"
    cataly_bundle_seal "$stage" || fail 'Could not inventory the Cataly desktop bundle.'
    mv -T --no-clobber -- "$stage" "$dest"
else
    mv -n "$stage" "$dest"
fi
[ ! -e "$stage" ] || fail 'Could not publish desktop.'
stage=
printf 'Cataly: %s/cataly\n' "$dest"
