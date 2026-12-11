# syntax=docker/dockerfile:1

# UniFi OS Server, built from Ubiquiti's installer for linux-x64.
#
# With no build arguments the latest release is looked up in Ubiquiti's
# firmware API. To build a specific release pass UOS_VERSION, or pass
# UOS_VERSION, UOS_URL and UOS_SHA256 together to skip the lookup.

ARG DEBIAN_IMAGE=debian:trixie-slim@sha256:8aa5a7bf5a1955bddbe7d74fcdd0b91ab30e74362a8b73af672b0481b35b44a0

# ---------------------------------------------------------------------------
# fetch: download the installer and verify its checksum
# ---------------------------------------------------------------------------
FROM ${DEBIAN_IMAGE} AS fetch

SHELL ["/bin/bash", "-o", "pipefail", "-c"]

# hadolint ignore=DL3008
RUN apt-get update \
    && apt-get install -y --no-install-recommends ca-certificates curl jq unzip zstd \
    && rm -rf /var/lib/apt/lists/*

ARG UMOCI_VERSION=0.6.0
ARG UMOCI_SHA256=b51c267ec394499e42c6fde47f240b7b7dba57ea49df0b5acd304378b82a3b71
RUN curl --proto '=https' --tlsv1.2 -fsSL --retry 5 -o /usr/local/bin/umoci \
        "https://github.com/opencontainers/umoci/releases/download/v${UMOCI_VERSION}/umoci.linux.amd64" \
    && echo "${UMOCI_SHA256}  /usr/local/bin/umoci" | sha256sum -c - \
    && chmod 0755 /usr/local/bin/umoci

COPY --chmod=0755 build/resolve-release build/fetch-installer /usr/local/bin/

ARG UOS_VERSION=""
ARG UOS_URL=""
ARG UOS_SHA256=""
RUN UOS_VERSION="${UOS_VERSION}" UOS_URL="${UOS_URL}" UOS_SHA256="${UOS_SHA256}" \
    fetch-installer /work

# ---------------------------------------------------------------------------
# extract: unpack the image embedded in the installer, without network access
# ---------------------------------------------------------------------------
FROM fetch AS extract

COPY --chmod=0755 build/unpack-oci build/extract-rootfs /usr/local/bin/

RUN --network=none extract-rootfs /work/installer.bin /rootfs /rootfs-meta \
    && rm -f /work/installer.bin

# The image's own files go into the same tree, so that the published image has
# one filesystem layer.
COPY root/ /rootfs/

# ---------------------------------------------------------------------------
# apps: the vendor root filesystem, with the applications UniFi OS updates by
# itself brought to their newest release by UniFi OS's own tool. UOS_APPS=shipped
# leaves them as the installer ships them.
# ---------------------------------------------------------------------------
FROM scratch AS apps

COPY --from=extract /rootfs/ /
COPY --from=extract /work/release.env /usr/local/share/uos/release.env

ARG UOS_APPS=latest
RUN case "${UOS_APPS}" in \
        latest) UOS_VERSION="$(sed -n 's/^UOS_VERSION=//p' /usr/local/share/uos/release.env)" /usr/local/lib/uos/app-updates install ;; \
        shipped) echo "the applications stay as the installer ships them" ;; \
        *) echo "UOS_APPS must be latest or shipped, not '${UOS_APPS}'" >&2; exit 1 ;; \
    esac \
    && rm -f /usr/local/share/uos/release.env

# ---------------------------------------------------------------------------
# prepare: what every installation needs changed, without network access
# ---------------------------------------------------------------------------
FROM extract AS prepare

RUN rm -rf /rootfs
COPY --from=apps / /rootfs/
COPY --chmod=0755 build/save-pristine build/reset-identity build/adapt-systemd /usr/local/bin/
RUN --network=none save-pristine /rootfs \
    && reset-identity /rootfs \
    && adapt-systemd /rootfs \
    && mkdir -p /rootfs/usr/local/share/uos/vendor \
    && for list in mounts.json portmap.json; do \
           if [ -f "/rootfs-meta/$list" ]; then cp "/rootfs-meta/$list" /rootfs/usr/local/share/uos/vendor/; fi; \
       done

ARG IMAGE_REVISION=local
RUN grep -E '^UOS_(VERSION|SHA256)=' /work/release.env > /rootfs/build_version \
    && printf 'IMAGE_REVISION=%s\n' "${IMAGE_REVISION}" >> /rootfs/build_version \
    && cat /rootfs/build_version

# ---------------------------------------------------------------------------
# final image: the vendor root filesystem with this image's entrypoint
# ---------------------------------------------------------------------------
FROM scratch

COPY --from=prepare /rootfs/ /

ARG UOS_VERSION=""
ARG UOS_SHA256=""
ARG IMAGE_REVISION=local
ARG BUILD_DATE=""
ARG VCS_REF=""

LABEL org.opencontainers.image.title="unifi-os-server" \
      org.opencontainers.image.description="Ubiquiti UniFi OS Server for Docker and Unraid" \
      org.opencontainers.image.source="https://github.com/kronflux/docker-unifi-os-server" \
      org.opencontainers.image.url="https://github.com/kronflux/docker-unifi-os-server" \
      org.opencontainers.image.licenses="GPL-3.0-only" \
      org.opencontainers.image.version="${UOS_VERSION}-${IMAGE_REVISION}" \
      org.opencontainers.image.revision="${VCS_REF}" \
      org.opencontainers.image.created="${BUILD_DATE}" \
      io.github.kronflux.uos.version="${UOS_VERSION}" \
      io.github.kronflux.uos.sha256="${UOS_SHA256}" \
      io.github.kronflux.image.revision="${IMAGE_REVISION}"

ENV PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    container=docker

STOPSIGNAL SIGRTMIN+3

VOLUME /config

EXPOSE 443/tcp 8080/tcp 8443/tcp 8444/tcp 8843/tcp 8880/tcp 8881/tcp 8882/tcp \
       6789/tcp 5671/tcp 28082/tcp \
       3478/udp 5514/udp 10001/udp 10003/udp

HEALTHCHECK --start-period=10m --start-interval=5s --interval=30s --timeout=10s --retries=3 \
    CMD ["/usr/local/bin/uos-healthcheck"]

ENTRYPOINT ["/usr/local/bin/uos-entrypoint"]
