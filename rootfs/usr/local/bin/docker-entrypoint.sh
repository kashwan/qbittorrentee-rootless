#!/bin/sh
# =============================================================================
#  docker-entrypoint.sh · 预检 /run 后 exec /init，让 s6-overlay 成为 PID 1
#  非 /init 的自定义命令直接执行（如 --entrypoint sh，或 qbittorrent-nox --version）
# =============================================================================

set -eu

if [ "$#" -gt 0 ] && [ "$1" != "/init" ] && [ "$1" != "init" ]; then
	exec "$@"
fi

# s6 的 stage1 要在 /run/s6 建目录和 fifo；不可写时给出可复制的修法
probe_run() {
	mkdir -p /run/s6 2>/dev/null || return 1
	( : >/run/s6/.qbt-probe ) 2>/dev/null || return 1
	rm -f /run/s6/.qbt-probe 2>/dev/null || true
}

if ! probe_run; then
	uid="$(id -u)"
	if [ "${uid}" -ne 0 ]; then
		cat >&2 <<EOF
[致命] 非 root（uid=${uid}）启动时 /run 不可写，s6-overlay 无法初始化。

  A. 让容器以 root 启动（推荐；rootless 下容器 root 就是宿主上的你）：
       podman run -e PUID=0 -e PGID=0 -v /srv/qbt/config:/config:Z ... <镜像>

  B. 坚持 --user / keep-id / runAsNonRoot，必须给 /run 挂可写 tmpfs：
       podman run --user ${uid}:$(id -g) --tmpfs /run:rw,exec,mode=0777 \\
         -e S6_YES_I_WANT_A_WORLD_WRITABLE_RUN_BECAUSE_KUBERNETES=1 ... <镜像>
     Kubernetes 的 runAsNonRoot 同理（该开关是 s6 为 K8s 提供的官方逃生口）。
EOF
	else
		cat >&2 <<EOF
[致命] /run 不可写，s6-overlay 无法初始化（当前 uid=0）。

  只读根文件系统需要给 /run 挂 tmpfs：
      podman run --read-only --tmpfs /run:rw,exec,mode=0755 -e S6_READ_ONLY_ROOT=1 ... <镜像>
EOF
	fi
	exit 1
fi

exec /init
