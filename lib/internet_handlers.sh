#!/usr/bin/env bash
# lib/internet_handlers.sh — shared internet app update handlers (Bash 3.2+)
# Requires: i18n loaded, internet_i18n.sh, silent_launch_app, app_version, copy_verified_app
#
# Handlers communicate status via INTERNET_LAST_STATUS global — NEVER via
# stdout echo. This prevents UI output (print_info/print_step/print_warn)
# from polluting the status when called inside command substitution.
# See: BUG-1 fix (2026-08-05).

INTERNET_LAST_STATUS=""
_INTERNET_HANDLERS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [ -f "$_INTERNET_HANDLERS_DIR/appstore_ios.sh" ]; then
    . "$_INTERNET_HANDLERS_DIR/appstore_ios.sh"
fi

# INTERNET_LAST_VERIFIED — 1 only when the handler actually compared a remote
# feed version against the installed one and wrote a version-bearing status
# (L_INTERNET_STATUS_CURRENT_FMT / L_INTERNET_STATUS_UPDATE_AVAILABLE_FMT).
# Anything else (no feed, feed unreachable, unparseable feed) leaves it 0 so a
# caller can never present an unverified check as verified.
INTERNET_LAST_VERIFIED=0

# INTERNET_LAST_LAUNCH_OK — 1 when the handler's trailing silent_launch_app
# succeeded. Lets a caller downgrade an unverified result to the honest
# "launched (unverified)" / "launch failed" pair without launching twice.
INTERNET_LAST_LAUNCH_OK=0

internet_handler_app_installed() {
    local app_path="$1"
    [ -n "$app_path" ] && [ -d "$app_path" ]
}

# internet_status_body <status>
# The status text without its leading mark (✅ ⚠️ ⏳ ℹ️ ⏸ ❌) and spaces, for
# print_ok / print_warn / print_info, which add their own mark. Printing the
# raw status produced "✅ ✅ Up to date" and "⚠️  ⚠️  Vendor feed stale".
internet_status_body() {
    local s="$1" g
    for g in "✅" "⚠️" "⚠" "⏳" "ℹ️" "ℹ" "⏸️" "⏸" "❌"; do
        case "$s" in
            "$g"*) s="${s#"$g"}"; break ;;
        esac
    done
    while :; do
        case "$s" in
            " "*) s="${s# }" ;;
            *) break ;;
        esac
    done
    printf '%s' "$s"
}

internet_handler_silent_launch() {
    local app_display="$1"
    local launch_target="$2"
    local verify_hint="${3:-}"
    local app_path="$4"
    local ver
    ver="$(app_version "$app_path")"
    INTERNET_LAST_VERIFIED=0
    print_info "$(internet_msg "$L_INTERNET_INSTALLED_VERSION" "$ver")"
    print_step "$(internet_msg "$L_INTERNET_LAUNCHING_HIDDEN" "$app_display")"
    if silent_launch_app "$launch_target"; then
        INTERNET_LAST_LAUNCH_OK=1
        if [ -n "$verify_hint" ]; then
            print_info "$(internet_msg "$L_INTERNET_MANUAL_VERIFY" "$verify_hint")"
        fi
        INTERNET_LAST_STATUS="$L_INTERNET_STATUS_LAUNCHED_UNVERIFIED"
    else
        INTERNET_LAST_LAUNCH_OK=0
        print_warn "$(internet_msg "$L_INTERNET_LAUNCHING_HIDDEN" "$app_display") — failed"
        INTERNET_LAST_STATUS="$L_INTERNET_STATUS_LAUNCH_FAILED"
    fi
}

# internet_feed_source — does this bundle expose a machine-readable version
# feed? Echoes "sparkle" or "electron" and returns 0; returns 1 when neither
# exists. Read-only: it never fetches, launches, or mutates anything.
internet_feed_source() {
    local app_path="$1"
    local feed_url
    [ -n "$app_path" ] && [ -d "$app_path" ] || return 1
    feed_url="$(defaults read "$app_path/Contents/Info" SUFeedURL 2>/dev/null || true)"
    if [ -n "$feed_url" ]; then
        echo "sparkle"
        return 0
    fi
    if [ -f "$app_path/Contents/Resources/app-update.yml" ]; then
        echo "electron"
        return 0
    fi
    return 1
}

internet_handler_manual() {
    local app_display="$1"
    local download_url="$2"
    local app_path="$3"
    if [ -n "$app_path" ] && command -v app_store_managed >/dev/null 2>&1 && app_store_managed "$app_path"; then
        INTERNET_LAST_STATUS="$L_INTERNET_STATUS_MANAGED_APPSTORE"
        INTERNET_LAST_VERIFIED=1
        print_info "$L_INTERNET_STATUS_MANAGED_APPSTORE"
        return 0
    fi
    local ver
    ver="$(app_version "$app_path")"
    print_info "$(internet_msg "$L_INTERNET_INSTALLED_VERSION" "$ver")"
    # A vendor that ships no auto-updater is a permanent fact about that vendor, not
    # a fault in this run. Reported as information for the same reason Antigravity's
    # 404 feed was demoted on 2026-08-26: a warning the operator can never clear
    # trains them to ignore warnings that matter. The manual-update line below still
    # tells them exactly what to do.
    print_info "$(internet_msg "$L_INTERNET_NO_AUTO_UPDATER" "$app_display")"
    print_info "$(internet_msg "$L_INTERNET_DOWNLOAD_LATEST" "$download_url")"
    INTERNET_LAST_STATUS="$L_INTERNET_STATUS_MANUAL_UPDATE"
}

internet_handler_set_status() {
    local var_name="$1"
    local value="$2"
    # Guard: only allow STATUS_* variable names (defense against eval injection)
    case "$var_name" in
        STATUS_[A-Z0-9_]*) ;;
        *)
            echo "internet_handler_set_status: invalid var_name: $var_name" >&2
            return 1
            ;;
    esac
    eval "${var_name}=\"\${value}\""
}

internet_handler_fail_scan() {
    local status="$1"
    case "$status" in
        *"⚠️"*) return 1 ;;
    esac
    return 0
}

# Google Keystone (Omaha) — Chrome and Google Drive ONLY.
# The agent is a Google-product updater: it reads its own ticket store and does
# nothing at all for a non-Google bundle. Never register a third-party app as
# `keystone` — running the agent for it would report a check that never
# happened (see Comet, fixed 2026-08-05).
#
# The status now follows the agent's exit code. It used to be hardcoded to
# L_INTERNET_STATUS_CHECKED_CLI on every path, so a missing agent or a failed
# run still printed "✅ Checked via CLI".
internet_handler_keystone() {
    local app_label="$1"
    local launch_name="$2"
    local verify_hint="$3"
    local keytone_label="$4"
    KEYSTONE_AGENT="/Library/Google/GoogleSoftwareUpdate/GoogleSoftwareUpdate.bundle/Contents/Resources/GoogleSoftwareUpdateAgent.app/Contents/MacOS/GoogleSoftwareUpdateAgent"
    INTERNET_LAST_VERIFIED=0
    if [ -f "$KEYSTONE_AGENT" ]; then
        if [ "$keytone_label" = "drive" ]; then
            print_step "$L_INTERNET_LAUNCHING_KEYSTONE_DRIVE"
        else
            print_step "$L_INTERNET_LAUNCHING_KEYSTONE"
        fi
        if run_with_timeout 180 "$KEYSTONE_AGENT" --runMode ondemand >/dev/null 2>&1; then
            print_ok "$(internet_msg "$L_INTERNET_KEYSTONE_STARTED" "$app_label")"
            INTERNET_LAST_STATUS="$L_INTERNET_STATUS_CHECKED_CLI"
        else
            print_warn "$(internet_status_body "$L_INTERNET_STATUS_LAUNCH_FAILED")"
            INTERNET_LAST_STATUS="$L_INTERNET_STATUS_LAUNCH_FAILED"
        fi
    else
        print_step "$(internet_msg "$L_INTERNET_LAUNCHING_HIDDEN" "$launch_name")"
        if silent_launch_app "$launch_name"; then
            INTERNET_LAST_LAUNCH_OK=1
            if [ -n "$verify_hint" ]; then
                print_info "$(internet_msg "$L_INTERNET_MANUAL_VERIFY" "$verify_hint")"
            fi
            INTERNET_LAST_STATUS="$L_INTERNET_STATUS_LAUNCHED_UNVERIFIED"
        else
            INTERNET_LAST_LAUNCH_OK=0
            INTERNET_LAST_STATUS="$L_INTERNET_STATUS_LAUNCH_FAILED"
        fi
    fi
}

# Standard silent-launch block with optional extra info line.
#
# ── GitHub-hosted apps: lookup failures and running-app deferral ─────────────
# github_lookup_record <app> <version>: remember a successful GitHub lookup in the
# persistent feed state (same file and TTL as the vendor feeds).
github_lookup_record() {
    command -v vendor_feed_state_record >/dev/null 2>&1 || return 0
    vendor_feed_state_record "$1" ok "$2"
    return 0
}

# github_lookup_handled <app> <installed>: call after a GitHub lookup returned "?".
# Returns 0 and sets GITHUB_UNAVAILABLE_STATUS when the situation is fully handled:
#  - a successful lookup younger than MAC_UPDATE_FEED_CACHE_TTL_H listed exactly the
#    installed version -> current_cached (not counted as verified, no launch);
#  - the API rate limit is exhausted -> a distinct soft status naming the reset time
#    and GITHUB_TOKEN (never "no connection").
# Returns 1 for every other cause; the caller keeps its offline handling.
github_lookup_handled() {
    local app="$1" installed="$2" proof age outcome cause rem reset hhmm
    GITHUB_UNAVAILABLE_STATUS=""
    if command -v vendor_feed_state_cached_proof >/dev/null 2>&1 \
        && proof="$(vendor_feed_state_cached_proof "$app" "$installed")" && [ -n "$proof" ]; then
        age="${proof#*|}"
        GITHUB_UNAVAILABLE_STATUS="$(printf "$L_INTERNET_STATUS_FEED_CACHED_CURRENT_FMT" "$age" "$installed")"
        INTERNET_LAST_VERIFIED=0
        print_ok "$(internet_status_body "$GITHUB_UNAVAILABLE_STATUS")"
        return 0
    fi
    outcome="$(github_last_outcome 2>/dev/null)"
    cause="${outcome%%|*}"
    if [ "$cause" = "ratelimit" ]; then
        rem="${outcome#*|}"; rem="${rem#*|}"; rem="${rem%%|*}"
        reset="${outcome##*|}"
        hhmm="$(github_reset_time "$reset")"
        print_warn "$(internet_msg "$L_INTERNET_GITHUB_RATELIMIT_FMT" "$app" "$hhmm")"
        GITHUB_UNAVAILABLE_STATUS="$(printf "$L_INTERNET_STATUS_GITHUB_RATELIMIT_FMT" "$hhmm")"
        return 0
    fi
    return 1
}

# internet_defer_running_app <dest .app path> <status_var> <installed> <latest>
# Handlers that download first and install through copy_verified_app call this
# BEFORE downloading: a running (or unknown-state) app is reported NEEDS_RESTART
# without fetching the payload. copy_verified_app still re-checks right before the
# swap (the app may be opened during the download). Returns 0 when deferred.
internet_defer_running_app() {
    local dest="$1" status_var="$2" installed="$3" latest="$4"
    [ "${MAC_UPDATE_DRY_RUN:-0}" = "1" ] && return 1
    command -v replacement_app_is_idle >/dev/null 2>&1 || return 1
    replacement_app_is_idle "$dest" && return 1
    print_warn "$(internet_msg "$L_INTERNET_NEW_VERSION_AVAILABLE" "$latest" "$installed")"
    internet_diag_log "Download skipped for $dest: application is running or its state is unknown"
    internet_handler_set_status "$status_var" "$(printf "$L_INTERNET_STATUS_NEEDS_RESTART_FMT" "$installed" "${latest:-?}")"
    return 0
}

# Opportunistic verification: an app whose only documented update path is its
# own updater may still publish a machine-readable version feed (Sparkle
# SUFeedURL, or electron-updater Contents/Resources/app-update.yml). When one
# exists this reads it and reports the real comparison; when it does not — or
# the feed cannot be read — it degrades to the historical launch-and-report
# behaviour. It NEVER installs or replaces a bundle: the app's own updater
# still does all the installing.
internet_dispatch_silent_launch() {
    local header="$1"
    local app_display="$2"
    local status_var="$3"
    local launch_target="$4"
    local verify_hint="${5:-}"
    local extra_info="${6:-}"
    print_header "$header"
    APP_PATH="$(capture_app_path "$app_display")"
    if [ -z "$APP_PATH" ] || [ ! -d "$APP_PATH" ]; then
        APP_PATH="/Applications/${app_display}.app"
    fi
    if [ -d "$APP_PATH" ]; then
        if command -v app_store_managed >/dev/null 2>&1 && app_store_managed "$APP_PATH"; then
            INTERNET_LAST_STATUS="$L_INTERNET_STATUS_MANAGED_APPSTORE"
            INTERNET_LAST_VERIFIED=1
            print_info "$L_INTERNET_STATUS_MANAGED_APPSTORE"
            internet_handler_set_status "$status_var" "$INTERNET_LAST_STATUS"
            return 0
        fi
        INTERNET_LAST_VERIFIED=0
        INTERNET_LAST_LAUNCH_OK=0
        if command -v vendor_feed_row >/dev/null 2>&1 && vendor_feed_row "$app_display" >/dev/null 2>&1; then
            internet_handler_vendor_truth "$app_display" "$APP_PATH" "$launch_target"
        elif internet_feed_source "$APP_PATH" >/dev/null 2>&1; then
            internet_handler_vendor_latest "$app_display" "$APP_PATH" "$launch_target"

        else
            print_info "$(internet_msg "$L_INTERNET_NO_FEED_FALLBACK" "$app_display")"
            internet_handler_silent_launch "$app_display" "$launch_target" "$verify_hint" "$APP_PATH"
        fi
        if [ -n "$extra_info" ] && [ "$(internet_launch_policy "$app_display")" = "default" ] \
           && [ "$INTERNET_LAST_STATUS" != "${L_INTERNET_STATUS_FEED_UNREACHABLE_NOLAUNCH:-}" ]; then
            print_info "$extra_info"
        fi
        internet_handler_set_status "$status_var" "$INTERNET_LAST_STATUS"
    else
        print_info "$(internet_msg "$L_INTERNET_NOT_INSTALLED" "$app_display")"
    fi
}

# Sparkle Appcast verification handler
internet_handler_sparkle_check() {
    local app_display="$1"
    local app_path="$2"
    local launch_target="${3:-$app_display}"

    local feed_url
    INTERNET_LAST_VERIFIED=0
    feed_url="$(defaults read "$app_path/Contents/Info" SUFeedURL 2>/dev/null || true)"
    if [ -z "$feed_url" ]; then
        print_warn "$L_INTERNET_SPARKLE_FEED_MISSING"
        internet_handler_silent_launch "$app_display" "$launch_target" "" "$app_path"
        return
    fi
    print_info "$(internet_msg "$L_INTERNET_SPARKLE_FEED_FOUND" "$feed_url")"

    local xml
    xml="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --max-time 15 --retry 2 "$feed_url" 2>/dev/null || true)"
    if [ -z "$xml" ]; then
        print_warn "$(internet_status_body "$L_INTERNET_STATUS_OFFLINE")"
        internet_handler_silent_launch "$app_display" "$launch_target" "" "$app_path"
        return
    fi

    local remote_ver
    remote_ver=$(echo "$xml" | PYTHONPATH="$_INTERNET_HANDLERS_DIR/python${PYTHONPATH:+:$PYTHONPATH}" python3 -c '
import sys
from vendor_feeds import evaluate_feed

body = sys.stdin.read()
os_ver = sys.argv[2] if len(sys.argv) > 2 and sys.argv[2] else None
res = evaluate_feed("sparkle", body, "-", os_version=os_ver)
if res and res.get("version"):
    print(res["version"])
' "-" "$(sw_vers -productVersion 2>/dev/null)"
    )

    local local_ver
    local_ver="$(app_version "$app_path")"

    if [ -z "$remote_ver" ]; then
        INTERNET_LAST_STATUS="$L_INTERNET_STATUS_UNKNOWN_VERSION"
        INTERNET_LAST_VERIFIED=0
    else
        local rel
        rel="$(version_cmp "$remote_ver" "$local_ver")"
        if [ "$rel" = "newer" ]; then
            INTERNET_LAST_STATUS="$(internet_msg "$L_INTERNET_STATUS_UPDATE_AVAILABLE_FMT" "$local_ver" "$remote_ver")"
            INTERNET_LAST_VERIFIED=1
        elif [ "$rel" = "equal" ]; then
            INTERNET_LAST_STATUS="$(internet_msg "$L_INTERNET_STATUS_CURRENT_FMT" "$local_ver")"
            INTERNET_LAST_VERIFIED=1
        elif [ "$rel" = "older" ]; then
            INTERNET_LAST_STATUS="$(internet_msg "$L_INTERNET_STATUS_FEED_BEHIND_FMT" "$remote_ver" "$local_ver")"
            INTERNET_LAST_VERIFIED=0
        else
            INTERNET_LAST_STATUS="$L_INTERNET_STATUS_UNKNOWN_VERSION"
            INTERNET_LAST_VERIFIED=0
        fi
    fi

    if [ -z "$remote_ver" ] || [ "${rel:-unknown}" = "unknown" ]; then
        internet_handler_silent_launch "$app_display" "$launch_target" "" "$app_path"
        return
    fi
    [ "$rel" = "newer" ] || return 0
    local bid=""
    if command -v internet_app_bundle_id >/dev/null 2>&1; then
        bid="$(internet_app_bundle_id "$app_path")"
    fi
    if [ -n "$bid" ] && command -v internet_app_is_running >/dev/null 2>&1 && internet_app_is_running "$bid"; then
        INTERNET_LAST_STATUS="$(internet_msg "$L_INTERNET_STATUS_NEEDS_RESTART_FMT" "$local_ver" "$remote_ver")"
        return 0
    fi
    print_step "$(internet_msg "$L_INTERNET_LAUNCHING_HIDDEN" "$app_display")"
    if silent_launch_app "$launch_target"; then
        INTERNET_LAST_LAUNCH_OK=1
    else
        INTERNET_LAST_LAUNCH_OK=0
        INTERNET_LAST_STATUS="$L_INTERNET_STATUS_LAUNCH_FAILED"
        INTERNET_LAST_VERIFIED=0
    fi
}

internet_dispatch_sparkle_appcast() {
    local header="$1"
    local app_display="$2"
    local status_var="$3"
    local launch_target="$4"
    print_header "$header"
    APP_PATH="$(capture_app_path "$app_display")"
    if [ -z "$APP_PATH" ] || [ ! -d "$APP_PATH" ]; then
        APP_PATH="/Applications/${app_display}.app"
    fi
    if [ -d "$APP_PATH" ]; then
        if command -v app_store_managed >/dev/null 2>&1 && app_store_managed "$APP_PATH"; then
            INTERNET_LAST_STATUS="$L_INTERNET_STATUS_MANAGED_APPSTORE"
            INTERNET_LAST_VERIFIED=1
            print_info "$L_INTERNET_STATUS_MANAGED_APPSTORE"
            internet_handler_set_status "$status_var" "$INTERNET_LAST_STATUS"
            return 0
        fi
        if command -v vendor_feed_row >/dev/null 2>&1 && vendor_feed_row "$app_display" >/dev/null 2>&1; then
            internet_handler_vendor_truth "$app_display" "$APP_PATH" "$launch_target"
        else
            internet_handler_sparkle_check "$app_display" "$APP_PATH" "$launch_target"
        fi
        internet_handler_set_status "$status_var" "$INTERNET_LAST_STATUS"
    else
        print_info "$(internet_msg "$L_INTERNET_NOT_INSTALLED" "$app_display")"
    fi
}

# Vendor feed verification handler — the single feed-discovery implementation.
# Reached from internet_dispatch_silent_launch for any app that turns out to
# publish a feed (internet_feed_source). It only reads a feed, compares
# versions and reports; installing stays with the app's own updater.
internet_handler_vendor_latest() {
    local app_display="$1"
    local app_path="$2"
    local launch_target="${3:-$app_display}"
    local feed_url_override="${4:-}"

    local local_ver
    local_ver="$(app_version "$app_path")"
    INTERNET_LAST_VERIFIED=0
    print_info "$(internet_msg "$L_INTERNET_INSTALLED_VERSION" "$local_ver")"

    local remote_ver=""
    local feed_url=""

    # 1. Try Sparkle SUFeedURL from Info.plist
    feed_url="$(defaults read "$app_path/Contents/Info" SUFeedURL 2>/dev/null || true)"
    if [ -n "$feed_url" ]; then
        internet_handler_sparkle_check "$app_display" "$app_path" "$launch_target"
        return
    fi

    # 2. Try electron-updater (Contents/Resources/app-update.yml)
    local app_update_yml="$app_path/Contents/Resources/app-update.yml"
    local feed_unreadable=0
    if [ -f "$app_update_yml" ]; then
        local base_url yml_channel ch_file="latest-mac.yml"
        base_url="$(grep -E '^url:' "$app_update_yml" | head -1 | cut -d':' -f2- | tr -d ' "')"
        yml_channel="$(grep -E '^channel:' "$app_update_yml" | head -1 | cut -d':' -f2- | tr -d ' "'"'")"
        case "$yml_channel" in
            ''|latest|*[!A-Za-z0-9_-]*) ch_file="latest-mac.yml" ;;
            *) ch_file="${yml_channel}-mac.yml" ;;
        esac
        if [ -n "$base_url" ]; then
            base_url="${base_url%/}"
            local manifest_yml=""
            if [ "$ch_file" != "latest-mac.yml" ]; then
                manifest_yml="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --max-time 15 --retry 2 "${base_url}/${ch_file}" 2>/dev/null || true)"
            fi
            [ -n "$manifest_yml" ] || manifest_yml="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --max-time 15 --retry 2 "${base_url}/latest-mac.yml" 2>/dev/null || curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --max-time 15 --retry 2 "${base_url}/latest.yml" 2>/dev/null || true)"
            if [ -n "$manifest_yml" ]; then
                remote_ver="$(echo "$manifest_yml" | grep -E '^version:' | head -1 | cut -d':' -f2 | tr -d ' "')"
            else
                # Not every electron-updater endpoint is a static manifest.
                # Antigravity's hub answers 404 to latest-mac.yml and
                # latest.yml because it expects platform and arch parameters,
                # so there is nothing to parse and nothing wrong either. That
                # is a fact about the feed, not a fault of this run.
                feed_unreadable=1
            fi
        fi
    fi

    # 3. Try custom feed_url override
    if [ -z "$remote_ver" ] && [ -n "$feed_url_override" ]; then
        local body
        body="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --max-time 15 --retry 2 "$feed_url_override" 2>/dev/null || true)"
        if [ -n "$body" ]; then
            remote_ver="$(echo "$body" | grep -o 'sparkle:shortVersionString="[^"]*"' | head -1 | cut -d'"' -f2 || true)"
            [ -z "$remote_ver" ] && remote_ver="$(echo "$body" | sed -n 's/.*<sparkle:shortVersionString>\([^<]*\)<\/sparkle:shortVersionString>.*/\1/p' | head -1 || true)"
            [ -z "$remote_ver" ] && remote_ver="$(echo "$body" | grep -E '^version:' | head -1 | cut -d':' -f2 | tr -d ' "')"
            [ -z "$remote_ver" ] && remote_ver="$(echo "$body" | grep -o '"version": "[^"]*"' | head -1 | cut -d'"' -f4 || true)"
        fi
    fi

    if [ -z "$remote_ver" ]; then
        if [ "$feed_unreadable" -eq 1 ]; then
            print_info "$(internet_msg "$L_INTERNET_FEED_NOT_MACHINE_READABLE_FMT" "$app_display")"
        else
            print_warn "$L_INTERNET_STATUS_UNKNOWN_VERSION"
        fi
        INTERNET_LAST_STATUS="$L_INTERNET_STATUS_UNKNOWN_VERSION"
        INTERNET_LAST_VERIFIED=0
    else
        local rel
        rel="$(version_cmp "$remote_ver" "$local_ver")"
        if [ "$rel" = "newer" ]; then
            INTERNET_LAST_STATUS="$(internet_msg "$L_INTERNET_STATUS_UPDATE_AVAILABLE_FMT" "$local_ver" "$remote_ver")"
            INTERNET_LAST_VERIFIED=1
        elif [ "$rel" = "equal" ]; then
            INTERNET_LAST_STATUS="$(internet_msg "$L_INTERNET_STATUS_CURRENT_FMT" "$local_ver")"
            INTERNET_LAST_VERIFIED=1
        elif [ "$rel" = "older" ]; then
            INTERNET_LAST_STATUS="$(internet_msg "$L_INTERNET_STATUS_FEED_BEHIND_FMT" "$remote_ver" "$local_ver")"
            INTERNET_LAST_VERIFIED=0
        else
            INTERNET_LAST_STATUS="$L_INTERNET_STATUS_UNKNOWN_VERSION"
            INTERNET_LAST_VERIFIED=0
        fi
    fi

    if [ -z "$remote_ver" ] || [ "${rel:-unknown}" = "unknown" ]; then
        internet_handler_silent_launch "$app_display" "$launch_target" "" "$app_path"
        return
    fi
    [ "$rel" = "newer" ] || return 0
    local bid=""
    if command -v internet_app_bundle_id >/dev/null 2>&1; then
        bid="$(internet_app_bundle_id "$app_path")"
    fi
    if [ -n "$bid" ] && command -v internet_app_is_running >/dev/null 2>&1 && internet_app_is_running "$bid"; then
        INTERNET_LAST_STATUS="$(internet_msg "$L_INTERNET_STATUS_NEEDS_RESTART_FMT" "$local_ver" "$remote_ver")"
        return 0
    fi
    print_step "$(internet_msg "$L_INTERNET_LAUNCHING_HIDDEN" "$app_display")"
    if silent_launch_app "$launch_target"; then
        INTERNET_LAST_LAUNCH_OK=1
    else
        INTERNET_LAST_LAUNCH_OK=0
        INTERNET_LAST_STATUS="$L_INTERNET_STATUS_LAUNCH_FAILED"
        INTERNET_LAST_VERIFIED=0
    fi
}

# Staged-update detection for self-updating apps the toolkit launched.
#
# A Squirrel/ShipIt (Electron) updater installs only after the app quits, and a
# Sparkle updater with automatic installs does the same, so waiting the whole
# MAC_UPDATE_STAGE_WAIT for the version to change is idle time. These helpers
# let the vendor-truth wait loop quit the app (through the usual graceful-quit
# helper) as soon as an update has been staged on disk.
#
# Caches root: MAC_UPDATE_CACHES_DIR (default $HOME/Library/Caches).
#   Squirrel: <caches>/<bundle id>.ShipIt/ShipItState.plist created or modified
#     after the launch, or ShipIt_stderr.log gaining the line
#     "Detected this as an install request" after the launch.
#   Sparkle: <caches>/<bundle id>/org.sparkle-project.Sparkle/Installation
#     non-empty and created or modified after the launch.
# There is no equally cheap and reliable "no update available" signal: ShipIt
# only runs once an update is already staged, and the updater's "up to date"
# verdict is logged by the app itself in app-specific places, so the wait for
# apps without staging still ends at the cap.

internet_caches_dir() {
    printf '%s\n' "${MAC_UPDATE_CACHES_DIR:-${HOME:-}/Library/Caches}"
}

internet_logs_dir() {
    printf '%s\n' "${MAC_UPDATE_LOGS_DIR:-${HOME:-}/Library/Logs}"
}

# _internet_mtime <path>: modification time in epoch seconds, empty if absent.
_internet_mtime() {
    local m=""
    [ -e "$1" ] || return 1
    m="$(stat -c %Y "$1" 2>/dev/null)" || m=""
    case "$m" in ''|*[!0-9]*) m="$(stat -f %m "$1" 2>/dev/null)" || m="" ;; esac
    case "$m" in ''|*[!0-9]*) return 1 ;; esac
    printf '%s\n' "$m"
}

# internet_shipit_log_lines <bundle id>: current line count of ShipIt_stderr.log
# (0 when absent), taken before a launch so a stale line is never mistaken for
# a fresh install request.
internet_shipit_log_lines() {
    local log n
    case "$1" in ''|*/*|*[!A-Za-z0-9._-]*) printf '0\n'; return 0 ;; esac
    log="$(internet_caches_dir)/$1.ShipIt/ShipIt_stderr.log"
    n=0
    [ -f "$log" ] && n="$(wc -l < "$log" 2>/dev/null | tr -d '[:space:]')"
    case "$n" in ''|*[!0-9]*) n=0 ;; esac
    printf '%s\n' "$n"
}

# internet_staged_update_signal <bundle id> <launch epoch> <ShipIt log baseline>
# Returns 0 and prints the signal name when an update was staged after launch.
internet_staged_update_signal() {
    local bid="$1" since="$2" base="${3:-0}" warp_base="${4:-0}" warp_inode="${5:-}" root dir f m inode
    case "$bid" in ''|*/*|*[!A-Za-z0-9._-]*) return 1 ;; esac
    case "$since" in ''|*[!0-9]*) return 1 ;; esac
    case "$base" in ''|*[!0-9]*) base=0 ;; esac
    case "$warp_base" in ''|*[!0-9]*) warp_base=0 ;; esac
    root="$(internet_caches_dir)"
    dir="$root/$bid.ShipIt"
    if [ -d "$dir" ]; then
        f="$dir/ShipItState.plist"
        m="$(_internet_mtime "$f")" && [ "$m" -ge "$since" ] &&
            { printf 'squirrel:ShipItState.plist\n'; return 0; }
        f="$dir/ShipIt_stderr.log"
        if [ -f "$f" ] && m="$(_internet_mtime "$f")" && [ "$m" -ge "$since" ] &&
            tail -n "+$((base + 1))" "$f" 2>/dev/null | grep -Fq "Detected this as an install request"; then
            printf 'squirrel:install-request\n'
            return 0
        fi
    fi
    dir="$root/$bid/org.sparkle-project.Sparkle/Installation"
    if [ -d "$dir" ] && [ -n "$(ls -A "$dir" 2>/dev/null)" ]; then
        m="$(_internet_mtime "$dir")" && [ "$m" -ge "$since" ] &&
            { printf 'sparkle:Installation\n'; return 0; }
    fi
    # Warp stages without Squirrel/Sparkle: it downloads, mounts and copies the
    # new bundle under Application Support, logs "Downloaded update to <ver> at
    # update ID <id>" to ~/Library/Logs/warp.log (rotated at every launch, so a
    # fresh mtime means this session) and applies it only when it quits. Seen
    # in 4 of 4 sessions on 2026-11-05..20 (marker ~10-30 s after launch).
    if [ "$bid" = "dev.warp.Warp-Stable" ]; then
        f="${MAC_UPDATE_OS_LOGS_DIR:-${HOME:-}/Library/Logs}/warp.log"
        if [ -f "$f" ] && [ -n "$warp_inode" ]; then
            inode="$(stat -f %i "$f" 2>/dev/null || stat -c %i "$f" 2>/dev/null)"
            [ "$inode" = "$warp_inode" ] || warp_base=0
        fi
        if [ -f "$f" ] && m="$(_internet_mtime "$f")" && [ "$m" -ge "$since" ] &&
            [ "$(wc -l < "$f" | tr -d '[:space:]')" -gt "$warp_base" ] &&
            tail -n "+$((warp_base + 1))" "$f" 2>/dev/null | grep -Fq "Downloaded update to "; then
            printf 'warp:downloaded-update\n'
            return 0
        fi
    fi
    return 1
}

# internet_btm_state <bundle id>: "disallowed" | "allowed" | "unknown".
# Whether macOS Background Task Management blocks the app (Login Items &
# Extensions). Read-only; it never changes BTM and never asks for anything.
# The unprivileged `sfltool dumpbtm` can block on an authorization dialog, so it
# is never used. The dump comes from:
#   1. MAC_UPDATE_BTM_DUMP (a file; tests, support), else
#   2. `sudo -n sfltool dumpbtm`, ONLY when `sudo -n true` succeeds at that
#      moment, i.e. the run's single administrator approval (update_all.sh,
#      kept alive for the run) is already held. No cached approval, a dry run,
#      a scheduled run or a declined prompt: "unknown". sudo is never called
#      without -n and no approval is requested for this.
# One dump per run (cached in the session directory), under a short time limit,
# stdin from /dev/null. MAC_UPDATE_BTM_CHECK=0 switches detection off.
internet_btm_state() {
    local bid="$1" dump="" cache="" src="${MAC_UPDATE_BTM_DUMP:-}"
    [ -n "$bid" ] || { printf 'unknown\n'; return 0; }
    if [ -n "$src" ]; then
        [ -f "$src" ] && dump="$(cat "$src" 2>/dev/null || true)"
    elif [ "${MAC_UPDATE_BTM_CHECK:-1}" != "0" ]; then
        cache="${MAC_UPDATE_SESSION_DIR:-}"
        if [ -n "$cache" ] && [ -d "$cache" ] && [ -f "$cache/btm_dump.txt" ]; then
            dump="$(cat "$cache/btm_dump.txt" 2>/dev/null || true)"
        elif command -v sudo >/dev/null 2>&1 && command -v sfltool >/dev/null 2>&1 && sudo -n true </dev/null >/dev/null 2>&1; then
            local limit="${MAC_UPDATE_BTM_TIMEOUT:-4}"
            case "$limit" in ''|*[!0-9]*) limit=4 ;; esac
            if command -v run_with_timeout >/dev/null 2>&1; then
                dump="$(run_with_timeout "$limit" sudo -n sfltool dumpbtm </dev/null 2>/dev/null || true)"
            fi
            [ -n "$cache" ] && [ -d "$cache" ] && printf '%s\n' "$dump" > "$cache/btm_dump.txt" 2>/dev/null
        fi
    fi
    [ -n "$dump" ] || { printf 'unknown\n'; return 0; }
    printf '%s\n' "$dump" | PYTHONPATH="$_INTERNET_HANDLERS_DIR/python${PYTHONPATH:+:$PYTHONPATH}" python3 -c '
import sys
from btm_status import btm_state
print(btm_state(sys.stdin.read(), sys.argv[1]))
' "$bid" 2>/dev/null || printf 'unknown\n'
}

# internet_launch_policy <app>
# Prints the app's launch policy from config/vendor_launch_policy.txt:
# "direct-only" (install only from the verified vendor artifact, never launch),
# "never-launch" (verify only, never launch or quit) or "default".
internet_launch_policy() {
    local app="$1" cfg line name pol
    cfg="${_INTERNET_HANDLERS_DIR}/../config/vendor_launch_policy.txt"
    if [ -n "$app" ] && [ -f "$cfg" ]; then
        while IFS= read -r line || [ -n "$line" ]; do
            line="${line%%#*}"
            case "$line" in *'|'*) ;; *) continue ;; esac
            name="${line%%|*}"
            pol="${line#*|}"
            name="${name#"${name%%[![:space:]]*}"}"
            name="${name%"${name##*[![:space:]]}"}"
            pol="${pol#"${pol%%[![:space:]]*}"}"
            pol="${pol%"${pol##*[![:space:]]}"}"
            if [ "$name" = "$app" ]; then
                case "$pol" in
                    direct-only|never-launch) printf '%s\n' "$pol"; return 0 ;;
                esac
            fi
        done < "$cfg"
    fi
    printf 'default\n'
}

# internet_handler_vendor_feed_failed <app> <app_path> <launch_target> <installed> <lookup_rc>
# The vendor feed could not be used this run (lookup_rc 3 = fetched but no usable
# version; anything else = fetch failure, see internet_diag.txt for curl/HTTP).
#
# 1. Cached proof: a successful check younger than MAC_UPDATE_FEED_CACHE_TTL_H
#    (default 24 h) listed exactly the installed version -> current, NO launch.
#    Status code current_cached. It is deliberately NOT counted as "verified":
#    critical_rules 6b reserves that word for a remote version compared in this
#    run, and a cached observation is older evidence. It is not a warning either:
#    the comparison did happen, against the vendor's own feed, within the TTL.
# 2. Otherwise the historical native-updater fallback runs (the app's own updater
#    remains the recovery path), but the status says "feed unreachable" /
#    "feed unreadable" (code feed_unreachable, soft) instead of a bare
#    "launched (unverified)", so the summary names the real cause. Apps in
#    config/vendor_launch_policy.txt are never launched: they report
#    "version not checked (app not launched)" (also feed_unreachable).
internet_handler_vendor_feed_failed() {
    local app="$1" app_path="$2" launch_target="$3" I="$4" lrc="${5:-2}"
    local reason="fetch"
    [ "$lrc" -eq 3 ] && reason="parse"
    command -v vendor_feed_state_record >/dev/null 2>&1 && vendor_feed_state_record "$app" fail "$reason"

    local proof=""
    if command -v vendor_feed_state_cached_proof >/dev/null 2>&1 \
        && proof="$(vendor_feed_state_cached_proof "$app" "$I")" && [ -n "$proof" ]; then
        local age="${proof#*|}"
        INTERNET_LAST_STATUS="$(printf "$L_INTERNET_STATUS_FEED_CACHED_CURRENT_FMT" "$age" "$I")"
        INTERNET_LAST_VERIFIED=0
        INTERNET_LAST_LAUNCH_OK=0
        command -v internet_diag_log >/dev/null 2>&1 && \
            internet_diag_log "Vendor feed $app: $reason failure; cached proof ${proof%%|*} = installed $I (age ${age} h) - not launched"
        print_ok "$(internet_status_body "$INTERNET_LAST_STATUS")"
        return 0
    fi

    # Apps that must never be launched (config/vendor_launch_policy.txt) get no
    # native-updater fallback: report the unchecked state honestly instead.
    if [ "$(internet_launch_policy "$app")" != "default" ]; then
        INTERNET_LAST_STATUS="$L_INTERNET_STATUS_FEED_UNREACHABLE_NOLAUNCH"
        INTERNET_LAST_VERIFIED=0
        INTERNET_LAST_LAUNCH_OK=0
        print_warn "$(internet_status_body "$INTERNET_LAST_STATUS")"
        return 0
    fi
    if [ "$reason" = "parse" ]; then
        print_warn "$(printf "$L_INTERNET_VENDOR_FEED_UNPARSEABLE_FMT" "$app")"
    else
        print_warn "$(printf "${L_INTERNET_VENDOR_FEED_UNREACHABLE_FMT:-Vendor feed for %s unreachable}" "$app")"
    fi
    internet_handler_silent_launch "$app" "$launch_target" "" "$app_path"
    if [ "${INTERNET_LAST_LAUNCH_OK:-0}" -eq 1 ]; then
        if [ "$reason" = "parse" ]; then
            INTERNET_LAST_STATUS="$L_INTERNET_STATUS_FEED_UNREADABLE"
        else
            INTERNET_LAST_STATUS="$L_INTERNET_STATUS_FEED_UNREACHABLE"
        fi
    fi
    INTERNET_LAST_VERIFIED=0
    return 0
}

# ── Vendor Truth Handler (v1.5.0) ───────────────────────────
# Consults the vendor feed first, launches updater only if needed,
# and supports vendor direct download/installation when configured.
internet_handler_vendor_truth() {
    local app="$1"
    local app_path="$2"
    local launch_target="${3:-$app}"

    local I
    I="$(app_version "$app_path")"
    INTERNET_LAST_VERIFIED=0
    INTERNET_LAST_LAUNCH_OK=0

    local row lrc
    row="$(vendor_feed_lookup "$app" 2>/dev/null)"
    lrc=$?
    if [ -z "$row" ]; then
        [ "$lrc" -eq 0 ] && lrc=2
        internet_handler_vendor_feed_failed "$app" "$app_path" "$launch_target" "$I" "$lrc"
        return
    fi

    local R URL CK CS ART HOST POLICY
    IFS='|' read -r R URL CK CS ART HOST POLICY <<EOF
$row
EOF
    command -v vendor_feed_state_record >/dev/null 2>&1 && vendor_feed_state_record "$app" ok "$R"

    local rel
    rel="$(version_cmp "$R" "$I")"
    if [ "$rel" = "equal" ]; then
        INTERNET_LAST_STATUS="$(printf "$L_INTERNET_STATUS_VENDOR_CURRENT_FMT" "$I")"
        INTERNET_LAST_VERIFIED=1
        print_ok "$(internet_status_body "$INTERNET_LAST_STATUS")"
        return 0
    elif [ "$rel" = "older" ]; then
        # The primary feed lists only the stable release. Before calling it stale,
        # check whether the app's own Sparkle appcast publishes the installed
        # version in another channel (e.g. gradual-rollout). That proves "current";
        # it is never used as an install target (partial rollouts stay with the
        # native updater).
        local _appcast_channel=""
        if command -v vendor_appcast_published_channel >/dev/null 2>&1 \
            && _appcast_channel="$(vendor_appcast_published_channel "$app" "$app_path" 2>/dev/null)" \
            && [ -n "$_appcast_channel" ]; then
            INTERNET_LAST_STATUS="$(printf "$L_INTERNET_STATUS_VENDOR_CHANNEL_CURRENT_FMT" "$I")"
            INTERNET_LAST_VERIFIED=1
            print_ok "$(internet_status_body "$INTERNET_LAST_STATUS")"
            return 0
        fi
        # High-water mark (2026-11-08, Proton Mail): the vendor already published
        # a version >= the installed one, and its feed now lists an older one.
        # That is a regression of the feed, not of this Mac: report current,
        # never warn, never launch, never install from it. The status has its own
        # code (current_feed_regressed) because no live feed confirms the
        # installed version this run.
        local _hw=""
        if command -v vendor_feed_state_high_water >/dev/null 2>&1 \
            && _hw="$(vendor_feed_state_high_water "$app" "$I")" && [ -n "$_hw" ]; then
            INTERNET_LAST_STATUS="$(printf "$L_INTERNET_STATUS_FEED_REGRESSED_FMT" "$I" "$_hw" "$R")"
            INTERNET_LAST_VERIFIED=0
            command -v internet_diag_log >/dev/null 2>&1 && \
                internet_diag_log "Vendor feed $app: feed lists $R < installed $I, but the vendor published $_hw before (high-water) - reported current"
            print_ok "$(internet_status_body "$INTERNET_LAST_STATUS")"
            return 0
        fi
        # Installed is ahead of the feed (no proof of a regression): up to date,
        # reported as info with the note "vendor feed behind installed".
        INTERNET_LAST_STATUS="$(printf "$L_INTERNET_STATUS_FEED_BEHIND_FMT" "$R" "$I")"
        INTERNET_LAST_VERIFIED=0
        command -v internet_diag_log >/dev/null 2>&1 && \
            internet_diag_log "Vendor feed $app: feed lists $R < installed $I - vendor feed behind installed, reported current"
        print_info "$(internet_status_body "$INTERNET_LAST_STATUS")"
        return 0
    elif [ "$rel" = "unknown" ]; then
        INTERNET_LAST_STATUS="$L_INTERNET_STATUS_UNKNOWN_VERSION"
        INTERNET_LAST_VERIFIED=0
        print_warn "$(internet_status_body "$INTERNET_LAST_STATUS")"
        return 0
    elif [ "$rel" = "newer" ]; then
        if [ "${MAC_UPDATE_DRY_RUN:-0}" = "1" ] || [ "${MAC_UPDATE_VERIFY_ONLY:-0}" = "1" ]; then
            INTERNET_LAST_STATUS="$(printf "$L_INTERNET_STATUS_UPDATE_AVAILABLE_FMT" "$I" "$R")"
            INTERNET_LAST_VERIFIED=1
            print_info "$(internet_status_body "$INTERNET_LAST_STATUS")"
            return 0
        fi

        # Staged releases may be eligible for this user's vendor-assigned
        # cohort. Keep the native updater, but never bypass it with a direct
        # public artifact. This decision is freshly re-evaluated every run.
        local staged_rollout=0
        if [ "${POLICY:-eligible}" = "rollout_hold" ]; then
            staged_rollout=1
            ART="-"
        fi

        local BID=""
        if command -v internet_app_bundle_id >/dev/null 2>&1; then
            BID="$(internet_app_bundle_id "$app_path")"
        fi
        if [ -n "$BID" ] && command -v internet_app_is_running >/dev/null 2>&1 && internet_app_is_running "$BID"; then
            INTERNET_LAST_STATUS="$(printf "$L_INTERNET_STATUS_NEEDS_RESTART_FMT" "$I" "$R")"
            INTERNET_LAST_VERIFIED=1
            return 0
        fi

        # Launch policy (config/vendor_launch_policy.txt). never-launch: verify
        # only, the user opens the app to update. direct-only: the verified
        # vendor artifact is the only install path; without one (or with direct
        # installs disabled, or a staged rollout) the app is reported the same
        # way and never launched.
        local launch_policy
        launch_policy="$(internet_launch_policy "$app")"
        if [ "$launch_policy" = "never-launch" ] || {
            [ "$launch_policy" = "direct-only" ] && { [ "$ART" = "-" ] || [ "${MAC_UPDATE_VENDOR_DIRECT:-1}" = "0" ]; }; }; then
            if [ "$launch_policy" = "never-launch" ]; then
                INTERNET_LAST_STATUS="$(printf "$L_INTERNET_STATUS_OPEN_TO_UPDATE_HINT_FMT" "$I" "$R")"
            else
                INTERNET_LAST_STATUS="$(printf "$L_INTERNET_STATUS_OPEN_TO_UPDATE_FMT" "$I" "$R")"
            fi
            # "Open the app" is no use when macOS blocks it in the background
            # (Login Items): it closes right after opening. Say what to allow.
            if [ -n "$BID" ] && [ "$(internet_btm_state "$BID")" = "disallowed" ]; then
                INTERNET_LAST_STATUS="$(printf "$L_INTERNET_STATUS_BLOCKED_LOGIN_ITEMS_FMT" "$I" "$R" "$app")"
            fi
            INTERNET_LAST_VERIFIED=1
            INTERNET_LAST_LAUNCH_OK=0
            command -v internet_diag_log >/dev/null 2>&1 && \
                internet_diag_log "Vendor truth $app: $I < $R; launch policy $launch_policy - not launched"
            print_warn "$(internet_status_body "$INTERNET_LAST_STATUS")"
            return 0
        fi

        local is_vdf=0
        [ "$launch_policy" = "direct-only" ] && is_vdf=1
        local vdf_file="${_INTERNET_HANDLERS_DIR}/../config/vendor_direct_first.txt"
        if [ -f "$vdf_file" ]; then
            while IFS= read -r line || [ -n "$line" ]; do
                line="${line%%#*}"
                line="${line#"${line%%[![:space:]]*}"}"
                line="${line%"${line##*[![:space:]]}"}"
                [ -z "$line" ] && continue
                if [ "$line" = "$app" ]; then
                    is_vdf=1
                    break
                fi
            done < "$vdf_file"
        fi

        local bypass_launch=0
        if [ "$is_vdf" -eq 1 ] && [ "$ART" != "-" ] && [ "${MAC_UPDATE_VENDOR_DIRECT:-1}" != "0" ]; then
            local app_running=0
            if [ -n "$BID" ] && command -v internet_app_is_running >/dev/null 2>&1 && internet_app_is_running "$BID"; then
                app_running=1
            fi
            if [ "$app_running" -eq 0 ]; then
                bypass_launch=1
            fi
        fi

        if [ "$bypass_launch" -eq 0 ] && [ "$launch_policy" = "default" ]; then
            local WAIT="${MAC_UPDATE_STAGE_WAIT:-90}"
            if [ "$app" = "Grok Bot" ] && [ -z "${MAC_UPDATE_STAGE_WAIT+x}" ] &&
                PYTHONPATH="$_INTERNET_HANDLERS_DIR/python${PYTHONPATH:+:$PYTHONPATH}" python3 -c '
import sys
from vendor_feeds import repeated_grok_wait
sys.exit(0 if repeated_grok_wait(*sys.argv[1:]) else 1)
' "$(internet_logs_dir)/run_summary_latest.json" "$I" "$R"; then
                WAIT=45
            fi
            case "$WAIT" in ''|*[!0-9]*) WAIT=90 ;; esac
            [ "$WAIT" -gt 600 ] && WAIT=600
            if [ "$WAIT" -gt 0 ]; then
                print_step "$(printf "$L_INTERNET_LAUNCH_CYCLE_FMT" "$app" "$R")"
                local launch_epoch shipit_base warp_base=0 warp_inode="" warp_log
                if [ "$BID" = "dev.warp.Warp-Stable" ]; then
                warp_log="${MAC_UPDATE_OS_LOGS_DIR:-${HOME:-}/Library/Logs}/warp.log"
                if [ -f "$warp_log" ]; then
                    warp_base="$(wc -l < "$warp_log" | tr -d '[:space:]')"
                    warp_inode="$(stat -f %i "$warp_log" 2>/dev/null || stat -c %i "$warp_log" 2>/dev/null)"
                fi
                fi
                launch_epoch="$(date +%s 2>/dev/null)"
                shipit_base="$(internet_shipit_log_lines "$BID")"
                if ! silent_launch_app "$launch_target"; then
                    INTERNET_LAST_STATUS="$L_INTERNET_STATUS_LAUNCH_FAILED"
                    INTERNET_LAST_VERIFIED=0
                    return 0
                fi
                INTERNET_LAST_LAUNCH_OK=1
                # A launch racing with the user opening this app must never
                # authorize a quit. The launcher records only toolkit ownership.
                local owned=0
                if [ -n "$BID" ] && [ -n "${MAC_UPDATE_SESSION_DIR:-}" ] &&
                    [ -f "$MAC_UPDATE_SESSION_DIR/toolkit_launched.txt" ] &&
                    grep -Fqx "$BID" "$MAC_UPDATE_SESSION_DIR/toolkit_launched.txt"; then
                    owned=1
                fi
                local elapsed=0 I2="$I" rel2 early_quit=0 staged_sig=""
                while :; do
                    I2="$(app_version "$app_path")"
                    rel2="$(version_cmp "$R" "$I2")"
                    if [ "$rel2" = "equal" ] || [ "$rel2" = "older" ]; then
                        if [ "$owned" -eq 1 ]; then
                            INTERNET_VERIFIED_LAUNCHES="${INTERNET_VERIFIED_LAUNCHES:-}|$BID|"
                        fi
                        INTERNET_LAST_STATUS="$(printf "$L_INTERNET_STATUS_UPDATED_FMT" "$I2")"
                        INTERNET_LAST_VERIFIED=1
                        return 0
                    fi
                    [ "$elapsed" -ge "$WAIT" ] && break
                    # Updaters that install on quit (Squirrel/ShipIt, Sparkle
                    # auto-install) are idle once the update is staged: quit
                    # the toolkit-launched app now instead of waiting the cap.
                    if [ "$owned" -eq 1 ] &&
                        staged_sig="$(internet_staged_update_signal "$BID" "$launch_epoch" "$shipit_base" "$warp_base" "$warp_inode")"; then
                        early_quit=1
                        command -v internet_diag_log >/dev/null 2>&1 && \
                            internet_diag_log "Vendor truth $app: staged update ($staged_sig) after ${elapsed}s - quitting early"
                        break
                    fi
                    sleep 1
                    elapsed=$((elapsed + 1))
                    if [ "$elapsed" -lt "$WAIT" ] && [ $((elapsed % 30)) -eq 0 ]; then
                        print_info "$app: ${elapsed}s / ${WAIT}s"
                    fi
                done
                if [ "$owned" -eq 1 ] && command -v internet_app_quit_gracefully >/dev/null 2>&1; then
                    internet_app_quit_gracefully "$BID" 2>/dev/null || true
                    # Some native updaters finalize on quit; stop polling as
                    # soon as the offered version lands, with a short bound.
                    # An early quit keeps the time the cap would have idled.
                    # 10 s when a staged-update signal was seen (updaters that
                    # finalize on quit); 3 s when none was, since an updater
                    # that staged nothing has nothing to finish.
                    local post_wait_sig="${MAC_UPDATE_POST_QUIT_WAIT:-10}" post_wait_idle="${MAC_UPDATE_POST_QUIT_WAIT_IDLE:-3}"
                    case "$post_wait_sig" in ''|*[!0-9]*) post_wait_sig=10 ;; esac
                    case "$post_wait_idle" in ''|*[!0-9]*) post_wait_idle=3 ;; esac
                    local post_wait="$post_wait_idle"
                    if [ "$early_quit" -eq 1 ]; then
                        post_wait=$((post_wait_sig + WAIT - elapsed))
                    elif internet_staged_update_signal "$BID" "$launch_epoch" "$shipit_base" "$warp_base" "$warp_inode" >/dev/null; then
                        post_wait="$post_wait_sig"
                    fi
                    elapsed=0
                    while [ "$elapsed" -lt "$post_wait" ]; do
                        I2="$(app_version "$app_path")"
                        rel2="$(version_cmp "$R" "$I2")"
                        if [ "$rel2" = "equal" ] || [ "$rel2" = "older" ]; then
                            INTERNET_VERIFIED_LAUNCHES="${INTERNET_VERIFIED_LAUNCHES:-}|$BID|"
                            INTERNET_LAST_STATUS="$(printf "$L_INTERNET_STATUS_UPDATED_FMT" "$I2")"
                            INTERNET_LAST_VERIFIED=1
                            return 0
                        fi
                        sleep 1
                        elapsed=$((elapsed + 1))
                    done
                fi
            fi
        fi

        if [ "$ART" != "-" ] && [ "${MAC_UPDATE_VENDOR_DIRECT:-1}" != "0" ]; then
            local still_running=0
            if [ -n "$BID" ] && command -v internet_app_is_running >/dev/null 2>&1 && internet_app_is_running "$BID"; then
                still_running=1
            fi
            if [ "$still_running" -eq 0 ] && command -v vendor_direct_install >/dev/null 2>&1; then
                local _dl_host="${URL#https://}"
                _dl_host="${_dl_host%%[/?#:]*}"
                [ -n "$_dl_host" ] || _dl_host="${HOST%%,*}"
                print_step "$(printf "$L_INTERNET_VENDOR_DIRECT_FMT" "$app" "$R" "$_dl_host")"
                vendor_direct_install "$app_path" "$URL" "$ART" "$CK" "$CS" "$HOST" "$R"
                local vrc=$?
                if [ "$vrc" -eq 0 ]; then
                    local I3
                    I3="$(app_version "$app_path")"
                    local rel3
                    rel3="$(version_cmp "$R" "$I3")"
                    if [ "$rel3" = "equal" ] || [ "$rel3" = "older" ]; then
                        INTERNET_LAST_STATUS="$(printf "$L_INTERNET_STATUS_UPDATED_FMT" "$I3")"
                        INTERNET_LAST_VERIFIED=1
                        return 0
                    else
                        INTERNET_LAST_STATUS="$(printf "$L_INTERNET_STATUS_BEHIND_FMT" "$I3" "$R")"
                        INTERNET_LAST_VERIFIED=1
                        return 0
                    fi
                elif [ "$vrc" -eq 4 ]; then
                    INTERNET_LAST_STATUS="$(printf "$L_INTERNET_STATUS_NEEDS_RESTART_FMT" "$I" "$R")"
                    INTERNET_LAST_VERIFIED=1
                    return 0
                elif [ "$vrc" -eq 3 ]; then
                    INTERNET_LAST_STATUS="$L_INTERNET_STATUS_INSTALL_ERROR"
                    INTERNET_LAST_VERIFIED=0
                    INTERNET_HARD_FAIL=1
                    return 1
                else
                    INTERNET_LAST_STATUS="$L_INTERNET_STATUS_DOWNLOAD_ERROR"
                    INTERNET_LAST_VERIFIED=0
                    INTERNET_SOFT_FAIL=1
                    # A failed public download must not remove the vendor's
                    # supported updater as a recovery path. Report only the
                    # launch; a later verified version check proves completion.
                    # direct-only apps are never launched (vendor_launch_policy.txt).
                    if [ "$bypass_launch" -eq 1 ] && [ "$launch_policy" != "direct-only" ]; then
                        internet_handler_silent_launch "$app" "$launch_target" "" "$app_path"
                    fi
                    return 0
                fi
            fi
        fi

        # The updater may have installed an intermediate version without reaching
        # the offered target. Report the latest observed version, not the snapshot.
        local observed_ver
        observed_ver="$(app_version "$app_path")"
        if [ -n "$observed_ver" ]; then
            I="$observed_ver"
            case "$(version_cmp "$R" "$I")" in
                equal|older)
                    INTERNET_LAST_STATUS="$(printf "$L_INTERNET_STATUS_UPDATED_FMT" "$I")"
                    INTERNET_LAST_VERIFIED=1
                    return 0
                    ;;
            esac
        fi
        if [ -n "$BID" ] && command -v internet_app_is_running >/dev/null 2>&1 && internet_app_is_running "$BID"; then
            INTERNET_LAST_STATUS="$(printf "$L_INTERNET_STATUS_NEEDS_RESTART_FMT" "$I" "$R")"
        elif [ "$staged_rollout" -eq 1 ]; then
            INTERNET_LAST_STATUS="$(printf "$L_INTERNET_STATUS_ROLLOUT_HOLD_FMT" "$I" "$R")"
        else
            INTERNET_LAST_STATUS="$(printf "$L_INTERNET_STATUS_BEHIND_FMT" "$I" "$R")"
        fi
        INTERNET_LAST_VERIFIED=1
        return 0
    fi
}

# ── Omaha / Chromium Updaters (v1.5.0) ──────────────────────
omaha_read_increment() {
    local log_file="$1"
    local init_size="${2:-0}"
    [ -f "$log_file" ] || return 0
    local cur_size
    cur_size=$(wc -c < "$log_file" 2>/dev/null | tr -d ' ' || echo 0)
    if [ "$cur_size" -lt "$init_size" ]; then
        local old_file="${log_file}.old"
        if [ -f "$old_file" ]; then
            tail -c +$((init_size + 1)) "$old_file" 2>/dev/null || true
        fi
        cat "$log_file" 2>/dev/null || true
    elif [ "$cur_size" -gt "$init_size" ]; then
        tail -c +$((init_size + 1)) "$log_file" 2>/dev/null || true
    fi
}

omaha_chrome_version_history_public() {
    local vh_url="https://versionhistory.googleapis.com/v1/chrome/platforms/mac_arm64/channels/stable/versions/all/releases?filter=endtime=none"
    local vh_json=""
    vh_json="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --max-time 15 "$vh_url" 2>/dev/null || true)"
    [ -n "$vh_json" ] || return 0
    printf '%s\n' "$vh_json" | PYTHONPATH="$_INTERNET_HANDLERS_DIR/python${PYTHONPATH:+:$PYTHONPATH}" python3 -c '
import sys
from vendor_feeds import version_history_public
print(version_history_public(sys.stdin.read()) or "")
' 2>/dev/null || true
}

# ── Omaha proof from updater_history.jsonl (2026-09-28) ─────
# Chromium updaters (GoogleUpdater, CometUpdater) write a structured
# updater_history.jsonl next to updater.log. It records every scheduled
# check's per-app outcome (NO_UPDATE / UPDATED) with the build it saw, which
# the text log no longer does reliably: GoogleUpdater 156 prints the Omaha
# response body on its own unprefixed line. The history file for each log is
# derived from the log path, so tests that point the log at /dev/null stay
# hermetic.
omaha_history_files_for_logs() {
    local log dir
    for log in "$@"; do
        [ -n "$log" ] || continue
        dir="$(dirname "$log")"
        [ -f "$dir/updater_history.jsonl.old" ] && printf '%s\n' "$dir/updater_history.jsonl.old"
        [ -f "$dir/updater_history.jsonl" ] && printf '%s\n' "$dir/updater_history.jsonl"
    done
    return 0
}

google_updater_logs() {
    printf '%s\n' "${MAC_UPDATE_GOOGLE_USER_LOG:-$HOME/Library/Application Support/Google/GoogleUpdater/updater.log}"
    printf '%s\n' "${MAC_UPDATE_GOOGLE_SYS_LOG:-/Library/Application Support/Google/GoogleUpdater/updater.log}"
}

# omaha_history_proof <appid> <app_path> <log>...
# Sets INTERNET_LAST_STATUS / INTERNET_LAST_VERIFIED=1 and returns 0 when the
# updater recorded NO_UPDATE (or UPDATED) for exactly the installed build
# within MAC_UPDATE_OMAHA_MAX_AGE_H hours. Returns 1 otherwise, untouched.
omaha_history_proof() {
    local appid="$1" app_path="$2"
    shift 2
    local files short build max_age res
    files="$(omaha_history_files_for_logs "$@")"
    if [ -z "$files" ]; then
        command -v internet_diag_log >/dev/null 2>&1 && \
            internet_diag_log "Omaha history proof refused for $appid: no updater_history.jsonl next to: $*"
        return 1
    fi
    short="$(app_version "$app_path")"
    build=""
    if command -v app_build_version >/dev/null 2>&1; then
        build="$(app_build_version "$app_path")"
    fi
    max_age="${MAC_UPDATE_OMAHA_MAX_AGE_H:-6}"
    # Line 1: HH:MM when proven, empty otherwise. Line 2: why (logged on refusal).
    local out why
    out="$(printf '%s\n' "$files" | PYTHONPATH="$_INTERNET_HANDLERS_DIR/python${PYTHONPATH:+:$PYTHONPATH}" python3 -c '
import sys
from vendor_feeds import omaha_history_explain
appid, short, build = sys.argv[1], sys.argv[2], sys.argv[3]
try:
    max_age = float(sys.argv[4])
except Exception:
    max_age = 6.0
paths = sys.stdin.read().splitlines()
chunks = []
for path in paths:
    try:
        with open(path, "r", encoding="utf-8", errors="replace") as fh:
            chunks.append(fh.read())
    except Exception:
        pass
ex = omaha_history_explain("\n".join(chunks), appid, [short, build], max_age)
proof = ex["proof"]
print(proof[1] if proof else "")
print("reason=%s state=%s version=%s age_h=%s max_age_h=%s installed=%s/%s files=%d" % (
    ex["reason"], ex.get("state", "-") or "-", ex.get("version", "-") or "-",
    ex.get("age_h", "-"), max_age, short or "-", build or "-", len(paths)))
' "$appid" "$short" "$build" "$max_age" 2>/dev/null || true)"
    res="$(printf '%s\n' "$out" | sed -n 1p)"
    why="$(printf '%s\n' "$out" | sed -n 2p)"
    if [ -z "$res" ]; then
        command -v internet_diag_log >/dev/null 2>&1 && \
            internet_diag_log "Omaha history proof refused for $appid: ${why:-history unreadable}"
        return 1
    fi
    INTERNET_LAST_STATUS="$(printf "$L_INTERNET_STATUS_OMAHA_RECENT_FMT" "$res")"
    INTERNET_LAST_VERIFIED=1
    return 0
}

# omaha_history_has_event_since <appid> <since_epoch> <log>...
# Returns 0 as soon as updater_history.jsonl records ANY UPDATE END event
# (NO_UPDATE, UPDATED, or UPDATE_ERROR) for <appid> at or after <since_epoch>-2,
# so callers never sit idle until MAC_UPDATE_OMAHA_WAIT after an updater error.
omaha_history_has_event_since() {
    local appid="$1" since="$2"
    shift 2
    case "$since" in ''|*[!0-9]*) return 1 ;; esac
    [ "$since" -gt 0 ] || return 1
    local files
    files="$(omaha_history_files_for_logs "$@")"
    [ -n "$files" ] || return 1
    printf '%s\n' "$files" | PYTHONPATH="$_INTERNET_HANDLERS_DIR/python${PYTHONPATH:+:$PYTHONPATH}" python3 -c '
import sys
from vendor_feeds import omaha_history_explain
appid = sys.argv[1]
since = float(sys.argv[2])
chunks = []
for p in sys.stdin.read().splitlines():
    try:
        with open(p, "r", encoding="utf-8", errors="replace") as fh:
            chunks.append(fh.read())
    except Exception:
        pass
ex = omaha_history_explain("\n".join(chunks), appid, [], 24.0)
ev_ep = ex.get("event_epoch")
sys.exit(0 if isinstance(ev_ep, (int, float)) and ev_ep >= since - 2.0 and ex.get("state") else 1)
' "$appid" "$since" >/dev/null 2>&1
}

# omaha_history_tcc_block <appid> <app_path> <max_age_h> <log>...
# Prints "<installed>|<offered>" and returns 0 when updater_history.jsonl shows
# a recent UPDATE_ERROR with code 74103 (macOS SystemPolicyAppBundles / App
# Management denial) for an offered build newer than the installed app.
omaha_history_tcc_block() {
    local appid="$1" app_path="$2" max_age="${3:-6}"
    shift 3
    local files short
    files="$(omaha_history_files_for_logs "$@")"
    [ -n "$files" ] || return 1
    short="$(app_version "$app_path")"
    [ -n "$short" ] || return 1
    printf '%s\n' "$files" | PYTHONPATH="$_INTERNET_HANDLERS_DIR/python${PYTHONPATH:+:$PYTHONPATH}" python3 -c '
import sys
from vendor_feeds import omaha_history_explain, version_compare
appid, short = sys.argv[1], sys.argv[2]
try:
    max_age = float(sys.argv[3])
except Exception:
    max_age = 6.0
chunks = []
for p in sys.stdin.read().splitlines():
    try:
        with open(p, "r", encoding="utf-8", errors="replace") as fh:
            chunks.append(fh.read())
    except Exception:
        pass
ex = omaha_history_explain("\n".join(chunks), appid, [short], max_age)
age = ex.get("age_h")
offered = ex.get("version") or ""
if (ex.get("state") == "UPDATE_ERROR"
        and ex.get("error_code") == 74103
        and isinstance(age, (int, float)) and 0 <= age <= max_age
        and offered and version_compare(offered, short) == 1):
    print(f"{short}|{offered}")
    sys.exit(0)
sys.exit(1)
' "$appid" "$short" "$max_age" 2>/dev/null
}

evaluate_omaha_status() {
    local app="$1"
    local app_path="$2"
    local log_inc="$3"
    local appid="$4"

    local st=""
    if [ -n "$log_inc" ]; then
        st=$(printf '%s\n' "$log_inc" | PYTHONPATH="$_INTERNET_HANDLERS_DIR/python${PYTHONPATH:+:$PYTHONPATH}" python3 -c '
import sys
from vendor_feeds import omaha_last_status
log = sys.stdin.read()
appid = sys.argv[1]
res = omaha_last_status(log, appid)
print(res if res else "")
' "$appid" 2>/dev/null || true)
    fi

    if [ "$st" = "noupdate" ]; then
        if [ "$appid" = "com.google.chrome" ]; then
            local pub_ver=""
            pub_ver="$(omaha_chrome_version_history_public)"
            local inst_ver
            inst_ver="$(app_version "$app_path")"
            if [ -n "$pub_ver" ] && [ "$(version_cmp "$pub_ver" "$inst_ver")" = "newer" ]; then
                INTERNET_LAST_STATUS="$(printf "$L_INTERNET_STATUS_ROLLOUT_HOLD_FMT" "$inst_ver" "$pub_ver")"
                INTERNET_LAST_VERIFIED=1
                return 0
            fi
        fi
        INTERNET_LAST_STATUS="$L_INTERNET_STATUS_VENDOR_NOUPDATE"
        INTERNET_LAST_VERIFIED=1
        return 0
    elif [ "$st" = "ok" ]; then
        local initial_ver
        initial_ver="$(app_version "$app_path")"
        local cur_ver="$initial_ver"
        local elapsed=0
        while [ "$elapsed" -lt 60 ]; do
            sleep 5
            elapsed=$((elapsed + 5))
            cur_ver="$(app_version "$app_path")"
            if [ "$cur_ver" != "$initial_ver" ] && [ -n "$cur_ver" ]; then
                INTERNET_LAST_STATUS="$(printf "$L_INTERNET_STATUS_UPDATED_FMT" "$cur_ver")"
                INTERNET_LAST_VERIFIED=1
                return 0
            fi
        done
        INTERNET_LAST_STATUS="$L_INTERNET_STATUS_UPDATE_IN_PROGRESS"
        INTERNET_LAST_VERIFIED=0
        return 0
    else
        local user_log="${MAC_UPDATE_GOOGLE_USER_LOG:-$HOME/Library/Application Support/Google/GoogleUpdater/updater.log}"
        local sys_log="${MAC_UPDATE_GOOGLE_SYS_LOG:-/Library/Application Support/Google/GoogleUpdater/updater.log}"
        # Structured history first: it survives log rotation and carries the
        # checked build. $5 names the updater's own log (Comet); default is
        # both GoogleUpdater scopes (Drive lives in the system one).
        if [ -n "${5:-}" ]; then
            omaha_history_proof "$appid" "$app_path" "$5" && return 0
        else
            omaha_history_proof "$appid" "$app_path" "$user_log" "$sys_log" && return 0
        fi
        local max_age="${MAC_UPDATE_OMAHA_MAX_AGE_H:-6}"
        local tcc_pair="" updater_label="GoogleUpdater"
        if [ -n "${5:-}" ]; then
            updater_label="CometUpdater"
            tcc_pair="$(omaha_history_tcc_block "$appid" "$app_path" "$max_age" "$5" || true)"
        else
            tcc_pair="$(omaha_history_tcc_block "$appid" "$app_path" "$max_age" "$user_log" "$sys_log" || true)"
        fi
        if [ -n "$tcc_pair" ] && [ -n "${L_INTERNET_STATUS_BLOCKED_APP_MANAGEMENT_FMT:-}" ]; then
            INTERNET_LAST_STATUS="$(printf "$L_INTERNET_STATUS_BLOCKED_APP_MANAGEMENT_FMT" "${tcc_pair%%|*}" "${tcc_pair#*|}" "$updater_label")"
            INTERNET_LAST_VERIFIED=1
            command -v internet_diag_log >/dev/null 2>&1 && \
                internet_diag_log "Omaha updater $updater_label blocked by macOS App Management (code 74103) for $appid: ${tcc_pair%%|*} -> ${tcc_pair#*|}"
            return 0
        fi
        local recent_result=""
        recent_result=$(PYTHONPATH="$_INTERNET_HANDLERS_DIR/python${PYTHONPATH:+:$PYTHONPATH}" python3 -c '
import sys, os
from vendor_feeds import omaha_recent_status

user_log = sys.argv[1]
sys_log = sys.argv[2]
appid = sys.argv[3]
try:
    max_age = float(sys.argv[4])
except Exception:
    max_age = 6.0
log_inc = sys.argv[5] if len(sys.argv) > 5 else ""

chunks = []
for p in [user_log + ".old", user_log, sys_log + ".old", sys_log]:
    if os.path.isfile(p):
        try:
            with open(p, "r", encoding="utf-8", errors="replace") as f:
                chunks.append(f.read())
        except Exception:
            pass
if log_inc:
    chunks.append(log_inc)

full_text = "\n".join(chunks)
res = omaha_recent_status(full_text, appid, max_age_h=max_age)
if res:
    print(f"{res[0]} {res[1]}")
' "$user_log" "$sys_log" "$appid" "$max_age" "$log_inc" 2>/dev/null || true)

        if [ -n "$recent_result" ]; then
            local r_st="${recent_result%% *}"
            local r_time="${recent_result#* }"
            if [ "$r_st" = "noupdate" ]; then
                INTERNET_LAST_STATUS="$(printf "$L_INTERNET_STATUS_OMAHA_RECENT_FMT" "$r_time")"
                INTERNET_LAST_VERIFIED=1
                return 0
            fi
        fi

        if [ "$appid" = "com.google.chrome" ]; then
            local pub_ver=""
            pub_ver="$(omaha_chrome_version_history_public)"
            if [ -n "$pub_ver" ]; then
                local inst_ver
                inst_ver="$(app_version "$app_path")"
                if [ "$(version_cmp "$pub_ver" "$inst_ver")" = "newer" ]; then
                    INTERNET_LAST_STATUS="$(printf "$L_INTERNET_STATUS_ROLLOUT_HOLD_FMT" "$inst_ver" "$pub_ver")"
                    INTERNET_LAST_VERIFIED=1
                    return 0
                else
                    INTERNET_LAST_STATUS="$(printf "$L_INTERNET_STATUS_CURRENT_FMT" "$inst_ver, Google VersionHistory")"
                    INTERNET_LAST_VERIFIED=1
                    return 0
                fi
            fi
        fi

        # No log evidence: the installed version is still the proof. A caller
        # that knows the version it started from (6th argument) gets it
        # re-read, so an update the updater did install is reported as one.
        local before_ver="${6:-}" after_ver=""
        if [ -n "$before_ver" ]; then
            after_ver="$(app_version "$app_path")"
            if [ -n "$after_ver" ] && [ "$after_ver" != "$before_ver" ]; then
                INTERNET_LAST_STATUS="$(printf "$L_INTERNET_STATUS_UPDATED_FMT" "$after_ver")"
                INTERNET_LAST_VERIFIED=1
                return 0
            fi
        fi
        # The version recorded by the previous run differs from the installed one:
        # the app's own updater installed it in between.
        local prev_ver="" now_ver=""
        prev_ver="$(internet_prev_recorded_version "$app")"
        now_ver="$(app_version "$app_path")"
        if [ -n "$prev_ver" ] && [ -n "$now_ver" ] && [ "$prev_ver" != "$now_ver" ] &&
            [ "$(version_cmp "$now_ver" "$prev_ver")" = "newer" ]; then
            # The first snapshot belongs to this run. If it already contained
            # the new build, the app updated between runs, not during this one.
            local run_start_ver=""
            if [ -n "${MAC_UPDATE_SESSION_DIR:-}" ] && [ -f "$MAC_UPDATE_SESSION_DIR/internet_before.txt" ]; then
                run_start_ver="$(awk -F'|' -v app="$app" '$1 == app {print $2; exit}' "$MAC_UPDATE_SESSION_DIR/internet_before.txt")"
            fi
            if [ "$run_start_ver" = "$now_ver" ]; then
                INTERNET_LAST_STATUS="$(printf "$L_INTERNET_STATUS_UPDATED_BETWEEN_RUNS_FMT" "$prev_ver" "$now_ver")"
                INTERNET_LAST_VERIFIED=0
                return 0
            fi
            INTERNET_LAST_STATUS="$(printf "$L_INTERNET_STATUS_UPDATED_BY_APP_FMT" "$prev_ver" "$now_ver")"
            INTERNET_LAST_VERIFIED=1
            return 0
        fi
        # The updater skipped because it is inside its own check interval: no
        # answer exists and none is coming. Not a warning: say when it checks again.
        case "$appid" in
            com.google.*)
                if [ -n "${GOOGLE_SKIP_MIN:-}" ] && [ -n "$now_ver" ]; then
                    local next_in=$(( ${GOOGLE_SKIP_DELAY:-270} - GOOGLE_SKIP_MIN ))
                    [ "$next_in" -lt 1 ] && next_in=1
                    INTERNET_LAST_STATUS="$(printf "$L_INTERNET_STATUS_UPDATER_INTERVAL_FMT" "$GOOGLE_SKIP_MIN" "$next_in" "$now_ver")"
                    INTERNET_LAST_VERIFIED=1
                    return 0
                fi
                ;;
        esac
        INTERNET_LAST_STATUS="$L_INTERNET_STATUS_UPDATER_TRIGGERED"
        INTERNET_LAST_VERIFIED=0
        return 0
    fi
}

# internet_prev_recorded_version <app>: the version the previous run recorded in
# version_history.tsv (the current run appends its own rows only at the end).
internet_prev_recorded_version() {
    local app="$1" dir f
    dir="${MAC_UPDATE_LOGS_DIR:-}"
    if [ -z "$dir" ]; then
        dir="$(mu_logs_dir 2>/dev/null || true)"
    fi
    [ -n "$dir" ] || dir="${SCRIPT_DIR:-.}/logs"
    f="$dir/version_history.tsv"
    [ -f "$f" ] || return 0
    awk -F'\t' -v a="$app" '$2 == a { v = $3 } END { if (v != "") print v }' "$f" 2>/dev/null
}

internet_handler_chromium_updater() {
    local app="$1"
    local app_path="$2"
    local bin="$3"
    local log="$4"
    local appid="$5"

    INTERNET_LAST_VERIFIED=0
    INTERNET_LAST_LAUNCH_OK=0

    if [ ! -d "$app_path" ]; then
        print_info "$(internet_msg "$L_INTERNET_NOT_INSTALLED" "$app")"
        return 0
    fi

    if [ ! -x "$bin" ]; then
        internet_handler_silent_launch "$app" "$app" "" "$app_path"
        return 0
    fi

    # Check before action: a recent scheduled check for this exact build is
    # proof enough; waking the updater would only add MAC_UPDATE_OMAHA_WAIT.
    if omaha_history_proof "$appid" "$app_path" "$log"; then
        print_ok "${INTERNET_LAST_STATUS#✅ }"
        return 0
    fi

    local init_size=0
    [ -f "$log" ] && init_size=$(wc -c < "$log" 2>/dev/null | tr -d ' ' || echo 0)

    print_step "$(internet_msg "$L_INTERNET_LAUNCHING_HIDDEN" "$app")"
    if ! run_with_timeout 120 "$bin" --wake-all >/dev/null 2>&1; then
        print_warn "$(internet_status_body "$L_INTERNET_STATUS_LAUNCH_FAILED")"
        INTERNET_LAST_STATUS="$L_INTERNET_STATUS_LAUNCH_FAILED"
        INTERNET_LAST_LAUNCH_OK=0
        return 0
    fi
    INTERNET_LAST_LAUNCH_OK=1

    local wait_limit="${MAC_UPDATE_OMAHA_WAIT:-45}"
    case "$wait_limit" in ''|*[!0-9]*) wait_limit=45 ;; esac
    [ "$wait_limit" -lt 0 ] && wait_limit=0
    [ "$wait_limit" -gt 180 ] && wait_limit=180

    local elapsed=0 wake_ep
    wake_ep="$(date +%s 2>/dev/null || echo 0)"
    local inc=""
    while [ "$elapsed" -lt "$wait_limit" ]; do
        sleep 3
        elapsed=$((elapsed + 3))
        inc=$(omaha_read_increment "$log" "$init_size")
        if echo "$inc" | grep -E -q '"updatecheck"\s*:\s*\{"status"' 2>/dev/null; then
            break
        fi
        if omaha_history_has_event_since "$appid" "$wake_ep" "$log"; then
            break
        fi
    done
    inc=$(omaha_read_increment "$log" "$init_size")

    if [ -n "${MAC_UPDATE_SESSION_DIR:-}" ] && [ -d "$MAC_UPDATE_SESSION_DIR" ]; then
        printf '%s\n' "$inc" >> "$MAC_UPDATE_SESSION_DIR/chromium_updater_log.txt"
    fi

    evaluate_omaha_status "$app" "$app_path" "$inc" "$appid" "$log"
}



