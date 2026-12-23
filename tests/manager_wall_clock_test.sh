#!/bin/bash
# The wall clock counts from the start of the job once the slot runs one, and
# never past twice the limit. run_one is driven with the real clock; only its
# seconds are replaced, and docker is a PATH shim that plays the runner.
set -euo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=SCRIPTDIR/../distro/manager.sh
source "${here}/../distro/manager.sh"

limit=4
work=$(mktemp -d)
trap 'rm -rf "${work}"' EXIT
export CLOCK_TEST_DIR="${work}"
mkdir -p "${work}/bin"

cat > "${work}/bin/docker" <<'EOF'
#!/bin/bash
w=${CLOCK_TEST_DIR}
up() { local u; read -r u _ < /proc/uptime; echo "${u}"; }
line() { echo "2026-01-01 00:00:00Z: $1"; }
wait_for_stop() {
  local i
  for ((i = 0; i < $1 * 10; i++)); do
    [[ -e "${w}/stopped" ]] && return 0
    sleep 0.1
  done
}
job() {
  sleep 2.5
  up > "${w}/job_started"
  line "Running job: build"
  sleep 0.3
}
case "$1" in
  stop)
    up >> "${w}/stops"
    : > "${w}/stopped"
    ;;
  start)
    name=${*: -1}
    state="${w}/run/slot-2"
    cat > /dev/null
    up > "${w}/started"
    line "Listening for Jobs"
    case "$(cat "${w}/scenario")" in
      idle) ;;
      job) job ;;
      missing) job; rm -f "${state}" ;;
      unreadable) job; rm -f "${state}"; mkdir "${state}" ;;
      other) job; echo "running $(date +%s%N) aap-crrr-2-9-9 build" > "${state}" ;;
      nan) job; echo "running abc ${name} build" > "${state}" ;;
      future) job; echo "running $(($(date +%s%N) + 1000000000000000)) ${name} build" > "${state}" ;;
      old) job; echo "running 1000 ${name} build" > "${state}" ;;
      ends)
        job
        sleep 2
        line "Job build completed with result: Succeeded"
        exit 0
        ;;
    esac
    wait_for_stop 12
    ;;
esac
exit 0
EOF
chmod +x "${work}/bin/docker"
PATH="${work}/bin:${PATH}"

# shellcheck disable=SC2317
mint_registration_token() { echo test-registration-token; }
# shellcheck disable=SC2317
discover_job_run() { :; }
# shellcheck disable=SC2317
runner_name_of() { return 1; }
# shellcheck disable=SC2317
deregister_runner() { :; }

eval "real_$(declare -f arm_wall_clock)"
# shellcheck disable=SC2317
arm_wall_clock() {
  shift
  local pid
  pid=$(real_arm_wall_clock "${limit}" "$@") || return 1
  echo "${pid}" > "${work}/clock_pid"
  echo "${pid}"
}

AAP_JOB_CPUS=24
AAP_JOB_MEMORY=72g
AAP_JOB_PIDS_LIMIT=8192
AAP_JOB_TIMEOUT_MINUTES=120
finish_job_limits
AAP_RUNNER_COUNT=3
finish_runner_count
AAP_GITHUB_ORG=example-org
AAP_RUNNER_LABELS=self-hosted,linux,fresh,heavy
AAP_RUNNER_GROUP=aap-crrr
AAP_WORK_DISK_GIB=100
AAP_DISK_FLOOR_GB=55
AAP_RUNNER_IMAGE=aap-crrr-runner:local
RUN_DIR="${work}/run"

failures=0
report() {
  echo "FAIL: $*" >&2
  failures=$((failures + 1))
}

# play SCENARIO: one run_one. Sets stopped_after and job_stopped_after, both
# empty when the clock never stopped the container.
play() {
  rm -rf "${work}/run" "${work}/stops" "${work}/stopped" "${work}/started" "${work}/job_started" "${work}/clock_pid"
  mkdir -p "${work}/run"
  echo "$1" > "${work}/scenario"
  run_one 2 > "${work}/out" 2>&1 || true
  stopped_after="" job_stopped_after=""
  [[ -s "${work}/started" ]] || { report "$1: the container was never started: $(cat "${work}/out")"; return 0; }
  [[ -s "${work}/stops" ]] || return 0
  stopped_after=$(awk -v a="$(cat "${work}/started")" 'NR==1 { printf "%.1f", $1 - a }' "${work}/stops")
  [[ -s "${work}/job_started" ]] || return 0
  job_stopped_after=$(awk -v a="$(cat "${work}/job_started")" 'NR==1 { printf "%.1f", $1 - a }' "${work}/stops")
}

between() {
  awk -v v="$1" -v lo="$2" -v hi="$3" 'BEGIN { exit !(v != "" && v >= lo && v <= hi) }'
}

check() {
  local name="$1" value="$2" lo="$3" hi="$4" what="$5"
  if between "${value}" "${lo}" "${hi}"; then
    echo "${name} ok (${what} ${value}s)"
  else
    report "${name}: ${what} '${value}'s, wanted ${lo} to ${hi}"
  fi
}

play idle
check "idle slot stopped at the limit" "${stopped_after}" 3.5 5.0 "stopped after"

play job
check "running job not stopped at the container limit" "${stopped_after}" 5.3 8.0 "stopped after"
check "running job stopped at its own limit" "${job_stopped_after}" 2.8 5.0 "stopped after job start"
grep -q 'slot 2' "${work}/out" || report "no message names the slot: $(cat "${work}/out")"
grep -v 'Running job' "${work}/out" | grep -qw build && report "a clock message holds the job name"

for scenario in missing unreadable other nan; do
  play "${scenario}"
  check "state ${scenario}: stopped at the limit" "${stopped_after}" 3.5 5.0 "stopped after"
done

for scenario in future old; do
  play "${scenario}"
  check "stamp ${scenario}: stopped by twice the limit" "${stopped_after}" 3.5 8.8 "stopped after"
done

play ends
if [[ -z "${stopped_after}" ]]; then
  echo "job ending in the second phase: no stop ok"
else
  report "job ending in the second phase: stopped after ${stopped_after}s"
fi
if kill -0 -- "-$(cat "${work}/clock_pid")" 2> /dev/null; then
  report "a clock process is still running after run_one"
else
  echo "no clock process left ok"
fi

if ((failures > 0)); then
  echo "${failures} check(s) failed" >&2
  exit 1
fi
echo "wall clock tests ok"
