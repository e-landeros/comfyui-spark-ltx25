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

Stop the ComfyUI server recorded in state/<host>/comfy.pid: SIGTERM, bounded wait,
SIGKILL fallback, then poll and report whether memory returned to the pre-start baseline.

Options:
  --wait SECONDS   override the drain timeout (default \$STOP_WAIT_S)
  --help           show this help and exit
EOF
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
#     Poll cadence 0.25s using tick counts so short STOP_WAIT_S values wait accurately.
stop_wait_exit() {
    local pid="$1" wait_s="$2" ticks i=0
    kill -TERM "$pid" 2>/dev/null || return 0   # vanished between check and signal: done
    ticks=$(( wait_s * 4 ))
    while (( i < ticks )); do
        kill -0 "$pid" 2>/dev/null || return 0
        sleep 0.25
        i=$((i + 1))
    done
    warn "process $pid still running after ${wait_s}s — sending SIGKILL"
    kill -KILL "$pid" 2>/dev/null || true
    # KILL is asynchronous too: give it a bounded moment (5s) to die
    i=0
    while (( i < 20 )); do
        kill -0 "$pid" 2>/dev/null || return 0
        sleep 0.25
        i=$((i + 1))
    done
    return 0   # un-killable pid: report memory verdict anyway, never hang
}

# --- memory_ok <baseline-mib> <avail-gib>: rc 0 iff avail >= baseline/1024 - tolerance
memory_ok() {
    local base="$1" avail="$2"
    LC_ALL=C awk -v a="$avail" -v m="$base" -v t="$MEM_TOLERANCE_GIB" \
        'BEGIN {exit !(a >= (m / 1024) - t)}'
}

# --- verdict: poll available memory up to <wait-s>, then print released / still settling
report_memory() {
    local wait_s="$1" baseline avail ticks i=0 base_gib
    baseline="$(cat "$HOST_STATE_DIR/start.baseline" 2>/dev/null || true)"
    avail="$(mem_available_gib)"
    if [[ -z "$baseline" ]] || ! [[ "$baseline" =~ ^[0-9]+([.][0-9]+)?$ ]]; then
        log "memory released (available ${avail} GiB)"
        return 0
    fi
    ticks=$(( wait_s * 2 ))
    while true; do
        if memory_ok "$baseline" "$avail"; then
            log "memory released (available ${avail} GiB)"
            return 0
        fi
        (( i < ticks )) || break
        sleep 0.5
        i=$((i + 1))
        avail="$(mem_available_gib)"
    done
    base_gib="$(LC_ALL=C awk -v m="$baseline" 'BEGIN {printf "%.1f", m / 1024}')"
    warn "memory still settling (available ${avail} GiB; baseline was ${base_gib} GiB). Top consumers:"
    top_mem_procs 5 | sed 's/^/  /'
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

    report_memory "$wait_s"
}

main "$@"
