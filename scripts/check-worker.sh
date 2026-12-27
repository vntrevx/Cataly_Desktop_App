#!/bin/sh
# Fetch locked dependencies once before running this offline gate.
set -eu

fail() { printf '%s\n' "$*" >&2; exit 1; }
[ "$#" -eq 0 ] || fail "Usage: $0"
[ "$(id -u)" != 0 ] || fail 'Run as an unprivileged account.'
unset CDPATH
cd -P "$(dirname -- "$0")/.."
export RUSTUP_AUTO_INSTALL=0 CARGO_NET_OFFLINE=true CARGO_TERM_COLOR=never

host=$(rustc -vV | sed -n 's/^host: //p')
case "$(uname -s):$(uname -m):$host" in
    Linux:*:*-linux-*) ;;
    Darwin:arm64:aarch64-apple-darwin|Darwin:x86_64:x86_64-apple-darwin)
        translated=$(/usr/sbin/sysctl -in sysctl.proc_translated)
        [ "${translated:-0}" = 0 ] || fail 'Run without Rosetta translation.' ;;
    *) fail 'Run with a native Linux or macOS toolchain.' ;;
esac
export CARGO_BUILD_TARGET="$host"

cargo fmt --all --check
cargo clippy --frozen -p cataly-tern --all-targets -- -D warnings
python3 scripts/check-boundaries.py
cargo build --frozen -p cataly-tern --bin cataly-tern

report=$(mktemp "${TMPDIR:-/tmp}/cataly-worker.XXXXXXXX")
trap 'rm -f -- "$report"' EXIT
trap 'exit 1' HUP INT TERM
# Keep Cargo's exit status independent of the report checks.
status=0
cargo test --frozen -p cataly-tern --tests --no-fail-fast -- \
    --include-ignored --format pretty --color never >"$report" || status=$?
cat "$report"
[ "$status" -eq 0 ] || exit "$status"
if grep -Eq '^test result: .* (0 passed|[1-9][0-9]* (ignored|filtered out))' "$report"; then
    fail 'A worker test binary was empty or skipped cases.'
fi
grep -Fxq 'test desktop_reader_serves_files_but_rejects_engine_launches ... ok' "$report" ||
    fail 'The worker executable acceptance test did not pass.'
