#!/usr/bin/env bash
# comfy-stop.sh — graceful stop of the ComfyUI server started by comfy-stop's
# sibling comfy-start.sh, then verify system memory came back.
# Only ever signals the pid it recorded: reads state/comfy.pid, SIGTERM, bounded
# wait, SIGKILL fallback, then polls available memory against the pre-start
# baseline (state/start.baseline) and says the verdict out loud.
set -euo pipefail
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/scripts/lib.sh"

WAIT_S=""
MEM_TOLERANCE_GIB=5   # A8: released = available back within this much of baseline

usage() {
    cat <<EOF
Usage: comfy-stop.sh [options]

Stop the ComfyUI server recorded in state/comfy.pid: SIGTERM, bounded wait,
SIGKILL fallback, then report whether memory returned to the pre-start baseline.

Options:
  --wait SECONDS   override the drain timeout (default \$STOP_WAIT_S)
  --help           show this help and exit
EOF
}

# --- pid_alive_comfy <pid>: rc 0 iff pid exists AND cmdline runs ComfyUI main.py
#     (same liveness rule as comfy-start.sh: a recycled pid is not our server)
pid_alive_comfy() {
    local pid="$1" args=""
    kill -0 "$pid" 2>/dev/null || return 1
    args="$(ps -p "$pid" -o args= 2>/dev/null || true)"
    [[ "$args" == *main.py* ]]
}

# --- resolve_server_pid: live ComfyUI pid from the pidfile, or empty after
#     cleaning a stale entry (dead pid / pid now running something else)
resolve_server_pid() {
    local pid
    pid="$(pid_read comfy || true)"
    [[ -n "$pid" ]] || return 0
    if pid_alive_comfy "$pid"; then
        printf '%s' "$pid"
    else
        warn "stale pidfile (pid $pid not running ComfyUI) — cleaning"
        pid_clear comfy
    fi
}

# --- stop_wait_exit <pid> <timeout-s>: TERM, poll for exit, KILL fallback.
#     Poll cadence 0.25s so short STOP_WAIT_S values stay meaningful.
stop_wait_exit() {
    local pid="$1" deadline now
    kill -TERM "$pid" 2>/dev/null || return 0   # vanished between check and signal: done
    deadline=$(( $(date +%s) + $2 ))
    while (( $(date +%s) < deadline )); do
        kill -0 "$pid" 2>/dev/null || return 0
        sleep 0.25
    done
    warn "process $pid still running after ${2}s — sending SIGKILL"
    kill -KILL "$pid" 2>/dev/null || true
    # KILL is asynchronous too: give it a bounded moment to die
    now="$(date +%s)"
    deadline=$(( now + 5 ))
    while (( $(date +%s) < deadline )); do
        kill -0 "$pid" 2>/dev/null || return 0
        sleep 0.25
    done
    return 0   # un-killable pid: report memory verdict anyway, never hang
}

# --- memory_ok <baseline-mib>: rc 0 iff available GiB >= baseline/1024 - tolerance
memory_ok() {
    local base="$1" avail
    avail="$(mem_available_gib)"
    awk -v a="$avail" -v b="$(awk -v m="$base" 'BEGIN {printf "%.2f", m / 1024}')" \
        -v t="$MEM_TOLERANCE_GIB" 'BEGIN {exit !(a >= b - t)}'
}

# --- verdict: released / still settling (+ top consumers, read-only)
report_memory() {
    local baseline avail
    baseline="$(cat "$STATE_DIR/start.baseline" 2>/dev/null || true)"
    avail="$(mem_available_gib)"
    if [[ -z "$baseline" ]] || memory_ok "$baseline"; then
        log "memory released (available ${avail} GiB)"
    else
        warn "memory still settling (available ${avail} GiB; baseline was $(( baseline / 1024 )) GiB). Top consumers:"
        top_mem_procs 5 | sed 's/^/  /'
    fi
}

main() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --wait)
                [[ $# -ge 2 ]] || { err "--wait needs a value"; return 2; }
                WAIT_S="$2"; shift ;;
            --wait=*) WAIT_S="${1#*=}" ;;
            --help) usage; return 0 ;;
            *) err "unknown option: $1"; usage >&2; return 2 ;;
        esac
        shift
    done

    load_config
    local wait_s="${WAIT_S:-$STOP_WAIT_S}"
    case "$wait_s" in
        ''|*[!0-9]*) die "--wait needs a positive integer (got '$wait_s')" ;;
    esac

    local pid
    pid="$(resolve_server_pid)"
    if [[ -z "$pid" ]]; then
        log "not running"
        return 0
    fi

    log "stopping ComfyUI (pid $pid); drain timeout ${wait_s}s"
    stop_wait_exit "$pid" "$wait_s"
    pid_clear comfy   # our pid, our record: gone either way once stop ran

    report_memory
}

main "$@"
