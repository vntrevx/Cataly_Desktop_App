#!/bin/sh
# Validate on a native Mac, optionally exporting the tested backend archive.
set -eu

fail() { printf '%s\n' "$*" >&2; exit 1; }
usage() { fail "Usage: $0 [--probe|--probe-bundled|--local [/absolute/omp]] | --package /absolute/new-directory /absolute/omp"; }
unset CATALY_TEST_MACOS_HOST
feature=
engine=
output=
live=no
case ${1:-} in
    --probe) feature=macos-probe ;;
    --probe-bundled) feature=macos-bundled-omp ;;
    --local) feature=macos-local ;;
    --package)
        [ "$#" -eq 3 ] || usage
        case $2 in /*) output=$2 ;; *) usage ;; esac
        case $3 in /*) engine=$3 ;; *) usage ;; esac
        while [ "$output" != "${output%/}" ]; do output=${output%/}; done
        if [ -z "$output" ] || [ -e "$output" ] || [ -L "$output" ] || [ ! -d "${output%/*}/" ]; then
            fail 'Package destination must be a new directory in an existing parent.'
        fi
        feature=macos-local
        shift 3
        ;;
esac
if [ -n "$feature" ] && [ -z "$output" ]; then
    shift
    case ${1:-} in
        /*) engine=$1; shift ;;
    esac
fi
[ "$#" -eq 0 ] || usage
[ "$(/usr/bin/uname -s)" = Darwin ] || fail 'This gate requires native macOS.'
[ "$(/usr/bin/id -u)" != 0 ] || fail 'Run as an unprivileged developer account.'

translated=$(/usr/sbin/sysctl -in sysctl.proc_translated) || fail 'Cannot determine Rosetta status.'
case $translated in
    0|'') ;;
    *) fail 'Run without Rosetta translation.' ;;
esac
arm=$(/usr/sbin/sysctl -in hw.optional.arm64) || fail 'Cannot determine Mac hardware architecture.'
machine=$(/usr/bin/uname -m)
case "$machine:$arm" in
    arm64:1) native=aarch64-apple-darwin; arch=arm64 ;;
    x86_64:0|x86_64:) native=x86_64-apple-darwin; arch=x64 ;;
    *) fail 'Run natively on Apple Silicon or Intel macOS.' ;;
esac

# A bundled live check cannot pass by running the ordinary no-addon case.
if [ "$feature" != macos-probe ] && [ -n "$engine" ]; then
    addon=${engine%/*}/pi_natives.darwin-$arch.node
    if [ ! -f "$addon" ] || [ -L "$addon" ]; then
        fail "Missing regular pi_natives.darwin-$arch.node beside OMP."
    fi
    for component in "$engine" "$addon"; do
        /usr/bin/lipo "$component" -verify_arch "$machine" ||
            fail "Bundled OMP and its addon both need a native $machine slice."
        /usr/bin/codesign --verify --strict "$component" ||
            fail 'Bundled OMP or native addon signature verification failed.'
    done
fi

case ${HOME:-} in
    /*) ;;
    *) fail 'HOME must be an absolute path.' ;;
esac
unset CDPATH
home_root=$(cd -P "$HOME" && pwd -P)
cd -P "$(/usr/bin/dirname "$0")/.."

# Frozen Cargo operations must not be preceded by rustup installing a toolchain.
export RUSTUP_AUTO_INSTALL=0
for tool in cargo rustc; do
    version=$("$tool" -vV) || fail 'An installed native toolchain is required.'
    printf '%s\n' "$version" | /usr/bin/grep -Fxq "host: $native" ||
        fail "$tool does not report the native host triple $native."
done

umask 077
scratch=$(/usr/bin/mktemp -d "$home_root/.cataly-macos.XXXXXXXX")
cleanup() {
    code=$?
    trap - 0
    /bin/rm -rf "$scratch" || exit 1
    exit "$code"
}
trap cleanup 0
trap 'exit 1' HUP INT TERM
export CARGO_TARGET_DIR="$scratch/target" TMPDIR="$scratch/tmp"
/bin/mkdir "$TMPDIR"

cargo_native() {
    subcommand=$1
    shift
    cargo "$subcommand" --frozen --target "$native" "$@"
}
report=$scratch/native-tests.log
run_tests() {
    # Show the stalled test even if the runner kills the job. POSIX sh only
    # reports tee's exit status, so require a fresh Cargo success marker too.
    /bin/rm -f "$scratch/passed"
    (cargo_native test --no-fail-fast "$@" -- --format pretty --color never &&
        : > "$scratch/passed") | /usr/bin/tee "$report"
    [ -f "$scratch/passed" ] || fail 'The native backend tests failed.'
}

# A missing cfg-gated test, ignored test, or empty test binary is not a pass.
require_passed() {
    for name do
        /usr/bin/grep -Fxq "test $name ... ok" "$report" || fail "Required native test did not pass: $name"
    done
}

run_tests -p cataly-core -p cataly-protocol -p cataly-host --tests
require_passed \
    connection::tests::unavailable_roles_do_not_exchange_openings \
    connection::tests::macos_refuses_resume_without_writing \
    connection::tests::typed_local_too_large_keeps_ids_and_host_faults_stay_replies \
    connection::tests::a_write_deadline_on_a_full_socket_is_not_written \
    connection::tests::cut_or_mismatched_replies_and_bodies_are_unconfirmed \
    macos_rejects_unavailable_roles_before_even_resolving_the_host \
    macos_accepts_system_paths_but_not_links_or_writable_ancestors \
    project::darwin::long_unicode_names_produce_a_partial_listing_that_fits_the_wire \
    directory_pages_return_800_names_once_in_bounded_sorted_pages \
    a_page_of_only_skipped_rows_stays_empty_and_the_stream_continues \
    cursors_reject_replay_other_windows_and_wrong_dirs_without_losing_the_stream \
    close_list_open_new_scans_and_window_close_release_the_stream \
    swapping_the_directory_or_root_path_between_pages_is_changed \
    case_aliases_neither_continue_nor_start_a_stream \
    long_unicode_names_carry_over_between_pages_without_loss \
    fork_selection_preserves_raw_bytes_and_scopes_snapshots_to_one_window \
    catalog_last_line_tip_is_not_implicit_in_a_fork_or_forest \
    catalog_single_tip_allows_implicit_open_in_another_window \
    transcript_viewports_emit_matching_metadata_and_unmodified_text \
    search_pages_cross_message_boundaries_and_resume_after_the_last_match \
    shared_pins_recheck_locks_and_reject_oversize_without_losing_old_text \
    seek_page_lands_on_sequential_pages_and_spares_live_cursors \
    failed_preview_spares_cursor_until_successful_single_page_preview \
    file_comparison_accepts_two_mib_and_preserves_crlf \
    file_comparison_rejects_excess_lines_and_patch_then_recovers \
    file_comparison_isolated_by_window_root_and_review_kind \
    file_comparison_v2_native_client \
    seek_v2_native_client review_v2_native_client branches_v2_native_client \
    partial_history_never_becomes_a_contiguous_transcript \
    probe::receipt::storage::batch_names_cannot_resolve_through_an_alias_or_escape_the_directory \
    oversized_requests_keep_review_state_and_request_ids \
    review_reopens_verify_before_using_warm_snapshots_and_keep_old_pins \
    continued_review_pins_original_session_and_needs_the_exact_ancestor \
    pending_receipt_round_trips_and_existing_targets_are_preserved \
    restores_v1_snapshot_and_shows_the_same_outcomes_over_ipc_and_cli \
    backup_rejects_busy_linked_and_damaged_sources_without_partial_targets \
    probe::local::journal::snapshot::tests::nested_busy_or_unlisted_sources_leave_no_destination \
    probe::local::journal::writer::competing_writer_and_replacement_do_not_inherit_authority \
    aliased_spellings_never_reach_or_nest_inside_the_records \
    probe::local::journal::snapshot::stage::tests::late_dangling_link_at_the_target_is_never_replaced \
    bare_discovery_preserves_schema_one_bytes \
    schema_two_adds_only_static_limits_and_diagnostic_policies \
    discovery_rejects_invalid_schema_and_extra_arguments \
    the_launcher_refuses_every_role_and_receipt_discovery_omits \
    project::review::failed_final_root_check_keeps_only_the_original_baseline \
    files_v2_native_client files_v2_native_client_backpressure \
    recovery_v2_native_client viewport_v2_native_client

cargo_native build -p cataly-host --bin cataly-host --example offline_review --example offline_recovery
built=$CARGO_TARGET_DIR/$native/debug
offline_examples() {
    (cd / && /usr/bin/env -i "$built/examples/offline_review" "$1" &&
        /usr/bin/env -i "$built/examples/offline_recovery" "$1")
}
host=$built/cataly-host
chat=$built/examples/local_chat
offline_examples "$host"

if [ -n "$output" ]; then
    bundle=cataly-backend-$native
    python3 scripts/package-macos.py "$native" "$scratch"
    installed="$scratch/Install Root 한글/$bundle"
    host=$installed/cataly-host
    chat=$installed/local_chat
    # Remember the actual verified layout without duplicating the allowlist.
    # Unlike shasum -c, this detects extra files, links and mode changes.
    package_state() {
        python3 - "$installed" "$scratch/package" <<'PY'
import pathlib, sys

for root in map(pathlib.Path, sys.argv[1:]):
    for path in sorted(root.iterdir()):
        s = path.lstat()
        print(ascii((path.name, s.st_dev, s.st_ino, s.st_mode, s.st_size, s.st_ctime_ns)))
PY
    }
    original=$(package_state)
    offline_examples "$host"
    # Each integration binary must actually use the selected host. A Cargo
    # error, an omitted test or a silent fallback to debug is not proof.
    set -- files_v2_native_client files_windows_share_one_host_but_not_a_project \
        discovery_reports_only_the_launched_role_and_never_grants_an_operation \
        bare_discovery_preserves_schema_one_bytes tests::macos_engine_check_reports_missing \
        macos_local_denials_leave_no_request_or_receipt \
        file_comparison_accepts_two_mib_and_preserves_crlf \
        restores_v1_snapshot_and_shows_the_same_outcomes_over_ipc_and_cli \
        pending_receipt_round_trips_and_existing_targets_are_preserved
    export CATALY_TEST_MACOS_HOST=/usr/bin/false
    if cargo_native test --no-fail-fast -p cataly-host --features macos-local \
            --test native_wire --test host_launch --test desktop --test capabilities \
            --test macos_probe --test macos_local --test windows --test recovery --test record_backup \
            -- --exact "$@" --format pretty --color never >"$report" 2>&1; then
        fail 'Tests passed without a working host.'
    fi
    for name do
        /usr/bin/grep -Fxq "test $name ... FAILED" "$report" ||
            fail "Could not prove the installed host selection: $name"
    done
    printf 'Verified installed host selection in %s integration binaries.\n' "$#"
    export CATALY_TEST_MACOS_HOST="$host"
    printf 'Testing extracted release binaries (%s).\n' "$native"
fi

if [ -n "$feature" ]; then
    set -- --test host_launch --test desktop --test native_wire --test macos_probe --test capabilities
    if [ -n "$output" ]; then
        set -- "$@" --test windows --test recovery --test record_backup
    fi
    run_tests -p cataly-host --features "$feature" --lib --bin cataly-host "$@"
    if [ -n "$output" ]; then
        require_passed file_comparison_accepts_two_mib_and_preserves_crlf \
            file_comparison_isolated_by_window_root_and_review_kind \
            restores_v1_snapshot_and_shows_the_same_outcomes_over_ipc_and_cli \
            pending_receipt_round_trips_and_existing_targets_are_preserved \
            backup_rejects_busy_linked_and_damaged_sources_without_partial_targets
    fi
    require_passed engine_v2_native_client \
        files_windows_share_one_host_but_not_a_project \
        discovery_reports_only_the_launched_role_and_never_grants_an_operation \
        file_comparison_v2_native_client \
        probe::sessions::startup_tests::early_close_retains_partial_marker_and_requires_the_rest \
        probe::sessions::startup_tests::unresponsive_launcher_uses_the_close_budget_and_is_reaped \
        seek_v2_native_client review_v2_native_client branches_v2_native_client \
        workspace_v2_native_client_without_hints \
        workspace_v2_native_client_failed_session_with_hints \
        session_watch_is_available_without_starting_a_worker \
        raw_clients_sharing_one_socket_stay_snapshot_only \
        ipc::tests::duplicated_hint_restores_control_and_a_distinct_writer_is_nonblocking \
        probe::sessions::changes::tests::collapses_rearms_and_disables \
        probe::sessions::changes::tests::full_socket_disables_hints_without_waiting \
        probe::sessions::end_tests::losing_one_engine_keeps_the_other_rows_decodable \
        files_v2_native_client recovery_v2_native_client \
        bare_discovery_preserves_schema_one_bytes \
        schema_two_adds_only_static_limits_and_diagnostic_policies \
        schema_three_adds_request_decoder_tags_to_schema_two \
        discovery_rejects_invalid_schema_and_extra_arguments \
        the_launcher_refuses_every_role_and_receipt_discovery_omits \
        probe::darwin::tests::profile_refuses_network_fork_and_outside_files_in_a_real_child \
        probe::darwin::tests::only_the_private_loopback_relay_is_reachable \
        probe::darwin::tests::descriptor_table_reports_open_files \
        tests::macos_engine_check_reports_missing \
        tests::macos_engine_rejects_relative_and_untrusted_paths \
        tests::macos_engine_denies_actions_without_writes \
        tests::macos_engine_rejects_receipt_before_resolving_host \
        tests::macos_engine_check_and_cli_use_confined_peer \
        tests::macos_probe_cli_reports_prepare_and_confinement \
        tests::macos_probe_cli_reports_rpc_and_shutdown_stages_without_engine_output \
        tests::macos_natives_sidecar_follows_build_opt_in \
        tests::macos_sessions_and_workspace_use_confined_peers \
        tests::macos_host_exits_cleanly_on_control_eof_with_ready_sessions \
        tests::macos_workspace_rejects_inherited_fd_without_losing_project_or_control \
        tests::macos_session_roles_reject_missing_engine_and_excess_capacity \
        probe::memory::darwin::tests::native_memory_sample_is_available
    if [ "$feature" != macos-probe ]; then
        require_passed \
            probe::darwin::tests::bundled_natives_are_mapped_only_when_bound \
            probe::darwin::tests::bundled_natives_never_widen_writers \
            probe::darwin::tests::bundled_natives_in_the_writable_home_are_isolation \
            tests::macos_bundled_natives_reject_unsafe_installs
    fi
    if [ "$feature" = macos-local ]; then
        require_passed \
            macos_local_rejects_other_guards_and_standby_before_resolving_the_host \
            macos_local_negotiates_only_the_hint_channel_without_starting_a_worker \
            local_writer_conflict_requires_a_fresh_host \
            local_turn_controls_require_an_open_window \
            probe::local::policy::replacing_a_trusted_engine_invalidates_existing_approval_permanently \
            probe::local::body::tests::workspace_spelling_never_changes_the_approved_directory \
            probe::receipt::storage::pending_review_refuses_a_replaced_name_or_parent \
            probe::local::journal::writer::reservations_count_ignored_entries_and_cannot_be_refilled \
            probe::review::control_close_is_detected_without_stealing_a_request
        run_tests -p cataly-protocol --features macos-local --lib
        require_passed \
            connection::tests::macos_local_refuses_standby_before_reading_an_opening \
            connection::tests::macos_local_rejects_invalid_channel_capabilities
        if [ -z "$output" ]; then
            cargo_native build -p cataly-host --features macos-local --bin cataly-host --example local_chat
        fi
        run_tests -p cataly-host --features macos-local --test macos_local
        require_passed macos_local_denials_leave_no_request_or_receipt \
            macos_local_failed_start_recovers_as_not_sent
        # Exercise the actual terminal path, not just the protocol. Decline
        # without a model installed; neither a POST nor a receipt is allowed.
        python3 - "$chat" "$host" "$scratch" <<'PY'
import os, pathlib, pty, select, socket, subprocess, sys

chat, host, scratch = map(pathlib.Path, sys.argv[1:])
records = scratch / "declined"
records.mkdir(mode=0o700)
with socket.socket() as peer:
    peer.bind(("127.0.0.1", 0))
    peer.listen()
    master, slave = pty.openpty()
    os.write(master, b"synthetic question\n\n\n")
    subprocess.run([chat, host,
                    "/usr/bin/sandbox-exec", "/usr/bin/false", str(peer.getsockname()[1]),
                    "synthetic", records], stdin=slave, stdout=slave, check=True, timeout=15)
    screen = bytearray()
    while select.select([master], [], [], 0)[0]:
        screen.extend(os.read(master, 4096))
    if (b"CHAT-ONCE " not in screen or screen.count(b"Question (Enter to end):") != 2
            or list(records.iterdir()) or select.select([peer], [], [], 0)[0]):
        sys.exit("Terminal decline was not isolated.")
    print("Local terminal decline passed.")
PY
    fi
    if [ -n "$engine" ]; then
        export CATALY_OMP="$engine"
        cargo_native test -p cataly-host --features "$feature" --test macos_probe -- \
            --ignored --exact tests::macos_engine_check_live_omp --format pretty --color never > "$report" ||
            { /bin/cat "$report" >&2; fail 'Live OMP diagnostic failed.'; }
        /bin/cat "$report"
        require_passed tests::macos_engine_check_live_omp
        if [ "$feature" = macos-local ]; then
            set -- macos_local_live_omp macos_local_controller_loss_does_not_replay \
                macos_local_client_eof_does_not_replay macos_local_cancel_is_scoped
            if [ -n "$output" ]; then
                set -- "$@" macos_packaged_terminal_approves_once
            fi
            cargo_native test -p cataly-host --features macos-local --test macos_local -- \
                --ignored --exact "$@" --format pretty --color never > "$report" ||
                { /bin/cat "$report" >&2; fail 'Confined local OMP turn failed.'; }
            /bin/cat "$report"
            require_passed "$@"
        fi
        live=yes
    fi
fi
if [ -n "$output" ]; then
    probe_cli() {
        if ! (cd / && /usr/bin/env -i "$host" "$1" "$engine") > "$report" 2>"$scratch/stderr" ||
            [ -s "$scratch/stderr" ] || ! printf '%s\n' "$2" | /usr/bin/cmp -s - "$report"; then
            fail "Installed $1 failed."
        fi
    }
    probe_cli probe 'rpc-ui=verified session=ephemeral idle=true shutdown=confirmed'
    probe_cli probe-setup 'rpc-ui=verified setup=acknowledged prompt=not-sent shutdown=confirmed'
    # Nothing is exported until the installed host and client both passed.
    # Never replace a prior release, even if it appeared during the tests.
    current=$(package_state)
    [ "$current" = "$original" ] || fail 'The package or its installed files changed during verification.'
    (cd "$installed" && /usr/bin/shasum -a 256 -c SHA256SUMS)
    archive=$bundle.tar.gz
    /bin/mkdir "$output"
    /bin/cp -n "$scratch/package/$archive" "$scratch/package/$archive.sha256" "$output/"
    (cd "$output" && /usr/bin/shasum -a 256 -c "$archive.sha256" &&
        /usr/bin/cmp -s "$archive" "$scratch/package/$archive")
    printf 'Verified macOS backend package: %s (%s bytes).\n' "$archive" "$(/usr/bin/stat -f %z "$output/$archive")"
fi
printf 'Passed native macOS backend gate (%s, feature=%s, live=%s).\n' "$native" "${feature:-default}" "$live"
