#!/usr/bin/env bash
# scripts/lib.sh — shared helpers for comfy-setup/start/stop.
# Sourced, never executed. Expects the repo root layout: scripts/ state/ .venv/
# Every function is side-effect free unless its name says otherwise.

set -euo pipefail

# --- repo anchor: every path derives from the repo root, wherever it's cloned
LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$LIB_DIR/.." && pwd)"
STATE_DIR="${STATE_DIR:-$REPO_ROOT/state}"
HOST_ID="${HOST_ID:-$(hostname -s 2>/dev/null || hostname 2>/dev/null || echo local)}"
HOST_STATE_DIR="${HOST_STATE_DIR:-$STATE_DIR/$HOST_ID}"

# --- user-facing output: log (info) / warn / err (stderr) / die (exit 1)
log()  { printf '\033[1;32m[comfy]\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[comfy]\033[0m %s\n' "$*" >&2; }
err()  { printf '\033[1;31m[comfy]\033[0m %s\n' "$*" >&2; }
die()  { err "$*"; exit 1; }

# --- load_config: source config.env without clobbering the environment.
# Pre-exported values beat the defaults inside config.env (`:=` semantics).
load_config() {
    local conf="$LIB_DIR/config.env"
    [[ -f "$conf" ]] || die "missing $conf — repo incomplete?"
    # shellcheck source=scripts/config.env
    source "$conf"
}

# --- read_env_file: source a KEY=VALUE env file into the caller (e.g. .env).
# Only simple assignments survive; comments/blank lines are skipped by bash.
read_env_file() {
    local f="$1"
    [[ -f "$f" ]] || return 0
    set -a
    # shellcheck disable=SC1090
    source "$f"
    set +a
}

# --- require_linux: the runtime targets Ubuntu on DGX Spark; darwin is allowed
#     so lib helpers stay unit-testable on the dev machine.
require_linux() {
    case "$(uname -s)" in
        Linux | Darwin) ;;
        *) die "unsupported platform $(uname -s): this repo targets Linux (DGX Spark)" ;;
    esac
}

# --- disk_free_gib: free GiB on REPO_ROOT's filesystem (-P prevents wrapped NFS lines)
disk_free_gib() {
    LC_ALL=C df -Pk "$REPO_ROOT" | awk 'NR==2 {printf "%.0f", $4 / 1048576}'
}

# --- mem_available_gib: print the MemAvailable column of /proc/meminfo in GiB
#     (the value `free -h` shows as 'available'); on darwin fall back to
#     free+inactive+speculative+purgeable pages so dev-machine smoke tests
#     still get a number.
mem_available_gib() {
    if [[ -r /proc/meminfo ]]; then
        LC_ALL=C awk '/^MemAvailable:/ {printf "%.1f", $2 / 1048576; exit}' /proc/meminfo
    else
        local pagesize free inactive spec purge
        pagesize=$(sysctl -n vm.pagesize 2>/dev/null || sysctl -n hw.pagesize 2>/dev/null || echo 16384)
        free=$(sysctl -n vm.page_free_count 2>/dev/null || echo 0)
        inactive=$(vm_stat | awk '/Pages inactive:/ {gsub("\\.","",$3); print $3}')
        spec=$(vm_stat | awk '/Pages speculative:/ {gsub("\\.","",$3); print $3}')
        purge=$(vm_stat | awk '/Pages purgeable:/ {gsub("\\.","",$3); print $3}')
        LC_ALL=C awk -v ps="$pagesize" -v f="${free:-0}" -v i="${inactive:-0}" \
            -v s="${spec:-0}" -v p="${purge:-0}" \
            'BEGIN {printf "%.1f", (f+i+s+p)*ps/1073741824}'
    fi
}

# --- top_mem_procs N: the N resident-memory heaviest processes as
#     "RSS_MB  PID  COMMAND", heaviest first. Read-only; never signals.
#     Never exit awk early: under set -o pipefail, early close triggers SIGPIPE (141) on ps/sort.
top_mem_procs() {
    local n="${1:-5}"
    if uname -s | grep -q Linux; then
        ps -eo rss:12,pid:8,comm:32 --sort=-rss | awk -v n="$n" \
            'NR>1 && NF && c<n {rss=$1; pid=$2; $1=""; $2=""; sub(/^[[:space:]]+/, ""); printf "%6.0f MB  %7s  %s\n", rss/1024, pid, $0; c++}'
    else
        # darwin: ps lacks --sort; awk emits all rows sorted later by sort.
        ps -eo rss,pid,comm | awk \
            'NR>1 && NF {rss=$1; pid=$2; $1=""; $2=""; sub(/^[[:space:]]+/, ""); printf "%6.0f MB  %7s  %s\n", rss/1024, pid, $0}' \
            | sort -rn | awk -v n="$n" '$NF!="" && c<n {print; c++}'
    fi
}

# --- pidfile helpers: read/check/write/clear around HOST_STATE_DIR/<name>.pid
pid_file() { printf '%s/%s.pid' "$HOST_STATE_DIR" "$1"; }

pid_read() {  # pid_read <name> -> prints pid, empty if absent/unreadable
    local f; f="$(pid_file "$1")"
    [[ -s "$f" ]] && head -1 "$f" | tr -dc '0-9'
}

pid_check() {  # pid_check <name> -> rc 0 iff recorded pid is alive
    local pid; pid="$(pid_read "$1")" || return 1
    [[ -n "$pid" ]] && kill -0 "$pid" 2>/dev/null
}

# --- pid_alive_comfy <pid>: rc 0 iff pid exists AND cmdline runs ComfyUI/main.py
pid_alive_comfy() {
    local pid="$1" args=""
    kill -0 "$pid" 2>/dev/null || return 1
    args="$(ps -p "$pid" -o args= 2>/dev/null || true)"
    [[ "$args" == *ComfyUI/main.py* ]]
}

pid_write() {  # pid_write <name> <pid>
    mkdir -p "$HOST_STATE_DIR"
    printf '%s\n' "$2" >"$(pid_file "$1")"
}

pid_clear() {  # pid_clear <name>
    rm -f "$(pid_file "$1")"
}

# --- setup-state key/value store: state/setup.state, one KEY=value per line.
#     state_get prints the value (empty when absent); state_set writes atomically
#     (tmp+mv) so an interrupted run never leaves a half-written marker.
state_file() { printf '%s/setup.state' "$STATE_DIR"; }

state_get() {  # state_get <key> -> value or empty
    local f; f="$(state_file)"
    [[ -f "$f" ]] || return 0
    (grep -E "^$1=" "$f" || true) | tail -1 | cut -d= -f2-
}

state_set() {  # state_set <key> <value>
    local f tmp; f="$(state_file)"
    mkdir -p "$STATE_DIR"
    tmp="$f.tmp.$$"
    grep -vE "^$1=" "$f" 2>/dev/null >"$tmp" || true
    printf '%s=%s\n' "$1" "$2" >>"$tmp"
    mv "$tmp" "$f"
}

# --- ensure ComfyUI-Manager allows flagged Registry node packs (e.g. rgthree,
#     KJNodes) when listening on 0.0.0.0; idempotent, preserves existing keys.
ensure_manager_config() {
    local ini="${1:-$REPO_ROOT/ComfyUI/user/__manager/config.ini}"
    local tmp="${ini}.tmp.$$"
    mkdir -p "$(dirname "$ini")"
    if [[ ! -f "$ini" ]]; then
        printf '[default]\nallow_flagged_nodepack_install = true\n' >"$tmp"
        mv "$tmp" "$ini"
        return 0
    fi
    awk '
        BEGIN { in_def = 0; seen_def = 0; wrote_key = 0 }
        /^\[.*\]$/ {
            if (in_def && !wrote_key) {
                print "allow_flagged_nodepack_install = true"
                wrote_key = 1
            }
            in_def = ($0 == "[default]")
            if (in_def) seen_def = 1
            print
            next
        }
        in_def && /^[[:space:]]*allow_flagged_nodepack_install[[:space:]]*=/ {
            if (!wrote_key) {
                print "allow_flagged_nodepack_install = true"
                wrote_key = 1
            }
            next
        }
        { print }
        END {
            if (in_def && !wrote_key) {
                print "allow_flagged_nodepack_install = true"
            } else if (!seen_def) {
                print "[default]"
                print "allow_flagged_nodepack_install = true"
            }
        }
    ' "$ini" >"$tmp"
    mv "$tmp" "$ini"
}
