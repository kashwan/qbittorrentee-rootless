#!/usr/bin/env bash
# =============================================================================
#  check-yaml.sh · 校验仓库内的 YAML 文件
#
#  与 .github/workflows/validate.yml 的「校验 YAML / 单元测试」一步同源。
#  本地没有 python3 或 pyyaml 时打印 SKIP 后成功退出，保证 make check 在
#  最小环境里仍可用；CI 的 ubuntu-latest 两者都有，会真正执行校验。
# =============================================================================

set -u

if ! command -v python3 >/dev/null 2>&1; then
	echo "SKIP: 没有 python3，跳过 YAML 校验"
	exit 0
fi
if ! python3 -c 'import yaml' >/dev/null 2>&1; then
	echo "SKIP: 没有 pyyaml，跳过 YAML 校验"
	exit 0
fi

python3 - <<'PY'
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
        print(f'OK   {path}')
    except Exception as exc:  # noqa: BLE001 - 这里就是要报告任意解析错误
        bad = 1
        print(f'FAIL {path}: {exc}')

sys.exit(bad)
PY
