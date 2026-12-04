#!/usr/bin/env bash
# Offline tests for scripts/verify.sh.
# A stub `curl` placed first on PATH answers every request, so no lab
# components need to be running.
# Usage: bash tests/test_verify.sh
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
VERIFY="${VERIFY_SCRIPT:-${ROOT}/scripts/verify.sh}"
WORK="$(mktemp -d)"
trap 'rm -rf "${WORK}"' EXIT

TOTAL_CHECKS=7   # 6 check_http calls + 1 parity check
FAILURES=0

mkdir -p "${WORK}/bin"
cat > "${WORK}/bin/curl" <<'STUB'
#!/usr/bin/env bash
# Stub curl. Looks at the URL and at whether -w was passed:
#   URL contains STUB_DOWN_MATCH -> act like real curl on an unreachable
#                  host: print 000 if -w was passed, then exit 7
#   -w present  -> print an HTTP code (STUB_FAIL_MATCH substring -> 500)
#   -w absent   -> print a body (CSV fixture for stats;csv, else HTML)
URL=""
WANT_CODE=0
for arg in "$@"; do
  case "${arg}" in
    -w) WANT_CODE=1 ;;
    http://*|https://*) URL="${arg}" ;;
  esac
done
if [[ -n "${STUB_DOWN_MATCH:-}" && "${URL}" == *"${STUB_DOWN_MATCH}"* ]]; then
  [[ "${WANT_CODE}" -eq 1 ]] && printf '000'
  exit 7
fi
if [[ "${WANT_CODE}" -eq 1 ]]; then
  if [[ -n "${STUB_FAIL_MATCH:-}" && "${URL}" == *"${STUB_FAIL_MATCH}"* ]]; then
    printf '500'
  else
    printf '200'
  fi
  exit 0
fi
if [[ "${URL}" == *"stats;csv"* ]]; then
  cat "${STUB_CSV}"
  exit 0
fi
printf '<html><body><table>'
for i in $(seq 1 20); do printf '<tr><td>Owner %d</td></tr>' "${i}"; done
printf '</table></body></html>\n'
STUB
chmod +x "${WORK}/bin/curl"

# HAProxy stats CSV fixture. Header is the documented field order (0-based:
# 17 status, 18 weight, 19 act, 20 bck). Weight values (7, 3) are chosen to
# differ from act (1) so a wrong column is visible.
cat > "${WORK}/stats.csv" <<'CSV'
# pxname,svname,qcur,qmax,scur,smax,slim,stot,bin,bout,dreq,dresp,ereq,econ,eresp,wretr,wredis,status,weight,act,bck,chkfail,
petclinic,legacy-app,0,0,0,1,,5,100,200,,0,,0,0,0,0,UP,7,1,0,0,
petclinic,container-app,0,0,0,1,,5,100,200,,0,,0,0,0,0,UP,3,1,0,0,
petclinic,BACKEND,0,0,0,1,,10,200,400,0,0,,0,0,0,0,UP,10,2,0,,
CSV

run_verify() {
  # $1 = STUB_FAIL_MATCH value ("" for none), $2 = optional STUB_DOWN_MATCH.
  # Sets OUT and RC.
  OUT=$(PATH="${WORK}/bin:${PATH}" \
        STUB_CSV="${WORK}/stats.csv" STUB_FAIL_MATCH="$1" STUB_DOWN_MATCH="${2:-}" \
        LB_HOST=lb.test LEGACY_HOST=legacy.test CONTAINER_HOST=container.test \
        bash "${VERIFY}" 2>&1)
  RC=$?
}

check() {
  # $1 = description, rest = test command
  local desc="$1"; shift
  if "$@"; then
    echo "  ok    ${desc}"
  else
    echo "  FAIL  ${desc}"
    FAILURES=$((FAILURES+1))
  fi
}

contains() { [[ "${OUT}" == *"$1"* ]]; }
lacks()    { [[ "${OUT}" != *"$1"* ]]; }
count_lines() { printf '%s\n' "${OUT}" | grep -c "$1"; }

echo "case 1: all checks pass"
run_verify ""
check "exit code 0 (got ${RC})"                 test "${RC}" -eq 0
check "summary '${TOTAL_CHECKS} passed, 0 failed'" contains "SUMMARY: ${TOTAL_CHECKS} passed, 0 failed"
check "${TOTAL_CHECKS} PASS lines"              test "$(count_lines '^  PASS ')" -eq "${TOTAL_CHECKS}"

echo "case 2: one check fails, the rest still run"
run_verify "/v2/_catalog"
check "exit code 1 (got ${RC})"                 test "${RC}" -eq 1
check "summary '$((TOTAL_CHECKS-1)) passed, 1 failed'" contains "SUMMARY: $((TOTAL_CHECKS-1)) passed, 1 failed"
check "registry check reported as FAIL"         contains "FAIL  Registry catalog"
check "checks after the failure still ran"      contains "PASS  HAProxy stats page"
check "parity check still ran"                  contains "Response parity (size)"

echo "case 3: weight column read from the stats CSV"
run_verify ""
check "legacy-app weight=7 (CSV weight field)"  contains "legacy-app           weight=7     status=UP"
check "container-app weight=3"                  contains "container-app        weight=3     status=UP"
check "act column not printed as weight"        lacks "weight=1 "

echo "case 4: one backend host down (curl exits 7), the rest still run"
run_verify "" "legacy.test"
check "exit code 1 (got ${RC})"                 test "${RC}" -eq 1
check "summary '$((TOTAL_CHECKS-2)) passed, 2 failed'" contains "SUMMARY: $((TOTAL_CHECKS-2)) passed, 2 failed"
check "legacy check reported as FAIL"           contains "FAIL  legacy-app (Jetty 9.4)"
check "unreachable host shown as 'HTTP 000'"    contains "HTTP 000 (expected 200)"
check "no doubled 'HTTP 000000'"                lacks "000000"
check "container check still ran"               contains "PASS  container-app (Jetty 12.1)"
check "parity check reported as FAIL"           contains "FAIL  Response parity"
check "stats step after parity still ran"       contains "Current backend state"

echo "case 5: missing host variables print usage, not 'unbound variable'"
OUT=$(env -u LB_HOST -u LEGACY_HOST -u CONTAINER_HOST PATH="${WORK}/bin:${PATH}" \
      bash "${VERIFY}" 2>&1)
RC=$?
check "exit code 2 (got ${RC})"                 test "${RC}" -eq 2
check "names the missing variables"             contains "missing required environment variable(s): LB_HOST LEGACY_HOST CONTAINER_HOST"
check "prints usage"                            contains "Usage: LB_HOST="
check "no bare 'unbound variable'"              lacks "unbound variable"

echo ""
if [[ "${FAILURES}" -eq 0 ]]; then
  echo "test_verify: all cases passed"
  exit 0
fi
echo "test_verify: ${FAILURES} assertion(s) failed"
echo "--- last verify.sh output ---"
echo "${OUT}"
exit 1
