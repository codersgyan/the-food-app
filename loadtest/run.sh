#!/usr/bin/env bash
# run.sh runs one load test from your laptop, on the machines infra/ creates:
# the proxy (nginx), the API server, the database, and a separate test runner
# that sends the traffic. Everything it measures goes into
# results/<date>-<name>/. make cloud-loadtest sets SSH_CONFIG and BASE_URL:
#
#     make cloud-loadtest NAME=dinner-rush STEPS="1"
#     make cloud-loadtest NAME=more STEPS="2 5 10 20"
#
# Each multiplier is one step. 1x is our dinner rush at launch (see shop.js):
# about 7 requests a second. A step passes when, for the whole step, menus
# stay under 1 second at p99 (the requirement from the lessons), under 1% of
# requests fail, and k6 drops under 1% of the visits because the server
# couldn't take them in time. It stops at the first step that doesn't pass.
#
# To find the limit more exactly, give it a multiplier that passed and one
# that failed, with SEARCH=1. It tries the middle, keeps the half the limit is
# in, and stops when the two are within 10% (SEARCH_GAP=0.1) of each other:
#
#     SEARCH=1 make cloud-loadtest NAME=closer STEPS="50 100"
#
# NOSTOP=1 runs every step even after one fails, to repeat a step.
# DURATION sets each step's length (3m), for a long run: DURATION=2h.
# A step measured in hours also keeps k6's result for every request
# (k6-<step>.csv.gz), a timeline of each kind of request every 10 minutes
# (timeline-<step>.csv), and nginx's access log (nginx-access.log.gz), to
# show whether anything crept up. RAW=1 does the same for shorter steps.
#
# Before the first step, a one-minute warm-up at 1x (WARMUP) fills Postgres's
# and the operating system's caches. It isn't recorded. NOTE is written to
# test.txt, for anything you changed by hand, like a dropped index.
#
# Each step starts like a real dinner rush: with the year of past orders from
# the seed, and none of the orders earlier steps placed. KEEP_ORDERS=1 keeps
# those too.
set -euo pipefail

NAME=${1:?usage: run.sh <name> "<multipliers>"}
MULTS=${2:?usage: run.sh <name> "<multipliers>"}
: "${SSH_CONFIG:?set SSH_CONFIG, the ssh config infra/up.sh wrote (infra/secrets/ssh_config)}"
BASE_URL=${BASE_URL:-https://food-api.sys0.in}
TABLETS=${TABLETS:-50}
TABLET_INTERVAL=${TABLET_INTERVAL:-10}
TABLET_MULT=${TABLET_MULT:-} # empty: the tablets follow MULT
DURATION=${DURATION:-3m}
REST=${REST:-30} # seconds between steps, so one step's tail doesn't spill into the next
SEARCH_GAP=${SEARCH_GAP:-0.1}
NOTE=${NOTE:-}
WARMUP=${WARMUP:-1}
case $DURATION in *h) RAW=${RAW:-1} ;; *) RAW=${RAW:-0} ;; esac

HERE=$(cd "$(dirname "$0")" && pwd)
OUT=${OUT:-$HERE/results/$(date -u +%Y-%m-%d)-$NAME}
mkdir -p "$OUT"

s() { ssh -F "$SSH_CONFIG" "$@"; }
PSQL='sudo docker exec -i the-food-app-db-postgres-1 psql -U food -d food'
pg_stats() { s db "$PSQL -At" < "$HERE/pg-stats.sql" > "$1"; }

echo "copying the scripts"
for host in proxy api db; do
  s "$host" 'cat > /tmp/monitor.py' < "$HERE/monitor.py"
  s "$host" 'cat > /tmp/collect-env.sh' < "$HERE/collect-env.sh"
done
s runner 'mkdir -p /tmp/loadtest'
for f in monitor.py shop.js prepare.js; do s runner "cat > /tmp/loadtest/$f" < "$HERE/$f"; done

if ! s runner 'test -s /tmp/loadtest/tokens.json'; then
  echo "logging in the customers and tablets (once)"
  s runner "cd /tmp/loadtest && k6 run -q -e BASE_URL=$BASE_URL -e OUT=tokens.json prepare.js"
fi

# The seed's orders have payment IDs that start with pay_seed, and come first.
# Anything after them was placed by a test.
SEEDED=$(s db "$PSQL -Atc \"SELECT coalesce(max(id), 0) FROM orders WHERE payment_id LIKE 'pay_seed%'\"")
clean_orders() {
  s db "$PSQL -qc 'DELETE FROM order_items WHERE order_id > $SEEDED; DELETE FROM orders WHERE id > $SEEDED'"
}
if [ "${KEEP_ORDERS:-0}" != 1 ]; then
  echo "removing orders from earlier tests, and refreshing Postgres's statistics"
  clean_orders
  s db "$PSQL -qc 'VACUUM ANALYZE'"
fi

echo "recording the setup"
for host in proxy api db; do
  s "$host" "cd the-food-app && bash /tmp/collect-env.sh $host" > "$OUT/env-before-$host.txt"
done
s runner 'echo "instance type: $(curl -s -m 2 -X PUT http://169.254.169.254/latest/api/token -H "X-aws-ec2-metadata-token-ttl-seconds: 60" |
  xargs -I{} curl -s -m 2 -H "X-aws-ec2-metadata-token: {}" http://169.254.169.254/latest/meta-data/instance-type)";
  echo "k6: $(k6 version)"; echo "vCPUs: $(nproc)"; echo "memory: $(free -m | awk "/Mem:/ {print \$2}") MB"' > "$OUT/runner.txt"
cat > "$OUT/test.txt" <<EOF
name:             $NAME
started (UTC):    $(date -u +%FT%TZ)
target:           $BASE_URL
multipliers:      $MULTS (1x = the launch dinner rush: 1 order every 12 s, 50 tablets every $TABLET_INTERVAL s)
step length:      $DURATION, with $REST s rest between steps
tablets:          $TABLETS, polls multiplied by ${TABLET_MULT:-the multiplier of each step}
search:           ${SEARCH:-no}
note:             ${NOTE:-none}
EOF

# Remember where nginx's logs end now, to save only what this test adds.
NGINX_LOG_START=$(s proxy 'sudo stat -c %s /var/log/nginx/error.log')
NGINX_ACCESS_START=$(s proxy 'sudo stat -c %s /var/log/nginx/access.log')

echo "starting the monitors"
s proxy 'sudo nohup python3 /tmp/monitor.py --out /tmp/monitor.csv --port 443 --part nginx=nginx.service > /dev/null 2>&1 &'
s api 'A=$(sudo docker inspect -f "{{.Id}}" the-food-app-api-api-1); PID=$(sudo docker inspect -f "{{.State.Pid}}" the-food-app-api-api-1);
  sudo nohup python3 /tmp/monitor.py --out /tmp/monitor.csv --port 8080 --netns-pid $PID --part api=docker-$A.scope > /dev/null 2>&1 &'
s db 'P=$(sudo docker inspect -f "{{.Id}}" the-food-app-db-postgres-1); PID=$(sudo docker inspect -f "{{.State.Pid}}" the-food-app-db-postgres-1);
  sudo nohup python3 /tmp/monitor.py --out /tmp/monitor.csv --port 5432 --netns-pid $PID --part postgres=docker-$P.scope > /dev/null 2>&1 &'
s runner 'nohup python3 /tmp/loadtest/monitor.py --out /tmp/loadtest/monitor.csv --port 0 > /dev/null 2>&1 &'
finish() {
  s runner 'pkill -x k6' 2> /dev/null || true
  for host in proxy api db; do
    s "$host" 'sudo pkill -f "^python3 /tmp/monitor.py"' || true
    s "$host" 'cat /tmp/monitor.csv' > "$OUT/monitor-$host.csv" || true
  done
  s runner 'pkill -f "^python3 /tmp/loadtest/monitor.py"' || true
  s runner 'cat /tmp/loadtest/monitor.csv' > "$OUT/monitor-runner.csv" || true
  s proxy "sudo tail -c +$((NGINX_LOG_START + 1)) /var/log/nginx/error.log" > "$OUT/nginx-error.log" || true
  if [ "$RAW" = 1 ]; then
    s proxy "sudo tail -c +$((NGINX_ACCESS_START + 1)) /var/log/nginx/access.log | gzip" > "$OUT/nginx-access.log.gz" || true
  fi
  s db "cd the-food-app && bash /tmp/collect-env.sh db" > "$OUT/env-after-db.txt" || true
}
trap finish EXIT
sleep 10 # a few quiet samples before the first step

# k6_run starts k6 on the runner in the background and waits for it to
# finish. k6 keeps going even if this laptop loses its connection for a
# while, which matters for the long run.
k6_run() {
  local stem=$1 mult=$2 duration=$3 raw=${4:-0} out=''
  [ "$raw" = 1 ] && out="--out csv=$stem.csv.gz"
  s runner "cd /tmp/loadtest && rm -f $stem.done $stem.txt $stem.json &&
    setsid nohup bash -c 'ulimit -n 65535; k6 run -q $out -e BASE_URL=$BASE_URL -e MULT=$mult -e DURATION=$duration \
      -e TABLETS=$TABLETS -e TABLET_INTERVAL=$TABLET_INTERVAL ${TABLET_MULT:+-e TABLET_MULT=$TABLET_MULT} \
      -e TOKENS=tokens.json -e OUT=$stem.json shop.js > $stem.txt 2> $stem.log; echo \$? > $stem.done' > /dev/null 2>&1 < /dev/null &"
  until s runner "test -f /tmp/loadtest/$stem.done" 2> /dev/null; do sleep 15; done
  # k6 logs a line for every failed request: over a million in a long run
  # past the limit. Keep them on the runner, and bring back only how many of
  # each kind there were.
  s runner "cd /tmp/loadtest && grep -h 'level=' $stem.log |
    sed -E 's/^time=\"[^\"]*\" //; s/[0-9]+(\.[0-9]+){3}:[0-9]+/N/g; s#/[0-9]+/#/{id}/#g; s/near=[0-9.,]+/near=…/' |
    sort | uniq -c | sort -rn > $stem-warnings.txt" || true
}

echo "warming up for a minute at ${WARMUP}x (not recorded)"
k6_run warmup "$WARMUP" 1m
sleep "$REST"

echo "step,multiplier,start_utc,end_utc,req_per_s,menu_p99_ms,failed_pct,order_failed_pct,dropped_pct,nginx_errors,passed" > "$OUT/steps.csv"
STEP=0

# run_step runs one step with multiplier $1, and sets PASSED to 1 or 0.
run_step() {
  local M=$1 S
  STEP=$((STEP + 1))
  S="$(printf %02d "$STEP")-${M}x" # names this step's files
  echo "=== step ${M}x ($DURATION)"
  [ "${KEEP_ORDERS:-0}" = 1 ] || clean_orders
  pg_stats "$OUT/pg-$S-before.json"
  local LOG_BEFORE START END NGINX_ERRORS RPS P99 FAILED ORDER_FAILED DROPPED
  LOG_BEFORE=$(s proxy 'sudo wc -l < /var/log/nginx/error.log')
  START=$(date -u +%FT%TZ)
  k6_run "k6-$S" "$M" "$DURATION" "$RAW"
  END=$(date -u +%FT%TZ)
  pg_stats "$OUT/pg-$S-after.json"
  # Copying back must not stop the test: a lost connection here would lose
  # the step's line in steps.csv, not just one file.
  s runner "cat /tmp/loadtest/k6-$S.txt" | tee "$OUT/k6-$S.txt" || true
  s runner "cat /tmp/loadtest/k6-$S-warnings.txt" > "$OUT/k6-$S-warnings.txt" || true
  s runner "cat /tmp/loadtest/k6-$S.json" > "$OUT/k6-$S.json" || true
  if [ "$RAW" = 1 ]; then
    s runner "cat /tmp/loadtest/k6-$S.csv.gz" > "$OUT/k6-$S.csv.gz" || true
    python3 "$HERE/timeline.py" "$OUT/k6-$S.csv.gz" "$OUT/timeline-$S.csv" --minutes 10 || true
  fi
  NGINX_ERRORS=$(($(s proxy 'sudo wc -l < /var/log/nginx/error.log') - LOG_BEFORE))

  local J="$OUT/k6-$S.json"
  if ! jq -e .metrics "$J" > /dev/null 2>&1; then
    echo "$STEP,$M,$START,$END,,,,,,$NGINX_ERRORS,0" >> "$OUT/steps.csv"
    echo "no k6 summary for this step (see k6-$S.txt): counted as FAILED"
    PASSED=0
    return
  fi
  RPS=$(jq '.metrics.http_reqs.values.rate // 0 | . * 10 | round / 10' "$J")
  P99=$(jq '.metrics["http_req_duration{name:menu}"].values["p(99)"] // 0 | round' "$J")
  FAILED=$(jq '.metrics.http_req_failed.values.rate // 0 | . * 100 | . * 100 | round / 100' "$J")
  ORDER_FAILED=$(jq '.metrics["http_req_failed{name:order}"].values.rate // 0 | . * 100 | . * 1000 | round / 1000' "$J")
  DROPPED=$(jq '(.metrics.dropped_iterations.values.count // 0) as $d
    | (.metrics.iterations.values.count // 0) as $i
    | if $d + $i == 0 then 0 else ($d / ($d + $i) * 100 | . * 100 | round / 100) end' "$J")
  # The requirements: menus p99 under 1 s, and ordering works 99.9% of the
  # time, so under 0.1% of POST /orders fail. Plus under 1% of all requests
  # failed, and under 1% of visits dropped.
  if jq -en "$P99 < 1000 and $FAILED < 1 and $ORDER_FAILED < 0.1 and $DROPPED < 1" > /dev/null; then PASSED=1; else PASSED=0; fi
  echo "$STEP,$M,$START,$END,$RPS,$P99,$FAILED,$ORDER_FAILED,$DROPPED,$NGINX_ERRORS,$PASSED" >> "$OUT/steps.csv"
  echo "${RPS} req/s, menu p99 ${P99} ms, failed ${FAILED}% (orders ${ORDER_FAILED}%), dropped ${DROPPED}%, nginx errors $NGINX_ERRORS: $([ "$PASSED" = 1 ] && echo passed || echo FAILED)"
}

if [ "${SEARCH:-0}" = 1 ]; then
  read -r LOW HIGH <<< "$MULTS"
  while jq -en "$HIGH > $LOW * (1 + $SEARCH_GAP)" > /dev/null; do
    MID=$(jq -n "($LOW + $HIGH) / 2 | if . < 10 then (. * 10 | round) / 10 else round end")
    if jq -en "$MID <= $LOW or $MID >= $HIGH" > /dev/null; then break; fi
    run_step "$MID"
    if [ "$PASSED" = 1 ]; then LOW=$MID; else HIGH=$MID; fi
    sleep "$REST"
  done
  echo "the limit is between ${LOW}x (passed) and ${HIGH}x (failed)" | tee "$OUT/limit.txt"
else
  for M in $MULTS; do
    run_step "$M"
    if [ "$PASSED" != 1 ] && [ "${NOSTOP:-0}" != 1 ]; then
      echo "stopping: the server didn't keep up at ${M}x"
      break
    fi
    sleep "$REST"
  done
fi

# For loadtest/proof.sh: the highest multiplier that passed, and the lowest
# that failed (empty if none did).
awk -F, 'NR > 1 { if ($11 == 1 && (lp == "" || $2 + 0 > lp)) lp = $2 + 0
                  if ($11 == 0 && (ff == "" || $2 + 0 < ff)) ff = $2 + 0 }
         END { print "LAST_PASSED=" lp; print "FIRST_FAILED=" ff }' "$OUT/steps.csv" > "$OUT/result.env"
echo "results in $OUT"
