# =============================================================================
#  Makefile · 本地开发常用操作
#
#  版本号不在这里写死：VERSION / S6_VERSION 都从 Dockerfile 的 ARG 默认值读，
#  Dockerfile 是唯一来源（见 scripts/dockerfile-arg.sh）。
# =============================================================================

IMAGE       ?= qbittorrentee:dev
RUNTIME     ?= docker
# podman 默认产出 OCI 镜像，会丢弃 Dockerfile 的 HEALTHCHECK；显式用 docker 格式。
# docker build 本身只产出 docker 格式，不能识别 --format，所以只对 podman 加。
BUILD_FLAGS ?=
ifeq ($(notdir $(RUNTIME)),podman)
BUILD_FLAGS += --format docker
endif
VERSION     ?= $(shell bash scripts/dockerfile-arg.sh Dockerfile QBITTORRENT_VERSION)
S6_VERSION  ?= $(shell bash scripts/dockerfile-arg.sh Dockerfile S6_OVERLAY_VERSION)
# 1 = 装 python3（qBittorrent 搜索插件需要）；0 = 不装，镜像小几十 MB
WITH_PYTHON ?= 1

# 本地默认构建「当前宿主架构」；跨架构请显式指定 PLATFORM / PLATFORMS。
HOST_ARCH  := $(shell uname -m)
PLATFORM   ?= linux/$(if $(filter x86_64,$(HOST_ARCH)),amd64,$(if $(filter aarch64,$(HOST_ARCH)),arm64,$(HOST_ARCH)))
PLATFORMS  ?= linux/amd64,linux/arm64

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
	  'make check         shell / Dockerfile / 镜像引用 / 版本控制的静态检查（无需网络）' \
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
	  --build-arg S6_OVERLAY_VERSION=$(S6_VERSION) \
	  --build-arg WITH_PYTHON=$(WITH_PYTHON) \
	  -t $(IMAGE) .

buildx:
	$(RUNTIME) buildx build \
	  --platform $(PLATFORMS) \
	  --build-arg QBITTORRENT_VERSION=$(VERSION) \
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
	@echo "== bash -n =="
	@for f in scripts/*.sh tests/*.sh; do printf '%-40s' "$$f"; bash -n "$$f" && echo OK; done
	@echo "== sh -n =="
	@for f in rootfs/usr/local/bin/*.sh rootfs/etc/cont-init.d/* rootfs/etc/services.d/*/run \
	          rootfs/etc/services.d/*/finish; do printf '%-40s' "$$f"; sh -n "$$f" && echo OK; done
	@echo "== YAML 语法 =="
	@bash scripts/check-yaml.sh
	@echo "== Dockerfile 的 RUN 块 =="
	@bash scripts/check-dockerfile-runs.sh Dockerfile
	@echo "== 镜像引用（小写 + 全限定）=="
	@bash scripts/check-image-refs.sh
	@echo "== 源文件是否都纳入版本控制 =="
	@bash scripts/check-tracked-files.sh
	@echo "== 版本来源 =="
	@make --no-print-directory versions
	@make --no-print-directory identity
	@echo "== GitHub Release 发布逻辑（桩件，离线）=="
	@bash tests/publish-release.sh

# 与 .github/workflows/validate.yml 的 lint job 逐条对齐：
# 本地跑一遍就和 CI 的结论一致，避免 push 之后才发现 shellcheck/hadolint 报错
# 用 $(RUNTIME)（默认 docker，rootless 环境传 RUNTIME=podman）
lint:
	@echo "== shellcheck（POSIX sh）=="
	@$(RUNTIME) run --rm -v "$$PWD:/mnt" -w /mnt koalaman/shellcheck:stable -s sh -x \
	  rootfs/usr/local/bin/docker-entrypoint.sh \
	  rootfs/usr/local/bin/healthcheck.sh \
	  rootfs/usr/local/bin/qbt-lib.sh \
	  rootfs/etc/cont-init.d/00-identity \
	  rootfs/etc/cont-init.d/10-config \
	  rootfs/etc/cont-init.d/20-downloads \
	  rootfs/etc/services.d/qbittorrent/run \
	  rootfs/etc/services.d/qbittorrent/finish
	@echo "== shellcheck（bash）=="
	@$(RUNTIME) run --rm -v "$$PWD:/mnt" -w /mnt koalaman/shellcheck:stable -s bash -x \
	  scripts/resolve-upstream.sh \
	  scripts/install-quadlet.sh \
	  scripts/check-dockerfile-runs.sh \
	  scripts/check-tracked-files.sh \
	  scripts/check-image-refs.sh \
	  scripts/check-yaml.sh \
	  scripts/dockerfile-arg.sh \
	  scripts/publish-release.sh \
	  tests/smoke.sh \
	  tests/rootless.sh \
	  tests/resolve-upstream.sh \
	  tests/publish-release.sh
	@echo "== hadolint（挂载仓库以读取 .hadolint.yaml）=="
	@$(RUNTIME) run --rm -v "$$PWD:/mnt" -w /mnt hadolint/hadolint:latest hadolint Dockerfile

run:
	$(RUNTIME) compose up -d

shell:
	$(RUNTIME) run --rm -it --entrypoint sh $(IMAGE)

clean:
	-$(RUNTIME) rm -f qbt-smoke-a qbt-smoke-b qbt-smoke-c qbt-smoke-d qbt-smoke-e qbt-rootless-1 qbt-rootless-2 >/dev/null 2>&1
	-rm -rf /tmp/qbt-smoke.* /tmp/qbt-rootless.*
