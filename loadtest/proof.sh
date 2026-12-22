#!/usr/bin/env bash
# proof.sh runs the whole proof-one-server test with one command: it creates
# the machines, runs every test, saves the results, and deletes the machines,
# even when a test fails or you press Ctrl+C.
#
#     export EMAIL=you@example.com CLOUDFLARE_API_TOKEN=…   # and AWS credentials
#     make cloud-proof
#
# The plan, all at the launch numbers (see shop.js):
#
#   1. dinner-rush:     3 minutes at 1x, our real dinner rush.
#   2. ceiling:         more traffic, step by step (CEILING_STEPS), until a
#                       step fails.
#   3. ceiling-closer:  between the last step that passed and the first that
#                       failed, until the two are within 10%.
#   4. long-run:        the highest load that passed, for 2 hours (LONG),
#                       as long as the real dinner rush.
#
# Results go to results/<date>-proof/. KEEP=1 leaves the machines running at
# the end, for a look around; delete them later with make cloud-down.
# SKIP_UP=1 uses machines that already exist.
set -euo pipefail
cd "$(dirname "$0")"
# Settings from infra/.env, if it exists (git ignores it): CLOUDFLARE_API_TOKEN,
# and EMAIL (or SYS_0_EMAIL).
if [ -f ../infra/.env ]; then set -a; . ../infra/.env; set +a; fi
EMAIL=${EMAIL:-${SYS_0_EMAIL:-}}

# Keep the Mac awake for the whole run.
if [ "$(uname)" = Darwin ] && [ -z "${CAFFEINATED:-}" ]; then
  CAFFEINATED=1 exec caffeinate -i "$PWD/$(basename "$0")" "$@"
fi

CEILING_STEPS=${CEILING_STEPS:-2 5 10 20 50 100 200 500 1000}
LONG=${LONG:-2h}
ROOT=results/$(date -u +%Y-%m-%d)-proof
mkdir -p "$ROOT"
exec > >(tee -a "$ROOT/proof.log") 2>&1
echo "proof started $(date -u +%FT%TZ)"

teardown() {
  if [ "${KEEP:-0}" = 1 ]; then
    echo "KEEP=1: the machines are still running. Delete them with: make cloud-down"
  else
    echo "deleting the machines"
    ../infra/down.sh
  fi
  echo "proof ended $(date -u +%FT%TZ). Results in loadtest/$ROOT"
}
trap teardown EXIT

if [ "${SKIP_UP:-0}" != 1 ]; then
  ../infra/up.sh
fi

export SSH_CONFIG BASE_URL
SSH_CONFIG=$(terraform -chdir=../infra output -raw ssh_config)
BASE_URL=https://$(terraform -chdir=../infra output -raw domain)

# run_test <dir> <name> <multipliers>, with any settings in front (like
# SEARCH=1), then reads that test's LAST_PASSED and FIRST_FAILED.
run_test() {
  local dir=$1 name=$2 mults=$3
  OUT="$ROOT/$dir" ./run.sh "$name" "$mults" || true
  LAST_PASSED='' FIRST_FAILED=''
  if [ -f "$ROOT/$dir/result.env" ]; then
    # shellcheck disable=SC1090
    . "$ROOT/$dir/result.env"
  fi
  echo "$dir: last passed ${LAST_PASSED:-none}, first failed ${FIRST_FAILED:-none}" | tee -a "$ROOT/plan.txt"
}

echo "== 1. the dinner rush at launch"
run_test 01-dinner-rush dinner-rush 1
if [ -z "$LAST_PASSED" ]; then
  echo "the dinner rush itself didn't pass, so there's no ceiling to find. Stopping."
  exit 1
fi

echo "== 2. more traffic until it breaks"
run_test 02-ceiling ceiling "$CEILING_STEPS"
LIMIT=${LAST_PASSED:-1}
if [ -n "$FIRST_FAILED" ]; then
  echo "== 3. closer to the limit"
  SEARCH=1 run_test 03-ceiling-closer ceiling-closer "$LIMIT $FIRST_FAILED"
  LIMIT=${LAST_PASSED:-$LIMIT}
else
  echo "no step failed, up to the last of: $CEILING_STEPS"
fi

echo "== 4. ${LIMIT}x for $LONG"
DURATION=$LONG NOSTOP=1 run_test 04-long-run long-run "$LIMIT"
