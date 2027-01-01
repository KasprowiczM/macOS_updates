#!/usr/bin/env bash
# ============================================================
# SKRYPT 1: Aktualizacja systemu macOS i aplikacji systemowych
# ============================================================
# Autor: Antigravity AI
# Data:  2026-03-02 (zaktualizowano)
set -o pipefail
# Homebrew can remove /opt/homebrew/bin/python3 (or any other symlink) while
# this process is running. Without checkhash, bash keeps calling the stale
# hashed path ("No such file or directory") instead of re-searching PATH.
shopt -s checkhash

# Jeśli MAC_UPDATE_SESSION_DIR jest ustawiony, zapisuje informacje
# o systemie przed i po aktualizacji.
# Kompatybilność: bash 3.2+ (macOS domyślny shell)
# Opis:  Aktualizuje system operacyjny macOS oraz wszystkie
#        aplikacje systemowe dostarczane przez Apple.
# ============================================================

# Kolory do wyświetlania komunikatów
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
NC='\033[0m' # Brak koloru

# Katalog z skryptami
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"

. "$SCRIPT_DIR/lib/platform.sh"
mac_update_require_supported_platform || exit 1

# ── i18n: load language strings ──────────────────────────────
. "$SCRIPT_DIR/lib/cli.sh"
. "$SCRIPT_DIR/lib/ui.sh"
. "$SCRIPT_DIR/i18n/loader.sh"
. "$SCRIPT_DIR/lib/events.sh"
. "$SCRIPT_DIR/lib/proc.sh"
. "$SCRIPT_DIR/lib/sudo_session.sh"
. "$SCRIPT_DIR/lib/overrides.sh"

SYSTEM_LABEL_VERSIONS=""
system_label_version() {
    printf '%s\n' "$SYSTEM_LABEL_VERSIONS" | awk -F '\t' -v l="$1" '$1 == l { print $2; exit }'
}
# Bundle id the terminal interface uses for a softwareupdate title.
system_bundle_for_title() {
    case "$1" in
        *Safari*) echo com.apple.Safari ;;
        macOS*|*"macOS "*) echo com.apple.macOS ;;
        *Xcode*|*"Command Line Tools"*) echo com.apple.dt.CommandLineTools ;;
        *) echo "" ;;
    esac
}

# system_items_end <result> <detail> <reason> <label...>
system_items_end() {
    local result="$1" detail="$2" reason="$3" lbl
    shift 3
    for lbl in "$@"; do
        [ -n "$lbl" ] || continue
        mu_item_end system "$lbl" "$result" "${CURRENT_VERSION:-}" "$(system_label_version "$lbl")" "$detail" "$reason" "$lbl"
    done
}

# A standalone invocation and update_all share the same durable exclusive lease.
# Only an inherited authenticated socket bound to this child can continue here.
if [ "${MAC_UPDATE_DRY_RUN:-0}" != "1" ]; then
    PYTHONPATH="$SCRIPT_DIR/lib/python${PYTHONPATH:+:$PYTHONPATH}" python3 -c '
import sys
from system_update_guard import guard_entry
sys.exit(guard_entry(sys.argv[1], int(sys.argv[2]), int(sys.argv[3])))' "$SCRIPT_DIR/update_system.sh" "$$" "$PPID"
    _system_guard_rc=$?
    [ "$_system_guard_rc" -eq 96 ] || exit "$_system_guard_rc"
fi

system_guard_mark_mutation() {
    local restart="$1"
    shift
    PYTHONPATH="$SCRIPT_DIR/lib/python${PYTHONPATH:+:$PYTHONPATH}" python3 -c '
import sys
from system_update_guard import send_event
ok = send_event(int(sys.argv[1]), int(sys.argv[2]), "mutation_started",
                dict(restart=sys.argv[3] == "1", labels=sys.argv[4:]))
sys.exit(0 if ok else 10)' "$$" "$PPID" "$restart" "$@"
}

system_guard_verify_nonrestart() {
    PYTHONPATH="$SCRIPT_DIR/lib/python${PYTHONPATH:+:$PYTHONPATH}" python3 -c '
import sys
from system_update_guard import send_event
ok = send_event(int(sys.argv[1]), int(sys.argv[2]), "verified_nonrestart",
                dict(query_exit=int(sys.argv[3]), listing=sys.argv[4]))
sys.exit(0 if ok else 10)' "$$" "$PPID" "$1" "$2"
}

print_header() { ui_print_header "$1"; }



# ============================================================
# System check
# ============================================================
print_header "$L_SYSTEM_UPDATE_TITLE"
if [ "${MAC_UPDATE_DRY_RUN:-0}" = "1" ]; then
    print_warn "DRY-RUN mode — system updates will not be installed"
fi

# MAC_UPDATE_SYSTEM_MODE: auto (default) installs as before; notify checks and
# reports available macOS updates without installing (the "Careful" profile);
# skip does not check at all. A per-item override (group "system") still wins.
SYSTEM_MODE="$(printf '%s' "${MAC_UPDATE_SYSTEM_MODE:-auto}" | tr '[:upper:]' '[:lower:]')"
case "$SYSTEM_MODE" in auto|notify|skip) ;; *) SYSTEM_MODE=auto ;; esac
if [ "$SYSTEM_MODE" = "skip" ]; then
    print_info "macOS updates are turned off (MAC_UPDATE_SYSTEM_MODE=skip); nothing was checked."
    mu_group_total system 0
    exit 0
fi

echo -e "${CYAN}$L_SYSTEM_CHECKING_VERSION${NC}"
sw_vers

# ── Snapshot systemu PRZED aktualizacją ──────────────────────
if [ -n "$MAC_UPDATE_SESSION_DIR" ]; then
    print_info "$L_SYSTEM_SAVING_BEFORE"
    sw_vers > "$MAC_UPDATE_SESSION_DIR/system_before.txt" 2>/dev/null || true
fi

echo ""
print_info "$L_SYSTEM_UPDATES_CHECK"
echo "    • macOS operating system"
echo "    • XProtect (antivirus protection)"
echo "    • Security features"
echo ""

# ============================================================
# Check available updates
# ============================================================
print_header "$L_SYSTEM_UPDATES_CHECK"

UPDATES_EXIT=0
# `env`, not a `LANG=C cmd` prefix: the prefix makes this shell call setlocale(),
# which segfaults intermittently in Homebrew bash 5.3 + gettext on macOS 27 (exit 139).
SYSTEM_LIST_TIMEOUT="${MAC_UPDATE_SYSTEM_LIST_TIMEOUT:-180}"
case "$SYSTEM_LIST_TIMEOUT" in ''|*[!0-9]*|0) SYSTEM_LIST_TIMEOUT=180 ;; esac
UPDATES=$(run_with_timeout "$SYSTEM_LIST_TIMEOUT" env LANG=C LC_ALL=C softwareupdate -l 2>&1) || UPDATES_EXIT=$?
echo "$UPDATES"

if [ -n "$MAC_UPDATE_SESSION_DIR" ]; then
    echo "$UPDATES" > "$MAC_UPDATE_SESSION_DIR/system_available.txt" 2>/dev/null || true
fi

if [ "$UPDATES_EXIT" -ne 0 ]; then
    print_error "softwareupdate -l failed (exit $UPDATES_EXIT)"
    if [ -n "$MAC_UPDATE_SESSION_DIR" ]; then
        echo "unknown" > "$MAC_UPDATE_SESSION_DIR/pending_system" 2>/dev/null || true
    fi
    exit 1
fi

if echo "$UPDATES" | grep -q "No new software available"; then
    print_ok "$L_SYSTEM_UPDATES_NONE"
    if [ -n "$MAC_UPDATE_SESSION_DIR" ]; then
        echo "0" > "$MAC_UPDATE_SESSION_DIR/pending_system" 2>/dev/null || true
    fi
    echo ""
    exit 0
fi

# Parse and classify available updates
# No fake fallback version: an unreadable version stays empty, and the
# classifier then treats every macOS update as a major (gated) one.
CURRENT_VERSION="$(sw_vers -productVersion 2>/dev/null)" || CURRENT_VERSION=""
SYSTEM_PARSED_FILE="$(mktemp "${TMPDIR:-/tmp}/mac_update_sys_parsed.XXXXXX")" || exit 1
SYSTEM_PARSE_RC=0
python3 - "$SCRIPT_DIR" "$UPDATES" "$CURRENT_VERSION" > "$SYSTEM_PARSED_FILE" <<'PYEOF' || SYSTEM_PARSE_RC=$?
import sys
from pathlib import Path

repo_dir = Path(sys.argv[1])
sys.path.insert(0, str(repo_dir / "lib" / "python"))
from system_updates import classify_updates, parse_softwareupdate_list

raw_text = sys.argv[2]
cur_ver = sys.argv[3]
items = parse_softwareupdate_list(raw_text)
if not items or any("|" in str(it[key]) for it in items for key in ("label", "title", "version")):
    raise ValueError("unrecognized softwareupdate listing")
classified = classify_updates(items, cur_ver)

print(f"COUNT_TOTAL={len(items)}")
print(f"COUNT_SAME={len(classified['same_major'])}")
print(f"COUNT_MAJOR={len(classified['major'])}")
print(f"COUNT_OTHER={len(classified['other'])}")

for it in classified['same_major']:
    print(f"SAME|{it['label']}|{it['title']}|{it['version']}|{1 if it['restart'] else 0}")
for it in classified['other']:
    print(f"OTHER|{it['label']}|{it['title']}|{it['version']}|{1 if it['restart'] else 0}")
for it in classified['major']:
    print(f"MAJOR|{it['label']}|{it['title']}|{it['version']}|{1 if it['restart'] else 0}")
PYEOF

# A failed parser must never read as "no updates": report an error and stop.
if [ "$SYSTEM_PARSE_RC" -ne 0 ] || ! grep -q '^COUNT_TOTAL=' "$SYSTEM_PARSED_FILE" 2>/dev/null; then
    print_error "Could not read the softwareupdate listing (parser exit $SYSTEM_PARSE_RC)"
    rm -f "$SYSTEM_PARSED_FILE" 2>/dev/null || true
    if [ -n "$MAC_UPDATE_SESSION_DIR" ]; then
        echo "unknown" > "$MAC_UPDATE_SESSION_DIR/pending_system" 2>/dev/null || true
    fi
    exit 1
fi
COUNT_TOTAL="$(grep '^COUNT_TOTAL=' "$SYSTEM_PARSED_FILE" | cut -d= -f2)"
if [ -n "$MAC_UPDATE_SESSION_DIR" ]; then
    echo "${COUNT_TOTAL:-unknown}" > "$MAC_UPDATE_SESSION_DIR/pending_system" 2>/dev/null || true
fi

# Major upgrade policy check
ALLOW_MAJOR="${MAC_UPDATE_ALLOW_MAJOR_UPGRADE:-0}"
MAJOR_ALLOWED=0
if [ "$SYSTEM_MODE" != "notify" ] && grep -q '^MAJOR' "$SYSTEM_PARSED_FILE"; then
    while IFS='|' read -r kind label title version req_restart; do
        [ "$kind" = "MAJOR" ] || continue
        _major_mode="$(mu_override_mode system "$(system_bundle_for_title "$title")" "$label" "$title")"
        case "$_major_mode" in skip|manual) continue ;; esac
        print_warn "$(printf "$L_SYSTEM_MAJOR_AVAILABLE" "$title" "$version")"
        if [ "$ALLOW_MAJOR" = "1" ] && [ "${MAC_UPDATE_NONINTERACTIVE:-0}" != "1" ]; then
            # A preview never asks; it lists the allowed major upgrade.
            if [ "${MAC_UPDATE_YES:-0}" = "1" ] || [ "${MAC_UPDATE_DRY_RUN:-0}" = "1" ]; then
                MAJOR_ALLOWED=1
            elif [ -t 0 ]; then
                # shellcheck disable=SC2059
                if mac_update_prompt_yn "$(printf "$L_SYSTEM_MAJOR_CONFIRM" "$title")" n y; then
                    MAJOR_ALLOWED=1
                fi
            fi
        fi
    done < "$SYSTEM_PARSED_FILE"
fi

# Select labels to install
NORESTART_LABELS=()
RESTART_LABELS=()
ANY_RESTART=false
SYSTEM_RESTART_DECLINED=0
while IFS='|' read -r kind label title version req_restart; do
    case "$kind" in SAME|OTHER|MAJOR) ;; *) continue ;; esac
    should_install=0
    SYSTEM_LABEL_VERSIONS="$SYSTEM_LABEL_VERSIONS$label	$version
"
    # User overrides (lib/overrides.sh, group "system"): the terminal interface
    # writes bundle ids; labels, titles and "*" (all) also match.
    _sys_mode="$(mu_override_mode system "$(system_bundle_for_title "$title")" "$label" "$title")"
    if [ "$SYSTEM_MODE" = "notify" ] && [ "$_sys_mode" != "skip" ]; then
        _sys_mode=notify
    fi
    case "$_sys_mode" in
        skip)
            mu_item_end system "$label" skipped "$CURRENT_VERSION" "$version" "user override: skip" "" "$title"
            continue
            ;;
        manual)
            print_info "$title $version: update available (manual by user override)"
            mu_item_end system "$label" needs_you "$CURRENT_VERSION" "$version" "update available (manual)" manual_mode "$title"
            continue
            ;;
        notify)
            case "$title" in *"$version") display="$title" ;; *) display="$title $version" ;; esac
            print_info "$display: update available (MAC_UPDATE_SYSTEM_MODE=notify, not installed)"
            mu_item_end system "$label" needs_you "$CURRENT_VERSION" "$version" "update available (notify only)" notify_only "$title"
            continue
            ;;
    esac
    case "$kind" in
        SAME|OTHER)
            should_install=1
            ;;
        MAJOR)
            if [ "$MAJOR_ALLOWED" -eq 1 ]; then
                should_install=1
            else
                mu_item_end system "$label" skipped "$CURRENT_VERSION" "$version" "major macOS upgrade needs MAC_UPDATE_ALLOW_MAJOR_UPGRADE=1" major_upgrade_blocked "$title"
            fi
            ;;
    esac
    if [ "$should_install" -eq 1 ]; then
        if [ "$req_restart" = "1" ]; then
            RESTART_LABELS+=("$label")
            ANY_RESTART=true
        else
            NORESTART_LABELS+=("$label")
        fi
    fi
done < "$SYSTEM_PARSED_FILE"
rm -f "$SYSTEM_PARSED_FILE" 2>/dev/null || true

# -R lets softwareupdate reboot by itself: only an interactive run may pass it
# (the restart question is asked first). Silent runs never restart the Mac.
INSTALL_LABELS=("${NORESTART_LABELS[@]}" "${RESTART_LABELS[@]}")
mu_group_total system "${#INSTALL_LABELS[@]}"
for lbl in "${INSTALL_LABELS[@]}"; do
    [ -n "$lbl" ] || continue
    mu_item_start system "$lbl" "$lbl" "$CURRENT_VERSION" "$(system_label_version "$lbl")" apple
done

if [ "${#INSTALL_LABELS[@]}" -eq 0 ]; then
    if [ "$COUNT_TOTAL" -eq 0 ]; then
        print_ok "$L_SYSTEM_UPDATES_NONE"
    fi
    exit 0
fi

# ============================================================
# User confirmation & DRY-RUN
# ============================================================
if [ "${MAC_UPDATE_DRY_RUN:-0}" = "1" ]; then
    for lbl in "${NORESTART_LABELS[@]}"; do
        print_info "[DRY-RUN] Would run: sudo softwareupdate -i \"$lbl\" --verbose"
    done
    if [ "${#RESTART_LABELS[@]}" -gt 0 ] && [ "${MAC_UPDATE_NONINTERACTIVE:-0}" = "1" ]; then
        print_info "[DRY-RUN] Restart-required updates (${RESTART_LABELS[*]}) are not installed in a silent run; they are reported as needing you."
    elif [ "${#RESTART_LABELS[@]}" -gt 0 ]; then
        _restart_cmd="sudo softwareupdate -i"
        for lbl in "${RESTART_LABELS[@]}"; do
            _restart_cmd="$_restart_cmd \"$lbl\""
        done
        _restart_cmd="$_restart_cmd -R --verbose"
        print_info "[DRY-RUN] Would run: $_restart_cmd"
    fi
    system_items_end available "would install" "" "${NORESTART_LABELS[@]}"
    if [ "${MAC_UPDATE_NONINTERACTIVE:-0}" = "1" ]; then
        system_items_end available "restart required: run interactively to install" "" "${RESTART_LABELS[@]}"
    else
        system_items_end available "would install; the Mac restarts to finish" "" "${RESTART_LABELS[@]}"
    fi
    exit 0
fi

echo ""
print_warn "$L_SYSTEM_WARNING_TIME"
print_warn "$L_SYSTEM_WARNING_RESTART"
echo ""
# A scheduled/silent run (MAC_UPDATE_NONINTERACTIVE=1) installs what needs no
# restart (with a warm sudo timestamp) and reports restart-required labels as
# needing the user; it never waits for an answer.
if [ "${MAC_UPDATE_YES:-0}" != "1" ] && [ "${MAC_UPDATE_NONINTERACTIVE:-0}" != "1" ]; then
    # Mandatory even when update_all.sh confirmed the run (a restart is
    # consequential); an unanswered prompt lands in the declined branch.
    if ! mac_update_prompt_yn "$L_CONTINUE_PROMPT [T/n]: " n y; then
        system_items_end skipped "declined at the confirmation prompt" "$([ "${MAC_UPDATE_PROMPT_TIMED_OUT:-0}" = 1 ] && echo timeout)" "${INSTALL_LABELS[@]}"
        if [ "${MAC_UPDATE_PROMPT_TIMED_OUT:-0}" = "1" ]; then
            # Nobody answered: nothing is installed (safe), but do not call
            # that the user's choice.
            print_warn "$(printf "$L_SYSTEM_PROMPT_TIMEOUT_FMT" "$(mac_update_prompt_timeout)")"
        else
            print_info "$L_UPDATE_CANCELED"
        fi
        if [ -n "$MAC_UPDATE_SESSION_DIR" ]; then
            touch "$MAC_UPDATE_SESSION_DIR/system_skipped_by_user" 2>/dev/null || true
            [ "${MAC_UPDATE_PROMPT_TIMED_OUT:-0}" = "1" ] && { touch "$MAC_UPDATE_SESSION_DIR/system_prompt_timeout" 2>/dev/null || true; }
        fi
        exit 10
    fi
fi

if [ "$ANY_RESTART" = true ]; then
    echo ""
    print_warn "$L_SYSTEM_RESTART_REQUIRED"
    print_info "$L_SYSTEM_RESTART_AFTER_INFO"
    # Silent runs (--non-interactive, scheduled) never restart the Mac, and an
    # interactive run ALWAYS asks, even with -y: MAC_UPDATE_YES answers the other
    # prompts, never this one.
    if [ "${MAC_UPDATE_NONINTERACTIVE:-0}" = "1" ] || ! mac_update_prompt_yn "$L_SYSTEM_CONFIRM_RESTART " n y; then
        system_items_end needs_you "restart required: run interactively (or install from System Settings)" needs_restart "${RESTART_LABELS[@]}"
        # A deliberate decline is the user's choice, not a failure: never
        # install restart-required labels without -R, but still install the
        # no-restart labels and report the step as skipped by the user.
        if [ "${MAC_UPDATE_NONINTERACTIVE:-0}" = "1" ]; then
            print_warn "Restart required, not installed in a silent run: ${RESTART_LABELS[*]}. Run mac-update interactively or use System Settings."
        elif [ "${MAC_UPDATE_PROMPT_TIMED_OUT:-0}" = "1" ]; then
            print_warn "$(printf "$L_SYSTEM_PROMPT_TIMEOUT_RESTART_FMT" "$(mac_update_prompt_timeout)" "${RESTART_LABELS[*]}")"
        else
            print_warn "$(printf "${L_SYSTEM_RESTART_DECLINED_FMT:-Restart-required updates skipped at your request: %s. Install them later in System Settings or rerun.}" "${RESTART_LABELS[*]}")"
        fi
        if [ -n "$MAC_UPDATE_SESSION_DIR" ]; then
            # A silent run did not skip anything "by the user": it reports needs-you
            # (system_items_end above) and leaves the pending count only.
            if [ "${MAC_UPDATE_NONINTERACTIVE:-0}" != "1" ]; then
                touch "$MAC_UPDATE_SESSION_DIR/system_skipped_by_user" 2>/dev/null || true
                [ "${MAC_UPDATE_PROMPT_TIMED_OUT:-0}" = "1" ] && { touch "$MAC_UPDATE_SESSION_DIR/system_prompt_timeout" 2>/dev/null || true; }
            fi
            echo "${#RESTART_LABELS[@]}" > "$MAC_UPDATE_SESSION_DIR/pending_system" 2>/dev/null || true
        fi
        SYSTEM_RESTART_DECLINED=1
        RESTART_LABELS=()
        ANY_RESTART=false
        NEEDS_RESTART=false
        [ "${#NORESTART_LABELS[@]}" -eq 0 ] && exit 10
    fi
fi

# ============================================================
# Install system updates
# ============================================================
print_header "$L_SOFTWAREUPDATE_RUN"
echo -e "${CYAN}$L_SYSTEM_PLEASE_WAIT${NC}"
echo ""

if [ "${MAC_UPDATE_NO_SUDO:-0}" = "1" ]; then
    print_warn "System updates deferred: privileged authorization is unavailable."
    system_items_end needs_you "needs an administrator password" needs_password "${NORESTART_LABELS[@]}" "${RESTART_LABELS[@]}"
    exit 10
fi
if ! sudo -n true 2>/dev/null; then
    if [ ! -t 0 ] || [ "${MAC_UPDATE_NONINTERACTIVE:-0}" = "1" ]; then
        print_warn "System updates deferred: authenticate interactively and rerun."
        system_items_end needs_you "needs an administrator password" needs_password "${NORESTART_LABELS[@]}" "${RESTART_LABELS[@]}"
        exit 10
    fi
    # System updates are pending and the timestamp is cold: the one place a
    # run may ask a second time (Touch ID first, password as fallback).
    if ! mu_sudo_ensure "${L_SYSTEM_SUDO_PURPOSE:-macOS system updates}" --allow-password; then
        print_warn "System updates deferred: sudo authentication failed."
        system_items_end needs_you "sudo authentication failed" needs_password "${NORESTART_LABELS[@]}" "${RESTART_LABELS[@]}"
        exit 10
    fi
fi
INSTALL_FAILED=0

# First, install no-restart updates individually
for lbl in "${NORESTART_LABELS[@]}"; do
    print_step "Installing: $lbl..."
    system_guard_mark_mutation 0 "$lbl" || exit 10
    mu_item_progress system "$lbl" installing
    _su_failed=0
    # No -R here: a label that needs no restart never reboots the Mac.
    sudo -n softwareupdate -i "$lbl" --verbose || _su_failed=1
    if [ "$_su_failed" -ne 0 ]; then
        INSTALL_FAILED=1
        print_warn "Failed to install: $lbl"
        system_items_end failed "softwareupdate -i failed" unknown "$lbl"
    else
        system_items_end updated "" "" "$lbl"
        if [ -n "$MAC_UPDATE_SESSION_DIR" ]; then
            echo "$lbl" >> "$MAC_UPDATE_SESSION_DIR/system_installed_labels.txt" 2>/dev/null || true
        fi
    fi
done

# Then, install restart-required updates in ONE batch call
if [ "${#RESTART_LABELS[@]}" -gt 0 ]; then
    print_step "$(printf "$L_SYSTEM_INSTALLING_RESTART_BATCH_FMT" "${RESTART_LABELS[*]}")"
    # Defence in depth: a silent run never reaches a reboot, whatever got here.
    if [ "${MAC_UPDATE_NONINTERACTIVE:-0}" = "1" ]; then
        print_warn "Restart-required updates are not installed in a silent run: ${RESTART_LABELS[*]}"
        system_items_end needs_you "restart required: run interactively" needs_restart "${RESTART_LABELS[@]}"
        exit 10
    fi
    system_guard_mark_mutation 1 "${RESTART_LABELS[@]}" || exit 10
    if ! sudo -n softwareupdate -i "${RESTART_LABELS[@]}" -R --verbose; then
        INSTALL_FAILED=1
        print_warn "$(printf "$L_SYSTEM_RESTART_BATCH_FAILED_FMT" "${RESTART_LABELS[*]}")"
        system_items_end failed "softwareupdate -i failed" unknown "${RESTART_LABELS[@]}"
    else
        system_items_end updated "installed; the Mac restarts to finish" "" "${RESTART_LABELS[@]}"
        if [ -n "$MAC_UPDATE_SESSION_DIR" ]; then
            for lbl in "${RESTART_LABELS[@]}"; do
                echo "$lbl" >> "$MAC_UPDATE_SESSION_DIR/system_installed_labels.txt" 2>/dev/null || true
            done
        fi
    fi
fi

if [ "$INSTALL_FAILED" -ne 0 ]; then
    print_warn "$L_SYSTEM_SOME_FAILED"
    exit 1
fi

if [ "$ANY_RESTART" = true ]; then
    print_ok "$L_SYSTEM_RESTARTING"
else
    print_ok "$L_SYSTEM_DONE_OK"
    print_ok "$L_SYSTEM_NO_RESTART_NEEDED"
    # Remeasure pending updates after install without restart
    POST_UPDATES_EXIT=0
    POST_UPDATES=$(env LANG=C LC_ALL=C softwareupdate -l 2>&1) || POST_UPDATES_EXIT=$?
    system_guard_verify_nonrestart "$POST_UPDATES_EXIT" "$POST_UPDATES" || true
    if [ -n "$MAC_UPDATE_SESSION_DIR" ]; then
        echo "$POST_UPDATES" > "$MAC_UPDATE_SESSION_DIR/system_available.txt" 2>/dev/null || true
        if [ "$POST_UPDATES_EXIT" -ne 0 ]; then
            echo "unknown" > "$MAC_UPDATE_SESSION_DIR/pending_system" 2>/dev/null || true
        elif echo "$POST_UPDATES" | grep -q "No new software available"; then
            echo "0" > "$MAC_UPDATE_SESSION_DIR/pending_system" 2>/dev/null || true
        else
            rem_cnt=$(python3 - "$SCRIPT_DIR" "$POST_UPDATES" <<'PYEOF'
import sys
from pathlib import Path
repo_dir = Path(sys.argv[1])
sys.path.insert(0, str(repo_dir / "lib" / "python"))
from system_updates import parse_softwareupdate_list
raw_text = sys.argv[2]
print(len(parse_softwareupdate_list(raw_text)))
PYEOF
)
            echo "${rem_cnt:-unknown}" > "$MAC_UPDATE_SESSION_DIR/pending_system" 2>/dev/null || true
        fi
    fi
fi

# ── Snapshot systemu PO aktualizacji ─────────────────────────
if [ -n "$MAC_UPDATE_SESSION_DIR" ]; then
    print_info "$L_SYSTEM_SAVING_AFTER"
    sw_vers > "$MAC_UPDATE_SESSION_DIR/system_after.txt" 2>/dev/null || true
    # Check if version changed
    if [ -f "$MAC_UPDATE_SESSION_DIR/system_before.txt" ]; then
        BEFORE_VER=$(grep ProductVersion "$MAC_UPDATE_SESSION_DIR/system_before.txt" | awk '{print $2}' 2>/dev/null || echo "?")
        AFTER_VER=$(sw_vers -productVersion 2>/dev/null || echo "?")
        if [ "$BEFORE_VER" != "$AFTER_VER" ]; then
            print_ok "$L_SYSTEM_UPGRADED $BEFORE_VER → $AFTER_VER"
            echo "${BEFORE_VER}|${AFTER_VER}" > "$MAC_UPDATE_SESSION_DIR/system_upgrade.txt"
        else
            # Version unchanged: check if an update was staged and requires restart
            if [ "$NEEDS_RESTART" = true ]; then
                print_info "$L_SYSTEM_UPDATE_STAGED $AFTER_VER"
                print_warn "$L_SYSTEM_RESTART_REQUIRED_TO_APPLY"
            else
                print_info "$L_SYSTEM_VERSION_UNCHANGED $AFTER_VER"
            fi
        fi
    fi
fi

echo ""
print_header "$L_SYSTEM_SCRIPT_DONE"

# A declined restart leaves restart-required labels pending: soft, skipped by user.
[ "${SYSTEM_RESTART_DECLINED:-0}" = "1" ] && exit 10
exit 0
