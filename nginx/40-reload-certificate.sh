#!/bin/sh

certificate="/etc/letsencrypt/live/$DOMAIN/fullchain.pem"
loaded=$(sha256sum "$certificate") || exit 1

(
    while sleep 30; do
        current=$(sha256sum "$certificate") || continue
        [ "$current" != "$loaded" ] || continue

        if nginx -t -q && nginx -s reload; then
            loaded=$current
        fi
    done
) &
