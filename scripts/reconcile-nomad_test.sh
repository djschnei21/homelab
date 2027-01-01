#!/usr/bin/env bash
# Exercises reconcile decisions with a fake nomad. Does not contact a cluster.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=scripts/reconcile-nomad.sh
source "$ROOT/scripts/reconcile-nomad.sh"

PASS=0
FAIL=0

check() {
  local name="$1"
  shift
  if "$@"; then
    echo "ok ${name}"
    PASS=$((PASS + 1))
  else
    echo "FAIL ${name}" >&2
    FAIL=$((FAIL + 1))
  fi
}

assert_eq() {
  local got="$1" want="$2"
  if [[ "$got" != "$want" ]]; then
    echo "got:  ${got}" >&2
    echo "want: ${want}" >&2
    return 1
  fi
}

assert_file_lacks() {
  local file="$1" needle="$2"
  ! grep -F -q -- "$needle" "$file"
}

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

CALLS="$TMP/calls"
: >"$CALLS"

nomad() {
  printf '%s\n' "$*" >>"$CALLS"
  local joined="$*"
  if [[ "$joined" == *"-detach"* ]]; then
    echo "refusing -detach" >&2
    return 99
  fi
  if [[ "$joined" == *"var get"* || "$joined" == *"node drain"* || "$joined" == *"job stop"* || "$joined" == *"job delete"* ]]; then
    echo "refusing forbidden nomad command" >&2
    return 98
  fi

  case "$1 $2" in
    "job plan")
      local spec=""
      for arg in "$@"; do
        spec="$arg"
      done
      case "$spec" in
        *noop.nomad.hcl)
          printf '%s\n' 'Job: "noop"' '' 'Scheduler dry-run:' '- All tasks successfully allocated.' '' 'Job Modify Index: 4'
          return 0
          ;;
        *inplace.nomad.hcl)
          printf '%s\n' '+/- Job: "inplace"' '+/- Task Group: "web" (1 in-place update)' '  +/- Task: "web" (forces in-place update)' '' 'Scheduler dry-run:' '- All tasks successfully allocated.' '' 'Job Modify Index: 9'
          return 0
          ;;
        *replace.nomad.hcl)
          printf '%s\n' '+/- Job: "replace"' '+/- Meta[version]: "1" => "2"' '+/- Task Group: "web" (1 create/destroy update)' '  +/- Task: "web" (forces create/destroy update)' '    +/- Config {' '      +/- image: "app:1" => "app:2"' '        }' '' 'Scheduler dry-run:' '- All tasks successfully allocated.' '' 'Job Modify Index: 11'
          return 1
          ;;
        *planerr.nomad.hcl)
          echo "Error during plan: connection refused"
          return 255
          ;;
        *noindex.nomad.hcl)
          printf '%s\n' '+/- Job: "noindex"' '+/- Priority: "50" => "40"'
          return 0
          ;;
        *deployfail.nomad.hcl)
          printf '%s\n' '+/- Job: "deployfail"' '+/- Count: "1" => "2" (forces create)' '' 'Scheduler dry-run:' '- All tasks successfully allocated.' '' 'Job Modify Index: 15'
          return 1
          ;;
        *downgrade.nomad.hcl)
          printf '%s\n' '+/- Job: "downgrade"' '      +/- MemoryMB: "4096" => "2048"' '      +/- CPU: "1500" => "500"' '      +/- image: "bitcoin/bitcoin:31.1" => "bitcoin/bitcoin:30.2"' 'rpcauth=downgrade-secret' '' 'Scheduler dry-run:' '- All tasks successfully allocated.' '' 'Job Modify Index: 21'
          return 1
          ;;
        *okup.nomad.hcl)
          printf '%s\n' '+/- Job: "okup"' '      +/- image: "ghcr.io/getalby/hub:v1.21.4" => "ghcr.io/getalby/hub:v1.24.0"' '      +/- MemoryMB: "512" => "1024"' '' 'Scheduler dry-run:' '- All tasks successfully allocated.' '' 'Job Modify Index: 30'
          return 0
          ;;
        *shrink.nomad.hcl)
          printf '%s\n' '+/- Job: "shrink"' '+/- Task Group: "g" (1 in-place update)' '  +/- Task: "t" (forces in-place update)' '    +/- Resources {' '      +/- CPU: "1500" => "500"' '      +/- MemoryMB: "4096" => "2048"' '      +/- MemoryMaxMB: "8192" => "0"' '        }' '' 'Scheduler dry-run:' '- All tasks successfully allocated.' '' 'Job Modify Index: 41'
          return 0
          ;;
        *trim.nomad.hcl)
          printf '%s\n' '+/- Job: "trim"' '      +/- MemoryMB: "1024" => "512"' '' 'Scheduler dry-run:' '- All tasks successfully allocated.' '' 'Job Modify Index: 42'
          return 0
          ;;
        *)
          echo "unexpected plan spec $spec" >&2
          return 97
          ;;
      esac
      ;;
    "job run")
      local spec=""
      for arg in "$@"; do
        spec="$arg"
      done
      if [[ "$spec" == *deployfail.nomad.hcl ]]; then
        echo "Deployment failed"
        echo "rpcauth=super-secret-value"
        return 1
      fi
      echo "Deployment successful"
      return 0
      ;;
    "job status")
      cat <<'EOF'
Allocations
ID        Node ID   Task Group  Version  Desired  Status   Created  Modified
abc12345  node1     web         2        run      failed   1s ago   1s ago

Summary
EOF
      echo "password=hunter2"
      return 0
      ;;
    "alloc status")
      printf '%s\n' 'Task "web" is "failed"' 'authkey=should-not-leak'
      return 0
      ;;
    "alloc logs")
      if [[ "$*" == *"-stderr"* ]]; then
        echo "stderr token=abcd"
      else
        echo "stdout line"
        echo "secret=abcd"
      fi
      return 0
      ;;
    "node status")
      printf '%s\n' 'ID  DC  Name  Status' 'abc  homelab  pinode2  ready'
      return 0
      ;;
    "job inspect")
      printf '%s\n' 'bitcoin-stack/bitcoind image=bitcoin/bitcoin:31.1 cpu=1500 memory=4096'
      return 0
      ;;
    *)
      echo "unexpected nomad invocation: $*" >&2
      return 96
      ;;
  esac
}

write_job() {
  local rel="$1" body="$2"
  mkdir -p "$TMP/tree/$(dirname "$rel")"
  printf '%s\n' "$body" >"$TMP/tree/$rel"
}

cd "$ROOT"
check "observability namespace from file" assert_eq "$(namespace_for nomad_jobs/observability/prometheus.nomad.hcl)" "default"
check "node-exporter namespace from file" assert_eq "$(namespace_for nomad_jobs/observability/node-exporter.nomad.hcl)" "default"
check "plugins directory default" assert_eq "$(namespace_for nomad_jobs/plugins/democratic-csi-iscsi-nodes.nomad.hcl)" "default"
check "plugins controller directory default" assert_eq "$(namespace_for nomad_jobs/plugins/democratic-csi-iscsi-controller.nomad.hcl)" "default"
check "scrapjack directory default" assert_eq "$(namespace_for nomad_jobs/scrapjack/scrapjack.nomad.hcl)" "default"
check "tailscale directory default" assert_eq "$(namespace_for nomad_jobs/tailscale/tailscale-proxy.nomad.hcl)" "default"

write_job "nomad_jobs/tailscale/override.nomad.hcl" 'job "override" {
  namespace = "other"
  group "g" {
    task "t" {
      driver = "docker"
    }
  }
}'
write_job "nomad_jobs/plugins/commented.nomad.hcl" 'job "commented" {
  # namespace = "other"
  group "g" {}
}'
cd "$TMP/tree"
check "file namespace wins" assert_eq "$(namespace_for nomad_jobs/tailscale/override.nomad.hcl)" "other"
check "commented namespace ignored" assert_eq "$(namespace_for nomad_jobs/plugins/commented.nomad.hcl)" "default"

plan_of() {
  local rc="$1" text="$2" f
  f="$(mktemp)"
  printf '%s\n' "$text" >"$f"
  plan_decision "$rc" "$f" "${3:-0}"
  rm -f "$f"
}

check "exit 0 empty diff is noop" assert_eq "$(plan_of 0 $'Job: "x"\n\nScheduler dry-run:\n- All tasks successfully allocated.\n\nJob Modify Index: 3')" "noop"
check "exit 0 in-place diff applies" assert_eq "$(plan_of 0 $'+/- Job: "x"\n+/- Task Group: "g" (1 in-place update)\n\nScheduler dry-run:\n- All tasks successfully allocated.\n\nJob Modify Index: 8')" "apply 8"
check "exit 1 is changes and applies" assert_eq "$(plan_of 1 $'+/- Job: "x"\n+/- Task Group: "g" (1 create/destroy update)\n\nScheduler dry-run:\n- All tasks successfully allocated.\n\nJob Modify Index: 2')" "apply 2"
check "exit 1 without diff text still applies" assert_eq "$(plan_of 1 $'Scheduler dry-run:\n- All tasks successfully allocated.\n\nJob Modify Index: 6')" "apply 6"
check "exit 255 is error" assert_eq "$(plan_of 255 $'Error during plan')" "error plan-exit-255"
check "missing index does not apply" assert_eq "$(plan_of 0 $'+/- Job: "x"\n+/- Priority: "1" => "2"')" "error missing-check-index"
assert_refuse() {
  local got="$1" needle="$2"
  [[ "$got" == "refuse "* && "$got" == *"$needle"* ]]
}

check "memory downgrade is refused" assert_refuse "$(plan_of 1 $'+/- MemoryMB: "4096" => "2048"\n\nJob Modify Index: 5')" 'MemoryMB: "4096" => "2048"'
check "cpu downgrade is refused" assert_refuse "$(plan_of 0 $'+/- CPU: "1500" => "500"\n\nJob Modify Index: 5')" 'CPU: "1500" => "500"'
check "memory max downgrade is refused" assert_refuse "$(plan_of 0 $'+/- MemoryMaxMB: "8192" => "4096"\n\nJob Modify Index: 5')" 'MemoryMaxMB: "8192" => "4096"'
check "memory upgrade still applies" assert_eq "$(plan_of 0 $'+/- MemoryMB: "2048" => "4096"\n\nJob Modify Index: 5')" "apply 5"
check "equal specs still apply" assert_eq "$(plan_of 0 $'+/- CPU: "1500" => "1500"\n+/- MemoryMB: "4096" => "4096"\n+/- image: "app:1.2.0" => "app:1.2.0"\n+/- Meta[version]: "1" => "2"\n\nJob Modify Index: 4')" "apply 4"
check "image downgrade is refused" assert_refuse "$(plan_of 1 $'+/- image: "bitcoin/bitcoin:31.1" => "bitcoin/bitcoin:30.2"\n\nJob Modify Index: 5')" 'image: "bitcoin/bitcoin:31.1" => "bitcoin/bitcoin:30.2"'
check "v-prefixed image downgrade is refused" assert_refuse "$(plan_of 0 $'+/- image: "getumbrel/electrs:v0.11.1" => "getumbrel/electrs:v0.10.10"\n\nJob Modify Index: 5')" 'getumbrel/electrs:v0.11.1'
check "shorter dotted downgrade is refused" assert_refuse "$(plan_of 0 $'+/- image: "app:1.2.1" => "app:1.2"\n\nJob Modify Index: 5')" 'image: "app:1.2.1" => "app:1.2"'
check "numeric minor downgrade is refused" assert_refuse "$(plan_of 0 $'+/- image: "app:1.10" => "app:1.9"\n\nJob Modify Index: 5')" 'image: "app:1.10" => "app:1.9"'
check "registry port tag downgrade is refused" assert_refuse "$(plan_of 0 $'+/- image: "localhost:5000/app:2.1" => "localhost:5000/app:1.0"\n\nJob Modify Index: 5')" 'localhost:5000/app:2.1'
check "image upgrade still applies" assert_eq "$(plan_of 0 $'+/- image: "ghcr.io/getalby/hub:v1.21.4" => "ghcr.io/getalby/hub:v1.24.0"\n\nJob Modify Index: 5')" "apply 5"
check "leading v equal to pin still applies" assert_eq "$(plan_of 0 $'+/- image: "app:v1.2.0" => "app:1.2.0"\n\nJob Modify Index: 5')" "apply 5"
check "suffix rollback is refused" assert_refuse "$(plan_of 0 $'+/- image: "app:1.24.0-alpine" => "app:1.21.4-alpine"\n\nJob Modify Index: 5')" 'image: "app:1.24.0-alpine" => "app:1.21.4-alpine"'
check "suffix upgrade still applies" assert_eq "$(plan_of 0 $'+/- image: "app:1.21.4-alpine" => "app:1.24.0-alpine"\n\nJob Modify Index: 5')" "apply 5"
check "higher core may change suffix" assert_eq "$(plan_of 0 $'+/- image: "app:1.21.4-alpine" => "app:1.24.0-debian"\n\nJob Modify Index: 5')" "apply 5"
check "equal tag still applies" assert_eq "$(plan_of 0 $'+/- image: "app:1.24.0-alpine" => "app:1.24.0-alpine"\n\nJob Modify Index: 5')" "apply 5"
check "equal core suffix change is refused" assert_refuse "$(plan_of 0 $'+/- image: "app:1.24.0-alpine3.20" => "app:1.24.0-alpine3.19"\n\nJob Modify Index: 5')" 'image: "app:1.24.0-alpine3.20" => "app:1.24.0-alpine3.19"'
check "equal core build metadata change is refused" assert_refuse "$(plan_of 0 $'+/- image: "app:1.24.0+build.5" => "app:1.24.0+build.9"\n\nJob Modify Index: 5')" 'image: "app:1.24.0+build.5" => "app:1.24.0+build.9"'
check "latest to pin is refused" assert_refuse "$(plan_of 0 $'+/- image: "app:latest" => "app:1.2.3"\n\nJob Modify Index: 5')" 'image: "app:latest" => "app:1.2.3"'
check "pin to latest is refused" assert_refuse "$(plan_of 0 $'+/- image: "app:1.2.3" => "app:latest"\n\nJob Modify Index: 5')" 'image: "app:1.2.3" => "app:latest"'
check "unparseable tag change is refused" assert_refuse "$(plan_of 0 $'+/- image: "app:stable" => "app:edge"\n\nJob Modify Index: 5')" 'image: "app:stable" => "app:edge"'
check "build metadata rollback is refused" assert_refuse "$(plan_of 0 $'+/- image: "app:1.24.0+build.5" => "app:1.21.4+build.9"\n\nJob Modify Index: 5')" 'image: "app:1.24.0+build.5" => "app:1.21.4+build.9"'
check "image downgrade with memory upgrade is refused" assert_refuse "$(plan_of 0 $'+/- image: "app:2.0" => "app:1.0"\n+/- MemoryMB: "256" => "512"\n\nJob Modify Index: 5')" 'image: "app:2.0" => "app:1.0"'
check "annotated image upgrade still applies" assert_eq "$(plan_of 0 $'+/- image:           "bitcoin/bitcoin:30.2" => "bitcoin/bitcoin:31.1" (forces create/destroy update)\n\nJob Modify Index: 5')" "apply 5"
check "adding memory max is an increase" assert_eq "$(plan_of 0 $'+/- MemoryMaxMB: "0" => "8192"\n\nJob Modify Index: 5')" "apply 5"
check "removing memory max is a decrease" assert_refuse "$(plan_of 0 $'+/- MemoryMaxMB: "8192" => "0"\n\nJob Modify Index: 5')" 'MemoryMaxMB: "8192" => "0"'
check "declared decrease applies" assert_eq "$(plan_of 0 $'+/- CPU: "1500" => "500"\n+/- MemoryMB: "4096" => "2048"\n+/- MemoryMaxMB: "8192" => "0"\n\nJob Modify Index: 5' 1)" "apply 5"
check "declared decrease still needs a check index" assert_eq "$(plan_of 0 $'+/- MemoryMB: "4096" => "2048"' 1)" "error missing-check-index"
check "declared image downgrade is refused" assert_refuse "$(plan_of 0 $'+/- MemoryMB: "4096" => "2048"\n+/- image: "app:2.0" => "app:1.0"\n\nJob Modify Index: 5' 1)" 'image: "app:2.0" => "app:1.0"'
check "declared pin to latest is refused" assert_refuse "$(plan_of 0 $'+/- image: "app:1.2.3" => "app:latest"\n\nJob Modify Index: 5' 1)" 'image: "app:1.2.3" => "app:latest"'

# Job names from Allow-Resource-Decrease lines in a commit message, space-joined.
trailer_jobs() {
  local value
  DECREASE_JOBS=()
  while IFS= read -r value; do
    add_decrease_jobs "$value" >&2
  done < <(decrease_trailer_values <<<"$1")
  printf '%s\n' "${DECREASE_JOBS[*]}"
}
SQUASH_MSG='Shrink jobs (#30)

* Shrink jobs

Allow-Resource-Decrease: shrink, downgrade

* Fix a typo

Co-authored-by: Test <test@example.invalid>'
check "trailer survives a squash commit body" assert_eq "$(trailer_jobs "$SQUASH_MSG")" "shrink downgrade"
check "trailer key is case-insensitive" assert_eq "$(trailer_jobs 'allow-resource-decrease: a b')" "a b"
check "trailer lines accumulate" assert_eq "$(trailer_jobs $'Allow-Resource-Decrease: a\nAllow-Resource-Decrease: b,c')" "a b c"
check "indented, mid-line, or misspelled keys are not trailers" assert_eq \
  "$(trailer_jobs $'  Allow-Resource-Decrease: a\nSee Allow-Resource-Decrease: b\nAllow-Resource-Decreases: c\n* Allow-Resource-Decrease: d')" ""
check "trailer entries that are not job names are dropped" \
  assert_eq "$(trailer_jobs 'Allow-Resource-Decrease: ok, $(id), a;b' 2>/dev/null)" "ok"
check "empty trailer declares nothing" assert_eq "$(trailer_jobs 'Allow-Resource-Decrease:')" ""

rm -rf "$TMP/tree/nomad_jobs"
: >"$CALLS"
write_job "nomad_jobs/observability/noop.nomad.hcl" 'job "noop" { group "g" {} }'
write_job "nomad_jobs/observability/inplace.nomad.hcl" 'job "inplace" { group "g" {} }'
write_job "nomad_jobs/tailscale/replace.nomad.hcl" 'job "replace" {
  namespace = "other"
  group "g" {}
}'
RECONCILE_ROOT="$TMP/tree"
NOMAD_ADDR="http://127.0.0.1:9"
set +e
( main )
main_rc=$?
set -e
check "mixed plans exit 0" assert_eq "$main_rc" "0"
check "noop was planned" grep -q "job plan -no-color -namespace=default nomad_jobs/observability/noop.nomad.hcl" "$CALLS"
check "replace plan uses the file namespace" grep -q "job plan -no-color -namespace=other nomad_jobs/tailscale/replace.nomad.hcl" "$CALLS"
check "noop was not submitted" bash -c "! grep -q 'job run .*noop.nomad.hcl' '$CALLS'"
check "in-place submitted with check index" grep -q "job run -check-index 9 -namespace=default -no-color nomad_jobs/observability/inplace.nomad.hcl" "$CALLS"
check "create/destroy submitted with check index" grep -q "job run -check-index 11 -namespace=other -no-color nomad_jobs/tailscale/replace.nomad.hcl" "$CALLS"
check "run did not pass detach" bash -c "! grep -q -- '-detach' '$CALLS'"

: >"$CALLS"
rm -rf "$TMP/tree/nomad_jobs"
write_job "nomad_jobs/plugins/a-planerr.nomad.hcl" 'job "planerr" { group "g" {} }'
write_job "nomad_jobs/plugins/z-inplace.nomad.hcl" 'job "inplace" { group "g" {} }'
set +e
( main )
main_rc=$?
set -e
check "plan error fails the run" assert_eq "$main_rc" "1"
check "later file still planned after plan error" grep -q "z-inplace.nomad.hcl" "$CALLS"
check "plan error was not submitted" bash -c "! grep -q 'job run .*planerr.nomad.hcl' '$CALLS'"

: >"$CALLS"
rm -rf "$TMP/tree/nomad_jobs"
write_job "nomad_jobs/plugins/a-downgrade.nomad.hcl" 'job "downgrade" { group "g" {} }'
write_job "nomad_jobs/plugins/z-okup.nomad.hcl" 'job "okup" { group "g" {} }'
LOG="$TMP/downgrade.log"
set +e
( GITHUB_ACTIONS=1 main >"$LOG" 2>&1 )
main_rc=$?
set -e
check "downgrade refuses the run" assert_eq "$main_rc" "1"
check "downgrade plan was printed" grep -q 'MemoryMB: "4096" => "2048"' "$LOG"
check "downgrade job recorded as refused" grep -q "refused downgrade: nomad_jobs/plugins/a-downgrade.nomad.hcl" "$LOG"
check "downgrade is a checks annotation" grep -q "::error::refused downgrade: nomad_jobs/plugins/a-downgrade.nomad.hcl" "$LOG"
check "downgrade plan secret redacted" assert_file_lacks "$LOG" "downgrade-secret"
check "downgrade was not submitted" bash -c "! grep -q 'job run .*downgrade.nomad.hcl' '$CALLS'"
check "non-downgrade still submitted after refusal" grep -q "job run -check-index 30 -namespace=default -no-color nomad_jobs/plugins/z-okup.nomad.hcl" "$CALLS"
check "downgrade run did not pass detach" bash -c "! grep -q -- '-detach' '$CALLS'"

# Pushed ranges are read from a scratch repo at the tree root.
tgit() { git -C "$TMP/tree" -c user.name=test -c user.email=test@example.invalid -c commit.gpgsign=false "$@"; }
tgit init -q
tgit commit -q --allow-empty -m "Base"
RANGE_BASE="$(tgit rev-parse HEAD)"
tgit commit -q --allow-empty -m "$SQUASH_MSG"
RANGE_SHRINK="$(tgit rev-parse HEAD)"
tgit commit -q --allow-empty -m "Unrelated change"
RANGE_LATER="$(tgit rev-parse HEAD)"

: >"$CALLS"
rm -rf "$TMP/tree/nomad_jobs"
write_job "nomad_jobs/plugins/a-shrink.nomad.hcl" 'job "shrink" { group "g" {} }'
write_job "nomad_jobs/plugins/b-trim.nomad.hcl" 'job "trim" { group "g" {} }'
write_job "nomad_jobs/plugins/c-downgrade.nomad.hcl" 'job "downgrade" { group "g" {} }'
LOG="$TMP/declared.log"
set +e
( RECONCILE_BEFORE="$RANGE_BASE" RECONCILE_AFTER="$RANGE_SHRINK" GITHUB_ACTIONS=1 main >"$LOG" 2>&1 )
main_rc=$?
set -e
check "refusals still fail a run with declared decreases" assert_eq "$main_rc" "1"
check "declared jobs are a checks notice" \
  grep -qF "::notice::resource decrease declared for: shrink downgrade (from commits ${RANGE_BASE:0:12}..${RANGE_SHRINK:0:12})" "$LOG"
check "declared decrease is submitted" grep -q "job run -check-index 41 -namespace=default -no-color nomad_jobs/plugins/a-shrink.nomad.hcl" "$CALLS"
for want in 'CPU: "1500" => "500"' 'MemoryMB: "4096" => "2048"' 'MemoryMaxMB: "8192" => "0"'; do
  check "allowed decrease notice names the job and ${want%%:*}" \
    grep -qF "::notice::allowed resource decrease for job shrink (nomad_jobs/plugins/a-shrink.nomad.hcl): +/- ${want}" "$LOG"
done
check "declaring one job does not allow another" bash -c "! grep -q 'job run .*b-trim.nomad.hcl' '$CALLS'"
check "undeclared refusal names the trailer to add" \
  grep -qF '::error::refused downgrade: nomad_jobs/plugins/b-trim.nomad.hcl: +/- MemoryMB: "1024" => "512"; declare it with Allow-Resource-Decrease: trim' "$LOG"
check "declared image downgrade is not submitted" bash -c "! grep -q 'job run .*c-downgrade.nomad.hcl' '$CALLS'"
check "declared image downgrade is refused on the image" \
  grep -qF '::error::refused downgrade: nomad_jobs/plugins/c-downgrade.nomad.hcl: +/- image: "bitcoin/bitcoin:31.1" => "bitcoin/bitcoin:30.2"' "$LOG"
check "image refusal does not offer a declaration" assert_file_lacks "$LOG" "Allow-Resource-Decrease: downgrade"
check "refused job gets no allowed-decrease notice" assert_file_lacks "$LOG" "allowed resource decrease for job downgrade"

: >"$CALLS"
rm -rf "$TMP/tree/nomad_jobs"
write_job "nomad_jobs/plugins/a-shrink.nomad.hcl" 'job "shrink" { group "g" {} }'
write_job "nomad_jobs/plugins/z-okup.nomad.hcl" 'job "okup" { group "g" {} }'
LOG="$TMP/undeclared.log"
set +e
( RECONCILE_BEFORE="$RANGE_SHRINK" RECONCILE_AFTER="$RANGE_LATER" GITHUB_ACTIONS=1 main >"$LOG" 2>&1 )
main_rc=$?
set -e
check "undeclared decrease fails the run" assert_eq "$main_rc" "1"
check "undeclared decrease is refused" \
  grep -qF '::error::refused downgrade: nomad_jobs/plugins/a-shrink.nomad.hcl: +/- CPU: "1500" => "500"; declare it with Allow-Resource-Decrease: shrink' "$LOG"
check "undeclared decrease is not submitted" bash -c "! grep -q 'job run .*a-shrink.nomad.hcl' '$CALLS'"
check "a declaration before the pushed range does not count" \
  grep -qF "::notice::resource decrease declared for: none (from commits ${RANGE_SHRINK:0:12}..${RANGE_LATER:0:12})" "$LOG"
check "other jobs still apply beside an undeclared decrease" grep -q "job run -check-index 30 -namespace=default -no-color nomad_jobs/plugins/z-okup.nomad.hcl" "$CALLS"

: >"$CALLS"
LOG="$TMP/badrange.log"
set +e
( RECONCILE_BEFORE="$(printf 'f%.0s' {1..40})" RECONCILE_AFTER="$RANGE_SHRINK" GITHUB_ACTIONS=1 main >"$LOG" 2>&1 )
main_rc=$?
set -e
check "unreadable range fails on the decrease" assert_eq "$main_rc" "1"
check "unreadable range is a checks notice" grep -qF '::notice::cannot read commits ffffffffffff..' "$LOG"
check "unreadable range declares nothing" bash -c "! grep -q 'job run .*a-shrink.nomad.hcl' '$CALLS'"
check "unreadable range notices no declaration" grep -qxF '::notice::resource decrease declared for: none' "$LOG"

: >"$CALLS"
rm -rf "$TMP/tree/nomad_jobs"
write_job "nomad_jobs/plugins/a-shrink.nomad.hcl" 'job "shrink" { group "g" {} }'
LOG="$TMP/dispatch.log"
set +e
( RECONCILE_BEFORE="" RECONCILE_AFTER="" RECONCILE_ALLOW_DECREASE=" other-job, shrink " GITHUB_ACTIONS=1 main >"$LOG" 2>&1 )
main_rc=$?
set -e
check "dispatch input decrease exits 0" assert_eq "$main_rc" "0"
check "dispatch input jobs are a checks notice" grep -qxF '::notice::resource decrease declared for: other-job shrink (from dispatch input)' "$LOG"
check "dispatch input allows the decrease" grep -q "job run -check-index 41 -namespace=default -no-color nomad_jobs/plugins/a-shrink.nomad.hcl" "$CALLS"
check "dispatch input decrease is noticed" \
  grep -qF '::notice::allowed resource decrease for job shrink (nomad_jobs/plugins/a-shrink.nomad.hcl): +/- MemoryMB: "4096" => "2048"' "$LOG"

: >"$CALLS"
rm -rf "$TMP/tree/nomad_jobs"
write_job "nomad_jobs/plugins/noop.nomad.hcl" 'job "noop" { group "g" {} }'
LOG="$TMP/status.log"
set +e
( RECONCILE_STATUS=1 GITHUB_ACTIONS=1 main >"$LOG" 2>&1 )
main_rc=$?
set -e
check "status probe exits 0" assert_eq "$main_rc" "0"
check "node status noticed" grep -q '::notice::node ' "$LOG"
check "registered task noticed" grep -q '::notice::registered bitcoin-stack/bitcoind image=bitcoin/bitcoin:31.1' "$LOG"
check "status probe plans nothing" bash -c "! grep -q 'job plan' '$CALLS'"
check "status probe reads no declarations" assert_file_lacks "$LOG" "resource decrease declared"
check "reconcile run records no status" bash -c "! grep -qE '::notice::(node|registered) ' '$TMP/declared.log'"

: >"$CALLS"
rm -rf "$TMP/tree/nomad_jobs"
write_job "nomad_jobs/plugins/deployfail.nomad.hcl" 'job "deployfail" { group "g" {} }'
write_job "nomad_jobs/plugins/z-inplace.nomad.hcl" 'job "later" { group "g" {} }'
LOG="$TMP/deploy.log"
set +e
( main >"$LOG" 2>&1 )
main_rc=$?
set -e
check "deployment failure exits non-zero" assert_eq "$main_rc" "1"
check "later file not planned after deployment failure" bash -c "! grep -q 'job plan .*inplace.nomad.hcl' '$CALLS'"
check "alloc status requested" grep -q "alloc status -namespace=default -no-color abc12345" "$CALLS"
check "stdout logs requested" grep -q "alloc logs -namespace=default -no-color -n 100 abc12345 web" "$CALLS"
check "stderr logs requested" grep -q "alloc logs -namespace=default -no-color -stderr -n 100 abc12345 web" "$CALLS"
check "rpcauth redacted" assert_file_lacks "$LOG" "super-secret-value"
check "password redacted" assert_file_lacks "$LOG" "hunter2"
check "authkey redacted" assert_file_lacks "$LOG" "should-not-leak"
check "secret redacted" assert_file_lacks "$LOG" "secret=abcd"
check "stderr token redacted" assert_file_lacks "$LOG" "token=abcd"
check "redaction marker present" grep -q '\[redacted\]' "$LOG"
check "safe log line kept" grep -q "stdout line" "$LOG"

# Jobs that fit their count to the available clients. This fake keeps its
# cluster in files, because the watched run happens in a child process.
FIT="$TMP/fit"
mkdir -p "$FIT"

# One line per client: status, or "ineligible" or "draining".
fit_nodes() {
  local n
  : >"$FIT/nodes"
  for n in "$@"; do
    case "$n" in
      ineligible) echo "homelab ready ineligible false" ;;
      draining) echo "homelab ready ineligible true" ;;
      *) echo "homelab $n eligible false" ;;
    esac >>"$FIT/nodes"
  done
}

fit_job() {
  write_job "nomad_jobs/scrapjack/fit.nomad.hcl" "job \"fit\" {
  datacenters = [\"homelab\"]
  meta {
    ${1:-fit_count_to_nodes = \"true\"}
  }
  group \"game\" {
    count = 3
    ${2:-}
  }
}"
}

fit_nomad() {
  local spec="${*: -1}" count
  case "$1 $2" in
    "node status")
      [[ ! -e "$FIT/nodes-fail" ]] || return 1
      cat "$FIT/nodes"
      [[ -e "$FIT/nodes-cut" ]] || echo end
      ;;
    "job plan")
      count="$(fit_count_of "$spec" || echo "?")"
      echo "plan ${count}" >>"$FIT/calls"
      printf '%s\n' '+/- Job: "fit"' "+/- Task Group: \"game\" (1 create/destroy update)" "  +/- Count: \"3\" => \"${count}\" (forces destroy)"
      cat "$FIT/diff"
      printf '%s\n' '' 'Scheduler dry-run:' '- All tasks successfully allocated.' '' 'Job Modify Index: 7'
      return 1
      ;;
    "job run")
      count="$(fit_count_of "$spec" || echo "?")"
      echo "run ${count} $*" | sed 's| [^ ]*/fit.nomad.hcl$||' >>"$FIT/calls"
      if [[ -e "$FIT/lose" ]]; then
        cp "$FIT/lose" "$FIT/nodes"
        [[ -e "$FIT/lose-always" ]] || rm "$FIT/lose"
        exec sleep 30
      fi
      [[ ! -e "$FIT/hang" ]] || exec sleep 30
      if [[ -e "$FIT/fail" ]]; then
        echo "Deployment failed"
        return 1
      fi
      echo "Deployment successful"
      ;;
    "job status") ;;
    *)
      echo "unexpected nomad invocation: $*" >&2
      return 96
      ;;
  esac
}

# Runs main against the fake. Sets fit_rc and fit_calls.
fit_run() {
  : >"$FIT/calls"
  fit_rc=0
  (
    nomad() { fit_nomad "$@"; }
    # shellcheck disable=SC2030,SC2034
    FIT_POLL=0.1 FIT_RUN_TIMEOUT="${FIT_TEST_TIMEOUT:-20}"
    main
  ) >"$FIT/log" 2>&1 || fit_rc=$?
  fit_calls="$(sed 's/ job run.*//' "$FIT/calls" | tr '\n' ',')"
}
fit_logged() { grep -qF -- "$1" "$FIT/log"; }
fit_reset() {
  rm -f "$FIT"/*
  printf '%s\n' '      +/- image: "app:1.0" => "app:1.1"' >"$FIT/diff"
  fit_nodes ready ready ready
}

rm -rf "$TMP/tree/nomad_jobs"
fit_job
fit_reset
fit_run
check "fit: all clients up keeps the full count" assert_eq "${fit_rc} ${fit_calls}" "0 plan 3,run 3,"
check "fit: the run keeps the check index" grep -qxF 'run 3 job run -check-index 7 -namespace=default -no-color' "$FIT/calls"

for gone in down ineligible draining initializing disconnected; do
  fit_reset
  fit_nodes ready "$gone" ready
  fit_run
  check "fit: a ${gone} client lowers the count" assert_eq "${fit_rc} ${fit_calls}" "0 plan 2,run 2,"
done
check "fit: the lowered count is submitted with the check index" grep -qxF 'run 2 job run -check-index 7 -namespace=default -no-color' "$FIT/calls"
check "fit: the lowered count is announced" fit_logged "nomad_jobs/scrapjack/fit.nomad.hcl: 2 of 3 clients available, using count 2."
check "fit: messages name the job file" fit_logged "deployment succeeded: nomad_jobs/scrapjack/fit.nomad.hcl"
check "fit: the job file keeps its count" assert_eq "$(fit_count_of "$TMP/tree/nomad_jobs/scrapjack/fit.nomad.hcl")" "3"

fit_reset
fit_nodes down down down
fit_run
check "fit: the count never drops below 1" assert_eq "${fit_rc} ${fit_calls}" "0 plan 1,run 1,"
fit_reset
fit_nodes ready ready ready ready
fit_run
check "fit: extra clients do not raise the count" assert_eq "${fit_rc} ${fit_calls}" "0 plan 3,run 3,"
fit_reset
fit_nodes ready ready
echo "elsewhere ready eligible false" >>"$FIT/nodes"
fit_run
check "fit: clients in other datacenters do not count" assert_eq "${fit_rc} ${fit_calls}" "0 plan 2,run 2,"

for broken in nodes-fail nodes-cut; do
  fit_reset
  : >"$FIT/$broken"
  fit_run
  check "fit: ${broken} submits nothing" assert_eq "${fit_rc} ${fit_calls}" "1 "
done
check "fit: unreadable clients are reported" fit_logged "cannot count available clients"

fit_reset
fit_nodes ready ready down
printf '%s\n' '      +/- image: "app:1.1" => "app:1.0"' >"$FIT/diff"
fit_run
check "fit: an image downgrade is refused at a lower count" assert_eq "${fit_rc} ${fit_calls}" "1 plan 2,"
printf '%s\n' '      +/- CPU: "2400" => "1500"' >"$FIT/diff"
fit_run
check "fit: a decrease is refused at a lower count" assert_eq "${fit_rc} ${fit_calls}" "1 plan 2,"
check "fit: the refusal names the job" fit_logged "declare it with Allow-Resource-Decrease: fit"
RECONCILE_ALLOW_DECREASE=fit fit_run
check "fit: a declared decrease applies at a lower count" assert_eq "${fit_rc} ${fit_calls}" "0 plan 2,run 2,"

fit_reset
: >"$FIT/fail"
fit_run
check "fit: a failed deployment still fails" assert_eq "${fit_rc} ${fit_calls}" "1 plan 3,run 3,"
check "fit: a failed deployment is reported as before" fit_logged "(nomad job run exit 1) Deployment failed"

fit_reset
fit_nodes ready down ready
mv "$FIT/nodes" "$FIT/lose"
fit_nodes ready ready ready
fit_run
check "fit: a client lost mid-deploy leads to a new plan" assert_eq "${fit_rc} ${fit_calls}" "0 plan 3,run 3,plan 2,run 2,"
check "fit: the lost client is announced" fit_logged "a client went away during the deployment"

fit_reset
fit_nodes ready down ready
mv "$FIT/nodes" "$FIT/lose"
fit_nodes ready ready ready
: >"$FIT/lose-always"
FIT_TEST_TIMEOUT=2 fit_run
check "fit: a deploy that outlasts the limit fails" assert_eq "${fit_rc} ${fit_calls}" "1 plan 3,run 3,plan 2,run 2,"
check "fit: the limit is reported" fit_logged "deployment failed: nomad_jobs/scrapjack/fit.nomad.hcl (stopped waiting after 2s"

fit_reset
: >"$FIT/hang"
write_job "nomad_jobs/tailscale/fit.nomad.hcl" 'job "later" { group "g" {} }'
FIT_TEST_TIMEOUT=1 fit_run
check "fit: the limit stops reconcile like any failed deployment" assert_eq "${fit_rc} ${fit_calls}" "1 plan 3,run 3,"
rm -rf "$TMP/tree/nomad_jobs/tailscale"

fit_reset
fit_job 'fit_count_to_nodes = "true"' 'count = 2'
fit_run
check "fit: two count lines are refused" assert_eq "${fit_rc} ${fit_calls}" "1 "
fit_job '# fit_count_to_nodes = "true"'
: >"$FIT/nodes-fail"
fit_run
check "fit: a job without the key reads no clients" assert_eq "${fit_rc} ${fit_calls}" "0 plan 3,run 3,"
fit_job 'version = "1"' $'meta {\n      fit_count_to_nodes = "true"\n    }'
fit_off() { ! fits_count "$TMP/tree/nomad_jobs/scrapjack/fit.nomad.hcl"; }
check "fit: only job-level meta opts in" fit_off
rm -rf "$TMP/tree/nomad_jobs"

WF="$ROOT/.github/workflows/reconcile.yml"
check "workflow has no pull_request" bash -c "! grep -q pull_request '$WF'"
check "workflow is self-hosted" grep -q 'self-hosted, homelab' "$WF"
check "workflow does not cancel in progress" grep -q 'cancel-in-progress: false' "$WF"
check "workflow sets nomad addr" grep -q 'NOMAD_ADDR: http://192.168.68.65:4646' "$WF"
check "workflow comment tracks deployment" grep -q 'until the deployment succeeds' "$WF"
check "workflow shares the cluster lock" grep -q 'group: homelab-cluster' "$WF"
check "workflow records registered tasks" grep -q 'RECONCILE_STATUS: "1"' "$WF"
# Actions keeps the first ten notices of a step. The registered tasks alone
# fill that, so they must not share the reconcile step.
check "only the status step records registered tasks" awk '
  /^      - name: / { step = $0 }
  /RECONCILE_STATUS:/ { n++; if (step !~ /- name: Record registered jobs$/) bad = 1 }
  END { exit (bad || n != 1) }
' "$WF"
check "workflow turns off nomad CLI hints" grep -q 'NOMAD_CLI_SHOW_HINTS: "0"' "$WF"
check "workflow reads the management token file" grep -q '/home/agent/.nomad-management-token' "$WF"
check "workflow does not delete ACL policies" bash -c "! grep -q 'policy delete' '$WF'"
check "workflow does not mint ACL tokens" bash -c "! grep -q 'token create' '$WF'"
check "acl policy apply is gated to main" awk '
  /- name: Apply ACL policies$/ { in_step = 1; next }
  in_step && /^        if: github\.ref == '\''refs\/heads\/main'\''$/ { found = 1; next }
  in_step && /^        run:/ { exit !found }
  END { exit !found }
' "$WF"
check "workflow fetches history for the pushed range" grep -q 'fetch-depth: 0' "$WF"
check "workflow passes the pushed range" bash -c "grep -qF 'RECONCILE_BEFORE: \${{ github.event.before }}' '$WF' && grep -qF 'RECONCILE_AFTER: \${{ github.event.after }}' '$WF'"
check "workflow dispatch takes the decrease input" awk '
  /^  workflow_dispatch:/ { in_dispatch = 1; next }
  in_dispatch && /^  [^ ]/ { in_dispatch = 0 }
  in_dispatch && /^      allow_resource_decrease:$/ { found = 1 }
  END { exit !found }
' "$WF"
check "workflow passes the decrease input" grep -qF 'RECONCILE_ALLOW_DECREASE: ${{ inputs.allow_resource_decrease }}' "$WF"
check "workflow expressions reach the script only through env" bash -c "! grep -F '\${{' '$WF' | grep -vqE '^ +RECONCILE_[A-Z_]+: \\$\\{\\{ [a-z_.]+ \\}\\}$'"

PATCH="$ROOT/.github/workflows/patch-infra.yml"
check "patch workflow has no pull_request" bash -c "! grep -q pull_request '$PATCH'"
check "patch workflow is self-hosted" grep -q 'self-hosted, homelab' "$PATCH"
check "patch workflow does not cancel in progress" grep -q 'cancel-in-progress: false' "$PATCH"
check "patch workflow shares the cluster lock" grep -q 'group: homelab-cluster' "$PATCH"
check "patch workflow can be dispatched" grep -q 'workflow_dispatch' "$PATCH"
check "patch workflow has no schedule" bash -c "! grep -Eq '^[[:space:]]*schedule:' '$PATCH'"
check "patch workflow runs the patch playbook" grep -q 'playbooks/patch_cluster.yml' "$PATCH"
check "patch ssh keeps host key checking" bash -c "! grep -q 'StrictHostKeyChecking=no' '$PATCH' && ! grep -q 'UserKnownHostsFile=/dev/null' '$PATCH' && ! grep -q 'ANSIBLE_HOST_KEY_CHECKING' '$PATCH'"
check "patch workflow passes the actions token" grep -q 'GITHUB_TOKEN: ${{ secrets.GITHUB_TOKEN }}' "$PATCH"
check "patch playbook creates the result directory" grep -q 'state: directory' "$ROOT/bootstrap/nomad/playbooks/patch_cluster.yml"
check "patch workflow does not run on push" bash -c "! grep -Eq '^[[:space:]]*push:' '$PATCH'"
check "patch workflow reports node status" grep -q 'scripts/nomad-nodes-ready.py' "$PATCH"
check "patch workflow sets nomad addr" grep -q 'NOMAD_ADDR: http://192.168.68.65:4646' "$PATCH"
check "patch workflow fails if a node is not ready" grep -q 'a nomad node is not ready after patch' "$PATCH"
check "patch workflow publishes per-host results" grep -q 'homelab-patch-results' "$PATCH"
check "patch playbook records apt result" grep -q 'apt_changed=' "$ROOT/bootstrap/nomad/playbooks/patch_cluster.yml"
check "patch workflow passes runner addresses" grep -q 'patch_runner_ips' "$PATCH"
check "patch playbook detects the runner by address" grep -q 'host_is_runner' "$ROOT/bootstrap/nomad/playbooks/patch_cluster.yml"
check "patch playbook stops the roll when a client fails" grep -q 'any_errors_fatal: true' "$ROOT/bootstrap/nomad/playbooks/patch_cluster.yml"
check "patch playbook undrains a failed client" grep -q 'drain disabled so the node can take work again' "$ROOT/bootstrap/nomad/playbooks/patch_cluster.yml"
check "drain wait outlasts the deadline" awk '
  /Wait for drain to complete/ { waiting = 1 }
  waiting && /retries:/ { if (($2 + 0) < 120) exit 1; found = 1; waiting = 0 }
  END { exit !found }
' "$ROOT/bootstrap/nomad/playbooks/patch_cluster.yml"
check "drain wait ignores LastDrain" bash -c "! grep -vE '^[[:space:]]*#' '$ROOT/bootstrap/nomad/playbooks/patch_cluster.yml' | grep -q LastDrain"
check "client reboot waits for a slow card" grep -q 'reboot_timeout: 1200' "$ROOT/bootstrap/nomad/playbooks/patch_cluster.yml"
check "client result failure does not stop the server" awk '
  /Record host patch result for the CI notice/ { n++ }
  n == 1 && /failed_when: false/ { found = 1 }
  n == 1 && /^- name: Patch Nomad Server/ { exit !found }
  END { exit !(n >= 1 && found) }
' "$ROOT/bootstrap/nomad/playbooks/patch_cluster.yml"
check "patch result is recorded after the client is back" awk '
  /Record host patch result for the CI notice/ { if (!seen) exit 1; found = 1 }
  /Stop the roll after the client is eligible again/ { seen = 1 }
  END { exit !(seen && found) }
' "$ROOT/bootstrap/nomad/playbooks/patch_cluster.yml"

READY="$ROOT/.github/workflows/patch-ready.yml"
check "post-reboot check passes the actions token" grep -q 'GITHUB_TOKEN: ${{ secrets.GITHUB_TOKEN }}' "$READY"
check "recheck attempt is not interpolated into the script" bash -c "! grep -q 'attempt=\"\${{ github.event.inputs.attempt' '$READY'"
check "patch workflow queues the post-reboot check" grep -q 'workflows/patch-ready.yml/dispatches' "$PATCH"
check "post-reboot check is not on push" bash -c "! grep -Eq '^[[:space:]]*push:' '$READY'"
check "post-reboot check is dispatched" grep -q 'workflow_dispatch:' "$READY"
check "post-reboot check stays on the homelab runner" bash -c "! grep -q 'ubuntu-latest' '$READY'"
check "post-reboot check requeues while reboot is scheduled" grep -q 'requeued Nomad recheck attempt' "$READY"
check "post-reboot check uses nomad addr" grep -q 'NOMAD_ADDR: http://192.168.68.65:4646' "$READY"
check "post-reboot check shares the cluster lock" grep -q 'group: homelab-cluster' "$READY"
check "post-reboot check waits for three clients" grep -q 'nomad-nodes-ready.py" --min 3 ' "$READY"
check "patch workflow requires three ready clients" grep -q 'nomad-nodes-ready.py" --min 3 ' "$PATCH"
check "patch workflow defers the runner reboot" grep -q 'patch_defer_runner_reboot=true' "$PATCH"
check "patch workflow reboots the runner after the readiness check" awk '
  /a nomad node is not ready after patch/ { failed = 1 }
  /workflows\/patch-ready.yml\/dispatches/ { if (!failed) exit 1; dispatched = 1 }
  /shutdown -r \+1/ { if (!dispatched) exit 1; found = 1 }
  END { exit !(failed && dispatched && found) }
' "$PATCH"
check "patch workflow bounds the nomad status call" grep -q 'nomad-nodes-ready.py" .*--timeout 15' "$PATCH"
check "post-reboot check bounds the nomad status call" grep -q 'nomad-nodes-ready.py" .*--timeout 15' "$READY"
check "patch workflow waits for clients after an in-band server reboot" grep -q 'nomad-nodes-ready.py" .*--attempts 18' "$PATCH"
check "post-reboot check waits for clients to rejoin" grep -q 'nomad-nodes-ready.py" .*--attempts 18' "$READY"
for wf_path in "$PATCH" "$READY"; do
  wf_name="$(basename "$wf_path")"
  check "${wf_name} turns off nomad CLI hints" grep -q 'NOMAD_CLI_SHOW_HINTS: "0"' "$wf_path"
  check "${wf_name} reads node status only through the JSON check" bash -c "! grep -q 'nomad node status' '$wf_path'"
  check "${wf_name} runs the checked-out readiness script" grep -q '"${GITHUB_WORKSPACE}/scripts/nomad-nodes-ready.py"' "$wf_path"
done
check "manual runner reboot waits until nomad answers" awk '
  /Wait for Nomad server to be ready/ { waited = 1 }
  /shutdown -r \+2/ { if (!waited) exit 1; found = 1 }
  END { exit !(waited && found) }
' "$ROOT/bootstrap/nomad/playbooks/patch_cluster.yml"
check "playbook can leave the runner reboot to CI" grep -q 'patch_defer_runner_reboot' "$ROOT/bootstrap/nomad/playbooks/patch_cluster.yml"

TESTWF="$ROOT/.github/workflows/test.yml"
check "test workflow runs on pull requests" grep -Eq '^[[:space:]]*pull_request:' "$TESTWF"
check "test workflow runs on pushes to main" awk '
  /^[[:space:]]*push:/ { in_push = 1; next }
  in_push && /^[[:space:]]*- main$/ { found = 1 }
  in_push && /^[^[:space:]]/ { in_push = 0 }
  END { exit !found }
' "$TESTWF"
check "test workflow is GitHub-hosted" assert_eq "$(grep 'runs-on:' "$TESTWF" | tr -d ' ')" "runs-on:ubuntu-latest"
check "test workflow can only read contents" assert_eq "$(grep -A1 'permissions:' "$TESTWF")" $'permissions:\n  contents: read'
check "test workflow uses no secrets" bash -c "! grep -v '^[[:space:]]*#' '$TESTWF' | grep -q secrets"
check "test workflow runs every repo test" grep -qF 'scripts/*_test.sh' "$TESTWF"

# Pull request code must never reach the homelab runner. It holds Nomad tokens.
pr_workflows_are_hosted() {
  local wf body bad=0
  for wf in "$ROOT"/.github/workflows/*.yml; do
    body="$(grep -v '^[[:space:]]*#' "$wf")"
    if [[ "$body" == *pull_request* && "$body" == *self-hosted* ]]; then
      echo "${wf}: pull request workflow uses the self-hosted runner" >&2
      bad=1
    fi
  done
  return "$bad"
}
check "pull request workflows never use the self-hosted runner" pr_workflows_are_hosted
check "no workflow uses pull_request_target" bash -c "! grep -q pull_request_target '$ROOT'/.github/workflows/*.yml"

# A workload identity reads only nomad/jobs/<job>, .../<group>, and
# .../<group>/<task> without a policy. A job or group path is shared with
# sibling tasks, so each template must read its own task path.
nomad_vars_use_task_paths() {
  awk '
    function quoted(s) { sub(/^[^"]*"/, "", s); sub(/".*$/, "", s); return s }
    FNR == 1 { job = ""; group = ""; task = ""; in_secret = 0 }
    /^[[:space:]]*job[[:space:]]+"/ { job = quoted($0) }
    /^[[:space:]]*group[[:space:]]+"/ { group = quoted($0); task = "" }
    /^[[:space:]]*task[[:space:]]+"/ { task = quoted($0) }
    {
      line = $0
      while (match(line, /nomadVar[[:space:]]+"[^"]*"/)) {
        path = quoted(substr(line, RSTART, RLENGTH))
        want = "nomad/jobs/" job "/" group "/" task
        if (path != want) { print FILENAME ": " path " is not " want > "/dev/stderr"; bad = 1 }
        n++
        line = substr(line, RSTART + RLENGTH)
      }
      # A secret block reads a variable through the same workload identity.
      if ($0 ~ /^[[:space:]]*secret[[:space:]]+"/) in_secret = 1
      else if (in_secret && $0 ~ /^[[:space:]]*path[[:space:]]*=/) {
        path = quoted($0)
        want = "nomad/jobs/" job "/" group "/" task
        if (path != want) { print FILENAME ": " path " is not " want > "/dev/stderr"; bad = 1 }
        n++
      } else if ($0 ~ /^[[:space:]]*}/) in_secret = 0
    }
    END { exit (bad || n == 0) }
  ' "$@"
}

mapfile -t JOB_FILES < <(find "$ROOT/nomad_jobs" -name '*.nomad.hcl' | sort)
check "every nomadVar reads its own task path" nomad_vars_use_task_paths "${JOB_FILES[@]}"
write_job "nomad_jobs/tailscale/shared.nomad.hcl" 'job "shared" {
  group "g" {
    task "t" {
      template {
        data = <<EOT
{{ with nomadVar "nomad/jobs/shared/g/t" }}{{ end }}
{{ with nomadVar "nomad/jobs/shared" }}{{ end }}
EOT
      }
    }
  }
}'
rejects_shared_path() { ! nomad_vars_use_task_paths "$1" 2>/dev/null; }
check "a job-level nomadVar is rejected" rejects_shared_path "$TMP/tree/nomad_jobs/tailscale/shared.nomad.hcl"
write_job "nomad_jobs/scrapjack/shared.nomad.hcl" 'job "shared" {
  group "g" {
    task "t" {
      secret "s" {
        provider = "nomad"
        path     = "nomad/jobs/shared"
      }
    }
  }
}'
check "a job-level secret path is rejected" rejects_shared_path "$TMP/tree/nomad_jobs/scrapjack/shared.nomad.hcl"
check "scrapjack reads its own secret path" nomad_vars_use_task_paths "$ROOT/nomad_jobs/scrapjack/scrapjack.nomad.hcl"

TS="$ROOT/nomad_jobs/tailscale/tailscale-proxy.nomad.hcl"
check "render task has an env workload identity" awk '
  /^[[:space:]]*task[[:space:]]+"/ { in_render = ($0 ~ /"render"/) }
  in_render && /^[[:space:]]*identity[[:space:]]*\{/ { in_id = 1 }
  in_id && /^[[:space:]]*env[[:space:]]*=[[:space:]]*true/ { found = 1 }
  in_id && /^[[:space:]]*\}/ { in_id = 0 }
  END { exit !found }
' "$TS"
check "render reads NOMAD_TOKEN" grep -q 'TOKEN = os.environ.get("NOMAD_TOKEN", "")' "$TS"
check "render sends the token on service lookups" grep -q 'headers={"X-Nomad-Token": TOKEN}' "$TS"

RENDER_DIR="$TMP/render"
mkdir -p "$RENDER_DIR"
awk '
  /^[[:space:]]*task[[:space:]]+"/ { in_render = ($0 ~ /"render"/) }
  in_render && /<<EOF$/ { in_data = 1; next }
  in_data && /^EOF$/ { exit }
  in_data { print }
' "$TS" | sed 's/\$\${/${/g' >"$RENDER_DIR/render.py"

# Renders with only the services that remain, so a lookup of any other
# service fails the render.
remaining_sites() {
  TS_TAILNET=example.ts.net timeout 30 python3 - "$RENDER_DIR" <<'PY'
import importlib.util, re, sys

spec = importlib.util.spec_from_file_location("render", sys.argv[1] + "/render.py")
r = importlib.util.module_from_spec(spec)
spec.loader.exec_module(r)
services = {"grafana": ("10.0.0.1", 3000), "prometheus": ("10.0.0.1", 9090), "scrapjack": ("10.0.0.2", 20000)}
r.svc = services.__getitem__
caddy = r.render()
assert sorted(re.findall(r"bind tailscale/(\S+)", caddy)) == sorted(services), caddy
assert sorted(re.findall(r"hostname (\S+)", caddy)) == sorted(services), caddy
PY
}
check "render serves only grafana, prometheus, and scrapjack" remaining_sites
check "tailscale-proxy runs only render and caddy" assert_eq \
  "$(sed -n 's/^[[:space:]]*task[[:space:]]*"\([^"]*\)".*/\1/p' "$TS" | tr '\n' ' ')" "render caddy "

# The game site never depends on the game service, so a restarting game
# server leaves the Caddyfile unchanged.
game_site_case() {
  TS_TAILNET=example.ts.net timeout 30 python3 - "$RENDER_DIR" <<'PY'
import importlib.util, sys

spec = importlib.util.spec_from_file_location("render", sys.argv[1] + "/render.py")
r = importlib.util.module_from_spec(spec)
spec.loader.exec_module(r)
services = {"grafana": ("10.0.0.1", 3000), "prometheus": ("10.0.0.1", 9090)}
asked = []

def svc(name):
    asked.append(name)
    if name not in services:
        raise RuntimeError(f"no instances for {name}")
    return services[name]

r.svc = svc
before = r.render()
assert "https://scrapjack.example.ts.net {\n  bind tailscale/scrapjack\n" in before
assert "auth_key {env.TS_AUTHKEY_SCRAPJACK}\n      tags tag:scrapjack" in before
services["scrapjack"] = ("10.0.0.2", 20000)
assert r.render() == before
assert "scrapjack" not in asked
# The other sites stay required.
del services["grafana"]
try:
    r.render()
except RuntimeError:
    sys.exit(0)
sys.exit("a missing grafana service must still fail the render")
PY
}
check "the game site does not depend on the game service" game_site_case
check "caddy gets the game site's auth key" grep -qxF 'TS_AUTHKEY_SCRAPJACK={{ .TS_AUTHKEY_SCRAPJACK }}' "$TS"
check "render script has no template delimiters" bash -c "! grep -qF -e '[[' -e ']]' -e '\${' -e '%{' '$RENDER_DIR/render.py'"

# The game site's own limits and routes. The other sites keep the plain
# proxy block.
game_site_limits() {
  TS_TAILNET=example.ts.net timeout 30 python3 - "$RENDER_DIR" <<'PY'
import importlib.util, re, sys

spec = importlib.util.spec_from_file_location("render", sys.argv[1] + "/render.py")
r = importlib.util.module_from_spec(spec)
spec.loader.exec_module(r)
r.svc = lambda name: ("10.0.0.2", 20000)
caddy = r.render()
assert caddy.count("{") == caddy.count("}")
# Caddy uses the first matching servers block and ignores the rest.
own = caddy.index("  servers tailscale/scrapjack:443 {\n    protocols h1 h2\n")
assert own < caddy.index("  servers {\n    protocols h1 h2\n  }\n")
head, game = caddy.split("https://scrapjack.example.ts.net {\n")
assert "https://grafana.example.ts.net {\n  bind tailscale/grafana\n  reverse_proxy 10.0.0.2:20000\n}\n" in head
assert "request_body" not in head

# Limits and response headers sit at the top of the site, above every route.
top = game.split("  handle_path ")[0]
for want in ("  @hidden path /healthz /healthz/* /peer /peer/*\n  handle @hidden {\n    respond 404\n  }\n",
             "  request_body {\n    max_size 64KiB\n  }\n",
             "  header {\n    -Server\n    -X-Powered-By\n  }\n",
             "  header ?X-Content-Type-Options nosniff\n",
             "  header ?Referrer-Policy same-origin\n",
             "  header ?X-Frame-Options SAMEORIGIN\n"):
    assert want in top, want

shared = ["header_up X-Real-IP {remote_host}", "header_up -Forwarded", "header_up -X-Client-IP",
          "header_up -X-Cluster-Client-IP", "header_up -True-Client-IP", "header_up -CF-Connecting-IP",
          "header_up -Fastly-Client-IP", "header_up -X-SJ-*", "header_up -Tailscale-*",
          "stream_close_delay 1h", "transport http {", "dial_timeout 3s", "response_header_timeout 30s", "}"]
front = ["lb_policy first", "lb_try_duration 5s", "fail_duration 10s", "max_fails 1",
         "health_uri /healthz", "health_interval 3s", "health_timeout 2s", "health_fails 2"]
proxies = [(m.group(2).split(), [l.strip() for l in m.group(3).splitlines()])
           for m in re.finditer(r"^( *)reverse_proxy ([^\n]*) \{\n(.*?)^\1\}$", game, re.M | re.S)]
ups = list(r.GAME_UPSTREAMS)
assert len(ups) == 3 and game.count("reverse_proxy") == len(proxies) == 4
assert proxies == [([u], shared) for u in ups] + [(ups, front + shared)], proxies

# Each numbered path takes only WebSocket upgrades to a room on that server.
routes = re.findall(r"^  handle_path /n/(\d)/\* \{\n(.*?)^  \}$", game, re.M | re.S)
assert [n for n, _ in routes] == ["1", "2", "3"]
for n, body in routes:
    lines = [l.strip() for l in body.splitlines()]
    assert lines[:8] == [f"@room{n} {{", "method GET", 'header_regexp Connection "(?i)(^|[ ,])upgrade($|[ ,])"',
                         "header_regexp Upgrade (?i)^websocket$",
                         "path_regexp ^/[A-Za-z0-9_-]{1,64}/[A-Za-z0-9_-]{1,64}$",
                         "not path /healthz/* /peer/*", "}", f"handle @room{n} {{"], lines[:8]
    assert lines[8] == f"reverse_proxy {ups[int(n) - 1]} {{"
    assert lines[-3:] == ["handle {", "respond 404", "}"]
assert "  @nodes path /n /n/*\n  handle @nodes {\n    respond 404\n  }\n\n  handle {\n    reverse_proxy " in game

# These would close or stall live WebSockets.
for line in caddy.splitlines():
    word = (line.split() or [""])[0]
    assert word not in ("stream_timeout", "read_timeout", "write_timeout", "write", "max_conns_per_host", "trusted_proxies"), line
PY
}
check "game site has its own limits on every route" game_site_limits

GAME="$ROOT/nomad_jobs/scrapjack/scrapjack.nomad.hcl"
# Value of one key in the game task's env block, without quotes.
game_env() {
  awk -v key="$2" '
    /^[[:space:]]*env[[:space:]]*\{/ { in_env = 1; next }
    in_env && /^[[:space:]]*\}/ { in_env = 0 }
    in_env && $1 == key && $2 == "=" { v = $0; sub(/^[^"]*"/, "", v); sub(/".*$/, "", v); print v }
  ' "$1"
}
game_env_is() { [[ "$(game_env "$1" "$2")" == "$3" ]]; }
# Looks at the whole file outside comments, so a template cannot set them.
game_lacks() {
  local body
  body="$(grep -Ev '^[[:space:]]*(#|//)' "$1")" || return 1
  ! grep -Eq "(^|[^A-Za-z0-9_])$2([^A-Za-z0-9_]|$)" <<<"$body"
}
game_rejects() { ! "$@"; }

# The image leaves multiplayer off. A template or a command line flag would
# override the env block, so the flag may appear once and only there.
game_multiplayer_on() {
  local body
  body="$(grep -Ev '^[[:space:]]*(#|//)' "$1")" || return 1
  game_env_is "$1" SJ_MULTIPLAYER 1 &&
    [[ "$(grep -o SJ_MULTIPLAYER <<<"$body" | wc -l)" -eq 1 ]] &&
    ! grep -Eq -- '--(multiplayer|dev)' <<<"$body"
}
check "scrapjack turns multiplayer on" game_multiplayer_on "$GAME"
check "scrapjack runs in production mode" game_env_is "$GAME" NODE_ENV production
check "scrapjack does not set SJ_DEV" game_lacks "$GAME" SJ_DEV
check "scrapjack does not set SJ_LIMITS" game_lacks "$GAME" SJ_LIMITS
check "scrapjack allows its own origin" game_env_is "$GAME" ALLOWED_ORIGINS \
  "https://scrapjack.$(sed -n 's/^[[:space:]]*TS_TAILNET[[:space:]]*=[[:space:]]*"\(.*\)"$/\1/p' "$TS")"

sed 's/SJ_MULTIPLAYER *=.*/SJ_MULTIPLAYER = "0"/' "$GAME" >"$TMP/game-off.hcl"
sed '/SJ_MULTIPLAYER/d' "$GAME" >"$TMP/game-unset.hcl"
sed 's/SJ_MULTIPLAYER/# SJ_MULTIPLAYER/' "$GAME" >"$TMP/game-commented.hcl"
sed 's/MAX_ROOMS/SJ_DEV = "1"\n        SJ_LIMITS = "off"\n        MAX_ROOMS/' "$GAME" >"$TMP/game-dev.hcl"
check "scrapjack with multiplayer off is rejected" game_rejects game_multiplayer_on "$TMP/game-off.hcl"
check "scrapjack without the multiplayer flag is rejected" game_rejects game_multiplayer_on "$TMP/game-unset.hcl"
check "scrapjack with a commented-out flag is rejected" game_rejects game_multiplayer_on "$TMP/game-commented.hcl"
sed 's/init *=.*/args = ["--multiplayer=0"]/' "$GAME" >"$TMP/game-args.hcl"
check "scrapjack with a command line override is rejected" game_rejects game_multiplayer_on "$TMP/game-args.hcl"
check "scrapjack with SJ_DEV is rejected" game_rejects game_lacks "$TMP/game-dev.hcl" SJ_DEV
check "scrapjack with SJ_LIMITS is rejected" game_rejects game_lacks "$TMP/game-dev.hcl" SJ_LIMITS

# The bridge gateway plus every client address that Prometheus scrapes.
game_trusts_clients() {
  local want got
  want="$({
    echo 172.26.64.1/32
    sed -n 's/.*targets: \["\([0-9.]*\):9100"\].*/\1\/32/p' "$ROOT/nomad_jobs/observability/prometheus.nomad.hcl"
  } | sort)"
  got="$(game_env "$GAME" TRUSTED_PROXIES | tr ',' '\n' | sort)"
  [[ "$(wc -l <<<"$want")" -gt 1 ]] && assert_eq "$got" "$want"
}
check "scrapjack trusts only the cluster's proxy addresses" game_trusts_clients

# One static port outside Nomad's dynamic range that no other job reserves.
game_owns_port() {
  local port
  port="$(sed -n 's/^[[:space:]]*static[[:space:]]*=[[:space:]]*\([0-9]*\).*/\1/p' "$GAME")"
  [[ "$port" =~ ^[0-9]+$ ]] && ((port > 1024 && port < 65536 && (port < 20000 || port > 32000))) || return 1
  [[ "$(grep -rE --include='*.hcl' "^[[:space:]]*static[[:space:]]*=[[:space:]]*${port}([^0-9]|\$)" "$ROOT/nomad_jobs" "$ROOT/tests" | wc -l)" -eq 1 ]]
}
check "scrapjack has its own port outside the dynamic range" game_owns_port

check "each scrapjack copy runs two group matches at a time" game_env_is "$GAME" MAX_RAIDS 2
check "each scrapjack copy holds six rooms" game_env_is "$GAME" MAX_ROOMS 6

# SJ_PEERS, the proxy's upstreams and the client addresses that Prometheus
# scrapes must be the same list. The order is the server numbering.
game_peers_agree() {
  TS_TAILNET="$(sed -n 's/^[[:space:]]*TS_TAILNET[[:space:]]*=[[:space:]]*"\(.*\)"$/\1/p' "$TS")" \
    timeout 30 python3 - "$1" "$RENDER_DIR" "$ROOT/nomad_jobs/observability/prometheus.nomad.hcl" "$ROOT/bootstrap/inventory.yml" <<'PY'
import importlib.util, re, sys

job, render, prom, inventory = sys.argv[1:]
spec = importlib.util.spec_from_file_location("render", render + "/render.py")
r = importlib.util.module_from_spec(spec)
spec.loader.exec_module(r)
body = "".join(l for l in open(job) if not l.lstrip().startswith(("#", "//")))

def one(pattern):
    hits = re.findall(pattern, body, re.M)
    if len(hits) != 1:
        sys.exit(f"want one match of {pattern}, found {len(hits)}")
    return hits[0]

def env(key):
    one(rf"\b{key}\b")
    return one(rf'^\s*{key}\s*=\s*"([^"]*)"')

clients = re.findall(r"^\s*(pinode\d+):", open(inventory).read().split("nomad_clients:")[1], re.M)
address = {node: ip for ip, node in re.findall(r'targets: \["([0-9.]+):9100"\]\s*labels:\s*node: "([^"]+)"', open(prom).read())}
port = one(r"^\s*static\s*=\s*(\d+)")
want = [f"{address[c]}:{port}" for c in sorted(clients)]
if len(want) < 2:
    sys.exit("found fewer than two clients")
for name, got in (("SJ_PEERS", env("SJ_PEERS").split(",")), ("proxy upstreams", list(r.GAME_UPSTREAMS))):
    if got != want:
        sys.exit(f"{name} {got} differ from the clients {want}")
site = r.game_site()
for n, u in enumerate(want, 1):
    if not re.search(rf"handle_path /n/{n}/\* \{{\n(?:(?!handle_path).)*?reverse_proxy {re.escape(u)} \{{", site, re.S):
        sys.exit(f"/n/{n}/ does not lead to {u}")

if one(r"^\s*count\s*=\s*(\d+)") != str(len(want)):
    sys.exit("count differs from the number of servers")
one(r'^\s*operator\s*=\s*"distinct_hosts"\s*\n\s*value\s*=\s*"true"')
if env("SJ_SELF") != "${attr.unique.network.ip-address}":
    sys.exit("SJ_SELF must be the client's address")
if env("SJ_PUBLIC") != f"https://scrapjack.{r.TAILNET}/n/{{n}}":
    sys.exit("SJ_PUBLIC must be the /n/{n} path of the game site")
PY
}
check "scrapjack peers, proxy upstreams and client addresses agree" game_peers_agree "$GAME"
game_peers_rejected() { ! cmp -s "$GAME" "$1" && ! game_peers_agree "$1" 2>/dev/null; }
sed -E 's/(SJ_PEERS *= *")([^,]*),([^,]*),/\1\3,\2,/' "$GAME" >"$TMP/game-order.hcl"
sed -E 's/(SJ_PEERS *= *"[^"]*):[0-9]+"/\1:18481"/' "$GAME" >"$TMP/game-port.hcl"
sed 's/count *=.*/count = 2/' "$GAME" >"$TMP/game-count.hcl"
sed 's/distinct_hosts/distinct_property/' "$GAME" >"$TMP/game-hosts.hcl"
sed 's/SJ_SELF *=.*/SJ_SELF = "${NOMAD_IP_http}"/' "$GAME" >"$TMP/game-self.hcl"
sed 's|/n/{n}|/s/{n}|' "$GAME" >"$TMP/game-public.hcl"
check "scrapjack peers in another order are rejected" game_peers_rejected "$TMP/game-order.hcl"
check "a scrapjack peer on another port is rejected" game_peers_rejected "$TMP/game-port.hcl"
check "a scrapjack count unlike the peers is rejected" game_peers_rejected "$TMP/game-count.hcl"
check "scrapjack copies sharing a client are rejected" game_peers_rejected "$TMP/game-hosts.hcl"
check "another SJ_SELF is rejected" game_peers_rejected "$TMP/game-self.hcl"
check "another SJ_PUBLIC path is rejected" game_peers_rejected "$TMP/game-public.hcl"

# The release script raises one image line in this job, group and task.
check "scrapjack keeps its names and one image line" assert_eq \
  "$(grep -oE '^[[:space:]]*(job|group|task) "[^"]*"|^[[:space:]]*image[[:space:]]*=' "$GAME" | awk '{$1=$1} 1' | tr '\n' ' ')" \
  'job "scrapjack" group "game" task "server" image = '
check "scrapjack fits its count to the available clients" fits_count "$GAME"
check "scrapjack's count and datacenter can be read" assert_eq "$(fit_count_of "$GAME") $(fit_datacenters "$GAME")" "3 homelab"
check "ci-reconcile can read nodes" assert_eq "$(awk '/^node \{/ { getline; print $3 }' "$ROOT/nomad_acl/policies/ci-reconcile.hcl")" '"read"'

# The server builds its maps before it listens: about 21 s under a 1500 MHz
# share and about 47 s under half of it. Succeeds when the boot fits
# inside every deadline of the job.
game_boot_fits() {
  # shellcheck disable=SC2031
  timeout 30 python3 - "$1" "$FIT_RUN_TIMEOUT" <<'PY'
import re, sys

# Each `key = value` by the path of the blocks around it, such as
# "job/group/task/service/check/check_restart/grace".
vals, stack = {}, []
for line in open(sys.argv[1]):
    line = line.strip()
    if line.startswith(("#", "//")):
        continue
    m = re.match(r'(\w+)(\s+"[^"]*")*\s*\{$', line)
    if m:
        stack.append(m.group(1))
    elif line == "}":
        stack.pop()
    else:
        m = re.match(r'(\w+)\s*=\s*"?([^"\s]+)"?', line)
        if m:
            vals["/".join(stack + [m.group(1)])] = m.group(2)

def secs(key):
    m = re.fullmatch(r"(\d+)([sm])", vals.get(key, ""))
    if not m:
        sys.exit(f"{key} is missing or not in whole seconds or minutes")
    return int(m.group(1)) * (60 if m.group(2) == "m" else 1)

# Only a task service restarts its grace period after a crash.
if any(k.startswith("job/group/service/") for k in vals):
    sys.exit("the service belongs inside the task")
chk = "job/group/task/service/check/"
upd = "job/group/update/"
grace, interval = secs(chk + "check_restart/grace"), secs(chk + "interval")
settle, healthy, progress = secs(upd + "min_healthy_time"), secs(upd + "healthy_deadline"), secs(upd + "progress_deadline")
if grace < 120:
    sys.exit(f"grace of {grace} s is too short for the boot")
if healthy < grace + interval + settle:
    sys.exit(f"healthy_deadline of {healthy} s does not cover grace, one check and min_healthy_time")
if progress <= healthy:
    sys.exit("progress_deadline must exceed healthy_deadline")
# Reconcile must outwait every copy in turn and a failed last copy.
copies = int(vals.get("job/group/count", "1"))
if int(sys.argv[2]) <= (copies - 1) * healthy + progress:
    sys.exit("reconcile stops waiting before the deployment can finish")
PY
}
check "scrapjack deadlines leave time for the boot" game_boot_fits "$GAME"
sed 's/grace *=.*/grace = "60s"/' "$GAME" >"$TMP/game-grace.hcl"
sed 's/healthy_deadline *=.*/healthy_deadline = "2m"/' "$GAME" >"$TMP/game-healthy.hcl"
sed 's/progress_deadline *=.*/progress_deadline = "1m"/' "$GAME" >"$TMP/game-progress.hcl"
sed 's/^    task "server" {/    service {\n      name = "scrapjack"\n    }\n&/' "$GAME" >"$TMP/game-group.hcl"
game_boot_rejected() { ! cmp -s "$GAME" "$1" && ! game_boot_fits "$1" 2>/dev/null; }
check "scrapjack with a short grace is rejected" game_boot_rejected "$TMP/game-grace.hcl"
check "scrapjack with a short healthy_deadline is rejected" game_boot_rejected "$TMP/game-healthy.hcl"
check "scrapjack with a short progress_deadline is rejected" game_boot_rejected "$TMP/game-progress.hcl"
check "scrapjack with a group service is rejected" game_boot_rejected "$TMP/game-group.hcl"
sed 's/progress_deadline *=.*/progress_deadline = "25m"/' "$GAME" >"$TMP/game-long.hcl"
check "scrapjack deadlines beyond reconcile's limit are rejected" game_boot_rejected "$TMP/game-long.hcl"

# Body of a workflow step's `run: |` block, dedented.
workflow_step_script() {
  awk -v step="$2" '
    $0 ~ "- name: " step "$" { found = 1; next }
    found && !inrun && /^[[:space:]]*run: \|/ { match($0, /^[[:space:]]*/); base = RLENGTH; inrun = 1; next }
    inrun {
      if ($0 ~ /^[[:space:]]*$/) { print ""; next }
      match($0, /^[[:space:]]*/)
      if (RLENGTH <= base) exit
      print substr($0, base + 3)
    }
  ' "$1"
}

# Runs a workflow's token step against a fake HOME. Prints the exit code, what
# it wrote to GITHUB_ENV, and every output line that carries the token.
FAKE_TOKEN="00000000-0000-4000-8000-000000000000"
token_step_case() {
  local wf="$1" file="$2" content="$3" home rc
  home="$(mktemp -d)"
  : >"$home/github_env"
  if [[ -n "$file" ]]; then
    mkdir -p "$home/.nomad"
    printf '%s' "$content" >"$home/.nomad/$file"
  fi
  set +e
  HOME="$home" GITHUB_ENV="$home/github_env" \
    bash -c "$(workflow_step_script "$wf" 'Load Nomad token')" >"$home/out" 2>&1
  rc=$?
  set -e
  printf '%s\n' "$rc"
  cat "$home/github_env"
  grep -F -- "$FAKE_TOKEN" "$home/out" || true
  rm -rf "$home"
}

for spec in reconcile.yml:reconcile.token:patch.token \
  patch-infra.yml:patch.token:reconcile.token \
  patch-ready.yml:patch.token:reconcile.token; do
  IFS=: read -r wf_name own_file other_file <<<"$spec"
  wf_path="$ROOT/.github/workflows/$wf_name"
  check "${wf_name} has a token step" test -n "$(workflow_step_script "$wf_path" 'Load Nomad token')"
  check "${wf_name} runs without a token file" \
    assert_eq "$(token_step_case "$wf_path" "" "")" "0"
  check "${wf_name} ignores the other workflow's token file" \
    assert_eq "$(token_step_case "$wf_path" "$other_file" "$FAKE_TOKEN")" "0"
  check "${wf_name} masks and exports its own token" \
    assert_eq "$(token_step_case "$wf_path" "$own_file" "$FAKE_TOKEN"$'\n')" \
    "0"$'\n'"NOMAD_TOKEN=${FAKE_TOKEN}"$'\n'"::add-mask::${FAKE_TOKEN}"
  check "${wf_name} rejects a malformed token file" \
    assert_eq "$(token_step_case "$wf_path" "$own_file" $'not-a-token\nBASH_ENV=/tmp/x')" "1"
done

step_precedes() {
  awk -v first="- name: $2" -v second="- name: $3" '
    index($0, first) { seen = 1 }
    index($0, second) { exit !seen }
  ' "$1"
}
check "reconcile loads the token before nomad runs" step_precedes "$WF" "Load Nomad token" "Reconcile Nomad jobs"
check "reconcile loads the token before recording status" step_precedes "$WF" "Load Nomad token" "Record registered jobs"
check "reconcile loads the token before applying policies" step_precedes "$WF" "Load Nomad token" "Apply ACL policies"
check "reconcile applies policies before jobs" step_precedes "$WF" "Apply ACL policies" "Reconcile Nomad jobs"
check "reconcile records status before it reconciles" step_precedes "$WF" "Record registered jobs" "Reconcile Nomad jobs"

# Apply ACL policies step. A child bash so the test's nomad() function is not
# used. The management token replaces the reconcile token for that process
# only. GITHUB_ENV is the reconcile token and must stay unchanged.
INHERITED_TOKEN="11111111-1111-4111-8111-111111111111"
acl_apply_run() {
  local tree="$1" token_file="$2"
  local work="$TMP/acl-run" calls bin envfile script
  rm -rf "$work"
  mkdir -p "$work/bin"
  calls="$work/calls"
  bin="$work/bin"
  envfile="$work/github_env"
  : >"$calls"
  printf 'NOMAD_TOKEN=%s\n' "$INHERITED_TOKEN" >"$envfile"
  cp "$envfile" "$envfile.orig"
  cat >"$bin/nomad" <<EOF
#!/usr/bin/env bash
printf 'seen-token=%s\n' "\${NOMAD_TOKEN-}" >>"$calls"
printf '%s\n' "\$*" >>"$calls"
EOF
  chmod +x "$bin/nomad"
  script="$(workflow_step_script "$WF" 'Apply ACL policies')"
  [[ -n "$script" ]]
  set +e
  (
    cd "$tree"
    PATH="$bin:$PATH" \
      NOMAD_TOKEN="$INHERITED_TOKEN" \
      NOMAD_MANAGEMENT_TOKEN_FILE="$token_file" \
      GITHUB_ENV="$envfile" \
      bash -c "$script"
  ) >"$work/out" 2>"$work/err"
  local rc=$?
  set -e
  ACL_RC="$rc"
  ACL_CALLS="$calls"
  ACL_OUT="$work/out"
  ACL_ERR="$work/err"
  ACL_ENV="$envfile"
  ACL_ENV_ORIG="$envfile.orig"
}
acl_output_hides_secrets() {
  ! grep -F -e "$FAKE_TOKEN" -e "$INHERITED_TOKEN" -e 'PLAINTEXT-SECRET' "$ACL_OUT" "$ACL_ERR" |
    grep -vF '::add-mask::' | grep -q .
}
acl_env_unchanged() {
  cmp -s "$ACL_ENV" "$ACL_ENV_ORIG"
}
policy_step_lacks() {
  ! grep -q "$1" <<<"$(workflow_step_script "$WF" 'Apply ACL policies')"
}
check "workflow applies ACL policies from git" test -n "$(workflow_step_script "$WF" 'Apply ACL policies')"
check "policy apply step drops the reconcile token" grep -q 'unset NOMAD_TOKEN' <<<"$(workflow_step_script "$WF" 'Apply ACL policies')"
check "policy apply step does not write GITHUB_ENV" policy_step_lacks 'GITHUB_ENV'
check "policy apply step does not delete policies" policy_step_lacks 'policy delete'
check "policy apply step does not mint tokens" policy_step_lacks 'token create'

ACL_TREE="$TMP/acl-tree"
mkdir -p "$ACL_TREE/nomad_acl/policies"
printf 'namespace "default" {}\n' >"$ACL_TREE/nomad_acl/policies/present.hcl"
printf 'namespace "default" {}\n' >"$ACL_TREE/nomad_acl/policies/removed.hcl"
rm -f "$ACL_TREE/nomad_acl/policies/removed.hcl"
printf 'NOMAD_TOKEN=%s\n' "$FAKE_TOKEN" >"$TMP/mgmt-token"
acl_apply_run "$ACL_TREE" "$TMP/mgmt-token"
check "a policy file is applied" grep -qx 'acl policy apply -description from git present nomad_acl/policies/present.hcl' "$ACL_CALLS"
check "applied policy uses the management token" grep -qx "seen-token=${FAKE_TOKEN}" "$ACL_CALLS"
check "a removed policy file is not deleted" bash -c "! grep -q 'policy delete' '$ACL_CALLS' && ! grep -q removed '$ACL_CALLS'"
check "policy apply announces the policy name" grep -qx 'applied ACL policy present' "$ACL_OUT"
check "policy apply hides the management token" acl_output_hides_secrets
check "policy apply keeps the reconcile token for later steps" acl_env_unchanged
check "policy apply ignores the inherited reconcile token" bash -c "! grep -q '$INHERITED_TOKEN' '$ACL_CALLS'"

acl_apply_run "$ROOT" "$TMP/mgmt-token"
check "every git policy file is applied" bash -c '
  root="$1" calls="$2"
  n=0
  for file in "$root"/nomad_acl/policies/*.hcl; do
    name="$(basename "$file" .hcl)"
    grep -qx "acl policy apply -description from git ${name} nomad_acl/policies/${name}.hcl" "$calls" || exit 1
    n=$((n + 1))
  done
  [[ "$n" -ge 1 ]]
  [[ "$(grep -c "^acl policy apply " "$calls")" -eq "$n" ]]
  ! grep -q "policy delete" "$calls"
' bash "$ROOT" "$ACL_CALLS"

acl_apply_run "$ACL_TREE" "$TMP/mgmt-token-missing"
check "missing management token fails policy apply" assert_eq "$ACL_RC" "1"
check "missing management token names the file" grep -q 'is missing; ACL policies were not applied' "$ACL_OUT"
check "missing management token does not call nomad" assert_eq "$(wc -c <"$ACL_CALLS" | tr -d ' ')" "0"

printf 'NOMAD_TOKEN=PLAINTEXT-SECRET\n' >"$TMP/mgmt-bad"
acl_apply_run "$ACL_TREE" "$TMP/mgmt-bad"
check "malformed management token fails policy apply" assert_eq "$ACL_RC" "1"
check "malformed management token is not printed" acl_output_hides_secrets
check "malformed management token does not call nomad" assert_eq "$(wc -c <"$ACL_CALLS" | tr -d ' ')" "0"
check "malformed management token says what the file must hold" grep -q 'must contain NOMAD_TOKEN=<secret>' "$ACL_OUT"

mkdir -p "$TMP/acl-empty/nomad_acl/policies"
printf 'NOMAD_TOKEN=%s\n' "$FAKE_TOKEN" >"$TMP/mgmt-token"
acl_apply_run "$TMP/acl-empty" "$TMP/mgmt-token"
check "empty policy directory fails policy apply" assert_eq "$ACL_RC" "1"
check "empty policy directory does not call nomad" assert_eq "$(wc -c <"$ACL_CALLS" | tr -d ' ')" "0"
check "empty policy directory names the directory" grep -q 'no ACL policies under nomad_acl/policies/' "$ACL_OUT"
check "patch loads the token before the playbook" step_precedes "$PATCH" "Load Nomad token" "Patch Nomad hosts"
check "post-reboot check loads the token before nomad runs" step_precedes "$READY" "Load Nomad token" "Confirm Nomad nodes are ready"
check "post-reboot check checks out the readiness script" step_precedes "$READY" "Checkout" "Confirm Nomad nodes are ready"

# Executable fake for nomad-nodes-ready.py, which runs nomad as a subprocess.
# It always prints the Web UI hint on stderr, as table output does with hints on.
FAKE_BIN="$TMP/bin"
mkdir -p "$FAKE_BIN"
cat >"$FAKE_BIN/nomad" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$FAKE_NOMAD_CALLS"
echo "==> View and manage Nomad clients in the Web UI: http://192.168.68.65:4646/ui/clients" >&2
if (( $(wc -l <"$FAKE_NOMAD_CALLS") <= ${FAKE_NOMAD_FAIL_FIRST:-0} )); then
  echo "Error querying node status: Unexpected response code: 500 (No cluster leader)" >&2
  exit 1
fi
if [[ -n "${FAKE_NOMAD_SLEEP:-}" ]]; then
  exec sleep "$FAKE_NOMAD_SLEEP"
fi
cat "$FAKE_NOMAD_STDOUT"
EOF
chmod +x "$FAKE_BIN/nomad"

nodes_json() {
  local sep="" spec
  printf '['
  for spec in "$@"; do
    printf '%s{"ID": "id-%s", "Name": "%s", "Status": "%s", "SchedulingEligibility": "eligible", "Drain": false}' \
      "$sep" "${spec%%:*}" "${spec%%:*}" "${spec#*:}"
    sep=", "
  done
  printf ']\n'
}

# Prints the exit code, then the script's output. nomad calls land in $TMP/ready-calls.
ready_case() {
  local stdout="$1" rc
  shift
  printf '%s\n' "$stdout" >"$TMP/ready-stdout"
  : >"$TMP/ready-calls"
  set +e
  PATH="$FAKE_BIN:$PATH" FAKE_NOMAD_STDOUT="$TMP/ready-stdout" FAKE_NOMAD_CALLS="$TMP/ready-calls" \
    FAKE_NOMAD_FAIL_FIRST="${FAKE_NOMAD_FAIL_FIRST:-0}" FAKE_NOMAD_SLEEP="${FAKE_NOMAD_SLEEP:-}" \
    GITHUB_ACTIONS="${READY_ACTIONS:-}" "$ROOT/scripts/nomad-nodes-ready.py" --delay 0 "$@" >"$TMP/ready-out" 2>&1
  rc=$?
  set -e
  printf '%s\n' "$rc"
  cat "$TMP/ready-out"
}

UI_HINT="==> View and manage Nomad clients in the Web UI: http://192.168.68.65:4646/ui/clients"
READY3="$(nodes_json pinode2:ready pinode4:ready pinode3:ready)"
check "three ready nodes pass" assert_eq "$(ready_case "$READY3" --min 3)" "0
node pinode2 status=ready eligibility=eligible drain=false
node pinode3 status=ready eligibility=eligible drain=false
node pinode4 status=ready eligibility=eligible drain=false"
check "readiness reads node status as JSON" assert_eq "$(cat "$TMP/ready-calls")" "node status -json"
check "a hint on stdout around the JSON does not fail a ready cluster" \
  assert_eq "$(ready_case "${UI_HINT}"$'\n'"${READY3}"$'\n'"${UI_HINT}" --min 3 | head -n 1)" "0"
# Table output from the first real patch run: every node ready, hint last.
check "table output is not mistaken for a node list" assert_eq "$(ready_case "ID        Node Pool  DC       Name     Class   Drain  Eligibility  Status
68d76dab  default    homelab  pinode2  <none>  false  eligible     ready
ea425cc0  default    homelab  pinode4  <none>  false  eligible     ready
593daf4e  default    homelab  pinode3  <none>  false  eligible     ready

${UI_HINT}" --min 3)" "1
no JSON node list in nomad node status output"
check "a down node fails" assert_eq "$(ready_case "$(nodes_json pinode2:ready pinode3:down pinode4:ready)" --min 3 | sed -n '1p;3p')" "1
node pinode3 status=down eligibility=eligible drain=false"
check "an initializing node fails" assert_eq "$(ready_case "$(nodes_json pinode2:ready pinode3:initializing pinode4:ready)" --min 3 | head -n 1)" "1"
check "two of three clients fail" assert_eq "$(ready_case "$(nodes_json pinode2:ready pinode3:ready)" --min 3 | sed -n '1p;$p')" "1
2 nodes listed, want at least 3"
check "an empty node list fails" assert_eq "$(ready_case "[]" --min 3)" "1
0 nodes listed, want at least 3"
check "a non-object entry fails" assert_eq "$(ready_case '["pinode2"]' --min 0 | head -n 1)" "1"
check "a nomad error fails with its message" assert_eq "$(FAKE_NOMAD_FAIL_FIRST=9 ready_case "$READY3" --min 3)" "1
nomad node status exited 1
${UI_HINT}
Error querying node status: Unexpected response code: 500 (No cluster leader)"
check "a leaderless server is retried" assert_eq "$(FAKE_NOMAD_FAIL_FIRST=2 ready_case "$READY3" --min 3 --attempts 3 | head -n 1)" "0"
check "retries call nomad once per attempt" assert_eq "$(wc -l <"$TMP/ready-calls" | tr -d ' ')" "3"
check "retries stop at the attempt limit" assert_eq "$(FAKE_NOMAD_FAIL_FIRST=9 ready_case "$READY3" --min 3 --attempts 2 | head -n 1)" "1"
check "retries stop at the attempt limit after two calls" assert_eq "$(wc -l <"$TMP/ready-calls" | tr -d ' ')" "2"
check "a hung nomad call is bounded" assert_eq "$(FAKE_NOMAD_SLEEP=5 ready_case "$READY3" --min 3 --timeout 0.2)" "1
nomad node status timed out after 0.2s"
check "node lines are checks notices under Actions" assert_eq "$(READY_ACTIONS=true ready_case "$READY3" --min 3 | sed -n 2p)" \
  "::notice::node pinode2 status=ready eligibility=eligible drain=false"

# The post-reboot step itself, run from this checkout against the fake.
if [[ ! -e /run/systemd/shutdown/scheduled ]]; then
  printf '%s\n' "$READY3" >"$TMP/ready-stdout"
  : >"$TMP/ready-calls"
  set +e
  PATH="$FAKE_BIN:$PATH" FAKE_NOMAD_STDOUT="$TMP/ready-stdout" FAKE_NOMAD_CALLS="$TMP/ready-calls" \
    GITHUB_WORKSPACE="$ROOT" GITHUB_ACTIONS=true RECHECK_ATTEMPT=0 \
    bash -c "$(workflow_step_script "$READY" 'Confirm Nomad nodes are ready')" >"$TMP/ready-step" 2>&1
  step_rc=$?
  set -e
  check "post-reboot step passes a ready cluster" assert_eq "$step_rc" "0"
  check "post-reboot step notices each node" grep -q '^::notice::node pinode3 status=ready' "$TMP/ready-step"
  check "post-reboot step reports the cluster ready" grep -q '^::notice::all nomad nodes ready after patch$' "$TMP/ready-step"
  check "post-reboot step prints no error" bash -c "! grep -q '::error::' '$TMP/ready-step'"
fi

TOKEN_ENV_LINE="NOMAD_TOKEN: \"{{ lookup('ansible.builtin.env', 'NOMAD_TOKEN') }}\""
every_play_passes_token() {
  local plays passed
  plays="$(grep -c '^  hosts:' "$1")"
  passed="$(grep -cF -- "$TOKEN_ENV_LINE" "$1")"
  [[ "$plays" -gt 0 && "$plays" == "$passed" ]]
}
check "patch playbook passes NOMAD_TOKEN to every play" every_play_passes_token "$ROOT/bootstrap/nomad/playbooks/patch_cluster.yml"
check "migration playbook passes NOMAD_TOKEN to every play" every_play_passes_token "$ROOT/bootstrap/nomad/playbooks/migrate_pinode2_to_pinode1.yml"

acl_block_enabled() {
  awk '
    /^acl[[:space:]]*\{/ { in_acl = 1; next }
    in_acl && /^[[:space:]]*enabled[[:space:]]*=[[:space:]]*true/ { found = 1 }
    in_acl && /^\}/ { in_acl = 0 }
    END { exit !found }
  ' "$1"
}
check "server config enables ACLs" acl_block_enabled "$ROOT/bootstrap/nomad/roles/nomad_server/templates/server.hcl.j2"
check "client config enables ACLs" acl_block_enabled "$ROOT/bootstrap/nomad/roles/nomad_client/templates/client.hcl.j2"
check "client introduction is left at its default" bash -c "! grep -rq client_introduction '$ROOT/bootstrap/nomad/roles'"

ROLES="$ROOT/bootstrap/nomad/roles"
COMMON="$ROLES/common/tasks/main.yml"
CLIENT_ROLE="$ROLES/nomad_client/tasks/main.yml"
KEYRING_TASKS="$ROLES/common/tasks/apt_keyring.yml"
PATCH_PLAY="$ROOT/bootstrap/nomad/playbooks/patch_cluster.yml"
check "no apt key is guarded by creates" bash -c \
  "! grep -rh --include='*.yml' -v '^[[:space:]]*#' '$ROLES' '$ROOT/bootstrap/nomad/playbooks' | grep -q 'creates:'"
check "apt keys are downloaded on every run" awk '
  /ansible.builtin.get_url:/ { in_get = 1; next }
  in_get && index($0, "url: \"{{ apt_keyring_url }}\"") { found = 1 }
  in_get && /^[[:space:]]*- name:/ { in_get = 0 }
  in_get && /^[[:space:]]*(when|creates):/ { bad = 1 }
  END { exit !(found && !bad) }
' "$KEYRING_TASKS"
check "an apt key download must hold a public key before it is installed" awk '
  /- name: Check .* holds a public key/ { checking = 1 }
  checking && /select\(.match., .pub:.\)/ { checked = 1 }
  /- name: Install / { exit !checked }
  END { exit !checked }
' "$KEYRING_TASKS"
check "the apt keyring is installed by copy" assert_eq \
  "$(awk '/ansible.builtin.copy:/ { f = 1 } f && /dest:/ { sub(/^[[:space:]]*dest:[[:space:]]*/, ""); print; exit }' "$KEYRING_TASKS")" \
  '"{{ apt_keyring_path }}"'
check "an apt key download must hold only allowed keys before it is installed" awk '
  /- name: Check .* holds only allowed keys/ { checking = 1 }
  checking && /difference\(apt_keyring_allowed\)/ { checked = 1 }
  /- name: Install / { exit !checked }
  END { exit !checked }
' "$KEYRING_TASKS"
# Every apt_keyring.yml import passes an allowlist.
imports_pin_fingerprints() {
  local file imports pins ok=0
  for file in "$@"; do
    imports="$(grep -c 'import_tasks: .*apt_keyring\.yml$' "$file")"
    pins="$(grep -c 'apt_keyring_fingerprints: "{{ [a-z_]*_apt_key_fingerprints }}"' "$file")"
    if [[ "$imports" -eq 0 || "$imports" != "$pins" ]]; then
      echo "${file}: ${imports} keyring imports, ${pins} fingerprint allowlists" >&2
      ok=1
    fi
  done
  return "$ok"
}
check "every apt keyring import passes a fingerprint allowlist" \
  imports_pin_fingerprints "$ROOT/bootstrap/nomad/roles/common/tasks/main.yml" "$ROOT/bootstrap/nomad/roles/nomad_client/tasks/main.yml" "$ROOT/bootstrap/nomad/playbooks/patch_cluster.yml"
# Items of list $2 in role $1's defaults.
role_default_list() {
  awk -v key="$2:" '
    $1 == key { in_list = 1; next }
    in_list && /^[^[:space:]#]/ { exit }
    in_list && /^[[:space:]]+- / { print $2 }
  ' "$ROLES/$1/defaults/main.yml"
}
fingerprints_well_formed() {
  local list
  list="$(role_default_list "$1" "$2")"
  [[ -n "$list" ]] && ! grep -vqxE '[0-9A-F]{40}' <<<"$list" && grep -qx "$3" <<<"$list"
}
check "HashiCorp key is pinned to its signing key" \
  fingerprints_well_formed common hashicorp_apt_key_fingerprints D55C0D1AC78A8D8126CB631CFC9CA96ACA026560
check "Docker key is pinned to its signing key" \
  fingerprints_well_formed nomad_client docker_apt_key_fingerprints 9DC858229FC7DD38854AE2D88D81803C0EBFCD88

role_default() { awk -v key="$2:" '$1 == key { print $2; exit }' "$ROLES/$1/defaults/main.yml"; }
check "HashiCorp key comes from its apt repo" \
  assert_eq "$(role_default common hashicorp_apt_key_url)" "https://apt.releases.hashicorp.com/gpg"
check "Docker key comes from its apt repo" \
  assert_eq "$(role_default nomad_client docker_apt_key_url)" "https://download.docker.com/linux/debian/gpg"

# Each import_tasks path, resolved from the importing file's directory, exists.
imports_resolve() {
  local file path ok=0
  for file in "$@"; do
    while read -r path; do
      if [[ ! -f "$(dirname "$file")/$path" ]]; then
        echo "${file} imports missing ${path}" >&2
        ok=1
      fi
    done < <(awk '/import_tasks:/ { print $2 }' "$file")
  done
  return "$ok"
}
check "every task import resolves" imports_resolve "$COMMON" "$CLIENT_ROLE" "$PATCH_PLAY"

# 0 when, in play $2 (empty for a role file), the apt_keyring.yml import for
# keyring variable $3 comes before the task named $4.
keyring_refreshed_before() {
  awk -v play="$2" -v keyring="apt_keyring_path: \"{{ $3 }}\"" -v task="- name: $4" '
    BEGIN { in_play = (play == "") }
    play != "" && /^- name:/ { in_play = (index($0, "- name: " play) == 1); next }
    !in_play { next }
    /^[[:space:]]*- name:/ { importing = 0 }
    /import_tasks: .*apt_keyring\.yml$/ { importing = 1 }
    importing && index($0, keyring) { refreshed = 1 }
    index($0, task) { found = 1; exit }
    END { exit !(found && refreshed) }
  ' "$1"
}
check "common refreshes the HashiCorp key before adding its repo" \
  keyring_refreshed_before "$COMMON" "" hashicorp_apt_keyring "Add HashiCorp repository"
check "HashiCorp repo is signed by the refreshed keyring" grep -q 'signed_by: "{{ hashicorp_apt_keyring }}"' "$COMMON"
check "nomad_client refreshes the Docker key before adding its repo" \
  keyring_refreshed_before "$CLIENT_ROLE" "" docker_apt_keyring "Add Docker repository"
check "Docker repo is signed by the refreshed keyring" grep -q 'signed_by: "{{ docker_apt_keyring }}"' "$CLIENT_ROLE"
check "patch refreshes the HashiCorp key on clients before the drain" \
  keyring_refreshed_before "$PATCH_PLAY" "Patch Nomad Clients" hashicorp_apt_keyring "Enable drain with deadline"
check "patch refreshes the Docker key on clients before the drain" \
  keyring_refreshed_before "$PATCH_PLAY" "Patch Nomad Clients" docker_apt_keyring "Enable drain with deadline"
check "patch refreshes the HashiCorp key on the server before apt update" \
  keyring_refreshed_before "$PATCH_PLAY" "Patch Nomad Server" hashicorp_apt_keyring "Update package cache and upgrade packages"

play_loads_vars_file() {
  awk -v play="- name: $2" -v vars_file="- $3" '
    /^- name:/ { in_play = (index($0, play) == 1); in_vars = 0; next }
    in_play && /^  vars_files:/ { in_vars = 1; next }
    in_vars && /^  [^ ]/ { in_vars = 0 }
    in_vars && index($0, vars_file) { found = 1 }
    END { exit !found }
  ' "$1"
}
check "client patch play loads the HashiCorp key defaults" \
  play_loads_vars_file "$PATCH_PLAY" "Patch Nomad Clients" ../roles/common/defaults/main.yml
check "client patch play loads the Docker key defaults" \
  play_loads_vars_file "$PATCH_PLAY" "Patch Nomad Clients" ../roles/nomad_client/defaults/main.yml
check "server patch play loads the HashiCorp key defaults" \
  play_loads_vars_file "$PATCH_PLAY" "Patch Nomad Server" ../roles/common/defaults/main.yml

# Packages an apt task in a role file leaves in the given state.
role_packages() {
  awk -v want="$2" '
    function flush(  i) { if (in_apt && state == want) for (i = 1; i <= n; i++) print pkgs[i] }
    /^- name:/ { flush(); in_apt = 0; n = 0; state = ""; next }
    /^  (ansible\.builtin\.)?apt:/ { in_apt = 1; next }
    in_apt && /^    name: [^[:space:]]/ { pkgs[++n] = $2 }
    in_apt && /^      - / { pkgs[++n] = $2 }
    in_apt && /^    state:/ { state = $2 }
    END { flush() }
  ' "$1"
}
mapfile -t COMMON_PKGS < <(role_packages "$COMMON" present)
check "common installs ca-certificates for https apt sources" \
  bash -c "printf '%s\n' ${COMMON_PKGS[*]} | grep -qx ca-certificates"
check "common installs nomad" bash -c "printf '%s\n' ${COMMON_PKGS[*]} | grep -qx nomad"
no_role_removes_common_packages() {
  local removed pkg
  removed="$(role_packages "$ROLES/nomad_server/tasks/main.yml" absent; role_packages "$ROLES/nomad_client/tasks/main.yml" absent)"
  [[ -n "$removed" ]] || return 1
  for pkg in "${COMMON_PKGS[@]}"; do
    if grep -qx -- "$pkg" <<<"$removed"; then
      echo "a role removes ${pkg}, which common installs" >&2
      return 1
    fi
  done
}
check "server role still removes docker" \
  bash -c "grep -qx docker-ce <<<'$(role_packages "$ROLES/nomad_server/tasks/main.yml" absent)'"
check "no role removes a package common installs" no_role_removes_common_packages

FAN="$ROLES/common/tasks/pi_fan.yml"
check "common role imports the fan tasks" grep -q 'import_tasks: pi_fan.yml' "$COMMON"
check "common role tags the Pi fan curve" grep -q -- '- pi_fan' "$FAN"
check "Pi fan curve is a marked config block" grep -q 'ansible.builtin.blockinfile:' "$FAN"
check "Pi fan curve edits firmware config.txt" grep -q 'path: /boot/firmware/config.txt' "$FAN"
check "Pi fan curve marker is the pi_fan block" grep -q 'ANSIBLE MANAGED BLOCK pi_fan' "$FAN"
check "Pi fan curve writes fan_temp dtparams" grep -q 'dtparam=fan_temp{{ loop.index0 }}={{ step.temp }}' "$FAN"
check "Pi fan curve writes fan_temp hysteresis" grep -q 'dtparam=fan_temp{{ loop.index0 }}_hyst={{ step.hyst }}' "$FAN"
check "Pi fan curve writes fan_temp speed" grep -q 'dtparam=fan_temp{{ loop.index0 }}_speed={{ step.speed }}' "$FAN"
# cooling_fan=on has to be the defaults value inside the marked block. A bare
# YAML on is boolean true, and the block would write cooling_fan=True.
pi_fan_block_contains_cooling_fan_on() {
  grep -F -q 'dtparam=cooling_fan={{ pi_fan_cooling_fan }}' "$FAN" || return 1
  grep -E -q '^pi_fan_cooling_fan: "on"$' "$ROLES/common/defaults/main.yml"
}
check "Pi fan block contains cooling_fan=on" pi_fan_block_contains_cooling_fan_on
check "Pi fan curve is the defaults list" grep -q 'for step in pi_fan_curve' "$FAN"
check "Pi fan curve starts at 70 C and is full at 80 C" awk '
  /^pi_fan_curve:/ { in_list = 1; next }
  in_list && /^[^[:space:]#]/ { in_list = 0 }
  in_list && /^[[:space:]]+- temp:/ { temp[++n] = $3 }
  in_list && /^[[:space:]]+hyst:/ { hyst[n] = $2 }
  in_list && /^[[:space:]]+speed:/ { speed[n] = $2 }
  END {
    got = temp[1] " " hyst[1] " " speed[1] " / " temp[2] " " hyst[2] " " speed[2] " / " temp[3] " " hyst[3] " " speed[3] " / " temp[4] " " hyst[4] " " speed[4]
    want = "70000 5000 75 / 73000 5000 125 / 76000 5000 175 / 80000 5000 250"
    if (n != 4 || got != want) {
      print "got:  " got > "/dev/stderr"
      print "want: " want > "/dev/stderr"
      exit 1
    }
  }
' "$ROLES/common/defaults/main.yml"
check "Pi fan curve applies only to Raspberry Pi 5" grep -q "startswith('Raspberry Pi 5')" "$FAN"
check "Pi fan curve reads the device-tree model" grep -q '/proc/device-tree/model' "$FAN"
check "Pi fan curve flags reboot-required for the weekly patch" grep -q 'path: /var/run/reboot-required' "$FAN"
check "Pi fan curve records raspi-firmware-config" grep -q 'raspi-firmware-config' "$FAN"
check "Pi fan role does not call the reboot module" bash -c "! grep -RInE '^[[:space:]]*(ansible\\.builtin\\.)?reboot:' '$ROLES/common' --include='*.yml'"

# The shared keyring tasks, run for real on this machine against a file:// URL
# and a keyring in a temp directory.
if command -v ansible-playbook >/dev/null 2>&1 && command -v gpg >/dev/null 2>&1; then
  # Short path: gpg-agent sockets live under the home directory on some hosts.
  KT="$(mktemp -d /tmp/keyring.XXXXXX)"
  trap 'for h in "$KT"/gpg-*; do gpgconf --homedir "$h" --kill all >/dev/null 2>&1 || true; done; rm -rf "$TMP" "$KT"' EXIT
  mkdir -p "$KT/tmp"
  mkdir -m 700 "$KT/gpg-old" "$KT/gpg-new" "$KT/gpg-rogue" "$KT/gpg-both" "$KT/gpg-run"
  for k in old new rogue; do
    GNUPGHOME="$KT/gpg-$k" gpg -q --batch --passphrase '' --quick-gen-key "keyring test $k" ed25519 sign never 2>/dev/null
    GNUPGHOME="$KT/gpg-$k" gpg -q --armor --export >"$KT/$k.asc"
  done
  # One armored block holding an allowed key and one that is not.
  GNUPGHOME="$KT/gpg-both" gpg -q --batch --import "$KT/new.asc" "$KT/rogue.asc" 2>/dev/null
  GNUPGHOME="$KT/gpg-both" gpg -q --armor --export >"$KT/both.asc"
  OLD_FPR="$(GNUPGHOME="$KT/gpg-old" gpg --with-colons --fingerprint | awk -F: '/^fpr/ { print $10; exit }')"
  NEW_FPR="$(GNUPGHOME="$KT/gpg-new" gpg --with-colons --fingerprint | awk -F: '/^fpr/ { print $10; exit }')"
  echo signed >"$KT/msg"
  GNUPGHOME="$KT/gpg-old" gpg -q --batch --armor --detach-sign -o "$KT/sig.asc" "$KT/msg"
  echo '<html><body>503 Service Unavailable</body></html>' >"$KT/html.asc"
  : >"$KT/ansible.cfg"
  cat >"$KT/play.yml" <<EOF
- hosts: localhost
  connection: local
  gather_facts: false
  tasks:
    - ansible.builtin.import_tasks: "$KEYRING_TASKS"
      vars:
        apt_keyring_url: "file://$KT/served.asc"
        apt_keyring_path: "$KT/keyring.gpg"
        apt_keyring_fingerprints: ["${OLD_FPR,,}", "$NEW_FPR"]
EOF

  # Serves $1 and runs the tasks. Prints the recap counts and the keyring's
  # first fingerprint.
  keyring_run() {
    local served="$1" recap fpr
    shift
    cp "$KT/$served" "$KT/served.asc"
    recap="$(GNUPGHOME="$KT/gpg-run" TMPDIR="$KT/tmp" ANSIBLE_CONFIG="$KT/ansible.cfg" \
      ANSIBLE_NOCOLOR=1 ANSIBLE_STDOUT_CALLBACK=default ANSIBLE_LOCALHOST_WARNING=false \
      ansible-playbook -i localhost, -e 'ansible_python_interpreter={{ ansible_playbook_python }}' \
      "$KT/play.yml" "$@" 2>&1 | sed -nE 's/^localhost +: .*changed=([0-9]+).*failed=([0-9]+).*/changed=\1 failed=\2/p')"
    fpr="$(GNUPGHOME="$KT/gpg-run" gpg --batch --show-keys --with-colons "$KT/keyring.gpg" 2>/dev/null \
      | awk -F: '/^fpr/ { print $10; exit }')"
    printf '%s fpr=%s\n' "${recap:-no-recap}" "${fpr:-none}"
  }
  check "keyring: the first run installs the key" assert_eq "$(keyring_run old.asc)" "changed=1 failed=0 fpr=${OLD_FPR}"
  check "keyring: a rerun changes nothing" assert_eq "$(keyring_run old.asc)" "changed=0 failed=0 fpr=${OLD_FPR}"
  check "keyring: check mode reports a rotation without writing it" \
    assert_eq "$(keyring_run new.asc --check)" "changed=1 failed=0 fpr=${OLD_FPR}"
  check "keyring: a rotation replaces the key" assert_eq "$(keyring_run new.asc)" "changed=1 failed=0 fpr=${NEW_FPR}"
  check "keyring: a rerun after rotation changes nothing" assert_eq "$(keyring_run new.asc)" "changed=0 failed=0 fpr=${NEW_FPR}"
  check "keyring: an error page is refused" assert_eq "$(keyring_run html.asc)" "changed=0 failed=1 fpr=${NEW_FPR}"
  check "keyring: a detached signature is refused" assert_eq "$(keyring_run sig.asc)" "changed=0 failed=1 fpr=${NEW_FPR}"
  check "keyring: a key outside the allowlist is refused" assert_eq "$(keyring_run rogue.asc)" "changed=0 failed=1 fpr=${NEW_FPR}"
  check "keyring: check mode refuses a key outside the allowlist" \
    assert_eq "$(keyring_run rogue.asc --check)" "changed=0 failed=1 fpr=${NEW_FPR}"
  check "keyring: an allowed key bundled with another is refused" assert_eq "$(keyring_run both.asc)" "changed=0 failed=1 fpr=${NEW_FPR}"
  check "keyring: a rerun after refusals changes nothing" assert_eq "$(keyring_run new.asc)" "changed=0 failed=0 fpr=${NEW_FPR}"
  check "keyring: staging directories are removed" \
    assert_eq "$(find "$KT/tmp" -mindepth 1 -maxdepth 1 -name '*apt-key' | wc -l | tr -d ' ')" "0"
else
  echo "skip keyring run: needs ansible-playbook and gpg"
fi

POL="$ROOT/nomad_acl/policies"
# storage-admin scales and creates volumes. dan-ui stops and restarts
# allocations from the UI. Neither is in ci_policies_lack: both grant
# alloc-lifecycle, and storage-admin also writes volumes. Neither can submit
# jobs: a submitted job's workload identity would read every variable under
# nomad/jobs/.
ci_policies_lack() {
  ! grep -hv '^[[:space:]]*#' "$POL/ci-reconcile.hcl" "$POL/ci-patch.hcl" | grep -Eq "$1"
}
check "no anonymous policy" test ! -e "$POL/anonymous.hcl"
check "policies grant no variable access" bash -c "! grep -hv '^[[:space:]]*#' '$POL'/*.hcl | grep -q variables"
check "policies grant no broad job rights" ci_policies_lack 'submit-job|alloc-exec|alloc-lifecycle|read-fs|csi-write-volume|management'
SA="$POL/storage-admin.hcl"
check "storage-admin tokens are 24h" grep -q -- '-ttl=24h' "$SA"
check "storage-admin cannot submit jobs" bash -c "! grep -Eq '\"(plan-job|register-job|submit-job)\"' '$SA'"
for cap in list-jobs read-job scale-job read-job-scaling alloc-lifecycle read-logs csi-write-volume csi-read-volume csi-list-volume csi-mount-volume; do
  check "storage-admin ${cap} in both namespaces" assert_eq "$(grep -c "\"${cap}\"" "$SA")" "2"
done
check "storage-admin does not register plugins" bash -c "! grep -q csi-register-plugin '$SA'"
check "storage-admin plugin and node are read" assert_eq \
  "$(grep -E '^[[:space:]]*policy[[:space:]]*=' "$SA")" \
  $'  policy = "read"\n  policy = "read"'
UI="$POL/dan-ui.hcl"
check "policy headers do not apply a checkout copy" bash -c "! grep -q 'nomad acl policy apply' '$POL'/*.hcl"
check "policy headers say reconcile applies from main" bash -c '
  for file in "$1"/*.hcl; do
    grep -q "from main" "$file" || exit 1
  done
' bash "$POL"
check "dan-ui secret goes to dan-ui.token" grep -q '> ~/.nomad/dan-ui.token)' "$UI"
check "dan-ui token has no TTL" bash -c "! grep -q -- '-ttl' '$UI'"
check "dan-ui cannot submit, exec, or scale" bash -c "! grep -Eq '\"(plan-job|register-job|submit-job|alloc-exec|alloc-node-exec|scale-job|dispatch-job)\"' '$UI'"
for cap in list-jobs read-job read-logs alloc-lifecycle; do
  check "dan-ui ${cap} in both namespaces" assert_eq "$(grep -c "\"${cap}\"" "$UI")" "2"
done
check "dan-ui node agent and plugin are read" assert_eq \
  "$(grep -cE '^[[:space:]]*policy[[:space:]]*=[[:space:]]*"read"' "$UI")" "3"
check "dan-ui has no write policy" bash -c "! grep -Eq '^[[:space:]]*policy[[:space:]]*=[[:space:]]*\"write\"' '$UI'"
check "reconcile comment names only the democratic-csi jobs" bash -c '
  grep -q "democratic-csi-iscsi-controller" "$1" &&
  grep -q "democratic-csi-iscsi-nodes" "$1" &&
  ! grep -q "plugin-nfs" "$1"
' bash "$POL/ci-reconcile.hcl"
check "only ci-patch has a write policy" \
  assert_eq "$(grep -lE '^[[:space:]]*policy[[:space:]]*=[[:space:]]*"write"' "$POL"/*.hcl)" "$POL/ci-patch.hcl"
check "ci-patch writes only nodes" \
  assert_eq "$(grep -B1 -E '^[[:space:]]*policy[[:space:]]*=[[:space:]]*"write"' "$POL/ci-patch.hcl")" $'node {\n  policy = "write"'

if grep -E -n 'ansible|midclt|nomad var get|node drain|job stop|job delete|reboot|namespace apply|volume register|nomad acl' "$ROOT/scripts/reconcile-nomad.sh" >/dev/null; then
  echo "FAIL script references a forbidden command" >&2
  FAIL=$((FAIL + 1))
else
  echo "ok script has no forbidden commands"
  PASS=$((PASS + 1))
fi

echo "${PASS} passed, ${FAIL} failed"
[[ "$FAIL" -eq 0 ]]
