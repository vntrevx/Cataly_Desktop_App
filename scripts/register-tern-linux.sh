#!/bin/sh
set -eu

die() { printf '%s\n' "$*" >&2; exit 1; }
[ "$#" -eq 0 ] || die "Usage: $0"
case ${HOME-} in /*) ;; *) die 'HOME must be an absolute path.' ;; esac

id=io.github.vntrevx.Cataly
app=$HOME/.local/share/cataly-desktop
icon=$app/lib/icon.png
if [ ! -f "$app/cataly" ] || [ ! -x "$app/cataly" ] || [ ! -f "$icon" ] || [ ! -r "$icon" ]; then
    die "Build Cataly at $app with scripts/build-tern.sh first."
fi

unset CDPATH
root=$(cd -P "$(dirname -- "$0")/.." && printf '%s/' "$PWD")
root=${root%/}
data=${XDG_DATA_HOME:-$HOME/.local/share}
desktop=$(xdg-user-dir DESKTOP) || die 'Could not resolve the XDG desktop directory.'
case $data in /*) ;; *) die 'XDG_DATA_HOME must be an absolute path.' ;; esac
case $desktop in /*) ;; *) die 'The XDG desktop directory must be an absolute path.' ;; esac

wrapper=$HOME/.local/bin/cataly-desktop
menu=$data/applications/$id.desktop
shortcut=$desktop/Cataly.desktop
for path in "$wrapper" "$menu" "$shortcut"; do
    if [ -e "$path" ] || [ -L "$path" ]; then die "Already exists: $path"; fi
done
mkdir -p -- "${wrapper%/*}" "${menu%/*}" "${shortcut%/*}"

# Stage beside each destination so publication can use a no-replace hard link.
wrapper_tmp='' menu_tmp='' shortcut_tmp='' registered=no
clean_file() {
    [ -n "$1" ] || return 0
    # On failure, remove only a destination linked to our staging file.
    if [ "$registered" = no ] &&
        source_id=$(stat -c '%d:%i' -- "$1" 2>/dev/null) &&
        dest_id=$(stat -c '%d:%i' -- "$2" 2>/dev/null) &&
        [ "$source_id" = "$dest_id" ]; then
        rm -f -- "$2"
    fi
    rm -f -- "$1"
}
trap 'clean_file "$shortcut_tmp" "$shortcut"; clean_file "$menu_tmp" "$menu"; clean_file "$wrapper_tmp" "$wrapper"' 0
trap 'exit 1' HUP INT TERM
wrapper_tmp=$(mktemp -- "${wrapper%/*}/.cataly.XXXXXXXXXX")
menu_tmp=$(mktemp -- "${menu%/*}/.cataly.XXXXXXXXXX")
shortcut_tmp=$(mktemp -- "${shortcut%/*}/.cataly.XXXXXXXXXX")

shell_word() {
    printf "'"
    printf '%s' "$1" | LC_ALL=C sed -z "s/'/'\\\\''/g" || return
    printf "'"
}
project=$(shell_word "$root")
launcher=$(shell_word "$app/cataly")
cat > "$wrapper_tmp" <<EOF
#!/bin/sh
set -eu
export CATALY_PROFILE="\${XDG_CONFIG_HOME:-\$HOME/.config}/$id"
if [ "\$#" -eq 0 ]; then
    project=$project
    [ -d "\$project" ] || project=\$HOME
    set -- --dir "\$project"
fi
exec $launcher "\$@"
EOF

# Exec quoting is applied before desktop-entry value escaping.
desktop_value() { LC_ALL=C sed -z "$@" -e 's/\\/\\\\/g; s/\n/\\n/g; s/\r/\\r/g; s/\t/\\t/g'; }
exec_value=$(printf '%s' "$wrapper" | desktop_value -e 's/["`$\\]/\\&/g; s/%/%%/g')
try_value=$(printf '%s' "$wrapper" | desktop_value)
icon_value=$(printf '%s' "$icon" | desktop_value)
cat > "$menu_tmp" <<EOF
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
cp -- "$menu_tmp" "$shortcut_tmp"
chmod 0755 -- "$wrapper_tmp" "$shortcut_tmp"
chmod 0644 -- "$menu_tmp"

ln -T -- "$wrapper_tmp" "$wrapper"
ln -T -- "$menu_tmp" "$menu"
ln -T -- "$shortcut_tmp" "$shortcut"
registered=yes

if ! gio set -n "$shortcut" metadata::trusted true 2>/dev/null; then
    printf 'Right-click %s and select "Allow Launching" in GNOME.\n' "$shortcut" >&2
fi
printf 'Registered Cataly:\n  %s\n  %s\n  %s\n' "$wrapper" "$menu" "$shortcut"
