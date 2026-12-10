# Spec Delta: ComfyUI Branch Support & In-Place Updates

Status: implemented
Base spec: [SPEC-comfyui-spark-ltx25.md](SPEC-comfyui-spark-ltx25.md)

## Objective

Enable `comfy-setup.sh` to install, switch to, and update `ComfyUI/` on git branches (specifically `master`, which provides newer built-in nodes such as `Ideogram46MagicPrompt`) as well as release tags (`vX.Y[.Z]`), while preserving `ComfyUI/models/`, `ComfyUI/user/`, `ComfyUI/custom_nodes/`, and the CUDA `cu130` PyTorch installation.

## Assumptions

1. Existing `ComfyUI/` checkouts are updated **in place** via `git` (`fetch` + branch/tag checkout + fast-forward pull), never by deleting and re-cloning `ComfyUI/`.
2. Untracked and git-ignored user directories inside `ComfyUI/` (`models/`, `user/`, `custom_nodes/`, `input/`, `output/`) must remain untouched during both updates and `clone_comfyui()` recovery.
3. If `ComfyUI/` has uncommitted changes to git-tracked files or non-fast-forward local commits, `comfy-setup.sh` fails cleanly (`die`) rather than discarding local state (no `git reset --hard`).
4. Re-installing Python requirements after an update/switch installs `ComfyUI/requirements.txt` and `ComfyUI/manager_requirements.txt` (when present) using `uv pip install --extra-index-url "$TORCH_INDEX"` so `cu130` PyTorch wheels are preserved, and skips reinstalling `torch torchvision torchaudio` unless `verify_torch` fails.
5. This delta covers `comfy-setup.sh`, `scripts/config.env` (docs/comments or default if approved), `README.md`, and `tests/test-setup-env.sh` (`comfy-start.sh`, `comfy-stop.sh`, `comfy-loras.sh`, and `scripts/models.env` do not change).

## Current Behavior

Per [SPEC-comfyui-spark-ltx25.md](SPEC-comfyui-spark-ltx25.md) (`## Tech Stack`, `## Commands`, `## Boundaries`) and `comfy-setup.sh`:

- `latest_comfyui_tag()` queries `git ls-remote --tags --refs` and selects only `vX.Y[.Z]` tags via `sort -V | tail -1`.
- `clone_comfyui()` clones into `ComfyUI.tmp.$$`, runs `git -C "$tmp" checkout --quiet "$tag"` (note: the current tree already omits `tags/$tag`, though it only preserves `ComfyUI/models/` when swapping over an existing `ComfyUI/` directory and wipes `user/`/`custom_nodes/`).
- When `ComfyUI/` already exists and `stage_env=done` in `state/setup.state`, `stage_env()` skips git operations completely. If `COMFYUI_TAG` differs from `state_get comfyui_tag`, it only emits a warning (`remove ComfyUI/ or checkout manually to switch`).
- When `comfyui_tag` is absent from `state/setup.state`, `stage_env()` recovers it solely with `git describe --tags --exact-match`, which returns empty on `master` or any untagged branch commit.
- There is no `--update-comfyui` flag in `comfy-setup.sh` or its `--help` output.
- `check_env()` checks `comfyui_checkout_ok` (`main.py`, `requirements.txt`, `git rev-parse --is-inside-work-tree`) and does not validate or record branch state.

## New Behavior

1. **Branch and tag ref resolution (`clone_comfyui()` & helpers):**
   - `clone_comfyui()` supports both branches (e.g. `master`) and release tags (e.g. `v0.47.0`), checking out branches cleanly as local tracking branches and tags cleanly without hardcoding `tags/$ref`.
   - `latest_comfyui_tag()` continues to resolve the newest `vX.Y[.Z]` tag when a stable tag is requested/defaulted.
   - If `clone_comfyui()` ever swaps over a broken partial `ComfyUI/` directory, preserve `models/`, `user/`, and `custom_nodes/` (not only `models/`).

2. **`--update-comfyui` flag & `COMFYUI_TAG` ref switching in `stage_env()`:**
   - Add `--update-comfyui` CLI option to `comfy-setup.sh`.
   - When `ComfyUI/` already exists and either `--update-comfyui` is passed OR an explicitly requested `COMFYUI_TAG` differs from the checkout's current ref:
     - Fetch `origin` quietly for the target (`git -C ComfyUI fetch --tags --force origin` for tags, or `git -C ComfyUI fetch origin "$target" --tags` for a branch) so updates stay focused on releases/target branch.
     - Target ref resolution: use `COMFYUI_TAG` if non-empty; otherwise when `--update-comfyui` is passed with empty `COMFYUI_TAG`, update the current branch if on a branch (e.g. `master`), or resolve `latest_comfyui_tag()` (`v*` release tag) if currently on a tag/detached HEAD.
     - If target is a branch (e.g. `master` exists on `origin/master`), switch to it (creating/tracking `origin/<branch>` if needed) and fast-forward merge/pull (`--ff-only`); fail cleanly if working tree or branch cannot fast-forward.
     - If target is a tag (or non-branch ref), check out the requested tag cleanly.
     - Never delete or overwrite `ComfyUI/models/`, `ComfyUI/user/`, or `ComfyUI/custom_nodes/`.
     - Re-install `ComfyUI/requirements.txt` and (if present) `ComfyUI/manager_requirements.txt` with `uv pip install --python "$py" -r ... --extra-index-url "$TORCH_INDEX"`, then run `verify_torch` (repairing torch from `$TORCH_INDEX` if `verify_torch` fails).
     - Record the updated ref cleanly in `state/setup.state` under `comfyui_tag`.

3. **Branch-aware state tracking & `--check`:**
   - Resolve current checkout ref cleanly in order: active branch name (`git symbolic-ref --short HEAD`, e.g. `master`), else exact tag (`git describe --tags --exact-match`), else short commit SHA (`git rev-parse --short HEAD`).
   - Record that ref in `state/setup.state` (`comfyui_tag`) whenever `clone_comfyui()`, an update/switch, or state recovery runs.
   - `comfy-setup.sh --check` passes on both `v*` tags and branches like `master` (exits 0 when checkout, venv/CUDA torch, and models are healthy), and exits 1 with a clear mismatch message if `COMFYUI_TAG=<ref>` is explicitly set and does not match the checkout's current ref.

4. **CLI help, configuration docs, README, and tests:**
   - Update `usage()` (`--help`) in `comfy-setup.sh` and comments in `scripts/config.env` to document `--update-comfyui` and branch/tag `COMFYUI_TAG` values (including `COMFYUI_TAG=master`).
   - Update `README.md` with `--update-comfyui` and `COMFYUI_TAG=master` usage (and restarting ComfyUI if running).
   - Add TDD tests in `tests/test-setup-env.sh` covering: fresh clone at `COMFYUI_TAG=master`, state recovery on `master`, `--check` on `master`, `--update-comfyui` fast-forward pull on `master`, switching `v*` tag -> `master` and `master` -> `v*` tag without touching `models/`/`user/`/`custom_nodes/`, requirements reinstall using `--extra-index-url "$TORCH_INDEX"`, and non-fast-forward/dirty failure safety.

## Success Criteria

1. Fresh setup with `COMFYUI_TAG=master ./comfy-setup.sh` clones `ComfyUI/` onto `master`, records `master` in `state/setup.state`, installs cu130 torch + requirements, and exits 0.
2. Existing tag checkout (`v0.47.0`) switched via `COMFYUI_TAG=master ./comfy-setup.sh` (with or without `--update-comfyui`) fetches `origin`, checks out and fast-forward pulls `master`, updates state to `master`, re-installs `requirements.txt` + `manager_requirements.txt` with `--extra-index-url "$TORCH_INDEX"`, and leaves `ComfyUI/models/`, `ComfyUI/user/`, and `ComfyUI/custom_nodes/` intact.
3. Running `./comfy-setup.sh --update-comfyui` on an existing `master` checkout fast-forward pulls `origin/master`, re-installs requirements with `--extra-index-url "$TORCH_INDEX"`, and preserves `models/`, `user/`, and `custom_nodes/`.
4. Deleting `state/setup.state` and re-running `./comfy-setup.sh` (or `--check`) on a `master` checkout detects `master` cleanly and exits 0 (`--check` mutates no state and runs no network/git write commands).
5. Existing `vX.Y[.Z]` tag behavior (default newest tag resolution, `COMFYUI_TAG=v0.46.4` pinning, cached no-op re-runs without `--update-comfyui` when ref matches) continues to pass all existing tests.
6. `./scripts/lint.sh` (`shellcheck -x` + `bash -n`) and all `tests/test-*.sh` suites pass without regressions.

## Boundaries

Inherits all boundaries from [SPEC-comfyui-spark-ltx25.md](SPEC-comfyui-spark-ltx25.md), with these deltas:

- **Always:** update existing `ComfyUI/` checkouts in place using fast-forward-safe git operations; preserve `ComfyUI/models/`, `ComfyUI/user/`, and `ComfyUI/custom_nodes/`; use `--extra-index-url "$TORCH_INDEX"` whenever installing ComfyUI Python requirements.
- **Ask first:** changing the default `COMFYUI_TAG` in `scripts/config.env` from newest stable tag to `master` (Q1 below).
- **Never:** run `git reset --hard` or `git clean` on `ComfyUI/`; delete `ComfyUI/user/` or `ComfyUI/custom_nodes/`; overwrite `cu130` PyTorch with CPU wheels during requirement reinstalls.

## Out of Scope (Deferred)

- Auto-restarting a live ComfyUI server after `--update-comfyui` (users run `./comfy-stop.sh && ./comfy-start.sh`).
- Automatic custom-node (`ComfyUI/custom_nodes/*`) git updates.
- Non-ComfyUI model manifest changes.

## Resolved Decisions

1. **Default `COMFYUI_TAG` in `scripts/config.env`:** Remains `""` by default (resolves newest controlled `vX.Y[.Z]` release tag, e.g. `v0.48.0`); `COMFYUI_TAG=master` (or any specific tag/branch) is opt-in.
2. **`--update-comfyui` without `COMFYUI_TAG`:** Updates to `latest_comfyui_tag()` when currently on a `v*` tag/detached HEAD, or fast-forward pulls the active branch when already on a branch (e.g. `master`).
3. **State key name in `state/setup.state`:** Keep `comfyui_tag` (storing `"v0.48.0"`, `"master"`, etc.) for backwards compatibility with existing installs and `tests/test-setup-env.sh`.
4. **`--check` when `COMFYUI_TAG` is explicitly set:** Plain `./comfy-setup.sh --check` passes on both `v*` tags and `master`; when `COMFYUI_TAG=<ref>` is explicitly set and differs from the checkout's current ref, `--check` exits `1` reporting the mismatch.
5. **`tasks/todo.md` tracking:** Append new tasks in place without modifying the existing unchecked V1 items.
