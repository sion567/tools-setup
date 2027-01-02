# Linux 装机助手 · 离线脚本手册

本目录是自包含的脚本集，不依赖 GUI 即可在目标 Linux 机器上使用。把整个 `scripts/` 目录拷到机器上（推荐放到 `~/.config/linux-setup-gui/`，与 GUI 的远端存放路径一致），`chmod +x *.sh` 后按本手册执行即可。

> 运行时输出为英文，代码注释与本文档为中文。脚本以 root 运行，会改网络、装包、配 containerd、初始化/重装 K8s、管理 KVM 与删除镜像，执行前先看清作用范围。

## 一、脚本清单（速查）

| 脚本 | 用途 |
|---|---|
| `setup-ip.sh` | 跨发行版静态 IP（netplan/nmcli/ifupdown/systemd-networkd），带确认或自动回滚兜底 |
| `setup-time.sh` | chrony 时间同步与时区配置（deb/rhel 双家族） |
| `setup-security.sh` | 主机安全基线：口令策略/SSH 加固/公钥增删/应急账号/防火墙收口/auditd/日志外送/只读体检与回扫 |
| `setup-proxy.sh` | 客户端接入 3proxy，配置 apt/dnf/环境变量/docker 代理 |
| `setup-deb.sh` | Debian/Ubuntu 系：apt 换源、Docker、Kubernetes、containerd、init/cni/join/status/reset |
| `setup-rhel.sh` | RHEL 系（Rocky/Alma/Fedora）：dnf 换源、Docker、Kubernetes、containerd、init/cni/join/status/reset |
| `kvm-setup.sh` | KVM 宿主机安装、桥接、云镜像创建、VM 生命周期、快照/克隆、inventory/oslist；事件响应 `isolate`（先快照、断业务网保管理网）与 `forensics`（宿主机 + guest 只读取证包） |
| `k8s-ops.sh` | 与发行版无关的 K8s day-2 运维：巡检、Pod/日志、drain、etcd 备份恢复、证书、升级 |
| `gen-images.sh` | 生成本机全量镜像清单 `images.txt`（供备份/推私服消费） |
| `check-images.sh` | 预筛 containerd image store 下 `docker save` 会产出坏包的镜像 |
| `export-images.sh` | 按 `images.txt` 导出镜像 tar、校验并打成完整包 |
| `import-images.sh` | 校验导出包 → `docker load` →（可选）push 到 registry/Harbor |
| `setup-registry.sh` | 汇总机/服务器部署内网私服（registry 托管 / 缓存 / Harbor） |
| `setup-registry-client.sh` | 各机器配置 daemon.json 与 containerd hosts.toml 接入私服，含 `probe` 探测 |
| `push-images.sh` | 本机已有镜像直接打 tag + push 到私服 |
| `sync-images.sh` | skopeo 一步入私服：本机直推 / 仓到仓补拉 / ssh 反向收集 |
| `redact.sh` | 日志脱敏（离线、免 root）：外发前打码代理口令 / token / IP（稳定占位），原文件不动 |

数据模板：`images.txt.example`（复制为 `images.txt` 后按一行一个 `镜像名:标签` 填写；`images.txt` 不入库，由 `gen-images.sh` 或 GUI 现场生成）。

## 二、新机器典型安装顺序

```bash
# 0. 前置：bash / root 或 sudo / curl；脚本需保持 LF 换行
chmod +x *.sh

# 1. 静态 IP（改当前 SSH 网卡会断会话，注意自动回滚兜底）
sudo bash setup-ip.sh -i ens33 192.168.40.100/24 192.168.40.1 223.5.5.5,114.114.114.114

# 2. 时间同步
sudo bash setup-time.sh apply -z Asia/Shanghai

# 3. 代理接入（本内网无直接出网能力）
sudo bash setup-proxy.sh apply

# 4. 换源 + Docker + Kubernetes（按发行版二选一）
sudo bash setup-deb.sh mirror 1          # 或 setup-rhel.sh mirror 1
sudo bash setup-deb.sh docker 1
sudo bash setup-deb.sh k8s -k 1.37
sudo bash setup-deb.sh containerd-install && sudo bash setup-deb.sh containerd-config   # containerd 安装 + 配置，必做
sudo bash setup-deb.sh precheck          # init 前只读环境预检（仓库/CRI/pause/代理）

# 5. 初始化控制面 / 装 CNI / 加入节点
# 节点名 = 主机名：init / node-prep 务必传唯一 --hostname（留空会沿用镜像默认 localhost）
sudo bash setup-deb.sh init -a <本机IP> -c 10.244.0.0/16 --hostname k8s-master
# 集群跨节点 /etc/hosts 解析（在每台机器上写全部节点映射，幂等、改前备份）
sudo bash setup-deb.sh hosts-add '192.168.122.79 k8s-master' '192.168.122.80 k8s-worker1'
sudo bash setup-deb.sh cni flannel
sudo bash setup-deb.sh node-prep -n k8s-worker1 --disable-swap   # 在 worker 上执行
sudo bash setup-deb.sh join              # 在 worker 上执行

# 6. 集群跑起来之后的 day-2 运维
sudo bash k8s-ops.sh status      # 节点/Pod/kubelet/etcd/证书 + 安全基线/待装安全更新/组件 EOL
sudo bash k8s-ops.sh harden      # 安全基线（S1）：apiserver 审计日志 + kubelet readOnlyPort=0（不动 --anonymous-auth）
                                # （只在控制面跑；init 结束时也会自动执行，幂等；改清单前先备份到
                                #   /var/backups/kubernetes-manifests，等 apiserver 回来，回不来自动回滚；
                                #   swap 开着的机器只写配置不重启 kubelet）
sudo bash k8s-ops.sh etcd-backup

# 7. KVM 宿主机（可选）
sudo bash kvm-setup.sh check
sudo bash kvm-setup.sh install
sudo bash kvm-setup.sh bridge -i ens33
sudo bash kvm-setup.sh create -n vm1 --cloud

# 8. 事件响应（S5）：疑似失陷的 VM 先隔离、再取证
sudo bash kvm-setup.sh isolate vm1 -y            # 先打 pre-isolate 快照，再卸掉非 NAT 的业务网卡
                                                 # （管理网在桥接上时加 --keep br0；会把网卡卸光的配置被拒绝）
sudo bash kvm-setup.sh forensics vm1 root@192.168.122.10
                                                 # 宿主机 virsh 现场 + guest 进程/连接/cron/timers/keys/最近改动
                                                 # 打包落 /var/lib/libvirt/images（0600），离线分析

# 9. 日志外发（含发给 AI 助手）前先脱敏（S6，离线工具、原文件不动）
mkdir -p /tmp/out && bash redact.sh /var/log/linux-setup/k8s-ops-*.log -o /tmp/out   # -o 目录须已存在
bash redact.sh - < some.log > clean.log          # stdin -> stdout（管道用法）
```

各脚本的完整子命令与参数见 `sudo bash <脚本>.sh help`；`setup-ip.sh` / `setup-time.sh` / `setup-proxy.sh` 支持 `-n` 试运行或 `status` 只读查看，改动网络前建议先试。

## 三、输出契约

- 状态打标：`[STATUS] ok|changed|skipped|failed`（行首，取最后一次出现）；未打标时按退出码兜底（0=ok）。`changed` / `skipped` 都按成功语义推进连跑队列。
- 结构化输出：`kvm-setup.sh inventory` 用 `---END---` 定界、`oslist` 用 `---OSIDS---` 定界、`setup-security.sh ports` 用 `---PORTS---` 定界（`---END---` 收尾缺失即视为截断丢弃）；凭据通过 `---RESULT-BEGIN---` 结果块回传。
- 关键失败诊断：`kubeadm init` 失败保留 `dump_kube_init_diag()` 输出；`verify_containerd_cri` 失败保留 plugins/config/journal。

### 标准重试模块

规范源在 `tools/script-src/retry.sh`：生成的 `setup-deb.sh` / `setup-rhel.sh` 由生成器嵌入，独立脚本
（`sync-images.sh`、`setup-registry.sh`、`export-images.sh`）内嵌同一份模块块，`gen-parity` 逐字节校验一致。

- `retry_run <标签> <命令...>`：失败自动重试，命令输出继承当前 stdout/stderr。
- `retry_run_to <日志文件> <标签> <命令...>`：每次尝试把命令输出覆盖写入日志文件，便于失败时只展示尾部报错。
- 环境变量（GUI 设置页「标准重试」保存后会注入上传脚本作默认值；远端 shell 显式同名变量优先）：
  - `RETRY_MAX`：总尝试次数（含首次，默认 3，`1` 表示不重试）。
  - `RETRY_MODE`：`exp`（默认，指数退避，别名 `exponential`/`backoff`）或 `fixed`（等时重试，别名 `const`/`equal`/`interval`）。
  - `RETRY_INTERVAL`：基准间隔秒（默认 2；`exp` 为 2、4、8… 递增，`fixed` 固定为该值）。

## 四、最小版本兼容表（2026-12 基线）

| 组件 | 当前基线 | 说明 |
|---|---|---|
| Kubernetes | 默认 `1.37`，窗口 `[1.36, 1.37, 1.38]` | pkgs.k8s.io 只保留最近 3 个 minor；窗口滑动需抬 `K8S_SERIES_DEFAULT` |
| containerd | ≥ `1.7`，K8s 1.36+ 要求 ≥ `2.0` | 支持 config v2（1.x）与 v3（2.x），统一启用 `config_path = /etc/containerd/certs.d`；旧式 `registry.mirrors` 由 `containerd-config` 自动迁移到 `certs.d` 后移除（2.x 中两者不共存） |
| pause | `3.10` | 与 kubeadm 要求一致，`containerd-config` 会预拉并双注册 |
| calico | `v3.33.0` | CIDR 解注释兼容已内置 |
| flannel | master 清单 + 三源回退 | 镜像两代域名已做 sed 兼容；`/opt/cni/bin` 由 `cni_binaries()` 兜底 |
| registry | `registry:3.1.4` | 2.8 已 EOL；`REGISTRY_IMAGE` 可覆盖 |
| OpenSSH | `sshd_config.d` 需主配置顶部 `Include`（Debian 11+/Ubuntu 20.04+/RHEL9+ 默认有，缺失时脚本补在第 1 行） | `KbdInteractiveAuthentication` 是 8.7+ 名称，旧版（RHEL8/8.0）自动回退写 `ChallengeResponseAuthentication`（sshd -t 失败即换名重试） |
| PAM | pwquality ≥ 1.4 / faillock / pwhistory（deb 由 libpam-modules 1.4+ 提供） | deb 走 pam-configs profile + `pam-auth-update --package`；RHEL 走 `authselect enable-feature with-faillock`，pwhistory 直插当前栈文件（apply-changes 会冲掉，重跑恢复） |
| auditd / rsyslog | 发行版仓库版本 | Ubuntu 24.04+ 默认无 rsyslog/auth.log，脚本按需安装；fail2ban 未纳入（防火墙白名单优先） |

完整兼容面、上游日历与升级记录见 `docs/脚本升级日程与版本兼容台账.md`（若只拷了 `scripts/`，以本表为准）。

## 五、生成物说明

`setup-deb.sh` / `setup-rhel.sh` / `kvm-setup.sh` 由 `tools/script-src/` 下的源片段生成，产物头部有“自动生成，请勿手改”说明。**离线使用直接拷产物即可**，不需要 `tools/`；要改脚本逻辑请改源片段并跑 `bash tools/gen-setup.sh`，再重建 GUI。

## 六、测试与换行符

```bash
bash scripts/__tests__/run.sh          # 全部；bash scripts/__tests__/run.sh kvm 只跑文件名含 kvm 的
```

输出为用例级 TAP 风格（`ok N t_xxx` / `not ok N t_xxx`），27 套 / 432 用例已全部迁到 Bats（`.bats`），全量回归以 WSL（Ubuntu/Debian）为准；需要 WSL/Linux 里的 bats（当前 1.11.1），Git Bash 未装 bats 时无法运行。新用例加在 `scripts/__tests__/*.bats`（`@test "t_<name>"`，复用 `bats-helper.sh`）。
ShellCheck 门禁：`bash tools/shellcheck.sh`（当前 0 error / 0 warning；`--full` 输出全量报告，需 WSL/Linux 环境）。
桩测试不碰真实系统、不联网，外部命令由 `stub` 替代。所有脚本与 `images.txt` **必须保持 LF 换行**，不要用 Windows 记事本改完存成 CRLF，否则 Linux 上 shebang 会变成 `#!/usr/bin/env bash\r` 而报错。

---

## 七、镜像备份与内网私服详解

镜像站被封锁、国内源关闭后拉不到镜像。本工具集两条路解决：①把**本机已有的全部镜像**全量导出备份、统一汇总管理（离线包流程）；②**部署内网私服**，一台机器拉一次、全内网共享（`setup-registry.sh` / `setup-registry-client.sh` / `push-images.sh`，见 7.5 节，推荐）。两条路互补：备份流程兜底，私服日常用；汇总机上的备份包将来也可直接 load + push 进私服。

### 7.1 脚本分工、在哪台机器跑

| 脚本 | 作用 | 在哪跑 |
|------|------|--------|
| `gen-images.sh` | 生成本机**全量镜像清单** `images.txt`（含 compose/k8s 里声明但本机缺失的镜像提示） | 源机（有 docker 的各组机器） |
| `check-images.sh` | 预筛 **blob 缺失**的镜像（CONTENT SIZE 异常小，`docker save` 必产出坏包，详见注意事项） | 源机，导出前先跑一遍 |
| `export-images.sh` | 按清单导出镜像 tar → 生成校验文件 → 打成完整包 | 源机 |
| `import-images.sh` | 校验各组交来的包 → `docker load` →（可选）push 到 registry/Harbor | 汇总机 |
| `setup-registry.sh` | **部署内网私服**（registry:3 托管 / registry:3 缓存 / Harbor 三选一或并存） | 汇总机/服务器 |
| `setup-registry-client.sh` | 各机器配置 daemon.json 与 containerd hosts.toml 接入私服/加速器（insecure-registries + 可选 registry-mirrors），含 `probe` 探测 | 所有要用私服的机器 |
| `push-images.sh` | 本机已有镜像直接打 tag + push 到私服（不走备份包） | 有镜像的任意内网机器 |
| `sync-images.sh` | **一步入私服**（skopeo）：本机镜像直推 / 缺失从公网仓到仓补拉 / 反向 ssh 收集源机镜像，支持 `--namespace` 仓库前缀 | 源机（push）/ 汇总机（pull） |

**执行方式**：`./xxx.sh` 或 `bash xxx.sh` 均可（脚本已做保护，误用 `sh xxx.sh` 也会自动切回 bash）。

**环境要求**：bash、docker（gen/export 需要）、sha256sum；`zstd` 可选（没装则不压缩，文件偏大）。

---

### 7.2 源机：备份流程（每台机器 / 每组都这么跑一遍）

```bash
# 1. 生成清单：本机全部带 tag 镜像，自动去重、排除 dangling
./gen-images.sh

# 2. 检查清单，按需删减（缺失的镜像以 # 注释列出，不会被导出）
vim images.txt

# 3. 导出。<组名> 用来区分来源，如 测试组、订单组、机器名
./export-images.sh 测试组          # 第一次先挑 1~2 个小镜像试跑，确认流程通
```

跑完在当前目录生成（带日期后缀）：

| 文件 | 说明 |
|------|------|
| `<组名>-full-export-日期.tar` | **⭐ 交给汇总机的包**（逐镜像 tar + CSV 清单 + checksum + 日志 + images.txt） |
| `<组名>-checksum-日期.txt` | 包内文件校验（已含在 full-export 包里） |
| `<组名>-exported/` | 逐镜像 tar 原始文件（full-export 就是打的它，确认无误后可删） |
| `<组名>-images-日期.csv` | 每个镜像的导出结果（状态 OK/FAILED） |
| `<组名>-export-日期.log` | 导出过程日志，失败看这里 |
| `<组名>-part-*` + `-part-checksum.txt` + `-part-restore.txt` | **默认不生成**；`WITH_MERGED=1` 导出且合并包超 2G 时才有（见方式 B） |

复查已有导出是否完好：

```bash
./export-images.sh check 测试组    # 校验指定组；不带组名则校验当前目录下所有组
```

---

### 7.3 传包到汇总机

**方式 A（推荐）**：直接传 `<组名>-full-export-日期.tar`。

**方式 B（传输介质有单文件大小限制时才用）**：默认**不生成**合并包/分片（full-export 已含全部镜像，够用）；确需分片时导出命令加 `WITH_MERGED=1`，交付时把全部分片 + `<组名>-part-checksum.txt` + `<组名>-part-restore.txt` 一起传给汇总机：

```bash
sha256sum -c 测试组-part-checksum.txt                 # 先校验分片
cat 测试组-part-* | tar -xf -                         # 未压缩（源机没装 zstd）
cat 测试组-part-* | zstd -d | tar -xf -               # 压缩过（源机装了 zstd）
```

> **要不要加 `zstd -d` 怎么判断**：`.tar` 和 `.tar.zst` 切出来的分片文件名相同（都是 `组名-part-aa/ab/...`），文件名本身区分不了。三个途径：
> 1. 同目录的 `组名-part-restore.txt`（导出时自动生成，写明来源文件和确切还原命令）——**优先看这个**
> 2. 手动判别：`head -c 4 测试组-part-aa | od -An -t x1`，输出 `28 b5 2f fd` 就是 zstd 压缩流
> 3. 源机导出完成时的控制台输出会打印对应还原命令
>
> 注意：import-images.sh 只认逐镜像 tar 和完整包，**裸分片不能直接丢进组目录**，必须先还原。

---

### 7.4 汇总机：导入流程

收到的 full-export 包解压到 `submissions/<组名>/` 下：

```bash
mkdir -p submissions/测试组
tar -xf 测试组-full-export-*.tar -C submissions/测试组

# 1. 只校验，不动 docker
./import-images.sh check submissions

# 2. 校验 + docker load（load 后镜像名/tag 与源机一致）
./import-images.sh load-only submissions
```

两个模式都支持不传目录参数，默认 `./submissions`；都会在当前目录生成 `*-summary-*.csv` 结果表。

---

### 7.5 内网私服：一次部署，全内网共享（推荐）

**解决的痛点**：每组每台机器各自从公网拉同一批镜像，源又不稳。上了私服后变成"一台机器拉一次，其他机器内网秒拉"。

#### 7.5.1 服务端部署（汇总机/服务器，三选一或并存）

```bash
./setup-registry.sh pair              # 一键部署 host(5000) + cache(5001)——推荐起步
./setup-registry.sh host              # registry 托管实例（5000端口，可 push）
./setup-registry.sh cache             # registry 代理缓存（5001端口，透明缓存 docker.io）
./setup-registry.sh harbor            # Harbor（UI/权限/垃圾回收，2C4G+，需自备离线安装包）
```

- 默认镜像 **registry:3.1.4**（`REGISTRY_IMAGE` 环境变量可改）。不要再用 registry:2：2.8 已 EOL 不再收安全修复；3.1.2 之前的缓存模式还有 CVE-2026-85747。v3 对本工具的最小化用法完全兼容（默认端口 5000、存储根 `/var/lib/registry`、`REGISTRY_PROXY_REMOTEURL` 都没变），v2 存储数据可直接复用。
- `pair`：`host` + `cache` 一键装俩（`CACHE_ENABLED=0` 只装私服）。两者虽用同一个 registry 镜像，但 `REGISTRY_PROXY_REMOTEURL` 一设实例即只读，私服与缓存**必须分容器**（各自端口/数据目录），这是 registry 的硬限制不是本工具的设计。
- `host`：私有镜像仓库，`import-images.sh` / `push-images.sh` 把镜像推进去。默认数据目录 `/data/registry`（环境变量 `REGISTRY_DATA_DIR` 可改）。
- `cache`：pull-through 缓存，客户端把 `registry-mirrors` 指它后，docker.io 镜像**不用改名**即透明缓存（上游默认 `docker.1ms.run`，`REG_CACHE_UPSTREAM` 可改）。注意：①`registry-mirrors` 只对 docker.io 生效，gcr.io/quay.io 等不走缓存；②只能拉不能推，私有镜像必须用 `host` 或 Harbor。
- `harbor`：要 UI、多组权限、垃圾回收才值得上。脚本用官方离线安装包部署（`harbor-offline-installer-*.tgz` 放当前目录或作为参数传入），自动生成最小 `harbor.yml`（http 直连，admin 密码自动生成并打印）。想换 https：自行签发证书后改 `harbor.yml` 的 https 段重跑 `./install.sh`。
- **部署幂等（v1.2.0，防覆盖）**：部署前先探测同名容器——`/v2/` 健康就跳过并**沿用现网镜像/端口/数据目录**，传入参数与现网不一致也以现网为准；现网镜像版本旧于本次指定时只 `[warn]` 不自动升级。不健康则报错要求显式 `remove` 后重跑（数据目录保留）。docker label `org.linux-setup.role=host|cache` 只标注来源（本工具部署 / 旧版本部署或手工自建），不作为跳过的门槛——v1.1.0 部署的容器没有标签，重跑同样安全跳过。全新部署时端口被占自动顺延（+1 起找空闲）。重复执行、连跑队列重放都安全，不会覆盖已有镜像。沿用现网和新装成功时脚本都会输出机器可读的 `REGFACT` 行（同 `facts` 子命令格式），GUI 部署卡跑完解析它**自动把现网参数覆盖保存回输入框**（回填），不先跑「探测现网私服参数」卡也是现网值。
- 三个实例互不冲突可并存；`show` / `test` / `remove host|cache|harbor` 管理它们；端口、目录、上游等均可用环境变量覆盖（见脚本头注释）。
- 部署完别忘防火墙放行端口（firewalld/ufw/云安全组）。

#### 7.5.2 客户端接入（各组机器，各跑一次）

**两个配置面完全独立，先分清**（`--target` 参数）：

| 配置面 | 参数 | 写到哪 | 谁在读 |
|--------|------|--------|--------|
| Docker | `--target docker` | `/etc/docker/daemon.json` 的 `insecure-registries` / `registry-mirrors` | `docker pull` / compose |
| containerd | `--target containerd` | `/etc/containerd/certs.d/<host>/hosts.toml` | kubelet / `crictl` / Pod 镜像 |
| 两边 | `--target both`（默认） | 上述两处都写 | 两者各读各的，不互通 |

**两件独立的事，也别混**：

| 配置 | 命令参数 | 什么时候生效 |
|------|----------|--------------|
| 私服地址（直连） | 位置参数 `<地址>`（可加 `--https` / `--self-signed`） | 只有镜像名**带该私服前缀**时才走它（如 `192.168.40.9:5000/redis:7`）。HTTP 私服写 `insecure-registries` + `certs.d/<地址>/hosts.toml`；**受系统 CA 信任的 HTTPS 私服用 `--https`，不加入 `insecure-registries`**；自签 HTTPS 用 `--self-signed`（containerd 写 `skip_verify = true`） |
| docker.io mirror | `--mirror <地址>` | 只有 `docker.io` 镜像（`nginx`、`docker.io/flannel/flannel`）透明走缓存/加速器；`quay.io` 等其它源不受影响。写 `registry-mirrors` + `certs.d/docker.io/hosts.toml`；**`http://` 的 mirror 会自动把 `host:port` 补进 `insecure-registries`**（否则 Docker 报 `server gave HTTP response to HTTPS client`） |

常用示例（三种场景选一种）：

```bash
# 场景 A（推荐标准布局）：5000 存储私服（可 push）+ 5001 docker.io 缓存
sudo bash setup-registry-client.sh 192.168.40.9:5000 --mirror 192.168.40.9:5001 --restart

# 场景 B：只有一个 5000 容器、且它本身就是 docker.io 代理缓存
#           （REGISTRY_PROXY_REMOTEURL=https://docker.1ms.run，类似 setup-registry.sh cache）
#           同一地址既当前缀私服又当 docker.io mirror；只想要透明缓存可省掉前面的地址
sudo bash setup-registry-client.sh --target docker --mirror 192.168.40.91:5000 --restart
sudo bash setup-registry-client.sh --target containerd --mirror 192.168.40.91:5000 --restart

# 场景 C：不搭内网私服，只配公共加速器
#          --mirror 不带值 -> 脚本常量 ACCELERATOR_DEFAULT（GUI「设置 → 镜像加速器」在上传时注入）
sudo bash setup-registry-client.sh --mirror --restart
sudo bash setup-registry-client.sh --mirror https://docker.1ms.run --restart   # 临时指定/覆盖

# 场景 D：可信 HTTPS 私服（证书由系统 CA 签发，不需要 insecure-registries）
sudo bash setup-registry-client.sh --https registry.internal:5000 --restart
```

- 地址和 `--mirror` 都支持多个（空格或逗号分隔）；多个 mirror 按顺序回退（前一个失败才试后一个）。
- 改前都会备份（`/var/backups/docker-registry-client/<时间>/`、`hosts.toml.bak.<时间>`）；`--restart` 只重启本次 `--target` 涉及的服务，默认只提示（会打断运行中的容器）。
- `certs.d/*/hosts.toml` 只有在 containerd 的 `config_path` 非空时才生效。本工具集「配置 containerd」（`containerd-config`）已统一启用 `config_path = /etc/containerd/certs.d`（1.x/2.x 同机制），并把旧式 `registry.mirrors` 迁移到 `certs.d`（2.x 中两者互斥）；脚本检测到空值会打印警告。
- `--target containerd` 且带 `--mirror` 时还会写 `certs.d/registry.k8s.io/hosts.toml` 阿里云兜底映射（已有文件不覆盖），与 `docker.io` 镜像源同属「设置公共加速器」职责。

**先后/重复执行怎么算（覆盖还是合并）**：

- **私服地址：累加合并**。`insecure-registries` 与 `certs.d/<地址>/hosts.toml` 按地址分别保存；多次执行、不同入口执行互不覆盖；同一地址重跑只重写它自己那份（旧文件有 `.bak` 备份）。
- **docker.io mirror：整份替换**。每次带 `--mirror` 的执行，会把 `registry-mirrors` 和 `certs.d/docker.io/hosts.toml` 一起替换为这一次的 mirror 列表（**最后一次为准**，旧值有备份）；**不带 `--mirror` 的执行完全不动 mirror 配置**。所以「设置私服接入」和「设置公共加速器」先后执行，结果 = 私服地址都保留 + mirror 以最后一次带 `--mirror` 的入口为准，互不冲掉。
- **`remove` 精确移除**：`remove <私服地址> --mirror <mirror 地址>` 只删指定项（含 HTTP mirror 自动补的 `insecure` 条目），其他私服/mirror 保留；最后一个 mirror 删掉后 `certs.d/docker.io/hosts.toml` 清理、`registry-mirrors` 键删除。

GUI 对应入口（0.1 版四张简单卡片 + 一张高级卡片）：

- **装机向导 → Docker**（固定 `--target docker`，绝不碰 containerd）：
  - 「设置私服接入（只改 Docker）」= 只写 `daemon.json` 的 `insecure-registries`（可选 HTTP / 可信 HTTPS / 自签 HTTPS），**不改 `docker.io`、不碰 containerd**。
  - 「设置公共加速器（只改 Docker）」= 只写 `daemon.json` 的 `registry-mirrors`；`http://` 地址自动补 `insecure-registries`。地址留空用「设置 → 镜像加速器」列表。
- **装机向导 → K8s 集群**（containerd 四步，职责互不重叠）：
  1. 「安装 containerd」：只装/升级到 >= 1.7（< 1.7 标红 `[ERROR]` 提示并升级 `containerd.io`）。
  2. 「配置 containerd」（动作 `containerd-config`）：启用 `config_path`、迁移旧式 `registry.mirrors` 到 `certs.d`、`SystemdCgroup=true`、pause 对齐与预拉、CRI 校验。**常规不写任何 `hosts.toml`（仅旧式迁移时写缺失文件）、不写代理 drop-in**。pause 预拉由 ctr 客户端出网（脚本自 `/etc/environment` 现读代理注入，需先跑「代理接入 apply」）；CRI/kubelet 拉镜像走 daemon，无直连网络时 drop-in（「容器代理配置」卡）要在拉镜像前就位。
  3. 「设置私服接入（只改 containerd）」= 只写 `certs.d/<地址>/hosts.toml`。
  4. 「设置公共加速器（只改 containerd）」= 写 `certs.d/docker.io/hosts.toml` 与 `certs.d/registry.k8s.io/hosts.toml`（阿里云兜底映射，已有不覆盖）；须在「配置 containerd」之后执行，缺 docker.io mirror 时 `init-precheck` 报 `[fail]`。
  - 代理：**基础环境 → 代理接入 apply** 只配 apt/dnf 拿包与 `/etc/environment`；容器要出网时跑 **Docker 组 / K8s 集群组的「容器代理配置」卡**（order 41/59，紧跟安装步骤，分别执行 `setup-proxy.sh docker` / `containerd`）。只连内网私服的机器无需跑容器代理动作。
- **镜像备份 → 客户端: 接入私服配置** = 高级全量入口：可选 `--target` 配置面、配置/show/remove、私服协议、多私服地址、多 mirror、重启；与向导卡片共用同一套写入函数，增量不冲突。

> Harbor 若用非真实域名，每台机器还需在 `/etc/hosts` 加解析。

#### 7.5.3 推镜像进私服（三种方式）

```bash
# 方式 A：本机已有镜像直接推（不走备份包，最快）
./push-images.sh 192.168.40.9:5000                      # 按 images.txt 清单推
./push-images.sh 192.168.40.9:5000 redis:7-alpine       # 或指定镜像

# 方式 B：各组备份包 load 后整批推（现有流程，即 7.2 备份 + 7.4 导入的组合）
./import-images.sh registry submissions 192.168.40.9:5000      # registry 私服
./import-images.sh harbor submissions registry.internal:80/base # Harbor（需先 docker login）

# 方式 C：skopeo 一步直推（免 insecure-registries、不重启 docker、不落盘 tar）
./sync-images.sh push 192.168.40.9:5000 --namespace group-a            # 按 images.txt 推入 group-a/ 前缀
./sync-images.sh push 192.168.40.9:5000 redis:7-alpine --pull-missing  # 本机缺的从公网仓到仓直拷补齐
./sync-images.sh pull root@192.168.40.21 --namespace machine-21        # 私服机反向收集源机全部镜像（需 ssh 免密）
```

推送按内容寻址去重，layer 已在私服里的 push 很快，重复跑不浪费带宽。`import-images.sh` 优先按组目录 CSV 清单逐个推（只推状态 OK 的）；找不到 CSV 时退化成推本机全部镜像（影响大，注意确认）。

**方式 C 补充说明**：

- `--tls-verify=false` 是 skopeo 单次调用参数，内网 http 私服直连，**不需要**给 docker 配 insecure-registries、不写 daemon.json、不重启 docker（方式 A/B 想推到非 443 端口的私服都得先跑 7.5.2 客户端接入，方式 C 跳过这一步）。
- **命名空间**：registry:2/3 没有"命名空间"对象，仓库就是多段路径，首次 push 自动创建、无需预建；`--namespace <ns>`（或 `NAMESPACE` 环境变量）只是给仓库名加前缀（`私服地址/<ns>/镜像名`）。多台机器往私服收集时按组名/来源机分段，同名镜像不会互相覆盖 tag；其他机器拉取时同样带前缀：`docker pull 192.168.40.9:5000/group-a/redis:7`。真正的"项目 + 权限 + 配额"只有 Harbor 有。
- **pull 子命令**（反向收集）在私服机上跑，源机只需有 docker + 能被 ssh 免密登录（先 `ssh-copy-id`，脚本用 BatchMode 不交互输密码）；`ssh 源机 docker save | docker load` 流式传输不落盘，默认目标 `127.0.0.1:5000`（`REGISTRY_ADDR` 可覆盖，回环地址免任何 daemon 配置）。
- 补拉上游默认 docker.io，`SYNC_UPSTREAM=https://docker.1ms.run` 可指向镜像站；skopeo 未安装时脚本自动 `apt/dnf install skopeo`，离线机器请先手工装。

#### 7.5.4 其他机器拉取

```bash
docker pull 192.168.40.9:5000/redis:7-alpine
```

镜像名保持原样，只是在前面加上私服地址前缀。跑通一次后，把"各组机器拉私服"写进新机器初始化流程即可。

---

### 7.6 常用命令速查

```bash
./gen-images.sh                    # 生成 images.txt（已存在会先备份成 .bak）
./check-images.sh [阈值%]          # 预筛 blob 缺失镜像（默认 CONTENT<DISK*10% 判可疑，exit 2=有可疑）
./export-images.sh <组名>                 # 按清单导出（默认只出 full-export，不生成合并包/分片）
./export-images.sh check [组名]           # 校验已有导出
./import-images.sh check [目录]           # 校验各组包
./import-images.sh load-only [目录]       # 校验 + load
./import-images.sh registry [目录] [URL]  # load + push 到 registry 私服
./import-images.sh harbor [目录] [URL]    # load + push 到 Harbor
./setup-registry.sh pair|host|cache|harbor  # 部署私服+缓存（幂等探测；show/test/remove 管理）
./setup-registry-client.sh [<私服地址...>] [--mirror <地址...>] [--target docker|containerd|both] [--https|--self-signed] [--restart]
./push-images.sh <私服地址> [镜像...]  # 本机镜像直推私服（缺省按 images.txt）
./sync-images.sh push <私服地址> [镜像...|--all] [--pull-missing] [--namespace <ns>]  # skopeo 一步直推
./sync-images.sh pull [user@]源机 [镜像...] [--namespace <ns>]  # 私服机反向收集源机镜像（ssh 免密）
./export-images.sh --help / --version     # 各脚本同支持
```

### 7.7 注意事项

- **代理机器上的连通性检查一律 `--noproxy '*'`**：配置了 http_proxy 的机器（setup-proxy.sh），curl 访问 localhost/内网地址会被代理劫持成 502（实测：`curl http://localhost:5000/v2/_catalog` 返回 502 Bad Gateway）；`no_proxy` 的 CIDR 写法大多数 curl 不认，所以本工具集所有探内网地址的 curl 都显式带 `--noproxy '*'`。自己手工验证时也记得带，或临时 `unset http_proxy https_proxy`。
- `images.txt` 每行一个 `镜像名:标签`，`#` 开头为注释；模板见 `images.txt.example`。
- `gen-images.sh` 只扫描**当前目录**的 `docker-compose*.yml` / `compose.yml` 声明；k8s 需本机 `kubectl` 可连通集群。
- 同一天重跑同名组：CSV / checksum / 日志会覆盖，`<组名>-exported/` 里上次的多余 tar 不会被清理（打包不受影响，但手工拷目录时注意）。
- 全程离线：本地已有的镜像直接 `docker save`；**本地缺失的默认不联网 pull**（当前环境拉不通，避免卡超时），直接记 FAILED 跳过。个别机器能访问内网源想顺带补拉时：`ALLOW_PULL=1 ./export-images.sh 组名`。
- 合并包/分片默认不生成（full-export 交付已足够，避免同一批数据重复占一倍磁盘）；确需分片传输时 `WITH_MERGED=1 ./export-images.sh 组名`。实测 zstd 对镜像 tar 仅省约 1%，装不装均可。
- **containerd image store 的 docker save 缺层 bug**（moby#49473）：新版 Docker 默认用 containerd 管理镜像，镜像间共享 layer 时 `docker save` 可能只导出元数据（tar 仅几百 KB，真实内容丢失，且这种坏包能通过 sha256 校验）。**各组机器导出前先跑 `./check-images.sh` 提前筛查**；export-images.sh 导出时还有体积自检兜底（输出 < 镜像本体 10% 判 FAILED 并删坏包，v1.4.5 起）；import-images.sh 已兼容 OCI 格式识别。中招镜像本机无法自愈（blob 已缺失/被 GC，删了重下若仍走去重路径还会复发），处置：①其他机器找 CONTENT SIZE 正常的同名镜像导出传过来 ②在用容器 `docker export` 保底（单层扁平镜像，丢元数据）③**首选 skopeo 拷成 tar 再 docker load**（绕过 pull 去重路径，最稳）：`skopeo copy --override-os linux --override-arch amd64 docker://docker.1ms.run/library/<名>:<tag> docker-archive:<名>.tar:<名>:<tag>` 然后 `docker load` 并验收 CONTENT SIZE。引擎升级只防新 pull 的坑，救不了存量。
- 脚本和 `images.txt` 必须保持 LF 换行（仓库根已配 `.gitattributes`；export-images.sh 对行尾 `\r` 有防御，但别用记事本改完直接存）。
- `sync-images.sh` 的 docker-daemon 传输与 `docker save` 同受 containerd image store 缺 blob 影响（moby#49473，见上一条），直推前可先跑 `./check-images.sh` 预筛；纯 containerd（无 docker）的 K8s 节点不在它的范围内。

## 八、安全基线（setup-security.sh）

口令/SSH/公钥/应急账号/审计一条龙，设计文档见 `docs/环境运维安全手册.md`。所有改动型子命令幂等
（受管块整段替换，重复跑不叠加），改 sshd 的两条走内建防锁死顺序：备份 → `sshd -t`（旧版 OpenSSH
自动换旧参数名重试）→ 失败整体回滚 → `reload`（不 restart）。GUI 向导「安全基线」分组是对应卡片。

```bash
sudo bash setup-security.sh password [-l 12|14|16] -y      # pwquality + login.defs + faillock + pwhistory
sudo bash setup-security.sh ssh [-g 白名单组] [--disable-password] [--force] -y
sudo bash setup-security.sh keys add -u alice -c ops-alice-laptop -y <<'SECEOF'
__SECRET__pubkey=ssh-ed25519 AAAA... alice-laptop
SECEOF
sudo bash setup-security.sh keys revoke [-u alice] ops-zhangsan-laptop   # 备份→只删匹配行→复核
sudo bash setup-security.sh breakglass -a 10.0.9.0/24,192.168.122.1 -y   # [--pass-stdin 从 stdin 读口令]
sudo bash setup-security.sh firewall 192.168.122.0/24,10.0.9.0/24 -y     # 22 端口限运维网段
sudo bash setup-security.sh port add 8080/tcp 192.168.122.0/24 -y        # 放行端口（限源；--any=全网放行，22 被拒绝）
sudo bash setup-security.sh port remove 8080/tcp -y                       # 撤销该端口全部来源的放行规则
sudo bash setup-security.sh ports                                         # 只读盘点：LISTEN / DNAT / K8s NodePort / NAT VM
sudo bash setup-security.sh auditd -y                                     # 公钥/账号改写监控
sudo bash setup-security.sh logship 10.0.9.60 [514] [--tcp] -y            # 认证日志实时外送
sudo bash setup-security.sh audit     # 只读：表 A 核对 + 公钥指纹盘点（表 B 材料）
sudo bash setup-security.sh sweep     # 只读回扫：UID0 / authorized_keys / cron / timer / NOPASSWD
sudo bash setup-security.sh status
```

注意事项：

- `keys add`/`breakglass --pass-stdin` 的敏感值经 stdin 的 `__SECRET__<key>=<值>` 行传入（与 kvm-setup
  同协议），不落命令行——远端 ps 与 GUI 日志都看不到。
- `ssh --disable-password` 前先部署并验证密钥；GUI 用户先把机器认证方式改成密钥，否则运维台自己会被锁死。
- `breakglass` 生成的随机口令为 20 位、大小写/数字/安全特殊字符各至少 1（与本脚本 pwquality
  四类策略自洽；特殊集 `!@%^*_-+=.` 刻意避开 shell/信封易混字符；openssl 优先、urandom 回退、
  拒绝采样去偏），以 `login pass :` 行打印一次（GUI 日志面板会打码该行，CLI 下当场可见；GUI
  用户推荐 `--pass-stdin` 自填，最少 12 位）。设置口令走管道直喂 chpasswd，不落临时文件。
  双人保管、90 天轮换、半年开箱演练。
- `firewall` 只在 firewalld 已 active 时动 firewalld（K8s 装机链路默认关它，先装机后收口）；
  ufw 未启用时不擅自 enable。
- `port` 与 `firewall` 同后端立场（firewalld active 才动 / ufw 未启用不擅自 enable / 都没有提示手工
  云安全组或 nftables），不程序化写 iptables/nftables；幂等打标：已存在 → `[STATUS] skipped`、
  有增删 → `[STATUS] changed`，撤销会删掉该端口**全部来源**的放行规则（其背后的服务可能随之不可达）。
  `port add` 缺来源网段必须显式 `--any` 才全网放行；22 端口 `--any` 直接拒绝（22 归 `firewall` 限源管）。
- `ports` 盘点只读：本机 LISTEN（tcp/udp + 进程）、DNAT/REDIRECT 规则（iptables 或 nft 二选一探测）、
  K8s NodePort（有 kubectl 凭据才查，NO_PROXY 覆盖集群网段）、NAT VM（有 virsh 才列）；任一段取不到
  只 [warn] + 空段（"没有"和"失败"是两回事），`---PORTS---` 块供 GUI 解析、显示在属性窗口「端口面」段。
  管理端口（6443 / 10250 / 2379 / 2375 / 10255）监听在 `0.0.0.0` / `*` / `[::]` 时进程列带 `[RISK]`。
- K8s 管理端口收口（S1，按运维网段/集群网段放行；`port add` 已在前面列出）：
  `sudo bash setup-security.sh port add 6443/tcp 10.0.9.0/24,10.244.0.0/16 -y`，10250/2379/2375 同理；
  搭配 `k8s-ops.sh harden` 与 `k8s-ops.sh status` 的安全基线段一起验收。
- `setup-security.sh status` 与 `k8s-ops.sh status` 都会报 `security updates : N pending`（apt security pocket /
  dnf `--security`；dnf4/dnf5 都用 `check-upgrade --security`）。
- CNI 清单钉 release tag + SHA256 校验（S4）：flannel v0.29.0 / calico v3.33.0，常量在 `tools/script-src/common.sh`
  （`CNI_FLANNEL_TAG`/`CNI_FLANNEL_SHA256`/`CNI_CALICO_*`），`do_cni` 下载后先 `verify_manifest_sha256` 再改写，
  哈希不匹配删清单拒绝 apply。**换 tag 必须同步更新 SHA256**（无哈希同样拒绝）；三个下载源对同一 tag
  服务相同字节。哈希不接受环境变量覆盖（GUI 远端 `sudo -E` 会带会话 env，覆盖即绕过面）；bats 测试
  直接重定义 `cni_expected_sha256` 报夹具哈希。
- `redact.sh` 脱敏规则（S6）：`Authorization`/`Proxy-Authorization`（Bearer/Basic）、`scheme://user:pass@host`、
  `sshpass -p`、`--password/--token` 空格取值、`password/passwd/pass/passphrase/token/secret/api_key/
  private-key/client-key-data 等 [=:] 值`（带引号的多词值整段打码）、IPv4 → `<ip1>/<ip2>` 稳定占位
  （同一 IP 同一占位；127.0.0.1/0.0.0.0 保留）。默认不落运行日志（LOG_DIR 置空，stdout 纯净）。
- `kvm-setup.sh isolate`（S5）：先 `snapshot-create-as iso-<时间戳>`（失败不动网卡）→ 卸掉源不是
  `--keep`（默认 `default` = NAT 管理网）的全部网卡（运行中 `--live --config`，关机仅 `--config`）；
  keep 的源找不到、会把网卡卸光时直接拒绝；无可卸网卡时幂等 `[ok] ... already isolated`。
- `kvm-setup.sh forensics`（S5）：宿主机 virsh dumpxml/domiflist/快照列表 + guest 侧 ssh（BatchMode，
  key 认证；连不上则只留宿主机侧现场并报错）只读采集，tar.gz 落 outdir（默认 `$VM_DIR`）chmod 600。
- deb 系 PAM 走 pam-configs profile（`/usr/share/pam-configs/setup-security-*`）+ `pam-auth-update --package`，
  手改 common-* 会被重建冲掉；RHEL 系 faillock 走 `authselect enable-feature with-faillock`，
  pwhistory 直插当前栈文件（下次 `authselect apply-changes` 会冲掉，重跑本命令恢复）。
- 路径可用环境变量覆盖（`SSHD_MAIN`/`SSHD_CONF_DIR`/`PAM_DIR`/`PWQUALITY_CONF` 等），测试即依赖此注入。
