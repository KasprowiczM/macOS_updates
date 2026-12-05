#!/usr/bin/env bash
# lib/run_lock.sh — One run at a time: a lock with PID, start time, and stale release.
#
# The lock lives at <state>/lock (lib/paths.sh; MAC_UPDATE_LOCK_FILE wins), so
# every copy of the toolkit for this user shares it. A live holder of the old
# per-checkout lock (<checkout>/.mac-update.lock, written by 1.9.0 and older)
# is still respected; that old file is only read, never removed.

_MU_RUN_LOCK_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

mac_update_lock_path() {
    local root="${1:-.}" p=""
    if [ -n "${MAC_UPDATE_LOCK_FILE:-}" ]; then
        printf '%s' "$MAC_UPDATE_LOCK_FILE"
        return 0
    fi
    type mu_lock_file >/dev/null 2>&1 || . "$_MU_RUN_LOCK_DIR/paths.sh"
    p="$(mu_lock_file 2>/dev/null)" || p=""
    [ -n "$p" ] || p="$root/.mac-update.lock"
    printf '%s' "$p"
}

_mac_update_lock_pid() {
    awk -F= '/^pid=/{print $2; exit}' "$1" 2>/dev/null || true
}

# Process start time ("Thu Nov 26 10:00:00 2026"), empty when unknown.
_mac_update_proc_start() {
    env LC_ALL=C TZ=UTC ps -o lstart= -p "$1" 2>/dev/null | sed 's/^ *//; s/ *$//; s/  */ /g'
}

# True when the lock file names a live process: the PID exists AND, when the
# file recorded a start time, that process started at the same moment (a reused
# PID has a different start time).
_mac_update_lock_alive() {
    local f="$1" pid rec cur
    pid="$(_mac_update_lock_pid "$f")"
    [ -n "$pid" ] || return 1
    kill -0 "$pid" 2>/dev/null || return 1
    rec="$(awk -F= '/^lstart=/{print substr($0, 8); exit}' "$f" 2>/dev/null || true)"
    if [ -n "$rec" ]; then
        cur="$(_mac_update_proc_start "$pid")"
        [ -z "$cur" ] || [ "$cur" = "$rec" ] || return 1
    fi
    return 0
}

# Short mkdir mutex around the check-then-take section.
_mac_update_guard_enter() {
    local g="$1.guard" i=0 rounds=0 err
    while ! err="$(mkdir "$g" 2>&1)"; do
        # Only "File exists" means another run holds the guard; any other error
        # (read-only or missing folder, no space) will not clear by waiting.
        case "$err" in
            *"exists"*) ;;
            *) return 1 ;;
        esac
        i=$((i + 1))
        if [ "$i" -ge 50 ]; then
            # Holder died inside a millisecond section: break the guard.
            rmdir "$g" 2>/dev/null || true
            i=0
            rounds=$((rounds + 1))
            # Still held after repeated breaks: give up instead of spinning.
            [ "$rounds" -ge 5 ] && return 1
        fi
        sleep 0.1
    done
    return 0
}
_mac_update_guard_leave() { rmdir "$1.guard" 2>/dev/null || true; }

# Prints the PID of a live run holding the lock (new or old location), if any.
mac_update_lock_holder() {
    local root="${1:-.}" f pid
    for f in "$(mac_update_lock_path "$root")" "$root/.mac-update.lock"; do
        [ -f "$f" ] || continue
        pid="$(_mac_update_lock_pid "$f")"
        if [ -n "$pid" ] && [ "$pid" != "$$" ] && _mac_update_lock_alive "$f"; then
            printf '%s\n' "$pid"
            return 0
        fi
    done
    return 1
}

mac_update_lock_acquire() {
    local root="${1:-.}"
    local lock legacy
    local pid=""
    local started=""
    lock="$(mac_update_lock_path "$root")"
    legacy="$root/.mac-update.lock"

    if [ "$legacy" != "$lock" ] && [ -f "$legacy" ]; then
        pid="$(_mac_update_lock_pid "$legacy")"
        if [ -n "$pid" ] && [ "$pid" != "$$" ] && _mac_update_lock_alive "$legacy"; then
            echo "Another macOS Updates run holds $legacy (pid=$pid)" >&2
            return 1
        fi
        pid=""
    fi
    ( umask 077; mkdir -p "$(dirname "$lock")" ) 2>/dev/null || true
    # No guard (it cannot be taken): fall back to the plain noclobber create below,
    # which is atomic on its own and is what 2.0.10 did.
    local _have_guard=1
    _mac_update_guard_enter "$lock" || _have_guard=0
    if [ -f "$lock" ]; then
        pid="$(_mac_update_lock_pid "$lock")"
        started="$(awk -F= '/^started=/{print $2; exit}' "$lock" 2>/dev/null || true)"
        if [ "$pid" = "$$" ]; then
            [ "$_have_guard" = 1 ] && _mac_update_guard_leave "$lock"
            return 0
        fi
        if _mac_update_lock_alive "$lock"; then
            [ "$_have_guard" = 1 ] && _mac_update_guard_leave "$lock"
            echo "Another macOS Updates run holds $lock (pid=$pid started=$started)" >&2
            return 1
        fi
        rm -f "$lock"
    fi
    if (set -C; umask 077; printf 'pid=%s\nstarted=%s\nlstart=%s\n' "$$" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$(_mac_update_proc_start "$$")" > "$lock") 2>/dev/null; then
        [ "$_have_guard" = 1 ] && _mac_update_guard_leave "$lock"
        return 0
    fi
    [ "$_have_guard" = 1 ] && _mac_update_guard_leave "$lock"
    echo "Another macOS Updates run holds $lock" >&2
    return 1
}

mac_update_lock_release() {
    local root="${1:-.}"
    local lock
    local pid=""
    lock="$(mac_update_lock_path "$root")"
    [ -f "$lock" ] || return 0
    pid="$(awk -F= '/^pid=/{print $2; exit}' "$lock" 2>/dev/null || true)"
    if [ -z "$pid" ] || [ "$pid" = "$$" ]; then
        rm -f "$lock"
    fi
}

# Canonical per-user target locks span checkouts and live for the command.
# The kernel releases them after a crash; another live owner is never removed.
mac_update_target_lock_run() {
    local lock_lib_dir
    lock_lib_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
    . "$lock_lib_dir/update_policy.sh"
    mac_update_target_lock_run "$@"
}
