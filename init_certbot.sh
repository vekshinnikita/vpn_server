docker compose run --rm \
  -p 80:80 \
  --entrypoint certbot certbot certonly \
  --standalone \
  -d "$DOMAIN" \
  --email "$EMAIL" \
  --agree-tos \
  --non-interactive