#!/bin/sh
# Exercise local Linux installation with synthetic bundles and no desktop services.
set -eu

fail() { printf '%s\n' "$*" >&2; exit 1; }

PATH=/usr/bin:/bin
LC_ALL=C
export PATH LC_ALL
unset CDPATH
umask 022
[ "$(uname -s)" = Linux ] || fail 'This check requires Linux.'
root=$(cd -P "$(dirname -- "$0")/.." && pwd -P)
tmp=$(realpath -e -- /tmp)
scratch=
cleanup() {
    code=$?
    trap - 0
    trap '' HUP INT TERM
    if [ -n "$scratch" ]; then rm -rf --one-file-system -- "$scratch" || exit 1; fi
    exit "$code"
}
trap cleanup 0
trap 'exit 1' HUP INT TERM
scratch=$(mktemp -d -- "$tmp/cataly-install-check.XXXXXXXXXX")

HOME="$scratch/home with spaces"
export HOME
bin=$scratch/bin
data=$HOME/data
config=$HOME/config
desktop=$HOME/Desktop
report=$scratch/installer.log
mkdir -p -- "$bin" "$data" "$config" "$desktop"
mkdir -m 700 -- "$HOME/runtime" "$HOME/tmp"

# Allow only filesystem, locking and inspection tools. In particular, gio and
# menu/database helpers cannot reach the real desktop even if installed.
for tool in awk cat chmod cmp cp dirname find flock grep id ln mkdir mktemp \
    mountpoint mv readlink realpath rm sed sha256sum sort stat; do
    executable=$(command -v "$tool") || fail "Required Linux tool is missing: $tool"
    ln -s -- "$executable" "$bin/$tool"
done
cat > "$bin/xdg-user-dir" <<'EOF'
#!/bin/sh
[ "$#" -eq 1 ] && [ "$1" = DESKTOP ] || exit 1
printf '%s\n' "$XDG_DESKTOP_DIR"
EOF
chmod 755 -- "$bin/xdg-user-dir"

isolated() {
    env -i HOME="$HOME" PATH="$bin" LC_ALL=C TMPDIR="$HOME/tmp" \
        XDG_DATA_HOME="$data" XDG_CONFIG_HOME="$config" XDG_DESKTOP_DIR="$desktop" \
        XDG_CACHE_HOME="$HOME/cache" XDG_STATE_HOME="$HOME/state" \
        XDG_DATA_DIRS="$HOME/system-data" XDG_CONFIG_DIRS="$HOME/system-config" \
        XDG_RUNTIME_DIR="$HOME/runtime" DBUS_SESSION_BUS_ADDRESS="unix:path=$scratch/no-bus" \
        DBUS_SYSTEM_BUS_ADDRESS="unix:path=$scratch/no-bus" "$@"
}
installer() { isolated /bin/sh "$root/scripts/register-tern-linux.sh" "$@"; }
seal_bundle() {
    isolated /bin/sh -ec '. "$1"; cataly_bundle_seal "$2"' sh \
        "$root/scripts/tern-linux-bundle.sh" "$1"
}

cd -- "$HOME"

make_bundle() (
    bundle=$1 version=$2 kind=$3
    mode=755 host=cataly-host
    if [ "$kind" = legacy ]; then umask 002; mode=775; fi
    mkdir -p -- "$bundle/lib" "$bundle/sdk" "$bundle/workspace/bin"
    if [ "$kind" = legacy ]; then chmod 700 -- "$bundle"; fi
    for path in lib/LICENSE lib/THIRD-PARTY-NOTICES.txt lib/TERN-SDK-LICENSE \
        lib/sources.lock lib/settings.json lib/icon.png sdk/tern.d.luau \
        workspace/ui.luau workspace/window.luau; do
        printf 'Fixture %s: %s\n' "$version" "$path" > "$bundle/$path"
    done
    if [ "$kind" != legacy ]; then
        live=
        if [ "$kind" = files ] || [ "$kind" = single ]; then
            live='inspector.luau inspector.css scope.luau'
            host=cataly-files
            if [ "$kind" = single ]; then
                live="$live chooser.luau"
                host=
            fi
        fi
        for name in activity.luau canvas.luau chat.luau composer.luau desktop.luau \
            files.luau panels.luau picker.luau picker_session.luau picker_ui.luau \
            projects.luau results.luau symbols.luau halo.css panels.css picker.css results.css $live; do
            printf 'Fixture %s: workspace/%s\n' "$version" "$name" > "$bundle/workspace/$name"
        done
    fi
    printf 'version = "%s"\n' "$version" > "$bundle/workspace/plugin.toml"
    for path in cataly lib/tern workspace/bin/cataly-tern ${host:+workspace/bin/$host}; do
        cat > "$bundle/$path" <<EOF
#!/bin/sh
# Synthetic $path for $version; this must never be launched.
: > "\$HOME/unexpected-launch"
exit 97
EOF
        chmod "$mode" -- "$bundle/$path"
    done
)

add_voice() (
    workspace=$1/workspace
    shift
    for module in voice.luau voice_ui.luau dictation.luau omp_input.luau; do
        printf 'Fixture: %s\n' "$module" > "$workspace/$module"
    done
    for preset in "$@"; do
        printf '{}\n' > "$workspace/$preset"
        chmod 444 "$workspace/$preset"
    done
)

require_modules() (
    bundle=$1
    shift
    for module in "$@"; do
        mv -- "$bundle/workspace/$module" "$HOME/withheld"
        if seal_bundle "$bundle"; then fail "Sealing accepted a bundle without $module."; fi
        [ ! -e "$bundle/${proof##*/}" ] && [ ! -L "$bundle/${proof##*/}" ] ||
            fail 'Sealing an incomplete bundle left a manifest behind.'
        mv -- "$HOME/withheld" "$bundle/workspace/$module"
    done
)

# Record paths, types, modes, symlink targets, inode identities and file bytes.
# This detects both partial writes and replacements during refused operations.
tree_state() (
    entries=$(find "$@" -printf '%p\t%y\t%m\t%D:%i\t%l\n') || exit 1
    contents=$(find "$@" -type f -exec sha256sum -- {} +) || exit 1
    printf '%s\n%s\n' "$entries" "$contents" | sort
)

expect_output() (
    expected=$1
    shift
    if ! "$@" > "$report" 2>&1 || ! grep -Fxq -- "$expected" "$report"; then
        cat "$report" >&2
        fail "Expected '$expected' from $*."
    fi
)

reject_unchanged() (
    reason=$1
    shift
    before=$(tree_state "$HOME")
    if installer "$@" > "$report" 2>&1 || ! grep -Fq -- "$reason" "$report"; then
        cat "$report" >&2
        fail "Expected installer $* to refuse with '$reason'."
    fi
    [ "$(tree_state "$HOME")" = "$before" ] || fail "Refused installer $* changed the fixture."
)

id=io.github.vntrevx.Cataly
app=$HOME/.local/share/cataly-desktop
wrapper=$HOME/.local/bin/cataly-desktop
menu=$data/applications/$id.desktop
shortcut=$desktop/Cataly.desktop
proof=$app/.cataly-bundle
receipt=$app/.cataly-install
cli=$HOME/.local/bin/cataly
profile=$config/$id
dev_profile=$config/cataly-desktop
sources=$HOME/sources
reference=$sources/legacy
mismatch=$sources/legacy-mismatch
update=$sources/files
stock=$sources/current
mixed=$sources/mixed
saved_wrapper=$HOME/saved-wrapper

check_launchers() {
    [ -x "$wrapper" ] && [ -x "$shortcut" ] || fail 'Registration did not install executable launchers.'
    cmp -s -- "$menu" "$shortcut" || fail 'The menu entry and desktop shortcut differ.'
    grep -Fxq -- "Exec=\"$wrapper\"" "$menu" || fail 'The desktop entry does not launch the installed wrapper.'
}

check_kept() {
    [ "$(tree_state "$profile" "$dev_profile" "$cli" "$sources")" = "$kept" ] ||
        fail 'An install operation modified a profile, the standalone CLI or a source bundle.'
}

make_bundle "$app" 0.1.0 legacy
mkdir -p -- "$sources" "${cli%/*}" "$profile/sessions" "$dev_profile"
cp -pR -- "$app" "$reference"
cp -pR -- "$reference" "$mismatch"
printf 'Different legacy payload with the same version\n' > "$mismatch/workspace/ui.luau"
previous=$sources/previous
make_bundle "$previous" 0.2.0 previous
seal_bundle "$previous"
make_bundle "$update" 0.3.0 files
cp -p -- "$previous/workspace/bin/cataly-host" "$update/workspace/bin/"
if seal_bundle "$update"; then fail 'Sealing accepted two different host executables.'; fi
rm -- "$update/workspace/bin/cataly-host"
require_modules "$update" results.luau inspector.luau inspector.css scope.luau bin/cataly-files
seal_bundle "$update"
chooser=$sources/chooser
make_bundle "$chooser" 0.3.1 single
seal_bundle "$chooser"
single=$sources/single
make_bundle "$single" 0.3.1 single
add_voice "$single" dictation-ko.json
for name in cataly-files cataly-host; do
    cp -p -- "$update/workspace/bin/cataly-files" "$single/workspace/bin/$name"
    if seal_bundle "$single"; then fail "Sealing accepted obsolete $name."; fi
    rm -- "$single/workspace/bin/$name"
done
require_modules "$single" bin/cataly-tern chooser.luau voice.luau voice_ui.luau dictation.luau dictation-ko.json omp_input.luau
stream=$sources/stream
make_bundle "$stream" 0.3.2 single
add_voice "$stream" dictation-ko.json dictation-ko-stream.json
cp -p -- "$stream/workspace/dictation-ko-stream.json" "$single/workspace/"
if seal_bundle "$single"; then fail 'Sealing accepted two presets in 0.3.1.'; fi
rm -f -- "$single/workspace/dictation-ko-stream.json"
seal_bundle "$single"
require_modules "$stream" dictation-ko.json dictation-ko-stream.json
for preset in "$stream/workspace/"*.json; do
    chmod 644 "$preset"
    if seal_bundle "$stream"; then fail "Sealing accepted a writable $preset."; fi
    chmod 444 "$preset"
done
seal_bundle "$stream"
make_bundle "$stock" 0.3.3 single
if seal_bundle "$stock"; then fail 'Sealing accepted 0.3.3 without voice support.'; fi
add_voice "$stock"
require_modules "$stock" chooser.luau voice.luau voice_ui.luau dictation.luau omp_input.luau
for preset in "$stream/workspace/"*.json; do
    cp -p -- "$preset" "$stock/workspace/"
    if seal_bundle "$stock"; then fail "Sealing accepted ${preset##*/} in 0.3.3."; fi
    rm -f -- "$stock/workspace/${preset##*/}"
done
cp -p -- "$stream/workspace/"*.json "$stock/workspace/"
if seal_bundle "$stock"; then fail 'Sealing accepted both legacy presets in 0.3.3.'; fi
rm -f -- "$stock/workspace/"*.json
seal_bundle "$stock"
control=$sources/control
make_bundle "$control" 0.4.0 single
add_voice "$control"
for module in projection.luau observation.luau proof.luau proof_ui.luau attention.luau \
    attention_ui.luau instructions.luau queue.luau reservation.luau control_ui.luau \
    control.css briefing.luau briefing_ui.luau briefing.css; do
    printf 'Fixture: %s\n' "$module" > "$control/workspace/$module"
done
require_modules "$control" queue.luau reservation.luau briefing.css attention_ui.luau proof.luau
seal_bundle "$control"
cp -pR -- "$update" "$mixed"
cp -- "$reference/workspace/ui.luau" "$mixed/workspace/ui.luau"
printf 'Fake saved session\n' > "$profile/sessions/kept"
printf 'Fake development settings\n' > "$dev_profile/settings.json"
printf '#!/bin/sh\nexit 96\n' > "$cli"
chmod 755 -- "$cli"
kept=$(tree_state "$profile" "$dev_profile" "$cli" "$sources")

expect_output 'Registered Cataly:' installer
check_launchers
[ ! -e "$proof" ] && [ ! -e "$receipt" ] || fail 'Bare legacy registration granted ownership.'
reject_unchanged 'not identical' --adopt "$mismatch"
cp -p -- "$wrapper" "$saved_wrapper"
printf '\n# Locally edited classic wrapper\n' >> "$wrapper"
reject_unchanged 'Legacy launchers differ' --adopt "$reference"
cat "$saved_wrapper" > "$wrapper"

classic_entries=$(tree_state "$menu" "$shortcut")
expect_output 'Registered Cataly:' installer --adopt "$reference"
[ "$(tree_state "$menu" "$shortcut")" = "$classic_entries" ] || fail 'Adoption replaced classic desktop entries.'
[ "$(stat -c %a -- "$app")" = 700 ] && [ "$(stat -c %a -- "$app/lib/tern")" = 775 ] ||
    fail 'Adoption changed the private legacy bundle modes.'
expect_output 'Cataly 0.1.0 (idle)' installer --status

# Hold a real shared lock on the directory inode without running a launcher or
# daemon. Mutations must refuse immediately and leave the install untouched.
(
    exec 7<"$app"
    flock -sn 7 || fail 'Could not hold the shared fixture lock.'
    reject_unchanged 'active or installation is busy' --update "$update" 7<&-
    reject_unchanged 'active or installation is busy' --uninstall 7<&-
)

reject_unchanged 'Update bundle files do not match' --update "$mixed"
expect_output 'Updated Cataly to 0.2.0.' installer --update "$previous"
expect_output 'Cataly 0.2.0' installer --version
expect_output 'Updated Cataly to 0.3.0.' installer --update "$update"
expect_output 'Cataly 0.3.0' installer --version
diff -r --exclude="${receipt##*/}" -- "$update" "$app"
expect_output 'Updated Cataly to 0.3.1.' installer --update "$chooser"
diff -r --exclude="${receipt##*/}" -- "$chooser" "$app"
expect_output 'Updated Cataly to 0.3.1.' installer --update "$single"
expect_output 'Cataly 0.3.1' installer --version
diff -r --exclude="${receipt##*/}" -- "$single" "$app"
expect_output 'Updated Cataly to 0.3.2.' installer --update "$stream"
expect_output 'Cataly 0.3.2' installer --version
diff -r --exclude="${receipt##*/}" -- "$stream" "$app"
expect_output 'Updated Cataly to 0.3.3.' installer --update "$stock"
expect_output 'Cataly 0.3.3' installer --version
diff -r --exclude="${receipt##*/}" -- "$stock" "$app"
expect_output 'Updated Cataly to 0.4.0.' installer --update "$control"
expect_output 'Cataly 0.4.0' installer --version
diff -r --exclude="${receipt##*/}" -- "$control" "$app"
check_launchers
check_kept

cp -p -- "$wrapper" "$saved_wrapper"
printf '\n# Locally edited managed wrapper\n' >> "$wrapper"
reject_unchanged 'launchers or bundle manifest differ' --uninstall
cat "$saved_wrapper" > "$wrapper"
mv -f -- "$wrapper" "$saved_wrapper"
ln -s -- "$saved_wrapper" "$wrapper"
reject_unchanged 'Symbolic links are not supported' --uninstall
rm -- "$wrapper"
mv -- "$saved_wrapper" "$wrapper"
cp -- "$reference/workspace/window.luau" "$app/workspace/window.luau"
reject_unchanged 'Installed bundle files differ' --uninstall
cp -- "$control/workspace/window.luau" "$app/workspace/window.luau"

expect_output 'Removed Cataly desktop. Profiles, sessions and CLI were kept.' installer --uninstall
for path in "$app" "$wrapper" "$menu" "$shortcut"; do
    [ ! -e "$path" ] && [ ! -L "$path" ] || fail "Uninstall left $path behind."
done
expect_output 'Cataly is not installed.' installer --status
check_kept

# A fresh sealed build can be registered directly; no legacy adoption needed.
cp -pR -- "$update" "$app"
expect_output 'Registered Cataly:' installer
check_launchers
expect_output 'Cataly 0.3.0 (idle)' installer --status
expect_output 'Cataly 0.3.0' isolated /bin/sh "$wrapper" --version
mv -- "$app/workspace/results.luau" "$HOME/results.luau"
reject_unchanged 'Installed bundle files differ' --uninstall
mv -- "$HOME/results.luau" "$app/workspace/results.luau"
expect_output 'Cataly 0.3.0' installer --version
check_kept
[ ! -e "$HOME/unexpected-launch" ] || fail 'A bundle executable was invoked.'
[ -z "$(find "$HOME" -name '.cataly.*' -print)" ] || fail 'Installation left staging files behind.'
printf 'Passed isolated Linux Tern installation checks.\n'
