#!/usr/bin/env bash
# comfy-start.sh — warn-only preflight, then launch ComfyUI detached.
# Warns about memory/disk pressure and names top consumers; never touches
# foreign processes. Preflight + launch logic lands in Task 8 (tasks/todo.md).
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
    log "start: skeleton (preflight+launch lands in task 8); foreground=$FOREGROUND"
    return 0
}

main "$@"
