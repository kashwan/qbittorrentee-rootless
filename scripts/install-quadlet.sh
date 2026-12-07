#!/usr/bin/env bash
# =============================================================================
#  install-quadlet.sh · 一键安装 rootless Quadlet 单元
#
#  ./scripts/install-quadlet.sh --image ghcr.io/you/qbittorrentee-rootless:latest
#  ./scripts/install-quadlet.sh --image ghcr.io/you/qbittorrentee-rootless:latest --dry-run
#
#  目录/端口可通过环境变量覆盖：CONFIG_DIR DOWNLOADS_DIR WEBUI_PORT BT_PORT TZ
# =============================================================================

set -Eeuo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=../rootfs/usr/local/bin/qbt-lib.sh
. "${ROOT}/rootfs/usr/local/bin/qbt-lib.sh"

IMAGE="${IMAGE:-}"
CONFIG_DIR="${CONFIG_DIR:-${HOME}/qbt/config}"
DOWNLOADS_DIR="${DOWNLOADS_DIR:-${HOME}/qbt/downloads}"
UNIT_DIR="${XDG_CONFIG_HOME:-${HOME}/.config}/containers/systemd"
UNIT_NAME="qbittorrentee.container"
WEBUI_PORT="${WEBUI_PORT:-${QBT_DEFAULT_WEBUI_PORT}}"
BT_PORT="${BT_PORT:-${QBT_DEFAULT_BT_PORT}}"
TZ_VALUE="${TZ:-$(cat /etc/timezone 2>/dev/null || echo Asia/Shanghai)}"
DRY_RUN=0

die()  { printf '\033[31m错误:\033[0m %s\n' "$*" >&2; exit 1; }
info() { printf '\033[36m==>\033[0m %s\n' "$*"; }
esc()  { printf '%s' "$1" | sed 's/[&|\\]/\\&/g'; }
no_ctrl() { [[ "$2" != *[[:cntrl:]]* ]] || die "$1 不能包含控制字符"; }
port() { case "$2" in ''|*[!0-9]*) die "$1 必须是数字端口";; esac; \
	{ [ "$2" -ge 1 ] && [ "$2" -le 65535 ]; } || die "$1 超出 1..65535：$2"; }

usage() {
	cat <<'EOF'
用法: ./scripts/install-quadlet.sh --image <镜像> [--dry-run]

  --image <镜像>  registry/repo:tag，必须全小写（短名会去掉 AutoUpdate=registry）
  --dry-run       只打印将写入的单元，不做任何修改
  -h, --help      显示本帮助
EOF
}

while [[ $# -gt 0 ]]; do
	case "$1" in
		--image)   [[ -n "${2:-}" ]] || die "--image 需要参数"; IMAGE="$2"; shift 2 ;;
		--dry-run) DRY_RUN=1; shift ;;
		-h|--help) usage; exit 0 ;;
		*) die "未知参数：$1" ;;
	esac
done

[[ -n "${IMAGE}" ]] || die "请用 --image 指定镜像，例如 ghcr.io/you/qbittorrentee-rootless:latest"
[[ "$(id -u)" -ne 0 ]] || die "请以普通用户运行（rootless），不要用 sudo"

no_ctrl "IMAGE" "${IMAGE}"
no_ctrl "CONFIG_DIR" "${CONFIG_DIR}"
no_ctrl "DOWNLOADS_DIR" "${DOWNLOADS_DIR}"
no_ctrl "TZ" "${TZ_VALUE}"
port "WEBUI_PORT" "${WEBUI_PORT}"
port "BT_PORT" "${BT_PORT}"
[[ "${IMAGE}" != *[[:space:]]* ]] || die "镜像名不能包含空白"
[[ -n "${TZ_VALUE}" ]] || die "TZ 不能为空"
[[ "${TZ_VALUE}" != *[[:space:]]* ]] || die "TZ 不能包含空白"

# 镜像仓库名必须全小写（tag 除外）
ref="${IMAGE%:*}"
case "${ref}" in
	*[A-Z]*) die "镜像名不能含大写字母：${IMAGE}
  OCI 规范要求仓库名为小写，请改成 $(printf '%s' "${ref}" | tr '[:upper:]' '[:lower:]'):${IMAGE##*:}" ;;
esac

TEMPLATE="${ROOT}/quadlet/${UNIT_NAME}"
[[ -r "${TEMPLATE}" ]] || die "找不到模板：${TEMPLATE}"

# podman 的 AutoUpdate=registry 要求全限定引用；短名时去掉这一行
DROP_AUTOUPDATE=0
case "${IMAGE}" in
	*/*) : ;;
	*)   DROP_AUTOUPDATE=1 ;;
esac

rendered="$(
	sed \
		-e "s|^Image=.*|Image=$(esc "${IMAGE}")|" \
		-e "s|^Environment=WEBUI_PORT=.*|Environment=WEBUI_PORT=$(esc "${WEBUI_PORT}")|" \
		-e "s|^Environment=BT_PORT=.*|Environment=BT_PORT=$(esc "${BT_PORT}")|" \
		-e "s|^Environment=TZ=.*|Environment=TZ=$(esc "${TZ_VALUE}")|" \
		-e "s|^PublishPort=8080:8080$|PublishPort=$(esc "${WEBUI_PORT}"):$(esc "${WEBUI_PORT}")|" \
		-e "s|^PublishPort=6881:6881$|PublishPort=$(esc "${BT_PORT}"):$(esc "${BT_PORT}")|" \
		-e "s|^PublishPort=6881:6881/udp$|PublishPort=$(esc "${BT_PORT}"):$(esc "${BT_PORT}")/udp|" \
		-e "s|^Volume=%h/qbt/config:/config:Z|Volume=$(esc "${CONFIG_DIR}"):/config:Z|" \
		-e "s|^Volume=%h/qbt/downloads:/downloads:Z|Volume=$(esc "${DOWNLOADS_DIR}"):/downloads:Z|" \
		"${TEMPLATE}"
)"

if [[ "${DROP_AUTOUPDATE}" -eq 1 ]]; then
	rendered="$(printf '%s\n' "${rendered}" | sed '/^AutoUpdate=registry$/d')"
	info "注意：${IMAGE} 不是全限定镜像名，已去掉 AutoUpdate=registry"
fi

if [[ "${DRY_RUN}" -eq 1 ]]; then
	echo "--- 将要写入 ${UNIT_DIR}/${UNIT_NAME} ---"
	printf '%s\n' "${rendered}"
	exit 0
fi

mkdir -p "${CONFIG_DIR}" "${DOWNLOADS_DIR}" "${UNIT_DIR}"
printf '%s\n' "${rendered}" >"${UNIT_DIR}/${UNIT_NAME}"
info "已写入 ${UNIT_DIR}/${UNIT_NAME}"

systemctl --user daemon-reload
info "已重新加载 systemd 用户单元"

if systemctl --user start qbittorrentee 2>/dev/null; then
	info "已启动 qbittorrentee"
else
	info "启动失败，查看原因：journalctl --user -u qbittorrentee -n 50 --no-pager"
fi

cat <<EOF

后续步骤：
  开机自启     systemctl --user enable qbittorrentee
  未登录也运行  loginctl enable-linger "$USER"
  查看日志     journalctl --user -u qbittorrentee -f
  WebUI        http://127.0.0.1:${WEBUI_PORT}
  首启密码     journalctl --user -u qbittorrentee | grep -i "temporary password"

更新镜像：
  podman auto-update          # 依赖 AutoUpdate=registry
  或 systemctl --user restart qbittorrentee
EOF
