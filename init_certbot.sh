#!/usr/bin/env bash

set -euo pipefail

cd "$(dirname "$0")"

source .env

: "${DOMAIN:?DOMAIN не указан в .env}"
: "${EMAIL:?EMAIL не указан в .env}"

ports=()
authenticator=(--webroot --webroot-path /var/www/certbot)
running_services=$(docker compose ps --status running --services nginx)
if [[ "$running_services" != nginx ]]; then
  ports=(-p 80:80)
  authenticator=(--standalone)
fi

docker compose run --rm --no-deps -T "${ports[@]}" \
  --entrypoint certbot certbot certonly \
  "${authenticator[@]}" \
  --cert-name "$DOMAIN" --expand \
  -d "$DOMAIN" -d "assets.$DOMAIN" -d "media.$DOMAIN" -d "sync.$DOMAIN" -d "edge.$DOMAIN" \
  -d "sub.$DOMAIN" \
  --email "$EMAIL" \
  --agree-tos \
  --non-interactive
