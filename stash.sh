#!/bin/bash
# Deployment results for the Massdriver stash, written with `mass alpha stash`.
#
# Every write is best-effort. When the CLI has no `alpha stash` command, or a
# write fails, the deployment continues and its exit code does not change.

STASH_TOOL="bicep"
STASH_TIMEOUT_S=30
STASH_ENABLED=false
STASH_TOOL_VERSION=""
STASH_STARTED_AT=""
STASH_STARTED_EPOCH=0
STASH_SKIPPED_MESSAGE=""
STASH_CHECKOV_HALT=false
STASH_CHECKOV_REPORT="${TMPDIR:-/tmp}/massdriver-stash/checkov.json"
stash_checkov_args=()

stash_now() {
    date -u +%Y-%m-%dT%H:%M:%SZ
}

stash_action() {
    case "${MASSDRIVER_DEPLOYMENT_ACTION:-}" in
        plan ) echo plan ;;
        provision ) echo apply ;;
        decommission ) echo destroy ;;
        * ) return 1 ;;
    esac
}

stash_tool_version() {
    stash_run az bicep version 2>/dev/null | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -n 1 || true
}

# Runs a command with a time limit when `timeout` is available.
stash_run() {
    if command -v timeout >/dev/null 2>&1; then
        timeout "$STASH_TIMEOUT_S" "$@"
    else
        "$@"
    fi
}

# Turns stash writes on when the `mass` CLI supports `alpha stash` and the
# deployment variables are set, and records when the step started.
stash_init() {
    STASH_STARTED_AT=$(stash_now)
    STASH_STARTED_EPOCH=$(date -u +%s)

    if [ -z "${MASSDRIVER_DEPLOYMENT_ID:-}" ] || [ -z "${MASSDRIVER_STEP_PATH:-}" ] || ! stash_action >/dev/null; then
        return 0
    fi
    if ! command -v mass >/dev/null 2>&1; then
        return 0
    fi
    # On a CLI without `alpha stash`, the help is for a parent command.
    local help
    help=$(stash_run mass alpha stash set --help 2>/dev/null) || return 0
    case "$help" in
        *"mass alpha stash set"* ) ;;
        * ) return 0 ;;
    esac

    STASH_ENABLED=true
    STASH_TOOL_VERSION=$(stash_tool_version)
    rm -f "$STASH_CHECKOV_REPORT" 2>/dev/null || true
}

# Writes one entry. The value goes on stdin so it never shows in the process
# list. A failure logs one line and returns 0.
stash_write() {
    local key="$1" value="$2" format="${3:-}"
    [ "$STASH_ENABLED" = "true" ] || return 0

    local cmd=(mass alpha stash set "$key" -)
    if [ -n "$format" ]; then
        cmd+=(--format "$format")
    fi

    if ! printf '%s' "$value" | stash_run "${cmd[@]}" >/dev/null 2>&1; then
        echo "Could not write $key to the Massdriver stash. Continuing." >&2
    fi
    return 0
}

# Writes md/v1/step/<step>. With an exit code, the step is finished.
stash_step() {
    local status="$1" exit_code="${2:-}" message="${3:-}"
    [ "$STASH_ENABLED" = "true" ] || return 0

    local finished_at="" duration_s=""
    if [ -n "$exit_code" ]; then
        finished_at=$(stash_now)
        duration_s=$(( $(date -u +%s) - STASH_STARTED_EPOCH ))
    fi

    local value
    value=$(jq -cn \
        --arg tool "$STASH_TOOL" \
        --arg tool_version "$STASH_TOOL_VERSION" \
        --arg action "$(stash_action)" \
        --arg status "$status" \
        --arg started_at "$STASH_STARTED_AT" \
        --arg finished_at "$finished_at" \
        --arg duration_s "$duration_s" \
        --arg exit_code "$exit_code" \
        --arg message "$message" \
        '{tool: $tool, action: $action, status: $status, started_at: $started_at}
        + (if $tool_version != "" then {tool_version: $tool_version} else {} end)
        + (if $exit_code != "" then {
            finished_at: $finished_at,
            duration_s: ($duration_s | tonumber),
            exit_code: ($exit_code | tonumber)
          } else {} end)
        + (if $message != "" then {message: $message[0:280]} else {} end)') || return 0

    stash_write "$MASSDRIVER_DEPLOYMENT_ID.md/v1/step/$MASSDRIVER_STEP_PATH" "$value" json
}

stash_step_start() {
    stash_step running
}

# Adds a JSON report file to the Checkov run. The console output stays the same.
stash_checkov() {
    STASH_CHECKOV_HALT="$1"
    [ "$STASH_ENABLED" = "true" ] || return 0

    if mkdir -p "$(dirname "$STASH_CHECKOV_REPORT")" 2>/dev/null && : > "$STASH_CHECKOV_REPORT" 2>/dev/null; then
        # shellcheck disable=SC2034 # entrypoint.sh passes these to checkov
        stash_checkov_args=(-o cli -o json --output-file-path "console,$STASH_CHECKOV_REPORT")
    fi
}

# Writes md/v1/compliance/<step> from the Checkov JSON report, if one exists.
stash_compliance() {
    [ "$STASH_ENABLED" = "true" ] || return 0
    [ -s "$STASH_CHECKOV_REPORT" ] || return 0

    local value
    value=$(jq -c --arg halt "$STASH_CHECKOV_HALT" \
        '(if type == "array" then . else [.] end) as $reports
        | [$reports[] | .summary // .] as $summaries
        | [$reports[] | .results.failed_checks // [] | .[] | (.severity // "" | ascii_downcase)] as $severities
        | def total($field): $summaries | map(.[$field] // 0) | add // 0;
        def count($severity): $severities | map(select(. == $severity)) | length;
        {
            tool: "checkov",
            passed: total("passed"),
            failed: total("failed"),
            skipped: total("skipped"),
            blocking: ($halt == "true" and total("failed") > 0)
        }
        + ([$summaries[] | .checkov_version // empty] | if length > 0 then {tool_version: .[0]} else {} end)
        + (if ($severities | map(select(. != "")) | length) > 0 then {severity: {
            critical: count("critical"),
            high: count("high"),
            medium: count("medium"),
            low: count("low")
          }} else {} end)' "$STASH_CHECKOV_REPORT" 2>/dev/null) || {
        echo "Could not read the Checkov report for the Massdriver stash. Continuing." >&2
        return 0
    }

    stash_write "$MASSDRIVER_DEPLOYMENT_ID.md/v1/compliance/$MASSDRIVER_STEP_PATH" "$value" json
}

# Marks the step as skipped. The EXIT trap writes it with this message.
stash_skip_step() {
    STASH_SKIPPED_MESSAGE="$1"
}

# EXIT trap. Writes the step result, the compliance result, and the instance
# health after a successful provision. It never changes the exit code.
stash_finish() {
    local exit_code="$1"
    [ "$STASH_ENABLED" = "true" ] || return 0

    (
        set +e
        local label status message
        case "$(stash_action)" in
            plan ) label="Plan" ;;
            apply ) label="Apply" ;;
            destroy ) label="Destroy" ;;
        esac
        if [ "$exit_code" -eq 0 ] && [ -n "$STASH_SKIPPED_MESSAGE" ]; then
            status=skipped
            message="$STASH_SKIPPED_MESSAGE"
        elif [ "$exit_code" -eq 0 ]; then
            status=succeeded
            message="$label complete"
        else
            status=failed
            message="$label failed with exit code $exit_code"
        fi

        stash_step "$status" "$exit_code" "$message"
        stash_compliance

        if [ "$exit_code" -eq 0 ] && [ "${MASSDRIVER_DEPLOYMENT_ACTION:-}" = "provision" ] && [ -n "${MASSDRIVER_INSTANCE_ID:-}" ]; then
            stash_write "$MASSDRIVER_INSTANCE_ID.md/v1/health" healthy
        fi
    ) || true
    return 0
}
