# AGENTS.md

本仓库是「Linux 装机助手」：Rust/egui GUI（`setup-gui/`）+ Bash 装机/运维脚本（`scripts/`）。
脚本会以 root 在真实机器上改网络、装包、配 containerd、初始化/重装 K8s、管理 KVM 虚拟机。
以下规则来自实际踩坑，改动前先读。

## 目录与职责

- `scripts/`：扁平存放 17 个脚本 + `README.md`（无 GUI 时的离线安装手册，含镜像备份/私服详解）+ `images.txt.example`
  （`images.txt` 由 `gen-images.sh` / GUI 现场生成，不入库）；目录内只有 `__tests__/` 一个子目录。
- `scripts/setup-deb.sh` / `scripts/setup-rhel.sh` / `scripts/kvm-setup.sh`：**生成物，勿手改**。
  源片段在 `tools/script-src/`（`common.sh` + 家族片段 + 模板），改完跑 `bash tools/gen-setup.sh`，
  再重建 GUI 才算交付；`scripts/__tests__/gen-parity.bats` 逐字节比对生成物与重新生成结果，手改产物当场红。
- `scripts/k8s-ops.sh`、`scripts/setup-ip.sh`、`scripts/setup-time.sh`、
  `scripts/setup-proxy.sh`、`scripts/setup-registry*.sh`、`scripts/setup-security.sh`：独立运维脚本。
- `setup-gui/`：GUI 源码。**脚本内嵌到 exe 里分发**，只改 `scripts/` 不重建 GUI，远端机器拿不到新脚本。
- `scripts/__tests__/`：31 套 Bats 桩测试（`*.bats`，571 用例，其中 15 条 `skip`，不碰系统、不联网）。
  入口 `bash scripts/__tests__/run.sh [关键字] [--filter <用例名正则>]`（无参数并行跑全部，带关键字串行过滤）；
  公共桩/断言在 `lib.sh` 与 `bats-helper.sh`（假 `command -v` 表、PATH 桩、全局 no-op `sleep` 桩、
  `run_fn` → `OUT`/`ERR`/`RC`）。需要 WSL/Linux 的 bats（基线 1.11.1），全量约 20 秒，以 WSL 结果为准；
  Git Bash 未装 bats 时无法运行。`run.sh` 仍兼容旧 `*.bash` 分派，但套件已全部迁完。
  其中 `net-guard.bats` 保证 `setup-ip.sh` 与 `kvm-setup.sh` 的 11 个『确认/回滚』原语逐字一致；
  编写细节与踩坑见 `scripts/__tests__/bats-helper.sh` 与 `docs/测试基线升级与Bats迁移计划.md`。
- `docs/脚本升级日程与版本兼容台账.md`：上游版本兼容面、踩坑记录、升级清单。
  升级/踩新坑后回填；功能规划看 `docs/ROADMAP.md`。

## 通用约定

- 运行时输出用英文（避免远端终端乱码）；代码注释用中文；文档用中文。
- 脚本用 `set -Eeuo pipefail`。注意管道 SIGPIPE：长输出后接 `awk ... exit` 或 `| head -n1`
  会触发 141 中止脚本。用 `grep -m1`，或让 `awk` 读完全部输入在 `END` 输出。
- 长耗时命令（apt/dnf/大下载）不要静默 `>/dev/null 2>&1`：GUI 有 180s 无输出看门狗，
  用 `run_with_heartbeat` / `apt_install` 并打进度/心跳。
- **apt 操作一律走加固助手，裸 `apt-get` 由守卫测试拦**（`scripts/__tests__/apt-lock.bats`）：
  调 apt 前先 `apt_wait_idle` 等 `unattended-upgr`/`apt-get`/`apt`/`dpkg`/`packagekitd` 退出
  （上限 `APT_IDLE_WAIT` 默认 600s，超时 `[warn]` 后交给 apt 锁超时；锁超时统一 600s）；
  单文件分发模型下 `deb.sh`/`kvm-common.sh`/`k8s-ops.sh`/`setup-time.sh`/`setup-security.sh`/`sync-images.sh`
  各带一份助手（`apt_install`/`apt_update`/`apt_remove`/`apt_upgrade`/`apt_get`）。
  openEuler 25.09 起 os-release 没有 `ID_LIKE`：`detect_distro` 与 GUI 显式认 `ID=openEuler`，
  换源映射到 `<mirror>/openeuler/`，装容器运行时的动作在 openEuler 上提前 `die ... not supported yet`。
- 新逻辑在对应 `scripts/__tests__/*.bats` 加 `@test "t_<name>"`（复用 `bats-helper.sh`），
  数据放 `$TMP_DIR`、外部命令用 `stub`，不碰真实系统/联网；断言失败必须返回非零
  （`if <cond>; then echo "  FAIL [...]" >&2; return 1; fi`），不累加 `PASS`/`FAIL`。
- **修 bug 先写红测试（修复前必红）**：先用用例把问题复现出来、亲眼看到它在修复前是红的，再改脚本让它变绿；
  桩按真机行为建模，不许为了迁就脚本去改桩的期望——桩说谎等于测试常年绿、真机常年坏
  （0101 的 `resolve_series_version` 就是这么漏过去的）。新写的用例跑不出红，说明它没测到东西。
- 改完脚本至少跑：`bash -n scripts/<file>.sh` + `bash scripts/__tests__/run.sh <关键字>`；
  交付前跑 `bash tools/shellcheck.sh`（基线 0 error / 0 warning，新增告警为回归）、
  `bash tools/log-gaps.sh --check`（日志缺口棘轮，坏的指标不许升、好的不许降）、
  `bash tools/contract-tests.sh`（§9 契约测试：真发行版上验证 dnf 的 exclude 绕过/列表升序/
  dnf5 代际差异三条契约，`--setup-repo --series v1.37` 可临时建带 exclude= 的 repo，
  验收矩阵三台 dnf 机各跑一遍；2027-01-02 拍板**条件强制**——动 dnf 查询/`excl_flags`/
  repo 文件生成的改动必跑，其余改动只提醒）与 WSL 全量：
  `wsl -d Debian -- bash -lc 'cd /mnt/e/workspace/tools-setup && bash scripts/__tests__/run.sh'`
  （ShellCheck/bats 需 WSL/Linux，路径按本机调整）。涉及 GUI 逻辑再跑 Rust 测试；
  **动了 dnf/apt 查询、包管理器旗标或家族探测的，再到对应的真发行版上跑一遍**（本机 WSL：
  `AlmaLinux-10`、`openEuler-25.09` = dnf4，`FedoraLinux-45` = dnf5；用
  `wsl -d <发行版> -u root -- bash -s <<'EOF'` 的 heredoc 形式，行内 `bash -c '…'` 的引号和反斜杠会被吃掉）；
  改脚本记得脚本内嵌 exe，要重建 GUI 才算交付。
- **测试不得依赖宿主机状态**（2027-01-01 在 Alma 上验出）：需要控制面/凭据的用例自己指夹具
  （`K8S_ADMIN_CONF` + `K8S_MANIFESTS_DIR` + `KUBECONFIG`），别蹭开发机上碰巧有的 `/etc/kubernetes/admin.conf`；
  日志目录由 `lib.sh` 默认指到用例临时目录（root 下 `log_init` 会 `exec > >(tee) 2>&1`，stderr 并进 stdout，
  断言 stderr 的用例按两流合并写）。**包管理器查询类的桩要按真机行为建模**（repo 的 `exclude=`、
  输出排序、列布局、选项位置），并在真发行版上至少验一次：`resolve_series_version` 的 dnf 分支曾在桩上常年绿、
  真机上恒为 no package found（漏绕过 exclude + 升序取到最老补丁版），换成 dnf4 写法后又在 dnf5 上挂了一次
  （`repoquery` 不认 `--showduplicates`）。dnf 调用优先写两代通吃的形态：不解析 `list` 的人读输出，查版本用
  `repoquery --queryformat` + `sort -V`；代际差异只在 `dnf_major` / `excl_flags` / `dnf_excl` 里分派。
  dnf5 事实（Fedora 45 实测）：`--disableexcludes` 没了（走 `--setopt=disable_excludes=`）；`repoquery` 没有
  `--showduplicates`（默认列全部版本和所有架构）；`--showduplicates` 只能放在子命令后面；`--exclude` 是全局选项，
  放在子命令前面。EL 8/9/10、Alma、Rocky、openEuler 25.09 都还是 dnf4。
- 脚本末尾保留 `if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then main "$@"; fi` 守卫（测试用 `bats_load_script` 加载）。
- 改脚本前先按下面「修改脚本的标准流程」判断改 `tools/script-src/` 还是直接改 `scripts/`。
- 不要修改/提交仓库根的 `*-log.txt` 等用户现场日志。

## 修改脚本的标准流程

| 要改的东西 | 改哪里 | 之后必跑 |
|---|---|---|
| `setup-deb.sh` / `setup-rhel.sh` / `kvm-setup.sh`（**生成物，勿手改**） | `tools/script-src/` 对应片段或 `template-*.tpl` | `gen-setup.sh` → `gen-parity` → 对应套件 → 重建 GUI |
| 其余 12 个独立 `.sh` | 直接改 `scripts/xxx.sh` | `bash -n` → 对应套件 → 重建 GUI |
| 生成器 / 测试 / `scripts/README.md` | 直接改对应文件 | `gen-parity`（或对应套件） |
| dnf 查询 / `dnf_major`·`excl_flags`·`dnf_excl` / repo 文件生成（2027-01-02 拍板：条件强制） | 对应片段或脚本 | 上述流程之外，**必跑** `bash tools/contract-tests.sh --setup-repo --series v1.37`（真发行版 root，验收矩阵三台 dnf 机各一遍） |

生成物流程展开（`gen-setup.sh [deb rhel kvm] [--out DIR]`，不带目标时生成全部已启用目标；Windows 可直接双击 `tools/gen-setup.bat`，或让 `cargo build` 经 `setup-gui/build.rs` 自动生成）：

```bash
grep -rn '函数名' tools/script-src/   # 定位片段：deb/rhel 公共在 common.sh、家族在 deb.sh/rhel.sh；kvm 按职责分 5 段
bash tools/gen-setup.sh               # 重新生成产物；手改产物会被 gen-parity 判红，且 cargo build 会覆盖
bash scripts/__tests__/run.sh gen-parity
bash scripts/__tests__/run.sh <关键字>
cd setup-gui && cargo test && cargo build --release   # 脚本内嵌进 exe，不重建 GUI 远端拿不到新脚本
```

- `setup-gui/build.rs` 在每次编译前自动调用 `tools/gen-setup.sh`（可用 `SKIP_GEN_SETUP=1` 跳过，找不到 bash 时设 `GIT_BASH` 指向 `bash.exe`）；产物内容无变化时生成器不覆盖文件，避免无谓 mtime 变化。
- 新增顶层变量要同步更新 `scripts/__tests__/gen-parity.bats` 的固定名单与静态检查；改 `VERSION` 要同步 `setup-gui/src/scripts.rs:374` 的版本断言。
- `tools/gen-setup.sh` 自身的改动同样要跑 `gen-parity`（套件内含只操作临时副本的破坏性负向用例）。
- 离线直接拷 `scripts/` 目录不需要 `tools/`，但脚本都得保持 LF（根 `.gitattributes` 强制，生成器也会去 `\r` 并补末尾换行；唯一例外是 `*.bat` 用 CRLF 供 cmd.exe 解析）。

## GUI 远端执行语义（踩过两次的坑）

- `wrap_final` 生成的是 `sudo {inner}` **直跑单命令**（没有 bash -c）：inner 里带分号会把命令拆成
  两截——第一段以 root 跑，后续段落裸跑为登录用户（曾导致 join 的 `export` 被当成命令报
  `sudo: export: command not found`，kubeadm 裸跑非 root 失败）。多段命令要么
  `bash -c` + `shell_quote` 整体提权（`run_ops_cmd`），要么用 `env VAR=... cmd` 单命令前缀。
  join 走的是两者的合体：`join_worker_cmd`（`builtin.rs`）生成
  `env no_proxy=… NO_PROXY=… bash -c '<kubeadm join + 心跳>'`——kubeadm 的 kubelet-check
  阶段最长静默 4m，比无输出看门狗（默认 180s）长，必须后台跑 kubeadm、20s 打一行 `[hb]`
  喂狗、`wait` 透传真实退出码（曾因此 join 永远停在「无输出超时」，远端 kubeadm 被掐掉）。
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

## GUI 向导 / 管理页职责边界（k8s-hosts 踩过的坑）

- **向导步骤只动「本机」**：装软件包、主机级配置、单机 init+CNI 都算；凡是需要知道
  「别的机器」的编排——集群归属、join 命令分发、跨节点互认、宿主机上的 VM 批量操作——
  归 K8s 管理 / KVM 管理页。「先装机、后建集群」是常态流程（也是设计流程），
  向导里跑的机器可能从未归属集群。新增向导步骤先过《装机向导分组重构设计.md》§3.4 判据。
- **不要假设管理页的状态已就绪**：`cluster_id` 只在 K8s 管理页 apply_membership 时写入，
  join 命令也存在管理页写入的 `join_commands`。k8s-hosts 因此踩坑：向导里 entries 留空
  → 空参发到远端 → hosts-add `no entries given` exit 1（2026-12-27，该步骤 12-26 才加）。
- **卡片预填 ≠ 执行取值**：`param_dynamic_default`（ui/kvm.rs，能读 AppState）只在卡片
  渲染时带入；真正执行走 `ensure_params`（只有单台 Machine）。需要全量状态的动态默认值
  必须在 `launch_step` 与 `start_run_queue_flagged` 入队预检里补（现状：
  `fill_cluster_hosts_entries` / `derive_cluster_hosts_entries`（ui/k8s_mgmt.rs）统一兜底，
  未归属集群的机器退化为本机自解析——幂等无害）；纯 Machine 能算的才进
  `dynamic_param_default_from_name`（init/node-prep 的 hostname 是同类坑）。
- 连跑的**入队预检**（`command_for` 参数不完整 → 整体拒绝开始）要与执行侧防线同步扩展：
  「运行期才能判定」的参数也要在预检拦下，别让队列跑到一半在远端失败——fail-stop
  会截断后面的步骤。
- **`StepDef.order` 是全局排序键**：`registry()` 对整个注册表 `sort_by_key(order)`，
  连跑队列跟着这个顺序跑，`group` 字段只决定展示分组。挪组时**不能按组内位次重新编号**
  ——time-sync 挪进「系统配置」组时被重编成 10，全局序列里排到换源之前先执行
  （2026-12-27 现场翻车）。组内新增/挪动步骤取全局唯一位次值（基础 0-12、
  换源 30、系统配置 35、Docker 40-43、K8s 45-110、安全基线 115-131、维护 190-230、kops 240+），
  回归网在 `install_pipeline_steps_ascending_by_global_order`。

## GUI 布局惯例（踩过的坑）

- **子页主内容区要占满窗口**：宿主是裸 CentralPanel，没有外层滚动/填充机制；`ScrollArea` 默认
  auto_shrink 收缩模式，内容少就缩成一小块（服务/进程、端口维护两页首版都犯过）。主列表/数据区
  一律 `auto_shrink([false, false])` 占满剩余高度；`max_height` 只用于页面内的次级小区块。
  动作表单（表单+按钮）放页面上方常驻、数据区在下占满（端口维护页按此重排过）。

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
- flannel 清单**已钉 release tag + SHA256 校验**（S4，2027-01-01）：`CNI_FLANNEL_TAG`/`CNI_FLANNEL_SHA256`
  等常量在 `tools/script-src/common.sh`（flannel v0.29.0、calico v3.33.0），`do_cni` 下载后先
  `verify_manifest_sha256` 再 sed 改写，哈希不匹配删清单拒 apply；**换 tag 必须同步更新哈希**（无哈希同样拒绝）。
  多源回退、CIDR 改写、镜像域名两代 (`rancher/mirrored-*`、`ghcr.io/flannel-io/*`) 照旧，失配要 `[warn]`。
- 新版 flannel 清单移除了 install-cni 头容器：`/opt/cni/bin` 要单独装（`cni_binaries`：
  rhel 装 containernetworking-plugins 后复制 `/usr/libexec/cni/*`，deb 装 kubernetes-cni
  直落 /opt/cni/bin）。缺失会让所有非 hostNetwork Pod 卡 `ContainerCreating`
  （loopback plugin not found），而 hostNetwork 的控制面/flannel/kube-proxy 看似正常——
  "半好半坏"就是这个。且 /opt/cni/bin 就绪≠containerd 找得到：CRI 读 config.toml 的
  `bin_dir`（Fedora 包默认 `/usr/libexec/cni`），`cni_binaries` 结尾会调
  `mirror_cni_to_bin_dir` 按生效路径镜像插件（只加文件、不用重启 containerd）；
  f2/f3 实测过报 failed to find plugin "flannel" in path [/usr/libexec/cni/]。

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

### 7. 升级 / 恢复（k8s-ops.sh 落地 9.2 后的硬约束，别在改动时破坏）

- **`kubeadm upgrade apply` 只在第一个控制平面跑**（`do_upgrade_control` 有校验）；
  其余控制面与 Worker 走 `upgrade-node`，而 `upgrade-node` 在首控制面上会直接拒绝。
- **`k8s-update` 不能跨 minor**：两家族（deb/rhel）都有闸——已装 kubeadm 的系列与
  `-k` 目标不同就拒绝；`resolve_upgrade_target` 在装包之前拒绝降级与跳 minor。
  跨 minor 的入口只有 `repo-switch -k` → `upgrade-precheck -k` → `upgrade-control`。
- **etcd 恢复先移清单再停 kubelet**；恢复二进制优先 `etcdutl`（3.6+ 的 `etcdctl`
  已没有 `snapshot restore`），restore 默认带 `--bump-revision/--mark-compacted`；
  `etcd-backup --pre-upgrade` 的快照不参与轮转（升级观察窗口的回滚依赖）。
- **改包之后 `daemon-reload` 再重启 kubelet**（kubeadm 会重写 systemd 单元）；
  升级动作结尾有验收（节点 Ready + kubelet 版本），不过按 `[STATUS] failed` 收尾、
  不打 changed——别把它改回无条件成功。
- **出网命令照 §GUI 远端执行语义 从 /etc/environment 现读代理**：升级链里的
  `kubeadm upgrade plan/apply`、pause 预拉走 `log_net`，别改成裸命令。

### 8. 安全基线（S1/S2 落地后踩过的坑，2027-01-01）

- **不要给 kubeadm 集群的 apiserver 加 `--anonymous-auth=false`**：kubelet 对 apiserver 的启动/存活/就绪探针
  不带凭据，关掉匿名访问后探针拿 401，kubelet 会反复杀 apiserver（真机 Event：`Startup probe failed …
  statuscode: 401` / `failed startup probe, will be restarted`；kubeadm #3174 同一问题）。第一版 harden 写进去过，
  真机上 apiserver restartCount 一路涨、kubectl 间歇不通，已撤销。匿名用户默认只能读健康检查和 `/version`，
  暴露面本来就小。`patch_kube_apiserver_manifest` 只加审计参数，两份拷贝（common.sh 生成物 / k8s-ops.sh）逐字一致，
  `security-baseline.bats` 的 parity 用例把关。
- **改静态 Pod 清单要有安全网**：先备份到 manifests 目录**外**（备不了就不动清单），原地 `cat >` 覆写保 600/SELinux
  上下文（别 `mv`），改完等 kubelet 重建 apiserver（`log_cmd` 包住整个等待循环：默认 150s、每 30s 进度、
  探针拿到任何 HTTP 应答含 401/403 都算活着、curl 失败/000 才是没起来），超时把备份写回去并失败退出。
  探针必须 `--noproxy '*'`（SSH 会话环境可能是旧代理）。
- **「没加固」是建议，不是故障**：`k8s-ops status` 的安全基线段只打 `[tip]`，不影响 `[STATUS]`；
  `setup-security ports` 的标记分两级——`[RISK]` 只给 2379/2375/10255，6443/10250 每台节点默认监听 0.0.0.0，标 `[LIMIT]`。
- **套件以 root 跑在装了集群的开发机上**：`lib.sh` 默认把 `K8S_ETC_DIR` / `KUBELET_CONFIG` / `K8S_MANIFEST_BACKUP_DIR`
  指到用例临时目录、`K8S_HARDEN_WAIT=0` 关掉真 curl 探测；需要这些路径的用例自己覆盖，别改回默认值。
- **`assert_contains -- "--flag" "$text" "…"`**：helper 现在认开头的 `--`（此前不认，断言实际在查「needle 里有没有
  `--`」，13 处常年绿）。
- **apt 助手六份拷贝**（`setup-deb`/`setup-time`/`setup-security`/`k8s-ops`/`kvm-setup`/`sync-images`）统一为
  `apt_busy_procs` / `apt_wait_idle` / `apt_get`，`apt-lock.bats` 的 `t_apt_helpers_parity` 逐字把关；
  `apt_wait_idle` 的进度行一律 stderr（它会在 `$(…)` 里被间接调用），stdout 只留给真正的结果。
