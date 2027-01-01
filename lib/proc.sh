#!/usr/bin/env bash
# ============================================================
# Shared process execution and timeout helpers across orchestrators
# ============================================================

# AppleScript prints permission error numbers even when the message is localized.
mac_update_ax_permission_denied() {
    grep -Eqi -e '\((-1743|-25211|-10004)\)|assistive access|not authorized' <<< "$1"
}

# _rwt_reap <pid>: after TERM give the group up to 5 s, then KILL it and collect it.
_rwt_reap() {
    local pid="$1" waited=0
    while [ "$waited" -lt 5 ] && kill -0 "$pid" 2>/dev/null; do
        sleep 1
        waited=$((waited + 1))
    done
    if kill -0 "$pid" 2>/dev/null; then
        kill -KILL -"$pid" 2>/dev/null || kill -KILL "$pid" 2>/dev/null || true
    fi
    wait "$pid" 2>/dev/null || true
}

run_with_timeout() {
    local seconds="$1"
    local command_pid command_exit elapsed started_at
    shift
    if command -v timeout >/dev/null 2>&1 && [ "${MAC_UPDATE_FORCE_TIMEOUT_FALLBACK:-0}" != "1" ]; then
        started_at=$SECONDS
        # --foreground keeps the caller's process group on a terminal, so Ctrl-C and
        # a cancel reach the command; without a tty a separate group is harmless.
        if [ -t 0 ]; then
            timeout --foreground --kill-after=5 "$seconds" "$@"
        else
            timeout --kill-after=5 "$seconds" "$@"
        fi
        command_exit=$?
        elapsed=$(( SECONDS - started_at ))
        if [ "$command_exit" -eq 124 ]; then
            return 124
        fi
        if [ "$command_exit" -eq 137 ] && [ "$elapsed" -ge "$seconds" ]; then
            return 124
        fi
        return "$command_exit"
    elif command -v gtimeout >/dev/null 2>&1 && [ "${MAC_UPDATE_FORCE_TIMEOUT_FALLBACK:-0}" != "1" ]; then
        started_at=$SECONDS
        if [ -t 0 ]; then
            gtimeout --foreground --kill-after=5 "$seconds" "$@"
        else
            gtimeout --kill-after=5 "$seconds" "$@"
        fi
        command_exit=$?
        elapsed=$(( SECONDS - started_at ))
        if [ "$command_exit" -eq 124 ]; then
            return 124
        fi
        if [ "$command_exit" -eq 137 ] && [ "$elapsed" -ge "$seconds" ]; then
            return 124
        fi
        return "$command_exit"
    else
        if command -v python3 >/dev/null 2>&1; then
            python3 -c 'import os, sys
os.setpgrp()
os.execvp(sys.argv[1], sys.argv[1:])
' "$@" &
        else
            "$@" &
        fi
        command_pid=$!
        elapsed=0
        # The command runs in its own group: forward INT/TERM/HUP to it, so a
        # cancel never leaves it orphaned, then re-raise for the caller's handler.
        local _rwt_sig="" _rwt_old_trap
        _rwt_old_trap="$(trap -p INT TERM HUP)"
        trap '_rwt_sig=INT' INT
        trap '_rwt_sig=TERM' TERM
        trap '_rwt_sig=HUP' HUP
        while kill -0 "$command_pid" 2>/dev/null; do
            if [ -n "$_rwt_sig" ]; then
                kill -TERM -"$command_pid" 2>/dev/null || kill -TERM "$command_pid" 2>/dev/null || true
                _rwt_reap "$command_pid"
                trap - INT TERM HUP
                [ -n "$_rwt_old_trap" ] && eval "$_rwt_old_trap"
                kill -s "$_rwt_sig" $$
                case "$_rwt_sig" in INT) return 130 ;; TERM) return 143 ;; *) return 129 ;; esac
            fi
            if [ "$elapsed" -ge "$seconds" ]; then
                kill -TERM -"$command_pid" 2>/dev/null || kill -TERM "$command_pid" 2>/dev/null || true
                _rwt_reap "$command_pid"
                trap - INT TERM HUP
                [ -n "$_rwt_old_trap" ] && eval "$_rwt_old_trap"
                return 124
            fi
            sleep 1
            elapsed=$((elapsed + 1))
        done
        wait "$command_pid"
        command_exit=$?
        trap - INT TERM HUP
        [ -n "$_rwt_old_trap" ] && eval "$_rwt_old_trap"
        return "$command_exit"
    fi
}
