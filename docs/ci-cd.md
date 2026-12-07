# CI/CD：流水线、标签策略与发版

三件事：**怎么构建**、**什么时候推送**、**版本怎么标**。
你只是使用镜像的话，看第 7 节标签策略和第 8 节 Release 就够；要改仓库或排查流水线，从第 1 节看起。

> 注：文中出现的 `5.2.4.10` 均为历史示例；实际版本以 Dockerfile 的
> `ARG QBITTORRENT_VERSION` 和上游 release 为准（`make versions` 可查看当前值）。

---

## 1. 流水线总览

`.github/workflows/build.yml`

```
schedule  23 */6 * * *        每 6 小时查一次上游
workflow_dispatch             手动触发（可指定版本 / 强制重建 / 指定 s6 版本 / 是否装 python3）
push(main) / tag v*           代码或标签变更

  ┌──────────┐   ┌──────────────────────┐   ┌────────────┐
  │ resolve  │──►│ build（matrix）      │──►│ smoke      │
  │ 查版本   │   │ amd64 / arm64 原生   │   │ 各架构真实 │
  │ 查是否已 │   │ push-by-digest       │   │ 容器 A/B/C │
  │ 存在     │   │ 暂不打标签           │   │ + D/E      │
  └──────────┘   └──────────────────────┘   └────────────┘
                            │
                            ▼
                 ┌────────────────────┐   ┌────────────┐   ┌────────────┐
                 │ merge              │──►│ rootless   │──►│ release    │
                 │ imagetools create  │   │ podman     │   │ GitHub     │
                 │ 合并 manifest list │   │ 再验一遍   │   │ Release    │
                 └────────────────────┘   └────────────┘   └────────────┘
```

在 **linux/amd64** 与 **linux/arm64** 的原生 runner（`ubuntu-latest` /
`ubuntu-24.04-arm`）上分别构建与测试，不使用 QEMU。每个架构约 1 分钟，
两个架构并行执行；最后合并成同一个多架构标签。

---

## 2. resolve：决定「要不要构建」

`scripts/resolve-upstream.sh`（纯 bash，无需 jq 之外的依赖）：

1. 取上游最新非 prerelease、且 tag 形如 `release-x.y.z.w` 的发布；
2. 校验该 release 里同时存在两个架构的静态包
   `qbittorrent-enhanced-nox_x86_64-linux-musl_static.zip` 与
   `qbittorrent-enhanced-nox_aarch64-linux-musl_static.zip`
   —— 缺任一资产直接失败，避免构建出一个下载 404 页的架构镜像；
3. 组装标签，并输出支持平台 `linux/amd64,linux/arm64`；
4. 用 GHCR v2 `HEAD /manifests/<tag>` 检查 `<version>` 标签是否已存在。
   已存在且不是 `push` 事件、也没开 `force_rebuild` → **SKIP**，零构建开销。

> **这一步有两个容易踩的坑，都会让「标签已存在」被判成「不存在」。**
>
> 1. **必须用 `-I`（真正的 HEAD），不能写 `-X HEAD`。**
>    `-X HEAD` 只换方法、不改 curl 的行为：它仍期待一个响应体，而注册表只回
>    响应头，curl 于是以 exit 18（`transfer closed with outstanding read data`）
>    结束。如果兜底写成 `|| echo 000`，状态码会被拼成 `200000`，与 `200` 永不
>    相等。这个缺陷曾让 SKIP 分支长期失效：定时任务每 6 小时重建一次，
>    把同一版本 / 同一提交的标签反复覆盖。
> 2. **`Accept` 必须同时包含 docker 与 OCI 两种清单类型。**
>    注册表按 `Accept` 做内容协商；清单的实际 media type 不在 `Accept` 里时，
>    GHCR 返回的是 **404 而不是 406**。2026-11 GitHub 把 `ubuntu-latest` 切到
>    26.04，该镜像的 docker 默认使用 containerd image store，`docker push`
>    产出的清单从 `docker.distribution.manifest.v2+json` 变成
>    `oci.image.manifest.v1+json`，旧 `Accept` 从此拿不到 200。
>
> 两个问题叠加的临床表现完全相同：**上游没发新版、仓库也没有新 Release，但
> 用户侧 `podman auto-update` 报告镜像有更新**。`tests/resolve-upstream.sh`
> 的用例 6b（OCI 内容协商）与 6c（curl 非零退出码不得拼状态码）分别守住这两条。

`push` 到 `main` 时无条件重建（并额外产出 `edge`）；推 `v*` tag 同样触发重建，
但不产出 `edge`（`edge` 只代表 `main` 的最新构建）。手动触发可用 `force_rebuild` 强推。

> **版本号只有一个来源：上游 release tag。**
> 本仓库自己的 tag（例如 `v0.1.0`）只用来触发 CI，不参与镜像版本计算。
> 把 `v0.1.0` 传给 `upstream_version` 会被直接拒绝 —— `tests/resolve-upstream.sh`
> 有两个用例专门守这条（tag push 不产 `edge`、`v0.1.0` 不得成为版本号）。

---

## 3. build：按架构构建，**只推 digest 不打标签**

`build` job 是 matrix：amd64 跑 `ubuntu-latest`，arm64 跑 `ubuntu-24.04-arm`。
两者都用 `docker/build-push-action` 的
`outputs: type=image,...,push-by-digest=true` 构建并推送**架构镜像**——
registry 里有 blob 和 manifest，但**没有任何标签指向它**。
冒烟前不会拉到它，更不会更新 `latest`。

`S6_OVERLAY_VERSION` 默认从 **Dockerfile 的 ARG** 读（`scripts/dockerfile-arg.sh`），
workflow 里不再抄一份默认值 —— 两处默认值分叉是这类项目最常见的版本漂移来源。
`make check` 里有一条专门检查「build.yml 不得写死 s6 版本」。

上游静态包会用 GitHub Release asset 的 sha256（API 的 `digest` 字段）校验：
`resolve` 输出两个架构的 digest，`build` 传给 Dockerfile 的
`QBITTORRENT_SHA256_AMD64/ARM64`（由 `TARGETARCH` 选择）；上游没提供 digest 时跳过，仍保留 ELF/架构/体积检查。

> 不用 QEMU：每个架构都在同架构的原生 runner 上构建和跑冒烟，arm64 下的
> qBittorrent 不会因为模拟执行而启动超时。构建缓存按架构分 scope，互不覆盖。

---

## 4. smoke：各架构真实容器冒烟

每个 matrix 分支都会先 `docker pull image@<digest>` 并打上本地标签，再跑
`tests/smoke.sh`。`tests/smoke.sh` 用刚构建的本地镜像起 5 个容器：

| 用例 | 内容 | 断言 |
|---|---|---|
| A | 默认启动（rootful/rootless 自适应） | PID 1 是 `s6-svscan`；进程 uid/gid 随场景；配置属主同步；WebUI 200；日志含「场景：…」「运行身份：…」 |
| B | `PUID=1234 PGID=2345 UMASK=027` | 进程 uid/gid = 1234/2345；引擎目录属主 1234:2345；WebUI 200 |
| C | `--user 65534` + 可写 `/run` tmpfs | 能起来；进程 uid = 65534；日志含「已被忽略」（PUID 无法生效时明确告警） |
| D | `WEBUI_PORT=8090` | 配置文件里端口 = 8090；宿主映射端口 200；清空 `WEBUI_PORT` 后 healthcheck 仍能从配置读到端口 |
| E | 未勾选 incomplete 路径 | 首次启动与重启都不在宿主机创建 `incomplete` |

用例 C 是「尽力而为」：该模式本身受限，失败只记 WARN。

---

## 5. merge：冒烟通过后合并 manifest list 并推送全部标签

冒烟通过后，每个架构把自己的 digest 作为 artifact 上传；两个 digest 都到齐，`merge`
job 才用 `docker buildx imagetools create` 把它们合成一个多架构 manifest list，
并一次性给这个 index 打上全部标签：

```
[version] [sha-xxxxxxx] [edge]  ←  版本/提交对应（重建会覆盖 digest）
[major.minor] [major] [latest]  ←  移动标签
```

标签指向的是 **manifest list**，里面含 `linux/amd64` 与 `linux/arm64` 两条清单：
`docker pull` / `podman pull` 会按宿主架构自动选择。

build 阶段显式使用 docker media type（`oci-mediatypes=false`）。Buildx 默认的 OCI
清单会被 Podman 丢弃 `HEALTHCHECK`；换成 docker 格式后，`podman run` 才有镜像内
健康检查（compose / quadlet 另有显式 healthcheck）。

> 这里确实用了 `docker buildx imagetools create`，但它只在**两个架构都冒烟通过之后**
> 才把两个 digest 合成 index 并首次创建标签；不存在「先给坏镜像打标签、事后再改写」。
> 旧做法正是先推标签再冒烟、然后用 imagetools 把 `latest` 挪过去，现已彻底去掉。
> `merge` 记录的 digest 是这个多架构 index 的 digest。

---

## 6. rootless：用 rootless Podman 再验一遍

`tests/rootless.sh` 在普通用户下跑，断言：

- 日志识别为 `场景：rootless`；
- 日志含「属主修正：跳过」—— rootless 下**没有执行任何 chown**；
- 运行身份是容器 root（`uid=0`），即宿主上的当前用户；
- 宿主上配置文件属主 = 当前用户；
- WebUI 可访问。

这里的 `rootless` job 在 CI 的 amd64 runner 上拉取最终的多架构标签（自动选中 amd64 清单）。
环境不满足（无 subuid、podman 不可用）时退出码 `77`，workflow 转成 `::notice::` 跳过。

---

## 7. 标签策略

| 标签 | 可变性 | 何时更新 |
|---|---|---|
| `<上游版本>` | 同一上游版本会随仓库代码重建，digest 可能变化 | 上游发版时创建；`push` 到 main 重建时覆盖 |
| `sha-<commit>` | 跟随 commit，强制重建时也会更新 | 每次构建 |
| `5.2` / `5` | 移动 | 每次冒烟通过后 |
| `latest` | 移动 | 每次冒烟通过后 |
| `edge` | 移动 | 每次 `push` 到 `main`（推 tag 不更新它） |

所有标签都是 **manifest list**，同时包含 `linux/amd64` 与 `linux/arm64` 两条清单；
拉取时由容器运行时按宿主架构自动选择，不需要手动指定 `--platform`。

**镜像版本号与上游 release 严格一致**：上游发 `5.2.4.10`，这里就是 `5.2.4.10`，
不做自己的版本编排。要绝对钉死请记录镜像 digest（`image@sha256:…`）；只写标签无法保证内容永远不变。

**仓库 tag 与镜像 tag 是两件事**。`v0.1.0` 打在 commit 上，作用只是「跑一次 CI」；
镜像里不会出现 `0.1.0`，也不会出现 `v0.1.0`。两套编号各走各的，互不推导。

---

## 8. GitHub Release

镜像标签只在 GHCR 里，Registries 页面的标签列表不适合用来观察「上游什么时候发了新版」。
所以每次上游出现新版本、且构建与全部测试通过后，`release` job 会在仓库里建一个
**与该版本同号的 Release**：

```
Release tag   5.2.4.10        ← 与镜像版本标签同名
Release 标题  5.2.4.10
指向 commit   触发出这次构建的 main 提交
```

Releases 页面因此成为一条按版本排好的时间线，`/releases/latest` 直接指向当前版本。

### 为什么 tag 不带 `v` 前缀

`build.yml` 的 `on.push.tags` 里有 `v*`。若 Release tag 叫 `v5.2.4.10`，
任何一次手动 `git push tag` 都会额外触发一整轮完整构建（GitHub 对 tag push
不评估 `paths` 过滤）。纯版本号不匹配 `v*`，没有这层耦合。

第二道保险：CI 用 `GITHUB_TOKEN` 创建的 tag 本身不会触发新的 workflow run ——
这是 GitHub 的既定行为，但我们不依赖它，前缀隔离是更明确的那道。

### 什么时候创建、什么时候跳过

| 场景 | `build` | Release |
|---|---|---|
| 上游发了新版本（schedule 或手动发现） | 跑 | **创建** |
| `push` 到 `main`（重建同一版本） | 跑 | 已存在 → 更新发布说明 |
| 推 `v*` tag（如 `v0.1.0`） | 跑 | 已存在 → 更新发布说明 |
| 上游无新版本（schedule 空跑） | 跳过 | 不执行 |
| 冒烟或 rootless 失败 | 跑但失败 | **不执行**（`needs` 里带了 rootless） |

`scripts/publish-release.sh` 自身是幂等的：先 `gh release view` 探一次，
不存在就 `gh release create`；存在就 `gh release edit` 更新标题和发布说明。
同一版本重建后，Release 里的 digest / 平台 / 推送标签也会跟着更新，不会留下
旧的单架构信息。

`--latest` 只在**本次版本大于已有最大版本**时才传。手动 `force_rebuild`
一个旧版本不会把 Releases 页面的 Latest 指回旧版 —— 镜像的 `latest` 标签
也是同样的判定顺序。

### Release 里写了什么

| 内容 | 来源 |
|---|---|
| 上游版本链接 | `https://github.com/c0re100/.../releases/tag/release-x.y.z.w` |
| 上游发布时间 | 上游 API 的 `published_at` |
| 镜像 digest | merge job 的 `docker buildx imagetools inspect` 输出（多架构 index 的 digest） |
| 拉取命令 | `docker pull` / `podman pull` 各一行 |
| 本次推送的镜像标签 | resolve 的 `push_tags`，只列短名（`5.2.4.10` / `latest` / `edge` …） |

生成逻辑在 `scripts/publish-release.sh`，说明用 `printf` 逐段拼装 ——
Release 正文里含 ``` 代码块，heredoc 会把反引号当命令替换，引号包裹的 heredoc
又无法展开变量，两者都不合适。

### 手动补发

Release 只跟着构建走，`build=false` 时不会单独执行。要给一个已构建过的版本补发：

```
Actions → build → Run workflow → force_rebuild = true
```

会重建镜像（覆盖同名标签，digest 可能变化）并创建 Release。若只想看说明
不实际创建，本地可以这样验证：

```bash
VERSION=5.2.4.10 DRY_RUN=true REPO=owner/repo bash scripts/publish-release.sh
```

### 删除与重发

Release 页面删除后，tag 会保留（GitHub 默认行为）。下次 `force_rebuild`
时会因「tag 已存在」而省略 `--target`，直接复用现有 tag 创建 Release。
若想把 tag 也一起重置，先在仓库 Tags 页面删除 tag 再走上面补发流程。

`tests/publish-release.sh` 用桩件覆盖了「已存在则更新、不存在则创建」、
`--latest` 判定、`--target` 省略三类分支，离线可跑。

---

## 9. 几个设计取舍

| 决定 | 原因 |
|---|---|
| **双架构、原生 runner** | amd64 用 `ubuntu-latest`、arm64 用 `ubuntu-24.04-arm`，各跑各的构建与冒烟；不用 QEMU，避免模拟执行下 qBittorrent 启动超时。代价是 CI 矩阵翻倍 |
| **零编译** | 上游直接发布 musl 静态二进制；构建失败面从「Qt/libtorrent 编译」缩到「下载 + 解包」 |
| **digest → merge → 标签** | 冒烟前架构镜像只以 digest 存在，没有任何标签；两个架构都通过后才合成 manifest list 并首次创建标签 |
| **`provenance: false` / `sbom: false`** | attestation 会往 index 里塞 `unknown/unknown` 平台 manifest，老版本 Podman（如 Ubuntu 22.04 的 3.4）拉取时报 `no image found in manifest list for architecture` |
| **先冒烟后推送** | 见第 5 节 |
| **`8 小时内` 检查一次而不是实时** | 上游发版不频繁；6 小时足够，也不会刷爆 Actions 额度 |
| **不改写 git 历史** | 历史里没有敏感信息或构建产物；改写只会让所有 clone/fork 失效 |

---

## 10. 手动触发

Actions → `build` → Run workflow：

| 参数 | 说明 |
|---|---|
| `upstream_version` | 指定上游版本（如 `5.2.4.10` 或 `release-5.2.4.10`），留空则自动取最新 |
| `force_rebuild` | 忽略「标签已存在」，强制重建（用于修 CI 脚本后重发同一版本） |
| `s6_overlay_version` | 覆盖 Dockerfile 里的 s6-overlay 版本，留空则用默认值 |
| `with_python` | `1` 装 python3（搜索插件需要），`0` 省几十 MB |

> **从单架构迁移**：如果某个版本标签是旧流水线（仅 amd64）创建的，CI 会因
> 「标签已存在」而 SKIP，不会自动把它变成多架构。首次启用多架构后，对每个要升级的
> 版本跑一次 `force_rebuild = true`，让标签重新指向合并后的 manifest list。

---

## 11. validate.yml 检查了什么

只在 PR 与手动触发时跑（`main` 的构建/测试由 `build.yml` 负责，避免重复）。
CI 直接调用 `make check` / `make lint`，不另抄文件列表，与本地结论一致。

| 检查 | 工具 | 拦什么 |
|---|---|---|
| shell 语法 | `scripts/check.sh`（按 shebang 选 sh -n / bash -n） | 语法、引号不闭合 |
| Dockerfile RUN 块 | `scripts/check.sh` | 每个 `RUN` 抽出来过 `sh -n` |
| 源文件是否纳入版本控制 | `scripts/check.sh` | `.gitignore` 规则写得过宽，把 `qbt-lib.sh` 这种源文件挡在仓库外 |
| 镜像引用 | `scripts/check.sh` | 大写仓库名（`repository name must be lowercase`）、短名配 `AutoUpdate=registry` |
| YAML 语法 | `scripts/check.sh`（python3 + pyyaml） | workflow / compose / 配置文件写坏；本地缺 pyyaml 时跳过 |
| 版本来源一致性 | `scripts/check.sh`（读 `dockerfile-arg.sh`） | 版本格式非法、`build.yml` 又写死 s6 版本、resolve 漏掉某个架构的静态包 |
| shellcheck | `make lint` | POSIX sh / bash 的可移植性与常见错误 |
| Hadolint | `make lint` | Dockerfile 最佳实践 |
| 单元测试 | `tests/identity.sh`、`tests/resolve-upstream.sh`、`tests/publish-release.sh`、`tests/install-quadlet.sh` | 身份映射、版本解析、发布说明、Quadlet 渲染 |
| 双架构构建 + 冒烟 | buildx matrix + `tests/smoke.sh` | amd64 / arm64 各自原生构建并跑同样的冒烟 |

---

## 12. 维护者需要人工确认的两件事

1. **包可见性**：GHCR 新包的默认可见性跟着仓库走。若 `podman pull` 返回 401，
   去 `Packages → qbittorrentee-rootless → Package settings → Change visibility` 改成 `Public`。

   ```bash
   T=$(curl -s "https://ghcr.io/token?scope=repository:kashwan/qbittorrentee-rootless:pull&service=ghcr.io" \
       | python3 -c 'import json,sys;print(json.load(sys.stdin)["token"])')
   curl -s -o /dev/null -w '%{http_code}\n' -H "Authorization: Bearer $T" \
       "https://ghcr.io/v2/kashwan/qbittorrentee-rootless/manifests/latest"     # 期望 200
   ```

2. **schedule 会被停用**：GitHub 对「60 天无提交」的仓库会停止定时工作流，
   期间不会自动跟随上游发版。可在 Actions 里手动 Run workflow 恢复。

---

## 13. 本地复现 CI

```bash
make check     # 静态检查 + 身份/版本/发布/Quadlet 渲染单元测试（无需网络与容器）
make lint      # shellcheck + hadolint（与 validate.yml 完全一致，需要容器运行时；rootless 传 RUNTIME=podman）
make test      # 冒烟 A/B/C/D/E（需要先 make build）
make test-rootless   # rootless 行为验证（普通用户执行）
make versions  # 显示上游 / s6-overlay 版本与支持平台
make buildx    # 多架构构建（跨架构执行前先 make qemu）
```

---

## 14. 版本历史

镜像版本 = 上游 qBittorrent Enhanced Edition 的版本号。

| 镜像版本 | 对应上游 | 变更 |
|---|---|---|
| `5.2.4.10` | release-5.2.4.10 | 首个可用版本：s6-overlay v3、PUID/PGID 三场景、rootless/Quadlet 支持、CI 自动跟随上游 |
| （下一版） | — | 新增 linux/arm64：两个原生 runner 分别构建与冒烟，按 digest 合并为多架构 manifest list；rootless 下完全不 chown；healthcheck 端口自适应；版本来源单一化；文档收敛为 7 份 |

上游发新版本时，本仓库不需要改任何代码 —— CI 会自己发现并发布同名镜像标签。
