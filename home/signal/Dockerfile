# Peel Home Signal service: signal-cli JSON-RPC daemon + signal-relay.
# Out-of-process daemon keeps GPLv3 signal-cli isolated from Peel's Swift/Kotlin code.
FROM eclipse-temurin:21-jre-alpine AS base

ARG SIGNAL_CLI_VERSION=0.13.12

RUN apk add --no-cache nodejs curl tar ca-certificates \
    && curl -fsSL "https://github.com/AsamK/signal-cli/releases/download/v${SIGNAL_CLI_VERSION}/signal-cli-${SIGNAL_CLI_VERSION}.tar.gz" \
       -o /tmp/signal-cli.tar.gz \
    && tar xf /tmp/signal-cli.tar.gz -C /opt \
    && ln -s "/opt/signal-cli-${SIGNAL_CLI_VERSION}/bin/signal-cli" /usr/local/bin/signal-cli \
    && rm -f /tmp/signal-cli.tar.gz

WORKDIR /app
COPY auth.mjs normalize.mjs push.mjs relay.mjs signal-cli-client.mjs store.mjs ws.mjs /app/
COPY entrypoint.sh /app/entrypoint.sh
RUN chmod +x /app/entrypoint.sh

ENTRYPOINT ["/app/entrypoint.sh"]
