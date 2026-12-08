#!/usr/bin/env bash
# comfy-loras.sh — optional downloader for all LoRAs & embeddings used by
# Lightricks/ComfyUI-LTXVideo example_workflows/2.5/ (both LTX-2.5 and LTX-2.3
# IC-LoRAs). Idempotent: cached files (>= min-bytes) are skipped.
set -euo pipefail
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/scripts/lib.sh"

CHECK_ONLY=0
ONLY_23=0

usage() {
    cat <<EOF
Usage: comfy-loras.sh [options]

Download the optional LoRAs and embeddings referenced across the 18 LTX-2.5
example workflows in ComfyUI-LTXVideo (including the LTX-2.3 IC-LoRAs) into
ComfyUI/models/loras/ and ComfyUI/models/embeddings/.

Options:
  --23-only   only download the LTX-2.3 IC-LoRAs (skip LTX-2.5 entries, still
              links sdr-to-hdr-scene-emb into embeddings/ if present in loras/)
  --check     verify without downloading; exit 1 if any file is missing
  --help      show this help and exit
EOF
}

manifest_path() {
    printf '%s/workflow-loras.env' "$LIB_DIR"
}

# --- probe HTTP status for better 401/403 gated-repo guidance on failure
probe_hf_status() {
    local repo="$1" file="$2" url
    url="https://huggingface.co/$repo/resolve/main/$file"
    if [[ -n "${HF_TOKEN:-}" ]]; then
        curl -s -o /dev/null -w '%{http_code}' -L \
            -H "Authorization: Bearer $HF_TOKEN" -H "Range: bytes=0-0" "$url" || true
    else
        curl -s -o /dev/null -w '%{http_code}' -L -H "Range: bytes=0-0" "$url" || true
    fi
}

# --- copy sdr-to-hdr-scene-emb from loras/ (placed there by --with-loras) to embeddings/
reuse_scene_emb_if_present() {
    local sub="$1" file="$2" min="$3" src dest sz
    [[ "$sub" = "embeddings" && "$file" = "ltx-2.5-22b-ic-lora-sdr-to-hdr-scene-emb.safetensors" ]] || return 1
    src="$REPO_ROOT/ComfyUI/models/loras/$file"
    dest="$REPO_ROOT/ComfyUI/models/$sub/$file"
    [[ -f "$src" ]] || return 1
    sz=$(wc -c <"$src" | tr -d ' ')
    (( sz >= min )) || return 1
    mkdir -p "$(dirname "$dest")"
    cp -f "$src" "$dest"
    log "copied $file from models/loras/ -> models/embeddings/"
    return 0
}

# --- alias ltx25_general_refine.safetensors -> ltx-2.3-22b-ic-lora-deblur-0.9.safetensors
#     (LTX-2.5_V2V_TiledFusion_HDR_to_HDR.json references that alias name)
ensure_refine_alias() {
    local loras_dir="$REPO_ROOT/ComfyUI/models/loras"
    local target="ltx-2.3-22b-ic-lora-deblur-0.9.safetensors"
    local alias_path="$loras_dir/ltx25_general_refine.safetensors"
    [[ -f "$loras_dir/$target" ]] || return 0
    if [[ -e "$alias_path" ]]; then return 0; fi
    ln -sf "$target" "$alias_path"
    log "linked models/loras/ltx25_general_refine.safetensors -> $target"
}

entry_selected() {
    local repo="$1"
    if (( ONLY_23 )) && [[ "$repo" != LTX-2.3-* && "$repo" != Lightricks/LTX-2.3-* ]]; then
        return 1
    fi
    return 0
}

check_all() {
    local manifest missing=0 line repo file sub min dest sz
    manifest="$(manifest_path)"
    [[ -f "$manifest" ]] || die "missing $manifest"
    while IFS= read -r line; do
        [[ "$line" == MDL\|hf:* ]] || continue
        repo="$(printf '%s' "$line" | cut -d'|' -f2)"; repo="${repo#hf:}"
        file="$(printf '%s' "$line" | cut -d'|' -f3)"
        sub="$(printf '%s' "$line" | cut -d'|' -f4)"
        min="$(printf '%s' "$line" | cut -d'|' -f5)"
        entry_selected "$repo" || continue
        dest="$REPO_ROOT/ComfyUI/models/$sub/$file"
        if [[ ! -f "$dest" ]]; then
            log "missing: models/$sub/$file"
            missing=1
            continue
        fi
        sz=$(wc -c <"$dest" | tr -d ' ')
        if (( sz < min )); then
            log "undersized: models/$sub/$file (${sz}B < ${min}B)"
            missing=1
        fi
    done <"$manifest"

    local alias_path="$REPO_ROOT/ComfyUI/models/loras/ltx25_general_refine.safetensors"
    if [[ ! -e "$alias_path" ]]; then
        log "missing: models/loras/ltx25_general_refine.safetensors (symlink to ltx-2.3-22b-ic-lora-deblur-0.9.safetensors)"
        missing=1
    fi
    if (( missing )); then
        log "check: workflow LoRAs incomplete"
        return 1
    fi
    log "check: workflow LoRAs ok"
}

download_all() {
    local manifest line repo file sub min dest sz code
    manifest="$(manifest_path)"
    [[ -f "$manifest" ]] || die "missing $manifest"
    while IFS= read -r line; do
        [[ "$line" == MDL\|hf:* ]] || continue
        repo="$(printf '%s' "$line" | cut -d'|' -f2)"; repo="${repo#hf:}"
        file="$(printf '%s' "$line" | cut -d'|' -f3)"
        sub="$(printf '%s' "$line" | cut -d'|' -f4)"
        min="$(printf '%s' "$line" | cut -d'|' -f5)"

        dest="$REPO_ROOT/ComfyUI/models/$sub/$file"
        if [[ -f "$dest" ]]; then
            sz=$(wc -c <"$dest" | tr -d ' ')
            if (( sz >= min )); then
                if entry_selected "$repo"; then
                    log "$sub/$file: ok (cached)"
                fi
                continue
            fi
        fi

        # Even under --23-only, reuse local scene-emb from loras/ -> embeddings/ if present
        if reuse_scene_emb_if_present "$sub" "$file" "$min"; then
            continue
        fi

        entry_selected "$repo" || continue

        if [[ -f "$dest" ]]; then
            sz=$(wc -c <"$dest" | tr -d ' ')
            log "$sub/$file: undersized ($sz < $min) — re-downloading"
        else
            log "$sub/$file: missing — downloading"
        fi

        mkdir -p "$REPO_ROOT/ComfyUI/models/$sub"
        if ! hf download "$repo" "$file" --local-dir "$REPO_ROOT/ComfyUI/models/$sub"; then
            code="$(probe_hf_status "$repo" "$file")"
            case "$code" in
                403) die "access denied (403) for $repo — visit https://huggingface.co/$repo, accept the gated repo terms, and re-run" ;;
                401) die "HF_TOKEN rejected (401) — check .env or re-run ./comfy-setup.sh" ;;
                *)   die "hf download failed for $repo/$file (HTTP $code)" ;;
            esac
        fi

        sz=0
        [[ -f "$dest" ]] && sz=$(wc -c <"$dest" | tr -d ' ')
        (( sz >= min )) || die "download did not produce $dest (${sz}B; expected >= ${min}B)"
    done <"$manifest"

    ensure_refine_alias
    log "workflow LoRAs: ok"
}

main() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --check) CHECK_ONLY=1 ;;
            --23-only) ONLY_23=1 ;;
            --help) usage; return 0 ;;
            *) err "unknown option: $1"; usage >&2; return 2 ;;
        esac
        shift
    done

    load_config
    require_linux
    read_env_file "$REPO_ROOT/.env"
    export HF_TOKEN="${HF_TOKEN:-}"

    [[ -d "$REPO_ROOT/ComfyUI/models" ]] || die "no ComfyUI/models — run ./comfy-setup.sh first"

    if (( CHECK_ONLY )); then
        check_all
        return $?
    fi

    if [[ -x "$REPO_ROOT/.venv/bin/hf" ]]; then
        PATH="$REPO_ROOT/.venv/bin:$PATH"
    elif ! command -v hf >/dev/null 2>&1; then
        die "missing huggingface_hub CLI (.venv/bin/hf) — run ./comfy-setup.sh first"
    fi

    download_all
}

main "$@"
