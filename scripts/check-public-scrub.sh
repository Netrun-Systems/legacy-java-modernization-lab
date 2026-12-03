#!/usr/bin/env bash
# Pre-push scrub check for a public repository. Read-only.
#
# Scans the tracked tree, tracked file paths and every commit message on all
# refs for:
#   1. Site-specific terms listed in a git-ignored denylist file (ERE, one per
#      line, '#' comments and blank lines skipped, matched case-insensitively).
#   2. Built-in generic leaks: PEM private-key headers, tracked key files
#      (cosign.key, *.key, *.pem), AWS access-key-id shapes, and RFC1918
#      addresses outside the documented example range 10.0.0.0/24.
#
# Hits are reported as file:line, path or commit id only. The matched text is
# never printed, so the output is safe to paste into a public CI log.
#
# Usage: scripts/check-public-scrub.sh [--denylist FILE] [--no-denylist]
#   Denylist default: $PUBLIC_SCRUB_DENYLIST, else <repo root>/.public-scrub-denylist
#
# Exit: 0 clean, 1 one or more hits, 2 usage/setup error (including a missing
#       denylist without --no-denylist).
set -euo pipefail

usage() {
  sed -n '2,20p' "$0" | sed 's/^# \{0,1\}//'
}

DENYLIST="${PUBLIC_SCRUB_DENYLIST:-}"
USE_DENYLIST=1

while [[ $# -gt 0 ]]; do
  case "$1" in
    --denylist)
      [[ $# -ge 2 ]] || { echo "ERROR: --denylist needs a file argument" >&2; exit 2; }
      DENYLIST="$2"; shift 2 ;;
    --no-denylist) USE_DENYLIST=0; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "ERROR: unknown argument: $1" >&2; usage >&2; exit 2 ;;
  esac
done

ROOT=$(git rev-parse --show-toplevel 2>/dev/null) || {
  echo "ERROR: not inside a git work tree" >&2; exit 2; }
cd "${ROOT}"

TMP=$(mktemp -d)
trap 'rm -rf "${TMP}"' EXIT
LOC_FILE="${TMP}/loc"
HITS=0

# check NAME: prints each location in LOC_FILE and counts the check as failed
# when there is at least one. Called directly (never in a pipeline) so that the
# HITS counter is not lost in a subshell.
check() {
  local NAME="$1" LOC FOUND=0
  while IFS= read -r LOC; do
    [[ -n "${LOC}" ]] || continue
    printf "  HIT  %-16s %s\n" "${NAME}" "${LOC}"
    FOUND=1
  done < "${LOC_FILE}"
  if [[ ${FOUND} -eq 1 ]]; then
    HITS=$((HITS + 1))
  fi
}

# Exit 1 from grep means "no match"; anything above that is a real error.
fail_on_grep_error() {
  if [[ $1 -gt 1 ]]; then
    echo "ERROR: $2 failed (exit $1); check the patterns" >&2
    exit 2
  fi
}

# grep_tree ARGS...: writes file:line of tree matches to LOC_FILE (text dropped).
grep_tree() {
  local RC=0
  git grep -n -I "$@" > "${TMP}/grep.out" 2>/dev/null || RC=$?
  fail_on_grep_error "${RC}" "git grep"
  cut -d: -f1,2 < "${TMP}/grep.out" > "${LOC_FILE}"
}

# grep_paths ARGS...: writes "path <file>" for matching tracked paths to LOC_FILE.
grep_paths() {
  local RC=0
  git ls-files > "${TMP}/files"
  grep "$@" "${TMP}/files" > "${TMP}/paths.out" 2>/dev/null || RC=$?
  fail_on_grep_error "${RC}" "grep over tracked paths"
  sed 's/^/path /' "${TMP}/paths.out" > "${LOC_FILE}"
}

# Every commit message line on all refs, as "<sha>:<n>:<text>".
MESSAGES="${TMP}/messages.txt"
git log --all --format=%H | while IFS= read -r SHA; do
  git log -1 --format=%B "${SHA}" | tr -d '\r' | awk -v sha="${SHA}" '{ print sha ":" NR ":" $0 }'
done > "${MESSAGES}"

# Patterns run against the message text alone, so they never match a sha.
cut -d: -f3- < "${MESSAGES}" > "${TMP}/msg-text.txt"
cut -d: -f1 < "${MESSAGES}" > "${TMP}/msg-sha.txt"

# grep_messages ARGS...: writes "commit <sha>" (once per commit) to LOC_FILE.
grep_messages() {
  local RC=0
  grep -n "$@" "${TMP}/msg-text.txt" > "${TMP}/msg.out" 2>/dev/null || RC=$?
  fail_on_grep_error "${RC}" "grep over commit messages"
  # An empty match list would make the NR == FNR lookup below match every line.
  if [[ ! -s "${TMP}/msg.out" ]]; then
    : > "${LOC_FILE}"
    return 0
  fi
  cut -d: -f1 < "${TMP}/msg.out" \
    | awk 'NR == FNR { want[$1] = 1; next } FNR in want { print "commit " $0 }' - "${TMP}/msg-sha.txt" \
    | sort -u > "${LOC_FILE}"
}

echo "Public scrub check: ${ROOT}"

# --- 1. Denylist -------------------------------------------------------------
if [[ ${USE_DENYLIST} -eq 1 ]]; then
  DENYLIST="${DENYLIST:-${ROOT}/.public-scrub-denylist}"
  if [[ ! -f "${DENYLIST}" ]]; then
    echo "ERROR: denylist not found: ${DENYLIST}" >&2
    echo "       Create it (git-ignored, one ERE per line) or pass --no-denylist explicitly." >&2
    exit 2
  fi
  PATTERNS="${TMP}/patterns"
  tr -d '\r' < "${DENYLIST}" | { grep -vE '^[[:space:]]*(#|$)' || true; } > "${PATTERNS}"
  if [[ ! -s "${PATTERNS}" ]]; then
    echo "ERROR: denylist has no patterns: ${DENYLIST}" >&2
    exit 2
  fi
  echo "  denylist: $(wc -l < "${PATTERNS}" | tr -d ' ') pattern(s)"

  grep_tree -i -E -f "${PATTERNS}";     check "denylist-file"
  grep_paths -i -E -f "${PATTERNS}";    check "denylist-path"
  grep_messages -i -E -f "${PATTERNS}"; check "denylist-commit"
else
  echo "  denylist: skipped (--no-denylist)"
fi

# --- 2. Generic checks -------------------------------------------------------
# PEM private-key header, any flavour (RSA, EC, OPENSSH, ENCRYPTED, plain).
PEM_ERE='-{5}BEGIN ([A-Z0-9]+ )*PRIVATE KEY-{5}'
AWS_ERE='AKIA[0-9A-Z]{16}'
KEYFILE_ERE='(^|/)cosign\.key$|\.key$|\.pem$'

grep_tree -E -e "${PEM_ERE}";     check "pem-key"
grep_messages -E -e "${PEM_ERE}"; check "pem-key-commit"
grep_paths -E -e "${KEYFILE_ERE}"; check "key-file"
grep_tree -E -e "${AWS_ERE}";     check "aws-key-id"
grep_messages -E -e "${AWS_ERE}"; check "aws-key-commit"

# RFC1918. A loose pass finds candidates; awk then enforces octet boundaries and
# skips (a) the documented example range 10.0.0.0/24 and (b) four-part version
# strings that only look like 10.x addresses ("<product> 10.x.y.z",
# "<name>-10.x.y.z-<build>").
OCT='[0-9][0-9]?[0-9]?'
RFC_ERE="10\\.${OCT}\\.${OCT}\\.${OCT}|172\\.(1[6-9]|2[0-9]|3[01])\\.${OCT}\\.${OCT}|192\\.168\\.${OCT}\\.${OCT}"
export SCRUB_RFC_ERE="${RFC_ERE}"

# rfc1918_filter PREFIX KEEPLINE: stdin "<loc>:<n>:<text>", stdout real hits.
rfc1918_filter() {
  awk -v prefix="$1" -v keepline="$2" '
    BEGIN { re = ENVIRON["SCRUB_RFC_ERE"] }
    {
      i = index($0, ":"); loc = substr($0, 1, i - 1); rest = substr($0, i + 1)
      j = index(rest, ":"); ln = substr(rest, 1, j - 1); s = substr(rest, j + 1)
      full = s; off = 0; hit = 0
      while (match(s, re)) {
        ip = substr(s, RSTART, RLENGTH)
        pre = substr(full, 1, off + RSTART - 1)
        post = substr(s, RSTART + RLENGTH)
        off += RSTART + RLENGTH - 1
        s = post
        if (pre ~ /[0-9.]$/) continue
        if (post ~ /^[.]?[0-9]/) continue
        if (ip ~ /^10[.]0[.]0[.]/) continue
        if (ip ~ /^10[.]/) {
          if (pre ~ /-$/ || post ~ /^-/) continue
          if (tolower(pre) ~ /(^|[^a-z])(v|ver|version|release|build|enterprise|forwarders?|splunk|uf) ?$/) continue
        }
        hit = 1
      }
      if (hit) print prefix loc (keepline ? ":" ln : "")
    }'
}

RC=0
git grep -n -I -E -e "${RFC_ERE}" > "${TMP}/rfc.out" 2>/dev/null || RC=$?
fail_on_grep_error "${RC}" "git grep"
rfc1918_filter "" 1 < "${TMP}/rfc.out" > "${LOC_FILE}"; check "rfc1918"
rfc1918_filter "commit " 0 < "${MESSAGES}" | sort -u > "${LOC_FILE}"; check "rfc1918-commit"

echo
if [[ ${HITS} -gt 0 ]]; then
  echo "FAIL: ${HITS} check(s) reported hits. Matched text is not printed; inspect the locations above."
  exit 1
fi
echo "PASS: no hits."
exit 0
