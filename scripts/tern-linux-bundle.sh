# Sourced by the native bundle builder and Linux registration script.
# This inventory detects changes to a trusted local build; it is not a signature.
cataly_bundle_manifest=.cataly-bundle
cataly_install_receipt=.cataly-install

cataly_bundle_paths() (
    [ -d "$1" ] && [ ! -L "$1" ] && cd -P -- "$1" || exit 1
    LC_ALL=C
    export LC_ALL
    forbidden=/7022
    case $2 in
        legacy|legacy-installed)
            # Old builds inherited umask 0002. Group-write bits on descendants
            # do not grant access through an owned, private bundle root.
            if [ -O . ] && [ "$(stat -c %a -- .)" = 700 ]; then forbidden=/7002; fi
            ;;
    esac
    # Reject unsupported names before splitting the find result in the shell.
    # Maximum payload depth is three; depth four catches unexpected children.
    bad=$(find . -maxdepth 4 -regextype posix-extended \( ! -regex '[.][/A-Za-z0-9_.-]*' \
        -o ! -uid "$(id -u)" -o -perm "$forbidden" \
        -o ! \( -type d -o \( -type f -links 1 \) \) \) -printf x -quit) || exit 1
    [ -z "$bad" ] || exit 1
    paths=$(find . -maxdepth 4 -print) || exit 1
    for file in $paths; do
        # A bind mount can have the same device and mode as the original.
        code=0
        mountpoint -q -- "$file" || code=$?
        [ "$code" -eq 32 ] || exit 1
        case $file in
            ./"$cataly_bundle_manifest")
                case $2 in sealed|installed|legacy-installed) [ -f "$file" ] || exit 1 ;; *) exit 1 ;; esac ;;
            ./"$cataly_install_receipt")
                case $2 in installed|legacy-installed) [ -f "$file" ] || exit 1 ;; *) exit 1 ;; esac ;;
            .|./lib|./sdk|./workspace|./workspace/bin) [ -d "$file" ] || exit 1 ;;
            ./cataly|./lib/tern|./lib/LICENSE|./lib/THIRD-PARTY-NOTICES.txt|./lib/TERN-SDK-LICENSE|\
            ./lib/sources.lock|./lib/settings.json|./lib/icon.png|./sdk/tern.d.luau|\
            ./workspace/plugin.toml|./workspace/dictation-ko.json|./workspace/dictation-ko-stream.json|\
            ./workspace/bin/cataly-tern|./workspace/bin/cataly-host|./workspace/bin/cataly-files)
                [ -f "$file" ] || exit 1 ;;
            ./workspace/*/*) exit 1 ;;
            ./workspace/*.luau|./workspace/*.css) [ -f "$file" ] || exit 1 ;;
            *) exit 1 ;;
        esac
    done
    printf '%s\n' "$paths" | sort
)

cataly_bundle_inventory() (
    paths=$(cataly_bundle_paths "$1" "$2") && cd -P -- "$1" || exit 1
    LC_ALL=C
    export LC_ALL
    for file in cataly lib/tern lib/LICENSE lib/THIRD-PARTY-NOTICES.txt lib/TERN-SDK-LICENSE \
        lib/sources.lock lib/settings.json lib/icon.png sdk/tern.d.luau workspace/plugin.toml \
        workspace/ui.luau workspace/window.luau; do
        [ -f "$file" ] && [ -s "$file" ] || exit 1
    done
    version=$(sed -nE 's/^version[[:blank:]]*=[[:blank:]]*"([0-9]+\.[0-9]+\.[0-9]+([-+][A-Za-z0-9.+-]+)?)"[[:blank:]]*$/\1/p' workspace/plugin.toml) || exit 1
    case $version in ''|*'
'*) exit 1 ;; esac
    case $version in
        0.1.0|0.1.0[-+]*|0.2.0|0.2.0[-+]*) companion=cataly-host ;;
        0.3.0|0.3.0[-+]*) companion=cataly-files ;;
        *) companion= ;;
    esac
    for name in cataly-host cataly-files; do
        [ "$name" = "$companion" ] || [ ! -e "workspace/bin/$name" ] || exit 1
    done
    for file in cataly lib/tern workspace/bin/cataly-tern ${companion:+workspace/bin/$companion}; do
        [ -f "$file" ] && [ -s "$file" ] && [ -x "$file" ] || exit 1
    done
    voice='voice.luau voice_ui.luau dictation.luau omp_input.luau'
    case $version in
        0.2.0|0.2.0[-+]*|0.3.0|0.3.0[-+]*|0.3.1|0.3.1[-+]*)
            # Early bundles had either no voice sheet or the complete one-preset set.
            [ ! -e workspace/dictation-ko-stream.json ] || exit 1
            legacy_voice="$voice dictation-ko.json"
            voice=
            for file in $legacy_voice; do
                if [ -f "workspace/$file" ]; then voice=$legacy_voice; break; fi
            done ;;
        0.3.2|0.3.2[-+]*) voice="$voice dictation-ko.json dictation-ko-stream.json" ;;
        *)
            [ ! -e workspace/dictation-ko.json ] && [ ! -e workspace/dictation-ko-stream.json ] || exit 1 ;;
    esac
    for preset in workspace/dictation-ko*.json; do
        [ ! -e "$preset" ] || [ "$(stat -c %a "$preset")" = 444 ] || exit 1
    done
    # Release modules include both UI manifest assets and window-side imports.
    # Keep the historical 0.1.0 payload adoptable without the newer files.
    case $version in
        0.1.0|0.1.0[-+]*) ;;
        *)
            case $version in
                0.2.0|0.2.0[-+]*) live= ;;
                0.3.0|0.3.0[-+]*) live='inspector.luau inspector.css scope.luau' ;;
                *) live='inspector.luau inspector.css scope.luau chooser.luau' ;;
            esac
            case $version in
                0.2.0|0.2.0[-+]*|0.3.0|0.3.0[-+]*|0.3.1|0.3.1[-+]*|0.3.2|0.3.2[-+]*|0.3.3|0.3.3[-+]*) controls= ;;
                *) controls='projection.luau observation.luau proof.luau proof_ui.luau
                    attention.luau attention_ui.luau instructions.luau queue.luau reservation.luau
                    control_ui.luau control.css briefing.luau briefing_ui.luau briefing.css' ;;
            esac
            for file in activity.luau canvas.luau chat.luau composer.luau desktop.luau \
                files.luau panels.luau picker.luau picker_session.luau picker_ui.luau \
                projects.luau results.luau symbols.luau halo.css panels.css picker.css results.css $live $voice $controls; do
                if [ ! -f "workspace/$file" ] || [ ! -s "workspace/$file" ]; then
                    printf 'Missing or empty Cataly release file: workspace/%s\n' "$file" >&2
                    exit 1
                fi
            done
            ;;
    esac
    case $2 in
        legacy|legacy-installed) printf 'cataly-linux-legacy-v1\n' ;;
        *) printf 'cataly-linux-bundle-v1\n' ;;
    esac
    printf '%s\n' "$version"
    set --
    for file in $paths; do
        case $file in
            ./"$cataly_bundle_manifest"|./"$cataly_install_receipt") continue ;;
        esac
        stat -c '%a %n' -- "$file" || exit 1
        if [ -f "$file" ]; then set -- "$@" "$file"; fi
    done
    sha256sum -- "$@"
)

cataly_bundle_seal() (
    inventory=$(cataly_bundle_inventory "$1" "${3:-unsealed}") || exit 1
    destination=${2:-$1/$cataly_bundle_manifest}
    (set -C; printf '%s\n' "$inventory" > "$destination") &&
        chmod 0644 -- "$destination"
)

cataly_bundle_verify() (
    proof=$1/$cataly_bundle_manifest
    [ -f "$proof" ] && [ ! -L "$proof" ] && [ "$(stat -c %a -- "$proof")" = 644 ] || exit 1
    kind=$2
    # Only installed bundles with an ownership receipt may use the legacy
    # inventory. Update inputs and new builds always use the strict format.
    if [ "$kind" = installed ] && [ "$(sed -n '1p' "$proof")" = cataly-linux-legacy-v1 ]; then
        kind=legacy-installed
    fi
    inventory=$(cataly_bundle_inventory "$1" "$kind") || exit 1
    printf '%s\n' "$inventory" | cmp -s -- - "$proof"
)
