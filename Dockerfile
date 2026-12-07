# syntax=docker/dockerfile:1.7
# =============================================================================
#  qBittorrent Enhanced Edition · s6-overlay v3 · rootless / Quadlet 友好
#
#  支持 linux/amd64 与 linux/arm64；其它架构在构建时直接失败，不会产出
#  「能启动但跑错二进制」的镜像。
#
#  版本默认值只在这里定义：CI 与 Makefile 通过 scripts/dockerfile-arg.sh 读取。
# =============================================================================

ARG ALPINE_VERSION=3.22
ARG QBITTORRENT_VERSION=5.3.1.10
ARG S6_OVERLAY_VERSION=3.2.3.2

# -----------------------------------------------------------------------------
# stage 1：下载并校验上游静态二进制（跑在构建机架构，不需要 QEMU）
# -----------------------------------------------------------------------------
FROM --platform=$BUILDPLATFORM alpine:${ALPINE_VERSION} AS upstream

SHELL ["/bin/ash", "-o", "pipefail", "-c"]

ARG QBITTORRENT_VERSION
ARG QBITTORRENT_SHA256_AMD64=""
ARG QBITTORRENT_SHA256_ARM64=""
ARG TARGETARCH

RUN apk add --no-cache curl unzip

WORKDIR /pkg

RUN set -eux; \
    case "${TARGETARCH}" in \
      amd64) upstream_arch=x86_64; elf_machine=3e00; want_sha="${QBITTORRENT_SHA256_AMD64}" ;; \
      arm64) upstream_arch=aarch64; elf_machine=b700; want_sha="${QBITTORRENT_SHA256_ARM64}" ;; \
      *) echo "ERROR: 不支持的架构 '${TARGETARCH}'（仅 linux/amd64 / linux/arm64）" >&2; exit 1 ;; \
    esac; \
    url="https://github.com/c0re100/qBittorrent-Enhanced-Edition/releases/download/release-${QBITTORRENT_VERSION}/qbittorrent-enhanced-nox_${upstream_arch}-linux-musl_static.zip"; \
    echo "==> downloading ${url}"; \
    curl -fsSL --retry 3 --retry-delay 2 --connect-timeout 20 -o pkg.zip "${url}"; \
    if [ -n "${want_sha}" ]; then \
      echo "${want_sha}  pkg.zip" | sha256sum -c -; \
    fi; \
    unzip -q -o pkg.zip -d ext; \
    bin="$(find ext -type f -size +1048576c -print -quit)"; \
    [ -n "${bin}" ] || { echo "ERROR: 压缩包内没有找到二进制文件" >&2; exit 1; }; \
    install -D -m 0755 "${bin}" /out/qbittorrent-nox; \
    size="$(wc -c < /out/qbittorrent-nox)"; \
    [ "${size}" -ge 1048576 ] || { echo "ERROR: 二进制体积异常（${size} 字节）" >&2; exit 1; }; \
    magic="$(head -c 4 /out/qbittorrent-nox | od -An -tx1 | tr -d ' \n')"; \
    [ "${magic}" = "7f454c46" ] || { echo "ERROR: 不是 ELF 文件（magic=${magic}）" >&2; exit 1; }; \
    machine="$(od -An -tx1 -j 18 -N 2 /out/qbittorrent-nox | tr -d ' \n')"; \
    [ "${machine}" = "${elf_machine}" ] || { \
      echo "ERROR: 二进制架构与目标不符（target=${TARGETARCH}, e_machine=${machine}）" >&2; exit 1; }; \
    printf 'qbittorrent-nox %s · linux/%s · %s bytes\n' "${QBITTORRENT_VERSION}" "${TARGETARCH}" "${size}"

# -----------------------------------------------------------------------------
# stage 2：运行镜像
# -----------------------------------------------------------------------------
FROM alpine:${ALPINE_VERSION} AS runtime

SHELL ["/bin/ash", "-o", "pipefail", "-c"]

ARG QBITTORRENT_VERSION
ARG S6_OVERLAY_VERSION
ARG WITH_PYTHON=1
ARG IMAGE_SOURCE=""
ARG VCS_REF=""
ARG TARGETARCH

LABEL org.opencontainers.image.title="qbittorrentee" \
      org.opencontainers.image.description="qBittorrent Enhanced Edition + s6-overlay v3, PUID/PGID 可用，适配 rootless Podman / Quadlet（linux/amd64, linux/arm64）" \
      org.opencontainers.image.version="${QBITTORRENT_VERSION}" \
      org.opencontainers.image.s6-overlay.version="${S6_OVERLAY_VERSION}" \
      org.opencontainers.image.source="${IMAGE_SOURCE}" \
      org.opencontainers.image.revision="${VCS_REF}" \
      org.opencontainers.image.licenses="GPL-2.0-or-later"

#   S6_BEHAVIOUR_IF_STAGE2_FAILS=2 : cont-init.d 失败即停容器
#   S6_SERVICES_GRACETIME=15000    : 停机时给 qBittorrent 的落盘窗口（毫秒）
#   S6_KILL_GRACETIME=15000        : SIGKILL 前的最终等待
ENV S6_BEHAVIOUR_IF_STAGE2_FAILS=2 \
    S6_KILL_GRACETIME=15000 \
    S6_SERVICES_GRACETIME=15000 \
    S6_VERBOSITY=2 \
    HOME=/config

RUN set -eux; \
    apk add --no-cache ca-certificates shadow tzdata; \
    if [ "${WITH_PYTHON}" = "1" ]; then apk add --no-cache python3; fi

# s6-overlay v3：下载 + sha256 校验 + 解包
RUN set -eux; \
    case "${TARGETARCH}" in \
      amd64) s6_arch=x86_64 ;; \
      arm64) s6_arch=aarch64 ;; \
      *) echo "ERROR: 不支持的架构 '${TARGETARCH}'" >&2; exit 1 ;; \
    esac; \
    apk add --no-cache --virtual .s6-download-deps curl xz; \
    base="https://github.com/just-containers/s6-overlay/releases/download/v${S6_OVERLAY_VERSION}"; \
    mkdir -p /tmp/s6; \
    for f in "s6-overlay-noarch.tar.xz" \
             "s6-overlay-${s6_arch}.tar.xz" \
             "s6-overlay-symlinks-noarch.tar.xz" \
             "s6-overlay-symlinks-arch.tar.xz"; do \
      curl -fsSL --retry 3 --retry-delay 2 --connect-timeout 20 -o "/tmp/s6/${f}" "${base}/${f}"; \
      curl -fsSL --retry 3 --retry-delay 2 --connect-timeout 20 -o "/tmp/s6/${f}.sha256" "${base}/${f}.sha256"; \
      want="$(cut -d' ' -f1 "/tmp/s6/${f}.sha256")"; \
      got="$(sha256sum "/tmp/s6/${f}" | cut -d' ' -f1)"; \
      [ -n "${want}" ] && [ "${want}" = "${got}" ] || { \
        echo "ERROR: ${f} 校验失败（期望 ${want}，实际 ${got}）" >&2; exit 1; }; \
      tar -C / -Jxpf "/tmp/s6/${f}"; \
    done; \
    rm -rf /tmp/s6; \
    apk del --no-network .s6-download-deps; \
    test -x /init

# 预置默认账号（rootful 默认 1000:1000；也让 --read-only 无需写 /etc/passwd）
RUN set -eux; \
    if ! awk -F: '$3==1000{f=1} END{exit !f}' /etc/group; then addgroup -g 1000 qbt; fi; \
    if ! awk -F: '$3==1000{f=1} END{exit !f}' /etc/passwd; then \
      adduser -u 1000 -G qbt -h /config -s /sbin/nologin -D -H qbt; \
    fi; \
    mkdir -p \
      /config/qBittorrent/config \
      /config/qBittorrent/data/nova3/engines \
      /config/qBittorrent/data/logs \
      /config/qBittorrent/cache \
      /downloads \
      /usr/local/share/qbittorrent/defaults \
      /usr/local/share/qbittorrent/searchengines; \
    chown -R 1000:1000 /config /downloads; \
    rm -rf /var/cache/apk/*

COPY --from=upstream /out/qbittorrent-nox /usr/local/bin/qbittorrent-nox
COPY rootfs/ /

RUN chmod 0755 /usr/local/bin/*.sh /usr/local/bin/qbittorrent-nox \
 && find /etc/cont-init.d -type f -exec chmod 0755 {} + \
 && find /etc/services.d -type f \( -name run -o -name finish \) -exec chmod 0755 {} + \
 && chmod 0644 /usr/local/share/qbittorrent/defaults/qBittorrent.conf

EXPOSE 8080 6881/tcp 6881/udp
VOLUME ["/config", "/downloads"]
STOPSIGNAL SIGTERM

HEALTHCHECK --interval=30s --timeout=5s --start-period=30s --retries=3 \
  CMD ["/usr/local/bin/healthcheck.sh"]

# entrypoint 只做非 root 预检，随后 exec /init —— s6-overlay 必须成为 PID 1
ENTRYPOINT ["/usr/local/bin/docker-entrypoint.sh"]
CMD ["/init"]
