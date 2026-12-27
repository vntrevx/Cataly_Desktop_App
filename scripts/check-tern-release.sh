#!/bin/sh
# Validate a trusted Linux build before distributing or installing it.
set -eu
unset CDPATH
fail() { printf '%s\n' "$*" >&2; exit 1; }
if [ "$#" -ne 1 ] || [ -z "$1" ]; then fail "Usage: $0 LOCAL_BUNDLE"; fi
[ "$(uname -s)" = Linux ] || fail 'The desktop release checks require Linux.'
bundle=$(cd -P -- "$1" && pwd -P)
cd -P "$(dirname -- "$0")/.."
. scripts/tern-linux-bundle.sh
cataly_bundle_verify "$bundle" sealed || fail 'Expected an intact, sealed Linux bundle.'

# A valid manifest alone does not say which checkout supplied the UI. Require
# both inventories and bytes before executing anything from the bundle.
python3 -I - "$bundle" <<'PY'
from filecmp import cmp
from pathlib import Path
import subprocess
import sys

bundle = Path(sys.argv[1])
source = Path('tern/cataly')
workspace = bundle / 'workspace'
tracked = subprocess.check_output(['git', 'ls-files', '-z', '--', str(source)]).decode().split('\0')
expected = {Path(path).relative_to(source) for path in tracked if path}
for directory in (source, workspace):
    actual = {entry.relative_to(directory) for entry in directory.iterdir()}
    if directory == workspace:
        actual.remove(Path('bin'))  # Native worker, verified by the bundle inventory.
    if actual != expected:
        sys.exit(f'{directory}: unexpected or missing workspace entries: {sorted(map(str, actual ^ expected))}')
files = [(source / path, workspace / path) for path in sorted(expected)]
files.extend((Path(src), bundle / dst) for src, dst in (
    ('tern/launch.sh', 'cataly'), ('tern/settings.json', 'lib/settings.json'),
    ('tern/sources.lock', 'lib/sources.lock'), ('build/icon.png', 'lib/icon.png'),
))
for src, dst in files:
    if src.is_symlink() or not src.is_file() or not cmp(src, dst, shallow=False):
        sys.exit(f'Stale desktop payload: {dst} differs from {src}')
print('PASS: sealed bundle matches the workspace, launcher, settings, icon and Tern pin')
PY

./scripts/check-worker.sh
./scripts/check-tern-linux-install.sh
# The default journey includes voice. Keep the two independent scenarios
# in separate windows, daemons, temporary profiles and virtual displays.
unset WAYLAND_DISPLAY
for mode in '' --control --scale; do
    xvfb-run -a python3 -I scripts/check-tern-chat.py --bundled "$bundle" ${mode:+"$mode"}
done
