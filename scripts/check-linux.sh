#!/bin/sh
# Offline Linux backend gate. Fetch once with `cargo fetch --locked`; every
# Cargo step below is --frozen and never downloads. `--live` runs only the
# opt-in checks against trusted local OMP and Sandlock executables. CI never
# runs them; they start real engines against a synthetic loopback peer.
set -eu

fail() { printf '%s\n' "$*" >&2; exit 1; }
usage() { fail "Usage: $0 [--live /absolute/omp /absolute/sandlock]"; }

live=no
case $# in
    0) ;;
    3) [ "$1" = --live ] || usage; live=yes ;;
    *) usage ;;
esac
[ "$(uname -s)" = Linux ] || fail 'This gate requires Linux.'
[ "$(id -u)" != 0 ] || fail 'Run as an unprivileged account.'

if [ "$live" = yes ]; then
    if [ -n "${CI:-}${GITHUB_ACTIONS:-}" ]; then
        fail 'Trusted OMP/Sandlock checks run only on a developer machine, never in CI.'
    fi
    trusted() {
        case $2 in
            /*) ;;
            *) fail "$1 must be an absolute path." ;;
        esac
        if [ ! -f "$2" ] || [ -L "$2" ] || [ ! -x "$2" ]; then
            fail "$1 must name an executable regular file, not a link."
        fi
        [ -z "$(find "$2" -prune \( -perm -020 -o -perm -002 \) -print)" ] ||
            fail "$1 must not be group- or world-writable."
    }
    trusted CATALY_OMP "$2"
    trusted CATALY_SANDLOCK "$3"
    export CATALY_OMP="$2" CATALY_SANDLOCK="$3"
fi

unset CDPATH
cd -P "$(dirname -- "$0")/.."
# Frozen Cargo operations must not be preceded by rustup installing a toolchain.
export RUSTUP_AUTO_INSTALL=0 CARGO_TERM_COLOR=never

scratch=$(mktemp -d "${TMPDIR:-/tmp}/cataly-linux.XXXXXXXX")
cleanup() {
    code=$?
    trap - 0
    rm -rf -- "$scratch" || exit 1
    exit "$code"
}
trap cleanup 0
trap 'exit 1' HUP INT TERM

report=$scratch/tests.log
run_tests() {
    # tee hides Cargo's status, so require a fresh success marker too.
    rm -f -- "$scratch/passed"
    { cargo test --frozen --no-fail-fast "$@" 2>&1 && : > "$scratch/passed"; } | tee "$report"
    [ -f "$scratch/passed" ] || fail 'The Linux backend tests failed.'
}

# A missing cfg-gated test, ignored test, or empty test binary is not a pass.
require_passed() {
    for name do
        grep -Fxq "test $name ... ok" "$report" || fail "Required Linux test did not pass: $name"
    done
}

if [ "$live" = yes ]; then
    # Run every ignored test of a binary by name. The anchor proves the list
    # came from the expected binary rather than an empty or renamed one.
    trusted_checks() {
        binary=$1
        shift
        cargo test --frozen --release -p cataly-host --test "$binary" -- \
            --ignored --list --format terse > "$scratch/list" ||
            fail "Could not list the $binary checks."
        sed -n 's/: test$//p' "$scratch/list" > "$scratch/names"
        for anchor do
            grep -Fxq "$anchor" "$scratch/names" || fail "Missing trusted check: $anchor"
        done
        set --
        while IFS= read -r name; do
            set -- "$@" "$name"
        done < "$scratch/names"
        # Independent checks must not compete with the multi-session case.
        run_tests --release -p cataly-host --test "$binary" -- --ignored --exact \
            --test-threads=1 "$@" --format pretty --color never
        require_passed "$@"
    }
    trusted_checks live_soak local_chat_live_soak \
        lifecycle::detached_save_and_resume_finish_only_the_approved_post \
        lifecycle::rejected_detach_does_not_keep_an_unfinished_response \
        lifecycle::silent_model_refresh_preserves_selection_until_confirmation \
        lifecycle::unresponsive_subscriber_loses_control_even_with_an_open_socket \
        saturation::simultaneous_streams_keep_their_own_text_and_stop_target \
        saturation::live_flood_past_text_limit_keeps_missing_tail_without_crossing_sessions \
        saturation::live_rebound_journal_fences_decisions_but_stops_the_running_turn \
        live_primary_control_loss_resumes_same_turn_without_new_grants \
        live_host_sigkill_after_full_post_leaves_unresolved_receipt_without_replay
    trusted_checks sessions live_workspace_sessions live_workspace_setup_without_a_prompt
    trusted_checks resource_soak local_host_resource_soak
    printf 'Passed trusted local Linux checks (cycles=%s, sessions=%s, soak=%s).\n' \
        "${CATALY_LIVE_CYCLES:-2}" "${CATALY_SESSION_COUNT:-2}" "${CATALY_SOAK_CYCLES:-100}"
    exit 0
fi

cargo fmt --all --check
cargo clippy --frozen --workspace --all-targets -- -D warnings
cargo clippy --frozen -p cataly-host --features linux-bundled-omp --all-targets -- -D warnings
python3 scripts/check-boundaries.py

# Separate builds: the backend alone, then the GTK desktop client.
cargo build --frozen -p cataly-host --bin cataly-host --example offline_review --example offline_recovery
cargo build --frozen -p cataly-desktop --bin cataly-desktop
target=$(cargo metadata --frozen --no-deps --format-version 1 |
    python3 -c 'import json, sys; print(json.load(sys.stdin)["target_directory"])')
built=$target/debug
(cd / && env -i "$built/examples/offline_review" "$built/cataly-host" &&
    env -i "$built/examples/offline_recovery" "$built/cataly-host")

run_tests -p cataly-core -p cataly-protocol -p cataly-host --tests -- --format pretty --color never

# Only the trusted local checks (--live) may be skipped here.
awk '
    $1 == "Running" { file = ($2 == "unittests") ? $3 : $2; sub(/.*\//, "", file) }
    /^test .* \.\.\. ignored/ && file != "live_soak.rs" && file != "sessions.rs" &&
        file != "resource_soak.rs" { print; bad = 1 }
    END { exit bad }
' "$report" || fail 'A test was ignored outside the trusted local checks.'

require_passed \
    budget::tests::charges_share_only_the_extra_pool \
    turn::tests::confirmation_preserves_only_intact_pins_and_storage_is_independent \
    turn::tests::lost_fragment_fences_later_deltas_and_confirmation \
    probe::local::desk::control::tests::silent_model_prompts_one_refresh_and_only_live_unanswered_work_expires \
    probe::local::desk::pressure::tests::oversized_relay_event_keeps_the_previous_text_and_protects_other_slots \
    shared_transcripts_and_catalogs_are_reserved_once_until_the_last_view_closes \
    pressure::tests::classify_edges \
    pressure::tests::allows_edges \
    pressure::tests::starting_reserve_saturates \
    cancel::tests::loss_after_start_never_fabricates_cancellation \
    cancel::tests::repeated_send_attempt_never_succeeds \
    cancel::tests::duplicate_abort_invalidates_but_keeps_outcome \
    cancel::tests::storage_failure_is_sticky_and_blocks \
    connection::tests::typed_local_too_large_keeps_ids_and_host_faults_stay_replies \
    connection::tests::oversized_requests_write_nothing_and_keep_the_next_id \
    connection::tests::a_peer_lost_before_the_request_is_not_written \
    connection::tests::a_write_deadline_on_a_full_socket_is_not_written \
    connection::tests::a_deadline_after_the_request_was_written_is_unconfirmed \
    connection::tests::cut_or_mismatched_replies_and_bodies_are_unconfirmed \
    session_replies_tests::close_can_interrupt_startup_and_replay_terminal_outcomes \
    session_replies_tests::acknowledge_requires_the_same_terminal_id_and_confirmed_cleanup \
    ipc::tests::duplicated_hint_restores_control_and_a_distinct_writer_is_nonblocking \
    probe::sessions::admission_keeps_a_closing_start_reserved_until_reaped \
    probe::sessions::end_tests::losing_one_engine_keeps_the_other_rows_decodable \
    probe::sessions::startup_tests::early_close_retains_partial_marker_and_requires_the_rest \
    probe::sessions::startup_tests::unresponsive_launcher_uses_the_close_budget_and_is_reaped \
    probe::sessions::changes::tests::full_socket_disables_hints_without_waiting \
    probe::memory::tests::absent_memory_controller_and_unsupported_v1_memory \
    probe::memory::notify::tests::one_measurement_per_batch_without_replaying_unknown_pressure \
    probe::local::journal::writer::competing_writer_and_replacement_do_not_inherit_authority \
    probe::local::journal::writer::reservations_count_ignored_entries_and_cannot_be_refilled \
    probe::local::journal::snapshot::tests::nested_busy_or_unlisted_sources_leave_no_destination \
    probe::local::journal::snapshot::stage::tests::late_dangling_link_at_the_target_is_never_replaced \
    project::review::failed_final_root_check_keeps_only_the_original_baseline \
    desktop_reader_serves_files_but_rejects_engine_launches \
    files_v2_native_client files_v2_native_client_backpressure \
    seek_v2_native_client review_v2_native_client edit_input_v2_native_client \
    file_comparison_v2_native_client branches_v2_native_client viewport_v2_native_client \
    recovery_v2_native_client engine_v2_native_client_denies_saved_edit_recovery \
    workspace_v2_native_client_without_hints \
    workspace_v2_native_client_failed_session_with_hints \
    bare_discovery_preserves_schema_one_bytes \
    schema_two_adds_only_static_limits_and_diagnostic_policies \
    recovery_is_read_only_and_keeps_startup_status \
    restores_v1_snapshot_and_shows_the_same_outcomes_over_ipc_and_cli \
    detail_distinguishes_receipts_by_session_and_kind \
    busy_at_startup_has_no_detail_even_after_unlock \
    confirmed_response_with_failed_archive_is_never_a_clean_restart \
    recovery_rejects_receipt_with_extra_content \
    pending_receipt_round_trips_and_existing_targets_are_preserved \
    fresh_host_keeps_pending_backup_evidence_and_restore_never_replaces_newer_records \
    verify_and_restore_reject_changed_evidence_and_malformed_digests \
    aliased_spellings_never_reach_or_nest_inside_the_records \
    backup_rejects_busy_linked_and_damaged_sources_without_partial_targets \
    pending_unknown_and_busy_never_permit_a_clean_exit \
    a_bad_entry_prevents_partial_conclusions \
    inspect_cancel_distinguishes_pending_unconfirmed_verified_and_truncated \
    denied_decision_creates_nothing \
    confirmed_missing_engine_leaves_a_private_receipt_and_refuses_reuse \
    explicit_capacity_keeps_a_stalled_peer_out_of_the_control_path \
    startup_cap_cancels_queued_sessions_without_launching_and_releases_the_next \
    close_reaps_stalled_worker_and_eof_retires_remaining_sessions \
    persistence_error_survives_exit_and_close \
    dropped_hint_reader_leaves_control_available \
    last_receipt_slot_cannot_be_spent_twice_across_windows \
    revoked_launch_burst_leaves_one_not_sent_receipt_per_admission \
    configured_slots_do_not_allocate_bodies_and_revocation_is_sticky \
    approved_guard_failure_is_forgettable_and_leaves_a_private_receipt \
    check_copy_rejects_piped_approval
printf 'Passed offline Linux backend gate (%s).\n' "$(rustc -vV | sed -n 's/^host: //p')"
