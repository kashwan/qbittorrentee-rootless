#!/bin/sh
# shellcheck disable=SC2034  # 默认值供 source 本文件的脚本使用
# =============================================================================
#  qbt-lib.sh · 身份映射、账号与属主的公共函数
#
#  被 cont-init.d / services.d / tests / install-quadlet.sh 共用，因此：
#    * 只用 POSIX sh，不依赖 bash
#    * 不设置 set -e / set -u，避免影响调用方
#    * QBT_UID_MAP 可注入假 map 文件，便于单元测试
# =============================================================================

: "${QBT_LOG_TAG:=init}"
QBT_DEFAULT_WEBUI_PORT=8080
QBT_DEFAULT_BT_PORT=6881

qbt_log() { printf '\033[36m[%s]\033[0m %s\n' "${QBT_LOG_TAG}" "$*"; }
qbt_warn() { printf '\033[33m[%s] 警告:\033[0m %s\n' "${QBT_LOG_TAG}" "$*" >&2; }
qbt_die() { printf '\033[31m[%s] 错误:\033[0m %s\n' "${QBT_LOG_TAG}" "$*" >&2; exit 1; }

qbt_uid_map() { printf '%s\n' "${QBT_UID_MAP:-/proc/self/uid_map}"; }

# 是否运行在 user namespace 里。
#   rootful:  第一行是完整 identity 映射（0 0 4294967295）→ 返回 1
#   rootless: 0 → 宿主非 0（如 "0 1000 1"）→ 返回 0
in_userns() {
	__in=""; __out=""; __len=""
	read -r __in __out __len __rest <<EOF
$(awk 'NR==1 && NF>=3 {print $1, $2, $3}' "$(qbt_uid_map)" 2>/dev/null)
EOF
	[ -n "${__len}" ] || return 1
	[ "${__in}" -eq 0 ] && [ "${__out}" -eq 0 ] && [ "${__len}" -ge 65536 ] && return 1
	return 0
}

# map_forward <mapfile> <容器内ID> → 宿主ID；未映射返回 1
map_forward() {
	awk -v t="$2" '
		NF >= 3 && $1 ~ /^[0-9]+$/ && $2 ~ /^[0-9]+$/ && $3 ~ /^[0-9]+$/ {
			if (t >= $1 && t < $1 + $3) { print $2 + (t - $1); found = 1; exit }
		}
		END { exit(found ? 0 : 1) }' "$1"
}

# 校验 022 / 0022 这类八进制写法
qbt_normalize_umask() {
	__v="${1:-}"
	[ -n "${__v}" ] || return 1
	case "${__v}" in *[!0-7]*) return 1 ;; esac
	[ "${#__v}" -le 4 ] || return 1
	printf '%s\n' "${__v}"
}

# 确保存在指定 gid 的组，返回组名（优先复用已有同名 gid）
qbt_ensure_group() {
	__gid="$1"
	__name="$(awk -F: -v g="${__gid}" '$3 == g { print $1; exit }' /etc/group)"
	if [ -z "${__name}" ]; then
		__name="qbt-g${__gid}"
		addgroup -g "${__gid}" "${__name}" >/dev/null 2>&1 || return 1
	fi
	printf '%s\n' "${__name}"
}

# 确保存在指定 uid 的账号，返回账号名
#   复用同 uid 的账号（只校正主组，不递归 chown）；否则新建 qbt / qbt-u<uid>
qbt_ensure_user() {
	__uid="$1"; __gid="$2"; __grp="$3"; __home="$4"
	__name="$(awk -F: -v u="${__uid}" '$3 == u { print $1; exit }' /etc/passwd)"
	if [ -n "${__name}" ]; then
		__cur="$(awk -F: -v n="${__name}" '$1 == n { print $4; exit }' /etc/passwd)"
		if [ "${__cur}" != "${__gid}" ]; then
			usermod -g "${__grp}" "${__name}" >/dev/null 2>&1 || return 1
		fi
	else
		__name="qbt"
		if awk -F: -v n="${__name}" '$1 == n { f = 1 } END { exit !f }' /etc/passwd; then
			__name="qbt-u${__uid}"
		fi
		adduser -u "${__uid}" -G "${__grp}" -h "${__home}" -s /sbin/nologin -D -H "${__name}" \
			>/dev/null 2>&1 || return 1
	fi
	printf '%s\n' "${__name}"
}

# chown_tree <路径> <uid:gid> <用户名> <组名>
#   单次 find：没有不一致条目时不会执行 chown，也不需要额外的预扫描。
qbt_chown_tree() {
	[ -e "$1" ] || return 0
	find "$1" \( ! -user "$3" -o ! -group "$4" \) -exec chown -h "$2" {} + 2>/dev/null || {
		qbt_warn "无法修正 $1 的属主（只读挂载、NFS root_squash 或 SELinux？）"
		return 1
	}
}
