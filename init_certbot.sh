#!/usr/bin/env bash

set -euo pipefail

cd "$(dirname "$0")"

source .env

: "${DOMAIN:?DOMAIN не указан в .env}"
: "${EMAIL:?EMAIL не указан в .env}"

docker compose run --rm --entrypoint certbot certbot certonly \
  --webroot \
  -w /var/www/certbot \
  -d "$DOMAIN" \
  --email "$EMAIL" \
  --agree-tos \
  --non-interactive