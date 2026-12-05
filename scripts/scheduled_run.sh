#!/usr/bin/env bash
# scripts/scheduled_run.sh — body of the scheduled (LaunchAgent) run.
#
# Order: optional delay after login -> skip checks (run in progress, low
# battery, recent successful run; each logs one line and exits 0) -> engine
# (update_all.sh --cli, non-interactive, event file) -> ONE notification.
#
# Environment:
#   MAC_UPDATE_DELAY_MIN                 wait until N minutes after login (0 = none)
#   MAC_UPDATE_MIN_BATTERY               skip on battery below this percent (default 30)
#   MAC_UPDATE_MIN_HOURS_BETWEEN_RUNS    skip when the last success is younger (default 12)
#   MAC_UPDATE_AUTOMATION_SYSTEM_UPDATES 1 = also let the run do macOS updates
#                                        (default: --skip-system, report only)
#   MAC_UPDATE_NOTIFY                    always | needs_you | never (legacy 0/1)
#   MAC_UPDATE_SCHEDULED_FORCE           1 = ignore the delay, battery and recency guards
#   MAC_UPDATE_STATE_DIR                 state dir (default ~/.local/state/mac-update)
#   MAC_UPDATE_RUN_TIMEOUT_SECS          total time the engine may run (default 10800 = 3 h)
#   MAC_UPDATE_LOCK_MAX_SECS             a live lock holder older than this is reported as
#                                        stuck instead of skipped forever (default 10800)
#   MAC_UPDATE_SCHEDULED_ONCE_PLIST      set by the --once-in job: its own plist, removed
#                                        (and the job booted out) when this run ends
# Test hooks: MAC_UPDATE_SCHEDULED_ENGINE (engine script), MAC_UPDATE_SLEEP_CMD,
#             MAC_UPDATE_SESSION_AGE_SECS.
set -o pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
[ -f "$SCRIPT_DIR/lib/paths.sh" ] && . "$SCRIPT_DIR/lib/paths.sh"
STATE_DIR="$(mu_state_dir 2>/dev/null || printf '%s' "${MAC_UPDATE_STATE_DIR:-${XDG_STATE_HOME:-$HOME/.local/state}/mac-update}")"
AUTO_DIR="$STATE_DIR/automation"
ENGINE="${MAC_UPDATE_SCHEDULED_ENGINE:-$SCRIPT_DIR/update_all.sh}"

exec </dev/null
umask 077
mkdir -p "$AUTO_DIR" "$STATE_DIR/logs" 2>/dev/null || true

log() { printf '%s [scheduled_run] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*"; }

. "$SCRIPT_DIR/lib/run_lock.sh"
. "$SCRIPT_DIR/lib/notify_summary.sh"
# Total-time cap for the engine; without the helper the run is simply uncapped.
[ -f "$SCRIPT_DIR/lib/proc.sh" ] && . "$SCRIPT_DIR/lib/proc.sh"

_int() { case "$1" in ''|*[!0-9]*) echo "$2" ;; *) echo "$1" ;; esac; }

FORCE="${MAC_UPDATE_SCHEDULED_FORCE:-0}"

# A --once-in job must not outlive its single run: launchd would fire the
# calendar entry again next year. Whatever way this script ends (including the
# skip paths below), remove the job's own plist and boot it out.
ONCE_PLIST="${MAC_UPDATE_SCHEDULED_ONCE_PLIST:-}"
once_cleanup() {
    local rc=$? label
    trap - EXIT
    case "$ONCE_PLIST" in
        */Library/LaunchAgents/site.64bit.mac-update.once.plist) ;;
        *) exit "$rc" ;;
    esac
    label="${ONCE_PLIST##*/}"; label="${label%.plist}"
    rm -f -- "$ONCE_PLIST" 2>/dev/null
    log "one-shot job finished; removed $ONCE_PLIST"
    # Last step: booting the job out may end this very process.
    trap '' TERM HUP
    command -v launchctl >/dev/null 2>&1 \
        && launchctl bootout "gui/$(id -u)/$label" >/dev/null 2>&1
    exit "$rc"
}
[ -n "$ONCE_PLIST" ] && trap once_cleanup EXIT

# ── 1. delay after login ────────────────────────────────────────────────────
# Remaining wait = N minutes minus the age of this login session (the per-user
# launchd, our parent). A calendar trigger hours after login therefore starts
# at once; a login trigger waits.
delay_min="$(_int "${MAC_UPDATE_DELAY_MIN:-}" 0)"
if [ "$FORCE" != "1" ] && [ "$delay_min" -gt 0 ]; then
    age="${MAC_UPDATE_SESSION_AGE_SECS:-}"
    if [ -z "$age" ]; then
        et="$(ps -o etime= -p "$PPID" 2>/dev/null | tr -d ' ')"
        age="$(printf '%s' "$et" | awk -F'[-:]' '{
            n=NF; s=$n+0; m=(n>1)?$(n-1)+0:0; h=(n>2)?$(n-2)+0:0; d=0
            if (index($0,"-")>0) d=$1+0
            print s+60*m+3600*h+86400*d }')"
        [ -n "$et" ] || age=0
    fi
    age="$(_int "$age" 0)"
    remaining=$((delay_min * 60 - age))
    if [ "$remaining" -gt 0 ]; then
        log "waiting ${remaining}s (login delay ${delay_min} min)"
        ${MAC_UPDATE_SLEEP_CMD:-sleep} "$remaining"
    fi
fi

# ── 2. skip conditions (all exit 0 with one line) ───────────────────────────
if lpid="$(mac_update_lock_holder "$SCRIPT_DIR")"; then
    # Watchdog: a live holder whose lock is far older than any sane run is a
    # hang. Skipping silently would block every later run forever, so say so.
    lock_max="$(_int "${MAC_UPDATE_LOCK_MAX_SECS:-}" 10800)"
    lock_age=0
    for lf in "$(mac_update_lock_path "$SCRIPT_DIR")" "$SCRIPT_DIR/.mac-update.lock"; do
        [ -f "$lf" ] || continue
        [ "$(_mac_update_lock_pid "$lf")" = "$lpid" ] || continue
        lstarted="$(awk -F= '/^started=/{print $2; exit}' "$lf" 2>/dev/null)"
        lep="$(date -j -u -f '%Y-%m-%dT%H:%M:%SZ' "$lstarted" +%s 2>/dev/null)" \
            || lep="$(stat -f %m "$lf" 2>/dev/null)"
        lep="$(_int "$lep" 0)"
        [ "$lep" -gt 0 ] && lock_age=$(( $(date +%s) - lep ))
        break
    done
    if [ "$lock_age" -gt "$lock_max" ]; then
        log "STUCK: run pid $lpid has held the lock for $((lock_age / 60)) min (limit $((lock_max / 60)) min); later runs are blocked until it ends"
        stuck_mark="$AUTO_DIR/stuck_notified"
        if [ "$(cat "$stuck_mark" 2>/dev/null)" != "$lpid" ]; then
            echo "$lpid" > "$stuck_mark" 2>/dev/null
            stuck_events="$AUTO_DIR/events-stuck-$$.jsonl"
            : > "$stuck_events" 2>/dev/null
            MAC_UPDATE_NOTIFY="${MAC_UPDATE_NOTIFY:-needs_you}" \
                mu_notify_run_summary "$stuck_events" 1 "A previous run (pid $lpid) seems stuck after $((lock_age / 60)) min. Open mac-update."
            rm -f "$stuck_events" 2>/dev/null
        fi
        exit 1
    fi
    log "skip: a run is already in progress (pid $lpid)"
    exit 0
fi

if [ "$FORCE" != "1" ]; then
    . "$SCRIPT_DIR/lib/preflight.sh"
    preflight_check_power quiet
    if [ "$?" -eq 10 ]; then
        log "skip: on battery at ${PREFLIGHT_BATTERY_PCT}% (minimum $(preflight_min_battery)%)"
        exit 0
    fi

    min_hours="$(_int "${MAC_UPDATE_MIN_HOURS_BETWEEN_RUNS:-}" 12)"
    last="$(cat "$AUTO_DIR/last_success" 2>/dev/null)"
    last="$(_int "$last" 0)"
    now="$(date +%s)"
    if [ "$last" -gt 0 ] && [ $((now - last)) -lt $((min_hours * 3600)) ]; then
        log "skip: last successful run was $(((now - last) / 60)) min ago (minimum ${min_hours} h)"
        exit 0
    fi
fi

# ── 3. the run ──────────────────────────────────────────────────────────────
run_id="sched-$(date +%Y%m%d-%H%M%S)-$$"
events="$AUTO_DIR/events-${run_id}.jsonl"
: > "$events" 2>/dev/null || true

notify_mode="${MAC_UPDATE_NOTIFY:-needs_you}"
args="--cli -y"
# First-run-careful: macOS upgrades are only reported unless the user opted in.
[ "${MAC_UPDATE_AUTOMATION_SYSTEM_UPDATES:-0}" = "1" ] || args="$args --skip-system"

log "starting: update_all.sh $args"
run_timeout="$(_int "${MAC_UPDATE_RUN_TIMEOUT_SECS:-}" 10800)"
runner=""
if [ "$run_timeout" -gt 0 ] && type run_with_timeout >/dev/null 2>&1; then
    runner="run_with_timeout $run_timeout"
fi
# The engine's own osascript notification is off; we send exactly one below.
# shellcheck disable=SC2086
MAC_UPDATE_NONINTERACTIVE=1 MAC_UPDATE_YES=1 MAC_UPDATE_NOTIFY=0 \
    MAC_UPDATE_EVENT_FILE="$events" MAC_UPDATE_RUN_ID="$run_id" \
    $runner bash "$ENGINE" $args
rc=$?
log "engine exit code $rc"
extra=""
if [ "$rc" -eq 124 ] && [ -n "$runner" ]; then
    log "engine timed out after ${run_timeout}s and was stopped"
    extra="The run was stopped after $((run_timeout / 60)) min. Open mac-update."
fi

[ "$rc" -eq 0 ] && date +%s > "$AUTO_DIR/last_success" 2>/dev/null

MAC_UPDATE_NOTIFY="$notify_mode" mu_notify_run_summary "$events" "$rc" "$extra"

# Keep the 14 newest event files.
ls -1t "$AUTO_DIR"/events-*.jsonl 2>/dev/null | tail -n +15 | while IFS= read -r old; do
    rm -f -- "$old"
done
# Non-zero only when the engine failed; launchctl print shows it as last exit code.
exit "$rc"
