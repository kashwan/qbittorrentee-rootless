#!/bin/sh
# =============================================================================
#  healthcheck.sh · 端口自适应探活
#
#  候选端口：HEALTHCHECK_PORT → WEBUI_PORT → qBittorrent.conf 里的端口 → 8080。
#  任一端口满足 HTTP 200 / HTTPS / TCP LISTEN 即健康。
#
#  busybox wget 会读取 http_proxy；容器内设了代理时回环探测会被送走，先清掉。
# =============================================================================

set -u

unset http_proxy https_proxy HTTP_PROXY HTTPS_PROXY all_proxy ALL_PROXY

# shellcheck source=qbt-lib.sh
. "${QBT_LIB:-/usr/local/bin/qbt-lib.sh}"

CONFIG_DIR="${CONFIG_DIR:-/config}"

# 兼容旧的 [Preferences] WebUI\Port 与 5.3+ 的 [WebUI] Port
conf_ports() {
	for f in "${CONFIG_DIR}/qBittorrent/config/qBittorrent.conf" \
	         "${CONFIG_DIR}/qBittorrent/qBittorrent.conf"; do
		[ -r "${f}" ] || continue
		awk '
			/^[[:space:]]*\[WebUI\][[:space:]]*$/ { in_webui = 1; next }
			/^[[:space:]]*\[/ { in_webui = 0 }
			in_webui && /^[[:space:]]*Port[[:space:]]*=[[:space:]]*[0-9]/ { print_port($0); next }
			/^[[:space:]]*WebUI\\Port[[:space:]]*=[[:space:]]*[0-9]/ { print_port($0) }
			function print_port(line) {
				sub(/^[^=]*=[[:space:]]*/, "", line)
				sub(/[^0-9].*$/, "", line)
				print line
			}' "${f}"
	done
}

probe_listen() {
	hex="$(printf '%04X' "$1")"
	for f in /proc/net/tcp /proc/net/tcp6; do
		[ -r "${f}" ] || continue
		if awk -v want="${hex}" '
			NR > 1 {
				split($2, a, ":")
				if (a[2] == want && $4 == "0A") { found = 1 }
			}
			END { exit(found ? 0 : 1) }' "${f}" 2>/dev/null; then
			return 0
		fi
	done
	return 1
}

probe() {
	wget -q -T 3 -O /dev/null "http://127.0.0.1:$1/" 2>/dev/null && return 0
	wget -q -T 3 --no-check-certificate -O /dev/null "https://127.0.0.1:$1/" 2>/dev/null && return 0
	probe_listen "$1"
}

seen=""
for port in "${HEALTHCHECK_PORT:-}" "${WEBUI_PORT:-}" $(conf_ports) "${QBT_DEFAULT_WEBUI_PORT}"; do
	case "${port}" in ''|*[!0-9]*) continue ;; esac
	case " ${seen} " in *" ${port} "*) continue ;; esac
	seen="${seen} ${port}"
	probe "${port}" && exit 0
done

echo "unhealthy: 以下端口均无响应（HTTP/HTTPS/TCP）:${seen}" >&2
exit 2
