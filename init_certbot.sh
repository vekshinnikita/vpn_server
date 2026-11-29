#!/usr/bin/env bash

set -euo pipefail

cd "$(dirname "$0")"

source .env

: "${DOMAIN:?DOMAIN не указан в .env}"
: "${EMAIL:?EMAIL не указан в .env}"

docker compose run --rm \
  -p 80:80 \
  --entrypoint certbot certbot certonly \
  --standalone \
  -d "$DOMAIN" \
  --email "$EMAIL" \
  --agree-tos \
  --non-interactive