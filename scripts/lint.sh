#!/usr/bin/env bash
# scripts/lint.sh — quality gate: shellcheck + bash -n over every *.sh in the repo.
# Exit 0 when clean (or when no *.sh exist), 1 on any failure.
# Part of Task 1 (tasks/todo.md). Run from anywhere; anchors to repo root.
set -u
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT" || exit 1

fail=0

if ! command -v shellcheck >/dev/null 2>&1; then
  echo "lint: shellcheck not found — install it, e.g.: brew install shellcheck  (debian/ubuntu: apt install shellcheck)" >&2
  fail=1
fi

sh_files=()
while IFS= read -r -d '' f; do
  sh_files+=("$f")
done < <(find . -name '*.sh' -type f -not -path './.venv/*' -not -path './ComfyUI/*' -print0 | sort -z)

if [[ ${#sh_files[@]} -eq 0 ]]; then
  echo "lint: no *.sh files; nothing to check"
  exit "$fail"
fi

for f in "${sh_files[@]}"; do
  status="ok"

  # syntax check always runs
  if ! bash -n "$f" 2>/tmp/lint.bashn.$$; then
    status="FAIL(bash -n)"
    cat /tmp/lint.bashn.$$ >&2
    fail=1
  fi
  rm -f /tmp/lint.bashn.$$

  # run shellcheck when available
  if command -v shellcheck >/dev/null 2>&1; then
    if ! shellcheck -x "$f" 2>&1; then
      status="FAIL(shellcheck) $status"
      fail=1
    fi
  fi

  echo "lint: $f $status"
done

exit "$fail"
