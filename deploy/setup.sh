#!/usr/bin/env bash
# setup.sh sets up one of the three machines from deploy/README.md, in the
# same order as the guide, and prints each step as it goes. It's safe to run
# again: a step that's already done is skipped.
#
# Run it on each machine, from the repo folder, in this order:
#
#     ./deploy/setup.sh db                                  # the database machine
#     DB_HOST=10.0.2.20 POSTGRES_PASSWORD=… ./deploy/setup.sh api
#     API_HOST=10.0.2.10 DOMAIN=food-api.sys0.in EMAIL=you@example.com ./deploy/setup.sh proxy
#
# On the API machine, SEED=small (the default) adds the sample data,
# SEED=launch adds the launch numbers for load tests (50 restaurants with 40
# dishes, 1,000 customers, and a year of orders), and SEED=none adds nothing.
# Seeding empties every table first, so it only happens when the database has
# no restaurants yet.
set -euo pipefail

ROLE=${1:?usage: setup.sh db|api|proxy}
cd "$(dirname "$0")/.."
step() { printf '\n=== %s\n' "$*"; }
export DEBIAN_FRONTEND=noninteractive
# This machine's private address, the one the other machines reach it on.
PRIVATE_IP=${PRIVATE_IP:-$(ip -4 route get 1.1.1.1 | awk '{for (i = 1; i < NF; i++) if ($i == "src") print $(i + 1)}')}

install_docker() {
  step "Install Docker from Docker's own apt repository"
  if ! command -v docker > /dev/null; then
    sudo apt-get update -qq
    sudo apt-get install -y -qq ca-certificates curl
    sudo install -m 0755 -d /etc/apt/keyrings
    sudo curl -fsSL https://download.docker.com/linux/ubuntu/gpg -o /etc/apt/keyrings/docker.asc
    sudo chmod a+r /etc/apt/keyrings/docker.asc
    sudo tee /etc/apt/sources.list.d/docker.sources > /dev/null <<EOF
Types: deb
URIs: https://download.docker.com/linux/ubuntu
Suites: $(. /etc/os-release && echo "${UBUNTU_CODENAME:-$VERSION_CODENAME}")
Components: stable
Architectures: $(dpkg --print-architecture)
Signed-By: /etc/apt/keyrings/docker.asc
EOF
    sudo apt-get update -qq
    sudo apt-get install -y -qq docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
  fi
  sudo docker compose version
}

setup_db() {
  install_docker

  step "Make the settings file"
  if ! sudo test -f /etc/food-db.env; then
    sudo tee /etc/food-db.env > /dev/null <<EOF
POSTGRES_PASSWORD=${POSTGRES_PASSWORD:-$(openssl rand -hex 16)}
PRIVATE_IP=$PRIVATE_IP
EOF
    sudo chmod 600 /etc/food-db.env
    echo "made /etc/food-db.env. The API machine needs the same POSTGRES_PASSWORD:"
    echo "    sudo grep POSTGRES_PASSWORD /etc/food-db.env"
  else
    echo "/etc/food-db.env already exists, keeping it"
  fi

  step "Start Postgres"
  local compose="sudo docker compose -f compose.db.yaml --env-file /etc/food-db.env"
  $compose up -d --build --wait
  sudo docker builder prune -f > /dev/null
  echo "Postgres listens on $PRIVATE_IP:5432"
}

setup_api() {
  install_docker

  step "Make the settings file"
  if ! sudo test -f /etc/food-api.env; then
    : "${DB_HOST:?set DB_HOST, the private address of the database machine}"
    : "${POSTGRES_PASSWORD:?set POSTGRES_PASSWORD, the one in /etc/food-db.env on the database machine}"
    sudo tee /etc/food-api.env > /dev/null <<EOF
JWT_SECRET=$(openssl rand -hex 32)
PAYMENT_WEBHOOK_SECRET=$(openssl rand -hex 32)
POSTGRES_PASSWORD=$POSTGRES_PASSWORD
DB_HOST=$DB_HOST
PRIVATE_IP=$PRIVATE_IP
EOF
    sudo chmod 600 /etc/food-api.env
    echo "made /etc/food-api.env with new secrets"
  else
    echo "/etc/food-api.env already exists, keeping it"
  fi

  step "Start the API server, and create the tables"
  local compose="sudo docker compose -f compose.api.yaml --env-file /etc/food-api.env"
  $compose up -d --build
  sudo docker builder prune -f > /dev/null
  $compose run --rm api migrate up

  step "Add the data"
  # The API image has no psql, so ask the API server itself: an empty
  # database has no restaurant 1.
  local seeded=0 code
  for _ in $(seq 1 30); do
    code=$(curl -s -o /dev/null -w '%{http_code}' "$PRIVATE_IP:8080/v1/restaurants/1/menu" || true)
    [ "$code" = 200 ] && seeded=1 && break
    [ "$code" = 404 ] && break
    sleep 1
  done
  if [ "$seeded" = 1 ]; then
    echo "the database already has restaurants, not seeding"
  else
    case ${SEED:-small} in
      small) $compose run --rm api seed ;;
      launch) $compose run --rm api seed -restaurants 50 -dishes 40 -customers 1000 -orders 365000 ;;
      none) echo "not seeding" ;;
      *) echo "SEED must be small, launch or none" >&2; exit 1 ;;
    esac
  fi
  curl -sf -o /dev/null "$PRIVATE_IP:8080/v1/restaurants/1/menu" && echo "the API server answers on $PRIVATE_IP:8080"
}

setup_proxy() {
  : "${API_HOST:?set API_HOST, the private address of the API machine}"
  : "${DOMAIN:?set DOMAIN, like food-api.sys0.in}"
  : "${EMAIL:?set EMAIL, for the certificate}"

  step "Check that the API server answers from here"
  curl -sf -o /dev/null "$API_HOST:8080/v1/restaurants/1/menu" && echo "the API server answers on $API_HOST:8080"

  step "Install nginx and certbot"
  sudo apt-get update -qq
  sudo apt-get install -y -qq nginx certbot python3-certbot-nginx bind9-dnsutils

  # Ubuntu's nginx allows 768 connections per worker. Each request uses two,
  # one from the client and one to our API server, and nginx runs one worker
  # per CPU, so on a 1-CPU machine that's only about 384 clients at once.
  # Allow more, and let each worker open enough files for them.
  sudo sed -i 's/worker_connections 768;/worker_connections 4096;/' /etc/nginx/nginx.conf
  grep -q '^worker_rlimit_nofile' /etc/nginx/nginx.conf ||
    sudo sed -i '/^worker_processes/a worker_rlimit_nofile 8192;' /etc/nginx/nginx.conf

  step "Get a certificate"
  # Let's Encrypt checks the domain over port 80, so the domain has to point here first.
  local my_ip
  my_ip=$(curl -s https://checkip.amazonaws.com)
  for _ in $(seq 1 60); do
    # Every answer has to be this machine: an old record left behind would
    # send Let's Encrypt, and some of our visitors, somewhere else.
    [ "$(dig +short "$DOMAIN" @1.1.1.1 | sort -u)" = "$my_ip" ] && break
    echo "waiting for $DOMAIN to point to $my_ip, and only to it (now: $(dig +short "$DOMAIN" @1.1.1.1 | tr '\n' ' '))"
    sleep 10
  done
  if sudo test -d "/etc/letsencrypt/live/$DOMAIN"; then
    echo "a certificate for $DOMAIN is already here, keeping it"
  else
    sudo certbot certonly --nginx -d "$DOMAIN" --deploy-hook "systemctl reload nginx" \
      --agree-tos -m "$EMAIL" --no-eff-email --non-interactive
  fi

  step "Start nginx in front of the API server"
  sed -e "s/food-api\.sys0\.in/$DOMAIN/g" -e "s/10\.0\.2\.10:8080/$API_HOST:8080/g" deploy/nginx/food-api.conf |
    sudo tee "/etc/nginx/sites-available/$DOMAIN.conf" > /dev/null
  sudo ln -sf "/etc/nginx/sites-available/$DOMAIN.conf" /etc/nginx/sites-enabled/
  sudo nginx -t
  sudo systemctl reload nginx

  step "Check it"
  curl -sf -o /dev/null "https://$DOMAIN/v1/restaurants/1/menu" && echo "https://$DOMAIN answers"
}

case $ROLE in
  db) setup_db ;;
  api) setup_api ;;
  proxy) setup_proxy ;;
  *) echo "usage: setup.sh db|api|proxy" >&2; exit 2 ;;
esac
