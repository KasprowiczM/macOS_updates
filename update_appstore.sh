#!/usr/bin/env bash
# shellcheck disable=SC2153  # L_* variables are loaded dynamically by i18n/loader.sh.
# ============================================================
# SKRYPT 2: Aktualizacja aplikacji z Mac App Store
# ============================================================
# Autor: Antigravity AI | Zaktualizowano: 2026-03-31
set -o pipefail
# Homebrew can remove /opt/homebrew/bin/python3 (or any other symlink) while
# this process is running. Without checkhash, bash keeps calling the stale
# hashed path ("No such file or directory") instead of re-searching PATH.
shopt -s checkhash

# Jeśli MAC_UPDATE_SESSION_DIR jest ustawiony, zapisuje snapshoty
# mas list przed i po aktualizacji.
#
# Strategia dwutorowa:
#   TOR 1 — sudo mas upgrade
#     Aktualizuje wszystkie natywne aplikacje macOS z App Store.
#     Wymaga sudo (macOS entitlement change, see https://github.com/orgs/Homebrew/discussions/6550).
#
#   TOR 2 — Automatyzacja GUI App Store (AppleScript)
#     Aktualizuje aplikacje iPad na Apple Silicon (np. UniFi,
#     WiFiman, myCANAL), których mas jawnie nie obsługuje.
#     Wymaga jednorazowego uprawnienia Accessibility dla terminala.
#
# Wymagania:
#   - Homebrew  (wykrywany automatycznie)
#   - mas 4.1+  (instalowany/aktualizowany automatycznie)
#   - sudo      (hasło przy mas upgrade)
#   - Accessibility dla terminala (sprawdzane i instruowane)
#
# Zmienne środowiskowe:
#   MAS_NO_AUTO_INDEX=1  — wyłącza auto-indeksowanie Spotlight przez mas
#   MAC_UPDATE_MAS_CHECK_TIMEOUT=120 — limit zapytania mas outdated (sekundy)
#   MAC_UPDATE_MAS_UPGRADE_TIMEOUT=1800 — limit sudo mas upgrade (sekundy)
#     (domyślnie włączone tu, eliminuje ściany ostrzeżeń o niewindeksowanych
#      aplikacjach App Store przy każdym wywołaniu mas list/upgrade/outdated)
# ============================================================

# Kolory
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
BOLD='\033[1m'
NC='\033[0m'

# Katalog z skryptami
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"

. "$SCRIPT_DIR/lib/platform.sh"
mac_update_require_supported_platform || exit 1

# ── i18n: load language strings ──────────────────────────────
. "$SCRIPT_DIR/i18n/loader.sh"
. "$SCRIPT_DIR/lib/cli.sh"
. "$SCRIPT_DIR/lib/ui.sh"
. "$SCRIPT_DIR/lib/severity.sh"
mac_update_severity_init
. "$SCRIPT_DIR/lib/proc.sh"
. "$SCRIPT_DIR/lib/version.sh"
. "$SCRIPT_DIR/lib/appstore_ios.sh"
. "$SCRIPT_DIR/lib/events.sh"
. "$SCRIPT_DIR/lib/sudo_session.sh"
. "$SCRIPT_DIR/lib/overrides.sh"

# Suppress mas Spotlight auto-indexing warnings
export MAS_NO_AUTO_INDEX=1
MAS_CHECK_TIMEOUT="${MAC_UPDATE_MAS_CHECK_TIMEOUT:-120}"
MAS_UPGRADE_TIMEOUT="${MAC_UPDATE_MAS_UPGRADE_TIMEOUT:-1800}"
case "$MAS_CHECK_TIMEOUT:$MAS_UPGRADE_TIMEOUT" in
    *[!0-9:]*|:*|*:) print_error "Invalid mas timeout configuration."; exit 1 ;;
esac
if [ "$MAS_CHECK_TIMEOUT" -le 0 ] || [ "$MAS_UPGRADE_TIMEOUT" -le 0 ]; then
    print_error "mas timeouts must be positive integers."
    exit 1
fi

# ============================================================
print_header "$L_SCRIPT_TITLE_APPSTORE"
if [ "${MAC_UPDATE_DRY_RUN:-0}" = "1" ]; then
    # Preview: the same checks as a real run; it stops before Track 1 (see
    # "PREVIEW STOP" below). No sudo, no GUI, no tool installs.
    print_warn "DRY-RUN mode — App Store updates are checked, nothing is installed"
fi

# ============================================================
# STEP 0: Check mas without installing or upgrading it
# ============================================================
print_header "$L_APPSTORE_CHECKING_MAS"
if ! command -v mas >/dev/null 2>&1; then
    print_warn "source_unavailable: ${L_APPSTORE_SOURCE_UNAVAILABLE:-mas 4.1 or newer is required. Install or upgrade it separately, for example with Homebrew.}"
    mu_item_end appstore mas needs_you "" "" "mas 4.1 or newer is missing; run: mac-update prepare" requirement_missing "mas"
    exit 10
fi
MAS_VER=$(mas version 2>/dev/null || echo "0.0.0")
MAS_MAJOR=$(echo "$MAS_VER" | cut -d'.' -f1)
MAS_MINOR=$(echo "$MAS_VER" | cut -d'.' -f2)
case "$MAS_MAJOR:$MAS_MINOR" in
    *[!0-9:]*|:*|*:) MAS_MAJOR=0; MAS_MINOR=0 ;;
esac
if [ "$MAS_MAJOR" -lt 4 ] || { [ "$MAS_MAJOR" -eq 4 ] && [ "$MAS_MINOR" -lt 1 ]; }; then
    print_warn "source_unavailable: ${L_APPSTORE_SOURCE_UNAVAILABLE:-mas 4.1 or newer is required. Install or upgrade it separately, for example with Homebrew.}"
    mu_item_end appstore mas needs_you "" "" "mas 4.1 or newer is missing; run: mac-update prepare" requirement_missing "mas"
    exit 10
fi
print_ok "$L_MAS_VERSION $MAS_VER"

# ============================================================
# STEP 1: Check App Store login
# ============================================================
print_header "$L_APPSTORE_CHECK"

if [ "$MAS_MAJOR" -ge 5 ]; then
    print_info "${L_APPSTORE_MAS5_NO_ACCOUNT:-mas >= 5 does not provide 'account'; verifying access via 'mas list'}"
else
    if mas account >/dev/null 2>&1; then
        print_ok "App Store account detected (identifier not displayed)"
    else
        print_warn "$L_APPSTORE_LOGIN_UNSTABLE"
        print_info "$L_APPSTORE_VERIFY_ACCESS"
    fi
fi

if ! mas list &> /dev/null; then
    print_error "$L_APPSTORE_NO_ACCESS"
    print_info "$L_APPSTORE_LOGIN_MANUALLY"
    [ "${MAC_UPDATE_DRY_RUN:-0}" = "1" ] || open -a "App Store"
    exit 1
fi
print_ok "$L_APPSTORE_ACCESS_CONFIRMED"

# ============================================================
# STEP 2: LIST INSTALLED APPS
# ============================================================
print_header "$L_INSTALLED_APPS"
print_info "$L_IPAD_APPS_NOTE"
echo ""
MAS_LIST_OUT="$(mas list 2>&1)"
[ -n "$MAS_LIST_OUT" ] && printf '%s\n' "$MAS_LIST_OUT"
echo ""
# Every installed app is checked, so every installed app gets a row: the total
# is known as soon as the list is.
mu_group_total appstore "$(printf '%s\n' "$MAS_LIST_OUT" | awk '$1 ~ /^[0-9]+$/' | wc -l | tr -d ' ')"

# Numeric App Store IDs out of a `mas outdated` listing. Used to drive TRACK 1
# from the set this run actually measured, instead of letting `mas upgrade`
# re-enumerate it in root's context — see mas_upgrade_ids() below.
mas_outdated_ids() {
    printf '%s\n' "$1" | awk '$1 ~ /^[0-9]+$/ { print $1 }'
}

# One `mas outdated` probe, in whichever mode this mas build supports.
mas_probe_outdated() {
    if [ "$MAS_OUTDATED_MODE" = "accurate" ]; then
        run_with_timeout "$MAS_CHECK_TIMEOUT" mas outdated --accurate 2>&1
    else
        run_with_timeout "$MAS_CHECK_TIMEOUT" mas outdated 2>&1
    fi
}

MAS_OUTDATED_MODE="default"
if mas outdated --help 2>&1 | grep -q -- '--accurate'; then
    MAS_OUTDATED_MODE="accurate"
fi
if [ "$MAS_OUTDATED_MODE" = "accurate" ]; then
    NATIVE_OUTDATED=$(run_with_timeout "$MAS_CHECK_TIMEOUT" mas outdated --accurate 2>&1)
    MAS_OUTDATED_EXIT=$?
else
    NATIVE_OUTDATED=$(run_with_timeout "$MAS_CHECK_TIMEOUT" mas outdated 2>&1)
    MAS_OUTDATED_EXIT=$?
fi
if [ "$MAS_OUTDATED_EXIT" -ne 0 ]; then
    if [ "$MAS_OUTDATED_MODE" = "accurate" ]; then print_warn "$L_APPSTORE_MAS_OUTDATED_ACCURATE_UNKNOWN"; else print_warn "$L_APPSTORE_MAS_OUTDATED_UNKNOWN"; fi
    [ -n "$NATIVE_OUTDATED" ] && printf '%s\n' "$NATIVE_OUTDATED"
    SOFT_FAIL=1
    exit "$(mac_update_severity_exit_code)"
fi
# `mas outdated` line: "<id> <name> (<installed> -> <available>)".
mas_line_name() { printf '%s\n' "$1" | sed -E 's/^[[:space:]]*[0-9]+[[:space:]]+//; s/[[:space:]]+\([^()]*\)[[:space:]]*$//'; }
mas_line_from() { printf '%s\n' "$1" | sed -nE 's/.*\(([^()]*) -> [^()]*\)[[:space:]]*$/\1/p' | sed -E 's/[[:space:]]+$//'; }
mas_line_to() { printf '%s\n' "$1" | sed -nE 's/.*\([^()]* -> ([^()]*)\)[[:space:]]*$/\1/p'; }
# `mas list` line: "<id> <name> (<installed>)".
mas_list_version() { printf '%s\n' "$1" | sed -nE 's/.*\(([^()]*)\)[[:space:]]*$/\1/p'; }

# `mas upgrade` writes its progress with carriage returns and no final newline,
# so a message can end up glued to the next "==> ..." line ("Update progress
# cannot be displayed==> Updated ..."). Split on CR and before every "==> ",
# and drop the progress notice itself (it only means there is no terminal).
mas_clean_output() {
    printf '%s\n' "$1" | tr '\r' '\n' | awk '
        {
            line = $0
            while ((i = index(line, "==> ")) > 1) {
                head = substr(line, 1, i - 1)
                if (head !~ /^[[:space:]]*$/) print head
                line = substr(line, i)
            }
            print line
        }' | sed -E 's/Update progress cannot be displayed//' | awk 'NF || !blank { print } { blank = !NF }'
}

# Item rows for the whole check: item_start for every installed app (plus any
# outdated id `mas list` did not show); an app that is not outdated ends right
# away as current. Outdated apps end after the final verification below (or in
# the override report); each id gets exactly one item_end.
# appstore_report_installed <installed listing> <outdated listing>
appstore_report_installed() {
    local installed="$1" outdated="$2" line id name from to seen="|" outdated_ids="|" total=0
    while IFS= read -r line; do
        id="$(printf '%s\n' "$line" | awk '{ print $1 }')"
        case "$id" in ''|*[!0-9]*) continue ;; esac
        outdated_ids="$outdated_ids$id|"
    done <<EOF_APPSTORE_OUTDATED_IDS
$outdated
EOF_APPSTORE_OUTDATED_IDS
    while IFS= read -r line; do
        id="$(printf '%s\n' "$line" | awk '{ print $1 }')"
        case "$id" in ''|*[!0-9]*) continue ;; esac
        case "$seen" in *"|$id|"*) continue ;; esac
        seen="$seen$id|"
        total=$((total + 1))
        name="$(mas_line_name "$line")"
        case "$outdated_ids" in
            *"|$id|"*)
                line="$(printf '%s\n' "$outdated" | awk -v id="$id" '$1 == id { print; exit }')"
                mu_item_start appstore "$id" "$(mas_line_name "$line")" "$(mas_line_from "$line")" "$(mas_line_to "$line")" app_store
                ;;
            *)
                from="$(mas_list_version "$line")"
                mu_item_start appstore "$id" "$name" "$from" "" app_store
                mu_item_end appstore "$id" current "$from" "$from" "" "" "$name"
                ;;
        esac
    done <<EOF_APPSTORE_INSTALLED_ROWS
$installed
EOF_APPSTORE_INSTALLED_ROWS
    # Outdated apps the listing did not show still get a row.
    while IFS= read -r line; do
        id="$(printf '%s\n' "$line" | awk '{ print $1 }')"
        case "$id" in ''|*[!0-9]*) continue ;; esac
        case "$seen" in *"|$id|"*) continue ;; esac
        seen="$seen$id|"
        total=$((total + 1))
        mu_item_start appstore "$id" "$(mas_line_name "$line")" "$(mas_line_from "$line")" "$(mas_line_to "$line")" app_store
    done <<EOF_APPSTORE_EXTRA_ROWS
$outdated
EOF_APPSTORE_EXTRA_ROWS
    APPSTORE_ITEM_TOTAL="$total"
}

# iPad apps (Track 2) are rows of the same group, so the live counts, the run
# summary and the history all describe the same set. Listing format from
# ios_apps_pending: name|id|installed|store.
appstore_ipad_open_rows() {
    local _row_name _row_id _row_inst _row_store _row_n=0
    while IFS='|' read -r _row_name _row_id _row_inst _row_store; do
        { [ -n "$_row_name" ] && [ -n "$_row_id" ]; } || continue
        _row_n=$((_row_n + 1))
        mu_item_start appstore "$_row_id" "$_row_name" "$_row_inst" "$_row_store" app_store
    done <<EOF_APPSTORE_IPAD_OPEN
$1
EOF_APPSTORE_IPAD_OPEN
    [ "$_row_n" -gt 0 ] && mu_group_total appstore "$(( ${APPSTORE_ITEM_TOTAL:-0} + _row_n ))"
    return 0
}

# appstore_ipad_close_rows <listing> <result> <reason> <detail> [still-pending listing]
# With a still-pending listing, apps missing from it are updated and the rest
# get <result>; without one every app gets <result>.
appstore_ipad_close_rows() {
    local _row_name _row_id _row_inst _row_store
    while IFS='|' read -r _row_name _row_id _row_inst _row_store; do
        { [ -n "$_row_name" ] && [ -n "$_row_id" ]; } || continue
        if [ -n "${5:-}" ] && ! printf '%s\n' "$5" | awk -F'|' -v id="$_row_id" '$2 == id { f = 1 } END { exit !f }'; then
            mu_item_end appstore "$_row_id" updated "$_row_inst" "$_row_store" "" "" "$_row_name"
        else
            mu_item_end appstore "$_row_id" "$2" "$_row_inst" "$_row_store" "$4" "$3" "$_row_name"
        fi
    done <<EOF_APPSTORE_IPAD_CLOSE
$1
EOF_APPSTORE_IPAD_CLOSE
    return 0
}

# User overrides (lib/overrides.sh, group "appstore", id = App Store id or
# app name). Prints the listing without overridden apps. With --report it also
# emits their item_end events (manual → needs_you, skip → skipped).
appstore_filter_overrides() {
    local listing="$1" report="${2:-}" line id name mode
    while IFS= read -r line; do
        id="$(printf '%s\n' "$line" | awk '{ print $1 }')"
        case "$id" in ''|*[!0-9]*) [ -n "$line" ] && printf '%s\n' "$line"; continue ;; esac
        name="$(mas_line_name "$line")"
        mode="$(mu_override_mode appstore "$id" "$name")"
        case "$mode" in
            skip)
                [ -n "$report" ] && mu_item_end appstore "$id" skipped "$(mas_line_from "$line")" "$(mas_line_to "$line")" "user override: skip" "" "$name"
                ;;
            manual)
                if [ -n "$report" ]; then
                    print_info "$name: update available (manual by user override)"
                    mu_item_end appstore "$id" needs_you "$(mas_line_from "$line")" "$(mas_line_to "$line")" "update available (manual)" manual_mode "$name"
                fi
                ;;
            *) printf '%s\n' "$line" ;;
        esac
    done <<EOF_APPSTORE_OVERRIDES
$listing
EOF_APPSTORE_OVERRIDES
}
# `mas outdated --accurate` is the authority on what is pending. `mas lookup`
# can lag behind it (2026-11-19: lookup said Keynote 15.4 and Numbers/Pages 16.0
# while accurate listed all three, and the 16.0 installs were real), so lookup
# only adds information to a row's detail; it never removes a pending id and
# never turns one into "current".
mas_lookup_version() {
    run_with_timeout "$MAS_CHECK_TIMEOUT" mas lookup "$1" 2>/dev/null \
        | awk '$1 == "Version" { print $NF; exit }'
}
# appstore_lookup_hint <outdated line>: " (App Store lookup lists X)" or empty.
appstore_lookup_hint() {
    local id cat
    id="$(printf '%s\n' "$1" | awk '{ print $1 }')"
    cat="$(mas_lookup_version "$id")"
    [ -n "$cat" ] && printf ' (App Store lookup lists %s)' "$cat"
    return 0
}
# appstore_still_pending_row <outdated line>: the needs_you row for an id that
# every attempt left pending. An app that is open gets the app_running reason.
appstore_still_pending_row() {
    local line="$1" id name from to hint
    id="$(printf '%s\n' "$line" | awk '{ print $1 }')"
    name="$(mas_line_name "$line")"; from="$(mas_line_from "$line")"; to="$(mas_line_to "$line")"
    hint="$(appstore_lookup_hint "$line")"
    if [ -n "$name" ] && pgrep -x "$name" >/dev/null 2>&1; then
        mu_item_end appstore "$id" needs_you "$from" "$to" "$name $from -> $to: the app is open, so the App Store could not replace it. Quit $name and run the update again" app_running "$name"
    else
        mu_item_end appstore "$id" needs_you "$from" "$to" "$name $from -> $to: mas could not install it (also tried --accurate)$hint. Open App Store > Updates and click Update" store_not_offered "$name"
    fi
}
NATIVE_OUTDATED_ALL="$NATIVE_OUTDATED"
APPSTORE_ITEM_TOTAL=""
appstore_report_installed "$MAS_LIST_OUT" "$NATIVE_OUTDATED_ALL"
_mas_listed="$(printf '%s\n' "$MAS_LIST_OUT" | awk '$1 ~ /^[0-9]+$/' | wc -l | tr -d ' ')"
[ -n "$APPSTORE_ITEM_TOTAL" ] && [ "$APPSTORE_ITEM_TOTAL" != "$_mas_listed" ] && mu_group_total appstore "$APPSTORE_ITEM_TOTAL"
appstore_filter_overrides "$NATIVE_OUTDATED_ALL" report >/dev/null
NATIVE_OUTDATED="$(appstore_filter_overrides "$NATIVE_OUTDATED_ALL")"

# PREVIEW STOP: a dry run reports what Track 1 and Track 2 would update from
# the same measurements a real run acts on, then ends before any change.
if [ "${MAC_UPDATE_DRY_RUN:-0}" = "1" ]; then
    while IFS= read -r _mas_line; do
        _mas_id="$(printf '%s\n' "$_mas_line" | awk '{ print $1 }')"
        case "$_mas_id" in ''|*[!0-9]*) continue ;; esac
        print_info "[DRY-RUN] Would update: $(mas_line_name "$_mas_line") ($(mas_line_from "$_mas_line") -> $(mas_line_to "$_mas_line"))"
        mu_item_end appstore "$_mas_id" available "$(mas_line_from "$_mas_line")" "$(mas_line_to "$_mas_line")" "would update (mas upgrade)" "" "$(mas_line_name "$_mas_line")"
    done <<EOF_APPSTORE_PREVIEW
$NATIVE_OUTDATED
EOF_APPSTORE_PREVIEW
    _IOS_SCAN="$(ios_apps_scan 2>/dev/null || true)"
    if [ -n "$_IOS_SCAN" ]; then
        _PENDING_RC=0
        _IOS_PENDING="$(ios_apps_pending 2>/dev/null)" || _PENDING_RC=$?
        if [ "$_PENDING_RC" -eq 2 ]; then
            print_warn "$L_APPSTORE_IOS_LOOKUP_FAILED"
            SOFT_FAIL=1
        elif [ -n "$_IOS_PENDING" ]; then
            printf '%s\n' "$_IOS_PENDING" | while IFS='|' read -r p_name p_id p_inst p_store; do
                [ -n "$p_name" ] && print_info "[DRY-RUN] Would update: $p_name ($p_inst -> $p_store)"
            done
            appstore_ipad_open_rows "$_IOS_PENDING"
            appstore_ipad_close_rows "$_IOS_PENDING" available "" "would update (App Store app)"
        fi
    fi
    [ -z "$NATIVE_OUTDATED" ] && [ -z "${_IOS_PENDING:-}" ] && print_ok "$L_APPSTORE_NO_UPDATES"
    exit "$(mac_update_severity_exit_code)"
fi

if [ -z "$NATIVE_OUTDATED" ]; then
    print_ok "$L_APPSTORE_NO_UPDATES"
else
    print_info "Pending native App Store updates:"
    printf '%s\n' "$NATIVE_OUTDATED"
fi
if [ -n "${MAC_UPDATE_SESSION_DIR:-}" ]; then
    {
        echo "=== mas outdated before TRACK 1 ==="
        printf '%s\n' "$NATIVE_OUTDATED"
    } >> "$MAC_UPDATE_SESSION_DIR/appstore_diag.txt" 2>/dev/null || true
fi

# ============================================================
# STEP 3: CONFIRMATION
# ============================================================
# Ask only when there is something to do. With no native update pending the
# question (and the Accessibility warning) is noise: Track 2 decides from the
# App Store lookup whether the GUI is needed and asks right before using it.
# (2026-09-28 run: "run both updates? [T/n]" with nothing pending anywhere.)
APPSTORE_CONFIRMED=0
appstore_confirm() {
    [ "${MAC_UPDATE_YES:-0}" = "1" ] && return 0
    # Already confirmed once by update_all.sh: do not ask again mid-run.
    [ "${MAC_UPDATE_PARENT_CONFIRMED:-0}" = "1" ] && return 0
    mac_update_prompt_yn "${1:-$L_CONFIRM_UPDATE} [T/n]: " n y
}
if [ -n "$NATIVE_OUTDATED" ]; then
    # Only Track 1 is certain to run here; Track 2 (App Store GUI) announces
    # itself later, and only when it really has something to do.
    # Said once: the Track 1 header below prints it again right after, so the
    # early line is only for a run that is about to ask the question.
    if [ "${MAC_UPDATE_YES:-0}" != "1" ] && [ "${MAC_UPDATE_PARENT_CONFIRMED:-0}" != "1" ]; then
        echo "    $L_TOR_1_HEADER"
        echo ""
    fi
    if ! appstore_confirm; then
        print_info "$L_UPDATE_CANCELED"
        # Nothing was updated: close every pending row so none stays open.
        while IFS= read -r _mas_line; do
            _mas_id="$(printf '%s\n' "$_mas_line" | awk '{ print $1 }')"
            case "$_mas_id" in ''|*[!0-9]*) continue ;; esac
            if [ "${MAC_UPDATE_PROMPT_TIMED_OUT:-0}" = "1" ]; then
                mu_item_end appstore "$_mas_id" needs_you "$(mas_line_from "$_mas_line")" "$(mas_line_to "$_mas_line")" "no answer; update not started" timeout "$(mas_line_name "$_mas_line")"
            else
                mu_item_end appstore "$_mas_id" skipped "$(mas_line_from "$_mas_line")" "$(mas_line_to "$_mas_line")" "update not confirmed" "" "$(mas_line_name "$_mas_line")"
            fi
        done <<EOF_APPSTORE_DECLINED
$NATIVE_OUTDATED
EOF_APPSTORE_DECLINED
        # An unanswered prompt skipped the updates: soft, not a clean "no".
        [ "${MAC_UPDATE_PROMPT_TIMED_OUT:-0}" = "1" ] && exit 10
        exit 0
    fi
    APPSTORE_CONFIRMED=1
fi

# Second measurement, then one retry per still-pending id in the INVOKING
# USER's session (receipts and the Apple ID belong to the user, not root).
appstore_user_session_retry() {
    MAS_TOR1_LEFT="$(appstore_filter_overrides "$(mas_probe_outdated)")"
    MAS_TOR1_LEFT_IDS="$(mas_outdated_ids "$MAS_TOR1_LEFT")"
    if [ -n "$MAS_TOR1_LEFT_IDS" ]; then
        print_warn "${L_APPSTORE_MAS_RETRY_USER_SESSION:-sudo mas upgrade left these App Store updates pending; retrying in the user session:}"
        printf '%s\n' "$MAS_TOR1_LEFT" | awk '$1 ~ /^[0-9]+$/ { print "  • " $0 }'
        for MAS_RETRY_ID in $MAS_TOR1_LEFT_IDS; do
            retry_line="$(printf '%s\n' "$MAS_TOR1_LEFT" | grep "^[[:space:]]*$MAS_RETRY_ID" | head -n 1)"
            [ -z "$retry_line" ] && retry_line="$MAS_RETRY_ID"
            print_step "$(printf "$L_APPSTORE_RETRY_ITEM_FMT" "$retry_line")"
            MAS_RETRY_OUT=$(run_with_timeout "$MAS_UPGRADE_TIMEOUT" \
                env MAS_NO_AUTO_INDEX=1 mas upgrade "$MAS_RETRY_ID" 2>&1)
            MAS_RETRY_EXIT=$?
            if [ -n "$MAS_RETRY_OUT" ]; then
                mas_clean_output "$MAS_RETRY_OUT"
            fi
            if [ "$MAS_RETRY_EXIT" -ne 0 ]; then
                print_warn "User-session retry failed for App Store id $MAS_RETRY_ID (exit=$MAS_RETRY_EXIT)"
            fi
            # Plain `mas upgrade` uses the fast "inaccurate" logic and can exit 0
            # without doing anything for an id the accurate probe reported.
            # Verify by installed version; if unchanged, retry once with --accurate.
            retry_from="$(mas_line_from "$retry_line")"
            retry_now="$(mas_list_version "$(mas list 2>/dev/null | awk -v id="$MAS_RETRY_ID" '$1 == id { print; exit }')")"
            if [ -n "$retry_from" ] && [ "$retry_now" = "$retry_from" ] \
               && mas upgrade --help 2>&1 | grep -q -- '--accurate'; then
                print_step "Retrying with mas upgrade --accurate: $retry_line"
                MAS_RETRY_OUT=$(run_with_timeout "$MAS_UPGRADE_TIMEOUT" \
                    env MAS_NO_AUTO_INDEX=1 mas upgrade --accurate "$MAS_RETRY_ID" 2>&1)
                MAS_RETRY_EXIT=$?
                [ -n "$MAS_RETRY_OUT" ] && mas_clean_output "$MAS_RETRY_OUT"
                if [ "$MAS_RETRY_EXIT" -ne 0 ]; then
                    print_warn "Accurate retry failed for App Store id $MAS_RETRY_ID (exit=$MAS_RETRY_EXIT)"
                fi
            fi
            if [ -n "${MAC_UPDATE_SESSION_DIR:-}" ]; then
                {
                    echo "=== TRACK 1 user-session retry: $retry_line (exit=$MAS_RETRY_EXIT) ==="
                    printf '%s\n' "$MAS_RETRY_OUT"
                } >> "$MAC_UPDATE_SESSION_DIR/appstore_diag.txt" 2>/dev/null || true
            fi
        done
    fi
}

# ============================================================
# TRACK 1: sudo mas upgrade (native macOS apps)
# ============================================================
print_header "$L_TOR_1_HEADER"
# Say "enter password" only when a prompt can really appear (cold timestamp,
# prompting allowed, no earlier attempt in this run).
[ -n "$NATIVE_OUTDATED" ] && mu_sudo_will_prompt && print_info "$L_TOR_1_SUDO_MSG"
echo ""

# ── mas snapshot BEFORE update ───────────────────────────────
if [ -n "$MAC_UPDATE_SESSION_DIR" ]; then
    print_info "$L_SNAPSHOT_BEFORE"
    if ! mas list 2>/dev/null > "$MAC_UPDATE_SESSION_DIR/mas_before.txt"; then
        print_warn "Could not save the pre-update App Store snapshot."
        SOFT_FAIL=1
    fi
fi

if [ -z "$NATIVE_OUTDATED" ]; then
    print_ok "$L_APPSTORE_TOR1_SKIPPED"
else
    if [ "${MAC_UPDATE_NO_SUDO:-0}" = "1" ] \
       || { { [ ! -t 0 ] || [ "${MAC_UPDATE_NONINTERACTIVE:-0}" = "1" ]; } && ! sudo -n true 2>/dev/null; }; then
        print_info "$L_APPSTORE_NO_SUDO_SKIPPED"
        SOFT_FAIL=1
        APPSTORE_NEEDS_SUDO=1
    elif mu_sudo_ensure "${L_APPSTORE_SUDO_PURPOSE:-App Store updates}"; then
        # Explicit IDs, never a bare `mas upgrade`. A bare upgrade makes mas
        # re-enumerate the outdated set itself, and under `sudo` that
        # enumeration runs in root's context rather than the context this run
        # measured. On 2026-09-01 the pre-scan listed Copilot AND WhatsApp;
        # `sudo mas upgrade` upgraded Copilot, never mentioned WhatsApp, and the
        # run closed with "unverified" while WhatsApp sat at 26.33.73 with
        # 26.34.72 available. Driving the command from MAS_TOR1_IDS removes the
        # enumeration from the equation: what the run measured is what it acts
        # on, and anything left outdated afterwards is a real failure worth
        # reporting rather than a list that quietly differed.
        MAS_TOR1_IDS="$(mas_outdated_ids "$NATIVE_OUTDATED" | tr '\n' ' ')"
        MAS_TOR1_IDS="${MAS_TOR1_IDS% }"
        if [ -n "$MAS_TOR1_IDS" ]; then
            # shellcheck disable=SC2086  # IDs are numeric, word splitting is intended
            # The watchdog lives INSIDE the root command: a user-level timeout
            # cannot signal a root child. perl's alarm survives exec and
            # SIGALRM (142) ends mas as root; the outer limit is a backstop.
            MAS_TOR1_OUT=$(run_with_timeout "$((MAS_UPGRADE_TIMEOUT + 30))" \
                sudo -n env MAS_NO_AUTO_INDEX=1 /usr/bin/perl -e 'alarm shift; exec @ARGV or exit 127' \
                "$MAS_UPGRADE_TIMEOUT" mas upgrade $MAS_TOR1_IDS 2>&1)
            MAS_TOR1_EXIT=$?
            [ "$MAS_TOR1_EXIT" -eq 142 ] && MAS_TOR1_EXIT=124
        else
            MAS_TOR1_OUT="App Store queue contained no valid numeric IDs; upgrade deferred."
            MAS_TOR1_EXIT=10
            SOFT_FAIL=1
        fi
    else
        # The run's single authorization was not given (mu_sudo_ensure never asks
        # twice): soft, the native items end as needs_you (needs_password).
        print_info "${L_APPSTORE_SUDO_DECLINED:-Administrator authorization was not given at the start of the run; native App Store updates are left for you.}"
        SOFT_FAIL=1
        APPSTORE_NEEDS_SUDO=1
    fi
    if [ "${APPSTORE_NEEDS_SUDO:-0}" = "1" ]; then
        :
    elif [ "$MAS_TOR1_EXIT" -eq 10 ]; then
        print_warn "$MAS_TOR1_OUT"
    elif [ "$MAS_TOR1_EXIT" -eq 0 ]; then
        mas_clean_output "$MAS_TOR1_OUT"
        print_ok "${L_APPSTORE_MAS_UPGRADE_COMPLETED:-mas upgrade command completed; the final queue check will verify installation.}"

        # Second measurement, then one retry in the INVOKING USER's session for
        # whatever the sudo pass left behind. App Store receipts and the signed-in
        # Apple ID belong to the user, not to root; `mas upgrade 310633997` run as
        # the user completed in three seconds on 2026-09-02 for the same WhatsApp
        # update the sudo pass had skipped. The retry is deliberately per-ID and
        # runs exactly once — it is a fallback for a context mismatch, not a loop,
        # and the final queue check still has the last word on what installed.
        appstore_user_session_retry
    else
        mas_clean_output "$MAS_TOR1_OUT"
        if [ "$MAS_TOR1_EXIT" -eq 124 ]; then
            print_warn "sudo mas upgrade exceeded ${MAS_UPGRADE_TIMEOUT}s and was stopped."
        fi
        print_warn "$L_TOR_1_ERROR"
        HARD_FAIL=1
        # One failing app must not leave the others behind: retry what is
        # still pending one id at a time in the user session.
        appstore_user_session_retry
        if [ -n "${MAC_UPDATE_SESSION_DIR:-}" ]; then
            {
                echo "=== TRACK 1 (sudo mas upgrade) FAILED ==="
                echo "exit=$MAS_TOR1_EXIT"
                echo "--- output ---"
                printf '%s\n' "$MAS_TOR1_OUT"
            } >> "$MAC_UPDATE_SESSION_DIR/appstore_diag.txt" 2>/dev/null || true
        fi
    fi
fi

# ============================================================
# TRACK 2: App Store GUI automation (iPad apps and others)
# The header and the Accessibility check appear only when the GUI will run.
# ============================================================

_IOS_SCAN="$(ios_apps_scan 2>/dev/null || true)"
if [ -n "${MAC_UPDATE_SESSION_DIR:-}" ]; then
    printf '%s\n' "$_IOS_SCAN" | while IFS='|' read -r name id ver path; do
        n="${name:-$(basename "$path" .app)}"   # store name, same in the live rows and the summary
        [ -n "$n" ] && echo "$n|$ver"
    done > "$MAC_UPDATE_SESSION_DIR/appstore_ios_before.txt"
fi

_TRACK2_SKIP_GUI=0
APPSTORE_TOR2_BRANCH="unexpected"
APPSTORE_TOR2_BACKGROUND=0

if [ -z "$_IOS_SCAN" ]; then
    print_info "$L_APPSTORE_IOS_NONE_INSTALLED"
    _TRACK2_SKIP_GUI=1
    APPSTORE_TOR2_BRANCH="no_ipad_apps"
else
    _IOS_PENDING=""
    _PENDING_RC=0
    _IOS_PENDING="$(ios_apps_pending 2>/dev/null)" || _PENDING_RC=$?

    if [ "$_PENDING_RC" -eq 2 ]; then
        print_warn "$L_APPSTORE_IOS_LOOKUP_FAILED"
    elif [ -z "$_IOS_PENDING" ]; then
        print_ok "$L_APPSTORE_IOS_ALL_CURRENT"
        _TRACK2_SKIP_GUI=1
        APPSTORE_TOR2_BRANCH="all_current"
        APPSTORE_TOR2_BACKGROUND=0
    else
        printf '%s\n' "$_IOS_PENDING" | while IFS='|' read -r p_name p_id p_inst p_store; do
            [ -n "$p_name" ] && print_info "$(printf "$L_APPSTORE_IOS_PENDING_FMT" "$p_name" "$p_inst" "$p_store")"
        done
        appstore_ipad_open_rows "$_IOS_PENDING"

        if [ "${MAC_UPDATE_NONINTERACTIVE:-0}" = "1" ] || [ ! -t 0 ]; then
            print_warn "$L_APPSTORE_IOS_NEEDS_INTERACTIVE"
            SOFT_FAIL=1
            _TRACK2_SKIP_GUI=1
            APPSTORE_TOR2_BRANCH="needs_interactive"
            if [ -n "${MAC_UPDATE_SESSION_DIR:-}" ]; then
                printf '%s\n' "$_IOS_PENDING" > "$MAC_UPDATE_SESSION_DIR/appstore_ios_pending.txt"
            fi
        fi
    fi
fi

if [ "$_TRACK2_SKIP_GUI" -eq 0 ]; then
    if [ "${MAC_UPDATE_NONINTERACTIVE:-0}" = "1" ] || [ ! -t 0 ]; then
        print_info "$L_APPSTORE_NONINTERACTIVE_SKIPPED"
        _TRACK2_SKIP_GUI=1
    fi
fi

if [ "$_TRACK2_SKIP_GUI" -eq 0 ] && [ "$APPSTORE_CONFIRMED" -eq 0 ]; then
    # Track 2 only (no native update pending): say what will happen and ask the
    # Track-2-specific question. The Accessibility check itself runs right after.
    print_info "$L_TRACK2_ONLY_INFO"
    if ! appstore_confirm "$L_CONFIRM_TRACK2"; then
        print_info "$L_UPDATE_CANCELED"
        _TRACK2_SKIP_GUI=1
        APPSTORE_TOR2_BRANCH="declined"
    fi
fi

if [ "$_TRACK2_SKIP_GUI" -eq 0 ]; then
print_header "$L_TOR_2_HEADER"
print_info "$L_TOR_2_IPAD_NOTE"
print_info "$L_TOR_2_SOLUTION"
echo ""
print_step "$L_AX_PERMISSION_CHECK"

AX_TEST=$(osascript -e 'tell application "System Events" to return name of first process whose frontmost is true' 2>&1)

# `--` terminates option parsing: the AppleScript error number -1743
# (errAEEventNotPermitted) begins with a dash and would otherwise be consumed as
# grep options ("grep: invalid option -- \" on BSD grep), which silently turned a
# denied-permission probe into a pass.
if printf '%s\n' "$AX_TEST" | grep -qi -e '(-1743)' -e 'not allowed' -e 'assistive' -e 'accessibility' -e 'not authorized'; then
    echo ""
    print_error "$L_AX_PERMISSION_DENIED"
    echo ""
    echo -e "  ${BOLD}$L_AX_FIX_STEPS${NC}"
    echo "    $L_AX_FIX_STEP_1"
    echo "    $L_AX_FIX_STEP_2"
    echo "       • Terminal.app  → /Applications/Utilities/Terminal.app"
    echo "       • Warp.app      → /Applications/Warp.app"
    echo "       • iTerm.app     → /Applications/iTerm.app"
    echo "    $L_AX_FIX_STEP_3"
    echo ""
    print_info "$L_AX_OPEN_SETTINGS"
    open "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"
    echo ""
    print_warn "$L_AX_RERUN_SCRIPT"
    print_warn "$L_SCRIPT_2_SUMMARY_TOR1"
    echo ""
    print_header "⚠️  SCRIPT 2 FINISHED — ACCESSIBILITY CONFIGURATION REQUIRED"
    exit 2
fi

print_ok "$L_AX_COMPLETE"
echo ""
print_step "$L_APPSTORE_OPEN"

GUI_TIMEOUT="${MAC_UPDATE_APPSTORE_GUI_TIMEOUT:-180}"
case "$GUI_TIMEOUT" in ''|*[!0-9]*) GUI_TIMEOUT=180 ;; esac
# The AppleScript keeps its own deadline a little below the hard timeout so it can
# return a result token instead of being killed mid-poll.
AS_BUDGET=$((GUI_TIMEOUT - 20))
[ "$AS_BUDGET" -lt 30 ] && AS_BUDGET=30
# Digits-only item ids of the pending iPad apps, passed as osascript arguments for the
# product-page fallback (never interpolated into the script text).
TRACK2_IDS="$(ios_pending_ids "${_IOS_PENDING:-}" | tr '\n' ' ')"
TRACK2_IDS="${TRACK2_IDS% }"
AS_SCRIPT_DIR="${MAC_UPDATE_SESSION_DIR:-}"
if [ -n "$AS_SCRIPT_DIR" ] && [ -d "$AS_SCRIPT_DIR" ]; then
    AS_SCRIPT_FILE="$AS_SCRIPT_DIR/appstore_track2.scpt"
else
    AS_SCRIPT_FILE="$(mktemp "${TMPDIR:-/tmp}/mac_update_as.XXXXXX")"
fi

cat <<'APPLESCRIPT' > "$AS_SCRIPT_FILE"
-- Track 2: drive the App Store Updates page (and, as a fallback, the product pages
-- of the iPad apps the iTunes lookup reports as outdated).
-- argv: item 1 = time budget in seconds, items 2.. = numeric App Store item ids.
property deadline : missing value
property bulkLabels : {"Update All", "Uaktualnij wszystko", "Alle aktualisieren", "Actualizar todo", "Aggiorna tutto", "Atualizar Tudo", "Tout mettre à jour"}
property itemLabels : {"Update", "Uaktualnij", "Aktualizuj", "Aktualisieren", "Actualizar", "Aggiorna", "Atualizar", "Mettre à jour", "Actualiser"}

-- Every text label an accessibility element may expose (name, description, title).
on labelsOf(elem)
    set out to {}
    tell application "System Events"
        try
            set v to name of elem
            if v is not missing value then set end of out to (v as text)
        end try
        try
            set v to description of elem
            if v is not missing value then set end of out to (v as text)
        end try
        try
            set v to title of elem
            if v is not missing value then set end of out to (v as text)
        end try
    end tell
    return out
end labelsOf

-- bulk labels match by containment; per-app labels match exactly or as "Update <app>".
on labelMatches(lbls, wanted, containsMode)
    repeat with l in lbls
        set t to l as text
        repeat with w in wanted
            set wt to w as text
            if containsMode then
                if t contains wt then return true
            else
                if t is wt or t starts with (wt & " ") then return true
            end if
        end repeat
    end repeat
    return false
end labelMatches

on timeLeft()
    return deadline is not missing value and (current date) < deadline
end timeLeft

-- One pass over the front window. Returns "" when nothing was clicked.
on scanOnce(allowBulk)
    set bulkBtn to missing value
    set haveBulk to false
    set itemBtns to {}
    tell application "System Events"
        tell process "App Store"
            try
                set allElems to entire contents of window 1
            on error
                return ""
            end try
            repeat with elem in allElems
                try
                    if class of elem is button then
                        set lbls to my labelsOf(elem)
                        if allowBulk and my labelMatches(lbls, bulkLabels, true) then
                            if not haveBulk then
                                set bulkBtn to contents of elem
                                set haveBulk to true
                            end if
                        else if my labelMatches(lbls, itemLabels, false) then
                            set end of itemBtns to (contents of elem)
                        end if
                    end if
                end try
            end repeat
            if haveBulk then
                try
                    click bulkBtn
                    delay 2
                    return "UPDATE_ALL_CLICKED"
                end try
            end if
            set clicked to 0
            repeat with b in itemBtns
                try
                    click b
                    set clicked to clicked + 1
                    delay 1
                end try
            end repeat
            if clicked > 0 then return "INDIVIDUAL_UPDATES:" & clicked
        end tell
    end tell
    return ""
end scanOnce

-- Poll until something was clicked, the window budget (seconds) runs out, or the deadline passes.
on pollClick(windowSecs, allowBulk)
    set stopAt to (current date) + windowSecs
    repeat
        set res to my scanOnce(allowBulk)
        if res is not "" then return res
        if (current date) >= stopAt or not my timeLeft() then exit repeat
        delay 3
    end repeat
    return ""
end pollClick

on run argv
    set budget to 150
    try
        set budget to (item 1 of argv) as integer
    end try
    set deadline to (current date) + budget

    tell application "App Store" to activate
    delay 2
    open location "macappstores://showUpdatesPage"
    delay 3
    tell application "System Events" to tell process "App Store" to set frontmost to true

    set res to my pollClick(30, true)
    if res is not "" then return res

    -- Nothing yet: the page may not have refreshed. Ask once for a refresh, poll again.
    try
        tell application "System Events" to tell process "App Store" to keystroke "r" using command down
    end try
    delay 3
    set res to my pollClick(20, true)
    if res is not "" then return res

    -- Targeted fallback: open each pending app's own product page and press its Update button.
    set n to 0
    repeat with i from 2 to (count of argv)
        if not my timeLeft() then exit repeat
        set pid to (item i of argv) as text
        try
            open location "macappstores://apps.apple.com/app/id" & pid
            delay 3
            set r to my pollClick(15, false)
            if r is not "" then set n to n + 1
        end try
    end repeat
    if n > 0 then return "PRODUCT_PAGE_UPDATES:" & n

    return "NO_UPDATES_FOUND"
end run
APPLESCRIPT

# shellcheck disable=SC2086  # TRACK2_IDS holds validated numeric ids; splitting is intended
if ! AS_RESULT=$(run_with_timeout "$GUI_TIMEOUT" osascript "$AS_SCRIPT_FILE" "$AS_BUDGET" $TRACK2_IDS 2>&1); then
    print_warn "$L_APPSTORE_TOR2_GUI_FAILED"
    if [ -n "$MAC_UPDATE_SESSION_DIR" ]; then
        echo "STATUS_FAILED: Track 2 GUI automation failed" >> "$MAC_UPDATE_SESSION_DIR/update_appstore_results.txt"
    fi
    SOFT_FAIL=1
    AS_RESULT="TIMEOUT_OR_FAILED: $AS_RESULT"
fi
rm -f "$AS_SCRIPT_FILE"

echo ""
APPSTORE_TOR2_BRANCH="unexpected"
APPSTORE_TOR2_BACKGROUND=0
NOT_OFFERED_COUNT=0
if echo "$AS_RESULT" | grep -q "not allowed\|assistive\|Accessibility"; then
    APPSTORE_TOR2_BRANCH="ax_revoked"
    print_warn "$L_APPSTORE_AX_REVOKED"
    print_info "$L_APPSTORE_CHECK_PREFS"
    open "macappstores://showUpdatesPage"
    SOFT_FAIL=1

elif echo "$AS_RESULT" | grep -q "^UPDATE_ALL_CLICKED\|^UPDATE_ALL_DEEP"; then
    APPSTORE_TOR2_BRANCH="update_all"
    APPSTORE_TOR2_BACKGROUND=1
    print_ok "$L_APPSTORE_UPDATE_ALL_CLICKED"
    print_info "$L_APPSTORE_BG_INSTALL"
    print_warn "$L_APPSTORE_WAIT_PROMPT"
    osascript -e 'tell application "System Events" to set visible of process "App Store" to false' >/dev/null 2>&1 || true

elif echo "$AS_RESULT" | grep -q "^INDIVIDUAL_UPDATES:"; then
    APPSTORE_TOR2_BRANCH="individual"
    APPSTORE_TOR2_BACKGROUND=1
    COUNT="${AS_RESULT#INDIVIDUAL_UPDATES:}"
    print_ok "$L_APPSTORE_INDIVIDUAL_UPDATES ($COUNT)"
    print_info "$L_APPSTORE_INSTALLING_BG"
    osascript -e 'tell application "System Events" to set visible of process "App Store" to false' >/dev/null 2>&1 || true

elif echo "$AS_RESULT" | grep -q "^PRODUCT_PAGE_UPDATES:"; then
    APPSTORE_TOR2_BRANCH="product_page"
    APPSTORE_TOR2_BACKGROUND=1
    COUNT="${AS_RESULT#PRODUCT_PAGE_UPDATES:}"
    print_ok "$L_APPSTORE_INDIVIDUAL_UPDATES ($COUNT)"
    print_info "$L_APPSTORE_INSTALLING_BG"
    osascript -e 'tell application "System Events" to set visible of process "App Store" to false' >/dev/null 2>&1 || true

elif echo "$AS_RESULT" | grep -q "^NO_UPDATES_FOUND" && [ -n "${_IOS_PENDING:-}" ]; then
    # The store lookup says an iPad app is outdated, yet neither the Updates page
    # nor the product page offered an Update button. Never report that as
    # "all up to date": it is typically a staged rollout the App Store has not
    # offered to this Mac yet. Soft warning, the app stays on the pending list.
    APPSTORE_TOR2_BRANCH="not_offered"
    printf '%s\n' "$_IOS_PENDING" | while IFS='|' read -r p_name p_id p_inst p_store; do
        [ -n "$p_name" ] && print_warn "$(printf "$L_APPSTORE_IOS_NOT_OFFERED_FMT" "$p_name" "$p_store")"
    done
    NOT_OFFERED_COUNT="$(printf '%s\n' "$_IOS_PENDING" | awk -F'|' 'NF >= 4 && $1 != "" { n++ } END { print n + 0 }')"
    SOFT_FAIL=1
    if [ -n "${MAC_UPDATE_SESSION_DIR:-}" ]; then
        printf '%s\n' "$_IOS_PENDING" > "$MAC_UPDATE_SESSION_DIR/appstore_ios_pending.txt"
    fi
    osascript -e 'tell application "App Store" to quit' >/dev/null 2>&1 || true

elif echo "$AS_RESULT" | grep -q "^NO_UPDATES_FOUND"; then
    # Store lookup unavailable (no pending list) and the GUI shows nothing.
    APPSTORE_TOR2_BRANCH="no_updates"
    print_ok "$L_APPSTORE_NO_UPDATES"
    osascript -e 'tell application "App Store" to quit' >/dev/null 2>&1 || true

else
    APPSTORE_TOR2_BRANCH="unexpected"
    print_warn "$L_APPSTORE_UNEXPECTED $AS_RESULT"
    print_info "$L_APPSTORE_MANUAL_UPDATE"
    open "macappstores://showUpdatesPage"
    SOFT_FAIL=1
fi

if [ -n "${MAC_UPDATE_SESSION_DIR:-}" ]; then
    {
        echo ""
        echo "=== TRACK 2 AppleScript ==="
        echo "branch=$APPSTORE_TOR2_BRANCH"
        echo "--- AS_RESULT ---"
        printf '%s\n' "$AS_RESULT"
    } >> "$MAC_UPDATE_SESSION_DIR/appstore_diag.txt" 2>/dev/null || true
fi

    if [ "$APPSTORE_TOR2_BACKGROUND" -eq 1 ]; then
        verify_timeout="${MAC_UPDATE_APPSTORE_VERIFY_TIMEOUT:-300}"
        case "$verify_timeout" in ''|*[!0-9]*) verify_timeout=300 ;; esac
        [ "$verify_timeout" -lt 0 ] && verify_timeout=0
        [ "$verify_timeout" -gt 1800 ] && verify_timeout=1800

        elapsed=0
        all_verified=0
        still_pending=""
        _verify_rc=0
        while [ "$elapsed" -lt "$verify_timeout" ]; do
            sleep 15
            elapsed=$((elapsed + 15))
            _verify_rc=0
            still_pending="$(ios_apps_pending 2>/dev/null)" || _verify_rc=$?
            if [ "$_verify_rc" -eq 0 ] && [ -z "$still_pending" ]; then
                all_verified=1
                break
            fi
        done

        IPAD_CLOSE_MODE=installing
        if [ "$all_verified" -eq 1 ]; then
            IPAD_CLOSE_MODE=verified
            print_ok "$L_APPSTORE_IOS_VERIFIED"
            APPSTORE_TOR2_BACKGROUND=0
        elif [ "$_verify_rc" -ne 0 ]; then
            IPAD_CLOSE_MODE=lookup_failed
            print_warn "$L_APPSTORE_IOS_VERIFY_LOOKUP_FAILED"
            SOFT_FAIL=1
        else
            pending_names="$(printf '%s\n' "$still_pending" | cut -d'|' -f1 | paste -sd, -)"
            print_warn "$(printf "$L_APPSTORE_IOS_STILL_PENDING_FMT" "$pending_names")"
            SOFT_FAIL=1
            if [ -n "${MAC_UPDATE_SESSION_DIR:-}" ]; then
                printf '%s\n' "$still_pending" > "$MAC_UPDATE_SESSION_DIR/appstore_ios_pending.txt"
            fi
            # The toolkit already clicked Update All: this is a wait that ran
            # out, not a click the user still has to make.
            [ -n "${MAC_UPDATE_SESSION_DIR:-}" ] && printf 'installing\n' > "$MAC_UPDATE_SESSION_DIR/appstore_ios_pending_kind.txt"
        fi
    fi
fi

if [ -n "${_IOS_PENDING:-}" ]; then
    case "$APPSTORE_TOR2_BRANCH" in
        update_all|individual|product_page)
            case "${IPAD_CLOSE_MODE:-}" in
                verified) appstore_ipad_close_rows "$_IOS_PENDING" updated "" "" ;;
                installing) appstore_ipad_close_rows "$_IOS_PENDING" needs_you still_installing \
                    "still installing in the App Store" "${still_pending:-}" ;;
                *) appstore_ipad_close_rows "$_IOS_PENDING" needs_you store_not_offered "result could not be verified; open App Store > Updates" ;;
            esac
            ;;
        declined) appstore_ipad_close_rows "$_IOS_PENDING" skipped "" "update not confirmed" ;;
        not_offered) appstore_ipad_close_rows "$_IOS_PENDING" needs_you store_not_offered "not offered by the App Store yet; open App Store > Updates" ;;
        needs_interactive) appstore_ipad_close_rows "$_IOS_PENDING" needs_you store_not_offered "needs an interactive run; open App Store > Updates or run the update in a terminal" ;;
        *) appstore_ipad_close_rows "$_IOS_PENDING" needs_you store_not_offered "the App Store update was not started; open App Store > Updates" ;;
    esac
fi

if [ -n "${MAC_UPDATE_SESSION_DIR:-}" ]; then
    _IOS_SCAN_AFTER="$(ios_apps_scan 2>/dev/null || true)"
    printf '%s\n' "$_IOS_SCAN_AFTER" | while IFS='|' read -r name id ver path; do
        n="${name:-$(basename "$path" .app)}"   # store name, same in the live rows and the summary
        [ -n "$n" ] && echo "$n|$ver"
    done > "$MAC_UPDATE_SESSION_DIR/appstore_ios_after.txt"
fi

# ============================================================
# FINAL VERIFICATION
# ============================================================
print_header "$L_FINAL_CHECK"
if [ "$MAS_OUTDATED_MODE" = "accurate" ]; then
    if ! STILL_OUTDATED=$(run_with_timeout "$MAS_CHECK_TIMEOUT" mas outdated --accurate 2>&1); then
        print_warn "$L_APPSTORE_MAS_OUTDATED_ACCURATE_UNKNOWN"
        [ -n "$STILL_OUTDATED" ] && printf '%s\n' "$STILL_OUTDATED"
        if [ -n "${MAC_UPDATE_SESSION_DIR:-}" ]; then
            printf 'FINAL native verification failed (mode=accurate):\n%s\n' "$STILL_OUTDATED" \
                >> "$MAC_UPDATE_SESSION_DIR/appstore_diag.txt" 2>/dev/null || true
        fi
        SOFT_FAIL=1
        STILL_OUTDATED=""
        APPSTORE_PENDING_UNKNOWN=1
    fi
else
    if ! STILL_OUTDATED=$(run_with_timeout "$MAS_CHECK_TIMEOUT" mas outdated 2>&1); then
        print_warn "$L_APPSTORE_MAS_OUTDATED_UNKNOWN"
        [ -n "$STILL_OUTDATED" ] && printf '%s\n' "$STILL_OUTDATED"
        if [ -n "${MAC_UPDATE_SESSION_DIR:-}" ]; then
            printf 'FINAL native verification failed (mode=default):\n%s\n' "$STILL_OUTDATED" \
                >> "$MAC_UPDATE_SESSION_DIR/appstore_diag.txt" 2>/dev/null || true
        fi
        SOFT_FAIL=1
        STILL_OUTDATED=""
        APPSTORE_PENDING_UNKNOWN=1
    fi
fi
# Apps the user set to manual/skip are not "still pending" failures.
[ -n "$STILL_OUTDATED" ] && STILL_OUTDATED="$(appstore_filter_overrides "$STILL_OUTDATED")"
while IFS= read -r _mas_line; do
    _mas_id="$(printf '%s\n' "$_mas_line" | awk '{ print $1 }')"
    case "$_mas_id" in ''|*[!0-9]*) continue ;; esac
    if [ "${APPSTORE_PENDING_UNKNOWN:-0}" = "1" ]; then
        mu_item_end appstore "$_mas_id" needs_you "$(mas_line_from "$_mas_line")" "$(mas_line_to "$_mas_line")" "$(mas_line_name "$_mas_line") $(mas_line_from "$_mas_line") -> $(mas_line_to "$_mas_line"): the result could not be verified. Open App Store > Updates to check" store_not_offered "$(mas_line_name "$_mas_line")"
    elif printf '%s\n' "$STILL_OUTDATED" | awk -v id="$_mas_id" '$1 == id { f = 1 } END { exit !f }'; then
        if [ "${APPSTORE_NEEDS_SUDO:-0}" = "1" ]; then
            mu_item_end appstore "$_mas_id" needs_you "$(mas_line_from "$_mas_line")" "$(mas_line_to "$_mas_line")" "needs an administrator password" needs_password "$(mas_line_name "$_mas_line")"
        else
            appstore_still_pending_row "$_mas_line"
        fi
    else
        mu_item_end appstore "$_mas_id" updated "$(mas_line_from "$_mas_line")" "$(mas_line_to "$_mas_line")" "" "" "$(mas_line_name "$_mas_line")"
    fi
done <<EOF_APPSTORE_RESULTS
$NATIVE_OUTDATED
EOF_APPSTORE_RESULTS
if [ -z "$STILL_OUTDATED" ] && [ "$HARD_FAIL" -eq 0 ] && [ "$SOFT_FAIL" -eq 0 ]; then
    print_ok "$L_APPSTORE_NO_UPDATES"
elif [ -n "$STILL_OUTDATED" ]; then
    print_warn "$L_STILL_OUTDATED"
    printf '%s\n' "$STILL_OUTDATED" | awk '$1 ~ /^[0-9]+$/ { print "  • " $0 }'
    formatted_still="$(printf '%s\n' "$STILL_OUTDATED" | awk '$1 ~ /^[0-9]+$/ { print "  • " $0 }')"
    print_warn "$(printf "$L_APPSTORE_STILL_PENDING_MANUAL_FMT" "$formatted_still")"
    SOFT_FAIL=1
    if [ -n "${MAC_UPDATE_SESSION_DIR:-}" ]; then
        {
            echo ""
            echo "=== FINAL: mas outdated still reports updates ==="
            printf '%s\n' "$STILL_OUTDATED"
        } >> "$MAC_UPDATE_SESSION_DIR/appstore_diag.txt" 2>/dev/null || true
    fi
fi
if [ -n "${MAC_UPDATE_SESSION_DIR:-}" ]; then
    {
        echo ""
        echo "=== mas outdated after both tracks ==="
        printf '%s\n' "${STILL_OUTDATED:-none}"
    } >> "$MAC_UPDATE_SESSION_DIR/appstore_diag.txt" 2>/dev/null || true
fi

if [ -n "${MAC_UPDATE_SESSION_DIR:-}" ]; then
    if [ "${APPSTORE_PENDING_UNKNOWN:-0}" -eq 1 ]; then
        printf '%s\n' "unknown" > "$MAC_UPDATE_SESSION_DIR/pending_appstore"
    else
        PENDING_APPSTORE="$(mas_outdated_ids "$STILL_OUTDATED" | wc -l | tr -d ' ')"
        # iPad apps the store reports as outdated but never offered (not_offered)
        # are still pending for the run summary.
        PENDING_APPSTORE=$(( ${PENDING_APPSTORE:-0} + ${NOT_OFFERED_COUNT:-0} ))
        printf '%s\n' "$PENDING_APPSTORE" > "$MAC_UPDATE_SESSION_DIR/pending_appstore"
    fi
fi

if [ "$APPSTORE_TOR2_BACKGROUND" -eq 1 ]; then
    print_warn "$(printf "$L_APPSTORE_TOR2_BG_UNVERIFIED_FMT" "$MAS_OUTDATED_MODE")"
    SOFT_FAIL=1
    if [ -n "${MAC_UPDATE_SESSION_DIR:-}" ]; then
        {
            echo ""
            echo "=== TRACK 2 BACKGROUND_UNVERIFIED ==="
            echo "branch=$APPSTORE_TOR2_BRANCH"
            echo "Native verification mode=$MAS_OUTDATED_MODE"
        } >> "$MAC_UPDATE_SESSION_DIR/appstore_diag.txt" 2>/dev/null || true
    fi
fi

# ── mas snapshot AFTER update ────────────────────────────────
if [ -n "$MAC_UPDATE_SESSION_DIR" ]; then
    print_info "$L_SNAPSHOT_AFTER"
    sleep 3
    if mas list 2>/dev/null > "$MAC_UPDATE_SESSION_DIR/mas_after.txt"; then
        print_ok "$L_SNAPSHOTS_SAVED $MAC_UPDATE_SESSION_DIR"
    else
        print_warn "Could not save the post-update App Store snapshot."
        SOFT_FAIL=1
    fi
    if [ -f "$MAC_UPDATE_SESSION_DIR/mas_before.txt" ] && [ -f "$MAC_UPDATE_SESSION_DIR/mas_after.txt" ]; then
        xcode_before="$(awk '$1 == "497799835" || $2 == "Xcode" { for (i=1; i<=NF; i++) if ($i ~ /^\(.*\)$/) { gsub(/[()]/, "", $i); print $i; exit } }' "$MAC_UPDATE_SESSION_DIR/mas_before.txt" 2>/dev/null)"
        xcode_after="$(awk '$1 == "497799835" || $2 == "Xcode" { for (i=1; i<=NF; i++) if ($i ~ /^\(.*\)$/) { gsub(/[()]/, "", $i); print $i; exit } }' "$MAC_UPDATE_SESSION_DIR/mas_after.txt" 2>/dev/null)"
        if [ -n "$xcode_before" ] && [ -n "$xcode_after" ] && [ "$xcode_before" != "$xcode_after" ]; then
            echo "xcode_changed=${xcode_before}->${xcode_after}" > "$MAC_UPDATE_SESSION_DIR/xcode_changed.txt"
        fi
    fi
fi

APPSTORE_EXIT="$(mac_update_severity_exit_code)"
if [ "$APPSTORE_EXIT" -eq 0 ]; then
    print_header "$L_SCRIPT_2_COMPLETE"
    if [ -z "$NATIVE_OUTDATED" ]; then
        print_info "$L_APPSTORE_TOR1_NOTHING"
    else
        print_info "$L_SCRIPT_2_SUMMARY_TOR1"
    fi
    if [ "$APPSTORE_TOR2_BRANCH" = "no_updates" ] || [ "$APPSTORE_TOR2_BRANCH" = "all_current" ] \
        || [ "$APPSTORE_TOR2_BRANCH" = "no_ipad_apps" ]; then
        print_info "$L_APPSTORE_TOR2_NOTHING"
    elif [ "$APPSTORE_TOR2_BRANCH" = "declined" ]; then
        print_info "$L_UPDATE_CANCELED"
    elif [ "$APPSTORE_TOR2_BRANCH" = "not_offered" ]; then
        print_warn "$L_APPSTORE_TOR2_NOT_OFFERED"
    else
        print_info "$L_SCRIPT_2_SUMMARY_TOR2"
        print_warn "$L_SCRIPT_2_CHECK_WINDOW"
    fi
elif [ "$APPSTORE_EXIT" -eq "$MAC_UPDATE_SOFT_EXIT" ]; then
    # Soft is the expected outcome whenever Track 2 queued installs: the App Store
    # keeps downloading in the background and `mas outdated` still lists those apps
    # until it finishes. Reporting that as an error trained users to ignore the
    # banner, so the three states are kept distinct here exactly as update_all.sh
    # does: clean / warnings / errors.
    print_header "$L_APPSTORE_BANNER_WARNINGS"
    if [ -n "$STILL_OUTDATED" ]; then
        formatted_still="$(printf '%s\n' "$STILL_OUTDATED" | awk '$1 ~ /^[0-9]+$/ { print "  • " $0 }')"
        print_warn "$(printf "$L_APPSTORE_STILL_PENDING_MANUAL_FMT" "$formatted_still")"
    elif [ "$APPSTORE_TOR2_BRANCH" = "not_offered" ]; then
        print_warn "$L_APPSTORE_TOR2_NOT_OFFERED"
    elif [ "$APPSTORE_TOR2_BACKGROUND" -eq 1 ]; then
        print_info "$L_APPSTORE_BG_STILL_INSTALLING"
    else
        print_info "$L_APPSTORE_STATE_UNVERIFIED"
    fi
else
    print_header "$L_APPSTORE_BANNER_ERRORS"
    print_info "$L_APPSTORE_OP_FAILED"
fi
echo ""
exit "$APPSTORE_EXIT"
