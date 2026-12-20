#!/bin/sh
set -eu

die() { printf '%s\n' "$*" >&2; exit 1; }
usage() {
    cat <<EOF
Usage: $0 [COMMAND]
  (no arguments)     Register the bundle in ~/.local/share/cataly-desktop.
  --version          Print the verified installed Cataly version.
  --status           Verify the install and show whether it is active.
  --update BUNDLE    Replace a verified install with a local bundle built
                     by scripts/build-tern.sh. The source bundle is kept.
  --uninstall        Remove the verified app, wrapper, app-menu entry and
                     desktop shortcut. Keep Cataly profiles, sessions and CLI.
  --adopt BUNDLE     Verify a legacy install against an identical, trusted
                     local bundle before enabling update/removal. If it was
                     registered, run from the same checkout path as before.
  --help, -h         Show this help.

Close Cataly and finish any work before changing an install. If necessary,
stop only its dedicated daemon: ~/.local/bin/cataly-desktop daemon stop
EOF
}

action=${1:-register}
case $action:$# in
    register:0|--version:1|--status:1|--uninstall:1) ;;
    --update:2|--adopt:2) [ -n "$2" ] || die 'Specify a local bundle directory.' ;;
    --help:1|-h:1) usage; exit 0 ;;
    *) usage >&2; exit 1 ;;
esac

unset CDPATH
root=$(cd -P "$(dirname -- "$0")/.." && printf '%s/' "$PWD")
root=${root%/}
. "$root/scripts/tern-linux-bundle.sh"

has_path() { [ -e "$1" ] || [ -L "$1" ]; }
file_id() { stat -c '%d:%i' -- "$1" 2>/dev/null; }

safe_path() (
    case $1 in /*) ;; *) die "Expected an absolute path: $1" ;; esac
    case $1 in *'
'*) die 'Newlines in installation paths are not supported.' ;; esac
    clean=$(realpath -ms -- "$1") || exit 1
    resolved=$(realpath -m -- "$1") || exit 1
    [ "$clean" = "$resolved" ] || die "Symbolic links are not supported: $1"
    component=$clean
    while [ -n "$component" ]; do
        [ ! -L "$component" ] || die "Symbolic links are not supported: $component"
        component=${component%/*}
    done
    printf '%s\n' "$clean"
)

# Compare normalized paths and, if both exist, their filesystem identities.
disjoint() {
    case $1/ in "$2/"*) die "Overlapping targets: $1 and $2" ;; esac
    case $2/ in "$1/"*) die "Overlapping targets: $1 and $2" ;; esac
    if first=$(file_id "$1") && second=$(file_id "$2") && [ "$first" = "$second" ]; then
        die "Duplicate targets: $1 and $2"
    fi
}

id=io.github.vntrevx.Cataly
home=$(safe_path "${HOME-}")
[ "$home" != / ] || die 'HOME must not be the root directory.'
app=$(safe_path "$home/.local/share/cataly-desktop")
icon=$app/lib/icon.png
data=$(safe_path "${XDG_DATA_HOME:-$home/.local/share}")
config=$(safe_path "${XDG_CONFIG_HOME:-$home/.config}")
desktop=$(xdg-user-dir DESKTOP) || die 'Could not resolve the XDG desktop directory.'
desktop=$(safe_path "$desktop")
[ "$data" != / ] && [ "$desktop" != / ] && [ "$config" != / ] ||
    die 'XDG directories must not be the root directory.'
wrapper=$(safe_path "$home/.local/bin/cataly-desktop")
menu=$(safe_path "$data/applications/$id.desktop")
shortcut=$(safe_path "$desktop/Cataly.desktop")
proof=$app/$cataly_bundle_manifest
receipt=$app/$cataly_install_receipt
for path in "$wrapper" "$menu" "$shortcut"; do
    disjoint "$app" "$path"
done
disjoint "$wrapper" "$menu"
disjoint "$wrapper" "$shortcut"
disjoint "$menu" "$shortcut"
for profile in "$config/$id" "$config/cataly-desktop"; do
    for path in "$app" "$wrapper" "$menu" "$shortcut"; do
        disjoint "$path" "$profile"
    done
done

if [ "$action" = --status ] && ! has_path "$app" && ! has_path "$wrapper" &&
    ! has_path "$menu" && ! has_path "$shortcut"; then
    printf 'Cataly is not installed.\n'
    exit 0
fi

[ -d "$app" ] && [ -O "$app" ] || die "Expected an owned bundle at $app. Build it with scripts/build-tern.sh first."

# Lock the directory itself (no persistent lockfile). The installed wrapper
# takes a shared lock and checks the same inode before entering the launcher.
exec 9<"$app"
app_id=$(stat -Lc '%d:%i' /proc/self/fd/9) || die 'Could not identify the Cataly app directory.'
same_app() { [ "$(file_id "$app")" = "$app_id" ] || die 'The Cataly app directory changed; retry after the other operation finishes.'; }
case $action in
    --version|--status) flock -sn 9 || die 'Cataly installation is busy.' ;;
    *) flock -xn 9 || die 'Cataly is active or installation is busy.' ;;
esac
same_app

separate_default_daemon() (
    profile=$config/cataly-desktop
    link=$profile/plugins/cataly.path
    [ "$(safe_path "$link" 2>/dev/null)" = "$link" ] &&
        [ -O "$profile" ] && [ -f "$link" ] && [ -O "$link" ] || exit 1
    workspace=$(cat -- "$link") || exit 1
    case $workspace in /*/workspace) ;; *) exit 1 ;; esac
    [ "$(safe_path "$workspace" 2>/dev/null)" = "$workspace" ] &&
        [ -d "$workspace" ] && [ -O "$workspace" ] || exit 1
    other_app=${workspace%/workspace}
    disjoint "$app" "$other_app" 2>/dev/null
    disjoint "$app/workspace" "$workspace" 2>/dev/null
    tern=$other_app/lib/tern
    [ "$(safe_path "$tern" 2>/dev/null)" = "$tern" ] &&
        [ -f "$tern" ] && [ -O "$tern" ] && [ -x "$tern" ] || exit 1
    disjoint "$app/lib/tern" "$tern" 2>/dev/null

    # Attribute the listener to the separate workspace's actual Tern
    # process. A stale or edited profile pointer alone is not proof.
    for process in /proc/[0-9]*; do
        [ -O "$process" ] && [ "$(readlink -- "$process/exe" 2>/dev/null)" = "$tern" ] || continue
        for fd in "$process"/fd/*; do
            if [ "$(readlink -- "$fd" 2>/dev/null)" = "socket:[$1]" ]; then exit 0; fi
        done
    done
    exit 1
)

active() {
    # Also detect direct launcher invocations and detached daemons that did
    # not inherit the wrapper's lock. A stale socket file is not activity.
    for process in /proc/[0-9]*; do
        [ -O "$process" ] || continue
        executable=$(readlink -- "$process/exe" 2>/dev/null) || executable=
        case $executable in
            "$app/"*) return 0 ;;
            */sh|*/dash|*/bash|*/busybox)
                if grep -zFxq -e "$wrapper" -e "$app/cataly" -e "$app/lib/tern" \
                    -- "$process/cmdline" 2>/dev/null; then return 0; fi ;;
        esac
    done
    socket=$(CATALY_REGISTERED_SOCKET=$config/$id/daemon.sock \
        CATALY_DEFAULT_SOCKET=$config/cataly-desktop/daemon.sock \
        awk 'NR > 1 {
            inode = $7
            listening = ($4 == "00010000" && $5 == "0001")
            for (i = 0; i < 7; i++) sub(/^[^ \t]+[ \t]+/, "")
            if ($0 == ENVIRON["CATALY_REGISTERED_SOCKET"]) registered = 1
            if ($0 == ENVIRON["CATALY_DEFAULT_SOCKET"]) {
                default_seen = 1
                if (listening) { listeners++; owner = inode }
            }
        } END {
            if (registered || (default_seen && listeners != 1)) print "unknown"
            else if (default_seen) print owner
        }' /proc/net/unix) || die 'Could not inspect local daemon activity.'
    case $socket in
        '') return 1 ;;
        unknown) return 0 ;;
        *) if separate_default_daemon "$socket"; then return 1; else return 0; fi ;;
    esac
}

require_idle() {
    if active; then die 'Cataly is active. Close its windows and stop its dedicated daemon first.'; fi
}

# Fingerprint only regular, unaliased files owned by this uid.
entry() (
    [ -f "$1" ] && [ ! -L "$1" ] && [ -O "$1" ] &&
        [ "$(stat -c '%h:%a' -- "$1")" = "1:$2" ] || exit 1
    code=0
    mountpoint -q -- "$1" || code=$?
    [ "$code" -eq 32 ] || exit 1
    digest=$(sha256sum < "$1") || exit 1
    printf '%s %s\n' "${digest%% *}" "$3"
)

receipt_contents() (
    printf 'cataly-linux-install-v1\n'
    entry "$1" 644 "$proof" && entry "$2" 755 "$wrapper" &&
        entry "$3" 644 "$menu" && entry "$4" 755 "$shortcut"
)

snapshot_tree() (
    # Record change times too: a restored mtime must not conceal an edit.
    paths=$(cd -- "$app" && find . -maxdepth 4 -printf '%p %D:%i:%m:%U:%n:%s:%T@:%C@\n') || exit 1
    printf '%s\n' "$paths" | LC_ALL=C sort
)
snapshot_install() {
    snapshot_tree && stat -c '%d:%i:%a:%u:%h:%s:%y:%z %n' -- "$wrapper" "$menu" "$shortcut"
}
same_snapshot() {
    current=$("$1") && [ "$current" = "$snapshot" ] ||
        die 'Install files changed during verification or staging; nothing was replaced.'
}

verify_install() {
    entry "$receipt" 600 "$receipt" >/dev/null ||
        die 'No valid ownership receipt. For a legacy install, see --adopt in --help.'
    snapshot=$(snapshot_install) || die 'Install files are missing or unreadable.'
    registered=$(receipt_contents "$proof" "$wrapper" "$menu" "$shortcut") &&
        printf '%s\n' "$registered" | cmp -s -- - "$receipt" ||
        die 'Install paths, launchers or bundle manifest differ from the ownership receipt.'
    cataly_bundle_verify "$app" installed ||
        die 'Installed bundle files differ from the manifest; nothing was changed.'
    same_snapshot snapshot_install
}

bundle_version() { sed -n '2p' "$1"; }

case $action in
    --version|--status)
        verify_install
        version=$(bundle_version "$proof")
        if [ "$action" = --version ]; then
            printf 'Cataly %s\n' "$version"
        else
            state=idle
            if active; then state=active; fi
            printf 'Cataly %s (%s)\n  %s\n  %s\n  %s\n  %s\n' "$version" "$state" \
                "$app" "$wrapper" "$menu" "$shortcut"
        fi
        exit 0
        ;;
esac

case $action in
    --update|--adopt)
        case $2 in /*) source=$2 ;; *) source=$PWD/$2 ;; esac
        source=$(safe_path "$source")
        disjoint "$app" "$source"
        for path in "$wrapper" "$menu" "$shortcut" "$config/$id" "$config/cataly-desktop"; do
            disjoint "$path" "$source"
        done
        [ -d "$source" ] || die "Expected a bundle directory: $source"
        ;;
esac
require_idle

# All staging is private and beside the destination, so moves are renames.
# A rollback never displaces an unexpected file at a destination.
move_new() {
    mv -T --no-clobber -- "$1" "$2" && ! has_path "$1"
}
private_stage() { mktemp -d -- "${1%/*}/.cataly.XXXXXXXXXX"; }

app_stage= wrapper_stage= menu_stage= shortcut_stage= new_app_id= committed=no
rollback_file() {
    [ -n "$1" ] || return 0
    if staged_id=$(file_id "$1/new") && [ "$staged_id" = "$(file_id "$2")" ]; then
        rm -- "$2" || return 1
    fi
    if has_path "$1/old"; then move_new "$1/old" "$2" || return 1; fi
}
cleanup() {
    result=$?
    trap - 0
    trap '' HUP INT TERM
    failed=no
    if [ "$committed" = no ]; then
        if [ -n "$new_app_id" ] && [ "$(file_id "$app")" = "$new_app_id" ]; then
            move_new "$app" "$app_stage/new" || failed=yes
        fi
        if [ -n "$app_stage" ] && has_path "$app_stage/old"; then
            move_new "$app_stage/old" "$app" || failed=yes
        fi
        if [ -n "$app_stage" ]; then
            for name in "$cataly_install_receipt" "$cataly_bundle_manifest"; do
                if staged_id=$(file_id "$app_stage/$name") &&
                    [ "$staged_id" = "$(file_id "$app/$name")" ]; then
                    rm -- "$app/$name" || failed=yes
                fi
            done
        fi
        rollback_file "$shortcut_stage" "$shortcut" || failed=yes
        rollback_file "$menu_stage" "$menu" || failed=yes
        rollback_file "$wrapper_stage" "$wrapper" || failed=yes
    fi
    for stage in "$app_stage" "$wrapper_stage" "$menu_stage" "$shortcut_stage"; do
        [ -n "$stage" ] || continue
        if [ "$failed" = yes ]; then
            printf 'Rollback incomplete; preserved staging at %s\n' "$stage" >&2
        else
            rm -rf --one-file-system -- "$stage" || result=1
        fi
    done
    [ "$failed" = no ] || result=1
    exit "$result"
}
trap cleanup 0
trap 'exit 1' HUP INT TERM

shell_word() {
    printf "'"
    printf '%s' "$1" | LC_ALL=C sed -z "s/'/'\\\\''/g" || return
    printf "'"
}

emit_wrapper() (
    project=$(shell_word "$root")
    launcher=$(shell_word "$app/cataly")
    cat <<'EOF'
#!/bin/sh
set -eu
EOF
    if [ "$1" = managed ]; then
        app_word=$(shell_word "$app")
        cat <<EOF
app=$app_word
if [ -L "\$app" ] || [ ! -d "\$app" ]; then
    printf '%s\n' 'Cataly is not installed.' >&2
    exit 1
fi
exec 9<"\$app"
if ! flock -sn 9 ||
    [ "\$(stat -Lc '%d:%i' /proc/self/fd/9)" != "\$(stat -c '%d:%i' -- "\$app")" ]; then
    printf '%s\n' 'Cataly installation is busy.' >&2
    exit 1
fi
if [ "\$#" -eq 1 ] && [ "\$1" = --version ]; then
    proof="\$app/$cataly_bundle_manifest"
    digest=\$(sha256sum < "\$proof")
    if [ "\$(sed -n '2p' "\$app/$cataly_install_receipt")" != "\${digest%% *} \$proof" ]; then
        printf '%s\n' 'Cataly bundle manifest differs from the ownership receipt.' >&2
        exit 1
    fi
    version=\$(sed -n '2p' "\$proof")
    printf 'Cataly %s\n' "\$version"
    exit 0
fi
EOF
    fi
    cat <<EOF
export CATALY_PROFILE="\${XDG_CONFIG_HOME:-\$HOME/.config}/$id"
if [ "\$#" -eq 0 ]; then
    project=$project
    [ -d "\$project" ] || project=\$HOME
    set -- --dir "\$project"
fi
exec $launcher "\$@"
EOF
)

# Exec quoting is applied before desktop-entry value escaping.
desktop_value() { LC_ALL=C sed -z "$@" -e 's/\\/\\\\/g; s/\n/\\n/g; s/\r/\\r/g; s/\t/\\t/g'; }
emit_desktop() (
    exec_value=$(printf '%s' "$wrapper" | desktop_value -e 's/["`$\\]/\\&/g; s/%/%%/g')
    try_value=$(printf '%s' "$wrapper" | desktop_value)
    icon_value=$(printf '%s' "$icon" | desktop_value)
    cat <<EOF
[Desktop Entry]
Type=Application
Name=Cataly
Comment=Delegate coding tasks and review changes
Comment[ko]=코딩 작업을 맡기고 변경 사항을 검토합니다
Keywords=AI;Coding;Development;카탈리;
Keywords[ko]=카탈리;AI;코딩;개발;
Exec="$exec_value"
TryExec=$try_value
Icon=$icon_value
StartupWMClass=$id
Terminal=false
StartupNotify=false
Categories=Development;IDE;
EOF
)

write_receipt() (
    destination=$1
    shift
    umask 077
    receipt_contents "$@" > "$destination" && chmod 0600 -- "$destination"
)

case $action in
    --update)
        verify_install
        [ -f "$source/$cataly_bundle_manifest" ] && [ ! -L "$source/$cataly_bundle_manifest" ] ||
            die 'Update requires a bundle manifest. Rebuild with scripts/build-tern.sh.'
        cataly_bundle_paths "$source" sealed >/dev/null || die 'Unsafe update bundle contents.'
        app_stage=$(private_stage "$app")
        cp -RP --preserve=mode,timestamps --one-file-system --reflink=auto -- "$source" "$app_stage/new"
        cataly_bundle_verify "$app_stage/new" sealed ||
            die 'Update bundle files do not match the build manifest.'
        if cmp -s -- "$proof" "$app_stage/new/$cataly_bundle_manifest"; then
            same_snapshot snapshot_install
            printf 'Cataly %s is already installed.\n' "$(bundle_version "$proof")"
            exit 0
        fi
        write_receipt "$app_stage/new/$cataly_install_receipt" \
            "$app_stage/new/$cataly_bundle_manifest" "$wrapper" "$menu" "$shortcut"
        version=$(bundle_version "$app_stage/new/$cataly_bundle_manifest")
        exec 8<"$app_stage/new"
        flock -xn 8 || die 'Could not lock the staged Cataly app.'
        new_app_id=$(file_id "$app_stage/new")
        require_idle
        same_app
        same_snapshot snapshot_install
        move_new "$app" "$app_stage/old" || die 'Could not stage the installed app for rollback.'
        move_new "$app_stage/new" "$app" || die 'Could not publish the updated app.'
        committed=yes
        printf 'Updated Cataly to %s.\n' "$version"
        ;;
    --uninstall)
        verify_install
        app_stage=$(private_stage "$app")
        wrapper_stage=$(private_stage "$wrapper")
        menu_stage=$(private_stage "$menu")
        shortcut_stage=$(private_stage "$shortcut")
        require_idle
        same_app
        same_snapshot snapshot_install
        move_new "$app" "$app_stage/old" || die 'Could not stage the installed app for removal.'
        move_new "$wrapper" "$wrapper_stage/old" || die 'Could not stage the wrapper for removal.'
        move_new "$menu" "$menu_stage/old" || die 'Could not stage the menu entry for removal.'
        move_new "$shortcut" "$shortcut_stage/old" || die 'Could not stage the shortcut for removal.'
        committed=yes
        printf 'Removed Cataly desktop. Profiles, sessions and CLI were kept.\n'
        ;;
    register|--adopt)
        if has_path "$receipt"; then die "Ownership receipt already exists: $receipt"; fi
        existing=no
        for path in "$wrapper" "$menu" "$shortcut"; do
            if has_path "$path"; then
                [ "$action" = --adopt ] || die "Already exists: $path"
                existing=yes
            fi
        done

        snapshot_fn=snapshot_tree
        if [ "$existing" = yes ]; then snapshot_fn=snapshot_install; fi
        snapshot=$("$snapshot_fn") || die 'Install files are missing or unreadable.'

        kind=managed
        if has_path "$proof"; then
            cataly_bundle_verify "$app" sealed || die 'Installed bundle does not match the build manifest.'
        elif [ "$action" = register ]; then
            # Keep no-arg registration for historical bare bundles, but do
            # not grant update/uninstall ownership without a known reference.
            cataly_bundle_paths "$app" legacy >/dev/null &&
                [ -f "$app/cataly" ] && [ -x "$app/cataly" ] &&
                [ -f "$icon" ] && [ -r "$icon" ] || die 'Expected a legacy Cataly build.'
            kind=legacy
        fi

        install_proof=$proof
        if [ "$action" = --adopt ]; then
            app_stage=$(private_stage "$app")
            inventory_kind=unsealed
            if has_path "$source/$cataly_bundle_manifest"; then
                cataly_bundle_verify "$source" sealed || die 'Reference bundle does not match its manifest.'
                reference=$source/$cataly_bundle_manifest
            else
                if ! has_path "$proof"; then inventory_kind=legacy; fi
                cataly_bundle_inventory "$source" "$inventory_kind" > "$app_stage/reference" ||
                    die 'Could not verify the contents of the reference bundle.'
                reference=$app_stage/reference
            fi
            if ! has_path "$proof"; then
                install_proof=$app_stage/$cataly_bundle_manifest
                cataly_bundle_seal "$app" "$install_proof" "$inventory_kind" ||
                    die 'The legacy app has unexpected or unsafe files.'
            fi
            cmp -s -- "$reference" "$install_proof" ||
                die 'The installed app and the reference bundle are not identical.'
        fi

        if [ "$existing" = yes ]; then
            entry "$wrapper" 755 "$wrapper" >/dev/null &&
                entry "$menu" 644 "$menu" >/dev/null &&
                entry "$shortcut" 755 "$shortcut" >/dev/null &&
                emit_wrapper legacy | cmp -s -- - "$wrapper" &&
                emit_desktop | cmp -s -- - "$menu" && cmp -s -- "$menu" "$shortcut" ||
                die 'Legacy launchers differ from the expected registration.'
        else
            mkdir -p -- "${wrapper%/*}" "${menu%/*}" "${shortcut%/*}"
            menu_stage=$(private_stage "$menu")
            shortcut_stage=$(private_stage "$shortcut")
            emit_desktop > "$menu_stage/new"
            cp -- "$menu_stage/new" "$shortcut_stage/new"
            chmod 0644 -- "$menu_stage/new"
            chmod 0755 -- "$shortcut_stage/new"
        fi
        wrapper_stage=$(private_stage "$wrapper")
        emit_wrapper "$kind" > "$wrapper_stage/new"
        chmod 0755 -- "$wrapper_stage/new"

        if [ "$kind" = managed ]; then
            if [ -z "$app_stage" ]; then app_stage=$(private_stage "$app"); fi
            menu_file=$menu
            shortcut_file=$shortcut
            if [ "$existing" = no ]; then
                menu_file=$menu_stage/new
                shortcut_file=$shortcut_stage/new
            fi
            write_receipt "$app_stage/$cataly_install_receipt" "$install_proof" \
                "$wrapper_stage/new" "$menu_file" "$shortcut_file"
        fi
        require_idle
        same_app
        same_snapshot "$snapshot_fn"
        if [ "$existing" = yes ]; then
            move_new "$wrapper" "$wrapper_stage/old" || die 'Could not stage the legacy wrapper.'
        else
            ln -T -- "$menu_stage/new" "$menu"
            ln -T -- "$shortcut_stage/new" "$shortcut"
        fi
        ln -T -- "$wrapper_stage/new" "$wrapper"
        if [ "$install_proof" != "$proof" ]; then ln -T -- "$install_proof" "$proof"; fi
        if [ "$kind" = managed ]; then ln -T -- "$app_stage/$cataly_install_receipt" "$receipt"; fi
        committed=yes

        if [ "$existing" = no ] && ! gio set -n "$shortcut" metadata::trusted true 2>/dev/null; then
            printf 'Right-click %s and select "Allow Launching" in GNOME.\n' "$shortcut" >&2
        fi
        if [ "$kind" = legacy ]; then
            printf 'Legacy bundle registered without ownership proof. See --adopt in --help.\n'
        fi
        printf 'Registered Cataly:\n  %s\n  %s\n  %s\n' "$wrapper" "$menu" "$shortcut"
        ;;
esac
