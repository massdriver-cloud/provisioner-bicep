#!/bin/bash
# Tests for stash.sh. Runs the helper against fake `mass` and `az` commands.
#
#   bash test/stash_test.sh
set -uo pipefail

repo_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
fixtures="$repo_dir/test/fixtures"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

mkdir -p "$work/bin"
cat > "$work/bin/mass" <<'EOF'
#!/bin/bash
if [ "$*" = "alpha stash set --help" ]; then
    if [ "${FAKE_MASS_NO_STASH:-}" = "true" ]; then
        printf 'Usage:\n  mass alpha [command]\n'
    else
        printf 'Usage:\n  mass alpha stash set <key> <value> [flags]\n'
    fi
    exit 0
fi
n=$(find "$FAKE_MASS_LOG" -name '*.args' | wc -l | tr -d ' ')
printf '%s\n' "$@" > "$FAKE_MASS_LOG/$n.args"
cat > "$FAKE_MASS_LOG/$n.value"
exit "${FAKE_MASS_SET_EXIT:-0}"
EOF
cat > "$work/bin/az" <<'EOF'
#!/bin/bash
echo "Bicep CLI version 0.30.23 (ec3612b1ba)"
EOF
chmod +x "$work/bin/mass" "$work/bin/az"
export PATH="$work/bin:$PATH"

timestamp_pattern='^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$'

fail() {
    echo "  $1"
    exit 1
}

assert_eq() {
    [ "$1" = "$2" ] || fail "expected: $1"$'\n'"  actual:   $2"
}

writes() {
    find "$FAKE_MASS_LOG" -name '*.args' | wc -l | tr -d ' '
}

# The arguments of write n, on one line.
write_args() {
    tr '\n' ' ' < "$FAKE_MASS_LOG/$1.args" | sed 's/ $//'
}

# The value of write n, with timestamps and the duration removed.
write_value() {
    jq -S -c 'del(.started_at, .finished_at, .duration_s, .checked_at)' "$FAKE_MASS_LOG/$1.value"
}

write_field() {
    jq -r "$2" "$FAKE_MASS_LOG/$1.value"
}

setup() {
    export FAKE_MASS_LOG="$work/log-$1"
    mkdir -p "$FAKE_MASS_LOG"
    export MASSDRIVER_DEPLOYMENT_ID="dep-123"
    export MASSDRIVER_INSTANCE_ID="billing-dev-app"
    export MASSDRIVER_STEP_PATH="src"
    export MASSDRIVER_DEPLOYMENT_ACTION="provision"
    export TMPDIR="$work/tmp-$1"
    mkdir -p "$TMPDIR"
    unset FAKE_MASS_NO_STASH FAKE_MASS_SET_EXIT
}

# A copy of the entrypoint's stash calls, ending with the given command.
write_entrypoint() {
    cat > "$work/entrypoint.sh" <<EOF
#!/bin/bash
set -euo pipefail
source "$repo_dir/stash.sh"
stash_init
trap 'stash_finish \$?' EXIT
stash_step_start
\$ENTRY_COMMAND
EOF
}

test_unsupported_cli_writes_nothing() {
    export FAKE_MASS_NO_STASH=true
    ENTRY_COMMAND="exit 0" bash "$work/entrypoint.sh" > "$work/out" 2>&1
    assert_eq 0 "$?"
    assert_eq 0 "$(writes)"
    assert_eq "" "$(cat "$work/out")"
}

test_unsupported_cli_keeps_failure_exit_code() {
    export FAKE_MASS_NO_STASH=true
    ENTRY_COMMAND="exit 4" bash "$work/entrypoint.sh" > /dev/null 2>&1
    assert_eq 4 "$?"
    assert_eq 0 "$(writes)"
}

test_successful_provision_writes_step_and_health() {
    ENTRY_COMMAND="exit 0" bash "$work/entrypoint.sh" > /dev/null 2>&1
    assert_eq 0 "$?"
    assert_eq 3 "$(writes)"

    assert_eq "alpha stash set dep-123.md/v1/step/src - --format json" "$(write_args 0)"
    assert_eq '{"action":"apply","status":"running","tool":"bicep","tool_version":"0.30.23"}' "$(write_value 0)"
    [[ "$(write_field 0 .started_at)" =~ $timestamp_pattern ]] || fail "started_at is not RFC 3339"

    assert_eq "alpha stash set dep-123.md/v1/step/src - --format json" "$(write_args 1)"
    assert_eq '{"action":"apply","exit_code":0,"message":"Apply complete","status":"succeeded","tool":"bicep","tool_version":"0.30.23"}' "$(write_value 1)"
    [[ "$(write_field 1 .finished_at)" =~ $timestamp_pattern ]] || fail "finished_at is not RFC 3339"
    assert_eq number "$(write_field 1 '.duration_s | type')"
    assert_eq "$(write_field 0 .started_at)" "$(write_field 1 .started_at)"

    assert_eq "alpha stash set billing-dev-app.md/v1/health -" "$(write_args 2)"
    assert_eq healthy "$(cat "$FAKE_MASS_LOG/2.value")"
}

test_failed_step_writes_failed_and_keeps_exit_code() {
    ENTRY_COMMAND="false" bash "$work/entrypoint.sh" > /dev/null 2>&1
    assert_eq 1 "$?"
    assert_eq 2 "$(writes)"
    assert_eq '{"action":"apply","exit_code":1,"message":"Apply failed with exit code 1","status":"failed","tool":"bicep","tool_version":"0.30.23"}' "$(write_value 1)"
}

test_plan_and_decommission_do_not_write_health() {
    export MASSDRIVER_DEPLOYMENT_ACTION=plan
    ENTRY_COMMAND="exit 0" bash "$work/entrypoint.sh" > /dev/null 2>&1
    export MASSDRIVER_DEPLOYMENT_ACTION=decommission
    ENTRY_COMMAND="exit 0" bash "$work/entrypoint.sh" > /dev/null 2>&1
    assert_eq 4 "$(writes)"
    assert_eq '{"action":"plan","exit_code":0,"message":"Plan complete","status":"succeeded","tool":"bicep","tool_version":"0.30.23"}' "$(write_value 1)"
    assert_eq '{"action":"destroy","exit_code":0,"message":"Destroy complete","status":"succeeded","tool":"bicep","tool_version":"0.30.23"}' "$(write_value 3)"
}

# An entrypoint that marks the step as skipped, then exits with the given code.
write_skipping_entrypoint() {
    cat > "$work/entrypoint-skip.sh" <<EOF
#!/bin/bash
set -euo pipefail
source "$repo_dir/stash.sh"
stash_init
trap 'stash_finish \$?' EXIT
stash_skip_step "What-if is not supported for Azure Stack deployments"
exit $1
EOF
}

test_skipped_plan_writes_skipped() {
    export MASSDRIVER_DEPLOYMENT_ACTION=plan
    write_skipping_entrypoint 0
    bash "$work/entrypoint-skip.sh" > /dev/null 2>&1
    assert_eq 0 "$?"
    assert_eq 1 "$(writes)"
    assert_eq '{"action":"plan","exit_code":0,"message":"What-if is not supported for Azure Stack deployments","status":"skipped","tool":"bicep","tool_version":"0.30.23"}' "$(write_value 0)"
}

test_skipped_step_that_fails_writes_failed() {
    export MASSDRIVER_DEPLOYMENT_ACTION=plan
    write_skipping_entrypoint 2
    bash "$work/entrypoint-skip.sh" > /dev/null 2>&1
    assert_eq 2 "$?"
    assert_eq '{"action":"plan","exit_code":2,"message":"Plan failed with exit code 2","status":"failed","tool":"bicep","tool_version":"0.30.23"}' "$(write_value 0)"
}

test_failed_writes_log_one_line_and_keep_exit_code() {
    export FAKE_MASS_SET_EXIT=1
    ENTRY_COMMAND="exit 3" bash "$work/entrypoint.sh" > "$work/stdout" 2> "$work/out"
    assert_eq 3 "$?"
    assert_eq "" "$(cat "$work/stdout")"
    assert_eq "Could not write dep-123.md/v1/step/src to the Massdriver stash. Continuing.
Could not write dep-123.md/v1/step/src to the Massdriver stash. Continuing." "$(cat "$work/out")"
}






test_checkov_args_only_when_enabled() {
    set -euo pipefail
    # shellcheck source=stash.sh
    source "$repo_dir/stash.sh"
    stash_checkov false
    # shellcheck disable=SC2154 # set by stash.sh
    assert_eq 0 "${#stash_checkov_args[@]}"
    stash_init
    stash_checkov false
    assert_eq "-o cli -o json --output-file-path console,$TMPDIR/massdriver-stash/checkov.json" "${stash_checkov_args[*]}"
}

test_compliance_from_checkov_report() {
    set -euo pipefail
    # shellcheck source=stash.sh
    source "$repo_dir/stash.sh"
    stash_init
    stash_checkov false
    cp "$fixtures/checkov.json" "$STASH_CHECKOV_REPORT"
    stash_compliance
    assert_eq "alpha stash set dep-123.md/v1/compliance/src - --format json" "$(write_args 0)"
    assert_eq '{"blocking":false,"failed":2,"passed":9,"skipped":1,"tool":"checkov","tool_version":"3.2.530"}' "$(write_value 0)"
}

test_compliance_is_blocking_when_halt_on_failure() {
    set -euo pipefail
    # shellcheck source=stash.sh
    source "$repo_dir/stash.sh"
    stash_init
    stash_checkov true
    cp "$fixtures/checkov.json" "$STASH_CHECKOV_REPORT"
    stash_compliance
    assert_eq true "$(write_field 0 .blocking)"
}

test_compliance_sums_reports_and_counts_severity() {
    set -euo pipefail
    # shellcheck source=stash.sh
    source "$repo_dir/stash.sh"
    stash_init
    stash_checkov true
    cp "$fixtures/checkov-severity.json" "$STASH_CHECKOV_REPORT"
    stash_compliance
    assert_eq '{"blocking":true,"failed":3,"passed":6,"severity":{"critical":1,"high":1,"low":1,"medium":0},"skipped":3,"tool":"checkov","tool_version":"3.2.530"}' "$(write_value 0)"
}

test_compliance_with_no_findings() {
    set -euo pipefail
    # shellcheck source=stash.sh
    source "$repo_dir/stash.sh"
    stash_init
    stash_checkov true
    echo '{"passed":0,"failed":0,"skipped":0,"parsing_errors":0,"resource_count":0,"checkov_version":"3.2.530"}' > "$STASH_CHECKOV_REPORT"
    stash_compliance
    assert_eq '{"blocking":false,"failed":0,"passed":0,"skipped":0,"tool":"checkov","tool_version":"3.2.530"}' "$(write_value 0)"
}

test_init_removes_an_old_checkov_report() {
    set -euo pipefail
    # shellcheck source=stash.sh
    source "$repo_dir/stash.sh"
    mkdir -p "$(dirname "$STASH_CHECKOV_REPORT")"
    cp "$fixtures/checkov.json" "$STASH_CHECKOV_REPORT"
    stash_init
    stash_compliance
    assert_eq 0 "$(writes)"
}

test_finish_writes_compliance_from_report() {
    export MASSDRIVER_DEPLOYMENT_ACTION=plan
    cat > "$work/entrypoint-checkov.sh" <<EOF
#!/bin/bash
set -euo pipefail
source "$repo_dir/stash.sh"
stash_init
trap 'stash_finish \$?' EXIT
stash_checkov true
cp "$fixtures/checkov.json" "\$STASH_CHECKOV_REPORT"
exit 1
EOF
    bash "$work/entrypoint-checkov.sh" > /dev/null 2>&1
    assert_eq 1 "$?"
    assert_eq 2 "$(writes)"
    assert_eq "alpha stash set dep-123.md/v1/compliance/src - --format json" "$(write_args 1)"
    assert_eq true "$(write_field 1 .blocking)"
}

write_entrypoint
passed=0
failed=0
n=0
for test_name in $(declare -F | awk '{print $3}' | grep '^test_'); do
    n=$((n + 1))
    # Not run as an `if` condition, because that turns off `set -e` in the test.
    (setup "$n"; "$test_name") > "$work/result" 2>&1
    # shellcheck disable=SC2181
    if [ "$?" -eq 0 ]; then
        passed=$((passed + 1))
        echo "ok   $test_name"
    else
        failed=$((failed + 1))
        echo "FAIL $test_name"
        cat "$work/result"
    fi
done

echo "$passed passed, $failed failed"
[ "$failed" -eq 0 ]
