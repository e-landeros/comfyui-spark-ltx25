#!/usr/bin/env bash
# comfy-setup.sh — idempotent installer/repairer for ComfyUI + LTX-2.5.
# First run: uv + venv + torch(cu130) + ComfyUI + model downloads (one token prompt).
# Every later run: verify each piece, repair only what is missing.
# Stages land in Tasks 4-7 (tasks/todo.md); this skeleton wires arg parsing + help.
set -euo pipefail
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/scripts/lib.sh"

CHECK_ONLY=0
WITH_LORAS="${LTX_WITH_LORAS:-}"

usage() {
    cat <<EOF
Usage: comfy-setup.sh [options]

Install or repair the local ComfyUI + LTX-2.5 stack. Safe to re-run any time.

Options:
  --check        verify only; change nothing (exit 1 listing what is missing)
  --with-loras   also fetch the official IC-LoRAs (same as LTX_WITH_LORAS=1)
  --help         show this help and exit

Environment:
  LTX_WITH_LORAS=1|0   force-yes / force-skip the IC-LoRA prompt
  HF_TOKEN             taken from .env when present; prompted for otherwise
EOF
}

main() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --check) CHECK_ONLY=1 ;;
            --with-loras) WITH_LORAS=1 ;;
            --help) usage; return 0 ;;
            *) err "unknown option: $1"; usage >&2; return 2 ;;
        esac
        shift
    done

    load_config
    log "setup: skeleton (stages arrive in tasks 4-7); check=$CHECK_ONLY loras=${WITH_LORAS:-prompt}"
    return 0
}

main "$@"
