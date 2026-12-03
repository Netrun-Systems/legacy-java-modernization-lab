#!/usr/bin/env bash
# Tests for scripts/check-public-scrub.sh. Each case builds a throwaway git repo
# under mktemp and uses only fake terms ("acmepay"). Sensitive-looking fixtures
# (PEM header, private addresses, key ids) are assembled from pieces at run time
# so this file never trips the scrub check itself.
set -euo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
SCRIPT="${HERE}/../scripts/check-public-scrub.sh"
WORK=$(mktemp -d)
trap 'rm -rf "${WORK}"' EXIT

PASS=0
FAIL=0
FAKE_TERM="acmepay"
PEM_HEADER="-----BEGIN RSA PRIV""ATE KEY-----"
LAN_ADDR="192.168"".55.20"
AWS_ID="AKIA""ABCDEFGHIJKLMNOP"

# new_repo NAME: creates an empty repo with a clean first commit, prints its path.
new_repo() {
  local DIR="${WORK}/$1"
  mkdir -p "${DIR}"
  git -C "${DIR}" init -q
  git -C "${DIR}" config user.email "test@example.com"
  git -C "${DIR}" config user.name "scrub test"
  git -C "${DIR}" config core.autocrlf false
  printf 'gateway=10.0.0.1\nhello world\n' > "${DIR}/README.md"
  git -C "${DIR}" add README.md
  git -C "${DIR}" commit -q -m "initial commit"
  printf '# fake denylist\n\n%s\n' "${FAKE_TERM}" > "${WORK}/$1.denylist"
  echo "${DIR}"
}

# commit_file REPO FILE CONTENT [MESSAGE]
commit_file() {
  printf '%s\n' "$3" > "$1/$2"
  git -C "$1" add "$2"
  git -C "$1" commit -q -m "${4:-add $2}"
}

# expect NAME WANT_EXIT REPO ARGS...: runs the script inside REPO.
expect() {
  local NAME="$1" WANT="$2" REPO="$3" GOT=0
  shift 3
  (cd "${REPO}" && bash "${SCRIPT}" "$@") > "${WORK}/out.txt" 2>&1 || GOT=$?
  if [[ "${GOT}" == "${WANT}" ]]; then
    printf "  PASS  %-48s exit %s\n" "${NAME}" "${GOT}"
    PASS=$((PASS + 1))
  else
    printf "  FAIL  %-48s exit %s (expected %s)\n" "${NAME}" "${GOT}" "${WANT}"
    sed 's/^/        | /' "${WORK}/out.txt"
    FAIL=$((FAIL + 1))
  fi
}

# expect_no_echo NAME: the last run's output must not contain the fake term.
expect_no_echo() {
  if grep -qi "${FAKE_TERM}" "${WORK}/out.txt"; then
    printf "  FAIL  %-48s matched term echoed\n" "$1"
    FAIL=$((FAIL + 1))
  else
    printf "  PASS  %-48s term not echoed\n" "$1"
    PASS=$((PASS + 1))
  fi
}

echo "check-public-scrub.sh tests"

R=$(new_repo clean)
expect "clean repo exits 0" 0 "${R}" --denylist "${WORK}/clean.denylist"

R=$(new_repo term_in_file)
commit_file "${R}" notes.txt "migrated the ${FAKE_TERM} billing app"
expect "denylisted term in a file exits 1" 1 "${R}" --denylist "${WORK}/term_in_file.denylist"
expect_no_echo "denylisted term in a file"
grep -q "notes.txt:1" "${WORK}/out.txt" && printf "  PASS  %-48s\n" "hit reported as file:line" \
  && PASS=$((PASS + 1)) || { printf "  FAIL  %-48s\n" "hit reported as file:line"; FAIL=$((FAIL + 1)); }

R=$(new_repo term_in_message)
commit_file "${R}" other.txt "nothing to see" "port the ${FAKE_TERM} service"
expect "denylisted term in a commit message exits 1" 1 "${R}" --denylist "${WORK}/term_in_message.denylist"
expect_no_echo "denylisted term in a commit message"

R=$(new_repo term_on_other_ref)
git -C "${R}" checkout -q -b side
commit_file "${R}" side.txt "nothing to see" "side work for ${FAKE_TERM}"
git -C "${R}" checkout -q -
expect "denylisted term in a message on another ref exits 1" 1 "${R}" --denylist "${WORK}/term_on_other_ref.denylist"

R=$(new_repo default_denylist)
cp "${WORK}/default_denylist.denylist" "${R}/.public-scrub-denylist"
commit_file "${R}" notes.txt "${FAKE_TERM}"
expect "default root denylist is used" 1 "${R}"

R=$(new_repo missing_denylist)
expect "missing denylist exits 2" 2 "${R}"
expect "missing --denylist path exits 2" 2 "${R}" --denylist "${WORK}/does-not-exist"

R=$(new_repo empty_denylist)
printf '# only a comment\n\n' > "${WORK}/empty.denylist"
expect "denylist with no patterns exits 2" 2 "${R}" --denylist "${WORK}/empty.denylist"

R=$(new_repo no_denylist)
expect "--no-denylist on a clean repo exits 0" 0 "${R}" --no-denylist

R=$(new_repo pem)
commit_file "${R}" id_rsa.txt "${PEM_HEADER}"
expect "PEM private-key header exits 1" 1 "${R}" --no-denylist

R=$(new_repo keyfile)
commit_file "${R}" cosign.key "not really a key"
expect "tracked cosign.key exits 1" 1 "${R}" --no-denylist

R=$(new_repo aws)
commit_file "${R}" config.txt "key_id=${AWS_ID}"
expect "AWS access-key-id shape exits 1" 1 "${R}" --no-denylist

R=$(new_repo lan)
commit_file "${R}" hosts.txt "db ${LAN_ADDR}"
expect "192.168.x.x address exits 1" 1 "${R}" --no-denylist
grep -q "55\\.20" "${WORK}/out.txt" && { printf "  FAIL  %-48s\n" "address not echoed"; FAIL=$((FAIL + 1)); } \
  || { printf "  PASS  %-48s\n" "address not echoed"; PASS=$((PASS + 1)); }

R=$(new_repo lan_message)
commit_file "${R}" other.txt "nothing" "moved db to ${LAN_ADDR}"
expect "192.168.x.x in a commit message exits 1" 1 "${R}" --no-denylist

R=$(new_repo example_range)
commit_file "${R}" hosts.txt "gw 10.0.0.1 lb 10.0.0.12"
expect "10.0.0.x example range exits 0" 0 "${R}" --no-denylist

R=$(new_repo version_string)
commit_file "${R}" versions.txt "Splunk Enterprise 10.6"".1.1, forwarder-10.6"".1.1-abc"
expect "10.x four-part version string exits 0" 0 "${R}" --no-denylist

R=$(new_repo ten_net)
commit_file "${R}" hosts.txt "app host 10.20"".30.40"
expect "10.x address outside example range exits 1" 1 "${R}" --no-denylist

echo
echo "Passed: ${PASS}  Failed: ${FAIL}"
[[ ${FAIL} -eq 0 ]]
