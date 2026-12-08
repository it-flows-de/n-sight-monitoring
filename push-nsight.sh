#!/usr/bin/env bash
# push-nsight.sh - Checks the scripts in this repo, then commits and pushes them to GitHub.
# Author:     flo.alt@it-flows.de
# Version:    1.0.0
# Usage:      ./push-nsight.sh ["Add: <text>" | "Fix: <text>"] [--dry-run] [--help]
#             Without a message it asks for one. --dry-run runs the checks only.
# Requires:   bash, git, SSH access to GitHub, the push-scriptupdate config (read only,
#             for the customer words). Run it on the development PC as a normal user.
# Exit codes: 0 ok | 1 error | 2 usage | 3 config | 5 checks failed | 6 aborted | 7 git failed

set -euo pipefail

# --- Settings ---
REMOTE="git@github.com:it-flows-de/n-sight-monitoring.git"
BRANCH="main"
CFG="${HOME}/.local/bin/push-scriptupdate.config"   # read only: CUSTOMER_PATTERNS
MAIL_SUFFIX="noreply.github.com"                    # commit mail is public in the history

# --- Exit codes ---
EXIT_OK=0
EXIT_USAGE=2
EXIT_CONFIG=3
EXIT_CHECK=5
EXIT_ABORT=6
EXIT_GIT=7

# --- Run state ---
# The working directory is the directory of this script (symlinks are resolved).
SCRIPT_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
DRY_RUN=0
MSG=""
BAD=0
STAGED=0
COMMITTED=0
CREATED_GIT=0

# Print the usage text
usage() {
    cat <<'USAGE'
Usage: push-nsight.sh ["Add: <text>" | "Fix: <text>"] [--dry-run] [--help]

Checks the scripts in this repo, then commits and pushes them to GitHub.
Without a message it asks for one (English, prefix Add: or Fix:).
  --dry-run  run all checks, change nothing
  --help     this help
USAGE
}

# Print an error and end the run with the given exit code
die() {
    local code="$1"
    shift
    printf 'STOP: %s\n' "$*" >&2
    exit "${code}"
}

# Report one problem of the checks, the run goes on so all problems show at once
problem() {
    printf '%s\n' "$*" >&2
    BAD=1
}

# Whatever ends the run before the commit: unstage, and remove a .git created by this run
cleanup() {
    if [ "${COMMITTED}" -eq 0 ]; then
        if [ "${CREATED_GIT}" -eq 1 ]; then
            rm -rf "${SCRIPT_DIR}/.git"
            echo "The local .git created by this run was removed again."
        elif [ "${STAGED}" -eq 1 ]; then
            git reset -q || true
        fi
    fi
}
trap cleanup EXIT

# Read the header version (Version: x.y.z) from stdin, empty if there is none
header_version() {
    local v
    v="$(sed -n -E 's/^(#[[:space:]]+|[[:space:]]*)Version:[[:space:]]+([0-9]+\.[0-9]+\.[0-9]+).*/\2/p')"
    printf '%s' "${v%%$'\n'*}"
}

# --- Options ---
for arg in "$@"; do
    case "${arg}" in
        --help|-h) usage; exit "${EXIT_OK}" ;;
        --dry-run) DRY_RUN=1 ;;
        -*)        usage >&2; exit "${EXIT_USAGE}" ;;
        *)         [ -z "${MSG}" ] || { usage >&2; exit "${EXIT_USAGE}"; }
                   MSG="${arg}" ;;
    esac
done

cd "${SCRIPT_DIR}"
[ -f README.md ] || die "${EXIT_USAGE}" "README.md not found in ${SCRIPT_DIR}. Run this script from the working copy of the repo."
[ -f "${CFG}" ] || die "${EXIT_CONFIG}" "Customer word config not found: ${CFG}"

# Commit message: from the argument or asked, English with prefix
if [ "${DRY_RUN}" -eq 0 ]; then
    if [ -z "${MSG}" ]; then
        read -e -r -i "Add: " -p "Commit message: " MSG
    fi
    [[ "${MSG}" =~ ^(Add|Fix):[[:space:]]*[^[:space:]] ]] \
        || die "${EXIT_USAGE}" "The message needs the prefix 'Add:' or 'Fix:' and a text."
fi

# --- Repo and remote: the first run creates the repo, otherwise it must fit ---
if [ ! -d .git ]; then
    git init -q -b "${BRANCH}" || die "${EXIT_GIT}" "git init failed."
    CREATED_GIT=1
    git remote add origin "${REMOTE}" || die "${EXIT_GIT}" "git remote add failed."
    echo "New local repo created, origin = ${REMOTE}"
fi
[ "$(git remote get-url origin 2>/dev/null || true)" = "${REMOTE}" ] \
    || die "${EXIT_CHECK}" "origin is not ${REMOTE}"
cur_branch="$(git symbolic-ref --short HEAD 2>/dev/null || true)"
[ "${cur_branch}" = "${BRANCH}" ] || die "${EXIT_CHECK}" "Branch is '${cur_branch}', expected ${BRANCH}."
mail="$(git config --get user.email || true)"
[[ "${mail}" == *"${MAIL_SUFFIX}" ]] \
    || die "${EXIT_CHECK}" "Commit mail '${mail}' is not a GitHub noreply address (the mail is public in the history)."
git fetch -q origin || die "${EXIT_GIT}" "git fetch failed (SSH key or network?)."
if git rev-parse -q --verify "origin/${BRANCH}" >/dev/null; then
    git rev-parse -q --verify HEAD >/dev/null \
        || die "${EXIT_CHECK}" "GitHub already has commits. Clone the repo instead of creating a new local one."
    [ "$(git rev-list --count "HEAD..origin/${BRANCH}")" -eq 0 ] \
        || die "${EXIT_CHECK}" "origin/${BRANCH} has newer commits. Run git pull first."
fi

# --- Stage everything, then look at what would be committed ---
chmod +x ./*.sh 2>/dev/null || true
git add -A
STAGED=1
mapfile -t all < <(git diff --cached --name-only)
mapfile -t files < <(git diff --cached --name-only --diff-filter=AM)
[ "${#all[@]}" -gt 0 ] || { echo "Nothing to commit."; exit "${EXIT_OK}"; }

# Only flat *.sh, *.ps1, README.md and .gitignore belong in this repo
for f in "${all[@]}"; do
    case "${f}" in
        */*) problem "Not flat: ${f}" ;;
        *.sh|*.ps1|README.md|.gitignore) ;;
        *) problem "Unexpected file: ${f}" ;;
    esac
done

# Customer words from the push-scriptupdate config (read only)
mapfile -t pats < <(bash -c 'source "$1" >/dev/null 2>&1; printf "%s\n" "${CUSTOMER_PATTERNS[@]}"' _ "${CFG}")
for p in "${pats[@]}"; do
    [ -n "${p}" ] || continue
    for f in "${files[@]}"; do
        grep -i -n -F -- "${p}" "${f}" && problem "  ^ customer word '${p}' in ${f}"
    done
    grep -qi -F -- "${p}" <<< "${MSG}" && problem "Customer word '${p}' in the commit message"
done

# Scripts: ASCII, LF, header version, README entry, syntax
for f in "${files[@]}"; do
    case "${f}" in *.sh|*.ps1) ;; *) continue ;; esac
    LC_ALL=C grep -nP '[^\x00-\x7F]' "${f}" && problem "  ^ non-ASCII in ${f}"
    grep -q $'\r' "${f}" && problem "CRLF line endings in ${f}"
    ver="$(header_version < "${f}")"
    [ -n "${ver}" ] || problem "No 'Version: x.y.z' in the header of ${f}"
    # Compared with what is on GitHub (not with unpushed local commits)
    if git cat-file -e "origin/${BRANCH}:${f}" 2>/dev/null; then
        # Same content as on GitHub (e.g. only the file mode differs): no new version needed
        if ! git show "origin/${BRANCH}:${f}" | cmp -s - "${f}"; then
            old="$(git show "origin/${BRANCH}:${f}" | header_version)"
            [ "${ver}" != "${old}" ] || problem "Version of ${f} is still ${ver} (as on GitHub), raise it"
        fi
    fi
    grep -qF -- "${f}" README.md || problem "${f} is not mentioned in README.md"
    case "${f}" in
        *.sh)
            bash -n "${f}" || problem "Syntax error in ${f}"
            if command -v shellcheck >/dev/null; then
                shellcheck -S warning "${f}" || problem "shellcheck reports problems in ${f}"
            fi
            ;;
        *.ps1)
            if command -v pwsh >/dev/null; then
                NSF="${f}" pwsh -NoProfile -Command '$e=$null; [void][System.Management.Automation.Language.Parser]::ParseFile($env:NSF,[ref]$null,[ref]$e); if ($e) { $e | ForEach-Object { $_.Message }; exit 1 }' \
                    || problem "Syntax error in ${f}"
            else
                echo "Note: no pwsh here, syntax of ${f} not checked (test it on Windows)"
            fi
            ;;
    esac
done
[ "${BAD}" -eq 0 ] || die "${EXIT_CHECK}" "Checks failed (see above), nothing was committed."
echo "Checks: ok"

if [ "${DRY_RUN}" -eq 1 ]; then
    echo "Dry run: nothing was committed."
    exit "${EXIT_OK}"
fi

# --- Last look, then commit and push ---
echo
git status --short
echo
read -r -p "Commit '${MSG}' and push to ${REMOTE}? [Y/n] " ans
case "${ans,,}" in
    ""|y|yes) ;;
    *) die "${EXIT_ABORT}" "Aborted, nothing was committed." ;;
esac
git commit -q -m "${MSG}" || die "${EXIT_GIT}" "git commit failed."
COMMITTED=1
git push -u origin "${BRANCH}" \
    || die "${EXIT_GIT}" "git push failed. The commit exists locally. Fix the cause and run: git push -u origin ${BRANCH}"
echo
git log --oneline -3
git status -sb | head -n 1
