#!/usr/bin/env bash
# =============================================================================
#  tests/install-quadlet.sh · install-quadlet.sh 的离线渲染测试
# =============================================================================

set -Eeuo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SCRIPT="${ROOT}/scripts/install-quadlet.sh"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/qbt-quadlet.XXXXXX")"
trap 'rm -rf "${TMP}" 2>/dev/null || true' EXIT

FAIL=0
pass() { printf '  \033[32mPASS\033[0m %s\n' "$*"; }
fail() { printf '  \033[31mFAIL\033[0m %s\n' "$*"; FAIL=1; }
has()  { if grep -qxF "$2" <<<"$1"; then pass "$3"; else fail "$3（缺少: $2）"; fi; }
hasnt(){ if grep -qxF "$2" <<<"$1"; then fail "$3（不应出现: $2）"; else pass "$3"; fi; }

run() { # run <输出文件> <参数…>
	local out="$1"; shift
	local rc=0
	HOME="${TMP}/home" XDG_CONFIG_HOME="${TMP}/xdg" \
		bash "${SCRIPT}" "$@" >"${out}" 2>&1 || rc=$?
	printf '%s' "${rc}"
}

echo "== 长镜像名 + 自定义目录/端口 =="
mkdir -p "${TMP}/home" "${TMP}/xdg"
rc="$(run "${TMP}/o1" --image ghcr.io/owner/qbittorrentee-rootless:latest --dry-run)"
[[ "${rc}" -eq 0 ]] || fail "退出码 ${rc}（$(cat "${TMP}/o1")）"
if [[ "${rc}" -eq 0 ]]; then
	o="$(cat "${TMP}/o1")"
	has "${o}" "Image=ghcr.io/owner/qbittorrentee-rootless:latest" "替换镜像"
	has "${o}" "AutoUpdate=registry" "保留 AutoUpdate"
	has "${o}" "PublishPort=8080:8080" "默认 WebUI 端口"
	has "${o}" "Volume=${TMP}/home/qbt/config:/config:Z" "默认配置目录"
fi

rc="$(CONFIG_DIR=/srv/qbt/config DOWNLOADS_DIR=/srv/qbt/dl WEBUI_PORT=8090 BT_PORT=51413 TZ=UTC \
	run "${TMP}/o2" --image ghcr.io/owner/qbittorrentee-rootless:latest --dry-run)"
if [[ "${rc}" -eq 0 ]]; then
	o="$(cat "${TMP}/o2")"
	has "${o}" "Environment=WEBUI_PORT=8090" "替换 WebUI 端口"
	has "${o}" "Environment=BT_PORT=51413" "替换 BT 端口"
	has "${o}" "Environment=TZ=UTC" "替换时区"
	has "${o}" "PublishPort=8090:8090" "映射 WebUI 端口"
	has "${o}" "PublishPort=51413:51413/udp" "映射 BT UDP"
	has "${o}" "Volume=/srv/qbt/config:/config:Z" "替换配置目录"
	has "${o}" "Volume=/srv/qbt/dl:/downloads:Z" "替换下载目录"
else
	fail "自定义渲染退出码 ${rc}"
fi

echo "== 短名镜像去掉 AutoUpdate =="
rc="$(run "${TMP}/o3" --image qbittorrentee:dev --dry-run)"
if [[ "${rc}" -eq 0 ]]; then
	o="$(cat "${TMP}/o3")"
	has "${o}" "Image=qbittorrentee:dev" "保留短名"
	hasnt "${o}" "AutoUpdate=registry" "去掉 AutoUpdate"
else
	fail "短名渲染退出码 ${rc}"
fi

echo "== 特殊路径与非法输入 =="
rc="$(CONFIG_DIR='/srv/a&b|c' DOWNLOADS_DIR='/srv/d x' run "${TMP}/o6" --image ghcr.io/owner/q:latest --dry-run)"
if [[ "${rc}" -eq 0 ]]; then
	o="$(cat "${TMP}/o6")"
	has "${o}" "Volume=/srv/a&b|c:/config:Z" "路径中的 sed 元字符原样保留"
	has "${o}" "Volume=/srv/d x:/downloads:Z" "路径空格原样保留"
else
	fail "特殊路径渲染退出码 ${rc}"
fi

rc="$(run "${TMP}/o4" --image ghcr.io/Owner/qbittorrentee-rootless:latest --dry-run)"
if [[ "${rc}" -ne 0 ]]; then pass "大写仓库名被拒绝"; else fail "大写仓库名竟然通过"; fi
rc="$(run "${TMP}/o5" --dry-run)"
if [[ "${rc}" -ne 0 ]]; then pass "缺少 --image 被拒绝"; else fail "缺少 --image 竟然通过"; fi
rc="$(WEBUI_PORT=abc run "${TMP}/o7" --image ghcr.io/owner/q:latest --dry-run)"
if [[ "${rc}" -ne 0 ]]; then pass "非数字端口被拒绝"; else fail "非数字端口竟然通过"; fi
rc="$(CONFIG_DIR=$'/srv/x\nExec=evil' run "${TMP}/o8" --image ghcr.io/owner/q:latest --dry-run)"
if [[ "${rc}" -ne 0 ]]; then pass "换行注入被拒绝"; else fail "换行注入竟然通过"; fi

echo
[[ "${FAIL}" -eq 0 ]] || { printf '\033[31m存在失败用例\033[0m\n'; exit 1; }
printf '\033[32minstall-quadlet 渲染测试通过\033[0m\n'
