#!/usr/bin/env bash
# comfy-start.sh — warn-only preflight, then launch ComfyUI detached.
# Warns about memory/disk pressure and names top consumers; never touches
# foreign processes. Liveness = pidfile pid alive AND its cmdline runs ComfyUI
# main.py; anything else is a stale pidfile, cleaned with a notice.
set -euo pipefail
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/scripts/lib.sh"

FOREGROUND=0

usage() {
    cat <<EOF
Usage: comfy-start.sh [options]

Preflight-check memory and disk, then start ComfyUI detached on \$HOST:\$PORT
(state/comfy.log holds the server log; state/comfy.pid the server pid).

Options:
  --foreground   run attached to this terminal instead (Ctrl-C stops)
  --help         show this help and exit
EOF
}

# --- disk free GiB at the repo root's filesystem
disk_free_gib() {
    df -k "$REPO_ROOT" | awk 'NR==2 {printf "%.0f", $4 / 1048576}'
}

# --- pid_alive_comfy <pid>: rc 0 iff pid exists AND cmdline runs ComfyUI main.py
pid_alive_comfy() {
    local pid="$1" args=""
    kill -0 "$pid" 2>/dev/null || return 1
    args="$(ps -p "$pid" -o args= 2>/dev/null || true)"
    [[ "$args" == *main.py* ]]
}

# --- resolve the recorded pid: live ComfyUI pid, or empty after cleaning stale
live_server_pid() {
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

# --- warn-only preflight; never aborts, never touches foreign processes
preflight() {
    local avail disk
    disk="$(disk_free_gib)"
    if (( disk < DISK_WARN_GIB )); then
        warn "disk: ${disk}GiB free (below the ${DISK_WARN_GIB}GiB comfort threshold for models+venv)"
    fi
    avail="$(mem_available_gib)"
    if (( $(printf '%.0f' "$avail") < MEM_WARN_GIB )); then
        warn "memory: only ${avail}GiB available (LTX-2.5 wants ~${MEM_WARN_GIB}GiB). Top consumers:"
        top_mem_procs 5 | sed 's/^/  /'
        warn "shut down unneeded workloads if generation would squeeze; nothing was changed."
    fi
}

# --- launch ComfyUI; foreground execs in place, detached uses nohup + pidfile
launch() {
    local py="$REPO_ROOT/.venv/bin/python"
    local baseline
    baseline="$(mem_available_gib)"   # GiB; stored as MiB for stop-side deltas
    mkdir -p "$STATE_DIR"
    printf '%s\n' "$(awk -v g="$baseline" 'BEGIN {printf "%.0f", g * 1024}')" >"$STATE_DIR/start.baseline"
    if (( FOREGROUND )); then
        log "starting ComfyUI in the foreground (Ctrl-C stops); web UI http://localhost:$PORT"
        exec "$py" "$REPO_ROOT/ComfyUI/main.py" --listen "$HOST" --port "$PORT"
    fi
    log "starting ComfyUI detached; web UI http://localhost:$PORT (log: state/comfy.log)"
    nohup "$py" "$REPO_ROOT/ComfyUI/main.py" --listen "$HOST" --port "$PORT" \
        >>"$STATE_DIR/comfy.log" 2>&1 &
    pid_write comfy $!
    log "comfy pid $(cat "$(pid_file comfy)")"
}

main() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --foreground) FOREGROUND=1 ;;
            --help) usage; return 0 ;;
            *) err "unknown option: $1"; usage >&2; return 2 ;;
        esac
        shift
    done

    load_config
    require_linux

    [[ -x "$REPO_ROOT/.venv/bin/python" ]] || die "no .venv — run ./comfy-setup.sh first"
    [[ -f "$REPO_ROOT/ComfyUI/main.py" ]] || die "no ComfyUI checkout — run ./comfy-setup.sh first"

    local running
    running="$(live_server_pid)"
    if [[ -n "$running" ]]; then
        log "already running (pid $running); web UI http://localhost:$PORT"
        return 0
    fi

    preflight
    launch
}

main "$@"
