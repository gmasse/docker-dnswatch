FROM alpine:3.24

LABEL org.opencontainers.image.title="docker-dnswatch" \
      org.opencontainers.image.description="Resolve a dynamic-DNS hostname and, on IPv4 change, rewrite a config file from a template and/or restart the dependent container." \
      org.opencontainers.image.source="https://github.com/gmasse/docker-dnswatch" \
      org.opencontainers.image.licenses="MIT"

# curl: Docker Engine API over the unix socket; bind-tools: dig; jq: parse API JSON.
RUN apk add --no-cache curl bind-tools jq

COPY docker-dnswatch.sh /usr/local/bin/docker-dnswatch.sh
RUN chmod +x /usr/local/bin/docker-dnswatch.sh

# Defaults live here so they are visible to BOTH the script and the HEALTHCHECK
# below; compose/`docker run -e` can override any of them. TEMPLATE has no
# default on purpose — it must be set explicitly in the file modes (like OUTPUT
# in the examples), and left unset selects reload-only mode.
ENV OUTPUT=/config/output \
    PLACEHOLDER="{{IP}}" \
    INTERVAL=300 \
    RESTART_DEPENDENTS=false \
    HEALTH_TIMEOUT=60 \
    STATE_FILE=/state/last_ip \
    VERBOSITY=normal

# File modes (TEMPLATE set): healthy once OUTPUT has been rendered — it exists,
# is non-empty, and no longer contains the placeholder. Lets a consumer gate
# startup with `depends_on: { condition: service_healthy }` so it reads a ready
# file on boot. Reload-only mode (TEMPLATE unset) writes no file, so health is
# gated on STATE_FILE instead — present once the first resolution is recorded.
HEALTHCHECK --interval=15s --timeout=5s --start-period=10s --retries=20 \
  CMD if [ -n "$TEMPLATE" ]; then [ -s "$OUTPUT" ] && ! grep -qF "$PLACEHOLDER" "$OUTPUT"; else [ -f "$STATE_FILE" ]; fi

ENTRYPOINT ["/usr/local/bin/docker-dnswatch.sh"]
