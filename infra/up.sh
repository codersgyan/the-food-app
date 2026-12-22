#!/usr/bin/env bash
# up.sh creates the four machines with Terraform, points the domain at the
# proxy, sets up the database, the API server and nginx with deploy/setup.sh,
# and installs k6 on the test runner. See infra/README.md.
#
# It copies the repo from your laptop, as it is now, uncommitted changes
# included, so the servers run exactly the code you're looking at.
set -euo pipefail
cd "$(dirname "$0")"
# Settings from infra/.env, if it exists (git ignores it): CLOUDFLARE_API_TOKEN,
# and EMAIL (or SYS_0_EMAIL).
if [ -f .env ]; then set -a; . .env; set +a; fi
EMAIL=${EMAIL:-${SYS_0_EMAIL:-}}

: "${EMAIL:?set EMAIL, the address that gets emails about the certificate}"
SEED=${SEED:-launch}

mkdir -p secrets
rm -f secrets/known_hosts # new machines have new host keys

terraform init -input=false > /dev/null
terraform apply -input=false -auto-approve

DOMAIN=$(terraform output -raw domain)
API_IP=$(terraform output -raw api_private_ip)
DB_IP=$(terraform output -raw db_private_ip)
SSH=(ssh -F secrets/ssh_config)
CERT="secrets/letsencrypt-$DOMAIN.tar.gz"

# wait_for waits until we can log in to a machine and it has finished
# booting. Once in a while, a machine boots without reaching AWS's metadata
# service, so it never gets our SSH key. If we can't log in after 2 minutes,
# we restart it, and on the second boot it finds the service.
wait_for() {
  local host=$1 id ip tries=0
  echo "waiting for the $host machine to boot"
  until "${SSH[@]}" "$host" true 2> /dev/null; do
    tries=$((tries + 1))
    if [ "$tries" = 24 ]; then
      id=$(terraform output -json instance_ids | jq -r ".$host")
      echo "can't log in to the $host machine yet, restarting it ($id)"
      aws ec2 reboot-instances --region "$(terraform output -raw region)" --instance-ids "$id"
    fi
    # A machine that restarted has new host keys.
    ip=$(ssh -G -F secrets/ssh_config "$host" | awk '$1 == "hostname" {print $2}')
    ssh-keygen -R "$ip" -f secrets/known_hosts > /dev/null 2>&1 || true
    sleep 5
  done
  # Exit code 2 means it finished, with errors it recovered from.
  "${SSH[@]}" "$host" 'cloud-init status --wait > /dev/null || [ $? = 2 ]'
}
# The proxy first: the private machines reach the internet through it.
for host in proxy api db runner; do wait_for "$host"; done

# Copy the repo, with .git so the results can name the commit. The old
# results stay on the laptop.
for host in proxy api db; do
  echo "copying the repo to the $host machine"
  (cd .. && git ls-files -co --exclude-standard --deduplicate | grep -v '^loadtest/results/' |
    while IFS= read -r f; do [ -e "$f" ] && echo "$f"; done |
    COPYFILE_DISABLE=1 tar czf - -T - .git) |
    "${SSH[@]}" "$host" 'rm -rf the-food-app && mkdir the-food-app && tar xzf - -C the-food-app --warning=no-unknown-keyword'
done

# One Postgres password, for the database machine and the API server.
PASSWORD=$(openssl rand -hex 16)

"${SSH[@]}" db "cd the-food-app && POSTGRES_PASSWORD=$PASSWORD ./deploy/setup.sh db"
"${SSH[@]}" api "cd the-food-app && DB_HOST=$DB_IP POSTGRES_PASSWORD=$PASSWORD SEED=$SEED ./deploy/setup.sh api"

# Reuse the certificate from last time, so Let's Encrypt doesn't have to issue
# a new one for every new server. certbot renews it when it gets old.
if [ -f "$CERT" ]; then
  echo "restoring the certificate for $DOMAIN"
  "${SSH[@]}" proxy 'sudo tar xzf - -C /' < "$CERT"
fi
"${SSH[@]}" proxy "cd the-food-app && API_HOST=$API_IP DOMAIN=$DOMAIN EMAIL=$EMAIL ./deploy/setup.sh proxy"

echo "saving the certificate to infra/$CERT"
"${SSH[@]}" proxy 'sudo tar czf - -C / etc/letsencrypt' > "$CERT.tmp"
mv "$CERT.tmp" "$CERT"
chmod 600 "$CERT"

echo "setting up the test runner"
"${SSH[@]}" runner 'bash -s' < ../loadtest/setup-runner.sh

cat << EOF

Ready: https://$DOMAIN
  log in to a machine: ssh -F infra/secrets/ssh_config proxy   (or api, db, runner)

Run one load test:   make cloud-loadtest NAME=dinner-rush STEPS="1"
Run the whole proof: make cloud-proof
Delete everything:   make cloud-down
EOF
