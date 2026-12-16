# Peel Home Nostr service: nostr-relay on 127.0.0.1:8096 in strut's network.
FROM node:22-alpine AS base

WORKDIR /app
COPY package.json package-lock.json /app/
RUN npm ci --omit=dev

COPY auth.mjs media.mjs normalize.mjs push.mjs relay-pool.mjs relay.mjs signer.mjs store.mjs ws.mjs /app/
COPY entrypoint.sh /app/entrypoint.sh
RUN chmod +x /app/entrypoint.sh

ENTRYPOINT ["/app/entrypoint.sh"]
