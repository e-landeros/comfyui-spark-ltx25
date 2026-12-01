#!/usr/bin/env bash
# Test harness for scripts/lint.sh — run: bash tests/test-lint.sh
# Acceptance criteria from tasks/todo.md Task 1, as executable checks.
set -u
cd "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)" || exit 1
pass=0; fail=0
ok()   { echo "ok  - $1"; pass=$((pass+1)); }
bad()  { echo "FAIL- $1"; fail=$((fail+1)); }
REPO="$PWD"
LINT="$REPO/scripts/lint.sh"

# make_repo <dest>: bare copy of tracked repo files so lint.sh has a tree to anchor to.
# lint.sh itself is always installed into the sandbox, even in the no-*.sh case
# (a repo without lint.sh can't run its own gate; the 'no scripts' acceptance row
# refers to zero lintable targets, not a missing gate).
make_repo() {
  rm -rf "$1"; mkdir -p "$1/scripts"
  cp "$REPO/scripts/lint.sh" "$1/scripts/lint.sh"
  (cd "$REPO" && git ls-files -z) | (cd "$1" && while IFS= read -r -d '' f; do
    [[ $f = scripts/lint.sh ]] && continue
    mkdir -p "$(dirname "$f")"; cp "$REPO/$f" "$f"; done)
}

# lint_clean/lint_status helpers: run lint.sh inside a sandbox repo
lint_status() { (cd "$1" && bash "$1/scripts/lint.sh" >/dev/null 2>&1); echo $?; }

# 1. lint.sh exists and is executable in the real repo
if [[ -x scripts/lint.sh ]]; then ok "lint.sh executable"; else bad "lint.sh executable"; fi

# 2. exit 0 on a repo tree with no *.sh
d="$(mktemp -d)"; make_repo "$d"
find "$d" -name '*.sh' -not -path "$d/scripts/lint.sh" -delete
if [[ "$(lint_status "$d")" = 0 ]]; then ok "exit 0 on repo with no *.sh"; else bad "exit 0 on repo with no *.sh"; fi

# 3. exit 0 when all repo scripts are clean
d2="$(mktemp -d)"; make_repo "$d2"
printf '#!/usr/bin/env bash\necho hi\n' > "$d2/extra.sh"
if [[ "$(lint_status "$d2")" = 0 ]]; then ok "exit 0 on clean scripts"; else bad "exit 0 on clean scripts"; fi

# 4. non-zero on a syntax error in a repo script
d3="$(mktemp -d)"; make_repo "$d3"
printf 'if true; then\n' > "$d3/broken.sh"
if [[ "$(lint_status "$d3")" != 0 ]]; then ok "non-zero on syntax error"; else bad "non-zero on syntax error"; fi

# 5. non-zero on a shellcheck violation (SC2034 unused var in shellcheck 0.11)
d4="$(mktemp -d)"; make_repo "$d4"
printf '#!/usr/bin/env bash\nx=1\n' > "$d4/unused.sh"
if [[ "$(lint_status "$d4")" != 0 ]]; then ok "non-zero on shellcheck violation"; else bad "non-zero on shellcheck violation"; fi

# 6. real repo currently passes its own gate
if bash "$LINT" >/dev/null 2>&1; then ok "real repo passes lint"; else bad "real repo passes lint"; fi

# 7. .env.example contains only HF_TOKEN=
if [[ -f .env.example ]]; then
  if grep -qx 'HF_TOKEN=' .env.example; then ok ".env.example has HF_TOKEN="; else bad ".env.example has HF_TOKEN="; fi
  extra="$(grep -v -E '^(#|$)' .env.example | grep -c -v '^HF_TOKEN=$' || true)"
  if [[ "$extra" = 0 ]]; then ok ".env.example has no other assignments"; else bad ".env.example has no other assignments ($extra)"; fi
else
  bad ".env.example exists"
fi

# 8. .gitignore covers required paths (pattern + effective via git)
for pat in '^\.env$' '^\.venv/$' '^ComfyUI/$' '^state/'; do
  if grep -qE "$pat" .gitignore; then ok ".gitignore: /$pat/"; else bad ".gitignore: /$pat/"; fi
done
ignored=1
for p in .env .venv/x ComfyUI/x state/x docs/intent/x; do
  git check-ignore -q "$p" || ignored=0
done
if [[ $ignored = 1 ]]; then ok ".gitignore actually ignores (git check-ignore)"; else bad ".gitignore actually ignores"; fi

# 9. state/.gitkeep and LICENSE exist
if [[ -f state/.gitkeep ]]; then ok "state/.gitkeep exists"; else bad "state/.gitkeep exists"; fi
if [[ -f LICENSE ]]; then ok "LICENSE exists"; else bad "LICENSE exists"; fi

echo
echo "pass=$pass fail=$fail"
[[ $fail -eq 0 ]]
