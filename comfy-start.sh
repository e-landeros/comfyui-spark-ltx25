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
(state/<host>/comfy.log holds the server log; state/<host>/comfy.pid the server pid).

Options:
  --foreground               run attached to this terminal instead (Ctrl-C stops)
  --multi-user               enable ComfyUI per-user profiles (--multi-user)
  --enable-manager           enable ComfyUI Manager (--enable-manager)
  --front-end-version <ver>  override ComfyUI frontend (empty = bundled)
  --help                     show this help and exit
EOF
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
    if LC_ALL=C awk -v a="$avail" -v w="$MEM_WARN_GIB" 'BEGIN {exit !(a < w)}'; then
        warn "memory: only ${avail}GiB available (LTX-2.5 wants ~${MEM_WARN_GIB}GiB). Top consumers:"
        top_mem_procs 5 | sed 's/^/  /'
        warn "shut down unneeded workloads if generation would squeeze; nothing was changed."
    fi
}

# --- rotate $HOST_STATE_DIR/comfy.log keeping up to LOG_KEEP archived generations
rotate_log() {
    local logf="$HOST_STATE_DIR/comfy.log" keep="${LOG_KEEP:-5}" i
    [[ "$keep" =~ ^[0-9]+$ ]] || keep=5
    (( keep > 0 )) || return 0
    [[ -s "$logf" ]] || return 0
    rm -f "${logf}.${keep}"
    for (( i = keep - 1; i >= 1; i-- )); do
        [[ -f "${logf}.${i}" ]] && mv "${logf}.${i}" "${logf}.$((i + 1))"
    done
    mv "$logf" "${logf}.1"
}

# --- human-facing web UI URL (resolve hostname when listening on wildcard address)
display_url() {
    local host="$HOST"
    if [[ "$host" = "0.0.0.0" || "$host" = "::" ]]; then
        host="$(hostname -f 2>/dev/null || hostname 2>/dev/null || echo localhost)"
    fi
    printf 'http://%s:%s' "$host" "$PORT"
}

# --- launch ComfyUI; foreground execs in place, detached uses nohup + pidfile
launch() {
    local py="$REPO_ROOT/.venv/bin/python"
    local baseline url pid rc=0
    local -a cmd_args=("$REPO_ROOT/ComfyUI/main.py" --listen "$HOST" --port "$PORT")
    if [[ "${MULTI_USER:-0}" = "1" ]]; then
        cmd_args+=(--multi-user)
    fi
    if [[ "${ENABLE_MANAGER:-0}" = "1" ]]; then
        cmd_args+=(--enable-manager)
        if [[ "${ALLOW_FLAGGED_NODEPACKS:-0}" = "1" ]]; then
            ensure_manager_config
        fi
    fi
    if [[ -n "${FRONT_END_VERSION:-}" ]]; then
        cmd_args+=(--front-end-version "$FRONT_END_VERSION")
    fi
    url="$(display_url)"
    baseline="$(mem_available_gib)"   # GiB; stored as MiB for stop-side deltas
    mkdir -p "$HOST_STATE_DIR"
    LC_ALL=C awk -v g="$baseline" 'BEGIN {printf "%.0f\n", g * 1024}' >"$HOST_STATE_DIR/start.baseline"
    if (( FOREGROUND )); then
        log "starting ComfyUI in the foreground (Ctrl-C stops); web UI $url"
        exec "$py" "${cmd_args[@]}"
    fi
    rotate_log
    log "starting ComfyUI detached; web UI $url (log: state/$HOST_ID/comfy.log)"
    nohup "$py" "${cmd_args[@]}" \
        >>"$HOST_STATE_DIR/comfy.log" 2>&1 &
    pid=$!
    pid_write comfy "$pid"
    sleep "${START_CHECK_DELAY:-0.3}"
    if ! kill -0 "$pid" 2>/dev/null; then
        wait "$pid" || rc=$?
        if (( rc != 0 )); then
            pid_clear comfy
            tail -n 20 "$HOST_STATE_DIR/comfy.log" >&2 || true
            die "ComfyUI exited immediately (rc $rc) — see state/$HOST_ID/comfy.log"
        fi
    fi
    log "comfy pid $pid"
}

main() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --foreground) FOREGROUND=1 ;;
            --multi-user) MULTI_USER=1 ;;
            --enable-manager) ENABLE_MANAGER=1 ;;
            --front-end-version)
                [[ $# -ge 2 ]] || { err "--front-end-version requires a value"; return 2; }
                FRONT_END_VERSION="$2"; shift ;;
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
        log "already running (pid $running); web UI $(display_url)"
        return 0
    fi

    preflight
    launch
}

main "$@"
