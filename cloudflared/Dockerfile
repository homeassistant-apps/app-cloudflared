FROM ghcr.io/hassio-addons/base:22.0.0

# Set S6 verbosity level
ENV S6_VERBOSITY="1"

# Setup base
ARG BUILD_ARCH="amd64"

# renovate: datasource=repology depName=yq packageName=alpine_3_25/yq-go versioning=loose
ARG YQ_VERSION="4.54.1-r1"
# renovate: datasource=github-releases depName=cloudflared packageName=cloudflare/cloudflared versioning=loose
ARG CLOUDFLARED_VERSION="2026.12.2"

# Install yq and cloudflared before copying the runtime scripts, so editing
# a script does not invalidate the dependency layer
RUN --mount=type=bind,source=build.sh,target=/build.sh ["/build.sh"]

# Copy root filesystem
COPY rootfs /

# Report the first health state within seconds, the Supervisor waits for it on start
HEALTHCHECK --start-period=30s --start-interval=5s --interval=30s \
    CMD ["/usr/bin/healthcheck"]

CMD ["/run.sh"]

# Build arguments
ARG BUILD_DATE
ARG BUILD_DESCRIPTION
ARG BUILD_NAME
ARG BUILD_REF
ARG BUILD_REPOSITORY
ARG BUILD_VERSION

# Labels
LABEL \
    io.hass.name="${BUILD_NAME}" \
    io.hass.description="${BUILD_DESCRIPTION}" \
    io.hass.arch="${BUILD_ARCH}" \
    io.hass.type="app" \
    io.hass.version="${BUILD_VERSION}" \
    maintainer="homeassistant-apps <https://github.com/homeassistant-apps>" \
    org.opencontainers.image.title="${BUILD_NAME}" \
    org.opencontainers.image.description="${BUILD_DESCRIPTION}" \
    org.opencontainers.image.vendor="homeassistant-apps <https://github.com/homeassistant-apps>" \
    org.opencontainers.image.authors="homeassistant-apps <https://github.com/homeassistant-apps>" \
    org.opencontainers.image.licenses="MIT" \
    org.opencontainers.image.url="https://github.com/${BUILD_REPOSITORY}" \
    org.opencontainers.image.source="https://github.com/${BUILD_REPOSITORY}" \
    org.opencontainers.image.documentation="https://github.com/${BUILD_REPOSITORY}/blob/main/README.md" \
    org.opencontainers.image.created="${BUILD_DATE}" \
    org.opencontainers.image.revision="${BUILD_REF}" \
    org.opencontainers.image.version="${BUILD_VERSION}"
