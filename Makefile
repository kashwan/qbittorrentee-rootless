# =============================================================================
#  Makefile · 本地开发常用操作
#  版本号不在这里写死：VERSION / S6_VERSION 都从 Dockerfile 的 ARG 读取。
# =============================================================================

IMAGE       ?= qbittorrentee:dev
RUNTIME     ?= docker

# podman 默认产出 OCI 镜像会丢弃 HEALTHCHECK；显式用 docker 格式。
# docker build 本身只产出 docker 格式，不能识别 --format。
BUILD_FLAGS ?=
ifeq ($(notdir $(RUNTIME)),podman)
BUILD_FLAGS += --format docker
endif

VERSION    ?= $(shell bash scripts/dockerfile-arg.sh Dockerfile QBITTORRENT_VERSION)
S6_VERSION ?= $(shell bash scripts/dockerfile-arg.sh Dockerfile S6_OVERLAY_VERSION)
WITH_PYTHON ?= 1
QBITTORRENT_SHA256_AMD64 ?=
QBITTORRENT_SHA256_ARM64 ?=

HOST_ARCH  := $(shell uname -m)
PLATFORM   ?= linux/$(if $(filter x86_64,$(HOST_ARCH)),amd64,$(if $(filter aarch64,$(HOST_ARCH)),arm64,$(HOST_ARCH)))
PLATFORMS  ?= linux/amd64,linux/arm64

SH_FILES := $(shell git ls-files 'scripts/*.sh' 'tests/*.sh' \
  'rootfs/usr/local/bin/*.sh' 'rootfs/etc/cont-init.d/*' \
  'rootfs/etc/services.d/*/run' 'rootfs/etc/services.d/*/finish')

.PHONY: help versions build buildx qemu test test-rootless identity check lint run shell clean

help:
	@printf '%s\n' \
	  'make versions      显示上游 / s6-overlay 版本与支持的平台' \
	  'make build         构建当前宿主架构镜像（$(IMAGE)，平台 $(PLATFORM)）' \
	  'make buildx        用 buildx 构建 $(PLATFORMS)（与 CI 一致，不推送）' \
	  'make qemu          注册 QEMU binfmt（本地跨架构 buildx 用）' \
	  'make test          冒烟测试（A/B/C/D/E 五组用例）' \
	  'make test-rootless rootless podman 行为验证' \
	  'make identity      身份解析单元测试（无需容器）' \
	  'make check         源码/配置检查 + 全部离线单元测试（无需网络与容器）' \
	  'make lint          shellcheck + hadolint（与 CI 完全一致，需要容器运行时）' \
	  'make run           用 docker-compose 起一个实例' \
	  'make shell         进容器交互式 shell' \
	  'make clean         清理临时文件与测试容器' \
	  '可选构建参数：WITH_PYTHON=0 不装 python3（不用搜索插件时省空间）'

versions:
	@printf '上游 qBittorrent-EE : %s\n' "$(VERSION)"
	@printf 's6-overlay          : %s\n' "$(S6_VERSION)"
	@printf '支持平台            : %s\n' "$(PLATFORMS)"

build:
	$(RUNTIME) build \
	  $(BUILD_FLAGS) \
	  --platform $(PLATFORM) \
	  --build-arg QBITTORRENT_VERSION=$(VERSION) \
	  --build-arg QBITTORRENT_SHA256_AMD64=$(QBITTORRENT_SHA256_AMD64) \
	  --build-arg QBITTORRENT_SHA256_ARM64=$(QBITTORRENT_SHA256_ARM64) \
	  --build-arg S6_OVERLAY_VERSION=$(S6_VERSION) \
	  --build-arg WITH_PYTHON=$(WITH_PYTHON) \
	  -t $(IMAGE) .

# buildx 只用于 Docker 多架构构建；Podman 请用 make build（--format docker 才保留 HEALTHCHECK）
buildx:
	$(RUNTIME) buildx build \
	  --provenance=false --sbom=false \
	  --platform $(PLATFORMS) \
	  --build-arg QBITTORRENT_VERSION=$(VERSION) \
	  --build-arg QBITTORRENT_SHA256_AMD64=$(QBITTORRENT_SHA256_AMD64) \
	  --build-arg QBITTORRENT_SHA256_ARM64=$(QBITTORRENT_SHA256_ARM64) \
	  --build-arg S6_OVERLAY_VERSION=$(S6_VERSION) \
	  --build-arg WITH_PYTHON=$(WITH_PYTHON) \
	  -t $(IMAGE) .

qemu:
	$(RUNTIME) run --privileged --rm tonistiigi/binfmt --install arm64

test:
	IMAGE=$(IMAGE) RUNTIME=$(RUNTIME) bash tests/smoke.sh

test-rootless:
	IMAGE=$(IMAGE) bash tests/rootless.sh

identity:
	sh tests/identity.sh
	bash tests/resolve-upstream.sh

check:
	@bash scripts/check.sh
	@$(MAKE) --no-print-directory identity
	@bash tests/publish-release.sh
	@bash tests/install-quadlet.sh
	@printf '\033[32m全部检查通过\033[0m\n'

# shellcheck 按 shebang 自动判断 sh/bash；文件列表由 git 提供，避免与 CI 各抄一份。
lint:
	@test -n "$(SH_FILES)" || { echo "找不到 shell 脚本（需要在 git 仓库中运行）"; exit 1; }
	@echo "== shellcheck =="
	@$(RUNTIME) run --rm -v "$$PWD:/mnt" -w /mnt koalaman/shellcheck:stable -x $(SH_FILES)
	@echo "== hadolint =="
	@$(RUNTIME) run --rm -v "$$PWD:/mnt" -w /mnt hadolint/hadolint:latest hadolint Dockerfile

run:
	$(RUNTIME) compose up -d

shell:
	$(RUNTIME) run --rm -it --entrypoint sh $(IMAGE)

clean:
	-$(RUNTIME) rm -f qbt-smoke-a qbt-smoke-b qbt-smoke-c qbt-smoke-d qbt-smoke-e qbt-rootless-1 qbt-rootless-2 >/dev/null 2>&1
	-rm -rf /tmp/qbt-smoke.* /tmp/qbt-rootless.*
