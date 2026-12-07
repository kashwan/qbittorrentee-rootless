#!/usr/bin/env bash
# =============================================================================
#  check.sh · 无需网络与容器的静态检查
#
#    shell 语法 / YAML / Dockerfile RUN 块 / 镜像引用 / 源文件是否入版本控制
#
#  =============================================================================

set -Eeuo pipefail

if ! git rev-parse --git-dir >/dev/null 2>&1; then
	echo "SKIP: 不在 git 仓库里"
	exit 0
fi

cd "$(git rev-parse --show-toplevel)"

FAIL=0
fail() { printf '\033[31mFAIL\033[0m %s\n' "$*" >&2; FAIL=1; }
ok()   { printf '\033[32mOK\033[0m %s\n' "$*"; }

TMP="$(mktemp -d "${TMPDIR:-/tmp}/qbt-check.XXXXXX")"
trap 'rm -rf "${TMP}" 2>/dev/null || true' EXIT

mapfile -t FILES < <(git ls-files \
	'scripts/*.sh' 'tests/*.sh' \
	'rootfs/usr/local/bin/*.sh' \
	'rootfs/etc/cont-init.d/*' \
	'rootfs/etc/services.d/*/run' \
	'rootfs/etc/services.d/*/finish')

# -----------------------------------------------------------------------------
# 1. shell 语法：按 shebang 选择 sh -n / bash -n
# -----------------------------------------------------------------------------
echo "== shell 语法 =="
for f in "${FILES[@]}"; do
	[ -e "${f}" ] || continue
	first="$(head -n 1 "${f}")"
	if [[ "${first}" == *bash* ]]; then
		out="$(bash -n "${f}" 2>&1)" || { fail "${f}: ${out}"; continue; }
	else
		out="$(sh -n "${f}" 2>&1)" || { fail "${f}: ${out}"; continue; }
	fi
done
if [[ "${FAIL}" -eq 0 ]]; then ok "${#FILES[@]} 个脚本语法正确"; fi

# -----------------------------------------------------------------------------
# 2. YAML 语法（缺 python3/pyyaml 时跳过，保证最小环境可用）
# -----------------------------------------------------------------------------
echo "== YAML 语法 =="
if python3 -c 'import yaml' >/dev/null 2>&1; then
	if ! python3 - <<'PY'
import glob
import sys
import yaml

files = sorted(glob.glob('.github/workflows/*.yml')) + [
    'docker-compose.yml',
    '.hadolint.yaml',
    '.github/dependabot.yml',
]
bad = 0
for path in files:
    try:
        with open(path, encoding='utf-8') as fh:
            yaml.safe_load(fh)
        print(f'  OK   {path}')
    except Exception as exc:
        bad = 1
        print(f'  FAIL {path}: {exc}')
sys.exit(bad)
PY
	then
		fail "YAML 校验失败"
	fi
else
	echo "SKIP: 没有 python3/pyyaml"
fi

# -----------------------------------------------------------------------------
# 3. Dockerfile 的 RUN 块：拼合续行后用 sh -n 检查
# -----------------------------------------------------------------------------
echo "== Dockerfile RUN 块 =="
count=0
bad=0
lineno=0
in_run=0
acc=""
start_line=0

check_block() {
	local out
	if ! out="$(printf '%s\n' "$2" >"${TMP}/run-$1.sh" && sh -n "${TMP}/run-$1.sh" 2>&1)"; then
		fail "RUN @ line $1: ${out}"
		return 1
	fi
}

while IFS= read -r line || [[ -n "${line}" ]]; do
	lineno=$((lineno + 1))
	if [[ "${in_run}" -eq 0 ]]; then
		case "${line}" in
			RUN\ *)
				body="${line#RUN }"
				# 忽略 RUN --mount=/--network= 之类的构建器参数
				while [[ "${body}" == --*=* ]]; do body="${body#* }"; done
				if [[ "${body}" == *\\ ]]; then
					in_run=1
					acc="${body}"
					start_line="${lineno}"
				else
					check_block "${lineno}" "${body}" || bad=$((bad + 1))
					count=$((count + 1))
				fi
				;;
		esac
		continue
	fi
	if [[ "${line}" == *\\ ]]; then
		acc+=$'\n'"${line}"
		continue
	fi
	acc+=$'\n'"${line}"
	check_block "${start_line}" "${acc}" || bad=$((bad + 1))
	count=$((count + 1))
	in_run=0
	acc=""
done <Dockerfile

if [[ "${in_run}" -eq 1 ]]; then
	fail "RUN @ line ${start_line}: 文件结束时仍未闭合"
	bad=$((bad + 1))
fi
if [[ "${bad}" -eq 0 ]]; then ok "${count} 个 RUN 块语法正确"; fi

# -----------------------------------------------------------------------------
# 4. 版本来源：Dockerfile 是唯一来源，格式与必需资产都要对得上
# -----------------------------------------------------------------------------
echo "== 版本来源 =="
ver="$(bash scripts/dockerfile-arg.sh Dockerfile QBITTORRENT_VERSION)" \
	|| fail "读不到 QBITTORRENT_VERSION"
s6="$(bash scripts/dockerfile-arg.sh Dockerfile S6_OVERLAY_VERSION)" \
	|| fail "读不到 S6_OVERLAY_VERSION"
if [[ "${ver}" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
	ok "QBITTORRENT_VERSION=${ver}"
else
	fail "QBITTORRENT_VERSION 格式异常：${ver}"
fi
if [[ "${s6}" =~ ^3\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
	ok "S6_OVERLAY_VERSION=${s6}"
else
	fail "S6_OVERLAY_VERSION 必须是 3.x：${s6}"
fi
if grep -qE 'S6_OVERLAY_VERSION=[0-9]' .github/workflows/build.yml; then
	fail "build.yml 里又写死了 S6_OVERLAY_VERSION，应从 Dockerfile 读取"
fi
for asset in \
	qbittorrent-enhanced-nox_x86_64-linux-musl_static.zip \
	qbittorrent-enhanced-nox_aarch64-linux-musl_static.zip; do
	grep -qF "${asset}" scripts/resolve-upstream.sh \
		|| fail "resolve-upstream.sh 未校验必需资产：${asset}"
done

# -----------------------------------------------------------------------------
# 5. 镜像引用：仓库名小写；AutoUpdate=registry 必须配全限定镜像名
# -----------------------------------------------------------------------------
echo "== 镜像引用 =="
ref_bad=0
while IFS= read -r f; do
	[ -f "${f}" ] || continue
	case "${f}" in tests/*) continue ;; esac

	while IFS= read -r hit; do
		[[ -n "${hit}" ]] || continue
		fail "大写镜像名 ${hit}（OCI 要求仓库名小写）"
		ref_bad=$((ref_bad + 1))
	done < <(grep -InHEo 'ghcr\.io/[A-Za-z0-9._/-]*[A-Z][A-Za-z0-9._/-]*' "${f}" 2>/dev/null || true)

	if grep -qE '^[[:space:]]*AutoUpdate=registry' "${f}" 2>/dev/null; then
		img="$(sed -n 's/^[[:space:]]*Image=//p' "${f}" | head -1)"
		if [[ -n "${img}" && "${img}" != */* ]]; then
			fail "短名配 AutoUpdate=registry：${f} Image=${img}"
			ref_bad=$((ref_bad + 1))
		fi
	fi
done < <(git ls-files)
if [[ "${ref_bad}" -eq 0 ]]; then ok "镜像引用合法"; fi

# -----------------------------------------------------------------------------
# 6. 源文件是否都纳入版本控制（.gitignore 写得太宽会漏掉构建所需文件）
# -----------------------------------------------------------------------------
echo "== 版本控制 =="
TARGETS=(Dockerfile .dockerignore .gitignore .gitattributes
	.shellcheckrc .hadolint.yaml .env.example
	rootfs scripts tests .github docs quadlet
	docker-compose.yml Makefile README.md LICENSE)
EXIST=()
for t in "${TARGETS[@]}"; do
	[[ -e "${t}" ]] && EXIST+=("${t}")
done

untracked="$(git ls-files --others --exclude-standard -- "${EXIST[@]}")"
ignored="$(git ls-files --others --ignored --exclude-standard -- "${EXIST[@]}")"
if [[ -n "${untracked}" ]]; then
	fail "存在未跟踪的文件：
${untracked}"
fi
if [[ -n "${ignored}" ]]; then
	fail "以下文件被 .gitignore 忽略：
${ignored}
  用 git check-ignore -v <文件> 查规则"
fi
if [[ -z "${untracked}${ignored}" ]]; then ok "源文件均已纳入版本控制"; fi

echo
if [[ "${FAIL}" -ne 0 ]]; then
	printf '\033[31m静态检查失败\033[0m\n' >&2
	exit 1
fi
printf '\033[32m静态检查通过\033[0m\n'
