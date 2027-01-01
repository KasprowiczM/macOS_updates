#!/usr/bin/env bash
# lib/fetch.sh — bounded HTTPS downloads (curl, HTTPS-only incl. redirects).
# fetch_reviewed_artifact is the plan-bound API of the optional policy engine;
# the update steps use fetch_to_file.
_FETCH_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# fetch_url_host_allowed <url> <host[,host...]> — success when <url> is https and its host is
# exactly one of the comma-separated hosts.
fetch_url_host_allowed() {
    local url="$1" hosts="$2" url_host h
    case "$url" in
        https://*) ;;
        *) return 1 ;;
    esac
    [ -n "$hosts" ] || return 1
    url_host="${url#https://}"
    url_host="${url_host%%[/?#]*}"
    url_host="${url_host##*@}"
    url_host="${url_host%%:*}"
    [ -n "$url_host" ] || return 1
    local old_ifs="$IFS"
    IFS=','
    for h in $hosts; do
        IFS="$old_ifs"
        [ -n "$h" ] && [ "$h" != "-" ] && [ "$url_host" = "$h" ] && return 0
        IFS=','
    done
    IFS="$old_ifs"
    return 1
}

# fetch_to_file <url> <dest> [timeout] [max_bytes] [allowed_hosts]
# With allowed_hosts (comma-separated), the EFFECTIVE final URL after redirects must be https and on
# that list, otherwise the download is discarded and the call fails (curl itself follows redirects
# to any https host, so the first URL alone proves nothing).
fetch_to_file() {
    local url="$1"
    local dest="$2"
    local timeout_s="${3:-60}"
    local max_bytes="${4:-10485760}"
    local allowed_hosts="${5:-}"
    local tmp="" effective=""

    if [ -z "$url" ] || [ -z "$dest" ]; then
        return 1
    fi
    case "$url" in
        https://*) ;;
        *) return 1 ;;
    esac
    tmp="${dest}.part"
    rm -f "$tmp" "$dest"
    if ! effective="$(curl -fsSL --proto =https --proto-redir =https --tlsv1.2 --connect-timeout 15 --speed-time 45 --speed-limit 16384 --max-filesize "$max_bytes" --max-time "$timeout_s" --retry 2 --retry-delay 1 \
        -w '%{url_effective}' -o "$tmp" "$url")"; then
        rm -f "$tmp"
        return 1
    fi
    if [ -n "$allowed_hosts" ] && ! fetch_url_host_allowed "$effective" "$allowed_hosts"; then
        rm -f "$tmp"
        return 1
    fi
    if [ ! -s "$tmp" ]; then
        rm -f "$tmp"
        return 1
    fi
    if [ "$(wc -c < "$tmp" | tr -d ' ')" -gt "$max_bytes" ]; then
        rm -f "$tmp"
        return 1
    fi
    mv "$tmp" "$dest"
    return 0
}

# fetch_reviewed_artifact URL DEST TIMEOUT MAX_BYTES ACTION_ID ARTIFACT
# The reviewed catalog, never the response URL or caller host, sets the allowlist.
fetch_reviewed_artifact() {
    [ -n "${5:-}" ] && [ -n "${6:-}" ] && [ -n "${MAC_UPDATE_PLAN_PATH:-}" ] || return 10
    PYTHONPATH="$_FETCH_LIB_DIR/python${PYTHONPATH:+:$PYTHONPATH}" python3 - "$1" "$2" "$3" "$4" "$5" "$6" "$MAC_UPDATE_PLAN_PATH" "$_FETCH_LIB_DIR/../config/app_recipes.json" <<'PY'
import sys
from download_policy import download, reviewed_artifact_hosts
from app_recipes import load_recipes
from policy_runtime import load_plan, guard_action
try:
    plan=load_plan(sys.argv[7])
    actions=[a for a in plan['actions'] if a.get('action_id')==sys.argv[5]]
    if len(actions)!=1: sys.exit(10)
    action=actions[0]
    hosts=reviewed_artifact_hosts(action,load_recipes(sys.argv[8]),sys.argv[6])
    if not guard_action(sys.argv[7],sys.argv[5]).get('allowed'): sys.exit(10)
    download(sys.argv[1],sys.argv[2],hosts,timeout=int(sys.argv[3]),max_bytes=int(sys.argv[4]))
except Exception:
    sys.exit(10)
PY
}
