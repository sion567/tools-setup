# AGENTS.md

本仓库是「Linux 装机助手」：Rust/egui GUI（`setup-gui/`）+ Bash 装机/运维脚本（`scripts/`）。
脚本会以 root 在真实机器上改网络、装包、配 containerd、初始化/重装 K8s、管理 KVM 虚拟机。
以下规则来自实际踩坑，改动前先读。

## 目录与职责

- `scripts/`：扁平存放 15 个脚本 + `README.md`（无 GUI 时的离线安装手册，含镜像备份/私服详解）+ `images.txt.example`
  （`images.txt` 由 `gen-images.sh` / GUI 现场生成，不入库）；目录内只有 `__tests__/` 一个子目录。
- `scripts/setup-deb.sh` / `scripts/setup-rhel.sh` / `scripts/kvm-setup.sh`：**生成物，勿手改**。
  源片段在 `tools/script-src/`（`common.sh` + 家族片段 + 模板），改完跑 `bash tools/gen-setup.sh`，
  再重建 GUI 才算交付；`scripts/__tests__/gen-parity.bash` 逐字节比对生成物与重新生成结果，手改产物当场红。
- `scripts/k8s-ops.sh`、`scripts/setup-ip.sh`、`scripts/setup-time.sh`、
  `scripts/setup-proxy.sh`、`scripts/setup-registry*.sh`：独立运维脚本。
- `setup-gui/`：GUI 源码。**脚本内嵌到 exe 里分发**，只改 `scripts/` 不重建 GUI，远端机器拿不到新脚本。
- `scripts/__tests__/`：无系统依赖的桩测试（`lib.sh` + `run.sh`），13 套（10 套旧 harness + 3 套 Bats 试点
  `setup-time.bats`/`k8s-ops.bats`/`net-guard.bats`），共 204 个用例 / 1027 条断言（旧 harness 12 套基线
  863 条断言 + `gen-parity` 164 条；Bats 3 套 60 条）。旧 harness 的 `finish()` 按用例输出 TAP 风格
  `ok N - t_xxx` / `not ok N - t_xxx`，用例失败/零断言都会判红。
  Bats 套件用 `bats-helper.sh` 复用 `lib.sh` 的桩/桩目录/`command -v` 假查询表与 `run_fn`，断言改为
  返回非零（`@test` 失败即判红）；每个 `@test` 独立进程 + 独立 `TMP_DIR`，`teardown()` 清理。
  `run.sh` 按后缀分派：`*.bash` 用 `bash`，`*.bats` 用 `bats --formatter tap`；`.bats` 需要 WSL/Linux
  里的 bats（当前基线 1.11.1），Git Bash 未装 bats 时只能跑 `*.bash`。
  lib.sh 装了**全局 no-op sleep 桩**（verify_containerd_cri 失败重试 ×10、restart_services 等
  在测试里没有等待价值；个别用例要真 sleep 时在套件内覆盖，注意 `exec sleep` 必须写绝对
  路径——桩目录在 PATH 首位，裸 `sleep` 会递归回桩自己）。run.sh 无参数时**并行**跑全部
  套件、按文件名顺序汇总，带过滤参数时串行执行。**全量回归基线以 WSL（Ubuntu/Debian）结果为准**
  （全量约 6 秒），Git Bash 只做 `*.bash` 单套件快速反馈；
  ShellCheck 基线与 Bats 迁移节奏见 `docs/测试基线升级与Bats迁移计划.md`。
  其中 `net-guard.bats` 保证 `setup-ip.sh` 与 `kvm-setup.sh` 的 11 个『确认/回滚』兜底原语逐字一致，
  改了一边忘另一边当场红（与 deb/rhel 两份装机脚本无关）。
- `docs/脚本升级日程与版本兼容台账.md`：上游版本兼容面、踩坑记录、升级清单。
  升级/踩新坑后回填；功能规划看 `docs/ROADMAP.md`。

## 通用约定

- 运行时输出用英文（避免远端终端乱码）；代码注释用中文；文档用中文。
- 脚本用 `set -Eeuo pipefail`。注意管道 SIGPIPE：长输出后接 `awk ... exit` 或 `| head -n1`
  会触发 141 中止脚本。用 `grep -m1`，或让 `awk` 读完全部输入在 `END` 输出。
- 长耗时命令（apt/dnf/大下载）不要静默 `>/dev/null 2>&1`：GUI 有 180s 无输出看门狗，
  用 `run_with_heartbeat` / `apt_install` 并打进度/心跳。
- 新逻辑要加 `t_<name>` 桩测试到对应 `scripts/__tests__/*.bash`（新套件优先用 `.bats` +
  `bats-helper.sh` 的 `@test`，旧套件按 on-touch 迁移），测试数据放 `$TMP_DIR`，
  外部命令用 `stub` 替换，不要碰真实系统或联网。
- 改完脚本至少跑：`bash -n scripts/<file>.sh` + `bash scripts/__tests__/run.sh <关键字>`；
  ShellCheck 门禁跑 `bash tools/shellcheck.sh`（`--full` 看全部基线报告，需在 WSL/Linux，本机 Git Bash 未装）；
  WSL 全量回归（基准口径，约 6 秒）：
  `wsl -d Debian -- bash -lc 'cd /mnt/e/workspace/tools-setup && bash scripts/__tests__/run.sh'`
  （发行版/路径按本机调整；Git Bash 全量约 3 分钟，仅作单套件快速反馈）。
  涉及 GUI 逻辑再跑 Rust 测试（改脚本时记得脚本是内嵌的，要重建 GUI 才算交付）。
- 脚本末尾保留 `if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then main "$@"; fi` 守卫（测试会 `load_script`）。
- 改脚本前先按下面「修改脚本的标准流程」判断改 `tools/script-src/` 还是直接改 `scripts/`。
- 不要修改/提交仓库根的 `*-log.txt` 等用户现场日志。

## 修改脚本的标准流程

| 要改的东西 | 改哪里 | 之后必跑 |
|---|---|---|
| `setup-deb.sh` / `setup-rhel.sh` / `kvm-setup.sh`（**生成物，勿手改**） | `tools/script-src/` 对应片段或 `template-*.tpl` | `gen-setup.sh` → `gen-parity` → 对应套件 → 重建 GUI |
| 其余 12 个独立 `.sh` | 直接改 `scripts/xxx.sh` | `bash -n` → 对应套件 → 重建 GUI |
| 生成器 / 测试 / `scripts/README.md` | 直接改对应文件 | `gen-parity`（或对应套件） |

生成物流程展开（`gen-setup.sh [deb rhel kvm] [--out DIR]`，不带目标时生成全部已启用目标；Windows 可直接双击 `tools/gen-setup.bat`，或让 `cargo build` 经 `setup-gui/build.rs` 自动生成）：

```bash
grep -rn '函数名' tools/script-src/   # 定位片段：deb/rhel 公共在 common.sh、家族在 deb.sh/rhel.sh；kvm 按职责分 5 段
bash tools/gen-setup.sh               # 重新生成产物；手改产物会被 gen-parity 判红，且 cargo build 会覆盖
bash scripts/__tests__/run.sh gen-parity
bash scripts/__tests__/run.sh <关键字>
cd setup-gui && cargo test && cargo build --release   # 脚本内嵌进 exe，不重建 GUI 远端拿不到新脚本
```

- `setup-gui/build.rs` 在每次编译前自动调用 `tools/gen-setup.sh`（可用 `SKIP_GEN_SETUP=1` 跳过，找不到 bash 时设 `GIT_BASH` 指向 `bash.exe`）；产物内容无变化时生成器不覆盖文件，避免无谓 mtime 变化。
- 新增顶层变量要同步更新 `scripts/__tests__/gen-parity.bash` 的固定名单与静态检查；改 `VERSION` 要同步 `setup-gui/src/scripts.rs:374` 的版本断言。
- `tools/gen-setup.sh` 自身的改动同样要跑 `gen-parity`（套件内含只操作临时副本的破坏性负向用例）。
- 离线直接拷 `scripts/` 目录不需要 `tools/`，但脚本都得保持 LF（根 `.gitattributes` 强制，生成器也会去 `\r` 并补末尾换行；唯一例外是 `*.bat` 用 CRLF 供 cmd.exe 解析）。

## GUI 远端执行语义（踩过两次的坑）

- `wrap_final` 生成的是 `sudo {inner}` **直跑单命令**（没有 bash -c）：inner 里带分号会把命令拆成
  两截——第一段以 root 跑，后续段落裸跑为登录用户（曾导致 join 的 `export` 被当成命令报
  `sudo: export: command not found`，kubeadm 裸跑非 root 失败）。多段命令要么
  `bash -c` + `shell_quote` 整体提权（`run_ops_cmd`），要么用 `env VAR=... cmd` 单命令前缀（join）。
- Fedora sudoers 默认 `always_set_home`：sudo 下 `$HOME` 强制 = /root（`-E` 也拦不住）。
  远端命令引用登录用户家目录不要用 `$HOME` 展开；在 sudo 环境里用
  `H=$(eval echo ~"$SUDO_USER")` 解析（`run_k8sops_smoke` 模式）。GUI 侧也不要用
  `home_cache` 预计算远端路径——它是内存缓存，重启即空（冒烟按钮曾因此 exit 127）。
- GUI 命令台/运维命令统一前置 `OPS_NO_PROXY` 豁免（同脚本侧 `export_kube_noproxy`）：
  SSH 会话的 no_proxy 是连接建立时的旧值，改了 /etc/environment 也不会刷新到已存会话，
  长连接跑新配置的命令必须自带豁免。
- GUI 远端执行是 `sudo -E`（保留会话环境，见 setup-gui/src/steps/schema.rs 的 wrap_final）——
  长连接会话的环境变量是**连接建立那一刻的快照**，「代理接入 apply」之后不会刷新，旧值会
  原样带进脚本。因此脚本里所有出网命令一律**从 /etc/environment 现读代理**，不依赖会话
  变量：`use_apt_proxy`（deb，读 95proxy）/ `use_env_proxy`（rhel）/ `prepull_pause_image`
  （ctr 预拉；ctr 是客户端出网，不吃 daemon 的 drop-in）/ kvm 镜像下载路线探测
  （`proxy_route_wget`）/ `sync-images.sh` 补拉（skopeo 同为客户端出网）。新写出网命令照此
  办理；`ENV_PROXY_FILE`（deb/rhel/common）与 `KVM_ENV_PROXY_FILE`（kvm）可覆盖路径。

## K8s / containerd / CNI 高频坑（这个项目已经踩过）

### 1. 镜像地址改写：先查真名，处理前缀包含，覆盖所有镜像

- 同一份清单可能引用多个镜像（initContainers + containers）。**每个镜像都要核对/改写/验证**，
  不能只 grep 成功一个就算完。
- 一个镜像名是另一个的字符串前缀时，宽泛替换会截断错误。典型：
  `ghcr.io/flannel-io/flannel` 是 `ghcr.io/flannel-io/flannel-cni-plugin` 的前缀。
  多条 `sed` 时把更具体的（`-cni-plugin`）放前面。
- 不要臆造国内镜像仓库名。`docker.io/flannelcn/flannel*` 在 Docker Hub 根本不存在，
  导致 Pod `Init:ImagePullBackOff`。镜像重写后要用可核对的官方仓库/tag（如
  `docker.io/flannel/flannel`、`docker.io/flannel/flannel-cni-plugin`），必要时查 Hub API。
- flannel 清单来自 `master`（会变）：注意多源回退、CIDR 改写、镜像域名两代
  (`rancher/mirrored-*`、`ghcr.io/flannel-io/*`)，失配要 `[warn]`。
- 新版 flannel 清单移除了 install-cni 头容器：`/opt/cni/bin` 要单独装（`cni_binaries`：
  rhel 装 containernetworking-plugins 后复制 `/usr/libexec/cni/*`，deb 装 kubernetes-cni
  直落 /opt/cni/bin）。缺失会让所有非 hostNetwork Pod 卡 `ContainerCreating`
  （loopback plugin not found），而 hostNetwork 的控制面/flannel/kube-proxy 看似正常——
  "半好半坏"就是这个。

### 2. containerd 版本 / 配置分支（1.7+ 与 2.x 并存）

- 发行版 apt 仓库里的 `containerd` 版本冻结（Ubuntu 22.04 约 1.5，缺 CRI v1）；
  阿里源只是镜像官方归档，不会变新。install 前必须校验版本 ≥1.7，过旧则移除 `containerd`/`runc`
  改从 docker-ce 源装 `containerd.io`（只装 runtime，不装 Docker；用户只用 `ctr`/`crictl`）。
- 配置字段随大版本不同：
  - 1.x（config v2）：`sandbox_image`，插件路径 `io.containerd.grpc.v1.cri`
  - 2.x（config v3）：`pinned_images.sandbox`，`io.containerd.cri.v1.images` / `.runtime`
- 2.x 默认模板在 `io.containerd.cri.v1.images.registry` 带 `config_path`；
  若再追加 `registry.mirrors` 会校验失败（`mirrors cannot be set when config_path is provided`），
  `images` 插件 error → `io.containerd.grpc.v1.cri` 也 error → CRI 报
  `unknown service runtime.v1.RuntimeService`，而 `runtime` 插件却显示 ok。
  0.1 版起统一启用 `config_path = /etc/containerd/certs.d`：`migrate_containerd_mirrors()`
  先把旧式 `registry.mirrors` 迁移到 `certs.d/<host>/hosts.toml`（已有不覆盖），
  `enable_containerd_certs_d()` 再移除旧 mirror 段并在现有 registry 段内写入 `config_path`
  （`containerd-config` 动作调用，见 `tools/script-src/common.sh`）。不要再清空 `config_path` 写旧式 mirrors。
- 自签 HTTPS 私服在 containerd `hosts.toml` 里的字段是 `skip_verify = true`（下划线，不是 `skip-verify`）。
- **不要用 `ctr plugins ls | grep -i cri | grep -qw ok` 判 CRI 可用**：
  `images` 插件的 ok 不代表 runtime 服务已注册。优先 `crictl --runtime-endpoint ... info` 实测；
  退回 `ctr plugins ls` 时只认 `io.containerd.cri.v1 runtime ok` 或 `io.containerd.grpc.v1 cri ok`。
- pause 镜像版本必须与 kubeadm 要求一致（`kubeadm config images list` 输出），
  并预拉 + 打上配置/ kubeadm 会用到的名字；本地命中后静态 Pod 不碰 `registry.k8s.io`。
  `registry.k8s.io` 在国内不可达时会导致控制面静态 Pod 起不来。

### 3. 报错 → 常见根因速查

| 现象 | 优先怀疑 |
|---|---|
| `containerd not found` / 自动补装跑旧版 | 发行版仓库版本旧；需 `containerd.io` |
| `unknown service runtime.v1.RuntimeService` | containerd <1.6 / 插件禁用 / 2.x `config_path`+`mirrors` 冲突 / `disabled_plugins` |
| `kubeadm init` 到 `wait-control-plane` 或 `create ClusterRoleBinding: context deadline exceeded` | 控制面静态 Pod 起不来：pause 版本不对/拉不到、apiserver/etcd 异常；先看 `crictl pods`/`crictl ps -a` 与容器日志 |
| Pod `Init:ImagePullBackOff` / `ImagePullBackOff` | 镜像仓库/路径写错（优先查）、tag 不存在、节点无法访问 registry/代理缺失 |
| 节点 `NotReady`、CoreDNS/smoke Pod `Pending` | CNI DaemonSet 没跑起来（回到上一行），或 CNI 二进制缺失 |
| Pod 卡 `ContainerCreating` 长时间不消失 | pause/镜像拉取挂起（经代理到不可达仓库），或 `/opt/cni/bin` 缺插件（见上一节） |

### 4. 代理与镜像拉取

- CRI 拉镜像不读 apt 代理：需要给 containerd 注入 systemd drop-in
  （`EnvironmentFile=/etc/environment`）；`ctr` 是独立进程，脚本里拉取前要 export 代理。
  drop-in 只是**引用** `/etc/environment`，daemon 重启时才读它——`proxy apply` 没先跑
  （文件里没有代理行）时 daemon 照样无代理；pause 预拉失败的报错由
  `prepull_pause_image()` 带出（`[warn]`，不再静默吞掉）。
- `kubeadm`/`kubectl` 是 Go 工具，必须设置 `NO_PROXY` 覆盖集群网段/内网 IP（`export_kube_noproxy`），
  否则访问 apiserver 会走外网代理超时。
- 改 `/etc/environment` 后 systemd 服务要 `daemon-reload` + 重启 containerd 才生效。

### 5. 给脚本加诊断

`kubeadm init` 失败时保留 `dump_kube_init_diag()` 输出（crictl pods/ps/logs、pause 镜像、
config 关键字段、kubelet 日志）；`verify_containerd_cri` 失败保留 plugins/config/journal 输出。
排查问题先看这些现场，不要只凭退出码猜。

### 6. kubectl 多资源删除与编排子命令幂等

- `kubectl delete` 不同资源类型必须**分条命令**：`kubectl delete svc X deployment Y`
  会把 `deployment` 当成 svc 的名字（smoke_cleanup 曾因此从未删掉残留 deployment，
  下次 create 报 already exists）。用 `TYPE/NAME` 斜杠形式或分条命令。
- 可重复执行的编排子命令（smoke-test 等）把**清理放开头**：上一次运行可能被
  总超时/强杀截断在清理之前，不能假设它正常退出过、清理已完成。
