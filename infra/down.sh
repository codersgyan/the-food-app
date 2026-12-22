#!/usr/bin/env bash
# down.sh saves the certificate one last time, in case certbot renewed it,
# then deletes everything Terraform created.
set -euo pipefail
cd "$(dirname "$0")"
# Settings from infra/.env, if it exists (git ignores it): CLOUDFLARE_API_TOKEN,
# and EMAIL (or SYS_0_EMAIL).
if [ -f .env ]; then set -a; . .env; set +a; fi
EMAIL=${EMAIL:-${SYS_0_EMAIL:-}}

if DOMAIN=$(terraform output -raw domain 2> /dev/null) && [ -f secrets/ssh_config ]; then
  CERT="secrets/letsencrypt-$DOMAIN.tar.gz"
  if ssh -F secrets/ssh_config -o ConnectTimeout=5 proxy 'sudo tar czf - -C / etc/letsencrypt' > "$CERT.tmp" 2> /dev/null &&
    [ -s "$CERT.tmp" ]; then
    mv "$CERT.tmp" "$CERT"
    chmod 600 "$CERT"
    echo "saved the certificate to infra/$CERT"
  else
    rm -f "$CERT.tmp"
  fi
fi

terraform init -input=false > /dev/null
terraform destroy -input=false -auto-approve
rm -f secrets/known_hosts
