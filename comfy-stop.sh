#!/usr/bin/env bash
# comfy-stop.sh — graceful stop of the ComFY server started by comfy-start.sh,
# then verify system memory came back. Only ever signals the pid it recorded.
# Stop + memory-verification logic lands in Task 9 (tasks/todo.md).
set -euo pipefail
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/scripts/lib.sh"

WAIT_S=""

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
    log "stop: skeleton (graceful stop lands in task 9); wait=${WAIT_S:-$STOP_WAIT_S}"
    return 0
}

main "$@"
