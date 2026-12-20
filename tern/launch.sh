#!/bin/sh
set -eu
unset CDPATH
app=$(cd -P "$(dirname -- "$0")" && pwd)
profile=${CATALY_PROFILE:-${XDG_CONFIG_HOME:-$HOME/.config}/cataly-desktop}
case $profile in /*) ;; *) echo 'Cataly requires an absolute profile path.' >&2; exit 1 ;; esac
mask=$(umask)
umask 077
# Never attach the bundled Tern to an existing Tern installation or daemon.
if [ ! -e "$profile" ] && [ ! -L "$profile" ]; then
    mkdir -p "${profile%/*}"
    mkdir "$profile"
    mkdir "$profile/plugins"
    cp "$app/lib/settings.json" "$profile/settings.json"
    printf '%s\n' "$app/workspace" > "$profile/plugins/cataly.path"
fi
link=$profile/plugins/cataly.path
if [ -L "$profile" ] || [ ! -O "$profile" ] || [ ! -f "$link" ] ||
    [ "$(cat "$link")" != "$app/workspace" ] || [ ! -f "$profile/settings.json" ]; then
    echo 'Cataly profile does not belong to this installation. Select an unused directory with CATALY_PROFILE.' >&2
    exit 1
fi
umask "$mask"
export TERN_CONFIG_DIR="$profile" TERN_DAEMON_SOCKET="$profile/daemon.sock"
export TERN_CRASH_REPORTS=0 TERN_BACKGROUND_PROFILING=0 CATALY_DESKTOP=1
unset TERN_PANE TERN_WINDOW_KEY
exec "$app/lib/tern" "$@"
