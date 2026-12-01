#!/usr/bin/env bash
# comfy-setup.sh — idempotent installer/repairer for ComfyUI + LTX-2.5.
# First run: uv + venv + torch(cu130) + ComfyUI + model downloads (one token prompt).
# Every later run: verify each piece, repair only what is missing.
# Stage env lives here (tasks/todo T4); auth/models/loras stages arrive in T5-T7.
set -euo pipefail
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/scripts/lib.sh"

CHECK_ONLY=0
WITH_LORAS="${LTX_WITH_LORAS:-}"

COMFYUI_URL="https://github.com/comfyanonymous/ComfyUI"
TORCH_INDEX="https://download.pytorch.org/whl/cu130"

usage() {
    cat <<EOF
Usage: comfy-setup.sh [options]

Install or repair the local ComfyUI + LTX-2.5 stack. Safe to re-run any time.

Options:
  --check        verify only; change nothing (exit 1 listing what is missing)
  --with-loras   also fetch the official IC-LoRAs (same as LTX_WITH_LORAS=1)
  --help         show this help and exit

Environment:
  COMFYUI_TAG=<tag>    pin a ComfyUI release (default: newest stable tag)
  LTX_WITH_LORAS=1|0   force-yes / force-skip the IC-LoRA prompt
  HF_TOKEN             taken from .env when present; prompted for otherwise
EOF
}

# --- uv on PATH or installed to ~/.local/bin (astral.sh installer, no sudo)
ensure_uv() {
    if command -v uv >/dev/null 2>&1; then
        log "uv: ok ($(command -v uv))"
        return 0
    fi
    local uvbin="$HOME/.local/bin/uv"
    if [[ -x "$uvbin" ]]; then
        PATH="$HOME/.local/bin:$PATH"
        log "uv: ok ($uvbin)"
        return 0
    fi
    log "installing uv to ~/.local/bin"
    curl -LsSf https://astral.sh/uv/install.sh | env UV_UNMANAGED_INSTALL="$HOME/.local/bin" sh
    PATH="$HOME/.local/bin:$PATH"
    command -v uv >/dev/null 2>&1 || die "uv install did not produce a runnable binary"
}

# --- newest stable ComfyUI tag: plain vX.Y[.Z] tags, version-sorted
latest_comfyui_tag() {
    local tag
    tag="$(git ls-remote --tags --refs "$COMFYUI_URL" \
        | awk -F/ '{print $NF}' | grep -E '^v[0-9]+(\.[0-9]+)*$' | sort -V | tail -1)"
    [[ -n "$tag" ]] || die "could not resolve newest ComfyUI tag — check network"
    printf '%s' "$tag"
}

# --- torch + ComdyUI deps into .venv; cu130 index first, PyPI for the rest
install_torch_and_reqs() {
    local py="$REPO_ROOT/.venv/bin/python"
    log "installing torch+torchvision (cu130) — large download"
    uv pip install --python "$py" torch torchvision --index-url "$TORCH_INDEX"
    log "installing ComfyUI requirements"
    uv pip install --python "$py" -r "$REPO_ROOT/ComfyUI/requirements.txt"
}

# --- verify the venv really imports torch and sees CUDA (cheap, always runs)
verify_torch() {
    local py="$REPO_ROOT/.venv/bin/python"
    [[ -x "$py" ]] || return 1
    "$py" -c 'import torch; print(torch.__version__, torch.cuda.is_available())' >/dev/null 2>&1
}

# --- stage env: uv + venv + torch(cu130) + ComfyUI checkout at a pinned tag.
#     Skips work recorded done in state, but ALWAYS re-verifies the venv: a venv
#     that no longer imports is repaired by re-running the installs.
stage_env() {
    local cur
    cur="$(state_get stage_env)"
    local stage_done=0
    [[ "$cur" = "done" ]] && stage_done=1

    if (( ! stage_done )); then
        ensure_uv
        if [[ ! -x "$REPO_ROOT/.venv/bin/python" ]]; then
            log "creating .venv (python 3.12)"
            uv venv "$REPO_ROOT/.venv" --python 3.12
        fi
        local tag want
        want="${COMFYUI_TAG:-$(state_get comfyui_tag)}"
        if [[ ! -d "$REPO_ROOT/ComfyUI" ]]; then
            tag="${want:-$(latest_comfyui_tag)}"
            log "cloning ComfyUI at $tag"
            git clone --no-checkout --filter=blob:none "$COMFYUI_URL" "$REPO_ROOT/ComfyUI"
            git -C "$REPO_ROOT/ComfyUI" checkout --quiet "$tag"
            state_set comfyui_tag "$tag"
        fi
        install_torch_and_reqs
    fi

    if verify_torch; then
        state_set stage_env "done"
        if (( stage_done )); then
            log "stage env: ok (cached)"
        else
            log "stage env: ok"
        fi
        return 0
    fi

    if (( stage_done )); then
        warn "stage env: recorded done but venv is broken — repairing"
        ensure_uv
        install_torch_and_reqs
        verify_torch || die "venv repair failed: torch still not importable (.venv may need deleting)"
        state_set stage_env "done"
        log "stage env: ok (repaired)"
        return 0
    fi

    die "stage env: install failed — torch not importable in .venv"
}

# --- silent curl; prints only the HTTP code (or empty on transport failure)
http_code() {  # http_code <url> [extra curl args...]
    local url="$1"; shift
    curl -s -o /dev/null -w '%{http_code}' "$@" "$url"
}

# --- HF token verification: whoami-v2 (token valid?) + ranged HEAD on the gated
#     LTX-2.5 repo (token must READ the files stage models will download).
#     rc 0 = verified; 2 = bad token (401/403); 3 = network/server trouble.
verify_hf_token() {
    local token="$1" code
    code="$(http_code https://huggingface.co/api/whoami-v2 -H "Authorization: Bearer $token")" || return 3
    case "$code" in
        200) ;;
        401 | 403) return 2 ;;
        *) return 3 ;;
    esac
    code="$(http_code \
        "https://huggingface.co/Lightricks/LTX-2.5/resolve/main/vae/ltx-2.5-video-vae-bf16.safetensors" \
        -H "Authorization: Bearer $token" -H "Range: bytes=0-99" --head)" || return 3
    case "$code" in
        200 | 206 | 302) return 0 ;;  # 302 = CDN redirect w/o -L; 206 = ranged ok: both prove read access
        401 | 403) return 2 ;;
        *) return 3 ;;
    esac
}

# --- masked token prompt; persists .env mode 600; prints the token on stdout
prompt_hf_token() {
    local token
    printf 'Create a token at https://huggingface.co/settings/tokens (read access).\n'
    read -r -s -p "HF token: " token
    printf '\n'
    [[ -n "$token" ]] || die "empty token -- nothing to verify"
    umask 177
    printf 'HF_TOKEN=%s\n' "$token" >"$REPO_ROOT/.env"
    printf '%s\n' "$token"
}

# --- load-or-prompt, verify; ONE re-prompt when a stored token gets 401;
#     distinct errors for bad-credentials vs network. Exports HF_TOKEN.
stage_auth() {
    local token="" source="stored"
    if [[ -n "${HF_TOKEN:-}" ]]; then
        token="$HF_TOKEN"; source="environment"
    elif [[ -f "$REPO_ROOT/.env" ]]; then
        read_env_file "$REPO_ROOT/.env"
        token="${HF_TOKEN:-}"
    fi
    if [[ -z "$token" ]]; then
        token="$(prompt_hf_token)"
        source="prompt"
    fi
    log "stage auth: verifying token ($source)"

    local vrc=0
    verify_hf_token "$token" || vrc=$?
    if [[ $vrc = 2 && "$source" != prompt ]]; then
        warn "stored token rejected (401) -- prompt once more"
        token="$(prompt_hf_token)"
        source="prompt"
        verify_hf_token "$token" || vrc=$?
    fi

    if [[ $vrc = 0 ]]; then
        export HF_TOKEN="$token"
        state_set stage_auth "done"
        log "stage auth: ok"
    elif [[ $vrc = 2 ]]; then
        die "token rejected by huggingface.co (401). Create a working token at https://huggingface.co/settings/tokens, then re-run."
    else
        die "cannot reach huggingface.co -- check network/DNS and re-run (token NOT modified; verification only)"
    fi
}

# names each manifest entry whose file is absent/undersized (for --check output)
models_missing_names() {
    local tag rfile rest repo file sub min dest sz
    while IFS='|' read -r tag rfile rest; do
        [[ "$tag" = MDL && "$rfile" == hf:* ]] || continue
        file="$(printf '%s' "$rest" | cut -d'|' -f1)"
        sub="$(printf '%s' "$rest" | cut -d'|' -f2)"
        min="$(printf '%s' "$rest" | cut -d'|' -f3)"
        dest="$REPO_ROOT/ComfyUI/models/$file"
        if [[ ! -f "$dest" ]]; then
            log "missing: models/$file"
            continue
        fi
        sz=$(wc -c <"$dest" | tr -d ' ')
        (( sz < min )) && log "undersized: models/$file (${sz}B < ${min}B)"
    done <"$LIB_DIR/models.env"
}

# --- manifest models: present AND >= min-bytes, else hf download (resume is
#     hf's default; never --force-download). --check verifies without mutating.
models_need_download() {
    local repo file sub min dest n=0
    while IFS='|' read -r tag rfile rest; do
        [[ "$tag" = MDL && "$rfile" == hf:* ]] || continue
        repo="${rfile#hf:}"
        file="$(printf '%s' "$rest" | cut -d'|' -f1)"
        sub="$(printf '%s' "$rest" | cut -d'|' -f2)"
        min="$(printf '%s' "$rest" | cut -d'|' -f3)"
        dest="$REPO_ROOT/ComfyUI/models/$file"
        if [[ -f "$dest" ]]; then
            local sz; sz=$(wc -c <"$dest" | tr -d ' ')
            (( sz >= min )) || { n=$((n+1)); continue; }
        else
            n=$((n+1))
        fi
    done <"$LIB_DIR/models.env"
    return $(( n > 0 ? 0 : 1 ))  # 0 = something needs downloading
}

download_models() {
    local repo file sub min dest line
    while IFS='|' read -r line; do
        [[ "$line" != MDL* ]] && continue
        repo="$(printf '%s' "$line" | cut -d'|' -f2)"
        repo="${repo#hf:}"
        file="$(printf '%s' "$line" | cut -d'|' -f3)"
        sub="$(printf '%s' "$line" | cut -d'|' -f4)"
        min="$(printf '%s' "$line" | cut -d'|' -f5)"
        dest="$REPO_ROOT/ComfyUI/models/$file"
        if [[ -f "$dest" ]]; then
            local sz; sz=$(wc -c <"$dest" | tr -d ' ')
            if (( sz >= min )); then
                log "model $sub/$(basename "$file"): ok (cached)"
                continue
            fi
            log "model $sub/$(basename "$file"): undersized ($sz < $min) — re-downloading"
        else
            log "model $sub/$(basename "$file"): missing — downloading"
        fi
        mkdir -p "$REPO_ROOT/ComfyUI/models"
        hf download "$repo" "$file" --local-dir "$REPO_ROOT/ComfyUI/models"
        sz=0
        [[ -f "$dest" ]] && sz=$(wc -c <"$dest" | tr -d ' ')
        (( sz >= min )) || die "download did not produce $dest (${sz}B; expected >= ${min}B)"
    done <"$LIB_DIR/models.env"
}

# --- stage models: ensure hf CLI, then download-or-skip per manifest entry
stage_models() {
    local py="$REPO_ROOT/.venv/bin/python"
    if [[ ! -x "$REPO_ROOT/.venv/bin/hf" ]]; then
        log "installing huggingface_hub CLI into .venv"
        uv pip install --python "$py" "huggingface_hub"
    fi
    PATH="$REPO_ROOT/.venv/bin:$PATH"
    download_models
    state_set stage_models "done"
    log "stage models: ok"
}

# --- loras manifest: the COMMENTED (#MDL|...|loras|...) block of models.env,
#     opt-in only. Same cached/undersized/missing rules as the core stage.
loras_missing_names() {
    local line file min dest sz
    while IFS= read -r line; do
        line="${line#\#}"
        file="loras/$(printf '%s' "$line" | cut -d'|' -f3)"
        min="$(printf '%s' "$line" | cut -d'|' -f5)"
        dest="$REPO_ROOT/ComfyUI/models/$file"
        if [[ ! -f "$dest" ]]; then
            log "missing: models/$file"
            continue
        fi
        sz=$(wc -c <"$dest" | tr -d ' ')
        (( sz < min )) && log "undersized: models/$file (${sz}B < ${min}B)"
    done < <(grep -E '^#MDL\|.*\|loras\|' "$LIB_DIR/models.env")
}

loras_need_download() {  # rc 0 = at least one lora absent/undersized
    local line file min dest sz n=0
    while IFS= read -r line; do
        line="${line#\#}"
        file="loras/$(printf '%s' "$line" | cut -d'|' -f3)"
        min="$(printf '%s' "$line" | cut -d'|' -f5)"
        dest="$REPO_ROOT/ComfyUI/models/$file"
        if [[ -f "$dest" ]]; then
            sz=$(wc -c <"$dest" | tr -d ' ')
            (( sz >= min )) || n=$((n+1))
        else
            n=$((n+1))
        fi
    done < <(grep -E '^#MDL\|.*\|loras\|' "$LIB_DIR/models.env")
    return $(( n > 0 ? 0 : 1 ))
}

download_loras() {
    local line repo file min dest sz
    while IFS= read -r line; do
        line="${line#\#}"
        repo="$(printf '%s' "$line" | cut -d'|' -f2)"
        repo="${repo#hf:}"
        file="loras/$(printf '%s' "$line" | cut -d'|' -f3)"
        min="$(printf '%s' "$line" | cut -d'|' -f5)"
        dest="$REPO_ROOT/ComfyUI/models/$file"
        if [[ -f "$dest" ]]; then
            sz=$(wc -c <"$dest" | tr -d ' ')
            if (( sz >= min )); then
                log "lora $file: ok (cached)"
                continue
            fi
            log "lora $file: undersized ($sz < $min) — re-downloading"
        else
            log "lora $file: missing — downloading"
        fi
        mkdir -p "$REPO_ROOT/ComfyUI/models/loras"
        hf download "$repo" "$(basename "$file")" --local-dir "$REPO_ROOT/ComfyUI/models/loras"
        sz=0
        [[ -f "$dest" ]] && sz=$(wc -c <"$dest" | tr -d ' ')
        (( sz >= min )) || die "download did not produce $dest (${sz}B; expected >= ${min}B)"
    done < <(grep -E '^#MDL\|.*\|loras\|' "$LIB_DIR/models.env")
}

# --- opt-in decision. Precedence: LTX_WITH_LORAS env / --with-loras flag
#     (re-decides every run: 1 = yes, 0 = silent skip) over the recorded state;
#     undecided first runs get one [y/N] prompt.
wants_loras() {  # rc 0 = download loras this run
    case "$WITH_LORAS" in
        1) return 0 ;;
        0) return 1 ;;
    esac
    local cur
    cur="$(state_get loras_done)"
    case "$cur" in
        1) return 0 ;;
        0) return 1 ;;
    esac
    printf 'Download official IC-LoRAs now? [y/N] '
    local ans=""
    read -r ans || true
    printf '%s\n' "${ans:-N}" >&2   # echo the (defaulted) answer for the transcript
    [[ "$ans" == [yY]* ]]
}

stage_loras() {
    if wants_loras; then
        if loras_need_download; then
            download_loras
        else
            log "stage loras: ok (cached)"
        fi
        state_set loras_done 1
        log "stage loras: ok"
    else
        state_set loras_done 0
        log "stage loras: skipped (opt in later: LTX_WITH_LORAS=1 ./comfy-setup.sh)"
    fi
}

# --- check-only mode: report missing pieces, exit 1 if anything is absent
check_env() {
    local missing=0
    command -v uv >/dev/null 2>&1 || { log "missing: uv"; missing=1; }
    [[ -x "$REPO_ROOT/.venv/bin/python" ]] || { log "missing: .venv (python 3.12)"; missing=1; }
    if [[ ! -d "$REPO_ROOT/ComfyUI" ]]; then
        log "missing: ComfyUI checkout"
        missing=1
    fi
    verify_torch || { log "missing/broken: torch import in .venv"; missing=1; }
    if models_need_download; then
        models_missing_names
        missing=1
    fi
    if (( WITH_LORAS == 1 )) && loras_need_download; then
        loras_missing_names
        missing=1
    fi
    if (( missing )); then
        log "check: env incomplete (see missing items above)"
        return 1
    fi
    log "check: env ok"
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
    # env beats flag; empty = decided by state, else the first-run prompt
    WITH_LORAS="${LTX_WITH_LORAS:-$WITH_LORAS}"
    if (( CHECK_ONLY )); then
        check_env
        return $?
    fi

    stage_env
    stage_auth
    stage_models
    stage_loras
    log "setup: complete — start with ./comfy-start.sh (web UI on :${PORT})"
}

main "$@"
