# Implementation Plan: comfyui-spark-ltx25

Source spec: spec/SPEC-comfyui-spark-ltx25.md
Tasks recorded in: tasks/todo.md (default target — no external tracker for this repo)

## Overview

Three bash entrypoints (`comfy-setup.sh`, `comfy-start.sh`, `comfy-stop.sh`) plus shared
`scripts/{lib,config,models}.env`-style files, a public README, and repo plumbing (.env.example,
.gitignore, LICENSE). Single-machine, single-user; the hard parts are idempotent install stages
with resumable 20 GB downloads, a truthful memory report that never touches foreign processes,
and a stop path that proves memory came back.

## Architecture Decisions

- **One repo-root anchor.** All state derives from `$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)`;
  ComfyUI checkout, `.venv`, `state/` all live inside the repo. Rationale: the user drops the repo
  on the Spark and everything is relative to it; nothing scattered in $HOME.
- **Stage-state file, not timestamps.** `state/setup.state` records `stage=<done>` lines; setup
  skips completed stages but always re-verifies cheap invariants (binaries exist, venv imports,
  model files present with sane size). Rationale: A2/A4 idempotency must be provable, and
  re-verification is nearly free vs re-downloading 45 GB.
- **Config as sourced env files, not YAML/TOML.** `scripts/config.env` + `scripts/models.env`,
  overridable by real environment. Rationale: zero deps, grep-able, matches the owner's
  `local.sh`/config.env habit from the DeepSeek repo; `models.env` doubles as the human-readable
  manifest the README mirrors.
- **`hf` CLI (huggingface_hub) for downloads.** Resumable, handles gated auth via `HF_TOKEN`,
  one pinned version in the venv. No curl-to-?download=true hacks.
- **Warn-only memory policy, implemented as read-only reporting.** `free -g` + `ps` sorting for
  top consumers; a threshold comparison; exit-0 either way. The `--check` mode of start runs the
  identical report without launching. Rationale: the owner's other jobs are precious; the script
  must never mutate their state (spec: Always).
- **Stop = SIGTERM → wait → SIGKILL → verify.** Poll `free -g` after process exit until the
  delta vs a pre-recorded baseline closes (or `--wait` elapses) and say the result out loud.
  PID + pre-start memory baseline recorded in `state/` by start.
- **Torch from the cu130 index; everything else from PyPI.** Two-phase `uv pip install` keeps the
  Spark wheel set intact (NVIDIA playbook pattern) without polluting resolution for pure-Python
  deps.

## Risk register (drives task order)

| # | Risk | Impact | Mitigation (task) |
|---|---|---|---|
| R1 | Token/gated-repo 401s mid-45GB-download | High | T5 auth stage verifies a real HEAD against the gated repo before any download |
| R2 | Partial/corrupt safetensors after interrupted run | High | T6 size+sha sanity per file, resume via `hf download`, `.part` semantics handled by hf |
| R3 | cu130/torch wheel mismatch on DGOS updates | Med | T4 pins versions in config.env; setup `--check` re-imports torch and reports CUDA device |
| R4 | Stale pidfile / orphaned server after crash | Med | T8 liveness check = pid exists AND cmdline matches ComfyUI; stale cleanup path |
| R5 | Memory freed but page cache masks it in `free` | Low | T9 compare `available` column, not free; document the ~GiB tolerance from spec A8 |

## Verification checkpoints

After T3 (skeleton) and after T7 (start path), run the full shellcheck+bash -n gate and the A1/A2
matrix rows that are runnable on the dev machine (non-Spark paths fail gracefully by design).
Full A1–A10 runs on the Spark at T10 before publish.

## Task List

### Phase 1: Foundation
- **T1 — Repo plumbing.** `.gitignore`, `.env.example`, empty `state/.gitkeep`, MIT LICENSE,
  `shellcheck`/`bash -n` make-target via `scripts/lint.sh`.
- **T2 — `scripts/config.env`.** All knobs: port 8188, listen host, ComfyUI tag placeholder
  (latest stable resolved at T4 and recorded), `MEM_WARN_GIB=70`, `STOP_WAIT_S=60`, log retention.
- **T3 — `scripts/lib.sh` + script skeletons.** `log/warn/err`, `require_linux`, `mem_available_gib`,
  `top_mem_procs`, `load_config`, pidfile helpers, `--help` on all three entrypoints; all three
  scripts parse args and no-op cleanly.

### Checkpoint: Foundation — lint gate green, `--help` works for all three, library unit-checked by sourcing in a scratch shell.

### Phase 2: Setup path
- **T4 — Environment stage.** uv install-or-verify; `uv venv .venv` (3.12); torch+torchvision
  cu130 then ComfyUI `requirements.txt`; clone ComfyUI at resolved latest stable tag, record tag
  in `state/setup.state` and echo it.
- **T5 — Auth stage.** `.env` load-or-prompt (masked input, write 600); verify with `whoami-v2`
  and a ranged HEAD on a gated file; friendly message for 401 vs network fail.
- **T6 — Model manifest download.** Parse `scripts/models.env`; per-file: exists-with-sane-size?
  skip : `hf download` with resume; per-file completion line; `--check` mode verifies only.
- **T7 — IC-LoRA opt-in.** First-run `y/n` prompt (and `LTX_WITH_LORAS=1` force) driving the
  commented section of `models.env`; A10 path.

### Checkpoint: Setup — A1–A4, A10 dry-run logic reviewed; setup completes end-to-end with `--check` idempotent.

### Phase 3: Run/stop path
- **T8 — `comfy-start.sh`.** Preflight (already-running w/ liveness fix for R4, disk ≥ threshold,
  memory report per R5/T3 helpers, warn-only), then detached launch: `nohup` into
  `state/comfy.log`, pid + pre-start memory baseline to `state/`, URL echo; `--foreground` variant.
- **T9 — `comfy-stop.sh`.** Read pid, SIGTERM, bounded wait, SIGKILL fallback, then poll
  available-memory recovery vs baseline; final `memory released` / `still held: top consumers`
  report; A8/A9.

### Checkpoint: Lifecycle — start→(mock generate)→stop→memory-verified loop green locally to the extent possible off-Spark; A5–A9 reviewed against code.

### Phase 4: Publish
- **T10 — README.** The blog-facing doc: what it does, 6-file manifest table w/ sizes, IC-LoRA
  table (all 15, sizes, one-line purpose), memory story on 128 GB unified, quickstart, A-matrix
  results, troubleshooting (HF 401, disk, page-cache note).
- **T11 — GitHub publish.`gh repo create e-landeros/comfyui-spark-ltx25 --public`, push `main`,
  verify no secrets in history, repo description + topics (`dgx-spark`, `comfyui`, `ltx-2`).
- **T12 — Spark acceptance run.** Owner runs A1→A10 on the real Spark; checkmarks recorded in the
  PR/README acceptance section; fixes spin off as follow-up commits.

### Checkpoint: Complete — spec Success Criteria 1–7 each mapped to a passing row/ Artefact.

## Parallelization

T1–T3 strictly sequential (shared lib contract). T4–T7 sequential (same script, ordered stages).
T8/T9 depend on T3 only — could parallelize across sessions, not worth the merge cost. T10 can
draft in parallel with T8/T9; T11/T12 strictly last, owner-gated.

## Open Questions

- None carried; the three spec questions were answered (latest-stable pin, 70 GiB warn, y/n prompt).

---

## Delta Plan: ComfyUI Branch Support & In-Place Updates

Source spec: spec/SPEC-comfyui-branch-update.md

### Architecture Decisions

- **Keep controlled `v*` tags as default.** Empty `COMFYUI_TAG` in `scripts/config.env` continues resolving `latest_comfyui_tag()` (`vX.Y[.Z]`, e.g. `v0.48.0`), while `COMFYUI_TAG=master` (or any branch/tag) works as an explicit override.
- **In-place git updates, never `rm -rf ComfyUI/`.** Existing valid checkouts update via targeted `git fetch` + branch/tag checkout + `git merge --ff-only`, preserving `ComfyUI/models/`, `ComfyUI/user/`, and `ComfyUI/custom_nodes/` and failing cleanly on dirty tracked files or non-fast-forward history.
- **Ref detection order:** `git symbolic-ref --short HEAD` (branch, e.g. `master`) → `git describe --tags --exact-match` (tag, e.g. `v0.48.0`) → `git rev-parse --short HEAD` (detached commit), stored under `comfyui_tag` in `state/setup.state`.
- **Two-tier pip install preserved:** Extract `install_comfyui_reqs()` (`requirements.txt` + `manager_requirements.txt` with `--extra-index-url "$TORCH_INDEX"`) so updates/switches keep `cu130` PyTorch wheels intact without re-downloading `torch` unless `verify_torch` fails.

### Task List (Phase 6)

- **Task 22 — Branch-aware ref tracking & `--check` (`comfy-setup.sh`, `tests/test-setup-env.sh`).**
- **Task 23 — `--update-comfyui` & in-place ref switching (`comfy-setup.sh`, `tests/test-setup-env.sh`).**
- **Task 24 — `--help`, `config.env`, `README.md`, full lint/test verification, and spec finalization.**

### Checkpoint: Complete — `./scripts/lint.sh`, all `tests/test-*.sh` suites green, and multi-axis review passed.
