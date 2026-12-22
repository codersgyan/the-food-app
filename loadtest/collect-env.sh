#!/usr/bin/env bash
# collect-env.sh prints everything about one of our three machines that a
# test result depends on: the machine, the versions, the settings and, on the
# database machine, the data. It never prints a secret. Run it from the repo
# folder on that machine:
#
#     bash loadtest/collect-env.sh proxy|api|db
set -u
ROLE=${1:?usage: collect-env.sh proxy|api|db}

meta() {
  local token
  token=$(curl -s -m 2 -X PUT http://169.254.169.254/latest/api/token -H "X-aws-ec2-metadata-token-ttl-seconds: 60")
  curl -s -m 2 -H "X-aws-ec2-metadata-token: $token" "http://169.254.169.254/latest/meta-data/$1"
}

echo "== $ROLE machine"
echo "instance type:      $(meta instance-type)"
echo "availability zone:  $(meta placement/availability-zone)"
echo "private address:    $(meta local-ipv4)"
echo "vCPUs:              $(nproc)"
echo "memory:             $(free -m | awk '/Mem:/ {print $2}') MB"
echo "os:                 $(. /etc/os-release && echo "$PRETTY_NAME")"
echo "kernel:             $(uname -r)"
echo "arch:               $(uname -m)"

case $ROLE in
  proxy)
    echo
    echo "== nginx"
    echo "version:            $(nginx -v 2>&1 | cut -d/ -f2)"
    echo "workers:            $(grep -E '^\s*worker_processes' /etc/nginx/nginx.conf | tr -d ';' | awk '{print $2}') (auto = one per CPU)"
    echo "connections:        $(grep -E '^\s*worker_connections' /etc/nginx/nginx.conf | tr -d ';' | awk '{print $2}') per worker"
    for f in /etc/nginx/sites-enabled/*; do
      echo
      echo "== nginx config ($f)"
      cat "$f"
    done
    ;;

  api)
    echo
    echo "== software"
    echo "git commit:         $(git rev-parse --short HEAD) ($(git log -1 --format=%s))"
    # The repo is copied from the laptop, so it can have changes not yet committed.
    changed=$(git status --porcelain | wc -l)
    if [ "$changed" -gt 0 ]; then
      echo "uncommitted:        $changed files, diff $(git diff HEAD | sha256sum | cut -c1-12):"
      git status --porcelain | sed 's/^/                    /'
    fi
    echo "docker:             $(sudo docker version --format '{{.Server.Version}}')"
    echo "api image:          $(sudo docker inspect -f '{{.Image}}' the-food-app-api-api-1 | cut -c1-19)"
    echo
    echo "== settings"
    echo "set in /etc/food-api.env (names only): $(sudo cut -d= -f1 /etc/food-api.env | tr '\n' ' ')"
    echo "database pool:      pgxpool default, max(4, CPUs) = $(( $(nproc) > 4 ? $(nproc) : 4 )) connections"
    ;;

  db)
    psql() { sudo docker exec -i the-food-app-db-postgres-1 psql -U food -d food -At -c "$1"; }
    echo
    echo "== postgres"
    echo "version:            $(psql 'SHOW server_version')"
    for s in max_connections shared_buffers effective_cache_size work_mem; do
      printf '%-20s%s\n' "$s:" "$(psql "SHOW $s")"
    done
    echo
    echo "== data"
    for t in restaurants dishes users addresses orders order_items; do
      printf '%-20s%s rows\n' "$t:" "$(psql "SELECT count(*) FROM $t")"
    done
    echo "database size:      $(psql "SELECT pg_size_pretty(pg_database_size('food'))")"
    echo "indexes:            $(psql "SELECT string_agg(indexname, ', ' ORDER BY indexname) FROM pg_indexes WHERE schemaname = 'public'")"
    ;;
esac
