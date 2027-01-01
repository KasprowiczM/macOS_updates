#!/usr/bin/env bash
# shellcheck disable=SC2329  # Helpers are invoked by the sourced dispatch module and traps.
# ============================================================
# SCRIPT 5: Update internet-downloaded applications
# ============================================================
# Data: 2026-03-18 (zaktualizowano)
set -o pipefail
# Homebrew can remove /opt/homebrew/bin/python3 (or any other symlink) while
# this process is running. Without checkhash, bash keeps calling the stale
# hashed path ("No such file or directory") instead of re-searching PATH.
shopt -s checkhash

# Kompatybilność: bash 3.2+ (macOS domyślny shell, Apple Silicon arm64)
#
# Aplikacje objęte skryptem:
#   PRZEGLĄDARKI:     Google Chrome, Firefox Dev Edition, Brave
#   AI:               ChatGPT, Claude, Gemini, Comet, Perplexity Desktop,
#                     Antigravity, Antigravity IDE, LM Studio, Codex, OpenCode Desktop
#   VPN/BEZP.:        ProtonVPN, KeePassXC
#   POCZTA/KOMUN.:    Proton Mail, Zoom
#   CHMURA:           Google Drive, MEGAsync, Proton Drive
#   MICROSOFT 365:    Word, Excel, PowerPoint, Outlook, OneNote (via msupdate)
#   TEAMS:            built-in updater + observed MAU fallback (TEAMS21)
#   DEV TOOLS:        VS Code, CodeEdit, Docker Desktop, Warp, Cursor, iTerm
#   PRODUKTYWNOŚĆ:    AppCleaner, Obsidian
#   MULTIMEDIA:       Spotify
#   KRYPTO:           Ledger Live/Wallet, Trezor Suite
#   SIEĆ/IT:          Remote Desktop Manager
#
#   * = tylko powiadomienie/informacja, wymagana ręczna aktualizacja
#
# Metody aktualizacji:
#   - GitHub API + pobieranie DMG: Firefox Dev Edition, KeePassXC,
#     CodeEdit, Trezor Suite (arm64)
#   - Google Keystone agent: Google Chrome, Google Drive
#   - Microsoft AutoUpdate (msupdate CLI): cały pakiet Microsoft 365
#   - Docker Desktop CLI: docker desktop update (v4.37+)
#   - Wbudowany auto-updater (silent_launch_app → open -gjF): większość pozostałych
#     Apps są uruchamiane w tle ukryte; Sparkle/Squirrel/Omaha/Electron i tak
#     wykonują sprawdzenie aktualizacji przy starcie, bez aktywacji okna.
# ============================================================

# Kolory
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
MAGENTA='\033[0;35m'
BOLD='\033[1m'
NC='\033[0m'

# Katalog z skryptami
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"

# ── Shared libraries ─────────────────────────────────────────
. "$SCRIPT_DIR/lib/internet_apps.sh"
. "$SCRIPT_DIR/lib/brew.sh"
. "$SCRIPT_DIR/lib/internet_registry.sh"
. "$SCRIPT_DIR/lib/internet_handlers.sh"
. "$SCRIPT_DIR/lib/github_release.sh"
. "$SCRIPT_DIR/lib/internet_i18n.sh"
. "$SCRIPT_DIR/lib/version.sh"
. "$SCRIPT_DIR/lib/platform.sh"
. "$SCRIPT_DIR/lib/internet_status.sh"
. "$SCRIPT_DIR/lib/events.sh"
. "$SCRIPT_DIR/lib/overrides.sh"

mac_update_require_supported_platform || exit 1
. "$SCRIPT_DIR/lib/ui.sh"

# ── i18n: load language strings ──────────────────────────────
. "$SCRIPT_DIR/i18n/loader.sh"

print_header() { ui_print_header "$1"; }



# ── Severity contract with update_all.sh (see its comment block) ──
#   0  = clean
#   10 = soft/degraded — nothing is known to be broken, something could not be
#        verified (offline, vendor updater unreachable, launch refused). MUST
#        NOT defer the final macOS system update.
#   1  = hard failure — a download/install actually broke and may have left an
#        application bundle mid-replacement.
INTERNET_SOFT_EXIT=10
INTERNET_EXIT=0
INTERNET_HARD_FAIL=0
INTERNET_SOFT_FAIL=0
# Warning-only causes (do not mean an update is pending): a toolkit-launched
# app that did not quit, and manufacturer feeds older than the installed app.
INTERNET_QUIT_TIMEOUT=0
INTERNET_FEED_STALE=0
INTERNET_VERIFIED_LAUNCHES=""
INTERNET_TEMP_ROOT="${MAC_UPDATE_SESSION_DIR:-}"
INTERNET_TEMP_OWNED=0
if [ -z "$INTERNET_TEMP_ROOT" ]; then
    INTERNET_TEMP_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/mac_update_internet.XXXXXX")"
    INTERNET_TEMP_OWNED=1
fi
chmod 700 "$INTERNET_TEMP_ROOT" 2>/dev/null || true
INTERNET_MOUNT_TRACK_FILE="$(mktemp "$INTERNET_TEMP_ROOT/mounted_dmgs.XXXXXX")" || {
    print_error "Cannot create DMG mount tracking file in $INTERNET_TEMP_ROOT"
    if [ "$INTERNET_TEMP_OWNED" -eq 1 ]; then
        rm -rf "$INTERNET_TEMP_ROOT" 2>/dev/null || true
    fi
    exit 1
}

# Startup sweep for orphaned staging/backup directories in /Applications (REPORT ONLY)
for orphaned in /Applications/.macupd_staging.* /Applications/.macupd_backup.*; do
    if [ -d "$orphaned" ]; then
        print_warn "Orphaned staging or backup directory detected from previous run: $orphaned"
    fi
done

cleanup_internet_temp() {
    local mount_cleanup_failed=0
    [ -n "${MAU_PREFETCH_PID:-}" ] && kill "$MAU_PREFETCH_PID" 2>/dev/null
    if [ -f "${INTERNET_MOUNT_TRACK_FILE:-}" ]; then
        while IFS= read -r mount_point; do
            [ -n "$mount_point" ] || continue
            case "$mount_point" in
                "$INTERNET_TEMP_ROOT"/dmg_mount.*)
                    if hdiutil detach "$mount_point" -quiet >/dev/null 2>&1 \
                        || ! mount | grep -Fq " on $mount_point ("; then
                        rm -rf "$mount_point" 2>/dev/null || true
                    else
                        mount_cleanup_failed=1
                        internet_diag_log "WARN: mount still active after cleanup: $mount_point"
                    fi
                    ;;
            esac
        done < "$INTERNET_MOUNT_TRACK_FILE"
        if [ "$mount_cleanup_failed" -eq 0 ]; then
            rm -f "$INTERNET_MOUNT_TRACK_FILE" 2>/dev/null || true
        fi
    fi
    if [ "$INTERNET_TEMP_OWNED" -eq 1 ] && [ "$mount_cleanup_failed" -eq 0 ]; then
        case "$INTERNET_TEMP_ROOT" in
            "${TMPDIR:-/tmp}"/mac_update_internet.*|/tmp/mac_update_internet.*)
                rm -rf "$INTERNET_TEMP_ROOT" 2>/dev/null || true
                ;;
        esac
    fi
}
trap cleanup_internet_temp EXIT

# macOS mktemp does not randomise a suffixed template, so: random directory, fixed file name inside.
make_temp_dmg() {
    local d
    d="$(mktemp -d "$INTERNET_TEMP_ROOT/$1.XXXXXX")" || return 1
    printf '%s/%s.dmg\n' "$d" "$1"
}

verify_dmg() {
    local dmg_path="$1"
    hdiutil verify "$dmg_path" -quiet >/dev/null 2>&1
}

# Mount a verified DMG read-only at a unique path controlled by this session.
# Handlers can capture the printed path and pass it to detach_verified_dmg.
mount_verified_dmg() {
    local dmg_path="$1"
    local mount_point

    if ! verify_dmg "$dmg_path"; then
        internet_diag_log "ERROR: hdiutil verify failed for $dmg_path"
        return 1
    fi
    mount_point="$(mktemp -d "$INTERNET_TEMP_ROOT/dmg_mount.XXXXXX")" || return 1
    if ! hdiutil attach "$dmg_path" -nobrowse -readonly -mountpoint "$mount_point" -quiet >/dev/null 2>&1; then
        internet_diag_log "ERROR: hdiutil attach failed for $dmg_path at $mount_point"
        rm -rf "$mount_point" 2>/dev/null || true
        return 1
    fi
    if ! printf '%s\n' "$mount_point" >> "$INTERNET_MOUNT_TRACK_FILE"; then
        hdiutil detach "$mount_point" -quiet >/dev/null 2>&1 || true
        rm -rf "$mount_point" 2>/dev/null || true
        return 1
    fi
    printf '%s\n' "$mount_point"
}

detach_verified_dmg() {
    local mount_point="$1"
    [ -n "$mount_point" ] || return 1
    case "$mount_point" in
        "$INTERNET_TEMP_ROOT"/dmg_mount.*) ;;
        *)
            internet_diag_log "ERROR: refused to detach unmanaged mount point: $mount_point"
            return 1
            ;;
    esac
    if ! hdiutil detach "$mount_point" -quiet >/dev/null 2>&1; then
        internet_diag_log "WARN: hdiutil detach failed for $mount_point"
        return 1
    fi
    rm -rf "$mount_point" 2>/dev/null || true
    return 0
}

verify_app_signature() {
    local app_path="$1"
    spctl --assess --type execute "$app_path" >/dev/null 2>&1
}

# Structural signature check (sealed resources, nested code) that spctl does not do.
verify_app_codesign() {
    local app_path="$1"
    codesign --verify --deep --strict "$app_path" >/dev/null 2>&1
}

# Vendor DMGs often ship com.apple.FinderInfo on nested bundles; --strict rejects that.
# Reject any symlink escaping the staged bundle before clearing xattrs with -crs
# (never follow symlinks, never invoke xattr from PATH).
clear_staged_finder_detritus() {
    local path="$1"
    if [ ! -x /usr/bin/xattr ]; then
        return 1
    fi
    if [ -L "$path" ] || [ ! -d "$path" ]; then
        command -v internet_diag_log >/dev/null 2>&1 && \
            internet_diag_log "ERROR: refused xattr clear on non-directory or symlink: $path"
        return 1
    fi
    # /usr/bin/python3 can be only the developer-tools shim, and running it opens
    # an install dialog: use it only when the developer directory really has it.
    local python="" developer_dir
    if developer_dir="$(xcode-select -p 2>/dev/null)" && [ -x "$developer_dir/usr/bin/python3" ]; then
        python=/usr/bin/python3
    elif command -v mac_update_tool_usable >/dev/null 2>&1 && mac_update_tool_usable python3; then
        python="$(command -v python3)"
    fi
    if [ -z "$python" ]; then
        command -v internet_diag_log >/dev/null 2>&1 && \
            internet_diag_log "ERROR: no usable python3 for the symlink check before xattr clear in $path"
        return 1
    fi
    if ! "$python" -I -c '
import os, sys

root = os.path.realpath(sys.argv[1])
root_prefix = root + os.sep

def inside(candidate):
    return candidate == root or candidate.startswith(root_prefix)

for dirpath, dirnames, filenames in os.walk(root, followlinks=False):
    for name in dirnames + filenames:
        link_path = os.path.join(dirpath, name)
        if not os.path.islink(link_path):
            continue
        target = os.readlink(link_path)
        # Judge the resolved location: a lexical ".." test misreads links that
        # pass through another symlink inside the bundle.
        if target.startswith("/") and not inside(os.path.realpath(target)):
            sys.stderr.write("escaping symlink: %s -> %s\n" % (link_path, target))
            sys.exit(1)
        try:
            resolved = os.path.realpath(link_path)
        except OSError:
            sys.stderr.write("unresolvable symlink: %s -> %s\n" % (link_path, target))
            sys.exit(1)
        if not inside(resolved):
            sys.stderr.write("escaping symlink: %s -> %s\n" % (link_path, target))
            sys.exit(1)
' "$path"; then
        command -v internet_diag_log >/dev/null 2>&1 && \
            internet_diag_log "ERROR: escaping symlink rejected before xattr clear in $path"
        return 1
    fi
    /usr/bin/xattr -crs "$path"
}

app_bundle_identifier() {
    local app_path="$1"
    local identifier
    identifier="$(codesign -dv --verbose=4 "$app_path" 2>&1 \
        | sed -n 's/^Identifier=//p' | head -1)"
    if [ -z "$identifier" ]; then
        identifier="$(defaults read "$app_path/Contents/Info" CFBundleIdentifier 2>/dev/null || true)"
    fi
    printf '%s\n' "$identifier"
}

app_team_identifier() {
    local app_path="$1"
    codesign -dv --verbose=4 "$app_path" 2>&1 \
        | sed -n 's/^TeamIdentifier=//p' | head -1
}

verify_replacement_identity() {
    local new_app="$1"
    local installed_app="$2"
    local app_label="$3"
    local new_bundle old_bundle new_team old_team

    new_bundle="$(app_bundle_identifier "$new_app")"
    old_bundle="$(app_bundle_identifier "$installed_app")"
    new_team="$(app_team_identifier "$new_app")"
    old_team="$(app_team_identifier "$installed_app")"

    if [ -z "$new_bundle" ] || [ -z "$old_bundle" ] \
        || [ -z "$new_team" ] || [ -z "$old_team" ]; then
        print_warn "Cannot verify bundle/team identity for $app_label; refusing replacement"
        internet_diag_log "ERROR: missing signing identity for $app_label (old bundle=$old_bundle team=$old_team; new bundle=$new_bundle team=$new_team)"
        return 1
    fi
    if [ "$new_bundle" != "$old_bundle" ] || [ "$new_team" != "$old_team" ]; then
        print_warn "Signing identity mismatch for $app_label; refusing replacement"
        internet_diag_log "ERROR: identity mismatch for $app_label (old bundle=$old_bundle team=$old_team; new bundle=$new_bundle team=$new_team)"
        return 1
    fi
    return 0
}

replacement_app_is_idle() {
    local dest="$1" bid state
    [ -e "$dest" ] || return 0
    bid="$(app_bundle_identifier "$dest")"
    case "$bid" in
        ''|*[!A-Za-z0-9._-]*) return 1 ;;
    esac
    state="$(run_with_timeout 10 osascript \
        -e 'on run argv' \
        -e 'return application id (item 1 of argv) is running' \
        -e 'end run' -- "$bid" 2>/dev/null)" || return 1
    [ "$state" = "false" ]
}

copy_verified_app() {
    INTERNET_COPY_DEFERRED=0
    if [ "${MAC_UPDATE_DRY_RUN:-0}" = "1" ]; then
        print_warn "[DRY-RUN] skip copy: $2"
        return 0
    fi
    local app_path="$1"
    local app_label="$2"
    local dest="/Applications/$app_label"
    local staging_root staging backup_root backup rejected
    local had_existing=0

    # Only handlers that own a toolkit launch may request a graceful quit.
    # This common transaction never closes an application from the user's session.
    if ! replacement_app_is_idle "$dest"; then
        INTERNET_COPY_DEFERRED=1
        print_warn "$(internet_msg "$L_INTERNET_COPY_DEFERRED_RUNNING_FMT" "$app_label")"
        return 2
    fi

    if ! verify_app_signature "$app_path"; then
        print_warn "$(internet_msg "$L_INTERNET_GATEKEEPER_REJECTED" "$app_label")"
        return 1
    fi

    # mktemp prevents collisions with concurrent/stale runs. The staging and
    # backup roots live beside the destination so every mv stays on one volume.
    staging_root="$(mktemp -d "/Applications/.macupd_staging.XXXXXX")" || return 1
    backup_root="$(mktemp -d "/Applications/.macupd_backup.XXXXXX")" || {
        rm -rf "$staging_root" 2>/dev/null || true
        return 1
    }
    staging="$staging_root/$app_label"
    backup="$backup_root/$app_label"
    if ! ditto "$app_path" "$staging" 2>/dev/null; then
        rm -rf "$staging_root" "$backup_root" 2>/dev/null || true
        return 1
    fi
    if ! verify_app_signature "$staging"; then
        print_warn "Staged signature check failed for $app_label"
        internet_diag_log "ERROR: staged spctl failed for $staging"
        rm -rf "$staging_root" "$backup_root" 2>/dev/null || true
        return 1
    fi
    if ! codesign --verify --deep "$staging" >/dev/null 2>&1; then
        print_warn "Staged deep code signature verification failed for $app_label"
        internet_diag_log "ERROR: staged codesign --verify --deep failed for $staging"
        rm -rf "$staging_root" "$backup_root" 2>/dev/null || true
        return 1
    fi
    if ! clear_staged_finder_detritus "$staging"; then
        print_warn "Staged extended attribute cleanup failed for $app_label"
        internet_diag_log "ERROR: staged xattr clear failed for $staging"
        rm -rf "$staging_root" "$backup_root" 2>/dev/null || true
        return 1
    fi
    if ! verify_app_codesign "$staging"; then
        print_warn "Staged code signature verification failed for $app_label"
        internet_diag_log "ERROR: staged codesign --verify --deep --strict failed for $staging"
        rm -rf "$staging_root" "$backup_root" 2>/dev/null || true
        return 1
    fi
    if [ -e "$dest" ] || [ -L "$dest" ]; then
        if ! verify_replacement_identity "$staging" "$dest" "$app_label"; then
            rm -rf "$staging_root" "$backup_root" 2>/dev/null || true
            return 1
        fi
        had_existing=1
    fi

    # Recheck immediately before the swap: the user may have opened it while
    # the payload was copied and verified. An ambiguous probe also defers.
    if ! replacement_app_is_idle "$dest"; then
        INTERNET_COPY_DEFERRED=1
        rm -rf "$staging_root" "$backup_root" 2>/dev/null || true
        print_warn "$(internet_msg "$L_INTERNET_COPY_DEFERRED_ACTIVE_FMT" "$app_label")"
        return 2
    fi

    if [ "$had_existing" -eq 1 ] && ! mv "$dest" "$backup" 2>/dev/null; then
        internet_diag_log "ERROR: could not move existing $dest to rollback backup $backup"
        rm -rf "$staging_root" "$backup_root" 2>/dev/null || true
        return 1
    fi
    if ! mv "$staging" "$dest" 2>/dev/null; then
        if [ "$had_existing" -eq 1 ] && ! mv "$backup" "$dest" 2>/dev/null; then
            internet_diag_log "CRITICAL: install failed and rollback is at $backup"
            print_error "CRITICAL: Install failed for $app_label and automatic rollback failed! Retained backup is at $backup. Restore with: mv \"$backup\" \"$dest\""
            rm -rf "$staging_root" 2>/dev/null || true
            return 1
        fi
        rm -rf "$staging_root" "$backup_root" 2>/dev/null || true
        return 1
    fi

    # A post-swap Gatekeeper failure restores the known previous bundle.
    if ! verify_app_signature "$dest"; then
        print_warn "Post-install signature check failed for $app_label"
        internet_diag_log "ERROR: post-install spctl failed for $dest; rolling back"
        rejected="$staging_root/$app_label.rejected"
        if ! mv "$dest" "$rejected" 2>/dev/null; then
            internet_diag_log "WARN: could not preserve rejected app; removing it before rollback"
            if ! rm -rf "$dest" 2>/dev/null; then
                internet_diag_log "CRITICAL: could not remove rejected app; rollback remains at $backup"
                print_error "CRITICAL: Could not remove rejected app $dest; retained backup is at $backup. Restore with: mv \"$backup\" \"$dest\""
                return 1
            fi
        fi
        if [ "$had_existing" -eq 1 ] && ! mv "$backup" "$dest" 2>/dev/null; then
            internet_diag_log "CRITICAL: rejected app is at $rejected; rollback remains at $backup"
            print_error "CRITICAL: Rejected app is at $rejected; automatic rollback failed! Retained backup is at $backup. Restore with: mv \"$backup\" \"$dest\""
            return 1
        fi
        rm -rf "$staging_root" "$backup_root" 2>/dev/null || true
        return 1
    fi

    rm -rf "$staging_root" "$backup_root" 2>/dev/null || true
    return 0
}

. "$SCRIPT_DIR/lib/proc.sh"
. "$SCRIPT_DIR/lib/vendor_feeds.sh"
. "$SCRIPT_DIR/lib/vendor_direct.sh"
. "$SCRIPT_DIR/lib/appstore_ios.sh"

# silent_launch_app — trigger a Mac app's built-in auto-updater without
# bringing windows to the foreground.
#   -g : background launch (does not activate; no Dock bounce)
#   -j : launches with the Hidden flag set (no visible windows)
#   -F : opens "fresh" — no window/state restoration from previous session
# Sparkle / Squirrel / Omaha / Electron updaters all run on launch
# regardless of foreground state, so apps still self-update silently.
# Accepts either an app name (-a) or a path; falls back if -F is rejected.
silent_launch_app() {
    local target="$1"
    local explicit_bid="${2:-}"
    if [ -z "$target" ]; then
        return 1
    fi

    local bid="$explicit_bid"
    if [ -z "$bid" ]; then
        local app_path=""
        case "$target" in
            /*)
                app_path="$target"
                ;;
            *)
                if command -v internet_app_path >/dev/null 2>&1; then
                    app_path="$(internet_app_path "$target" 2>/dev/null || true)"
                fi
                ;;
        esac
        if [ -n "$app_path" ] && command -v internet_app_bundle_id >/dev/null 2>&1; then
            bid="$(internet_app_bundle_id "$app_path" 2>/dev/null || true)"
        fi
    fi

    local was_running=1
    if [ -n "$bid" ] && command -v internet_app_running_state >/dev/null 2>&1; then
        if [ "$(internet_app_running_state "$bid")" = "false" ]; then
            was_running=0
        fi
    fi

    local open_rc=0
    # A new launch request invalidates earlier verification for this bundle.
    if [ -n "$bid" ]; then
        local previous_proofs="${INTERNET_VERIFIED_LAUNCHES:-}"
        INTERNET_VERIFIED_LAUNCHES="${previous_proofs//"|$bid|"/}"
    fi
    # Path vs name detection: a leading "/" means full path
    case "$target" in
        /*)
            open -gjF "$target" 2>/dev/null \
                || open -gj "$target" 2>/dev/null \
                || open "$target" 2>/dev/null \
                || open_rc=1
            ;;
        *)
            open -gjF -a "$target" 2>/dev/null \
                || open -gj -a "$target" 2>/dev/null \
                || open -a "$target" 2>/dev/null \
                || open_rc=1
            ;;
    esac

    if [ "$open_rc" -ne 0 ]; then
        return 1
    fi

    if [ "$was_running" -eq 0 ] && [ -n "$bid" ] && [ -n "${MAC_UPDATE_SESSION_DIR:-}" ]; then
        local track_file="$MAC_UPDATE_SESSION_DIR/toolkit_launched.txt"
        mkdir -p "$MAC_UPDATE_SESSION_DIR" 2>/dev/null || true
        if [ ! -f "$track_file" ] || ! grep -Fqx "$bid" "$track_file" 2>/dev/null; then
            printf '%s\n' "$bid" >> "$track_file"
        fi
        # Launch time, so a quit never lands while the app is still starting
        # (internet_wait_launch_min_age, MAC_UPDATE_QUIT_MIN_AGE).
        printf '%s|%s\n' "$bid" "$(date +%s 2>/dev/null)" >> "$MAC_UPDATE_SESSION_DIR/toolkit_launched_at.txt"
    fi

    return 0
}

quit_toolkit_launched_apps() {
    if [ -n "${MAC_UPDATE_SESSION_DIR:-}" ] && [ -f "$MAC_UPDATE_SESSION_DIR/toolkit_launched.txt" ]; then
        local _t_bid
        while IFS= read -r _t_bid || [ -n "$_t_bid" ]; do
            case "$_t_bid" in '#'*|'') continue ;; esac
            _t_bid="$(echo "$_t_bid" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')"
            [ -n "$_t_bid" ] || continue
            if ! internet_app_quit_gracefully "$_t_bid"; then
                print_warn "$(printf "$L_INTERNET_APP_STILL_RUNNING_FMT" "$_t_bid" "$(internet_quit_wait_seconds)")"
                INTERNET_QUIT_TIMEOUT=1
            fi
        done < "$MAC_UPDATE_SESSION_DIR/toolkit_launched.txt"
    fi
}

capture_app_path() {
    internet_app_path "$1"
}

firefox_dev_version() {
    internet_firefox_snapshot_version
}

capture_internet_app_versions() {
    internet_capture_versions "$1"
}

# ── Snapshot PRZED aktualizacją ───────────────────────────────
if [ -n "$MAC_UPDATE_SESSION_DIR" ]; then
    : > "$MAC_UPDATE_SESSION_DIR/internet_diag.txt"
    internet_diag_section "Internet apps update start"
    print_info "$L_INTERNET_SNAPSHOT_BEFORE"
    capture_internet_app_versions "$MAC_UPDATE_SESSION_DIR/internet_before.txt"
fi

# ============================================================
print_header "$L_SCRIPT_TITLE_INTERNET"
if [ "${MAC_UPDATE_DRY_RUN:-0}" = "1" ]; then
    print_warn "$L_INTERNET_DRY_RUN"
fi
print_info "$L_INTERNET_CHECKING_APPS"
# internet_preview — a dry run checks every installed registry app with the
# same vendor-truth readers a real run uses (installed version, vendor feed,
# version comparison, rollout channel, overrides) and reports what would be
# updated. It never downloads an app, mounts, copies, launches or quits
# anything, and records no feed state.
internet_preview() {
    local cfg="$SCRIPT_DIR/config/internet_app_methods.txt" app meth var rest path inst ev_id mode
    local vf v_ver v_url v_ck_kind v_ck v_art v_host v_policy cmp total=0
    [ -f "$cfg" ] || return 0
    while IFS='|' read -r app meth var rest; do
        case "$app" in ''|'#'*) continue ;; esac
        path="$(internet_app_path "$app" 2>/dev/null || true)"
        [ -n "$path" ] && [ -d "$path" ] || continue
        total=$((total + 1))
    done < "$cfg"
    mu_group_total internet "$total"
    while IFS='|' read -r app meth var rest; do
        case "$app" in ''|'#'*) continue ;; esac
        path="$(internet_app_path "$app" 2>/dev/null || true)"
        [ -n "$path" ] && [ -d "$path" ] || continue
        meth="$(printf '%s' "$meth" | tr -d '[:space:]')"
        ev_id="$(internet_event_id "$app")"
        inst="$(internet_app_snapshot_version "$path" 2>/dev/null)"
        [ "$inst" = "?" ] && inst=""
        mu_item_start internet "$ev_id" "$app" "$inst" "" "$meth"
        mode="$(internet_override_mode "$app")"
        case "$mode" in
            skip) mu_item_end internet "$ev_id" skipped "$inst" "" "user override: skip" "" "$app"; continue ;;
            manual) mu_item_end internet "$ev_id" needs_you "$inst" "" "update available check is manual (user override)" manual_mode "$app"; continue ;;
        esac
        case "$meth" in
            brew_cask) mu_item_end internet "$ev_id" skipped "$inst" "" "updated in the Homebrew group" "" "$app"; continue ;;
            appstore_gui) mu_item_end internet "$ev_id" skipped "$inst" "" "updated in the App Store group" "" "$app"; continue ;;
        esac
        vf=""
        if vendor_feed_row "$app" >/dev/null 2>&1; then
            vf="$(vendor_feed_lookup "$app" 2>/dev/null || true)"
            if [ -z "$vf" ]; then
                print_info "[DRY-RUN] $app ${inst:-?}: vendor feed could not be read"
                mu_item_end internet "$ev_id" current "$inst" "" "vendor feed could not be read in the preview" preview_unchecked "$app"
                continue
            fi
            IFS='|' read -r v_ver v_url v_ck_kind v_ck v_art v_host v_policy <<EOF_INTERNET_PREVIEW_VF
$vf
EOF_INTERNET_PREVIEW_VF
            cmp="unknown"
            [ -n "$inst" ] && [ -n "$v_ver" ] && cmp="$(version_cmp "$inst" "$v_ver" 2>/dev/null || echo unknown)"
            case "$cmp" in
                older)
                    if [ "${v_policy:-eligible}" = "rollout_hold" ]; then
                        mu_item_end internet "$ev_id" current "$inst" "$v_ver" "vendor rollout not yet offered to this Mac" "" "$app"
                    else
                        print_info "[DRY-RUN] Would update: $app $inst -> $v_ver"
                        mu_item_end internet "$ev_id" available "$inst" "$v_ver" "would update" "" "$app"
                    fi
                    ;;
                equal|newer) mu_item_end internet "$ev_id" current "$inst" "$v_ver" "" "" "$app" ;;
                *) mu_item_end internet "$ev_id" current "$inst" "$v_ver" "versions could not be compared in the preview" preview_unchecked "$app" ;;
            esac
            continue
        fi
        # No vendor feed: the app's own updater (Sparkle, Keystone, MAU, ...)
        # is the only source, and it is consulted only during a real run.
        mu_item_end internet "$ev_id" current "$inst" "" "not checked by the preview: its own updater checks it during a real run" preview_unchecked "$app"
    done < "$cfg"
}

if [ "${MAC_UPDATE_DRY_RUN:-0}" = "1" ]; then
    internet_diag_section "DRY-RUN"
    internet_diag_log "Dry-run: vendor feeds checked, no downloads, mounts, copies or launches"
    internet_preview
    print_header "$L_INTERNET_SCRIPT_DONE"
    exit 0
fi
echo ""

# ── Inicjalizacja statusów (bash 3.2 — bez tablic asocjacyjnych) ──
STATUS_CHROME="$L_INTERNET_STATUS_SKIPPED"
STATUS_FIREFOX="$L_INTERNET_STATUS_SKIPPED"
STATUS_BRAVE="$L_INTERNET_STATUS_SKIPPED"
STATUS_CHATGPT="$L_INTERNET_STATUS_SKIPPED"
STATUS_CLAUDE_APP="$L_INTERNET_STATUS_SKIPPED"
STATUS_GEMINI="$L_INTERNET_STATUS_SKIPPED"
STATUS_COMET="$L_INTERNET_STATUS_SKIPPED"
STATUS_PERPLEXITY="$L_INTERNET_STATUS_SKIPPED"
STATUS_ANTIGRAVITY="$L_INTERNET_STATUS_SKIPPED"
STATUS_ANTIGRAVITY_IDE="$L_INTERNET_STATUS_SKIPPED"
STATUS_LMSTUDIO="$L_INTERNET_STATUS_SKIPPED"
STATUS_PROTONVPN="$L_INTERNET_STATUS_SKIPPED"
STATUS_KEEPASSXC="$L_INTERNET_STATUS_SKIPPED"
STATUS_PROTONMAIL="$L_INTERNET_STATUS_SKIPPED"
STATUS_PROTONDRIVE="$L_INTERNET_STATUS_SKIPPED"
STATUS_ZOOM="$L_INTERNET_STATUS_SKIPPED"
STATUS_GOOGLEDRIVE="$L_INTERNET_STATUS_SKIPPED"
STATUS_MEGASYNC="$L_INTERNET_STATUS_MANAGED_BREW"
STATUS_MICROSOFT="$L_INTERNET_STATUS_SKIPPED"
STATUS_TEAMS="$L_INTERNET_STATUS_SKIPPED"
STATUS_VSCODE="$L_INTERNET_STATUS_SKIPPED"
STATUS_CODEEDIT="$L_INTERNET_STATUS_SKIPPED"
STATUS_DOCKER="$L_INTERNET_STATUS_SKIPPED"
STATUS_WARP="$L_INTERNET_STATUS_SKIPPED"
STATUS_CURSOR="$L_INTERNET_STATUS_SKIPPED"
STATUS_APPCLEANER="$L_INTERNET_STATUS_SKIPPED"
STATUS_OBSIDIAN="$L_INTERNET_STATUS_SKIPPED"
STATUS_SPOTIFY="$L_INTERNET_STATUS_MANAGED_BREW"
STATUS_CAPCUT="$L_INTERNET_STATUS_MANAGED_BREW"
STATUS_LEDGER="$L_INTERNET_STATUS_SKIPPED"
STATUS_TREZOR="$L_INTERNET_STATUS_SKIPPED"
STATUS_IPMIVIEW="$L_INTERNET_STATUS_SKIPPED"
STATUS_RDMANAGER="$L_INTERNET_STATUS_SKIPPED"
STATUS_OPENCODE="$L_INTERNET_STATUS_SKIPPED"
STATUS_OPENDESIGN="$L_INTERNET_STATUS_SKIPPED"
STATUS_HYPERFRAMES="$L_INTERNET_STATUS_SKIPPED"
STATUS_SUPERSET="$L_INTERNET_STATUS_SKIPPED"
STATUS_DEEPSEEK="$L_INTERNET_STATUS_SKIPPED"
STATUS_GROKBOT="$L_INTERNET_STATUS_SKIPPED"
STATUS_INKSCAPE="$L_INTERNET_STATUS_MANAGED_BREW"
STATUS_ITERM="$L_INTERNET_STATUS_SKIPPED"
STATUS_UNIFI="$L_INTERNET_STATUS_MANAGED_APPSTORE"
STATUS_WIFIMAN="$L_INTERNET_STATUS_MANAGED_APPSTORE"
STATUS_PICSART="$L_INTERNET_STATUS_MANAGED_APPSTORE"

# ============================================================
# App handlers — config/internet_dispatch_order.txt
# ============================================================
. "$SCRIPT_DIR/lib/internet_app_updates.sh"

# Intel-only (x86_64-only) apps and Rosetta: generic registry-driven helpers in lib/internet_apps.sh
internet_rosetta_preflight "$SCRIPT_DIR/config/internet_app_methods.txt"

# ── Item events (reporting only) ─────────────────────────────
# internet_event_report_app <app> <method> <status-var> [final]
# The single place that maps an app's final status text to an item_end result
# and reason. It runs right after the app's handler ends; with "final" it also
# closes apps that were left open. Apps whose status is still provisional (the
# updater was only launched, or an Intel-only app awaiting its Rosetta note)
# report waiting_for_app_updater and end in the final pass. Overridden apps
# were reported by the dispatcher; an id never gets a second item_end.
INTERNET_ENDED_IDS=""
# internet_event_already_ended <id> — true when this run's event stream already
# holds an item_end for the internet item.
internet_event_already_ended() {
    local f="${MAC_UPDATE_EVENT_FILE:-}"
    [ -n "$f" ] && [ -f "$f" ] || return 1
    grep -F '"type":"item_end"' "$f" 2>/dev/null \
        | { if [ -n "${MAC_UPDATE_RUN_ID:-}" ]; then grep -F "\"run_id\":\"$MAC_UPDATE_RUN_ID\""; else cat; fi; } \
        | grep -Fq "\"group\":\"internet\",\"id\":\"$1\","
}
internet_event_report_app() {
    local app="$1" meth="$2" var="$3" final="${4:-}" st="" code ev_id ev_result ev_reason="" path ev_from ev_to ev_hend=""
    [ -n "$var" ] || return 0
    case "$(internet_override_mode "$app")" in skip|manual) return 0 ;; esac
    ev_id="$(internet_event_id "$app")"
    case "$INTERNET_ENDED_IDS" in *"|$ev_id|"*) return 0 ;; esac
    # A source override (brew/appstore) is ended by the dispatcher itself.
    if [ -n "$(internet_override_source "$app")" ] && internet_event_already_ended "$ev_id"; then
        return 0
    fi
    eval "st=\$$var"
    code="$(internet_status_code "$st")"
    if [ "$final" != final ]; then
        path="$(internet_app_path "$app" 2>/dev/null || true)"
        if [ "$code" = unverified ] \
            || { [ -n "$path" ] && type mac_update_app_architecture >/dev/null 2>&1 \
                 && [ "$(mac_update_app_architecture "$path" 2>/dev/null)" = "x86_64-only" ]; }; then
            mu_item_progress internet "$ev_id" waiting_for_app_updater
            # The handler returned now; the item is closed only in the final
            # pass, after the settle wait. Remember when, so its duration
            # excludes the end-of-step settle/snapshot tail.
            eval "_INET_HEND_${ev_id//[^A-Za-z0-9]/_}=\"\$(date -u +%Y-%m-%dT%H:%M:%S.000Z)\""
            return 0
        fi
    fi
    case "$code" in
        updated) ev_result=updated ;;
        current_verified|current_vendor|current_cask_only|current_cached|current_feed_regressed) ev_result=current ;;
        rollout_hold) ev_result=skipped; ev_reason=vendor_rollout ;;
        managed_brew|managed_appstore|skipped) ev_result=skipped ;;
        unverified)
            ev_result=needs_you; ev_reason=vendor_updater_opened
            # A background updater (Keystone, GoogleUpdater) was woken without
            # any window: there is nothing for the user to click.
            [ "$st" = "$L_INTERNET_STATUS_UPDATER_TRIGGERED" ] && ev_reason=updater_unconfirmed
            # Teams is updated by its own updater, never by msupdate.
            [ "$app" = "Microsoft Teams" ] && ev_reason=teams_via_own_updater
            ;;
        needs_restart) ev_result=needs_you; ev_reason=app_running ;;
        behind)
            ev_result=needs_you
            # The status text ("Behind: x < y (vendor)") is the detail; the
            # reason says the vendor offers a newer build the app did not take.
            ev_reason=vendor_update_pending
            case "$st" in "${L_INTERNET_STATUS_OPEN_TO_UPDATE_FMT%%\%s*}"*) ev_reason=vendor_updater_opened ;; esac
            # macOS Login Items blocks the app: opening it is no use until it is allowed.
            case "$st" in "${L_INTERNET_STATUS_BLOCKED_LOGIN_ITEMS_FMT%%\%s*}"*) ev_reason=blocked_by_login_items ;; esac
            # macOS App Management TCC blocks the vendor updater (e.g. GoogleUpdater 74103).
            case "$st" in "${L_INTERNET_STATUS_BLOCKED_APP_MANAGEMENT_FMT%%\%s*}"*) ev_reason=blocked_by_app_management ;; esac
            ;;
        feed_unreachable) ev_result=needs_you; ev_reason=feed_unreachable ;;
        # Own reason code (was folded into feed_unreachable). lib/events.sh drops codes it does not list.
        feed_stale) ev_result=needs_you; ev_reason=feed_stale ;;
        source_unmanaged) ev_result=needs_you; ev_reason=no_method ;;
        manual) ev_result=needs_you; ev_reason=manual_mode ;;
        error_hard)
            ev_result=failed
            case "$st" in "$L_INTERNET_STATUS_MOUNT_ERROR"|"$L_INTERNET_STATUS_EXTRACT_ERROR") ev_reason=download_failed ;; esac
            ;;
        error_soft|source_unavailable)
            ev_result=failed
            case "$st" in
                "$L_INTERNET_STATUS_DOWNLOAD_ERROR"|"$L_INTERNET_STATUS_OFFLINE"|"$L_INTERNET_STATUS_NO_URL") ev_reason=download_failed ;;
                "$L_INTERNET_STATUS_MAU_OPENED"|"$L_INTERNET_STATUS_CHECK_MAU") ev_result=needs_you; ev_reason=vendor_updater_opened ;;
                "$L_INTERNET_STATUS_UNKNOWN_VERSION") ev_reason=unknown ;;
                "${L_INTERNET_STATUS_GITHUB_RATELIMIT_FMT%%\%s*}"*) ev_reason=feed_unreachable ;;
            esac
            ;;
        *) ev_result=needs_you ;;
    esac
    # Report the final state of each Office product. A confirmed offer takes
    # precedence when an app advanced but still has a newer build available.
    if [ "$var" = STATUS_MICROSOFT ] && [ "${MAU_LISTED:-0}" = 1 ] &&
       { [ "$code" = updated ] || [ "$code" = unverified ] || [ "$code" = current_verified ] || [ "$st" = "$L_INTERNET_STATUS_CHECK_MAU" ]; }; then
        local mau_id="" mau_after=""
        case "$app" in
            "Microsoft Word") mau_id=MSWD2019 ;; "Microsoft Excel") mau_id=XCEL2019 ;;
            "Microsoft PowerPoint") mau_id=PPT32019 ;; "Microsoft Outlook") mau_id=OPIM2019 ;;
            "Microsoft OneNote") mau_id=ONMC2019 ;;
        esac
        if [ -n "$mau_id" ]; then
            case " ${MAU_FINAL_IDS:-} " in
                *" $mau_id "*)
                    ev_result=needs_you
                    if [ "${MAU_QUEUE_VERIFIED:-0}" = 1 ]; then
                        ev_reason=vendor_update_pending
                    else
                        ev_reason=updater_unconfirmed; st="$L_INTERNET_MAU_UNVERIFIED"
                    fi ;;
                *)
                    mau_after="$(internet_event_installed_version "$app")"
                    if [ -n "$mau_after" ] && mau_bundle_advanced "$mau_id" &&
                       { [ "${MAU_QUEUE_VERIFIED:-0}" = 1 ] || mau_offer_installed "$MAU_LIST" "$mau_id"; }; then
                        ev_result=updated; ev_reason=""
                        st="$(printf "$L_INTERNET_STATUS_UPDATED_FMT" "$mau_after")"
                    elif [ "$st" = "$L_INTERNET_MAU_UNVERIFIED" ]; then
                        case " ${MAU_INITIAL_IDS:-} " in
                            *" $mau_id "*) ev_result=needs_you; ev_reason=updater_unconfirmed ;;
                            *)
                                if [ -n "$mau_after" ]; then
                                    ev_result=current; ev_reason=""; st="$L_INTERNET_STATUS_CURRENT"
                                fi ;;
                        esac
                    elif [ "${MAU_QUEUE_VERIFIED:-0}" = 1 ] && [ -n "$mau_after" ]; then
                        case " ${MAU_INITIAL_IDS:-} " in
                            *" $mau_id "*)
                                ev_result=needs_you; ev_reason=updater_unconfirmed
                                st="$L_INTERNET_STATUS_UPDATER_TRIGGERED" ;;
                            *) ev_result=current; ev_reason=""; st="$L_INTERNET_STATUS_CURRENT" ;;
                        esac
                    fi ;;
            esac
        fi
    fi
    case "${INTERNET_STARTED_IDS:-}" in
        *"|$ev_id|"*) ;;
        *) ev_from="$(internet_event_recalled_version "$ev_id")"
           if [ -z "$ev_from" ]; then
               ev_from="$(internet_event_installed_version "$app")"
               internet_event_remember_version "$ev_id" "$ev_from"
           fi
           mu_item_start internet "$ev_id" "$app" "$ev_from" "" "$(echo "$meth" | tr -d '[:space:]')"
           INTERNET_STARTED_IDS="${INTERNET_STARTED_IDS:-}|$ev_id|" ;;
    esac
    # from = what was installed before the handler ran; to = what is installed
    # now (reached: updated, or already current). Not reached, no "to".
    ev_from="$(internet_event_recalled_version "$ev_id")"
    ev_to=""
    case "$ev_result" in
        updated|current) ev_to="$(internet_event_installed_version "$app")" ;;
    esac
    ev_hend=""
    eval "ev_hend=\"\${_INET_HEND_${ev_id//[^A-Za-z0-9]/_}:-}\""
    mu_item_end internet "$ev_id" "$ev_result" "$ev_from" "$ev_to" "$st" "$ev_reason" "$app" "$ev_hend"
    INTERNET_ENDED_IDS="${INTERNET_ENDED_IDS}|$ev_id|"
}

# internet_event_handler_apps_do <handler> <command> — runs
# "<command> <app> <method> <status-var>" for each installed app the handler serves.
internet_event_handler_apps_do() {
    local wanted app meth var rest
    wanted="$(internet_dispatch_status_var "$1")" || return 0
    while IFS='|' read -r -u 9 app meth var rest; do
        case "$app" in '#'*|'') continue ;; esac
        var="$(echo "$var" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')"
        [ "$var" = "$wanted" ] || continue
        internet_app_present "$app" || continue
        "$2" "$app" "$meth" "$var" </dev/null
    done 9< "$SCRIPT_DIR/config/internet_app_methods.txt"
    return 0
}

internet_event_progress_checking() {
    case "$(internet_override_mode "$1")" in skip|manual) return 0 ;; esac
    mu_item_progress internet "$(internet_event_id "$1")" checking
}

# Wrap every dispatched handler: "checking" before it runs, the app's item_end
# (or waiting_for_app_updater) right after it, so events follow the run
# instead of arriving in one burst at the end. The handler itself is unchanged.
internet_event_wrap_handlers() {
    local cfg line fn
    cfg="$(_internet_dispatch_config_path)"
    [ -f "$cfg" ] || return 0
    while IFS= read -r line || [ -n "$line" ]; do
        line="${line%%#*}"
        line="${line#"${line%%[![:space:]]*}"}"
        line="${line%"${line##*[![:space:]]}"}"
        fn="$line"
        [ -n "$fn" ] || continue
        type "$fn" >/dev/null 2>&1 || continue
        type "_mu_orig_$fn" >/dev/null 2>&1 && continue
        internet_dispatch_status_var "$fn" >/dev/null 2>&1 || continue
        eval "_mu_orig_${fn}() $(declare -f "$fn" | sed '1d')"
        eval "${fn}() {
            internet_event_handler_apps_do ${fn} internet_event_progress_checking
            _mu_orig_${fn} \"\$@\"
            local _mu_rc=\$?
            internet_event_handler_apps_do ${fn} internet_event_report_app
            return \$_mu_rc
        }"
    done < "$cfg"
    return 0
}

_inet_total=0
while IFS='|' read -r _t_app _t_rest; do
    case "$_t_app" in '#'*|'') continue ;; esac
    internet_app_present "$_t_app" && _inet_total=$((_inet_total + 1))
done < "$SCRIPT_DIR/config/internet_app_methods.txt"
mu_group_total internet "$_inet_total"
internet_event_wrap_handlers
# Start the slow `msupdate --list` now; iu_microsoft_365 collects it when its turn comes.
type mau_prefetch_list_start >/dev/null 2>&1 && { mau_prefetch_list_start || true; }
internet_dispatch_run_all

# Every x86_64-only app reflects the Rosetta requirement in its final status
internet_rosetta_finalize "$SCRIPT_DIR/config/internet_app_methods.txt"

internet_wait_for_launched_updates() {
    local wait="${MAC_UPDATE_INTERNET_SETTLE_SECONDS:-15}"
    local index status_var path version current_versions last_versions="" stable_count=0
    local started elapsed=0
    local unverified_paths=()
    case "$wait" in ''|*[!0-9]*) wait=15 ;; esac
    [ "$wait" -gt 120 ] && wait=120
    [ "$wait" -gt 0 ] || return 0

    # Legacy silent launches may have no target version. Keep their short
    # adaptive wait, using the normalized config/internet_app_methods.txt rows.
    for index in "${!INTERNET_METHOD_APPS[@]}"; do
        [ "${INTERNET_METHOD_TYPES[$index]}" = silent_launch ] || continue
        status_var="${INTERNET_METHOD_STATUS[$index]}"
        [ "${!status_var}" = "$L_INTERNET_STATUS_LAUNCHED_UNVERIFIED" ] || continue
        unverified_paths+=("$(capture_app_path "${INTERNET_METHOD_APPS[$index]}")")
    done

    if [ "${#unverified_paths[@]}" -gt 0 ]; then
        started=$SECONDS
        while [ "$elapsed" -lt "$wait" ]; do
            current_versions=""
            for path in "${unverified_paths[@]}"; do
                version=""
                [ -z "$path" ] || version="$(app_version "$path" 2>/dev/null)"
                current_versions="$current_versions $version"
            done
            if [ -n "$last_versions" ] && [ "$current_versions" = "$last_versions" ]; then
                stable_count=$((stable_count + 1))
                [ "$stable_count" -lt 3 ] || break
            else
                stable_count=0
                last_versions="$current_versions"
            fi
            sleep 1
            elapsed=$((elapsed + 1))
        done
        print_info "Settle wait: $((SECONDS - started))s (limit ${wait}s, ${stable_count} stable readings)"
    elif internet_owned_launch_needs_settle "$MAC_UPDATE_SESSION_DIR/toolkit_launched.txt"; then
        # A known-newer native updater without final proof still needs its
        # grace period. A verified target does not delay the existing quit path.
        sleep "$wait"
    fi
}

# ── Snapshot PO aktualizacji ───────────────────────────────
# Reuse the parsed config/internet_app_methods.txt for the whole final phase.
internet_registry_load || true
if [ -n "$MAC_UPDATE_SESSION_DIR" ]; then
    _tail_t0=$(date +%s)
    print_info "$L_INTERNET_SNAPSHOT_AFTER"
    internet_wait_for_launched_updates
    quit_toolkit_launched_apps
    capture_internet_app_versions "$MAC_UPDATE_SESSION_DIR/internet_after.txt"
    print_ok "$(internet_msg "$L_INTERNET_SNAPSHOTS_SAVED" "$MAC_UPDATE_SESSION_DIR")"
    # The settle + quit + snapshot tail belongs to the step, not to the last
    # item; record it as its own entry (unknown keys are ignored by run_summary).
    echo "internet_settle_tail=$(( $(date +%s) - _tail_t0 ))" >> "$MAC_UPDATE_SESSION_DIR/step_durations.txt" 2>/dev/null || true

    # ── Version History Persistence (TSV) ──────────────────────
    HISTORY_FILE="$(internet_version_history_file)"
    _history_dir="$(dirname "$HISTORY_FILE")"
    if [ -f "$MAC_UPDATE_SESSION_DIR/internet_after.txt" ]; then
        ( umask 077; mkdir -p "$_history_dir" )
        [ -f "$HISTORY_FILE" ] || touch "$HISTORY_FILE"
        chmod 600 "$HISTORY_FILE" 2>/dev/null || true

        TS="$(date -u +"%Y-%m-%d %H:%M:%S")"
        while IFS='|' read -r _h_app _h_ver; do
            [ -n "$_h_app" ] || continue
            _h_method="$(internet_registry_method_for "$_h_app")" || _h_method=unknown
            _h_method="$(internet_effective_method "$_h_app" "$_h_method")"
            printf "%s\t%s\t%s\t%s\n" "$TS" "$_h_app" "$_h_ver" "$_h_method"
        done < "$MAC_UPDATE_SESSION_DIR/internet_after.txt" >> "$HISTORY_FILE"
        internet_rotate_version_history
    fi
fi

# ── Stale Days Warning for Unverified Apps ──
STALE_LIMIT="${MAC_UPDATE_STALE_DAYS:-45}"
for _s_index in "${!INTERNET_METHOD_APPS[@]}"; do
    [ "${INTERNET_METHOD_TYPES[$_s_index]}" = silent_launch ] || continue
    _s_var="${INTERNET_METHOD_STATUS[$_s_index]}"
    _s_code="$(internet_status_code "${!_s_var}")"
    case "$_s_code" in
        current_verified|current_vendor|updated|behind|needs_restart|feed_stale|update_available|rollout_hold|current_cached|current_feed_regressed|feed_unreachable)
            continue ;;
    esac
    _s_app="${INTERNET_METHOD_APPS[$_s_index]}"
    internet_app_present "$_s_app" || continue
    _s_days="$(internet_get_app_days_unchanged "$_s_app")"
    if [ "$_s_days" -gt "$STALE_LIMIT" ]; then
        printf -v "$_s_var" '%s' "$(internet_msg "$L_INTERNET_STALE_WARNING_FMT" "$_s_days" "$STALE_LIMIT")"
    fi
done

# ── Validate brew_cask entries exist in Homebrew ──
_cask_query_ok=1
_installed_casks="$(brew_cask_versions 2>/dev/null)" || _cask_query_ok=0
for _v_index in "${!INTERNET_METHOD_APPS[@]}"; do
    [ "${INTERNET_METHOD_TYPES[$_v_index]}" = brew_cask ] || continue
    _v_app="${INTERNET_METHOD_APPS[$_v_index]}"
    _v_var="${INTERNET_METHOD_STATUS[$_v_index]}"
    _v_path="$(internet_app_path "$_v_app")"
    [ -n "$_v_path" ] && [ -d "$_v_path" ] || continue
    if app_store_managed "$_v_path"; then
        printf -v "$_v_var" '%s' "$L_INTERNET_STATUS_MANAGED_APPSTORE"
        continue
    fi
    _v_problem=""
    if [ "$_cask_query_ok" -ne 1 ]; then
        _v_problem="$L_INTERNET_STATUS_SOURCE_UNAVAILABLE"
    else
        _v_cask="$(internet_cask_name_for_app "$_v_app")"
        grep -qi "^${_v_cask}[[:space:]]" <<< "$_installed_casks" \
            || _v_problem="$L_INTERNET_STATUS_SOURCE_UNMANAGED"
    fi
    [ -n "$_v_problem" ] || continue
    # An app the user set to skip or manual is never a missing-source problem.
    case "$(internet_override_mode "$_v_app")" in
        skip)   _v_problem="$L_INTERNET_STATUS_SKIPPED" ;;
        manual) _v_problem="$L_INTERNET_STATUS_MANUAL_UPDATE" ;;
    esac
    printf -v "$_v_var" '%s' "$_v_problem"
done

# ── Cask Oracle for Unverified / Silent Launch Apps ──
# Homebrew casks are a free, read-only oracle used to verify installed
# bundle versions. Never mutates system; only transforms ⏳ into ✅ or ⚠️.
if [ -f "$SCRIPT_DIR/config/cask_oracles.txt" ] && command -v brew >/dev/null 2>&1; then
    _oracle_tokens=()
    _oracle_apps=()
    _oracle_status_vars=()
    while IFS='|' read -r _o_app _o_token || [ -n "$_o_app" ]; do
        case "$_o_app" in '#'*|'') continue ;; esac
        _o_app="${_o_app#"${_o_app%%[![:space:]]*}"}"
        _o_app="${_o_app%"${_o_app##*[![:space:]]}"}"
        _o_token="${_o_token#"${_o_token%%[![:space:]]*}"}"
        _o_token="${_o_token%"${_o_token##*[![:space:]]}"}"
        [ -n "$_o_token" ] || continue

        for _o_index in "${!INTERNET_METHOD_APPS[@]}"; do
            [ "${INTERNET_METHOD_APPS[$_o_index]}" = "$_o_app" ] || continue
            _o_var="${INTERNET_METHOD_STATUS[$_o_index]}"
            case "${!_o_var}" in
                *"⏳"*)
                    # Vendor truth takes precedence over a Homebrew oracle.
                    if ! vendor_feed_row "$_o_app" >/dev/null 2>&1; then
                        _oracle_tokens+=("$_o_token")
                        _oracle_apps+=("$_o_app")
                        _oracle_status_vars+=("$_o_var")
                    fi
                    ;;
            esac
            break
        done
    done < "$SCRIPT_DIR/config/cask_oracles.txt"

    _oracle_data=""
    if [ "${#_oracle_tokens[@]}" -gt 0 ]; then
        _oracle_data="$(brew_cask_latest_versions "${_oracle_tokens[@]}" 2>/dev/null || true)"
    fi

    if [ -n "$_oracle_data" ]; then
        for _o_index in "${!_oracle_tokens[@]}"; do
            _o_token="${_oracle_tokens[$_o_index]}"
            _o_app="${_oracle_apps[$_o_index]}"
            _o_var="${_oracle_status_vars[$_o_index]}"
            case "${!_o_var}" in *"⏳"*) ;; *) continue ;; esac

            _cask_ver="$(echo "$_oracle_data" | awk -F'\t' -v tok="$_o_token" '$1 == tok {print $2; exit}')"
            [ -n "$_cask_ver" ] || continue

            _bundle_ver=""
            if [ -n "${MAC_UPDATE_SESSION_DIR:-}" ] && [ -f "$MAC_UPDATE_SESSION_DIR/internet_after.txt" ]; then
                _bundle_ver="$(awk -F'|' -v app="$_o_app" '$1 == app {print $2; exit}' "$MAC_UPDATE_SESSION_DIR/internet_after.txt")"
            fi
            if [ -z "$_bundle_ver" ]; then
                _app_path="$(capture_app_path "$_o_app")"
                [ -n "$_app_path" ] && _bundle_ver="$(app_version "$_app_path" 2>/dev/null)"
            fi

            case "$_bundle_ver" in
                ''|'unknown'|'nieznana'|'null'|"${L_INTERNET_VERSION_UNKNOWN:-unknown}") continue ;;
            esac

            _cask_rel="$(version_cmp "$_cask_ver" "$_bundle_ver")"

            if [ "$_cask_rel" = "newer" ]; then
                eval "${_o_var}=\"\$(internet_msg \"\$L_INTERNET_STATUS_CASK_BEHIND_FMT\" \"\$_bundle_ver\" \"\$_cask_ver\")\""
                if [ -n "${MAC_UPDATE_SESSION_DIR:-}" ] && [ -d "$MAC_UPDATE_SESSION_DIR" ]; then
                    printf "%s|%s|%s\n" "$_o_app" "$_bundle_ver" "$_cask_ver" >> "$MAC_UPDATE_SESSION_DIR/internet_behind_apps.txt"
                fi
            elif [ "$_cask_rel" = "equal" ]; then
                eval "${_o_var}=\"\$L_INTERNET_STATUS_CASK_CURRENT\""
                if [ -n "${MAC_UPDATE_SESSION_DIR:-}" ] && [ -d "$MAC_UPDATE_SESSION_DIR" ]; then
                    printf "%s|%s\n" "$_o_app" "$_bundle_ver" >> "$MAC_UPDATE_SESSION_DIR/internet_verified_apps.txt"
                fi
            fi
            # older / unknown -> no change of status (remains ⏳)
        done
    fi
fi

# ── End-of-step recheck of vendor-updater apps ──
# An updater triggered or still installing (Google apps, Comet) may have landed
# its version while the step ran: compare the before/after snapshots and report
# the app as updated instead of leaving it unconfirmed.
if [ -n "${MAC_UPDATE_SESSION_DIR:-}" ] && [ -f "$MAC_UPDATE_SESSION_DIR/internet_before.txt" ] && [ -f "$MAC_UPDATE_SESSION_DIR/internet_after.txt" ]; then
    for _rc_index in "${!INTERNET_METHOD_APPS[@]}"; do
        _rc_var="${INTERNET_METHOD_STATUS[$_rc_index]}"
        case "${!_rc_var}" in
            "$L_INTERNET_STATUS_UPDATER_TRIGGERED"|"$L_INTERNET_STATUS_UPDATE_IN_PROGRESS") ;;
            *) continue ;;
        esac
        _rc_app="${INTERNET_METHOD_APPS[$_rc_index]}"
        _rc_b="$(awk -F'|' -v app="$_rc_app" '$1 == app {print $2; exit}' "$MAC_UPDATE_SESSION_DIR/internet_before.txt")"
        _rc_a="$(awk -F'|' -v app="$_rc_app" '$1 == app {print $2; exit}' "$MAC_UPDATE_SESSION_DIR/internet_after.txt")"
        case "$_rc_a" in ''|'unknown'|'nieznana'|'null'|"${L_INTERNET_VERSION_UNKNOWN:-unknown}") continue ;; esac
        if [ -n "$_rc_b" ] && [ "$_rc_a" != "$_rc_b" ] && [ "$(version_cmp "$_rc_a" "$_rc_b")" = "newer" ]; then
            printf -v "$_rc_var" "$L_INTERNET_STATUS_UPDATED_FMT" "$_rc_a"
        fi
    done
fi

# ── Compute and Persist Internet Counts ──
_cnt_verified=0
_cnt_behind=0
_cnt_waiting=0
_waiting_apps=""
_cnt_unverified=0
_soft_fail_from_codes=0

if [ -n "${MAC_UPDATE_SESSION_DIR:-}" ] && [ -d "$MAC_UPDATE_SESSION_DIR" ]; then
    rm -f "$MAC_UPDATE_SESSION_DIR/internet_status_codes.txt" 2>/dev/null || true
fi

for _c_index in "${!INTERNET_METHOD_APPS[@]}"; do
    _c_app="${INTERNET_METHOD_APPS[$_c_index]}"
    internet_app_present "$_c_app" || continue
    _c_meth="${INTERNET_METHOD_TYPES[$_c_index]}"
    _c_var="${INTERNET_METHOD_STATUS[$_c_index]}"
    _v_st="${!_c_var}"
    _code="$(internet_status_code "$_v_st")"
    if [ -n "${MAC_UPDATE_SESSION_DIR:-}" ] && [ -d "$MAC_UPDATE_SESSION_DIR" ]; then
        printf "%s|%s|%s\n" "$_c_app" "$_code" "$_v_st" >> "$MAC_UPDATE_SESSION_DIR/internet_status_codes.txt"
    fi
    # Event channel: apps whose handler already ended were reported per app;
    # this reports the rest (apps without a handler, deferred ones).
    internet_event_report_app "$_c_app" "$_c_meth" "$_c_var" final
    case "$_code" in
        current_verified|current_vendor|updated)
            _cnt_verified=$((_cnt_verified + 1))
            ;;
        behind|needs_restart)
            _cnt_behind=$((_cnt_behind + 1))
            ;;
        unverified|feed_unreachable)
            _cnt_unverified=$((_cnt_unverified + 1))
            ;;
        rollout_hold)
            # An update exists but the vendor has not offered it to this Mac yet: the app is
            # waiting, so the closing line must not claim that nothing is pending.
            _cnt_waiting=$((_cnt_waiting + 1))
            _waiting_apps="${_waiting_apps:+$_waiting_apps, }$_c_app"
            ;;
        # current_cached / current_feed_regressed are informational "current"
        # results without a live comparison this run: neither verified (rule 6b)
        # nor a warning, so they join no counter.
    esac
    case "$_code" in
        behind|needs_restart)
            _soft_fail_from_codes=1
            ;;
        feed_unreachable)
            # The vendor feed failed and the app's updater ran without proof.
            _soft_fail_from_codes=1
            ;;
        error_soft|source_unavailable)
            # Includes the GitHub rate-limit status (a parameterised message that
            # the exact-match scan below cannot recognise).
            _soft_fail_from_codes=1
            ;;
        feed_stale)
            # Known per-app manufacturer warning: soft, but nothing is pending.
            INTERNET_FEED_STALE=1
            ;;
    esac
done

if [ -n "${MAC_UPDATE_SESSION_DIR:-}" ] && [ -d "$MAC_UPDATE_SESSION_DIR" ]; then
    printf "%d\n" "$_cnt_verified" > "$MAC_UPDATE_SESSION_DIR/internet_verified"
    printf "%d\n" "$_cnt_behind" > "$MAC_UPDATE_SESSION_DIR/internet_behind"
    printf "%d\n" "$_cnt_unverified" > "$MAC_UPDATE_SESSION_DIR/internet_unverified"

    python3 - "$MAC_UPDATE_SESSION_DIR" "$_cnt_verified" "$_cnt_behind" "$_cnt_unverified" <<'PYEOF'
import json, os, sys

sdir = sys.argv[1]
try:
    v, b, u = int(sys.argv[2]), int(sys.argv[3]), int(sys.argv[4])
    cpath = os.path.join(sdir, "run_counts.json")
    data = {}
    if os.path.isfile(cpath):
        try:
            with open(cpath, encoding="utf-8") as f:
                loaded = json.load(f)
            if isinstance(loaded, dict):
                data = loaded
        except Exception:
            data = {}
    data["internet_verified"] = v
    data["internet_behind"] = b
    data["internet_unverified"] = u
    with open(cpath, "w", encoding="utf-8") as f:
        json.dump(data, f)
except Exception:
    pass
PYEOF
fi

# ============================================================
# PODSUMOWANIE
# ============================================================
print_header "$L_INTERNET_SUMMARY_TITLE"

internet_summary_section "$L_INTERNET_SECTION_BROWSERS"
internet_summary_row "Google Chrome:"            "$STATUS_CHROME"        "Google Chrome"
internet_summary_row "Firefox Dev Edition:"      "$STATUS_FIREFOX"       "Firefox Developer Edition"
internet_summary_row "Brave Browser:"            "$STATUS_BRAVE"         "Brave Browser"

internet_summary_section "$L_INTERNET_SECTION_AI"
internet_summary_row "ChatGPT / Codex:"          "$STATUS_CHATGPT"       "ChatGPT / Codex"
internet_summary_row "Claude Desktop:"           "$STATUS_CLAUDE_APP"    "Claude"
internet_summary_row "Gemini Desktop:"           "$STATUS_GEMINI"        "Gemini"
internet_summary_row "Comet (Perplexity Browser):" "$STATUS_COMET"       "Comet"
internet_summary_row "Perplexity Desktop:"       "$STATUS_PERPLEXITY"    "Perplexity"
internet_summary_row "Antigravity:"              "$STATUS_ANTIGRAVITY"   "Antigravity"
internet_summary_row "Antigravity IDE:"          "$STATUS_ANTIGRAVITY_IDE" "Antigravity IDE"
internet_summary_row "LM Studio:"                "$STATUS_LMSTUDIO"      "LM Studio"
internet_summary_row "OpenCode Desktop:"         "$STATUS_OPENCODE"      "OpenCode"
internet_summary_row "Open Design:"              "$STATUS_OPENDESIGN"    "Open Design"
internet_summary_row "HyperFrames:"              "$STATUS_HYPERFRAMES"   "HyperFrames"
internet_summary_row "DeepSeek Harness:"         "$STATUS_DEEPSEEK"      "DeepSeek Harness"
internet_summary_row "Grok Bot:"                 "$STATUS_GROKBOT"       "Grok Bot"

internet_summary_section "$L_INTERNET_SECTION_VPN"
internet_summary_row "ProtonVPN:"                "$STATUS_PROTONVPN"     "ProtonVPN"
internet_summary_row "KeePassXC:"                "$STATUS_KEEPASSXC"     "KeePassXC"

internet_summary_section "$L_INTERNET_SECTION_MAIL"
internet_summary_row "Proton Mail:"              "$STATUS_PROTONMAIL"    "Proton Mail"
internet_summary_row "Zoom:"                     "$STATUS_ZOOM"          "zoom.us"

internet_summary_section "$L_INTERNET_SECTION_CLOUD"
internet_summary_row "Google Drive:"             "$STATUS_GOOGLEDRIVE"   "Google Drive"
internet_summary_row "MEGAsync:"                 "$STATUS_MEGASYNC"      "MEGAsync"
internet_summary_row "Proton Drive:"             "$STATUS_PROTONDRIVE"   "Proton Drive"

internet_summary_section "$L_INTERNET_SECTION_MICROSOFT"
internet_summary_row "Microsoft AutoUpdate:"     "$STATUS_MICROSOFT"     "Microsoft AutoUpdate"
internet_summary_row "Microsoft Teams (hybrid):" "$STATUS_TEAMS"         "Microsoft Teams"

internet_summary_section "$L_INTERNET_SECTION_DEV"
internet_summary_row "Visual Studio Code:"       "$STATUS_VSCODE"        "Visual Studio Code"
internet_summary_row "CodeEdit:"                 "$STATUS_CODEEDIT"      "CodeEdit"
internet_summary_row "Docker Desktop:"           "$STATUS_DOCKER"        "Docker Desktop"
internet_summary_row "Warp:"                     "$STATUS_WARP"          "Warp"
internet_summary_row "Grok Build:"               "$STATUS_CURSOR"        "Grok Build"
internet_summary_row "Superset:"                 "$STATUS_SUPERSET"      "Superset"
internet_summary_row "iTerm:"                    "$STATUS_ITERM"         "iTerm"

internet_summary_section "$L_INTERNET_SECTION_PRODUCTIVITY"
internet_summary_row "AppCleaner:"               "$STATUS_APPCLEANER"    "AppCleaner"
internet_summary_row "Obsidian:"                 "$STATUS_OBSIDIAN"      "Obsidian"

internet_summary_section "$L_INTERNET_SECTION_MULTIMEDIA"
internet_summary_row "Spotify:"                  "$STATUS_SPOTIFY"       "Spotify"
internet_summary_row "CapCut:"                   "$STATUS_CAPCUT"        "CapCut"
internet_summary_row "Inkscape:"                 "$STATUS_INKSCAPE"      "Inkscape"
internet_summary_row "Picsart:"                  "$STATUS_PICSART"       "Picsart"

internet_summary_section "$L_INTERNET_SECTION_CRYPTO"
internet_summary_row "Ledger Live/Wallet:"       "$STATUS_LEDGER"        "Ledger Live"
internet_summary_row "Trezor Suite:"             "$STATUS_TREZOR"        "Trezor Suite"

internet_summary_section "$L_INTERNET_SECTION_NETWORK"
internet_summary_row "Remote Desktop Manager:"   "$STATUS_RDMANAGER"     "Remote Desktop Manager"
internet_summary_row "IPMIView:"                 "$STATUS_IPMIVIEW"      "IPMIView"

internet_summary_section "IoT / iPad on Apple Silicon"
internet_summary_row "UniFi:"                    "$STATUS_UNIFI"         "UniFi"
internet_summary_row "WiFiman:"                  "$STATUS_WIFIMAN"       "WiFiman"
internet_summary_end

echo ""
echo -e "  ${YELLOW}──────────────────────────────────────────────────────${NC}"
print_info "$L_INTERNET_CHECKED_NOTE"
print_info "$L_INTERNET_INSTRUCTIONS"

for status in \
    "$STATUS_CHROME" "$STATUS_FIREFOX" "$STATUS_BRAVE" \
    "$STATUS_CHATGPT" "$STATUS_CLAUDE_APP" "$STATUS_GEMINI" "$STATUS_COMET" "$STATUS_PERPLEXITY" \
    "$STATUS_ANTIGRAVITY" "$STATUS_ANTIGRAVITY_IDE" "$STATUS_LMSTUDIO" "$STATUS_OPENCODE" \
    "$STATUS_OPENDESIGN" "$STATUS_HYPERFRAMES" "$STATUS_SUPERSET" "$STATUS_DEEPSEEK" "$STATUS_GROKBOT" \
    "$STATUS_PROTONVPN" "$STATUS_KEEPASSXC" "$STATUS_PROTONMAIL" "$STATUS_ZOOM" \
    "$STATUS_GOOGLEDRIVE" "$STATUS_MEGASYNC" "$STATUS_PROTONDRIVE" "$STATUS_MICROSOFT" "$STATUS_TEAMS" \
    "$STATUS_VSCODE" "$STATUS_CODEEDIT" "$STATUS_DOCKER" "$STATUS_WARP" "$STATUS_CURSOR" \
    "$STATUS_APPCLEANER" "$STATUS_OBSIDIAN" "$STATUS_SPOTIFY" "$STATUS_CAPCUT" \
    "$STATUS_LEDGER" "$STATUS_TREZOR" \
    "$STATUS_RDMANAGER" "$STATUS_IPMIVIEW" "$STATUS_INKSCAPE" "$STATUS_ITERM" \
    "$STATUS_UNIFI" "$STATUS_WIFIMAN" "$STATUS_PICSART"
do
    # Flag a failure only when the status equals an explicit error-status
    # constant — do not scan for the ⚠️ glyph, which would silently break if a
    # translation used a different warning symbol. Every failure status below is
    # a static string (no %s substitution), so an exact match is safe and
    # locale-independent. Keep them static: adding a %s to any of these keys
    # would break the exact match and silently reclassify the status.
    #
    # HARD (exit 1): a download or install actually broke. The bundle swap in
    # copy_verified_app can leave staging/rollback state behind, so the machine
    # may be mid-mutation and a reboot could make it worse.
    case "$status" in
        "$L_INTERNET_STATUS_INSTALL_ERROR"|\
        "$L_INTERNET_STATUS_MOUNT_ERROR"|\
        "$L_INTERNET_STATUS_EXTRACT_ERROR")
            INTERNET_HARD_FAIL=1
            ;;
    esac
    # SOFT (exit 10): could not verify, or environmental. Nothing was mutated,
    # so these must stay visible without deferring the macOS system update.
    case "$status" in
        "$L_INTERNET_STATUS_OFFLINE"|\
        "$L_INTERNET_STATUS_NO_URL"|\
        "$L_INTERNET_STATUS_DOWNLOAD_ERROR"|\
        "$L_INTERNET_STATUS_CHECK_MAU"|\
        "$L_INTERNET_MAU_UNVERIFIED"|\
        "$L_INTERNET_STATUS_MAU_MISSING"|\
        "$L_INTERNET_STATUS_MAU_QUARANTINED"|\
        "$L_INTERNET_STATUS_MAU_OPENED"|\
        "$L_INTERNET_STATUS_UNKNOWN_VERSION"|\
        "$L_INTERNET_STATUS_CASK_MISSING"|\
        "$L_INTERNET_STATUS_SOURCE_UNAVAILABLE"|\
        "$L_INTERNET_STATUS_FEED_UNREACHABLE"|\
        "$L_INTERNET_STATUS_FEED_UNREADABLE"|\
        "$L_INTERNET_STATUS_FEED_UNREACHABLE_NOLAUNCH"|\
        "$L_INTERNET_STATUS_LAUNCH_FAILED")
            INTERNET_SOFT_FAIL=1
            ;;
    esac
done
[ "$_soft_fail_from_codes" -ne 0 ] && INTERNET_SOFT_FAIL=1

_warn_only=0
if [ "$INTERNET_FEED_STALE" -ne 0 ] || [ "$INTERNET_QUIT_TIMEOUT" -ne 0 ]; then
    _warn_only=1
fi
_soft_kind="$(internet_soft_summary_kind "$INTERNET_SOFT_FAIL" "$_warn_only" "$_cnt_unverified" "${_cnt_waiting:-0}")"

if [ "$INTERNET_HARD_FAIL" -ne 0 ]; then
    INTERNET_EXIT=1
    print_error "$L_INTERNET_HARD_FAILURE"
    [ "$INTERNET_SOFT_FAIL" -ne 0 ] && print_warn "$L_INTERNET_PARTIAL_FAILURE"
elif [ "$_soft_kind" != "none" ]; then
    # Exit 10 either way (soft/degraded, never blocks macOS). Only the wording
    # differs: "not verified or updated" is reserved for a real unverified,
    # behind or errored application.
    INTERNET_EXIT="$INTERNET_SOFT_EXIT"
    if [ "$_soft_kind" = "warnings_only" ]; then
        print_warn "$L_INTERNET_WARNINGS_ONLY"
    elif [ "$_soft_kind" = "warnings_waiting" ]; then
        print_warn "$(internet_msg "$L_INTERNET_WARNINGS_WAITING_FMT" "${_waiting_apps:-}")"
    else
        print_warn "$L_INTERNET_PARTIAL_FAILURE"
    fi
    print_info "$L_INTERNET_SOFT_NOTE"
elif [ "${_cnt_waiting:-0}" -ne 0 ]; then
    # No warnings, but some app waits for its vendor rollout: say so (exit code unchanged).
    print_info "$(internet_msg "$L_INTERNET_WAITING_FOR_VENDOR_FMT" "${_waiting_apps:-}")"
fi
print_header "$L_INTERNET_SCRIPT_DONE"
exit "$INTERNET_EXIT"
