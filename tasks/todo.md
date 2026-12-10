# Task List: comfyui-spark-ltx25

Source: tasks/plan.md ← spec/SPEC-comfyui-spark-ltx25.md

## Phase 1: Foundation

- [x] Task 1: Repo plumbing (.gitignore, .env.example, LICENSE, state/.gitkeep, scripts/lint.sh)
  - Acceptance: `scripts/lint.sh` runs `shellcheck` + `bash -n` over all `*.sh` and exits 0 on an empty tree; `.env.example` contains only `HF_TOKEN=`; `.gitignore` covers `.env .venv/ ComfyUI/ state/*!gitkeep`.
  - Verify: `./scripts/lint.sh` → 0; `git status --porcelain` clean of ignored paths.
  - Files: `.gitignore`, `.env.example`, `LICENSE`, `state/.gitkeep`, `scripts/lint.sh`

- [x] Task 2: `scripts/config.env` — every knob with a comment
  - Acceptance: defines `PORT=8188 HOST=0.0.0.0 MEM_WARN_GIB=70 DISK_WARN_GIB=100 STOP_WAIT_S=60 COMFYUI_TAG=` (empty = resolve latest stable) and `LOG_KEEP=5`; sourced twice without side effects.
  - Verify: `bash -c 'source scripts/config.env; source scripts/config.env; echo $PORT'` → 8188.
  - Files: `scripts/config.env`

- [x] Task 3: `scripts/lib.sh` + three skeleton entrypoints
  - Acceptance: `log/warn/err/die`, `require_linux`, `mem_available_gib`, `top_mem_procs N`, `load_config`, `read_env_file`, pidfile `read/check/write/clear` helpers exist; each entrypoint accepts `--help`, parses known flags, and exits 0 on `--help` without touching state.
  - Verify: `./scripts/lint.sh` green; `./comfy-setup.sh --help && ./comfy-start.sh --help && ./comfy-stop.sh --help`; `bash -c 'source scripts/lib.sh; mem_available_gib'` prints a number on macOS dev and Linux.
  - Files: `scripts/lib.sh`, `comfy-setup.sh`, `comfy-start.sh`, `comfy-stop.sh`

### Checkpoint: Foundation
- [x] lint gate green; all `--help`s render; lib helpers spot-checked in a scratch shell.

## Phase 2: Setup path

- [x] Task 4: setup — environment stage (uv, venv, torch cu130, ComfyUI clone at latest stable)
  - Acceptance: installs uv to `~/.local/bin` if `command -v uv` fails; `uv venv .venv --python 3.12`; `uv pip install torch torchvision --index-url …/cu130` then `-r ComfyUI/requirements.txt`; clones ComfyUI at newest stable tag (git ls-remote sorted), records `comfyui_tag=<tag>` in `state/setup.state`; stage skips when state says done but still verifies `.venv/bin/python -c "import torch; torch.cuda.is_available()"`.
  - Verify: `bash -n`; on Spark: stage completes, re-run prints `stage env: ok (cached)`; A2 row.
  - Files: `comfy-setup.sh`

- [x] Task 5: setup — HF auth stage (`.env` prompt/verify)
  - Acceptance: loads `.env` if present else prompts (read -s, writes mode 600); verifies via `whoami-v2` and ranged HEAD (expects 206/200) on `Lightricks/LTX-2.5` gated file; 401 → re-prompt once then die with fix-it text; network error → distinct message; exports `HF_TOKEN` for later stages.
  - Verify: A1 first-run path; delete `.env`, re-run prompts; wrong token → clean error.
  - Files: `comfy-setup.sh`, `.env.example` (unchanged)

- [x] Task 6: setup — model manifest download/verify
  - Acceptance: parses `scripts/models.env` entries `hf:<repo>|<file>|<models-subdir>|<min-bytes>`; per file: present && size ≥ min → `ok (cached)` else `hf download` with resume; `--check` verifies only, exit 1 listing missing; partial-file interrupted run resumes (no duplicate transfers of complete files).
  - Verify: A3 (delete one file, re-run: exactly one download), A4 (`--check` green).
  - Files: `comfy-setup.sh`, `scripts/models.env`

- [x] Task 7: setup — IC-LoRA opt-in block
  - Acceptance: first-run (no `loras_done` in state) prompts `Download official IC-LoRAs now? [y/N]`; `LTX_WITH_LORAS=1` forces yes, `LTX_WITH_LORAS=0` forces skip silently; yes → downloads commented block of `scripts/models.env` into `loras/`; records `loras_done=1`; re-runs never re-prompt.
  - Verify: A10; prompt path + env-forced path + silent-skip path.
  - Files: `comfy-setup.sh`, `scripts/models.env`

### Checkpoint: Setup
- [x] A1–A4 + A10 logic walked; `--check` idempotent; no download restarts on complete files.

## Phase 3: Run/stop path

- [x] Task 8: `comfy-start.sh` — preflight + detached launch
  - Acceptance: already-running detection = pidfile pid alive AND cmdline contains ComfyUI `main.py` (stale pidfile cleaned with notice); disk free ≥ `DISK_WARN_GIB` else warn; memory report: available GiB vs `MEM_WARN_GIB`, on warn prints `top_mem_procs 5` table + "shut down workloads; nothing was changed", still starts; writes `state/comfy.pid` + `state/start.baseline` (pre-launch available MiB); `nohup … >state/comfy.log` with `--listen $HOST --port $PORT`; echoes URL; `--foreground` execs attached instead.
  - Verify: A5 (hog running → table printed, starts), A6 (double start no-ops, exit 0).
  - Files: `comfy-start.sh`

- [x] Task 9: `comfy-stop.sh` — graceful stop + memory verification
  - Acceptance: no pidfile/not-running → `not running`, exit 0; SIGTERM → poll up to `STOP_WAIT_S` → SIGKILL fallback; after exit polls `mem_available_gib` until ≥ baseline − 5 GiB or `--wait` expires; prints `memory released (available NN GiB)` or `still settling; top consumers:` table; never signals any pid but its own recorded one.
  - Verify: A8, A9; stale-pidfile path; kill-wait path with a stub sleeper process in a test.
  - Files: `comfy-stop.sh`

### Checkpoint: Lifecycle
- [ ] A5–A9 verified (off-Spark: stub-process tests + code review; on-Spark: full pass at T12).
  - A5/A6: `tests/test-comfy-start.sh` green; A8/A9: `tests/test-comfy-stop.sh` green; A7 on-Spark only.

## Phase 4: Publish

- [x] Task 10: README (blog-facing)
  - Acceptance: contains quickstart (3 commands), the 6-file manifest w/ sizes + repos, full 15-adapter IC-LoRA table w/ sizes, memory story (128 GB unified; ~60–80 GB during generation; 70 GiB warn threshold), disk pictures (45/60/80+ GB), troubleshooting (401 gated, disk, page-cache `available` note), license note (Apache-2 code / LTX community weights), link to spec.
  - Verify: lint docs pass (`markdownlint` optional); owner reads it once (their blog links it).
  - Files: `README.md`

- [x] Task 11: GitHub publish
  - Acceptance: `gh repo create e-landeros/comfyui-spark-ltx25 --public --source . --push`; description + topics `dgx-spark,comfyui,ltx-2,ltx-video`; `git log` contains no token values; default branch `main`.
  - Verify: repo visible logged-out; `.env` not in tree; CI-less lint run recorded in commit message.
  - Files: remote config only

- [ ] Task 12: Spark acceptance run (owner on hardware)
  - Acceptance: A1→A10 executed on the Spark; each row checked off in README acceptance section; any failure gets a fix commit + re-run before closing.
  - Verify: the A-matrix, all green, on the DGX Spark.
  - Files: `README.md` (acceptance ticks), fixes as needed

### Checkpoint: Complete
- [ ] Spec Success Criteria 1–7 mapped: 1→A2/A4, 2→A5, 3→A7, 4→A8, 5→T10 review, 6→lint gate, 7→T11 secret sweep.

## Phase 5: Hardening & DGX Spark Cluster Readiness (TDD)

- [x] Task 13: Fix HF auth prompt capture, retry `vrc` reset, `.env` chmod 600, and curl timeouts (`comfy-setup.sh`)
  - Acceptance: `prompt_hf_token` prints guidance/newlines to stderr (`>&2`) so `$token` is never polluted; handles EOF without silent `set -e` exit; `chmod 600 .env` even when overwriting; `stage_auth` resets `vrc=0` before retry so valid re-prompted token succeeds; `http_code` passes `--connect-timeout 10 --max-time 30`.
  - Verify: TDD reproduction tests in `tests/test-setup-auth.sh` (including `CURLMODE=retry` and `.venv/bin/hf` stub).
  - Files: `comfy-setup.sh`, `tests/test-setup-auth.sh`

- [x] Task 14: Fix `top_mem_procs` SIGPIPE (exit 141) under `pipefail` and `STATE_DIR` override (`scripts/lib.sh`)
  - Acceptance: `top_mem_procs` drains `ps`/`sort` without early `awk exit` so >4 KB process lists never fail with SIGPIPE 141 on Linux or Darwin; `STATE_DIR="${STATE_DIR:-$REPO_ROOT/state}"` preserves caller override; shared `pid_alive_comfy` anchored to `ComfyUI/main.py`.
  - Verify: TDD reproduction test in `tests/test-lib.sh` (>500 lines under `set -euo pipefail` and `STATE_DIR` isolation).
  - Files: `scripts/lib.sh`, `tests/test-lib.sh`

- [x] Task 15: Fix `install_torch_and_reqs`, `verify_torch`, `stage_env`, `latest_comfyui_tag`, and `check_env` (`comfy-setup.sh`)
  - Acceptance: installs `torch torchvision torchaudio` from `$TORCH_INDEX` (`cu130`) and passes `--extra-index-url "$TORCH_INDEX"` to `-r ComfyUI/requirements.txt`; `verify_torch` imports `torch`, `torchvision`, `torchaudio` and verifies CUDA wheel (`torch.version.cuda`); `stage_env` detects missing/broken/partial `ComfyUI/` (`ComfyUI/main.py` + `git rev-parse`) even when `stage_env=done`, warns on `COMFYUI_TAG` drift, and recovers `comfyui_tag`; `latest_comfyui_tag` surfaces network `die` cleanly; `check_env` finds `~/.local/bin/uv`, checks `ComfyUI/main.py` and `.venv/bin/hf`, and checks LoRAs when opted-in via state or flag.
  - Verify: TDD reproduction tests in `tests/test-setup-env.sh` (with `</dev/null` on `run_setup`).
  - Files: `comfy-setup.sh`, `tests/test-setup-env.sh`

- [x] Task 16: Host-scoped runtime state for shared-filesystem DGX Spark clusters (`scripts/lib.sh`, `comfy-start.sh`, `comfy-stop.sh`)
  - Acceptance: runtime files (`comfy.pid`, `comfy.log`, `start.baseline`) are scoped by hostname (`$STATE_DIR/$(hostname -s)/` unless `HOST_STATE_DIR` is overridden) so multiple cluster nodes sharing an NFS/Lustre repo cannot clobber each other's PIDs, baselines, or logs, or kill each other's processes.
  - Verify: TDD reproduction tests in `tests/test-comfy-start.sh` and `tests/test-comfy-stop.sh` verifying two different hostnames isolate PIDs/baselines/logs.
  - Files: `scripts/lib.sh`, `comfy-start.sh`, `comfy-stop.sh`, `tests/test-comfy-start.sh`, `tests/test-comfy-stop.sh`

- [x] Task 17: Fix `comfy-start.sh` (`df -Pk`, locale-safe memory check, startup liveness check, `LOG_KEEP` rotation, reachable URL)
  - Acceptance: `disk_free_gib` uses `df -Pk` (no wrapped NFS lines); `preflight` compares floats via `LC_ALL=C awk`; `launch` rotates `comfy.log` keeping `LOG_KEEP` files, verifies the spawned server stays alive past startup (exits non-zero with log tail if it dies immediately), and prints reachable host URL when `HOST=0.0.0.0`.
  - Verify: TDD reproduction tests in `tests/test-comfy-start.sh` (wrapped `df`, immediate-crash python stub, log rotation).
  - Files: `comfy-start.sh`, `tests/test-comfy-start.sh`

- [x] Task 18: Fix `comfy-stop.sh` memory-release polling loop and wait precision
  - Acceptance: `stop_wait_exit` uses tick-based wait instead of coarse `date +%s` `< deadline`; `report_memory` actually polls `mem_available_gib` until within 5 GiB of baseline or `--wait` expires; safe float/empty baseline handling.
  - Verify: TDD reproduction tests in `tests/test-comfy-stop.sh` (delayed memory recovery succeeds before timeout; timeout respected).
  - Files: `comfy-stop.sh`, `tests/test-comfy-stop.sh`

- [x] Task 19: Clean local `state/setup.state`, update docs (`README.md`, `docs/known-issues.md`), and run full lint + test verification
  - Acceptance: `state/setup.state` cleared of leftover test keys; `README.md` documents cluster/Slurm (`--foreground` + per-host `state/<host>/`); `scripts/lint.sh` and all `tests/test-*.sh` green.
  - Verify: `./scripts/lint.sh` + all 8 test suites.
  - Files: `README.md`, `docs/known-issues.md`, `tasks/todo.md`

- [x] Task 20: Non-technical user guardrails (`403` vs `401`, `git`/`curl`/disk pre-flight, hidden-paste hint, CUDA driver warning, README license step)
  - Acceptance: `verify_hf_token` returns distinct rc (`4`) when `whoami=200` and `resolve=403` so `stage_auth` tells the user to accept the gated repo terms on `Lightricks/LTX-2.5` without re-prompting; `comfy-setup.sh` checks `git`, `curl`, and free disk space (`>= 60 GiB` / `>= 75 GiB` with LoRAs) before downloading; `prompt_hf_token` prints a hidden-input hint; `verify_torch` warns when `torch.cuda.is_available()` is `False`; `README.md` documents accepting the gated HF license before Quickstart (without SSH instructions).
  - Verify: TDD tests in `tests/test-setup-auth.sh` and `tests/test-setup-env.sh`; `./scripts/lint.sh` and all test suites green.
  - Files: `comfy-setup.sh`, `scripts/lib.sh`, `comfy-start.sh`, `README.md`, `tests/test-setup-auth.sh`, `tests/test-setup-env.sh`, `tasks/todo.md`

- [x] Task 21: Auto-configure `allow_flagged_nodepack_install` for ComfyUI-Manager (`scripts/config.env`, `scripts/lib.sh`, `comfy-start.sh`, `comfy-setup.sh`)
  - Acceptance: `scripts/config.env` defines `ALLOW_FLAGGED_NODEPACKS:=1`; `ensure_manager_config` in `scripts/lib.sh` idempotently sets `allow_flagged_nodepack_install = true` under `[default]` in `ComfyUI/user/__manager/config.ini` (preserving existing sections/keys); `comfy-start.sh` calls it when `ENABLE_MANAGER=1` and `ALLOW_FLAGGED_NODEPACKS=1`; `comfy-setup.sh` calls it in `stage_env` when `ALLOW_FLAGGED_NODEPACKS=1`; setting `ALLOW_FLAGGED_NODEPACKS=0` or `ENABLE_MANAGER=0` skips modifying `config.ini`.
  - Verify: TDD tests in `tests/test-lib.sh` and `tests/test-comfy-start.sh`; `./scripts/lint.sh` and all test suites green.
  - Files: `scripts/config.env`, `scripts/lib.sh`, `comfy-start.sh`, `comfy-setup.sh`, `tests/test-lib.sh`, `tests/test-comfy-start.sh`, `tasks/todo.md`

## Phase 6: ComfyUI Branch Support & In-Place Updates (`spec/SPEC-comfyui-branch-update.md`)

- [x] Task 22: Branch-aware ref detection, state tracking, and `--check` (`comfy-setup.sh`, `tests/test-setup-env.sh`)
  - Acceptance: `clone_comfyui()` checks out branches (`master`) or tags (`v*`) cleanly and preserves `models/`, `user/`, and `custom_nodes/` if replacing a broken directory; `comfyui_current_ref()` resolves active branch (`symbolic-ref`) before tag (`describe`) and short SHA; `stage_env()` recovers `comfyui_tag=master` when `setup.state` is missing; `--check` passes on `master` and exits `1` when an explicit `COMFYUI_TAG` differs from the checkout.
  - Verify: `bash tests/test-setup-env.sh` passes new branch/ref tests after red-first check; `./scripts/lint.sh` green.
  - Dependencies: None
  - Files: `comfy-setup.sh`, `tests/test-setup-env.sh`

- [x] Task 23: `--update-comfyui` flag and in-place tag/branch switching (`comfy-setup.sh`, `tests/test-setup-env.sh`)
  - Acceptance: `--update-comfyui` updates a tag checkout in place to `latest_comfyui_tag()` or fast-forward pulls a branch checkout (`master`), and explicit `COMFYUI_TAG` drift switches in place (tag↔branch or tag↔tag); preserves `ComfyUI/models/`, `ComfyUI/user/`, and `ComfyUI/custom_nodes/`; fails cleanly (`die`, no `git reset --hard`) on dirty tracked files or non-fast-forward branches; re-installs `requirements.txt` and `manager_requirements.txt` with `--extra-index-url "$TORCH_INDEX"` and re-verifies CUDA torch without re-installing torch when healthy.
  - Verify: `bash tests/test-setup-env.sh` passes real-git local bare-repo update/switch tests after red-first check; `./scripts/lint.sh` green.
  - Dependencies: Task 22
  - Files: `comfy-setup.sh`, `tests/test-setup-env.sh`

- [x] Task 24: Update `--help`, `scripts/config.env`, `README.md`, and run full verification + review (`comfy-setup.sh`, `scripts/config.env`, `README.md`, `spec/`)
  - Acceptance: `comfy-setup.sh --help` documents `--update-comfyui` and `COMFYUI_TAG=<ref>` (tags and branches); `scripts/config.env` documents tags/branches while keeping `COMFYUI_TAG=""` default; `README.md` documents `--update-comfyui`, `COMFYUI_TAG`, and server restart note; `./scripts/lint.sh` and `tests/test-*.sh` green; multi-axis code review passes; delta spec marked `Status: implemented` and outcome folded into `spec/SPEC-comfyui-spark-ltx25.md`.
  - Verify: `./scripts/lint.sh` and `bash tests/test-setup-env.sh` (plus `test-lib.sh`, `test-setup-auth.sh`, `test-setup-models.sh`, `test-setup-loras.sh`, `test-comfy-start.sh`, `test-comfy-stop.sh`, `test-comfy-loras.sh`, `test-lint.sh`).
  - Dependencies: Task 23
  - Files: `comfy-setup.sh`, `scripts/config.env`, `README.md`, `spec/SPEC-comfyui-branch-update.md`, `spec/SPEC-comfyui-spark-ltx25.md`, `tasks/todo.md`

### Checkpoint: Phase 6 Complete
- [x] All acceptance criteria in `spec/SPEC-comfyui-branch-update.md` verified; lint + test suites green; review complete.
