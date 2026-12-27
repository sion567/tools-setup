# 脚本改进计划：可移植性（POSIX）、日志、测试补强

> 范围：`scripts/` 的 15 个脚本、`tools/script-src/` 片段、`scripts/__tests__/`，以及与脚本输出耦合的 GUI 解析代码。
> 基线（2026-12-25，工作区含未提交改动）：WSL 全量 **17 套 / 282 用例全绿，约 20 秒**；
> `tools/shellcheck.sh` 0 error（warning 级存量 5 条；info 级 231 条）。
> 目的（三条）：① **所有功能都补日志**，以后出了 error 能快速定位；
> ② **遵循 POSIX 规范，为了支持更多系统**；③ **测试不追求 100% 覆盖，但关键路径不能少**。
> 读法：§0 结论与上手路径；§1 盘点数据；§2–§4 对应这三条；§5 实施顺序与验收；
> §6 是盘点和新测试一起抓出来的具体问题（21 条，其中 7 条已用用例实测复现）；
> §7 是与《Kubernetes 版本升级与基本维护命令手册》的衔接——那部分先做，日志和测试跟着补。
> **可以直接上手的部分：§3.12 底座接入操作单（12 步）、§4.11 测试侧操作单，以及附录 A / B / C 的完整文件。** 附录里的每个文件都在一份临时副本里按这两份操作单落盘并跑过全量（27 套 / 410 用例全绿，见 §5.1）。

> **实施状态（2026-12-26，本文档已并入仓库并继续演进）**：附录 A–C 的内容已全部落地到仓库 HEAD
> （15 个脚本接入日志底座、P1–P5/P9 落地、ShellCheck 门禁收紧到 warning），§6 各条已修复；
> 同日《升级维护手册》9.1 剩余项落地（upgrade-precheck / repo-switch / k8s-update 跨 minor 闸 /
> 降级跳 minor 硬闸 / upgrade-node 默认 drain / pki 备份 / daemon-reload / 升级后验收）。
> 全量现为 **27 套 / 432 用例（416 实跑 ok + 16 skip）**。此后**仓库 HEAD 是唯一权威实现**，
> 附录只是定稿快照：`tools/extract-doc-files.sh` 重抽取会用旧内容覆盖 HEAD，用前先对照 git diff。
> 附录中已同步的增量：log.sh 的 `log_env_proxy` errexit 修复与 net-rollback 诊断行、test_log.bats
> 新增 `t_log_env_proxy_empty_env_file_survives_errexit`、extract-doc-files.sh 的 `mkdir -p` 与快照
> 警示；**test_mock_kubeadm / debian_13 / rocky_9 / bats-helper 的 9.2 增量未回填附录**（以 HEAD 为准）。

## 0. 结论先行

### 0.1 三个目的对应的答案

| 目的 | 现状（§1） | 文档的答案 |
|---|---|---|
| 所有功能补日志，出了 error 能快速定位 | 函数体内 580 行吞掉输出；12 个改系统的函数一条日志都没有；下载/拉取的耗时、大小、速度一处都没记；失败现场只有 K8s 初始化链路在采 | 定位 error 要回答的 7 个问题（§3.1）→ 统一日志模块（§3.4）→ 15 个脚本逐个的必记事件表（§3.5）→ 可量化的完成标准（§3.11） |
| 遵循 POSIX，为了支持更多系统 | 要支持的系统全都有 bash；卡住的是 ID 白名单、写死的镜像源、不检查存在性的外部命令 | 先分清「更多系统」是哪几类（§2.1）→ 各自的真实阻碍（§2.2）→ POSIX 管哪一段（§2.3）→ 新系统接入步骤（§2.4）+ 基线规则（§2.5） |
| 测试不追求 100%，但关键路径不能少 | 420 个函数里 266 个没在用例里出现；NO_PROXY、kubeadm 编排零断言 | 按风险排序的覆盖策略（§4.1）+ 点名的三个套件逐条用例 + 发行版五套 + 日志套件。操作单（§3.12、§4.11）和完整文件（附录 A–C）都已写好并实跑 |

### 0.2 需要你确认的两件事

1. **「更多系统」的范围。** 文档按三类规划：RHEL 血统衍生版（EulerOS / openEuler / Amazon Linux / Anolis / BC-Linux / 麒麟 / UOS）、Deb 血统衍生版、其他家族（SUSE）——它们都预装 bash。如果你的目标还包括**没有 bash 的系统**（Alpine、busybox 环境、救援 shell），全量改成 `#!/bin/sh` 就要提前（§2.6），请告诉我。
2. **测试目录位置。** 建议放 `scripts/__tests__/`（§4.10）；要放仓库根的 `tests/` 也行，需要同步改 `run.sh` 和 AGENTS.md。

### 0.3 优先级

| 级别 | 事项 | 章节 | 理由 |
|---|---|---|---|
| **前置** | 先做升级维护手册第九节的落地顺序（9.2，P0 → P1）；每个动作配红测和日志接入点，手册侧建议再补 11 项 | §7 | 这批函数现在只有两条断言，先有用例再大改；升级链排在日志和测试之前 |
| **P0** | 日志底座一次做完：`log.sh` 规范源 + `die` 带位置 + 时间 + 落盘 + 吞错留痕，15 个脚本共用 | §3.4、§3.12 | 「所有功能补日志」的前提；底座做完，后面每个脚本只做接入 |
| **P0** | 改网络的两个脚本先接入（`setup-ip.sh`、`kvm-setup.sh` 的桥接）：真跑日志、变更台账、失败现场 | §3.5、§3.6、§3.9 | 风险最高，而现在过程日志最少 |
| **P0** | `test_network.bats` 三条红测并修复（§6-1、§6-2、§6-5） | §4.3 | 本次事故同款路径零覆盖 |
| **P1** | 其余改系统的脚本接入出网记录（路线 / 耗时 / 大小）与失败现场 | §3.7、§3.9 | 「拉得慢、走没走私服」这类问题下次直接看日志 |
| **P1** | precheck 从「配置存在性」升级到「生效结果」 | §3.10 | 预检没发现问题的直接原因 |
| **P1** | `test_mock_kubeadm.bats` | §4.4 | init / join / reset / cni 正常路径零断言 |
| **P1** | 能力探测代替 ID 白名单（先 openEuler）+ 外部命令依赖检查 | §2.4、§2.5 | 「支持更多系统」的实际入口 |
| **P2** | 可移植性基线：shebang 统一、`sh` 防呆补齐、门禁收紧到 warning | §2.5 | 便宜、无行为风险 |
| **P2** | `test_idempotent.bats` + `[STATUS]` 打标推广 | §4.5 | 依赖 ROADMAP 近期项 2 |
| **P2** | `test_log.bats`、`test_portability.bats`、发行版五套、awk 双跑、覆盖率报表 | §4.6–§4.9 | 底座稳定后铺开 |
| **P2** | 其余脚本逐个补测 | §4.8 | 按「改到哪个补哪个」推进 |

### 0.4 怎么用这份文档（上手路径）

附录里的文件不是伪代码：每一份都在一份临时副本里按 §3.12 的步骤接入并跑过全量回归（结果见 §5.1）。上手按这个顺序：

1. **先做 §3.12（底座接入操作单，共 12 步）**。每一步写明改哪个文件、改成什么样、跑什么命令验证。
2. **文件直接从附录落盘**：附录 A 是日志底座（`log.sh`、`embed-modules.sh`、`log-gaps.sh`），附录 B 是测试助手增补，附录 C 是 10 个新套件。代码块首行标了仓库相对路径（```` ```bash path=<路径> ````）：标了「追加」的接在原文件末尾，其余都是新文件。
3. **再做 §4.11（测试侧操作单）**：落盘套件、生成棘轮基线、跑全量、重建 GUI。
4. 之后每个脚本按 §3.13 的清单补日志、按 §4.8 补测试——改到哪个补哪个。

本次写好并实跑过的内容：3 个工具文件 + 测试助手增补 + 10 个新套件（128 条用例，其中 27 条是标了 `skip` 的规格或红测，各自注明了前置条件）。新测试顺手抓出 5 个真缺陷，修法都在 §3.12 里：§6-1、§6-2、§6-5（代理 / NO_PROXY）、§6-17（flannel 镜像改写漏了一代名字）、§6-18（升级链路两处，`upgrade-*` 动作现在一个都跑不通）。

## 1. 现状盘点

计数来自对「去掉注释后的行」做扫描，属量级数据；行号以当前工作区为准。

### 1.1 测试：数量不少，关键路径是空的

17 套 / 282 用例。「未出现」= 函数名在对应套件里一次都没出现（可能被上层函数间接执行到，但没有直接断言）。

| 脚本 | 行数 | 函数 | 用例 | 未出现 | 脚本 | 行数 | 函数 | 用例 | 未出现 |
|---|---:|---:|---:|---:|---|---:|---:|---:|---:|
| k8s-ops.sh | 1231 | 47 | 21 | **33** | setup-registry.sh | 444 | 22 | 13 | **19** |
| setup-rhel.sh | 1832 | 54 | 28 | **39** | setup-proxy.sh | 346 | 12 | 9 | 5 |
| setup-deb.sh | 1967 | 53 | 32 | **37** | setup-time.sh | 342 | 17 | 11 | 6 |
| kvm-setup.sh | 2693 | 88 | 46 | **36** | push-images.sh | 206 | 5 | 11 | 4 |
| setup-ip.sh | 856 | 37 | 14 | 19 | gen-images.sh | 143 | 5 | 9 | 4 |
| setup-registry-client.sh | 812 | 31 | 31 | **24** | check-images.sh | 113 | 5 | 8 | 2 |
| sync-images.sh | 481 | 19 | 17 | **17** | import-images.sh | 660 | 15 | 11 | **13** |
| | | | | | export-images.sh | 635 | 10 | 12 | **8** |

合计 420 个函数，154 个在用例里出现过，266 个没有。「未出现」里包含 `die`、`usage` 这类不值得单测的，也包含下面这些必须测的。

**冒烟测试的 NO_PROXY 确实零覆盖，证据链：**

1. `setup_kube`（`k8s-ops.sh:106`）在 109 行遇到 `KUBECONFIG` 已设就 `return 0`，115–116 行的 NO_PROXY 导出排在它后面。
2. `k8s-ops.bats` 里凡是能过 `setup_kube` 的用例都 `export KUBECONFIG=…`（:79、:174、:219）——测试环境下这两行从不执行。
3. `smoke_image_source` 读 `/etc/environment` 的分支：用例一律 `ENV_PROXY_FILE="$TMP_DIR/no-env"`（:305、:326），「有代理」「缺 RFC1918 告警」等分支没跑过。
4. `export_kube_noproxy`（`common.sh:512` → `setup-deb.sh:596` / `setup-rhel.sh:601`）在三套用例里零出现。
5. 全仓对 NO_PROXY **值**的断言只有两处：`setup-proxy.bats:48`（写进 `/etc/environment` 的内容）、`setup-registry.bats:121`（registry 容器的 `-e NO_PROXY`）。

**kubeadm 编排同样只有反向用例**：`do_init` 在两套套件里各只被调一次，测的是「已有集群状态时拒绝 init」（`setup-deb.bats:658`、`setup-rhel.bats:508`）；`do_cni`、`do_join`、`do_reset` 在 deb/rhel/k8s-ops 三套用例里零出现。

### 1.2 日志：能打印结果，但回答不了「卡在哪、为什么失败」

| 指标 | 数值 |
|---|---|
| 吞掉输出的行（`2>/dev/null`、`>/dev/null 2>&1`，函数体内） | 580 行：kvm-setup 155、setup-deb 94、setup-rhel 92、k8s-ops 66、setup-ip 46、setup-time 27、setup-registry-client 21、export-images 16、setup-registry 15、sync-images 12、setup-proxy 11、gen-images 9、push-images 7、import-images 6、check-images 3 |
| 其中输出全丢（`>/dev/null 2>&1`） | 268 行 |
| `\|\| true` | 327 行 |
| **改了系统却一条日志都没有的函数** | 12 个（读代码逐个确认）：`setup-ip.sh` 的 `backend_nmcli`、`backend_netplan`、`backend_ifupdown`、`net_guard_cancel`；`kvm-setup.sh` 的 `_bridge_nmcli_apply`、`_unbridge_nmcli_apply`、`_unbridge_netplan_apply`、`net_guard_applied`、`net_guard_cancel`；`k8s-ops.sh` 的 `install_k8s_pkgs`、`smoke_prepull`、`smoke_cleanup` |
| **记录耗时 / 字节数 / 速度的地方** | 耗时只有 `run_with_heartbeat` 的 still running 行（deb.sh:87）；字节数、速度为 0——`curl -w` 13 处全部只取 `%{http_code}` |
| **失败时自动采集现场的脚本** | 3 个（setup-deb、setup-rhel、k8s-ops），都在 K8s 初始化链路 |
| 带时间戳的日志行 | 0（脚本侧没有；GUI 的 `LogLine` 也只有 `level/raw/clean`，`app.rs:36-40`） |
| 落盘 | 只有 4 个镜像批量脚本写自己的 `.log`（只记自己的 echo 行）；其余 11 个脚本不落盘 |
| `die` | 316 处调用，**不带文件名/行号/函数名**（`common.sh:24`、`k8s-ops.sh:67`） |
| 裸 `echo "[info] …"` / `[ok]` / `[warn]` / `[FAIL\|ERROR]` | 53 / 175 / 69 / 53 行 |

上表是盘点时的人工计数。§3.11 起改用 `tools/log-gaps.sh` 的口径（自动扫描、可复现）：部分吞 596、全丢 268、`|| true` 325——和手工计数相差 ±10 以内，是正则边界（注释行、heredoc）造成的，以后以工具为准。

两个具体的例子：

- **真跑的日志比 dry-run 少。** `setup-ip.sh` 的 `run`、`write_file`、`move_to_backup`（:123-152）只在 dry-run 时打印「要执行什么命令、要写什么内容、要移走哪个文件」；真跑时一条都不打印（15 处 `run`、5 处 `write_file` 全部静默）。事后想复盘「到底改了哪个连接、移走了哪些 netplan 文件」，只有 dry-run 能看到。
- **改桥接的过程不在日志里。** `kvm-setup.sh` 的调用方会打印「要把网卡挪到网桥上」和最后的结果（`_bridge_nmcli`，:1612-1668），但中间真正执行的 apply 函数没有逐步日志，nmcli 自己的输出落在 `apply.log`，而这个文件每次运行都被覆盖（:1066）。

日志助手的写法有四种，同一件事四种拼法：

| 写法 | 脚本 | 例子 |
|---|---|---|
| `ok / warn / err` | gen-images、push-images、setup-registry、sync-images、setup-registry-client | `setup-registry.sh:117-119` |
| `log / warn / err / info` + `tee -a` | export-images、import-images | `export-images.sh:106-109` |
| `log / warn / err / info`，不落盘 | check-images | `check-images.sh:23-26` |
| 只有 `die` + `on_error`，其余裸 `echo` | k8s-ops、kvm-setup、setup-deb、setup-ip、setup-proxy、setup-rhel、setup-time | `k8s-ops.sh:67-81` |

`on_error` 能报出错的行号和命令，但只在 ERR trap 触发时生效——命令被当作条件判断时（`cmd || true`、`if cmd`、`cmd && …`）不触发，而这正是上面 327 处 `|| true` 所在的地方。

### 1.3 可移植性 / POSIX

| 项 | 现状 |
|---|---|
| 解释器 | 15 个全是 bash。用到的最高特性是 `&>>` 和 `shopt -s globstar`（bash 4.0 级）；没有 nameref、`${x@…}`、关联数组、`mapfile`。也就是说**最低 bash 4.0 就能跑**，bash 版本不是「更多系统」的障碍 |
| `dash -n` 能解析的脚本 | 只有 `setup-proxy.sh`、`setup-time.sh` 两个 |
| shebang | `#!/bin/bash` ×8、`#!/usr/bin/env bash` ×7（模板与生成物、net-guard 生成的内嵌脚本都已是后者） |
| `sh` 误调用防呆 | 8 个有（check-images / gen-images / import-images / export-images / push-images / setup-registry / setup-registry-client / sync-images，都是同一段 4 行），7 个没有（3 个生成物、`setup-ip.sh`、`k8s-ops.sh`、`setup-proxy.sh`、`setup-time.sh`） |
| bash 专有用法 | `[[` 185 行、`=~` 36 行、数组 `[@]` 69 行、`+=(` 41 行、`declare/local -a/-A` 16 处、`&>`/`\|&` 5 处 |
| `echo -e` | 12 处（check-images、export-images、import-images 各 4） |
| `set` 口径 | `set -Eeuo pipefail` ×7；`set -uo pipefail` ×5（gen-images、sync-images、setup-registry、push-images、setup-registry-client）；无 ×3（check-images、export-images、import-images）——AGENTS.md 笼统写的是「脚本用 `set -Eeuo pipefail`」 |
| **发行版识别** | `setup-rhel.sh` 的 `detect_distro` 是 5 个 ID 的白名单，其余一律 die（rhel.sh:75-77）；`setup-deb.sh` 靠 `ID_LIKE` 兜底（deb.sh:17-25）。版本门槛：RHEL ≥ 8 / Fedora ≥ 39（rhel.sh:79-85）、Debian ≥ 11（deb.sh:28-32） |
| **外部命令存在性** | 多数脚本对核心命令不做检查，缺了只会得到一句 `command not found`（清单见 §2.5 P15） |
| `LC_ALL=C` | 只有 4 个脚本用了；12 处 `sort` 没加 |
| awk | 没有用到 gawk 专有构造（好事）；但测试机只装了 mawk，RHEL 家族的 gawk 从没跑过 |
| ShellCheck | 门禁只拦 error（`tools/shellcheck.sh:25`），AGENTS.md 说的「新增告警为回归」没有机制保证；info 级 231 条里 SC2015（`A && B \|\| C`）43 处、SC2086（未加引号）24 处 |
| GUI 侧 | 内联命令粗扫未见 bash 专有写法，多段命令已显式 `bash -c` / `sh -c`；提权依赖 `sudo -S -E`（`schema.rs:341`），`-E` 在关闭 `setenv` 的 sudoers 上会被拒，各云镜像默认值不同（待核实） |

## 2. 第 0 项：遵循 POSIX 规范——目标是支持更多系统

### 2.1 「更多系统」是哪些

依据 `docs/云主机接入说明.md` 的三层表（:19-48）和 `kvm-setup.sh:14` 的范围声明：

| 类别 | 系统 | 现状 | 有 bash |
|---|---|---|---|
| ① 已支持 | Ubuntu、Debian、Mint、Pop!_OS；Rocky、AlmaLinux、RHEL、CentOS、Fedora ≥ 39 | 装机全流程可用 | 有 |
| ② RHEL 血统衍生版 | EulerOS、openEuler、Amazon Linux 2 / 2023、Anolis、BC-Linux、麒麟、UOS、TencentOS | GUI 能识别家族，脚本 `detect_distro` 直接 die | 有 |
| ③ Deb 血统衍生版 | deepin、openKylin 等 | 多数能靠 `ID_LIKE` 归入 deb，但后续逻辑按 Ubuntu / Debian 写死，未验证 | 有 |
| ④ 其他家族 | openSUSE / SLES、Arch | 没有对应脚本；`kvm-setup.sh:14` 明确不在范围 | 有 |
| ⑤ 无 bash 或非 systemd | Alpine、busybox 环境、救援 shell、容器 | 完全不可达 | **没有** |

### 2.2 每类系统的真实阻碍

| 系统 | 阻碍 | 位置 | 与 POSIX 有关？ |
|---|---|---|---|
| ② RHEL 血统衍生版 | `detect_distro` 只放行 5 个 ID | rhel.sh:75-77 | 否 |
| | 换源只认 Rocky / AlmaLinux / Fedora 的 repo 文件 | rhel.sh:120-190 | 否 |
| | docker-ce 仓库地址按 `centos` 拼 | rhel.sh:203-212 | 否 |
| | Amazon Linux 2 是 yum + bash 4.2，2023 是 dnf5；版本门槛写死「≥ 8」 | rhel.sh:19-28、:79-85 | 否（bash 4.2 满足 §1.3 的底线） |
| | 各家云镜像的 sudoers 默认值不同（`-E`、`secure_path`、老系统的 `requiretty`） | GUI `wrap_final`，schema.rs:334-346 | 否 |
| ③ Deb 血统衍生版 | 没有 `VERSION_CODENAME` 就 die；镜像站未必有该发行版的仓库 | deb.sh:26-27、:144-245 | 否 |
| ④ SUSE / Arch | 包名、服务名、防火墙、仓库格式全不同 | 无对应脚本 | 否 |
| ⑤ 无 bash | dash / ash 连解析都过不了 | 13 / 15 个脚本 | **是** |

### 2.3 POSIX 管哪一段

**能解决的（对 ①–④ 也成立）：**

1. **环境里没有 bash、或 bash 不在 `/bin`。** 统一 `#!/usr/bin/env bash` + `sh` 误调用防呆，把「有人用 `sh` 跑」变成非问题。
2. **外部命令的差异。** awk 有 mawk / gawk / busybox 三种实现，核心工具在 busybox 下选项也不同——这是真正的跨系统问题，靠「只用 POSIX 子集 + 依赖检查 + 双实现测试」解决，和脚本是 bash 还是 sh 无关。
3. **将来真要支持 ⑤ 时不用推倒重来。** 新代码默认 POSIX 写法，bash 特性按例外登记，存量不回改。

**不能解决的：** ID 白名单、镜像源、包名、服务名、sudoers——这些才是「支持更多系统」的实际工作量，与 POSIX 语法无关。

所以 POSIX 是保险，不是主力；主力是下面这条。

### 2.4 支持一个新系统的标准步骤

`kvm-setup.sh` 已经示范了做法：**判定一律看机器上真实存在的命令，不按 os-release 的 ID 查表**（kvm-common.sh:40-43），国产衍生版的 ID 大小写、`ID_LIKE` 分隔符再乱也天然覆盖。把它推广成标准步骤：

1. **夹具先行**：把真机 `/etc/os-release` 放进对应发行版套件（§4.7），第一条用例断言 `detect_distro` 的结果——此时是红的。
2. **识别改成能力探测**：包管理器 + 代际（apt / dnf4 / dnf5 / yum）决定分支；ID 只用于日志显示和镜像站选择。
3. **镜像源按「家族 + 版本」选**，不按 ID 写死；国内镜像站没有该发行版时明确跳过换源并说明。
4. **外部仓库给映射表**：docker-ce、kubernetes 的仓库路径按发行版列出；没有官方路径时明确报错并指向离线方案。
5. **补依赖检查**：该系统默认缺失的命令进 `need_cmd` 清单（§2.5 P15），报错里给出这个家族的安装命令。
6. **体检加一项**：`sudo -n -E true`，确认 `-E` 被允许。
7. **回归**：`gen-setup.sh` → `gen-parity` → 发行版套件 → WSL 全量 → 重建 GUI。
8. **回填**：`docs/云主机接入说明.md` 的表格、`docs/脚本升级日程与版本兼容台账.md`；真机（或虚拟机快照）验证一次，记下 `os-release`、包名、服务名。

### 2.5 可移植性基线规则

| # | 规则 | 现状 | 动作 | 验收 |
|---|---|---|---|---|
| P1 | shebang 统一 `#!/usr/bin/env bash` | 8 / 7 两种 | 只改 8 个独立脚本 | 静态用例：15 个首行一致 |
| P2 | `sh` 误调用防呆 | 7 个脚本没有（3 个生成物 + `setup-ip.sh`、`k8s-ops.sh`、`setup-proxy.sh`、`setup-time.sh`） | 3 个模板 shebang 之后、4 个独立脚本同样位置插入同一段（见下；现有 8 处的段落就是它） | `dash scripts/<x>.sh --help` 输出用法而非语法错误（`t_port_reexec_under_dash` 现在覆盖有 `--help` 且无副作用的 4 个脚本，补齐防呆段后把其余的加进来）；parity：15 处逐字一致（`t_port_sh_guard_parity`，落地前 `skip`） |
| P3 | 输出用 `printf`，不用 `echo -e` / `echo -n` | `echo -e` 12 处 | 颜色用 `printf '%b'`，消息用 `printf '%s'`：`printf '%b[OK] %s%b\n' "$GREEN" "$1" "$NC"`。顺带解决消息里的 `\n`、`\t` 被当转义的问题 | 静态用例：计数为 0 |
| P4 | 颜色只在终端输出 | check-images / export-images / import-images 无条件输出 ANSI（GUI 靠 `strip_ansi` 兜底） | 统一成 `push-images.sh:44-48` 的写法（`[ -t 1 ]` 判定） | 日志文件里无 ESC 字符 |
| P5 | 解析命令输出的管道加 `LC_ALL=C` | 12 处 `sort` 未加 | 逐处补（dnf 版本解析已经这么做的保持） | review + 静态用例 |
| P6 | awk 只用 POSIX 子集 | 已满足 | 写入 AGENTS.md；测试机补 gawk 双跑（§4.9 I2） | mawk、gawk 双跑全绿 |
| P7 | GNU 扩展走白名单 | 在用：`sed -i` / `-E`、`grep -E -o -m1`、`mktemp -d`、`timeout`、`readlink -f`、`stat -c`、`cp -a`、`date -d` | 白名单写入 AGENTS.md；白名单外的新命令需登记并说明 | — |
| P8 | 可选命令必须有降级分支 | `timeout`、`jq`/`python3`、`skopeo` 有检测 | 新增可选命令照此办理 | 对应用例 |
| P9 | 早退管道 | 约 45 处 `\| head -n1` / `awk … exit`，多数上游是 `nmcli -g …`（输出一行，实际无风险） | 属约定对齐、风险都低，顺手改 4 处：`common.sh:542`（`crictl ps -a`，行数最多，优先）、`k8s-ops.sh:137`、`:155`、`:964` | 静态用例 + 白名单 |
| P10 | 新代码默认 POSIX | 无约定 | 新增 `tools/bashisms.sh` 按 §1.3 的模式计数，与 `tools/posix-baseline.txt` 比对，只减不增 | 棘轮进 `run.sh` |
| P11 | ShellCheck 门禁与文档一致 | 只拦 error | `--severity=error` 改 `--severity=warning` | 新增 warning 当场红 |
| P12 | `set` 口径写清例外 | 文档与代码不一致 | AGENTS.md 注明：批量镜像脚本靠 FAILED 计数 + 汇总行判定，不用 `-e` | — |
| P13 | info 级三类人工复核 | SC2015 43 处、SC2086 24 处、SC2012 10 处 | SC2015 逐处确认 `C` 分支是否真的要在 `B` 失败时执行（审查报告里 selftest.rs 出过同类 bug）；SC2086 有意为之的加 disable 说明 | 复核清单清零 |
| P14 | **bash 版本底线定为 4.0** | 现状满足（最高只用到 4.0 级特性） | 写入 AGENTS.md；新代码不得使用 4.2+ 的特性，除非带回退（例：日志模块的 `printf '%(…)T'` 已带回退） | 静态用例：nameref、`${x@…}`、关联数组、`mapfile` 计数不高于基线 |
| P15 | **外部命令先检查再用** | 缺失清单见下表 | 每个外部命令首次使用前 `command -v`，缺失时报错给出所在家族的安装命令（照 `kvm-setup.sh` 的 `need_cmd`） | 静态用例：被调用命令要么有检查，要么在白名单 |

P15 的缺失清单（近似扫描，awk / sed / tar 这类基础工具未列）：

| 脚本 | 用到但没检查存在性的命令 |
|---|---|
| kvm-setup.sh | virt-install、virt-clone、systemctl、ip、getent、curl、setsid、systemd-run、pkill |
| setup-deb.sh / setup-rhel.sh | getent、curl、kubelet、docker |
| k8s-ops.sh | systemctl、journalctl、curl、kubelet、pgrep |
| setup-registry-client.sh | journalctl、kubeadm、kubelet |
| setup-proxy.sh | systemctl、curl、wget、timeout |
| setup-ip.sh | ip、setsid、systemd-run |
| 镜像脚本 | curl、realpath |

P2 的防呆段（与现有 8 处一致——`sync-images.sh` 那份的注释措辞略有不同，以 `check-images.sh` 的为准；必须排在任何 bash 专有语法之前）：

```bash
# 防呆：用 sh 调用时（Ubuntu 的 sh 是 dash，不支持数组/shopt 等）自动改用 bash 重跑
if [ -z "${BASH_VERSION:-}" ]; then
  exec bash "$0" "$@"
fi
```

对应的静态用例在 `test_portability.bats`（附录 C.5，已实跑）：今天就绿的 `t_port_bash_floor_40`、`t_port_sh_guard_shape`、`t_port_reexec_under_dash`、`t_port_lf_only`，棘轮 `t_port_echo_flags_ratchet`；规则落地前先 `skip` 的红测 `t_port_shebang_parity`（P1）、`t_port_sh_guard_parity`（P2）、`t_port_deps_checked`（P15）等 7 条。

新代码写法对照（P10 的执行依据；现有 bash 写法不要求回改）：

| 场景 | bash 写法 | 新代码默认写法 |
|---|---|---|
| 终端判断 | `[[ -t 0 ]]` | `[ -t 0 ]` |
| 通配匹配 | `[[ $s == *"$sub"* ]]` | `case $s in *"$sub"*) … ;; esac` |
| 字符类判断 | `[[ $x =~ ^[0-9]+$ ]]` | `case $x in ''\|*[!0-9]*) 不匹配 ;; *) 匹配 ;; esac` |
| 提示输入 | `read -r -p "msg" var` | `printf '%s' "msg"; read -r var` |
| 格式化到变量 | `printf -v var …` | `var=$(printf …)` |
| 小写化 | `${x,,}` | `printf '%s\n' "$x" \| tr '[:upper:]' '[:lower:]'` |
| 流合并 | `cmd &> file`、`a \|& b` | `cmd > file 2>&1`、`a 2>&1 \| b` |
| 转义字符串 | `$'\033[…m'` | `printf '\033[…m'` |
| 引入文件 | `source f` | `. f` |
| 命令列表 | 数组 | 位置参数 `set --`；参数可能含空格时仍用数组，并在注释里写明 |
| 局部变量 | `local x` | 保留（`local` 不是 POSIX，但 dash / ash / busybox 都支持） |

### 2.6 如果目标里确实有「没有 bash 的系统」

那才需要全量改成 `#!/bin/sh`。代价（按 §1.3 的计数）：`[[` 185 行改 `case` / `[ ]`，其中 `=~` 36 行要换 `grep` / `expr`；数组 69 行 + `+=( 41 行改位置参数，带空格参数要重新设计；`read -r -p` 改 `printf` + `read`；`BASH_SOURCE` 守卫、`declare -f` 比对、`lib.sh` 的 `command` 覆盖要重做测试设施；`set -Eeuo pipefail` + ERR trap 换成显式 `|| die`。而且这类系统多半也没有 systemd / apt / dnf，装机链本来就跑不了，实际可用的只有只读的诊断类命令。
建议路径：先做完 §2.5，再挑最小、dash 已能解析的 `setup-time.sh` 做试点，验证「ERR trap 的替代方案」可接受后再决定要不要推广。

## 3. 第 1 项：补日志——目标是出了 error 能快速定位

原则：**单机系统，日志放开记**——文件里什么都有，终端保持现状。

### 3.1 定位一个 error 要回答的 7 个问题

| # | 要回答的问题 | 需要的日志 | 现状 |
|---|---|---|---|
| 1 | 什么时候出的错、卡了多久 | 每行相对时间、每步耗时 | 没有；只有 still running 心跳（deb.sh:87） |
| 2 | 在哪个函数、哪一行 | `die` 带「函数名:文件:行」 | `die` 不带；`on_error` 带，但条件化上下文里不触发 |
| 3 | 脚本改了什么（回滚、复现都要用） | 变更台账：写了哪个文件、备份在哪、重启了哪个服务、装了什么包 | 备份逻辑各写各的，真跑时不打印（§1.2） |
| 4 | 出网走的哪条路、多快 | 下载/拉取的目标、路线（直连 / 代理 / 哪个 mirror）、HTTP 码、字节数、耗时、速度 | 只有冒烟的 `smoke_image_source`；`curl -w` 只取 HTTP 码 |
| 5 | 失败的直接原因 | 被吞命令的 stderr 尾部 + 退出码 | 580 行吞输出 |
| 6 | 当时的环境 | 发行版、内核、相关版本、代理四个来源、网络后端、是否 dry-run | precheck 有一部分，不落盘 |
| 7 | 出错时系统长什么样 | 现场块：相关服务日志、状态快照 | 只有 K8s 初始化链路有 |

### 3.2 用那次冒烟问题对照

「感觉 hello 的镜像拉得慢，想确认走没走私服」——要回答的是第 1 和第 4 个问题。当时的日志里没有耗时（分不清是拉镜像慢还是等 Pod 就绪慢），也没有路线（不知道 containerd 试了哪些 host）。`smoke_image_source` 补的是第 4 项的一部分（host 顺序），所以一加就发现了。

按这 7 项对照，该推广的不是「给冒烟多打几行」，而是：**每个出网动作都记路线、耗时、大小**（§3.7），**每个改系统的动作都进台账**（§3.6），**每个脚本失败都自动留现场**（§3.9）。

### 3.3 红线：终端输出契约不能变

GUI 从终端输出里解析这些内容，日志改造不能碰：

- `[STATUS] ok|changed|skipped|failed`：`parse_status_marker` 用 `strip_prefix`，**必须行首**（`history.rs:52-65`）。
- 定界块 `---OSIDS---`、`---VMINV---`、`---END---`、`---RESULT-BEGIN---` 等，`---END---` 缺失即判截断。
- 级别分类里有行首匹配：`[FAIL`、`[OK`、`==`、`[dry-run]`、`error:`（`util.rs:331-350`）。

所以**时间戳只进文件，不加在终端行首**；新增的汇总行（`[info] log: <.log 路径> (events: <.evt 路径>)`）不用 `[STATUS]` 前缀。另外写文件对 SSH 通道不可见，不能替代 `run_with_heartbeat` 的心跳。

### 3.4 设计：统一日志模块

分发方式照搬 `retry.sh`：新增规范源 `tools/script-src/log.sh`（全文见附录 A.1），内嵌进 15 个脚本，parity 用例逐字比对。15 个脚本共用一个底座，各脚本只做接入（§3.12）。下面是落地后的接口，和代码逐项对应：

| 接口 | 作用 | 终端 | 事件文件（`.evt`） |
|---|---|---|---|
| `log_init [名称]` | 放在 `main()` 第一行：建本次的 `.log` / `.evt`、写环境头、挂 EXIT trap（结论行 + 清理钩子） | 结束时多一行 `[info] log: <.log 路径> (events: <.evt 路径>)` | 新建两个文件 |
| `log_info` / `log_ok` / `log_warn` / `log_error <消息>` | 与现在的 `echo "[info] …"` 等价 | 原样 | 多一行带相对秒数的事件 |
| `log_cmd <标签> <命令…>` | 命令前台直跑（输出实时到终端，可 Ctrl-C）；外层记起止、耗时；静默过久打心跳；失败打 `[warn]` 并**原样返回退出码**（`set -e` 下与直跑一样中止脚本） | 命令自己的输出 + 心跳 / 告警 | `run  [标签] 命令行`、`done [标签] rc=N 耗时s` |
| `log_try <标签> <命令…>` | 替代「失败会影响后续」的 `cmd \|\| true`：不中止，但终端 `[warn]` 带原因 | `[warn] <标签> failed (exit=N, Ns) - continuing` | 同上（`try` / `done`） |
| `log_probe <标签> <命令…>` | 替代条件里的 `cmd >/dev/null 2>&1`：终端安静，退出码透传，命令 / 输出 / 退出码进文件 | 无 | `probe [标签] rc=N :: 命令行` + 输出（缩进、超过 4000 字符截断） |
| `log_swallow <标签> <命令…>` | 替代 `cmd >/dev/null 2>&1 \|\| true`：终端安静，退出码归零 | 无 | 同 `log_probe` |
| `log_net <标签> <命令…>` | 出网命令：先记一行代理路线，再 `log_cmd` | 同 `log_cmd` | `proxy [标签] session: … \| file(/etc/environment): …` + `run` / `done` |
| `log_env_proxy <用途>` | 代理诊断块（§3.8 的前两个来源） | 无 | 一行 |
| `log_chg <动作> <对象> [结果]` | 变更台账（§3.6） | `[chg] 动作 对象 -> 结果` | 事件 + 跨次台账 `LOG_DIR/changes.log` |
| `log_diag_register <领域…>` | 登记失败现场要采的领域：`network` / `kvm` / `containerd` / `k8s` / `docker` / `registry` / `time` / `net` | — | — |
| `log_diag <领域>` | 手工采一次现场（清单里每条命令 10 秒超时） | 无 | `--- diag(领域) begin ---` … `end ---` |
| `log_on_die "$@"`、`log_on_error "$rc" "$cmd" "$line"` | `die` / `on_error` 里的钩子：记「谁在哪一行 die」并自动采现场 | 采现场时每个领域一行 `[info] diag: collecting …` | `die  <消息> (at 调用函数-文件:行)`、`abort rc=N at line N :: 命令` |
| `log_at_exit <函数名>…` | 登记退出时的清理函数。**脚本不要再挂自己的 EXIT trap**（会盖掉 `log_init` 的收尾） | — | — |

要点（和最初的设想不同、按实跑结果订正的地方用**粗体**标出）：

- **文件布局**：`$LOG_DIR/<脚本名>/<YYYYmmdd-HHMMSS>-<pid>.log`（全量抄送）和同名 `.evt`（带时间的事件）；`LOG_DIR/changes.log` 是跨次台账。默认 `LOG_DIR=/var/log/linux-setup`；**设为空值 = 不落盘**；不是 root、目录建不出来时静默不落盘，终端不受影响（`t_log_disabled_without_log_dir`）。两个文件权限 600。
- **全量抄送的做法**：`log_init` 里 `exec > >(tee -a "$LOG_FILE") 2>&1`。GUI 走 PTY，stdout / stderr 本来就合流，所以终端看到的和文件里的逐字一样（`t_log_transcript_captures_terminal_verbatim`）。代价是抄送文件里会有脚本自己打印的敏感内容（§3.14），`LOG_TEE=0` 可以只留事件。
- **与现有 trap 的关系**：脚本挂的是 ERR trap，没有 EXIT trap——**除了两处清理用的**：`export-images.sh:388`（顶层）和 `gen-images.sh:51`（`main` 里）。它们都排在 `log_init` 之后执行，会把收尾 trap 盖掉，接入时改成 `log_at_exit` 登记（§3.12 第 7 步；`t_log_no_exit_trap_outside_module` 守着）。net-guard 等待期间的 INT trap 不受影响；它生成的还原脚本里的 `trap … EXIT` 是在独立进程里跑的，也不用动。管道和 `( )` 子 shell 会继承 EXIT trap，`_log_exit` 用 `BASHPID` 守卫，只在 `log_init` 所在的 shell 里收尾（`t_log_pipeline_subshells_have_no_side_effects`）。
- **文件行格式**：`2026-12-26 15:04:11 [+16s] done  [apt-get update] rc=0 12s`。相对时间回答「卡在哪」。时间戳只进文件，由 `date '+%F %T'` 产生，**不依赖 bash 4.2 的 `printf %(…)T`**——底座本身守着 §2.5 P14 的 4.0 底线（`t_port_bash_floor_40` 扫的就是这个）。
- **心跳**：`log_cmd` 起一个后台子 shell 盯抄送文件的大小，`HEARTBEAT_INTERVAL` 秒没有增长就打 `[info] still running: <标签> (Ns without output)`；默认 60 秒，deb 家族原有的 `HEARTBEAT_INTERVAL=6` 对它同样生效，`0` = 关。命令结束就停掉，父进程没了它自己退出。**心跳依赖抄送文件**，`LOG_TEE=0` 时没有心跳——要心跳的命令别关抄送（`t_log_cmd_heartbeat_when_silent`）。
- **文件内容比终端多**：环境头（脚本名 / 版本 / bash / 日期 / 主机 / 发行版 / 内核 / uid / sudo_user / 命令行 / 会话代理）、被吞命令的完整输出、每条包装命令的命令行与耗时、现场块。`TRACE=1` = `set -x` 只写事件文件，终端不变（`t_log_trace_goes_to_event_file_only`）。
- **`|| true` 分三类**，§3.11 的棘轮按这个口径计：纯探测 → `log_probe` / `log_swallow`；清理类 → `log_swallow`；影响后续成败的（预拉镜像、addon 补齐、`kubectl run/wait`）→ `log_try`，或干脆不吞、终端 `[warn]` 带原因尾部（§3.12 第 8 步的冒烟预拉就是这一类）。
- **`die` 带位置**：终端文案不变（红线 §3.3），位置只进文件：`die  kubeadm not found (at do_init-deb.sh:721)`。`on_error` 同理：`abort rc=2 at line 1721 :: kubeadm init …`。
- **脱敏** `_log_mask`：sed 过滤器，只作用于写文件。URL 里的密码 `://user:pass@` → `://user:***@`；`--password=` / `--pass=` / `--token=` / `--secret=` 的值 → `***`；含 `__SECRET__` 的整行只留占位（`t_log_masks_credentials`）。
- **轮转**：每个脚本保留最近 `LOG_KEEP=30` 次运行，`.log` / `.evt` 成对删（`t_log_rotation_keeps_newest_runs`）。
- **测试可控**：`LOG_DIR="$TMP_DIR/logs"`；空值不落盘。

### 3.5 全部 15 个脚本的补日志清单

每个脚本接入时对照这张表勾完为止。「必记事件」是出错后定位必须用到的，不是全部输出。「现在的缺口」里的吞输出数是盘点时的人工计数，逐脚本的准确读数以 §3.11 的 `log-gaps.sh` 表为准；函数级的接入清单在 §3.13。

| 脚本 | 必须留痕的事件 | 现在的缺口 |
|---|---|---|
| **setup-ip.sh** | 识别到的后端与网卡原状态；每条 `nmcli` / `netplan` 命令及其作用到的连接；写 / 移走的每个文件及备份路径；回滚定时器的 armed / confirmed / fired；回滚时执行的每条还原命令 | 吞输出 46；三个后端函数真跑时没有过程日志（§3.6） |
| **kvm-setup.sh** | 桥接 / 解桥每一步（新建 / 修改的连接名与 UUID、con down / up 的顺序）；云镜像下载的 URL、路线、大小、速度、耗时；`virt-install` 完整命令行（密码打码）；每个 `virsh` 变更操作及返回码；osdb 更新的来源与版本 | 吞输出 155（最多）；apply 函数体无日志；`apply.log` 每次覆盖（:1066）；`do_osdb_update` 17 处、`do_unbridge` 13 处 |
| **setup-deb.sh / setup-rhel.sh** | 每个写入的配置文件及备份；apt / dnf 每次装的包与版本；containerd 配置走了哪个分支（1.x / 2.x、`config_path`、迁移了哪些 mirror）；pause 预拉的结果、耗时、来源；`kubeadm init` 完整参数；CNI 清单的来源与改写结果 | 吞输出 94 / 92；`do_precheck` 一个函数 26 处；`ensure_containerd` 6 / 7 |
| **k8s-ops.sh** | 每条 kubectl / kubeadm 子命令及返回码；冒烟五步各自耗时；镜像来源与预拉结果；etcd 备份 / 恢复的每一步；升级的版本序列 | 吞输出 66；`do_smoke_test` 13、`do_etcd_restore` 7；`smoke_cleanup`、`smoke_prepull` 无日志 |
| **setup-proxy.sh** | 写入的每个文件（打码后）的前后差异；apt / dnf 代理是否生效；守护进程重启前后的实际代理环境；`test` 每步的结果与耗时 | 吞输出 11；`do_apply` 写 3 个文件只有 `[ok]` 行，没有内容差异 |
| **setup-time.sh** | 时区 / 服务器配置的前后值；chrony 是否新装；重启原因；同步等待的轮次与耗时 | 吞输出 27；`do_status` 8 |
| **setup-registry.sh** | 容器启动参数（镜像、端口、挂载、代理）；镜像是本地已有还是拉的、从哪拉；健康探测每轮的结果 | 吞输出 15 |
| **setup-registry-client.sh** | 写入的每份配置（daemon.json、hosts.toml、k8s registry 配置）的前后差异；探测到的私服候选与择优结果；重启了哪些服务 | 吞输出 21；`probe_registry` 6 |
| **sync-images.sh** | 每个镜像：来源、去向、路线、大小、耗时、结果；补拉走的是哪个代理 | 吞输出 12；`ensure_skopeo` 5 |
| **export / import / push / gen / check-images** | 每个镜像 / 每个文件的大小、耗时、结果；校验和比对结果；失败计数明细 | 吞输出 16 / 6 / 7 / 9 / 3；`run_export` 9 |

### 3.6 真跑的日志不能比 dry-run 少

`setup-ip.sh` 已经把「将要做的事」写得很清楚——只是只在 dry-run 打印（:123-152）。改法就一句话：**dry-run 打印「将要做」，真跑打印「做了」加结果**，两种输出同一个格式，只靠前缀区分：

```
[dry-run] nmcli connection modify ens18 ipv4.method manual ipv4.addresses 192.168.1.100/24 …
[chg] nmcli connection modify ens18 ipv4.addresses 192.168.1.100/24 … -> ok (uuid 0f3c…)
[chg] write /etc/netplan/99-static-ip.yaml (24 lines; backup: none) 
[chg] move /etc/netplan/50-cloud-init.yaml -> /var/backups/setup-ip/20261225-194001/
[chg] restart systemd-networkd -> ok (0.4s)
```

- 这就是 `log_chg`：每个变更动作一行，终端和文件都打；文件里另存写入文件的完整内容。
- 台账跨次运行追加（`LOG_DIR/changes.log`），事后能直接回答「这个脚本在这台机器上改过什么、备份在哪」——回滚和复现都靠它。
- 各脚本已有的备份逻辑（`setup-proxy.sh` 的 `BACKUP_DIR`、`setup-ip.sh` 的 `move_to_backup`、pki 备份等）不重写，只在备份处补一行 `log_chg`。
- 落地顺序：`kvm-setup.sh` 的桥接 apply / restore 函数体补逐步日志（六个函数）；`setup-ip.sh` 的日志加在**调用点**——`run` / `write_file` / `move_to_backup` 是 net-guard 的导出原语，不能动（§3.13、§6-21）。

### 3.7 出网与镜像拉取：统一记路线、耗时、大小

每个出网动作一行，慢的额外告警：

```
[info] out(net) ctr images pull docker.io/library/nginx:1.31-alpine
       route=mirror http://192.168.40.9:5001 (hosts.toml)  size=21.3MB  time=95s  speed=224KB/s  rc=0
[warn] out(net) slow: took 95s (threshold 30s) - check mirror/proxy: bash k8s-ops.sh image-source
```

- 覆盖范围：apt / dnf 安装（外层计时）、curl / wget（`-w '%{http_code} %{size_download} %{time_total} %{speed_download}'`）、`ctr` / `crictl` / `docker pull`、`skopeo copy`、KVM 云镜像下载、flannel / calico 清单下载、`kubeadm init`（内部拉镜像，整体计时）。
- 路线的三个来源：会话 / 环境文件里的代理变量（直连还是代理）、containerd `hosts.toml` 里排在前面的 mirror、`ctr --debug` 实际试过的 host。`smoke_image_source` 里现成的解析逻辑（`smoke_hosts_mirrors`、`smoke_trace_hosts`）抽进日志模块复用。
- 阈值可配：`LOG_SLOW_SECS=30`。
- **底座已经落地的**：路线（`log_net` 先记会话 / 环境文件的代理）、耗时（`log_cmd` 的 `done … Ns`）、慢告警、心跳。**还没做的**：字节数和速度——要在各 curl / wget 调用点加 `-w '%{http_code} %{size_download} %{time_total} %{speed_download}'`（§3.13 逐脚本接入时做）；从 `hosts.toml` / `ctr --debug` 解析实际路线的 `smoke_hosts_mirrors`，在 k8s-ops 接入时抽进 `log.sh`。落地后的事件行见 §3.4 的表。

### 3.8 代理诊断块

每条出网命令执行前，在文件里记一行「谁在出网、用什么代理、豁免了什么」，终端只在代理配置可疑时打 `[warn]`：

```
[info] out(net) ctr images pull          proxy=http://puser:***@192.168.40.198:8888 (from /etc/environment)  no_proxy=localhost,…,192.168.0.0/16 (from /etc/environment)
[warn] out(net) containerd daemon        no_proxy=localhost,127.0.0.1,::1 — lacks RFC1918; daemon started 2026-12-20, /etc/environment modified 2026-12-25 (restart containerd to apply)
```

- 四个来源都要看：会话环境、`/etc/environment`、守护进程实际环境（`systemctl show -p MainPID` → `/proc/<pid>/environ`）、drop-in 与 `/etc/environment` 的修改时间对比守护进程启动时间。
- 后者正是 AGENTS.md 记过的坑（drop-in 只是引用 `/etc/environment`，daemon 重启时才读）——现在只有文字提醒，没有自动检查。
- 接入点：`prepull_pause_image`、`do_init`、`do_cni`、`do_docker`（deb/rhel）；`smoke_image_source`、`smoke_prepull`、`do_smoke_test`（k8s-ops）；kvm 镜像下载；`sync-images.sh` 的补拉。

同时把 NO_PROXY 基线收成单一来源。同一段字面量现在有 7 份：`setup-proxy.sh:72`、`common.sh:513`（→ `setup-deb.sh:597`、`setup-rhel.sh:602`）、`k8s-ops.sh:115` / `:496` / `:562`、`scripts.rs:235`（`BASE_NO_PROXY`）、`ui/ops.rs:15`（`OPS_NO_PROXY`），两份 Rust 常量之间、Rust 与脚本之间都没有一致性测试。做法：脚本侧以 `/etc/environment` 为准、字面量只做兜底并只保留一处；加 `t_net_noproxy_parity`（脚本三处 + `NO_PROXY_LIST` 逐字一致——已在 `test_network.bats` 落地，两份 Rust 常量也一并比对）和一个 Rust 测试（常量 == 从内嵌 `setup-proxy.sh` 里读出的 `NO_PROXY_LIST`，待加）。

### 3.9 失败现场自动化

`die` / `on_error` 触发时自动调用本脚本登记的 `log_diag <领域>`，现场写进文件，终端打尾部若干行加文件路径。现有三处现场采集（`dump_kube_init_diag`，common.sh:535-554；`verify_containerd_cri`，:259-303；冒烟失败诊断，`k8s-ops.sh:653-675`、:704-716）抽成通用骨架，其余脚本按下表补：

| 领域 | 脚本 | 采集内容 |
|---|---|---|
| network | setup-ip.sh、kvm-setup.sh 的 bridge / unbridge | `ip -br addr`、`ip route`、`nmcli con show`、`netplan status`（有则）、`/etc/netplan` 文件列表、回滚状态文件、`journalctl -u NetworkManager -n 30` |
| kvm | kvm-setup.sh | `virsh list --all`、`systemctl is-active libvirtd virtqemud`、`journalctl -u libvirtd -n 30`、本次 `apply.log` / `last.log` |
| containerd / k8s | setup-deb / rhel、k8s-ops、setup-registry-client | 已有的三处现场 + 代理四个来源 + `crictl images` |
| docker / registry | setup-proxy、setup-registry、setup-registry-client、镜像脚本 | `docker info` 的代理段、`docker ps -a`、相关容器最近 30 行日志、磁盘空间 |
| time | setup-time.sh | `timedatectl`、`chronyc sources -v`、`chronyc tracking`、当前配置文件内容 |
| net（出网） | 全部 | 最后一条 `out(net)` 的目标与路线、代理四个来源、对该目标的一次 `curl -I` |

已实现的清单在 `log.sh` 的 `_log_diag_cmds`（附录 A.1）：network / kvm / containerd / k8s / docker / registry / time / net 八个领域，每条命令 10 秒超时、输出截断写进事件文件。和上表的差异——回滚状态文件、本次 `apply.log` / `last.log`、代理四个来源、对最后目标的 `curl -I`——在各脚本接入时补进 `_log_diag_cmds`（改一处，15 个脚本同步刷新）。

### 3.10 precheck：从「配置存在性」到「生效结果」

- [ ] 守护进程实际环境检查（§3.8 的第 3、4 个来源），发现「配置改了没重启」直接 `[fail]`。
- [ ] NO_PROXY 覆盖检查：`IMAGE_REPO` 的主机、控制面地址、pod/service CIDR 是否在豁免范围内。
- [ ] 真实链路拉取：现在只判断 pause「是否已在本地」（`common.sh:719-737`），补一次经 mirror 的实际拉取（`ctr images pull`，与 containerd 共用同一份 hosts.toml），结果走 §3.7 的出网日志。
- [ ] kube-proxy / CoreDNS 是否存在（冒烟里的 `[fix]` 分支 `k8s-ops.sh:630-635` 暴露的问题前移到预检）。
- [ ] `cluster_ready_probe` 失败时带出 kubectl 的原始报错。
- [ ] 每项检查记耗时（curl 超时 4+8 秒乘以镜像数，累计可能很长），末尾输出汇总表并落盘。

### 3.11 「所有功能都补了日志」的完成标准

口径以 `tools/log-gaps.sh`（附录 A.3）为准：按函数扫 15 个脚本（跳过注释和 heredoc 正文），输出下表；`--check` 做成只降不升的棘轮（`test_log.bats` 的 `t_log_gap_ratchet`，基线文件 `scripts/__tests__/log-gaps.baseline`），`--list-unwrapped` 列出还没包住的出网命令（§3.13 的工作清单），修完一批用 `--update` 刷新基线。

下面是按 §3.12 接入底座之后的读数（WSL 实跑）：

```text
script                    swallow   full  ||true  unlogged  outbound   unwrapped   logcalls  init   die   err
check-images                    3      2       0         0         0           0          0     1     0     0
export-images                  17      5       0         0         1           0          0     1     0     0
gen-images                      9      4       4         0         0           0          0     1     0     0
import-images                   8      3       0         0         1           1          0     1     0     0
k8s-ops                        69     39      49         2        10          10          0     1     1     1
kvm-setup                     157     59      93         6        21          21          0     1     1     1
push-images                     7      4       1         0         1           1          0     1     0     0
setup-deb                      90     43      58         0        28          26          5     1     1     1
setup-ip                       46     16      31         3         0           0          0     1     1     1
setup-proxy                    11      6       3         0         1           1          0     1     1     1
setup-registry-client          21     15       4         0         4           4          0     1     0     0
setup-registry                 18      6       6         0         4           3          0     1     0     0
setup-rhel                     94     45      59         0        13          13          0     1     1     1
setup-time                     27     12      12         0         0           0          0     1     1     1
sync-images                    12      8       4         0         9           5          0     1     0     0
TOTAL (15)                    589    267     324        11        93          85          5    15     7     7
```

| 列 | 含义 | 目标 |
|---|---|---|
| `swallow` | 重定向丢掉一部分输出的行（`2>/dev/null`、`>/dev/null`） | 只剩纯探测类，且都经 `log_probe` / `log_swallow` 留痕 |
| `full` | stdout 和 stderr 都丢的行（`>/dev/null 2>&1`） | 同上；这一列最该先清零 |
| `\|\| true` | `… \|\| true` 行 | 按三类规则各归各位（§3.4） |
| `unlogged` | 改了系统却一条日志都没有的函数 | 0 |
| `outbound` | 出网命令行（curl / wget / ctr pull / apt / dnf / skopeo / kubeadm…） | 全部有耗时记录 |
| `unwrapped` | 其中没有被 `log_cmd` / `log_net` / `log_try` 包住的 | 0 |
| `logcalls` | 用了日志模块的行（`run_with_heartbeat` 的调用也算：它已经委托给 `log_cmd`） | 只增 |
| `init` / `die` / `err` | `main()` 里有 `log_init` / `die` 里有钩子 / `on_error` 里有钩子的脚本数 | 15 / 15 / 15 |

三个时间点的对照（前两列是实跑读数）：

| 指标 | 今天 | 按 §3.12 接入底座后 | 目标 |
|---|---:|---:|---|
| 落盘的脚本（`init`） | 0 | 15 | 15 |
| `die` / `on_error` 带钩子（`die` / `err`） | 0 / 0 | 7 / 7 | 15 / 15 |
| 用了日志模块的行（`logcalls`） | 4（全是 deb 的 `run_with_heartbeat`） | 5 | 每个出网、变更、被吞命令至少一次 |
| 没包住的出网命令（`unwrapped`） | 85 | 85 | 0 |
| 没有日志的变更函数（`unlogged`） | 11 | 11 | 0 |
| 吞输出（`swallow` + `full`） | 596 + 268 | 589 + 267 | 只剩纯探测，且留痕 |
| 失败时自动采现场的脚本 | 3（K8s 初始化链路自带的） | 7（`die` / `on_error` 触发；其余 8 个已登记领域，等 M3 在失败路径上触发） | 15 |
| 真跑日志少于 dry-run 的函数 | 3（`setup-ip.sh`） | 3 | 0（M1） |

说明三点：

- **底座接入只动「有没有地方记」，不替各脚本补内容**——所以 `unlogged`、`unwrapped`、吞输出的读数在接入前后几乎不变（少的几行是第 8 步修掉的冒烟预拉，和 `run_with_heartbeat` 换成委托后少掉的重定向）。真正的下降发生在 §3.13 逐脚本接入的时候：每做完一个脚本跑一次 `--update`，基线跟着往下走。
- `die` / `err` 是 7 而不是 15：8 个镜像 / 私服脚本没有 `die` / `on_error`（它们靠 `err` + 退出码或 FAILED 计数），钩子在 M3 接入时加到各自的失败路径上。
- `unwrapped`（85）比 `outbound`（93）小，是因为有 8 条出网命令所在函数已经有 `run_with_heartbeat` 这类包装。

棘轮的用法（交付清单里加一条）：

```bash
bash tools/log-gaps.sh              # 看现状
bash tools/log-gaps.sh --check      # 交付前：坏的指标不许升、好的不许降（test_log 的 t_log_gap_ratchet 跑的就是它）
bash tools/log-gaps.sh --list-unwrapped   # 下一个脚本的工作清单
bash tools/log-gaps.sh --update     # 修完一批后刷新基线，连同代码一起提交
```

### 3.12 底座接入操作单（照着做，共 12 步）

前提：在 WSL 里操作；先把手上的改动提交或暂存，这一轮的 diff 才看得清。每一步末尾的命令通过再做下一步。生成物（`setup-deb.sh` / `setup-rhel.sh` / `kvm-setup.sh`）一律不手改，改片段后由第 12 步重新生成。

#### 第 1 步：落盘 3 个新文件

附录 A.1 `tools/script-src/log.sh`、A.2 `tools/embed-modules.sh`、A.3 `tools/log-gaps.sh`，都是新文件，整文件复制即可。

```bash
bash -n tools/script-src/log.sh tools/embed-modules.sh tools/log-gaps.sh
bash scripts/__tests__/run.sh test_log        # 日志底座自己的行为用例；文件在附录 C.1，可以先落盘
```

（套件文件在 §4.11 一起落盘；想边接入边看，也可以现在就先放 `test_log.bats`。接入之前它是 20 条过、4 条红——红的正是第 3、4、7 步和基线的验收：`t_log_module_parity`、`t_log_every_script_calls_log_init_in_main`、`t_log_no_exit_trap_outside_module`、`t_log_gap_ratchet`。）

#### 第 2 步：3 个模板加占位

日志模块和重试模块一样，经模板占位符进入生成物。`tools/gen-setup.sh` 不用改——它把 `@@名字@@` 整行替换成对应的 `名字-带横线.sh`，`@@LOG@@` → `log.sh`，和 `@@RETRY@@` 是同一条规则。

`tools/script-src/template-deb.tpl` 和 `template-rhel.tpl`：在 `# <<< RETRY-MODULE-END <<<` 那行之后加 3 行。

```diff
 # <<< RETRY-MODULE-END <<<
+# >>> LOG-MODULE-BEGIN (copied from tools/script-src/log.sh; keep in sync) >>>
+@@LOG@@
+# <<< LOG-MODULE-END <<<
```

`tools/script-src/template-kvm.tpl`：在 `@@KVM_IMAGE_OS@@` 那行之前加同样的 3 行（kvm 没有 retry 模块，日志模块放最前）。

```diff
+# >>> LOG-MODULE-BEGIN (copied from tools/script-src/log.sh; keep in sync) >>>
+@@LOG@@
+# <<< LOG-MODULE-END <<<
 @@KVM_IMAGE_OS@@
```

注意 `log.sh` 的注释里不能出现 `@@…@@` 的写法，否则生成器会报「unresolved placeholder marker」。

#### 第 3 步：12 个独立脚本内嵌同一份

```bash
bash tools/embed-modules.sh log --add     # 每个独立脚本插入一对标记 + 模块正文；3 个生成物由模板负责，脚本会跳过
bash tools/embed-modules.sh log            # 之后 log.sh 有改动时用它刷新：只重写内容有变化的文件
```

标记和 retry 模块同款（`# >>> LOG-MODULE-BEGIN (copied from tools/script-src/log.sh; keep in sync) >>>` … `# <<< LOG-MODULE-END <<<`），插在**第一个不属于其他模块块的函数定义之前**——所以不会被插进 retry 块里面。`t_log_module_parity` 逐字比对 15 份；以后改了 `log.sh` 忘了刷新，这条当场红。

#### 第 4 步：`main()` 头两行

每个脚本的 `main() {` 之后加两行：`log_init` 的参数是日志子目录名，`log_diag_register` 的参数是失败时要采现场的领域（可多个）。

| 文件 | 名称 | 领域 |
|---|---|---|
| `tools/script-src/deb.sh` | `setup-deb` | `containerd k8s net` |
| `tools/script-src/rhel.sh` | `setup-rhel` | `containerd k8s net` |
| `tools/script-src/kvm-actions.sh` | `kvm-setup` | `kvm network` |
| `scripts/setup-ip.sh` | `setup-ip` | `network` |
| `scripts/k8s-ops.sh` | `k8s-ops` | `k8s net` |
| `scripts/setup-proxy.sh` | `setup-proxy` | `docker net` |
| `scripts/setup-time.sh` | `setup-time` | `time` |
| `scripts/setup-registry.sh` | `setup-registry` | `registry` |
| `scripts/setup-registry-client.sh` | `setup-registry-client` | `registry containerd` |
| `scripts/sync-images.sh` | `sync-images` | `docker net` |
| `scripts/check-images.sh`、`export-images.sh`、`gen-images.sh`、`import-images.sh`、`push-images.sh` | 同名去掉 `.sh` | `docker` |

以 `deb.sh` 为例：

```diff
 main() {
+    log_init setup-deb
+    log_diag_register containerd k8s net
     local action="${1:-help}"
```

`t_log_every_script_calls_log_init_in_main` 守着「15 个脚本的 `main()` 里恰好调用一次 `log_init`」。**`log_init` 必须在参数解析之前**：`--help`、参数错误的运行也要留下记录。

#### 第 5 步：`die` / `on_error` 钩子

6 个文件里的 `die`（`tools/script-src/common.sh`、`kvm-common.sh`、`scripts/setup-ip.sh`、`k8s-ops.sh`、`setup-proxy.sh`、`setup-time.sh`）：在 `exit 1` 之前加一行。die 自己的终端文案先出完，再采现场。

```diff
 die() {
     echo "[ERROR] $*" >&2
+    log_on_die "$@"
     exit 1
 }
```

7 个文件里的 `on_error`（`deb.sh`、`rhel.sh`、`kvm-common.sh`、`setup-ip.sh`、`k8s-ops.sh`、`setup-proxy.sh`、`setup-time.sh`）：`local` 那行之后加一行。

```diff
 on_error() {
     local rc=$1 cmd=$2 line=$3
+    log_on_error "$rc" "$cmd" "$line"
     echo "" >&2
```

`setup-ip.sh` 和 `kvm-netguard.sh` 里 net-guard 生成的还原脚本还各有一份 `die`（在 heredoc 里）：那段脚本独立运行、没有日志模块，**不要动**。

#### 第 6 步：deb 的 `run_with_heartbeat` 委托给 `log_cmd`

`tools/script-src/deb.sh`：原来 30 行的「后台执行 + 增量回显 + 周期心跳」换成一行委托。函数名和 `HEARTBEAT_INTERVAL` 保留，调用点和既有用例不变；行为差异是命令改为前台直跑（输出实时、可 Ctrl-C），心跳改由 `log_cmd` 负责。

```diff
-# 可能耗时的命令（apt 下载/安装）：后台执行 + 增量回显输出 + 周期性心跳。
-# GUI 看门狗在长时间无输出时会误判卡死并杀任务，静默的 apt 安装必须持续产出日志。
+# 可能耗时的命令（apt 下载/安装）：起止、耗时、静默过久的心跳、失败复述都由日志模块的
+# log_cmd 接管（GUI 看门狗在长时间无输出时会误判卡死并杀任务）。函数名保留给既有调用点和用例。
 HEARTBEAT_INTERVAL="${HEARTBEAT_INTERVAL:-6}"
 run_with_heartbeat() { # $1=标签; 其余=命令
     local label="$1"; shift
-    local log="/tmp/setup-deb-$$.log" start pid rc=0 lines=0 total now elapsed
-    …（中间 27 行删掉）…
-    rm -f "$log"
-    return "$rc"
+    log_cmd "$label" "$@"
 }
```

`setup-rhel.sh` 没有这个函数，接入时把 dnf 安装的几处直接换成 `log_cmd`（§3.13）。

#### 第 7 步：两处 EXIT trap 改成登记

`log_init` 靠 EXIT trap 收尾（结论行、`exit rc=` 事件、清理钩子）。脚本里原有的两处清理 trap 都排在 `log_init` 之后执行，会把收尾 trap 盖掉：

`scripts/export-images.sh:388`（顶层，`main` 返回之后才执行到）：

```diff
 SUCCESS_LIST="$RUN_DIR/.export-success-$$.tmp"
 : > "$SUCCESS_LIST"
-trap 'rm -f "$SUCCESS_LIST"' EXIT
+# 清理改走日志模块的退出钩子：再挂 EXIT trap 会盖掉 log_init 的收尾（结论行、现场）
+_export_cleanup() { rm -f "$SUCCESS_LIST"; }
+log_at_exit _export_cleanup
```

`scripts/gen-images.sh:51`（在 `main` 里，`log_init` 之后）：

```diff
   TMP="$(mktemp)"; DECL="$(mktemp)"; MISS="$(mktemp)"; RAW="$(mktemp)"
-  trap 'rm -f "$TMP" "$DECL" "$MISS" "$RAW"' EXIT
+  # 清理改走日志模块的退出钩子：再挂 EXIT trap 会盖掉 log_init 的收尾（结论行、现场）
+  _gen_cleanup() { rm -f "$TMP" "$DECL" "$MISS" "$RAW"; }
+  log_at_exit _gen_cleanup
```

行为不变：`_log_exit` 在结论行之后依次调用登记的函数，再以原来的退出码退出。`t_log_no_exit_trap_outside_module` 静态扫描 15 个脚本，模块块之外不许再有 `trap … EXIT`。

#### 第 8 步：三条红测对应的修复（§6-1、§6-5、§6-2）

这三处是 NO_PROXY 那次事故的同款路径，`test_network.bats` 里有对应用例，修复前实测为红。

`scripts/k8s-ops.sh` `setup_kube`（§6-1）：豁免挪到 `KUBECONFIG` 提前返回之前。

```diff
     command -v kubectl >/dev/null 2>&1 || die "kubectl not found"
-    [ -n "${KUBECONFIG:-}" ] && return 0
-    [ -f "$admin_conf" ] || die "kubectl credentials not found (no $admin_conf, KUBECONFIG unset)"
-    export KUBECONFIG="$admin_conf"
     # 集群内地址豁免代理：kubectl/kubeadm 是 Go 工具会读 http(s)_proxy，
     # SSH 会话的环境是连接建立时注入的（之后改 /etc/environment 不刷新），
     # 这里直接 export，不依赖会话状态。CIDR 写法 Go 系原生支持。
+    # 放在 KUBECONFIG 提前返回之前：手工 export 过 KUBECONFIG 的会话同样会撞代理
     local np="localhost,127.0.0.1,::1,10.0.0.0/8,172.16.0.0/12,192.168.0.0/16,.svc,.cluster.local"
     export no_proxy="$np" NO_PROXY="$np"
+    [ -n "${KUBECONFIG:-}" ] && return 0
+    [ -f "$admin_conf" ] || die "kubectl credentials not found (no $admin_conf, KUBECONFIG unset)"
+    export KUBECONFIG="$admin_conf"
 }
```

`scripts/k8s-ops.sh` `smoke_prepull`（§6-5）：预拉失败不再静默。

```diff
-    env http_proxy="$sp" https_proxy="$sp" no_proxy="$np" NO_PROXY="$np" \
-        ctr -n k8s.io images pull "$ref" >/dev/null 2>&1 || true
+    # 失败不能吞：冒烟「拉镜像慢」慢在哪一步，要能从终端和日志里看出来
+    local out=""
+    out=$(env http_proxy="$sp" https_proxy="$sp" no_proxy="$np" NO_PROXY="$np" \
+        ctr -n k8s.io images pull "$ref" 2>&1) || \
+        echo "[warn] prepull $ref failed; smoke-test will pull it the slow way: $(printf '%s\n' "$out" | tail -n 2 | tr '\n' ' ')"
 }
```

`tools/script-src/common.sh` `prepull_pause_image`（§6-2）：给 ctr 注入 no_proxy——基线 + 环境文件里的，和 `smoke_prepull` 同口径。

```diff
+    # no_proxy 同理：基线（RFC1918 / .svc）+ 环境文件里的，pause 指向内网私服时才不会被送进代理
+    local np="localhost,127.0.0.1,::1,10.0.0.0/8,172.16.0.0/12,192.168.0.0/16,.svc,.cluster.local" sn=""
+    if [ -r "$ENV_PROXY_FILE" ]; then
+        sn=$(grep -m1 -E '^no_proxy=' "$ENV_PROXY_FILE" || true)
+        sn=$(printf '%s' "${sn#*=}" | tr -d '"\047')
+    fi
+    [ -n "$sn" ] && np="$np,$sn"
     local pull_err="" pull_log="/tmp/setup-pause-pull-$$.log"
     if ! ctr -n k8s.io images inspect "$pause_src" >/dev/null 2>&1; then
         if [ -n "$sys_proxy" ]; then
             echo "[info] pause pull via proxy from $ENV_PROXY_FILE (ctr does not use the daemon's drop-in)"
             retry_run_to "$pull_log" "pause image pull" \
-                env http_proxy="$sys_proxy" https_proxy="$sys_proxy" \
+                env http_proxy="$sys_proxy" https_proxy="$sys_proxy" no_proxy="$np" NO_PROXY="$np" \
                 ctr -n k8s.io images pull "$pause_src" || true
         else
             retry_run_to "$pull_log" "pause image pull" \
-                ctr -n k8s.io images pull "$pause_src" || true
+                env no_proxy="$np" NO_PROXY="$np" ctr -n k8s.io images pull "$pause_src" || true
         fi
```

#### 第 9 步：给套件用的 5 个路径覆盖变量

新套件要在非 root、无 K8s 的开发机上跑 `do_init` / `do_cni` / `etcd-backup` / `cni_binaries` / rhel 的 `detect_distro`，这几处写死的路径收口为 `${VAR:-/默认值}`。对真机行为零改变，只是让测试能把落点指到临时目录。

| 变量 | 文件 | 原来 | 改成 |
|---|---|---|---|
| （沿用 `k8s_etc`） | `deb.sh`、`rhel.sh` 的 `do_init`，各 2 处 | `cp -a /etc/kubernetes/admin.conf …` | `cp -a "$k8s_etc/admin.conf" …` |
| `K8S_MANIFEST_TMP` | `deb.sh`、`rhel.sh` 的 `do_cni` | `f=/tmp/kube-flannel.yml`、`f=/tmp/calico.yaml` | `f="${K8S_MANIFEST_TMP:-/tmp}/kube-flannel.yml"`、`…/calico.yaml` |
| `ETCD_DATA_DIR` | `scripts/k8s-ops.sh` `do_etcd_backup` | `tmp=/var/lib/etcd/k8s-ops-snapshot.db` | `tmp="${ETCD_DATA_DIR:-/var/lib/etcd}/k8s-ops-snapshot.db"`（手册 9.2 的「恢复参数取自 `etcd.yaml`、不写死」也是这个变量） |
| `CNI_SRC_DIR` | `rhel.sh` `cni_binaries` | `if [ -d /usr/libexec/cni ]; then cp -a /usr/libexec/cni/* …` | `local src="${CNI_SRC_DIR:-/usr/libexec/cni}"` |
| （T2）`OS_RELEASE_FILE` | `rhel.sh` `detect_distro` | `[ -r /etc/os-release ] \|\| die …` + `. /etc/os-release` | `local os_release="${OS_RELEASE_FILE:-/etc/os-release}"`，下面两处用它（deb 本来就这么读，deb.sh:13） |

```diff
 detect_distro() {
-    [ -r /etc/os-release ] || die "/etc/os-release not found"
-    . /etc/os-release
+    local os_release="${OS_RELEASE_FILE:-/etc/os-release}"
+    [ -r "$os_release" ] || die "$os_release not found"
+    # shellcheck disable=SC1090
+    . "$os_release"
```

（`deb.sh:15` 那句 `. "$os_release"` 在 warning 级有一条存量的 SC1090；rhel 这条带上指令，不新增告警。）

#### 第 10 步：`test_mock_kubeadm.bats` 抓出来的两处缺陷（§6-17、§6-18）

**flannel 镜像改写漏了一代名字**（§6-17）。上游清单现在的镜像是 `docker.io/rancher/mirrored-flannel`（不带 `cni`），改写规则只认旧名 `mirrored-flannelcni-flannel`，于是原样留在清单里；「改写漏了」的告警又因为 `-cni-plugin` 那条命中而不响。两家族的 `do_cni` 各补一条规则（更具体的 `-cni-plugin` 规则仍排在前面，不会被前缀截断——AGENTS.md 第 1 条坑）：

```diff
         sed -i \
             -e 's|docker.io/rancher/mirrored-flannelcni-flannel-cni-plugin|docker.io/flannel/flannel-cni-plugin|g' \
             -e 's|docker.io/rancher/mirrored-flannelcni-flannel|docker.io/flannel/flannel|g' \
+            -e 's|docker.io/rancher/mirrored-flannel|docker.io/flannel/flannel|g' \
             -e 's|ghcr.io/flannel-io/flannel-cni-plugin|docker.io/flannel/flannel-cni-plugin|g' \
```

**升级链路现在一个都跑不通**（§6-18）。`scripts/k8s-ops.sh` `resolve_series_version` 的输出不带换行，`upgrade-*` 里 `… | { read -r UP FULL; }` 的 `read` 读到 EOF 返回 1，pipefail 下整条管道判失败 → 一律 `die "no package found for series …"`；把换行补上之后还有第二处：管道右边的 `{ read …; }` 是子 shell，`UP` / `FULL` 带不出来，`set -u` 下报 `UP: unbound variable`。顺带落实手册 9.2 的「剥 apt epoch」：

```diff
             full=$(apt-cache madison kubeadm 2>/dev/null | awk -F'|' -v s="$series" \
-                '{ gsub(/^[ \t]+|[ \t]+$/, "", $2); if ($2 ~ "^"s"\\.") { print $2; exit } }')
+                '{ gsub(/^[ \t]+|[ \t]+$/, "", $2); if ($2 ~ "^([0-9]+:)?"s"\\.") { print $2; exit } }')
             ;;
         dnf|yum)
 …
     up="${full%%-*}"   # 去掉发行版后缀: 1.34.3-1.1 / 1.34.3-150500.1.1 -> 1.34.3
-    printf '%s %s' "$up" "$full"
+    up="${up##*:}"     # 再去掉 apt 的 epoch（1:1.38.2-1.1 -> 1.38.2）：kubeadm 不认 "v1:1.38.2"
+    printf '%s %s\n' "$up" "$full"   # 必须带换行：read 读到没有换行的 EOF 会返回 1
 }
```

```diff
-    if ! resolve_series_version "$series" | { read -r UP FULL; }; then
-        die "no package found for series v$series (pkgs.k8s.io keeps only the last 3 minors)"
-    fi
+    # 管道右边的 { read …; } 是子 shell，变量带不出来（set -u 下报 UP: unbound variable）：先接住输出再 read
+    local resolved
+    resolved=$(resolve_series_version "$series") \
+        || die "no package found for series v$series (pkgs.k8s.io keeps only the last 3 minors)"
+    read -r UP FULL <<< "$resolved"
```

#### 第 11 步：`gen-parity.bats` 的名单

按 AGENTS.md「新增顶层变量要同步 `gen-parity.bats` 的固定名单与静态检查」，同时把 `log.sh` 纳入函数集合比对、函数数基线各加 29（`log.sh` 的函数数）：

```diff
         if [ "$t" = deb ] || [ "$t" = rhel ]; then
-            frag_files=("$SRC/retry.sh" "$SRC/common.sh" "$SRC/$t.sh")
+            frag_files=("$SRC/retry.sh" "$SRC/log.sh" "$SRC/common.sh" "$SRC/$t.sh")
         else
-            frag_files=("$SRC"/kvm-*.sh)
+            frag_files=("$SRC/log.sh" "$SRC"/kvm-*.sh)
         fi
 …
-    assert_eq 53 "$(func_names "$SCRIPTS/$PRODUCT_OF_DEB" | wc -l)" "setup-deb.sh has 53 functions"
-    assert_eq 54 "$(func_names "$SCRIPTS/$PRODUCT_OF_RHEL" | wc -l)" "setup-rhel.sh has 54 functions"
+    assert_eq 82 "$(func_names "$SCRIPTS/$PRODUCT_OF_DEB" | wc -l)" "setup-deb.sh has 82 functions"
+    assert_eq 83 "$(func_names "$SCRIPTS/$PRODUCT_OF_RHEL" | wc -l)" "setup-rhel.sh has 83 functions"
     if [ -f "$SRC/template-kvm.tpl" ]; then
-        assert_eq 88 "$(func_names "$SCRIPTS/$PRODUCT_OF_KVM" | wc -l)" "kvm-setup.sh has 88 functions"
+        assert_eq 117 "$(func_names "$SCRIPTS/$PRODUCT_OF_KVM" | wc -l)" "kvm-setup.sh has 117 functions"
```

`t_top_level` 里三个家族的 `vars="…"` 名单各追加 9 个变量：`LOG_DIR LOG_NAME LOG_FILE LOG_EVT LOG_START LOG_PID LOG_HB_PID LOG_AT_EXIT LOG_DIAG_DOMAIN`；「恰好定义一次」的循环加上 `LOG_DIR`；kvm-netguard 的重名比对把 `log.sh` 也 `cat` 进去：

```diff
-    for v in K8S_SERIES_DEFAULT PAUSE_IMAGE IMAGE_REPO ENV_PROXY_FILE CNI_URL CALICO_URL; do
+    for v in K8S_SERIES_DEFAULT PAUSE_IMAGE IMAGE_REPO ENV_PROXY_FILE CNI_URL CALICO_URL LOG_DIR; do
 …
-        cat "$SRC"/kvm-common.sh "$SRC"/kvm-image-os.sh "$SRC"/kvm-inventory.sh "$SRC"/kvm-actions.sh \
+        cat "$SRC"/log.sh "$SRC"/kvm-common.sh "$SRC"/kvm-image-os.sh "$SRC"/kvm-inventory.sh "$SRC"/kvm-actions.sh \
```

函数数的口径是 `^name() {`（恰好一个空格），单行函数也计入——`log.sh` 里写函数头时注意这一点。

#### 第 12 步：生成、验证、重建 GUI

```bash
bash tools/gen-setup.sh                       # 重新生成 3 个产物（cargo build 也会自动跑，这里先显式跑一遍看得清）
bash scripts/__tests__/run.sh gen-parity      # 函数集合、顶层变量名单、函数数基线
bash tools/shellcheck.sh                      # 0 error / 0 warning
bash scripts/__tests__/run.sh                 # WSL 全量
cd setup-gui && cargo test && cargo build --release    # 脚本内嵌进 exe，不重建 GUI 远端拿不到新脚本
```

**实跑结果**（2026-12-26，临时副本）：全量 **27 套 / 410 用例，410 ok / 0 not ok / 27 skip，约 20 秒**（282 条原有 + 128 条新增，其中 27 条 `skip`）；`bash tools/shellcheck.sh` 0 error，`--severity=warning` 级别的发现是 5 条、和接入前相同（没有新增）；`tools/log-gaps.sh --check` 通过。另外做了两次真跑抽查：`LOG_DIR=/tmp/lgtest bash scripts/k8s-ops.sh help` 和 `bash scripts/setup-ip.sh --help`——落盘两个文件、事件头齐全、终端只多最后一行 `[info] log: …`；不设 `LOG_DIR` 的非 root 会话不建目录、不多输出。

接入后先看一眼真实的文件长什么样，再往下做 §3.13：

```bash
sudo LOG_DIR=/tmp/lgtest bash scripts/k8s-ops.sh status; sudo ls -l /tmp/lgtest/k8s-ops/; sudo cat /tmp/lgtest/k8s-ops/*.evt
```

### 3.13 逐脚本接入清单（底座之后，每个脚本做到哪算完）

底座（§3.12）只解决「有地方记」。每个脚本还要做三件事：① 出网命令包 `log_net`；② 吞输出的行按三类换成包装器；③ 改系统的地方加 `log_chg`。下面的读数来自 `tools/log-gaps.sh`（§3.11 的表），出网命令清单来自 `--list-unwrapped`（行号以当场输出为准）。

| 脚本 | 顺序 | ① 要包住的出网命令（所在函数） | ② 吞输出的行：部分 / 全丢 / `\|\| true` | ③ `log_chg` 接入点 |
|---|---|---|---|---|
| `setup-ip.sh` | 1 | 没有出网命令 | 46 / 16 / 31；没有日志的变更函数 3 | 三个后端里每一处 `run` 的调用点（`run` / `write_file` / `move_to_backup` 本身不动，原因见下） |
| `kvm-setup.sh` | 1 | `resolve_fedora_cloud`（curl ×3）、`proxy_route_wget`、`probe_url_route`、`wget_for_url`、`wget_quiet_progress`、`do_osdb_update`（apt ×4、curl）、`do_img_url` | 157 / 59 / 93；没有日志的变更函数 6（全仓最多） | `_bridge_nmcli_apply`、`_unbridge_nmcli_apply`、`_unbridge_netplan_apply`、`net_guard_applied` / `net_guard_cancel`、`do_osdb_update` |
| `setup-deb.sh` | 2 | `prepull_pause_image` ×2、`do_precheck` 的 curl ×5、`setup_docker_apt_repo`（apt / wget / curl）、`do_docker` ×2、`k8s_repo` ×2、`do_k8s`、`do_kernel_update` ×2、`do_docker_update`、`do_k8s_update`、`ensure_containerd`、`cni_binaries`、`do_init`、`do_cni` ×2 | 90 / 43 / 58 | 每个写入的配置文件及其备份：`do_mirror`、`setup_docker_apt_repo`、`k8s_repo`、`do_containerd_config`、`enable_containerd_certs_d`、`k8s_kernel_sysctl`；每个装包动作 |
| `setup-rhel.sh` | 2 | `prepull_pause_image` ×2、`do_precheck` ×5、`do_docker`、`ensure_containerd`、`do_init`、`do_cni` ×2；dnf 安装各处改 `log_cmd` | 94 / 45 / 59 | 同 deb，另加 `cni_binaries` 的复制 |
| `k8s-ops.sh` | 2 | `resolve_series_version`、`install_k8s_pkgs`、`smoke_image_source`（curl、ctr ×2）、`smoke_prepull`、`do_smoke_test`（addon、curl）、`do_upgrade_plan`、`do_upgrade_control` | 69 / 39 / 49；没有日志的变更函数 2 | `install_k8s_pkgs`、`smoke_cleanup`、drain / uncordon、`etcd-backup` / `etcd-restore`、升级的每一步（§7.2） |
| `setup-proxy.sh` | 3 | `do_test` 的 curl | 11 / 6 / 3 | `do_apply` 写的三个文件（打码后的内容差异）、`docker` / `containerd` 的 drop-in |
| `setup-time.sh` | 3 | 没有出网命令 | 27 / 12 / 12 | `write_chrony_conf`、`set_timezone`、服务重启 |
| `setup-registry.sh` | 3 | `wait_registry`、`list_catalog`、`do_test` 的 curl | 18 / 6 / 6 | 容器启动参数（镜像 / 端口 / 挂载 / 代理）、`ensure_image` |
| `setup-registry-client.sh` | 3 | `probe_registry` 的 curl ×3 | 21 / 15 / 4 | 三件套 `write_cri_hosts`、`write_dockerio_mirrors`、`write_k8s_registry_mapping`；`restart_services` |
| `sync-images.sh` | 3 | `ensure_skopeo`（apt）、`probe_registry`、`do_push`（skopeo copy） | 12 / 8 / 4 | 每个镜像的来源 / 去向 / 结果 |
| `check` / `export` / `gen` / `import` / `push-images.sh` | 4 | `mode_registry`、`main` 的 curl；`docker save` / `load` / `push` | 3 / 17 / 9 / 8 / 7，全丢 2 / 5 / 4 / 3 / 4，`\|\| true` 0 / 0 / 4 / 0 / 1 | 已有自己的 echo 行；把 docker 命令包进 `log_cmd`，在失败路径上加 `log_on_error` 式的钩子（这 8 个脚本没有 `die` / `on_error`） |

顺序：先改网络的两个（风险最高、日志最少），再装机链，再其余。每做完一行：

```bash
bash tools/log-gaps.sh --list-unwrapped | grep '<脚本名>'    # ① 清零
bash tools/log-gaps.sh && bash tools/log-gaps.sh --update     # 读数下降后刷新基线
bash scripts/__tests__/run.sh <对应套件> && bash tools/shellcheck.sh
```

#### 三类替换的写法（对照表）

```diff
 # ① 纯探测：终端本来就安静，文件留痕。退出码照旧参与判断
-    if ! ctr -n k8s.io images inspect "$pause_src" >/dev/null 2>&1; then
+    if ! log_probe "ctr inspect $pause_src" ctr -n k8s.io images inspect "$pause_src"; then

 # ② 清理类：失败无所谓，但不能悄悄失败
-    kubeadm init phase addon all >/dev/null 2>&1 || true
+    log_swallow "kubeadm addon all" kubeadm init phase addon all

 # ③ 影响后续成败：终端 [warn] + 原因（§3.12 第 8 步的冒烟预拉就是这类）
-    some-prepull "$ref" >/dev/null 2>&1 || true
+    log_try "prepull $ref" some-prepull "$ref"
+    # 命令自己的报错原样到终端和抄送文件，之后补一行 [warn] prepull … failed (exit=N, Ns) - continuing

 # 出网：记路线 + 计时 + 心跳 + 慢告警
-    apt_install ca-certificates curl gnupg
+    log_net "apt install ca-certificates curl gnupg" apt_install ca-certificates curl gnupg

 # 变更：终端一行 + 事件 + 台账（备份路径放进第三个参数）
     cp -a "$cfg" "$backup_dir/"
+    log_chg "write" "$cfg" "backup: $backup_dir/$(basename "$cfg")"
```

#### `setup-ip.sh` 的落地顺序要改一处

§3.6 原来写「`run` / `write_file` / `move_to_backup` 先改（三个函数）」——**不能这么改**。这三个函数在 `NET_GUARD_EXPORT_FNS` 里（`setup-ip.sh:169`，kvm 同样），经 `declare -f` 导出给 net-guard 的还原脚本；还原脚本在独立进程里跑，没有日志模块，`run` 里多一句 `log_chg` 就是 `command not found`，回滚会因此断掉。改成这样：

- 三个导出原语保持自包含，一行不动；回滚过程的输出继续走 `last.log`（按运行留档，§6-12）。
- 真跑日志加在调用点：新增一个只在本脚本里用的 `run_chg`，后端函数里「改系统」的那 15 处 `run` 换成它（`setup-ip.sh` 和 `kvm-setup.sh` 各加一份，不进导出名单）。

```bash
# 真跑：执行并记台账（dry-run 打印「将要做」，真跑打印「做了」）。还原脚本不用它——那里没有日志模块
run_chg() { # $1=对象说明；其余=命令
    local what="$1"; shift
    if (( DRY_RUN )); then
        echo "[dry-run] $*"
        return 0
    fi
    local rc=0
    log_cmd "$what" "$@" || rc=$?
    log_chg "$what" "rc=$rc"
    return "$rc"
}
```

这一段是**示例，没有在本次实跑范围内**（它属于 M1）：两份脚本要同时加（net-guard.bats 比对 11 个原语逐字一致，`run_chg` 不在名单里，但两个脚本的行为要对称），加完给 `backend_nmcli` / `backend_netplan` / `backend_ifupdown` 各补一条「真跑有 `[chg]` 行、dry-run 没有」的用例。

#### kvm 桥接的过程日志（M1）

`_bridge_nmcli_apply` / `_unbridge_nmcli_apply` / `_unbridge_netplan_apply` 的函数体里，每条 `nmcli` 前后各补一行（`log_chg "nmcli" "connection modify $con ipv4.bridge br0" "ok"`），`virsh` 的变更操作包 `log_cmd`。`apply.log`（`kvm-setup.sh:1066`、`setup-ip.sh:280`）改成按运行编号留档，不再每次覆盖。

### 3.14 风险、开关与回滚

底座改的是每个脚本的入口（`main()` 第一行）和退出路径（EXIT trap），风险集中在这两处。逐条对照过，用例也都留了：

| 风险 | 现状 | 对策 / 用例 |
|---|---|---|
| **终端契约被破坏**：GUI 靠 `---OSIDS---`、`---RESULT-BEGIN/END---`、最后一行 `[STATUS] …` 解析 | 全量抄送不加工：`tee` 原样透传；包装器不在终端行首加时间戳；结论行是新增的一行，不碰 `[STATUS]` 行 | `t_log_contract_lines_untouched`、`t_log_transcript_captures_terminal_verbatim`；282 条原有用例全部不变地通过（其中就有解析契约的用例） |
| **结论行干扰 `[STATUS]` 的解析** | GUI 的 `parse_status_marker`（`history.rs:50-56`）取的是**最后一次出现**的 `[STATUS]` 行，不是字面上的最后一行；既有用例 `history.rs:386` 测的正是「`[STATUS]` 后面还有一行」。PTY 合流下 stderr 上的 `[STATUS] failed` 也在抄送里 | 282 条原有用例不变地通过；若以后解析改成「看最后一行」，把结论行改成只进文件（`log_init` 去掉那一句，`t_log_*` 对应断言同步改） |
| **管道 / 子 shell 里的 EXIT trap 提前收尾** | `_log_exit` 用 `LOG_PID=$BASHPID` 守卫，不是 `log_init` 所在的 shell 就直接返回 | `t_log_pipeline_subshells_have_no_side_effects` |
| **脚本自己再挂 EXIT trap 把收尾盖掉** | 已有的两处改成 `log_at_exit`；静态用例守住 | `t_log_no_exit_trap_outside_module` |
| **抄送文件里有敏感内容**：脚本自己打印的密码、token（`setup-proxy.sh show` 已打码，别的输出没有） | 文件 600（目录权限跟随 root 的 umask）；写文件一律过 `_log_mask`（URL 密码、`--password=` 之类、`__SECRET__` 整行）。**但脚本自己 `echo` 出来的明文密码挡不住**——那是要在调用点改的。`kvm-setup.sh create` 的密码经 `__SECRET__` 占位传入，含占位的行整行打码 | `LOG_TEE=0` 关抄送只留事件；`t_log_masks_credentials` |
| **磁盘占用**：apt / kubeadm 的输出全量落盘 | 单次运行 KB 到几百 KB；每个脚本留 30 次；`LOG_KEEP` 可调 | `t_log_rotation_keeps_newest_runs`；`du -sh /var/log/linux-setup` |
| **心跳的孤儿进程** | 父进程没了（被 GUI 杀任务）后台子 shell 自己退出；正常结束由 `_log_hb_stop` 停掉 | `t_log_cmd_heartbeat_when_silent` |
| **`tee` 进程拖住退出**（输出被截断的最后一行） | `exec > >(tee …)` 是进程替换，脚本退出时 tee 可能还有未刷完的数据；实测结论行和之前的输出顺序正确 | 真跑抽查（§3.12 第 12 步）；若在某个系统上看到末尾丢行，把结论行改成 `printf … | tee -a "$LOG_FILE"` 直写 |
| **不是 root 时行为** | `mkdir -p "$dir"` 失败就静默返回，不落盘、不多输出；`--help` 也不建目录 | `t_log_disabled_without_log_dir` |
| **ShellCheck / POSIX 底线** | 模块只用到 4.0 级特性；`log.sh` 进 15 个脚本后门禁 0 error，warning 级别的发现仍是存量的 5 条、没有新增 | `t_port_bash_floor_40`；`bash tools/shellcheck.sh`、`--full --severity=warning` |
| **维护成本：15 份内嵌副本** | 和 retry 模块同一套办法：改规范源 → `embed-modules.sh log` → 重新生成；parity 用例盯着 | `t_log_module_parity`、`gen-parity` |

开关（都是环境变量，`sudo -E` 会保留）：

| 变量 | 默认 | 作用 |
|---|---|---|
| `LOG_DIR` | `/var/log/linux-setup` | 日志根目录；**空值 = 不落盘**（一次性排查时 `sudo LOG_DIR= bash …`） |
| `LOG_TEE` | `1` | `0` = 只记事件文件，不做全量抄送（此时没有心跳） |
| `LOG_SLOW_SECS` | `30` | `log_cmd` 耗时达到就在终端打 `[warn] … slow` |
| `HEARTBEAT_INTERVAL` | `60`（deb 家族脚本里是 6） | 多少秒没有新输出打一行 `still running`；`0` = 关 |
| `LOG_HB_POLL` | `5` | 心跳检查的间隔 |
| `LOG_KEEP` | `30` | 每个脚本保留最近多少次运行 |
| `LOG_MAX_CAPTURE` | `4000` | 被吞命令 / 现场单条输出写进文件的最大字符数 |
| `TRACE` | `0` | `1` = `set -x` 只写事件文件 |
| `DEBUG=1` | 关 | 脚本原有的终端 `set -x`，不变 |

回滚：底座接入是一个提交（§3.12 第 1–7、11 步）+ 修复和路径收口各一个提交（第 8–10 步）。要临时关掉：`LOG_DIR=`；要整体撤掉：`revert` 接入那个提交即可，`log.sh` / `embed-modules.sh` / `log-gaps.sh` 是独立文件，别的脚本不依赖它们（只依赖内嵌副本）。

## 4. 第 2 项：补测试

### 4.1 覆盖策略：不追求 100%，但关键路径一条不能少

- **目标不是数字**，是「出过的每个错都有用例锁住」——这也是 `lib.sh` 头注释里写的原话（每个踩过的坑留一条用例）。
- **三条硬规则**：① 每个踩过的坑一条回归用例（AGENTS.md 已有约定）；② 每个出网或改系统的命令拼装至少一条断言（命令行、环境变量、顺序）；③ 每个失败分支至少一条（`die` 的消息与退出码）。
- **度量方式**：函数级覆盖率（§4.9 I1）作为趋势指标、只增不减，不设百分比门槛；另维护一份「关键路径清单」要求 100% 有断言——清单 = AGENTS.md 高频坑里提到的函数 + 下面的零覆盖簇。
- **顺序**：先锁已出过的事（代理 / NO_PROXY、kubeadm 编排），再补高风险（改网络、破坏性操作），最后补其余。

零覆盖簇：

| 簇 | 函数 | 位置 |
|---|---|---|
| 代理 / NO_PROXY | `export_kube_noproxy`、`setup_kube` 的豁免分支、`smoke_image_source` 读环境文件分支、`smoke_prepull`、`precheck_load_proxy`、`use_env_proxy` / `env_proxy`、`has_proxy_env` / `file_proxy_url` / `proxy_route_wget`、`env_file_proxy` | 见 §1.1 证据链 |
| kubeadm / kubectl 编排 | `do_init` 正常路径、`do_cni`、`do_join`、`do_reset`、`dump_kube_init_diag`、`do_upgrade_*`、`resolve_upgrade_target`、`resolve_series_version`、`do_certs_*` | deb.sh:718-932、rhel.sh 同名、k8s-ops.sh:1010-1163 |
| etcd | `do_etcd_backup / verify / restore`、`etcd_pod`、`etcdctl_in_pod`、`manifest_arg` | k8s-ops.sh:136-156、:832-1005 |
| 破坏性操作确认协议 | `confirm_word`（`-y` / 非交互矩阵）、`do_delete`、kvm 的 `do_destroy` | k8s-ops.sh:92-103 |
| 重试模块边角 | `retry_run_to` 的日志文件模式、`RETRY_MAX=1`、非法参数回退、`attempt≥10` 封顶 | retry.sh:11-13、:31-37（主路径已在 setup-deb.bats:772 测过） |
| CNI 清单改写 | flannel 两代镜像域名的 sed、CIDR 补丁、多源回退 | deb.sh:820-880 |

### 4.2 前置改造（不做这些，新套件写不了）

| # | 改造 | 状态 | 说明 |
|---|---|---|---|
| T1 | 硬编码系统路径收口为 `${VAR:-/默认值}` | **做了一部分**（新套件用到的那几个，见 §3.12 第 9 步） | 已做：`$k8s_etc/admin.conf`（`do_init` 里两处写死的 `/etc/kubernetes/admin.conf`）、`K8S_MANIFEST_TMP`（`/tmp/kube-flannel.yml`、`/tmp/calico.yaml`）、`ETCD_DATA_DIR`（etcd 快照的临时落点）、`CNI_SRC_DIR`（rhel 复制 CNI 插件的来源目录）。没做：`do_init` / `do_cni` / `do_reset` 写 `/etc/sysctl.d`、`/etc/cni`、`$HOME/.kube` 的行（写操作命中硬编码路径的行数：setup-rhel 19、setup-deb 17、kvm-setup 12、setup-ip 11、k8s-ops 7）——给 `do_cni` / `do_reset` 写正常路径用例之前要补 `SYSCTL_CONF_DIR`、`CNI_BIN_DIR`；新增顶层变量按 AGENTS.md 同步 `gen-parity.bats` 名单 |
| T2 | rhel 的 `detect_distro` 读取 `${OS_RELEASE_FILE:-/etc/os-release}` | **已做**（§3.12 第 9 步） | deb 本来就支持（deb.sh:13），rhel 写死且直接 source（rhel.sh:72-73）。逐行解析（不 source，kvm-common.sh:51-59 的做法：发行版控制的内容不进当前 shell）留到 §2.4 改能力探测时一起做 |
| T3 | `bats-helper.sh` 增加助手 | **已做**（附录 B） | 见下表 |
| T4 | 网络 / 集群命令的场景桩库 | **做了一部分** | 桩写在各套件里（`_stub_curl_log`、`_stub_ctr_env`、`_stub_curl_token_flow`、kubeadm 调用日志桩、`_stub_apt_chain` / `_stub_dnf`），还没抽成公共库。剩下最大的一块是 `do_smoke_test` 全流程的 kubectl 状态机桩（五步 + 失败分支），做 §4.3 里标「待补」的 4 条冒烟用例时一起抽 |

T3 的助手（全文见附录 B，追加在 `bats-helper.sh` 末尾；`setup-deb.bats` 里的 `stub_precheck_tools` / `write_precheck_config` / `PRECHECK_FAKE_CMDS` 原样挪到这里，§4.11 第 2 步从 `setup-deb.bats` 删掉原副本）：

| 助手 | 用途 | 用在 |
|---|---|---|
| `assert_rc0 <说明> <命令…>` / `assert_fails <说明> <命令…>` | 断言命令退出码为 0 / 非 0；内部吞掉预期非零，不触发 Bats 的 errexit | 各套件 |
| `assert_grep_count <ERE> <文件> <n> [说明]` | 文件里匹配的行数等于 n（「只写了一次」这类幂等断言） | test_idempotent、发行版套件 |
| `mk_env_stub <命令名>`（stdin = 桩正文） | 桩先把自己看到的代理变量记到 `$TMP_DIR/<命令名>.env`，再执行正文。被测函数在子 shell 里 `export` 不会外泄，NO_PROXY 只能从桩这一侧观察 | test_network |
| `run_twice <函数…>` | 同一 `$TMP_DIR` 上连跑两次；结果在 `FIRST_RC/OUT/ERR` 与 `SECOND_RC/OUT/ERR` | test_idempotent |
| `foreach_family <检查函数>` | deb / rhel 对称：各在独立子 shell 里加载脚本、执行同名检查函数（参数 = 脚本名） | test_mock_kubeadm、test_idempotent、test_network |
| `run_sh <脚本> <函数…>` | 子进程 bash 里跑（保留脚本自己的 `set -e` / ERR trap 语义），测「失败即中止」 | test_log、test_network |
| `stub_precheck_tools` / `write_precheck_config` / `PRECHECK_FAKE_CMDS` | 装机预检的场景桩（原在 `setup-deb.bats`）；桩的输出由 `$TMP_DIR` 下的文件控制 | test_network、rocky_9 |
| `mk_os_release id=… version_id=… codename=… like=…` / `peek_distro` | 生成 os-release 夹具并设 `OS_RELEASE_FILE`；`peek_distro` 把 `detect_distro` 设的 `DIST\|MAJOR\|CODENAME` 打成一行（`run_fn` 的子 shell 里全局变量带不出来） | 发行版五套 |

两个踩过的坑，助手的注释里写了，这里再记一遍：

- **`foreach_family` 的子 shell 是 `if !` 的条件，errexit 在里面不生效**。断言函数在子 shell 里被包了一层「一失败就 `exit`」，否则失败会被后面语句的退出码盖掉、用例假绿。
- **`run_fn` 的子 shell 处在 `|| rc=$?` 里，errexit 也是关着的**：测不了「失败即中止」。要测中止（`log_cmd` 失败后脚本停在哪儿、`die` 之后的清理），用 `run_sh` 或像 `test_log.bats` 那样写一个和真实脚本同构的夹具、用子进程 bash 跑。

### 4.3 `test_network.bats`

全文见附录 C.2（17 条，WSL 实跑全绿）。「实跑」列：绿 = 今天就过；**红 → 绿** = 修复前实测为红，按 §3.12 第 8 步修复后过。

| 用例 | 场景 / 桩 | 断言 | 实跑 |
|---|---|---|---|
| `t_net_setup_kube_exports_noproxy` | `K8S_ADMIN_CONF` 指向临时文件，kubectl 用环境桩 | 桩看到 `NO_PROXY` = `no_proxy` = 完整基线；`KUBECONFIG` 指向 admin.conf | 绿 |
| `t_net_setup_kube_keeps_noproxy_with_kubeconfig` | 同上，但预先 `export KUBECONFIG` | 桩仍看到完整基线 | **红 → 绿**（§6-1） |
| `t_net_setup_kube_overrides_stale_session_noproxy` | 会话里 `no_proxy=localhost`（模拟旧 GUI 会话） | 调用后桩看到完整基线 | 绿 |
| `t_net_setup_kube_without_credentials_fails` | 没有 admin.conf、也没设 `KUBECONFIG` | `die`，消息带路径 | 绿 |
| `t_net_noproxy_parity` | `declare -f` 取两家族的 `export_kube_noproxy` | 两家族逐字一致；字面量与 `setup-proxy.sh` 的 `NO_PROXY_LIST`、`k8s-ops.sh` 的 `setup_kube`、GUI 的 `BASE_NO_PROXY` / `OPS_NO_PROXY`（`scripts.rs`、`ui/ops.rs`）逐字一致 | 绿 |
| `t_net_smoke_image_source_injects_env_file_proxy` | 环境文件里有 `http_proxy`（带密码）和 `no_proxy` | ctr 桩看到文件里的代理 +「基线,文件 no_proxy」 | 绿 |
| `t_net_smoke_image_source_warns_when_env_lacks_rfc1918` | 文件 `no_proxy="localhost"` | 出现 `lacks RFC1918 CIDRs` 告警 | 绿 |
| `t_net_smoke_image_source_no_warn_with_rfc1918` | 文件含 `192.168.0.0/16` | 不出现该告警 | 绿 |
| `t_net_smoke_image_source_curl_noproxy_for_private_mirror` | mirror 分别为 `http://192.168.40.9:5001` 与公网域名 | 前者 curl 参数含 `--noproxy '*'`，后者不含 | 绿 |
| `t_net_smoke_image_source_ctr_flag_fallback` | ctr 第一次报 `unknown flag` | 第二次调用不带 `--hosts-dir` | 绿 |
| `t_net_smoke_prepull_injects_env_file_proxy` | 环境文件有代理 | ctr 桩看到代理与 no_proxy | 绿 |
| `t_net_smoke_prepull_failure_is_logged` | ctr 拉取失败 | 出现带原因尾部的 `[warn] prepull … failed` | **红 → 绿**（§6-5） |
| `t_net_prepull_pause_image_gets_noproxy` | 两家族对称（`foreach_family`），有无环境文件代理两条分支 | ctr 桩看到 `NO_PROXY` = 基线（+ 文件里的 no_proxy） | **红 → 绿**（§6-2） |
| `t_net_precheck_registry_token_flow` | 401 + `Www-Authenticate: Bearer realm=…` | curl 先取 token，再带 `Authorization: Bearer` | 绿 |
| `t_net_precheck_registry_unreachable` | curl 无响应（直连丢包） | `[fail] registry unreachable … (HTTP 000` | 绿 |
| `t_net_precheck_registry_502` | curl 返回 `HTTP/1.1 502` | `[fail] … (HTTP 502` | 绿 |
| `t_net_precheck_kubeadm_images_partial` | 清单里一个镜像 404 | `1 of 2 kubeadm images unreachable` | 绿 |

还没有写进文件的（前置条件没到位，先记成规格）：

| 用例 | 前置 |
|---|---|
| `t_net_smoke_nodeport_curl_bypasses_proxy`、`t_net_smoke_nodeport_502_from_proxy`、`t_net_smoke_imagepullbackoff_diagnostics`、`t_net_smoke_dns_failure_diagnostics` | T4：`do_smoke_test` 全流程的 kubectl 状态机桩（curl 参数含 `--noproxy '*'`；502 时 `[FAIL] service NodePort test: got '502'` 且清理被执行；诊断块含镜像来源 / 未就绪 Pod 事件 / CoreDNS 日志） |
| `t_net_retry_transient_503` | T1：flannel / calico 清单下载的落点（第一次 503、第二次 200；curl 调用 2 次） |
| `t_net_stale_daemon_env_reported` | §3.8 / §3.10：守护进程实际环境的检查 |
| `t_net_curl_calls_carry_timeouts` | 静态棘轮：每条 curl / wget 都带 `--connect-timeout` / `--max-time`。粗扫 37 处里 11 处没带，但扫描会把用法说明里的示例命令算进去，落地前先人工核对基线（来自 `setup-proxy.sh:31-32` 记的坑：直连出去的包没有 RST，会卡好几分钟） |

### 4.4 `test_mock_kubeadm.bats`

全文见附录 C.3（24 条：19 条实跑全绿 + 5 条 `skip`）。deb / rhel 用 `foreach_family` 对称验证，家族差异在检查函数里分支。kubeadm 桩把每次调用记进 `$TMP_DIR/calls.log`，断言读这份合并日志（顺序、参数、没被调用）。

| 用例 | 断言 | 实跑 |
|---|---|---|
| `t_kubeadm_init_default_flags` | 恰好 `kubeadm init --image-repository registry.aliyuncs.com/google_containers --pod-network-cidr 10.244.0.0/16`，无空参数 | 绿 |
| `t_kubeadm_init_custom_flags` | `-a` / `-c` / `--hostname` 各自生效 | 绿 |
| `t_kubeadm_init_runs_with_noproxy` | kubeadm 桩看到含三个 RFC1918 段的 `NO_PROXY`（大小写各一行） | 绿 |
| `t_kubeadm_init_refuses_existing_state` | 已有集群状态时拒绝 init（原 `setup-deb.bats:658`、`setup-rhel.bats:508` 的意图，合并到这里） | 绿 |
| `t_kubeadm_init_swap_requires_flag` | swap 开着：不带 `--disable-swap` 拒绝；带了才调用关闭逻辑 | 绿 |
| `t_kubeadm_init_failure_dumps_diagnostics` | kubeadm 失败 → stderr 含 `--- crictl pods ---`、kubeadm 原始报错、`reset -y` 提示；rc 1 | 绿 |
| `t_kubeadm_init_preflight_before_kubeadm` | `sysctl`、CNI 二进制安装都排在 `kubeadm init` **之前**（「半好半坏」那次的回归；rhel 没有 `cni_binaries` 在 `do_init` 里） | 绿 |
| `t_kubeadm_init_rhel_guards_die_without_flags` | rhel：firewalld 在跑或 SELinux Enforcing 时，不带对应开关就拒绝 | 绿 |
| `t_kubeadm_join_prints_command` | `token create --print-join-command` 的输出原样打印 | 绿 |
| `t_kubeadm_reset_confirmation_matrix` | 非交互无 `-y`：拒绝且 `kubeadm reset` 未被调用；`-y`：调用 `reset -f` | 绿 |
| `t_kubeadm_cni_flannel_rewrites_both_image_generations` | 夹具同时含 `rancher/mirrored-*`（两代三个名字）与 `ghcr.io/flannel-io/*`，改写后各自精确等于 `docker.io/flannel/flannel[:tag]` / `docker.io/flannel/flannel-cni-plugin[:tag]` | **红 → 绿**（§6-17） |
| `t_kubeadm_cni_flannel_cidr_from_cluster` | `-c` 覆盖；不带 `-c` 时取集群实际 CIDR | 绿 |
| `t_kubeadm_cni_source_fallback` | 官方源超时 → gitee 成功；全部失败 die；返回 200 但内容不是清单（代理登录页）也算失败并换下一个源 | 绿 |
| `t_kubeadm_cni_calico_pool_cidr` | `CALICO_IPV4POOL_CIDR` 放开注释并改网段 | 绿 |
| `t_kubeadm_cni_addon_backfill_only_when_kube_proxy_missing` | kube-proxy 缺失才调用 `init phase addon all`，存在时不调用 | 绿 |
| `t_kubeadm_series_version_parsing` | `1.34.3-150500.1.1` → `1.34.3 1.34.3-150500.1.1`；apt / dnf 两条路径 | 绿（输出缺换行这件事它抓不到——`$(…)` 会吃掉行尾换行，是下面两条 upgrade 用例抓到的） |
| `t_kubeadm_series_version_strips_apt_epoch` | `1:1.38.2-1.1` → `1.38.2 1:1.38.2-1.1`（传给 `upgrade apply` 的版本不能带 `1:`；手册 9.2 P0-1） | 绿（epoch 规则随第 10 步一起加） |
| `t_kubeadm_upgrade_already_latest` | 已是最新补丁版本：输出 `[STATUS] skipped`、rc 0 | **红 → 绿**（§6-18：`UP: unbound variable`） |
| `t_kubeadm_upgrade_no_package_for_series` | 找不到包：die 并提示「只保留最近 3 个小版本」 | **红 → 绿**（同上） |
| `t_kubeadm_install_pkgs_unlock_scope` | 只 unhold / hold 本次实际安装的包；不再带 `--allow-change-held-packages`（手册 9.1「解锁面 = 安装面」） | `skip`：手册 9.2 P1-3 |
| `t_kubeadm_upgrade_control_sequence` | 仅首控制面校验 → `upgrade-precheck` → etcd 备份 → unhold kubeadm → 装 kubeadm → `upgrade plan` → `upgrade apply vX.Y.Z --yes` → drain → 装 kubelet / kubectl → `daemon-reload` → 重启 kubelet → uncordon → hold（§7.2） | `skip`：手册 9.2 P1-1 |
| `t_upgrade_node_role_order` | 控制面：装 kubeadm → `upgrade node` → drain → 装 kubelet / kubectl → 重启 → uncordon；Worker：drain → 三包 → `upgrade node` → 重启 → uncordon | `skip`：手册 9.2 P1-1 |
| `t_upgrade_target_refuses_downgrade_and_minor_skip` | 目标低于当前、或高出不止一个 minor：在装包之前就拒绝 | `skip`：§7.3-4 |
| `t_k8s_update_refuses_minor_bump` | `k8s-update -k <新系列>` 在集群 minor 不同时拒绝（两家族对称） | `skip`：§7.3-3 |

待补：`t_kubeadm_init_kubeconfig_for_sudo_user`（`SUDO_USER=alice` 时两个 `.kube/config` 都生成）、`t_kubeadm_cni_flannel_cidr_mismatch_warns`、`t_kubeadm_certs_renew_backs_up_pki_first`、`t_kubeadm_upgrade_node_without_creds`。`upgrade-precheck`、`repo-switch`、etcd 链路的用例见 §7.2（etcd 建议单独成套 `test_etcd.bats`）。

TTY 分支（`[[ -t 0 ]]`）在 Bats 里 stdin 不是终端，只能测到非交互路径；需要时用 `script -qec` 包一层，或明确登记为「人工验证」。

### 4.5 `test_idempotent.bats`

全文见附录 C.4（10 条：6 条实跑全绿 + 4 条 `skip`）。判定四条：① 第二次 rc 0；② 结果文件不重复、不膨胀（逐字节一致，或除时间戳注释行外一致）；③ 第二次不再打印「已变更」类提示；④ 备份 / 轮转类动作按保留数收敛。

| 用例 | 动作 | 断言 |
|---|---|---|
| `t_idem_enable_containerd_certs_d` | 两家族对称；两种起点：有旧式 `registry.mirrors` 段 / 压根没有 registry 段（走 `cat >> "$cfg"`，最容易追加出重复段） | 第二次 rc 0；文件逐字节不变；`config_path` 恰好一行 |
| `t_idem_ensure_self_hosts_entry` | 两家族对称；`HOSTS_FILE` 指到临时文件，`ip` 桩给出源地址 | 第一次加一行并提示；第二次无输出、文件不多一行；用户手工写的映射（别的 IP）不动 |
| `t_idem_etcd_backup_rotation` | kubectl 桩模拟 `snapshot save`（在 `ETCD_DATA_DIR` 落文件）；预置三份旧快照，`-k 2` | 只剩「新快照 + 最新的一份旧快照」；输出 `Removing old snapshots (keeping 2)` |
| `t_idem_etcd_backup_rejects_bad_keep` | `-k abc` | 非零退出，提示 `-k expects a number`，目录里什么都没写 |
| `t_idem_proxy_env_file_rerun` | `do_apply` 连跑两次，环境文件预置一行无关内容和一行旧代理 | 无关行保留；旧代理行被替换而不是重复；第二次后文件逐字节不变；五个代理变量各一行 |
| `t_idem_chrony_conf_rerun` | `write_chrony_conf` 连跑两次 | 除 `# written by … at <时间>` 那行外逐字节一致；`server` 行不重复 |
| `t_idem_smoke_test_rerunnable` | `smoke-test` 连跑两次 | `skip`：待 k8s-ops 的冒烟链路桩（T4）；rc 0、命名空间不残留 |
| `t_idem_drain_second_run_reports_skipped` | 节点已 Drained 时再 drain | `skip`：§6-4 口径待定（现在打两行 `[STATUS]`） |
| `t_idem_kvm_osdb_update_rerun` | `osdb-update` 连跑两次 | `skip`：待 osdb / img-url 的落点支持路径覆盖 |
| `t_idem_gen_images_main_rerun` | `gen-images.sh main` 连跑两次 | `skip`：待声明清单的落点支持路径覆盖 |

`[STATUS]` 打标（第 ③④ 条）目前只能对 k8s-ops.sh、setup-ip.sh、setup-time.sh、kvm-setup.sh 和 setup-deb.sh 断言——`[STATUS]` 只有这五个脚本在打，其余 10 个一条都没有，setup-rhel.sh 也是 0。等 ROADMAP 近期项 2「脚本侧打标推广」落地后再扩到全部脚本。

按代码阅读，下面几处第二次仍会无条件重启：`setup-proxy.sh` 的 `docker` / `containerd`（`:203`、`:233`）、`setup-time.sh` 的 `apply`（`:296-297`）、两家族的 `do_docker`（`setup-deb.sh:1335-1336`、`setup-rhel.sh:1239`）。其中 `setup-time.sh` 是有意为之（`:294-295` 的注释写明「重跑本步骤也要加载新配置」），改法要保留这个意图：**配置内容变了才重启**，没变则跳过并打 `[STATUS] skipped`。这几条要等各自的落点支持路径覆盖后再写成用例。

### 4.6 `test_log.bats`

全文见附录 C.1（24 条，全绿；最后 4 条要等脚本接入）。底座被 15 个脚本共用，它自己必须先被测住。`log_init` 会 `exec` 重定向 stdout、挂 EXIT trap、依赖 `set -e` 中止脚本，而 `run_fn` 的子 shell 里 errexit 是关着的——所以示例都放进一个「和真实脚本同构」的夹具（`set -Eeuo pipefail` + ERR trap + die 钩子），用子进程 bash 跑。

| 用例 | 断言 |
|---|---|
| `t_log_transcript_captures_terminal_verbatim` | 抄送文件 = 终端输出（去掉最后的路径行），命令自己的 stdout / stderr 都在 |
| `t_log_contract_lines_untouched` | `[STATUS] …` 与 `---END---` 在终端输出里保持行首、无前缀 |
| `t_log_swallowed_error_is_in_log` | `log_swallow` 包住的命令失败：终端无输出、rc 归零；文件里有命令行、输出、退出码 |
| `t_log_cmd_failure_warns_and_propagates_rc` | `log_cmd` 失败：rc 原样透传（7 就是 7），夹具脚本停在那一行，`set -e` 语义不变 |
| `t_log_cmd_records_duration_and_warns_slow` | 事件里有 `run` / `done … rc=… Ns`；超过 `LOG_SLOW_SECS` 有 `[warn] … slow` |
| `t_log_try_continues_but_warns` | `log_try` 失败不中止，终端 `[warn] … - continuing` |
| `t_log_probe_returns_rc_and_stays_quiet` | `log_probe` 终端安静、rc 透传 |
| `t_log_masks_credentials` | `http://user:pass@host` → `user:***@`；`--pass` 的值、`__SECRET__` 行不落盘 |
| `t_log_chg_ledger_appends_across_runs` | `log_chg` 写事件，`changes.log` 跨两次运行追加 |
| `t_log_diag_on_die` | `die` 后现场块写进文件：`die <消息> (at <函数>-demo-funcs.sh:<行>)`，文件末尾有 `exit rc=1` |
| `t_log_diag_on_error_trap` | ERR trap 触发时 `abort rc=N at line N :: 命令` + 现场 |
| `t_log_pipeline_subshells_have_no_side_effects` | `( )`、管道、`$( )` 里的子 shell 不写结论、不采现场 |
| `t_log_live_output_under_log_cmd` | `log_cmd` 下命令的输出在命令结束前就到了终端（实时，不等结束） |
| `t_log_cmd_heartbeat_when_silent` | 静默超过 `HEARTBEAT_INTERVAL` 打一行 `still running`（用真 `sleep`） |
| `t_log_trace_goes_to_event_file_only` | `TRACE=1`：`set -x` 只进事件文件，终端不变 |
| `t_log_disabled_without_log_dir` | `LOG_DIR` 为空：不建目录、不多输出 |
| `t_log_events_only_mode` | `LOG_TEE=0`：只有 `.evt`、没有 `.log`、没有心跳 |
| `t_log_rotation_keeps_newest_runs` | 超过 `LOG_KEEP` 次后最旧的 `.log` / `.evt` 成对删除 |
| `t_log_env_proxy_records_session_and_file` | `log_env_proxy` 一行里同时有会话和环境文件里的代理（文件里的密码打码） |
| `t_log_module_parity` | 15 个脚本内嵌的日志模块与 `tools/script-src/log.sh` 逐字一致 |
| `t_log_every_script_calls_log_init_in_main` | 15 个脚本的 `main()` 里恰好一次 `log_init` |
| `t_log_no_exit_trap_outside_module` | 模块块之外没有 `trap … EXIT`（清理一律 `log_at_exit`） |
| `t_log_gap_ratchet` | `bash tools/log-gaps.sh --check` 通过（§3.11） |
| `t_log_gap_ratchet_bites` | 在临时副本里把一个函数的日志拿掉，`--check` 必须报错——证明棘轮真的会咬 |

还没写的：`t_log_real_run_logs_like_dry_run`（§3.6，M1 做完 `run_chg` 后）、`t_log_apply_log_not_overwritten`（§6-12）、`t_log_net_records_size_speed`（§3.7 的字节数 / 速度）。

### 4.7 发行版套件与可移植性套件

每个套件一份真实的 `/etc/os-release` 夹具（字段照官方镜像，`mk_os_release` 生成），通过 `OS_RELEASE_FILE` 喂给被测函数（依赖 T2）。全文见附录 C.6–C.10；合计 44 条（30 条实跑全绿 + 14 条 `skip`）。

| 套件 | 夹具要点 | 用例（实跑） | 规格（`skip`） |
|---|---|---|---|
| `debian_13.bats`（10） | `ID=debian`、`VERSION_ID=13`、`VERSION_CODENAME=trixie` | `t_debian13_detect_distro`；`t_debian_supported_versions`（12 / 11，`13.1` → 13）；`t_debian10_rejected`；`t_debian_without_codename_rejected`；`t_debian_derivative_via_id_like`；`t_debian13_mirror_security_suite_and_keyring`（`/debian` + `/debian-security` 两条路径、`debian-archive-keyring.gpg`、`trixie-security`）；`t_debian11_components_without_firmware`；`t_debian_docker_repo_falls_back_to_bookworm`（镜像站没有 `dists/trixie/Release` 时回退并告警）；`t_debian13_docker_repo_keeps_trixie_when_mirror_has_it` | `t_debian_derivative_mirror_layout`（§2.4 第 3 步） |
| `ubuntu_2404.bats`（8） | `ID=ubuntu`、`ID_LIKE=debian`、`VERSION_CODENAME=noble`（不带引号） | `t_ubuntu2404_detect_distro`；`t_ubuntu_derivative_via_id_like`（`linuxmint` / `pop` → ubuntu，rpm 血统拒绝）；`t_ubuntu_mirror_single_path_for_security`（security 与主仓库同路径，无 `non-free`）；`t_ubuntu_docker_repo_suite_noble`；`t_ubuntu_docker_repo_no_fallback_warning_when_target_equals_fallback` | `t_ubuntu_version_floor_enforced`（文件头写 18.04+，没有版本门槛）；`t_ubuntu_swap_zram_disabled`；`t_ubuntu_cloud_image_url_and_cloud_init` |
| `rocky_9.bats`（10） | `ID=rocky`、`ID_LIKE="rhel centos fedora"`、`VERSION_ID=9.5` | `t_rocky9_detect_distro`；`t_rhel_family_ids_accepted`（almalinux / rhel / centos）；`t_rhel7_rejected`；`t_rhel_unknown_id_rejected`（`amzn`）；`t_rocky_dnf4_excl_flags_and_update`；`t_rocky_cni_binaries_copied_from_libexec`（`CNI_SRC_DIR` → `CNI_BIN_DIR`，第二次无事可做）；`t_rocky_precheck_warns_firewalld_and_selinux`；`t_rocky_docker_repo_uses_centos_dir` | `t_rocky_repo_rewrite_keeps_local_overrides`；`t_rocky_selinux_permissive_flag_sets_config` |
| `fedora.bats`（7） | `ID=fedora`、`VERSION_ID=41`（没有 ID_LIKE） | `t_fedora41_detect_distro`；`t_fedora39_is_the_floor`（38 拒绝）；`t_fedora_dnf5_excl_flags_and_upgrade`（`--setopt=disable_excludes=kubernetes`、`upgrade`）；`t_fedora_dnf_version_unparseable_falls_back_to_dnf4`；`t_fedora_docker_repo_uses_fedora_dir` | `t_fedora_cisco_openh264_disabled`；`t_fedora_kvm_modular_libvirt_daemons`（镜像解析已有 `t_fedora_cloud_image_follows_arch`） |
| `openeuler.bats`（6） | `ID="openEuler"`（大写 E）、`ID_LIKE="rhel fedora centos"` | `t_openeuler_kvm_family_and_label`（`distro_label` 保留大写；`detect_family` 只看命令 → rhel）；`t_openeuler_setup_rhel_rejected_today`（现状的锚点：`detect_distro` die，P0-1 落地时删掉）；`t_openeuler_setup_deb_rejected` | `t_openeuler_setup_rhel_accepted`（**P0-1 待处理**，§2.4 第 2 步）；`t_openeuler_mirror_source_skipped_with_reason`；`t_openeuler_external_repo_mapping` |
| `test_portability.bats`（12） | 静态扫描 `scripts/*.sh`，不执行脚本 | `t_port_bash_floor_40`（没有 bash 4.2+ 的写法）；`t_port_lf_only`；`t_port_sh_guard_shape`（8 个带防呆段的脚本：位置和 exec 行一致）；`t_port_reexec_under_dash`（用 dash 调 4 个脚本，自动改用 bash 并输出用法）；`t_port_echo_flags_ratchet`（`echo -e` / `-n` 不超过 12 处，只能降） | `t_port_shebang_parity`（P1）、`t_port_sh_guard_parity`（P2）、`t_port_color_only_on_tty`（P4）、`t_port_lc_all_on_sorted_pipes`（P5）、`t_port_deps_checked`（P15）、`t_port_early_exit_pipes`（P9）、`t_port_awk_dual_implementation`（P6 / §4.9 I2） |

§2.4 的能力探测落地后，② 类系统逐个加进这张表：EulerOS（`ID=euleros`）、Amazon Linux 2 / 2023（`ID=amzn`）、Anolis、BC-Linux、麒麟、UOS——每个一份夹具，`detect_distro` 的用例从红变绿就算接入（kvm 这一侧靠能力探测，今天就能用，`kvm-setup.bats` 已有用例）。

### 4.8 其他脚本逐个补什么

| 脚本（现有用例） | 建议补充 |
|---|---|
| k8s-ops.sh（21） | `confirm_word` 矩阵；`pods` / `describe` / `logs` / `delete` 的参数解析（未知选项、缺参、`--tail` 非数字、拒绝 `-f`）；`uncordon`；`etcd-backup`（找不到 etcd Pod 时 die；轮转已由 `t_idem_etcd_backup_rotation` 覆盖）；`etcd-restore` 的 HA 未带 `--force` 拒绝；`certs-check`；`status` 的 etcd / 证书分支；升级和恢复相关的用例以 §7.2 为准 |
| setup-deb.sh（32）/ setup-rhel.sh（28） | §4.4 全部；`ensure_containerd` 版本过旧分支（两家族对称）；`do_containerd_config` 的 1.x / 2.x 配置分支；`verify_containerd_cri` 的「只有 ctr」路径（只认 runtime 插件 ok——AGENTS.md 第 2 节的坑，现在只测了 crictl 路径）；`migrate_containerd_mirrors`（单行/多行 endpoint、带引号、`insecure_skip_verify` 迁移）；`write_certs_d_hosts`（已有不覆盖、`CERTS_SKIP_VERIFY_HOSTS`）；`do_k8s` 的 hold / exclude；`do_update` 四兄弟 |
| setup-ip.sh（14） | 后端判定矩阵（nmcli / networkd / ifupdown 并存时的优先级）；`is_ipv4`、前缀合法性（0 / 33 / 非数字）；netplan 生成（多 DNS、网关不在同网段）；`nm_capture_props` / `nm_restore_props`；dry-run 输出 |
| kvm-setup.sh（46） | `do_create` 参数解析到 `virt-install` 命令拼装（内存换算、`--bridge br0`、cloud-init 数据不落明文密码）；`do_clone` 拒绝运行中的 VM；`do_snapshot*`；`do_destroy` 确认协议；`do_start` / `stop` / `autostart`；`do_natrange`；`do_osdb_update`；代理三函数 |
| sync-images.sh（17） | `parse_opts`；`norm_addr` / `norm_upstream`（补 scheme、去尾斜杠）；`valid_ns` / `check_ns`；`do_pull` / `do_push`；`require_docker` |
| setup-registry.sh（13） | `detect_ip`；`wait_registry` 超时；`ensure_image`（本地有就不拉）；`do_show` / `do_test` / `do_remove`；三种部署模式的端口与容器名 |
| setup-registry-client.sh（31） | `write_cri_hosts`、`write_dockerio_mirrors`、`write_k8s_registry_mapping`（三件套都未出现）；`cmd_show`；`do_remove`；`probe_registry` 多候选择优；`restart_services` |
| setup-time.sh（11） | `chrony_installed`、`chrony_proc_conf`；配置相同不重启 |
| setup-proxy.sh（9） | `do_test`（端口不通、200/301、空响应、其他码）；`do_remove`；`docker` / `containerd` 两个动作的落盘内容（已有部分） |
| 镜像五脚本（51） | 内嵌重试模块的行为（现在只有 setup-deb.bats 测了行为，其余 4 个脚本只测了文本一致）；export 的 `do_check` CSV 列数（审查报告 P3-3）、`run_export` 失败计数；import 的 `check_sha256sum`、`mode_check`、`find_big_tars`；gen 的 `collect_decl`（排除 dangling、去重） |

### 4.9 测试基础设施

| # | 事项 | 说明 |
|---|---|---|
| I1 | 函数级覆盖率报表 | `run_fn` 给子 shell 开 `set -x`，`PS4` 带函数名，`BASH_XTRACEFD` 写到用例级 trace 文件；`run.sh --coverage` 汇总「被执行到的函数 / 全部函数」。零依赖，能把 §1.1 的「未出现」粗指标换成真实数据，并做成只增不减的棘轮 |
| I2 | awk 双实现 | WSL 装 gawk，用 PATH 前置的 `awk → gawk` 跑一遍全量（`run.sh --awk=gawk`）。RHEL 家族目标是 gawk，现在只验过 mawk |
| I3 | `sh` 防呆回归 | `dash scripts/<x>.sh <help 动作>` 不报语法错误（§2.5 P2 的验收） |
| I4 | 用例数回填 | AGENTS.md / `scripts/README.md` 写 254、`docs/README.md` 写 210，实际 282；每次交付同步 |
| I5 | 稳定性 | 全量连跑 5 次全绿作为交付门槛（此前 WSL 基线建立时用过同一做法） |

### 4.10 目录与约定

```
scripts/__tests__/
├── bats-helper.sh            # 现有；末尾追加附录 B（断言 / run_twice / foreach_family / run_sh / precheck 桩 / os-release 夹具）
├── lib.sh                    # 现有，不动
├── log-gaps.baseline         # 新增：tools/log-gaps.sh --update 生成，不手写
├── test_log.bats             # 新增（24）
├── test_network.bats         # 新增（点名，17）
├── test_mock_kubeadm.bats    # 新增（点名，24）
├── test_idempotent.bats      # 新增（点名，10）
├── test_portability.bats     # 新增（12）
├── debian_13.bats            # 新增（点名，10）
├── ubuntu_2404.bats          # 新增（点名，8）
├── rocky_9.bats              # 新增（点名，10）
├── fedora.bats               # 新增（点名，7）
├── openeuler.bats            # 新增（点名，6）
├── test_etcd.bats            # 还没写：配合升级维护手册第九节的落地顺序（§7.2）
└── （现有 17 套不动；setup-deb.bats 删掉挪进 bats-helper.sh 的 precheck 桩那一段）
```

- **位置**：放 `scripts/__tests__/`，不在仓库根新开 `tests/`。`run.sh` 只发现这个目录下的 `*.bats`，AGENTS.md「`scripts/` 内只有 `__tests__` 一个子目录」的约定也不用动。如果你更想放仓库根的 `tests/`，功能上没有区别，但要同步改 `run.sh` 的发现路径和 AGENTS.md 的目录约定。
- **跨脚本加载**：沿用 `net-guard.bats` 的写法——一个 `@test` 里先后 `bats_load_script` 两个脚本，用 `declare -f` 取函数体比对；需要真正执行时用 `foreach_family`（子 shell 里各加载一个）。一个套件文件里要先加载 A 再在个别用例里加载 B 时（`test_idempotent.bats`、`openeuler.bats` 就是这样），后加载的会覆盖同名的 `die` / `VERSION` / `main`，只影响那个用例。
- **用例前缀**按主题：`t_net_*`、`t_kubeadm_*`、`t_etcd_*`、`t_idem_*`、`t_log_*`、`t_port_*`、`t_<发行版>_*`。
- **红测的处理**：预期失败的用例在修复前用 `skip "<编号或前置> 待处理"` 标注并登记在 §6 或对应表格，修复后把断言写全、去掉 `skip`；不允许用 `|| true` 假绿。
- **断言不依赖时序**：`[+0s]` 这类相对时间在全量并行跑时可能是 `[+1s]`，断言用正则（`^+\[[0-9]*s\] `）或只比终端输出。
- **过滤**：`run.sh` 按文件名子串过滤：`run.sh network`、`run.sh kubeadm`、`run.sh idempotent`、`run.sh debian` / `ubuntu` / `rocky` / `fedora` / `openeuler`、`run.sh portability`、`run.sh test_log`。

### 4.11 测试侧操作单

前提：§3.12 的 12 步已经做完（否则 `test_log` 的最后 4 条、`test_network` 的 3 条红测对应的修复、发行版套件的 T2 都不在）。

1. **附录 B 追加到 `scripts/__tests__/bats-helper.sh` 末尾**（整段照抄，含开头的分隔注释）。
2. **`scripts/__tests__/setup-deb.bats` 删掉挪走的那一段**：从 `# ---------- precheck: init 前的只读环境预检 ----------` 到 `PRECHECK_FAKE_CMDS=…` 那行，换成一行注释：

   ```bash
   # ---------- precheck: init 前的只读环境预检（桩在 bats-helper.sh：stub_precheck_tools / write_precheck_config） ----------
   ```

3. **附录 C 的 10 个 `.bats` 落到 `scripts/__tests__/`**。
4. **生成棘轮基线**（数字来自你当时的代码，不手抄）：

   ```bash
   bash tools/log-gaps.sh --update           # 写 scripts/__tests__/log-gaps.baseline
   git diff --stat scripts/__tests__/log-gaps.baseline   # 应该和 §3.11 的表对得上（TOTAL 589 / 267 / 324 / 11 / 93 / 85 / 5 / 15 / 7 / 7）
   ```

5. **逐套件跑，再全量**：

   ```bash
   for s in test_log test_network test_mock_kubeadm test_idempotent debian ubuntu rocky fedora openeuler portability; do
       printf '%-20s ' "$s"
       bash scripts/__tests__/run.sh "$s" | awk '/^ok/{ok++} /^not ok/{bad++} END{printf "%d ok / %d not ok\n", ok, bad+0}'
   done
   bash scripts/__tests__/run.sh                 # 期望：27 套 / 410 用例，410 ok / 0 not ok / 27 skip，约 20 秒
   bash tools/shellcheck.sh                      # 0 error（门禁只拦 error；.bats 也在范围内）
   bash tools/shellcheck.sh --full --severity=warning | grep -c '^In '   # 期望 5：和接入前相同的存量，没有新增
   ```

6. **连跑 5 次全绿**（§4.9 I5 的稳定性门槛），然后按 AGENTS.md 的交付流程重建 GUI（脚本内嵌进 exe）。

写新用例时的几条经验（都是这次踩出来的）：

- `run_fn` 里被测函数的 `export` 带不出来——NO_PROXY 这类只能让桩自己记环境（`mk_env_stub`，`FAKE_…` 控制变量要 `export`，临时环境 `VAR=x run_fn` 到不了孙进程）。
- 全量输出断言要先把最后那行 `[info] log: …` 去掉（`test_log.bats` 的 `term()`）；`[STATUS] skipped` 是三行里的最后一行时用 `sed -n '$p'` 取。
- `assert_contains` 的第二个参数是**文本**，传文件路径进去不会读文件——写 `"$(cat "$file")"`。
- 被 `if !`、`||`、`$( )` 包着的子 shell 里 errexit 是关的：要证明「这里会中止」用 `run_sh` 或子进程 bash。
- 夹具里的反斜杠序列（`printf '%s\n'`）不要经过会转义的通道写文件——这次用 heredoc 写补丁脚本，`\n` 被换成了真换行，排查了半天。

## 5. 实施顺序与验收

| 阶段 | 内容 | 量级 | 本文给到哪一步 |
|---|---|---|---|
| 前置：升级链 | 先做升级维护手册第九节的落地顺序（9.2，P0 → P1），顺序不变；每个动作落红测、接日志，配套用例与接入点见 §7.2，手册侧建议补的几项见 §7.3。`log.sh` 没做之前先用 §3.1 的 7 个问题对照着手工加 `echo`，底座接入后换成 `log_*` | 大 | 红测已占位（附录 C.3 里 5 条 `skip`）；§7.2 的表 |
| **M0 底座** | `log.sh` 规范源 + parity + `test_log.bats`；`die` / `on_error` 带位置、时间、落盘、采现场；T1（一部分）/ T2 / T3；`test_network.bats` 三条红测并修复（§6-1、§6-2、§6-5）；`test_mock_kubeadm.bats` 及它抓出的 §6-17、§6-18 | 中 | **全部写完并实跑**：§3.12（12 步）+ §4.11 + 附录 A / B / C |
| M1 改网络 | `setup-ip.sh`、`kvm-setup.sh` 的桥接接入：真跑日志（§3.6 的 `run_chg`）、变更台账、`apply.log` 留档、network / kvm 现场 | 中 | 改法示例在 §3.13；用例待写 |
| M2 装机链 | setup-deb / setup-rhel、k8s-ops、setup-proxy、setup-time、setup-registry-client、setup-registry 接入：出网记录（§3.7）、吞错三分类、containerd / docker / time 现场；precheck 增强（§3.10） | 大 | 逐脚本清单在 §3.13；`test_mock_kubeadm.bats`、发行版五套已备好 |
| M3 镜像脚本与幂等 | 镜像五脚本接入；`test_idempotent.bats`；修测出来的不幂等点；`[STATUS]` 打标推广 | 中 | `test_idempotent.bats` 已备好（4 条 `skip` 等路径覆盖） |
| M4 更多系统 | 能力探测代替 ID 白名单（先 openEuler，对应 `docs/云主机接入说明.md` P0-1）；外部命令依赖检查；可移植性基线 P1–P15；`test_portability.bats`；发行版五套 | 大，按系统逐个推进 | `test_portability.bats` 和五套已备好；红测 `t_openeuler_setup_rhel_accepted` 占位 |
| M5 收尾 | `tools/log-gaps.sh` 棘轮；gawk 双跑；覆盖率报表；§4.8 逐个补测 | 中，按「改到哪个补哪个」推进 | 棘轮已备好（§3.11）；其余待做 |

### 5.1 本次实跑的范围和结果

在一份临时副本里（仓库当前工作区 + 附录的全部文件 + §3.12 的 12 步），WSL Debian、bash 5.2.37、bats 1.11.1、ShellCheck 0.10.0：

| 项 | 结果 |
|---|---|
| `bash scripts/__tests__/run.sh` | 27 套 / 410 用例：**410 ok / 0 not ok / 27 skip**，约 20 秒（原有 282 条一条没改、全部通过；新增 128 条） |
| `bash tools/shellcheck.sh` | rc=0（0 error） |
| `bash tools/shellcheck.sh --full --severity=warning` | 5 条发现，和接入前的仓库相同——没有新增 warning |
| `bash tools/log-gaps.sh --check` | 通过（基线见 §3.11） |
| 真跑抽查 | `LOG_DIR=/tmp/lgtest bash scripts/k8s-ops.sh help`、`bash scripts/setup-ip.sh --help`：落盘、事件头、终端只多一行路径；非 root 不设 `LOG_DIR` 不落盘 |
| 红态确认 | §6-1、§6-5、§6-2 对应的三条用例在修复前实测为红（逐个还原修复后重跑）；§6-17、§6-18 由 `test_mock_kubeadm.bats` 抓出；`t_log_no_exit_trap_outside_module`、`t_log_module_parity` 等在接入前实测为红 |

27 条 `skip` 的分布：`test_mock_kubeadm` 5（手册 9.2 的目标行为）、`test_idempotent` 4、`test_portability` 7（P1–P15 里还没落地的规则）、发行版五套 11（各套件表里逐条注明前置条件）。每条 `skip` 都写了原因，修完前置条件就把断言补全、去掉 `skip`。

没有实跑、只是示例的部分，文中都标了「示例」：§3.6 的 `run_chg`（M1）、§3.13 的三类替换对照表里除第 8 步以外的写法。

### 5.2 每个阶段的交付验收

与 AGENTS.md 一致：`bash -n` → 对应套件 → `gen-parity`（涉及生成物时）→ WSL 全量 → `bash tools/shellcheck.sh` → `bash tools/log-gaps.sh --check`（新增，M0 起）→ 涉及 GUI 逻辑跑 `cargo test` 并重建 GUI；回填本文档的勾选与 AGENTS.md / README 的用例数（现在是 410）。另：`docs/README.md` 的文档索引目前没有本文档的链接，采纳后补一行。

## 6. 盘点时顺带发现的问题

| # | 问题 | 位置 | 状态 | 建议 |
|---|---|---|---|---|
| 1 | `KUBECONFIG` 已设时 `setup_kube` 提前返回，NO_PROXY 豁免被跳过。GUI 自己的命令另有一层豁免（`ui/ops.rs:943`），所以 GUI 路径不受影响；手工导出过 `KUBECONFIG` 再跑 `k8s-ops.sh` 会中招 | `k8s-ops.sh:109` 对 `:115-116` | **已实测**：设了 `KUBECONFIG` 后 kubectl 桩的环境里没有任何 proxy 变量；不设时豁免正常导出 | 把两行 `export` 挪到 `return` 之前；红测 `t_net_setup_kube_keeps_noproxy_with_kubeconfig` |
| 2 | `prepull_pause_image` 给 ctr 注入了代理，没注入 no_proxy。当前 pause 源是公网（`registry.k8s.io` 改写为 aliyun，deb.sh:635 / rhel.sh:475）所以没事；一旦 pause 指向内网私服就会把请求送进代理 | `common.sh:319-337` | **已实测**：`t_net_prepull_pause_image_gets_noproxy` 修复前红（ctr 桩的环境里没有 no_proxy） | 与 `smoke_prepull` 同口径（基线 + 环境文件里的 no_proxy） |
| 3 | docker 代理 drop-in 有两个写入者，路径都是 `/etc/systemd/system/docker.service.d/proxy.conf`：`do_docker` 写内联 `Environment=`，且 `NO_PROXY` 写死为 `localhost,127.0.0.1,::1`；`setup-proxy.sh docker` 写 `EnvironmentFile=-/etc/environment`。后跑的覆盖先跑的，前者还不含 RFC1918 豁免 | `setup-deb.sh:1325-1330`、`setup-rhel.sh:1228-1233`、`setup-proxy.sh:194-201` | 待真机核实 | `do_docker` 改为复用 `setup-proxy.sh` 的同一份内容；NO_PROXY 用基线 |
| 4 | `do_drain` 第二次运行先打 `[STATUS] skipped`（已 cordon）再打 `[STATUS] changed`（drain 执行完）；GUI 取最后一个，显示 changed | `k8s-ops.sh:302-315` | **已实测**：第二次输出两行 `[STATUS]`；口径待定 | 先定「第二次算 skipped 还是 changed」，再补 `test_idempotent` 断言 |
| 5 | `smoke_prepull` 拉取失败完全静默，与 AGENTS.md 对 `prepull_pause_image` 的要求（「拉取报错不能吞」）不一致 | `k8s-ops.sh:564-565` | **已实测**：ctr 桩失败时 stdout / stderr 均为空 | 按 §3.4 的三类规则改成终端 `[warn]` + 原因 |
| 6 | `cluster_ready_probe` 丢掉 kubectl 的报错，precheck 只能说「unreachable」 | `common.sh:569-573` | 已确认（读代码） | 保留输出，随 `[fail]` 带出 |
| 7 | AGENTS.md 写「脚本用 `set -Eeuo pipefail`」，实际 8 个脚本不是 | 见 §1.3 | 已确认 | §2.5 P12 |
| 8 | ShellCheck 门禁只拦 error，「新增告警为回归」没有机制保证 | `tools/shellcheck.sh:25` | 已确认 | §2.5 P11 |
| 9 | 冒烟测试「可重跑」只是文字约定（清理放开头），没有用例证明 | `k8s-ops.sh:626` | 已确认（读代码） | §4.5 的 `t_idem_smoke_test_rerunnable` |
| 10 | 文档用例数滞后（254 / 210，实际 282） | AGENTS.md、两处 README | 已确认 | §4.9 I4 |
| 11 | 真跑的日志比 dry-run 少：`run` / `write_file` / `move_to_backup` 只在 dry-run 打印 | `setup-ip.sh:123-152` | 已确认（读代码） | §3.6 |
| 12 | net-guard 的 `apply.log` 每次运行被覆盖，上一次改网络的现场丢失 | `setup-ip.sh:280`、`kvm-setup.sh:1066` | 已确认（读代码） | §3.4 的轮转；用例 `t_log_apply_log_not_overwritten` |
| 13 | 外部命令不检查存在性（清单见 §2.5 P15）。其中 `systemd-run` 不存在时回退 `setsid`，两个都不检查；按代码阅读，都没有时后台进程起不来，要等满 15 分钟才报错 | `setup-ip.sh:280-281`、`kvm-setup.sh:1066-1068` | 按代码阅读，待真机核实 | §2.5 P15 |
| 14 | `k8s-update -k <新系列>` 没有闸：直接把源切到新系列并装最新的包，kubelet 会因此高于 apiserver（手册 9.3 列为禁区，脚本照跑，结尾才提示一句还要 `upgrade apply`） | `deb.sh:526-552`、`rhel.sh:372-395` | 已确认（读代码） | §7.3-2；红测 `t_k8s_update_refuses_minor_bump` |
| 15 | `resolve_upgrade_target` 不拦降级和跳 minor，而脚本是先装目标版本的 kubeadm 包、再 `upgrade apply`：传一个更低的系列，kubeadm 包先被降级，然后 apply 才失败 | `k8s-ops.sh:1068-1084`、`:1106-1109` | 已确认（读代码） | §7.3-3；红测 `t_upgrade_target_refuses_downgrade_and_minor_skip` |
| 16 | 心跳包装只有 `setup-deb.sh` 有；etcd 恢复、证书续期之后的等待循环各最长 120 秒且完全静默，etcd 快照、ctr 预拉同理，离 180 秒看门狗不远 | `setup-deb.sh:1041`；`k8s-ops.sh:988-992`、`:1040-1043` | 已确认（读代码） | §3.4 的 `log_cmd` 并入心跳 |
| 17 | flannel 镜像改写漏了一代名字：上游清单现在的 `docker.io/rancher/mirrored-flannel`（不带 `cni`）没有对应的 sed 规则，原样留在清单里；「改写漏了」的告警又因为 `-cni-plugin` 那条命中而不响。按 AGENTS.md 第 1 条坑，这会让 Pod 卡在 `ImagePullBackOff` | `deb.sh`、`rhel.sh` 的 `do_cni`（sed 规则表） | **已实测**：`t_kubeadm_cni_flannel_rewrites_both_image_generations` 修复前红 | §3.12 第 10 步：补一条规则，更具体的 `-cni-plugin` 仍排在前面 |
| 18 | 升级链路现在一个都跑不通。`resolve_series_version` 的输出不带换行，`… \| { read -r UP FULL; }` 里 `read` 读到 EOF 返回 1，pipefail 下整条管道判失败 → 所有 `upgrade-*` 动作 die「no package found」；补上换行后还有第二处：管道右边的 `{ read …; }` 是子 shell，`UP` / `FULL` 带不出来，`set -u` 下报 `UP: unbound variable` | `k8s-ops.sh:185`、`:1075` | **已实测**：修掉第一处才暴露第二处 | §3.12 第 10 步；`t_kubeadm_upgrade_already_latest`、`t_kubeadm_upgrade_no_package_for_series` 修复前红 |
| 19 | rhel 的 `detect_distro` 写死 `/etc/os-release`（deb 读 `${OS_RELEASE_FILE:-…}`）：发行版套件没法在非 RHEL 机器上喂夹具 | `rhel.sh:72-73` | 已确认（读代码） | T2，§3.12 第 9 步 |
| 20 | 两处清理用的 EXIT trap（`export-images.sh:388` 在顶层、`gen-images.sh:51` 在 `main` 里）。今天没问题；日志底座一接，它们排在 `log_init` 之后执行，会把收尾 trap 盖掉——结论行、退出事件、清理钩子都没了 | 同左 | **已实测**：`t_log_no_exit_trap_outside_module` 在接入前红 | §3.12 第 7 步，改成 `log_at_exit` |
| 21 | `run` / `write_file` / `move_to_backup` 是 net-guard 的导出原语（`NET_GUARD_EXPORT_FNS`），经 `declare -f` 进入独立运行的还原脚本——给它们加日志调用会让回滚报 `command not found`。本文 §3.6 最初写的落地顺序（先改这三个函数）因此作废 | `setup-ip.sh:169`、`kvm-setup.sh` 的同名变量 | 已确认（读代码） | §3.13：日志加在调用点（`run_chg`） |

## 7. 与升级维护手册的衔接：升级链先做

《Kubernetes 版本升级与基本维护命令手册》（`docs/k8s-upgrade-maintenance.md`，v0.29）第九节已经给了映射表（9.1）、落地顺序（9.2）和手工实施的禁区（9.3）。你定的顺序是先做它、再一起补日志和测试，所以这一节只回答两件事：9.2 的每个动作要配哪些用例和日志（7.2），以及对照本仓库的代码和镜像流程，手册还漏了什么（7.3）。日志和测试的通用做法仍在 §3、§4，这里不重复。

### 7.1 先落红测再动手

9.2 要改的函数里，现在有用例的只有两个：`install_k8s_pkgs`（一条，只断言 dnf 参数的引号）和 `do_drain`（一条，只断言 `--force`）。`resolve_series_version`、`etcd-backup` / `etcd-verify` / `etcd-restore`、`certs-renew`、`upgrade-plan` / `upgrade-control` / `upgrade-node`、两家族的 `do_k8s_update` 一条断言都没有。

在没有用例的函数上做 9.2 里那样的大改（恢复顺序整体调换、新增 HA 编排），出了 error 分不清是改坏的还是本来就坏的。所以每个动作都按这个顺序做：按手册的目标行为写红测 → 改到绿 → 在改动的每一步接日志（接入点见 7.2）。9.2 的验收只写了跑现有的 `run.sh k8s-ops`，新行为不在现有套件的覆盖里，新用例要和改动一起交。

### 7.2 手册 9.2 逐项：要配的用例和日志

| 9.2 的动作 | 要配的用例 | 日志接入点 |
|---|---|---|
| P0 · etcd 1：`etcdctl_in_pod` 探测并切换 `etcdutl`，备份、校验统一用 `etcdutl snapshot status` | `t_etcd_in_pod_prefers_etcdutl`（镜像里有就用；没有才退回 `etcdctl`）、`t_etcd_verify_uses_etcdutl`、`t_etcd_backup_moves_snapshot_out_of_etcd_dir` | 实际用了哪个工具（镜像里有没有 `etcdutl`）；快照路径、大小、sha256、耗时；跨分区 `mv` 前的磁盘余量 |
| P0 · etcd 2：恢复改为「先移清单 → 等 `crictl ps` 里容器消失 → 再停 kubelet」，统一 `etcdutl snapshot restore` 并带 `--bump-revision 1000000000 --mark-compacted` | 单独成套 `test_etcd.bats`：`t_etcd_restore_order_manifests_before_kubelet`、`t_etcd_restore_waits_for_containers_gone`、`t_etcd_restore_uses_etcdutl_with_bump_revision`、`t_etcd_restore_params_from_manifest`（data-dir 取自 `etcd.yaml`，不写死） | 全仓破坏性最强的操作，每一步一行带时间戳：移走了哪些清单、等容器消失用了几秒、旧数据目录挪到哪、restore 的完整参数、放回顺序、健康检查结果 |
| P0 · etcd 3：HA 按路线 A 编排 | `t_etcd_restore_ha_params_consistent`：同一份快照、相同的 `--initial-cluster` 与 token，只有 `--name` / peer URL 按节点变化；HA 没有显式确认（现有的 `--force`）仍然拒绝。跨节点的先后（全部完成移清单和停 kubelet 才开始 restore）脚本层保证不了，由 GUI 编排或人工把关 | 每个节点记下自己用的是哪份快照（sha256）和成员参数，事后能核对「所有节点同一份」 |
| P0 · 跨 minor 1：`resolve_series_version` 剥 apt epoch | `t_kubeadm_series_version_parsing` 加 epoch 用例（§4.4） | 候选版本列表落盘 |
| P0 · 跨 minor 2：新增 `upgrade-precheck`、`repo-switch` | `t_upgrade_precheck_cgroup_v2`、`t_upgrade_precheck_containerd_by_series`、`t_upgrade_precheck_images_for_target`（7.3 第 1 项）；`t_repo_switch_deb822_points_to_target_series`（`setup-deb.bats`）、`t_repo_switch_dnf_baseurl_and_gpgkey`（`setup-rhel.bats`） | precheck 汇总表：每项检查了什么、实际值、结论，终端打一遍、文件留全量；切源的文件差异进变更台账 |
| P0 · 跨 minor 3：`containerd_version_ok` 按系列分档 | `t_containerd_version_ok_by_series` | 沿用装机 precheck 的现有输出 |
| P1 · 升级动作 1：`upgrade-control` 加「仅首控制面」校验、drain / uncordon、升级前 etcd 备份；`upgrade-node` 按角色区分顺序 | `t_kubeadm_upgrade_control_sequence`、`t_upgrade_control_refuses_non_first_cp`、`t_upgrade_node_role_order`、`t_upgrade_control_backs_up_etcd_and_pki_first`、`t_upgrade_failure_reports_cordon_state`、`t_upgrade_target_refuses_downgrade_and_minor_skip` | 见下面「升级动作要落盘的内容」 |
| P1 · 升级动作 2：CNI 升级沿用本仓库的镜像 / CIDR 改写 | `t_cni_upgrade_keeps_image_rewrite`：改写后的清单里每个镜像都是本仓库用的仓库和 tag，CIDR 等于集群的 podCIDR | 清单来源 URL；每个镜像改写前后各记一行 |
| P1 · 升级动作 3：`install_k8s_pkgs` 按实际安装面解锁 | `t_kubeadm_install_pkgs_unlock_scope`（现有的 `t_install_k8s_pkgs_quotes_dnf_excl_as_single_arg` 保留） | 每个包升级前后的版本进变更台账；apt 的 `&&` 链中途失败时，明示哪个包还停在 unhold |
| P1 · GUI 同步：`builtin.rs` 步骤表、`k8s_mgmt.rs` 的进度表与禁用原因、帮助文案 | `cargo test` 里步骤表和进度表的现有断言跟着改；新增步骤都按 §3.3 的 `[STATUS]` 契约收尾 | 新步骤的说明里写清风险（`etcd-restore` 会停控制面，`upgrade-precheck` 只读）；脚本结尾打印本次落盘的日志路径，从 GUI 的历史里能直接找到 |

**升级动作的目标顺序**（手册 4.1、4.2，用例按这个写，不照现状）：

- `upgrade-control`（第一个控制平面）：仅首控制面校验 → `upgrade-precheck` → etcd 备份（连同 pki）→ unhold kubeadm → 装 kubeadm → `upgrade plan` → `upgrade apply vX.Y.Z --yes` → drain → 装 kubelet / kubectl → `daemon-reload` → 重启 kubelet → uncordon → hold。次版本升级在 `apply` 之后多一步 CNI 升级。
- `upgrade-node`，其余控制平面：装 kubeadm → `upgrade node` → drain → 装 kubelet / kubectl → `daemon-reload` → 重启 kubelet → uncordon。
- `upgrade-node`，Worker：drain → 三包 → `upgrade node` → 重启 kubelet → uncordon。

现状是两种角色都「先 drain，再 `upgrade node`」（`k8s-ops.sh:1137-1151`），控制面上顺序反了；而且 drain 要显式加 `--drain` 才做（`:1123-1128`），手册里两种角色都要 drain，改完后应该默认 drain。两处都锁进 `t_upgrade_node_role_order`。

**升级动作要落盘的内容**（出了 error 时按 §3.1 的 7 个问题对照）：

- 升级前的现场：各节点的版本、`upgrade plan` 的完整输出（现在只打到终端，`k8s-ops.sh:1104`）、etcd 快照路径、pki 备份路径。
- 每一步一行带耗时：cordon → drain（驱逐了几个 Pod、用了多久；超时提示查 PDB）→ 装包（前后版本）→ `upgrade apply` / `upgrade node` → `daemon-reload` → 重启 kubelet → uncordon。
- 失败时：明示节点是不是还停在 cordoned（手册 4.2 的提醒）、kubeadm 包和 kubelet 包现在各是什么版本、下一步该跑哪条命令。
- 升级后的验收（7.3 第 9 项）。

单节点集群还有一条要写进 `upgrade-control` 的确认提示：手册 4.1 写了，drain 控制面会驱逐 CoreDNS，单节点时集群内 DNS 到 uncordon 之前都不可用，节点上的业务 Pod 也会被驱逐。

### 7.3 对照代码和镜像流程，手册还漏的

1. **目标版本的镜像从哪来。** 手册全文没有 `image-repository`、私服、预拉相关的内容，5.0 的前置检查也不查镜像。`kubeadm upgrade apply` 开头会预拉新版本的控制面镜像；换 minor 时 etcd、CoreDNS、kube-proxy 的 tag 都会变。本仓库的集群靠镜像加速或私服，新 tag 不在那儿就卡在预拉——和那次「拉 hello 镜像慢」是同一类问题。建议 `upgrade-precheck` 复用 `do_precheck` 的清单探测（`common.sh:779`）和 `image-source` 的溯源逻辑，按目标版本列清单，逐个核 manifest，再经加速器或私服预拉，每个镜像按 §3.7 记来源、耗时、大小：

   ```bash
   kubeadm config images list --kubernetes-version v1.38.2 --image-repository <kubeadm-config 里的 imageRepository>
   ```

   私服场景还要补一道手工前置：`images.txt` 是从本机已有镜像和运行中的 Pod 生成的（`gen-images.sh`），升级前里面只有旧 tag。先在能出网的机器上把目标版本的镜像 `sync-images.sh push <私服> <镜像…> --pull-missing` 进私服，再开始升级。
2. **pause 镜像。** 手册没提。次版本升级可能换 pause 版本，而 containerd 的 `sandbox_image` 还是装机时写的那个（本仓库写死 `pause:3.10`，`common.sh:4`）。不会马上出错，但和 AGENTS.md「pause 版本必须与 kubeadm 要求一致」不符，`do_precheck` 也只按现有配置查。建议 `upgrade-precheck` 比对目标版本清单里的 pause 和 `sandbox_image`，不一致时提示重跑 `containerd-config`；`PAUSE_IMAGE` 要能按系列取值。
3. **`k8s-update -k <新系列>` 没有脚本侧的闸。** 9.1 里「八、关键注意事项」那一行和 9.3 都点到了这个风险，9.2 却只在 GUI 同步里写了「若顺带改 `k8s-update`」，没有列成动作。现状是 `do_k8s_update`（`deb.sh:526-552`、`rhel.sh:372-395`）直接把源切到新系列并装最新的包。切源的写法（deb 的 deb822 `kubernetes.sources`、rpm 的 `baseurl` / `gpgkey`）已经在 `k8s_repo` 里各有一份（`deb.sh:386-406`、`rhel.sh:282-296`），9.2 新增的 `repo-switch` 不要再抄一份。建议把 `k8s-update` 拆成两步：默认只切源、刷新索引（这就是 5.0.1 要在每个节点做的事，也就是 `repo-switch`），装包要显式加参数，并且只允许同 minor。红测 `t_k8s_update_refuses_minor_bump`。
4. **`resolve_upgrade_target` 不拦降级和跳 minor。** 手册第八节写了「不能跳过次版本」，9.2 没有对应动作。脚本是先装目标版本的 kubeadm 包、再 `upgrade apply`（`k8s-ops.sh:1106-1109`），传一个更低的系列会先把 kubeadm 降级，然后才失败。建议在装包之前比较当前版本：目标更低、或高出不止一个 minor 就拒绝。红测 `t_upgrade_target_refuses_downgrade_and_minor_skip`。
5. **drain 的 `--timeout=5m` 没进 9.2。** 手册第四节的 drain 命令和第八节都带 `--timeout=5m`（让被 PDB 卡住的 drain 显式失败），脚本里 `do_drain`（`k8s-ops.sh:313`）和 `upgrade-node` 的 drain（`:1141`）都没有，卡住时会一直等。现有 `t_drain_force_flag_only_when_requested` 的断言要跟着加这个参数。
6. **升级前的备份会被例行轮转清掉。** `etcd-backup` 默认只留 5 份（`k8s-ops.sh:862-869`），升级前那份和日常备份同名同目录。手册 4.3 要求批次之间留观察窗口，这期间照常做日常备份就会把它挤掉。建议升级前的快照带标记（文件名加 `pre-upgrade`），轮转时跳过。
7. **`upgrade-control` 的升级前备份只有 etcd。** 9.3 的手工路线要求同时备份 `/etc/kubernetes/pki`（第七节补充），9.2 给 `upgrade-control` 的动作没带。一条 `tar` 的事，一起做。
8. **长命令没有心跳。** `run_with_heartbeat` 只有 `setup-deb.sh` 有（`:1041`）；etcd 恢复、证书续期后的等待循环（`k8s-ops.sh:988-992`、`:1040-1043`）各最长 120 秒且完全静默，etcd 快照、ctr 预拉、`kubeadm upgrade apply` 都是直跑，预拉阶段也可能长时间不出行。离 GUI 的 180 秒看门狗不远。§3.4 的 `log_cmd` 已经把心跳并进来，9.2 新写的命令直接走它。
9. **升级后的验收。** 手册 4.3 列了每批的验证点（节点 Ready、版本一致、静态 Pod、CoreDNS / kube-proxy 的镜像）。`upgrade-control` 结束时只打印 kubeadm 版本和本节点信息（`k8s-ops.sh:1114-1115`），`upgrade-node` 只打印 kubelet 版本。建议两个动作末尾加一段验收并写进日志，不通过时打 `[STATUS] failed`，不要打 changed。
10. **AGENTS.md 没有升级 / 恢复这一节。** 现有的高频坑只覆盖初始化和 CNI。9.2 落地后补上四条：先移清单再停 kubelet；恢复用 `etcdutl` 并带 bump-revision；`upgrade apply` 只在第一个控制平面；`k8s-update` 不能跨 minor。
11. **三个小项。**
    - 备份的落点两处不一样：脚本是 `/var/backups/k8s-etcd/etcd-snapshot-*.db`（`k8s-ops.sh:56`、`:858`），手册是 `/var/backups/etcd/etcd-<日期>.db`。手册里注明脚本的落点，免得照手册找不到文件。
    - 9.2 给 `upgrade-precheck` 列的检查项（cgroup、containerd、CRI、CNI、弃用 API）没有节点时间同步；`do_precheck` 已有这段（`common.sh:677-685`），可以直接复用。
    - 5.4 的存储 API 切换在 9.1 标了「无对应动作」，9.2 也没排。它是一次性、要人工判断的操作，建议在 9.2 写明「保持手工」。

### 7.4 本文因此改动的地方

- §0.3、§5：实施顺序最前面加「前置：升级链」。
- §3.4：`log_cmd` 并入心跳。
- §4.4：升级用例改成按手册的目标顺序写，新增 7 条。
- §4.10：目录树加 `test_etcd.bats`，用例前缀加 `t_etcd_*`。
- §6：新增第 14–16 条；新测试抓出来的第 17–21 条。
- §3.12 / §3.13 / §3.14：底座接入操作单、逐脚本清单、风险与开关；§4.11：测试侧操作单。附录 A / B / C 是完整文件，附录 D 是把它们从本文抽回仓库的脚本。

## 附：盘点命令（WSL Debian 下执行，可复现）

```bash
cd /mnt/e/workspace/tools-setup
bash scripts/__tests__/run.sh                                   # 基线：17 套 / 282 用例（接入后：27 套 / 410）
bash tools/shellcheck.sh --full                                 # info 级明细
for f in scripts/*.sh; do dash -n "$f" || echo "dash 不能解析: $f"; done
grep -nE 'no_proxy|NO_PROXY' scripts/*.sh                       # NO_PROXY 的全部写入点与消费点
grep -nE 'no_proxy|NO_PROXY' scripts/__tests__/*.bats           # 对照：测试里只有两处断言
grep -noE "%\{[a-z_]+\}" scripts/*.sh                            # curl -w 取了哪些量（只有 http_code）
grep -nE 'date +%s|\$SECONDS|elapsed' scripts/*.sh               # 哪里统计了耗时
grep -nE "command -v" scripts/*.sh | wc -l                      # 外部命令存在性检查的总数
```

函数级的「吞输出 / 静默变更」扫描已固化为 `tools/log-gaps.sh`（附录 A.3，读数见 §3.11）。

## 附录 A：日志底座（3 个新文件）

代码块首行的 `path=` 是仓库相对路径。三份都是新文件，整块复制即可；`log-gaps.sh` 只在开发机上用，不分发。

### A.1 `tools/script-src/log.sh`

规范源。内嵌进 15 个脚本的那一份必须和它逐字一致（`embed-modules.sh` 负责刷新，`t_log_module_parity` 负责比对）。


````bash path=tools/script-src/log.sh
# 统一日志模块（规范源：tools/script-src/log.sh；生成物由 gen-setup.sh 经模板占位符注入，独立脚本内嵌同一份并逐字校验）
# 注意：本文件会原样进入生成物，注释里不能出现生成器的占位符写法（gen-setup.sh 见到会判为残留）。
# 目的：出了 error 能快速定位。终端输出保持原样，文件里比终端多三样：
#   1) 全量抄送（.log）：终端看到的每一行（含命令自己的输出和报错）按原样落盘
#   2) 事件（.evt）：带墙上时钟和相对秒数的步骤起止、耗时、被吞命令的输出与退出码、变更
#   3) 失败现场：die / on_error 时自动采集本脚本登记的领域（log_diag_register）
# 红线：[STATUS] / ---…--- 等契约行原样经过，不加前缀、不打时间戳（时间戳只进文件）。
# 环境变量:
#   LOG_DIR              日志根目录（默认 /var/log/linux-setup）；设为空值 = 不落盘
#   LOG_TEE=1            全量抄送开关（0 = 只记事件；此时没有心跳）
#   LOG_SLOW_SECS=30     log_cmd 耗时达到它就在终端打 [warn] slow
#   LOG_KEEP=30          每个脚本保留最近多少次运行
#   LOG_MAX_CAPTURE=4000 被吞命令 / 现场的单条输出写进文件的最大字符数
#   HEARTBEAT_INTERVAL   log_cmd 包装的命令多少秒没有新输出就打一行 still running（默认 60；0 = 关）
#   LOG_HB_POLL=5        心跳检查的间隔秒
#   TRACE=0              1 = set -x 追踪只写事件文件，终端不变
LOG_DIR="${LOG_DIR-/var/log/linux-setup}"
LOG_NAME="" LOG_FILE="" LOG_EVT="" LOG_START=0 LOG_PID="" LOG_HB_PID=""
LOG_AT_EXIT=()
LOG_DIAG_DOMAIN="${LOG_DIAG_DOMAIN:-}"

_log_mask() { # 过滤器：URL 里的密码、--password/--token 的值打码；含 __SECRET__ 的整行只留占位
    #      用法：printf '%s\n' "$text" | _log_mask
    sed -E 's#(://[^:/@ ]+):[^@/ ]+@#\1:***@#g; s#(--?(password|passwd|pass|token|secret)[= ])[^ ]+#\1***#g; s#^.*__SECRET__.*$#[redacted: contains __SECRET__]#'
}

_log_ts() { date '+%F %T'; }

_log_num() { # $1=变量名 $2=默认值：取环境里给的值，不是非负整数就回退默认
    local v="${!1:-$2}"
    case "$v" in ''|*[!0-9]*) v="$2" ;; esac
    printf -v "$1" '%s' "$v"
}

_log_evt() { # 只进事件文件：墙上时钟 + 相对秒数 + 文本
    [ -n "$LOG_EVT" ] || return 0
    printf '%s [+%ds] %s\n' "$(_log_ts)" "$((SECONDS - LOG_START))" "$*" | _log_mask >> "$LOG_EVT" || true
}

_log_evt_block() { # $1=标题行 $2=多行文本（缩进后跟在标题后面，超过 LOG_MAX_CAPTURE 截断）
    [ -n "$LOG_EVT" ] || return 0
    local head="$1" body="$2" max="${LOG_MAX_CAPTURE:-4000}"
    [ "${#body}" -le "$max" ] || body="${body:0:$max}
... ($((${#body} - max)) more chars truncated)"
    _log_evt "$head"
    [ -n "$body" ] || return 0
    printf '%s\n' "$body" | _log_mask | sed 's/^/      | /' >> "$LOG_EVT" || true
}

log_header() { # 事件文件头：出问题时最先要看的环境
    echo "# name: $LOG_NAME   version: ${VERSION:-?}   bash: $BASH_VERSION"
    echo "# date: $(date '+%F %T %z')   host: $(hostname 2>/dev/null)"
    echo "# os: $(grep -E '^(ID|VERSION_ID|PRETTY_NAME)=' /etc/os-release 2>/dev/null | tr '\n' ' ')   kernel: $(uname -r 2>/dev/null)"
    echo "# user: uid=$EUID sudo_user=${SUDO_USER:-}   cmdline: $(tr '\0' ' ' </proc/$$/cmdline 2>/dev/null)"
    echo "# proxy(session): http_proxy=${http_proxy:+set} https_proxy=${https_proxy:+set} no_proxy=${no_proxy:-${NO_PROXY:-}}"
}

log_init() { # log_init [名称]：放在 main() 的第一行。建本次的 .log/.evt，之后终端输出自动抄送
    LOG_NAME="${1:-${0##*/}}"; LOG_NAME="${LOG_NAME%.sh}"
    case "$LOG_NAME" in *[!A-Za-z0-9._-]*|'') LOG_NAME=setup ;; esac
    LOG_START=$SECONDS
    LOG_FILE=""; LOG_EVT=""; LOG_HB_PID=""
    LOG_PID=$BASHPID
    local dir="$LOG_DIR/$LOG_NAME" run
    [ -n "$LOG_DIR" ] || return 0                  # LOG_DIR 设为空值 = 不落盘
    _log_num LOG_SLOW_SECS 30; _log_num LOG_KEEP 30; _log_num LOG_MAX_CAPTURE 4000
    _log_num HEARTBEAT_INTERVAL 60; _log_num LOG_HB_POLL 5
    mkdir -p "$dir" 2>/dev/null || return 0        # 不是 root、目录只读：不落盘，也不打扰终端
    run="$(date +%Y%m%d-%H%M%S)-$$"
    LOG_EVT="$dir/$run.evt"
    : >> "$LOG_EVT" 2>/dev/null && chmod 600 "$LOG_EVT" 2>/dev/null || { LOG_EVT=""; return 0; }
    log_header >> "$LOG_EVT"
    if [ "${LOG_TEE:-1}" = "1" ]; then
        LOG_FILE="$dir/$run.log"
        : >> "$LOG_FILE" 2>/dev/null && chmod 600 "$LOG_FILE" 2>/dev/null || LOG_FILE=""
    fi
    if [ -n "$LOG_FILE" ]; then
        exec > >(tee -a "$LOG_FILE") 2>&1       # 之后 stdout / stderr 都原样经过 tee，终端不变
    fi
    trap '_log_exit' EXIT
    if [ "${TRACE:-0}" = "1" ]; then            # set -x 只进事件文件
        exec {LOG_XTRACE_FD}>>"$LOG_EVT"
        BASH_XTRACEFD=$LOG_XTRACE_FD
        PS4='+[${SECONDS}s] ${BASH_SOURCE##*/}:${LINENO}:${FUNCNAME[0]:-} '
        set -x
    fi
    local -a runs=()
    local f
    for f in "$dir"/[0-9]*-[0-9]*; do           # 轮转：同名脚本只留最近 LOG_KEEP 次
        [ -e "$f" ] || continue
        f="${f##*/}"; f="${f%.*}"
        case " ${runs[*]-} " in *" $f "*) ;; *) runs+=("$f") ;; esac
    done
    if [ "${#runs[@]}" -gt "$LOG_KEEP" ]; then
        for f in "${runs[@]:0:$(( ${#runs[@]} - LOG_KEEP ))}"; do rm -f "$dir/$f.log" "$dir/$f.evt"; done
    fi
}

log_at_exit() { # log_at_exit <函数名>…：退出时（结论行之后）依次调用。脚本原有的 EXIT trap 改成登记到这里，
    LOG_AT_EXIT+=("$@")   # 不要在 log_init 之后再挂 EXIT trap（会盖掉 _log_exit，结论行就没了）
}

_log_exit() { # EXIT trap。管道 / ( ) 子 shell 会继承本 trap：不是 log_init 所在的那个 shell 就直接返回
    local rc=$?
    [ "$BASHPID" = "$LOG_PID" ] || return "$rc"
    trap - EXIT
    _log_hb_stop
    [ -z "$LOG_EVT" ] || _log_evt "exit  rc=$rc ($((SECONDS - LOG_START))s)"
    [ -z "$LOG_FILE" ] || printf '[info] log: %s (events: %s)\n' "$LOG_FILE" "$LOG_EVT"
    local fn
    for fn in ${LOG_AT_EXIT[@]+"${LOG_AT_EXIT[@]}"}; do "$fn"; done
    exit "$rc"
}

log_info() { echo "[info] $*"; _log_evt "[info] $*"; }
log_ok() { echo "[ok] $*"; _log_evt "[ok] $*"; }
log_warn() { echo "[warn] $*" >&2; _log_evt "[warn] $*"; }
log_error() { echo "[ERROR] $*" >&2; _log_evt "[error] $*"; }

_log_hb_start() { # $1=标签：后台盯着抄送文件，HEARTBEAT_INTERVAL 秒没有新输出就打一行心跳
    LOG_HB_PID=""
    [ -n "$LOG_FILE" ] && [ "${HEARTBEAT_INTERVAL:-60}" -gt 0 ] 2>/dev/null || return 0
    local label="$1" parent=$BASHPID poll="${LOG_HB_POLL:-5}" every="${HEARTBEAT_INTERVAL:-60}"
    (
        local last idle=0 now
        last=$(wc -c <"$LOG_FILE" 2>/dev/null || echo 0)
        while :; do
            sleep "$poll" >/dev/null 2>&1 || break
            kill -0 "$parent" 2>/dev/null || exit 0     # 父进程没了（被 kill）就退出，不留孤儿
            now=$(wc -c <"$LOG_FILE" 2>/dev/null || echo 0)
            if [ "$now" != "$last" ]; then last=$now; idle=0; continue; fi
            idle=$((idle + poll))
            if [ "$idle" -ge "$every" ]; then
                printf '[info] still running: %s (%ss without output)\n' "$label" "$idle"
                idle=0
            fi
        done
    ) &
    LOG_HB_PID=$!
}

_log_hb_stop() {
    [ -n "$LOG_HB_PID" ] || return 0
    kill "$LOG_HB_PID" 2>/dev/null || true
    wait "$LOG_HB_PID" 2>/dev/null || true
    LOG_HB_PID=""
}

log_cmd() { # log_cmd <标签> <命令…>：命令照常前台直跑（输出原样、可 Ctrl-C）；外层记起止与耗时，
            # 静默过久打心跳，失败时终端 [warn] 并原样返回退出码（set -e 下与直跑一样中止脚本）
    local label="$1"; shift
    local t0=$SECONDS rc=0 took
    _log_evt "run   [$label] $*"
    _log_hb_start "$label"
    "$@" || rc=$?
    _log_hb_stop
    took=$((SECONDS - t0))
    _log_evt "done  [$label] rc=$rc ${took}s"
    if [ "$rc" -ne 0 ]; then
        log_warn "$label failed (exit=$rc, ${took}s)"
    elif [ "$took" -ge "${LOG_SLOW_SECS:-30}" ]; then
        log_warn "$label slow: took ${took}s (threshold ${LOG_SLOW_SECS:-30}s)"
    fi
    return "$rc"
}

log_try() { # log_try <标签> <命令…>：替代「cmd || true」里失败会影响后续的写法——不中止，但终端 [warn]
    local label="$1"; shift
    local t0=$SECONDS rc=0
    _log_evt "try   [$label] $*"
    "$@" || rc=$?
    _log_evt "done  [$label] rc=$rc $((SECONDS - t0))s"
    [ "$rc" -eq 0 ] || log_warn "$label failed (exit=$rc, $((SECONDS - t0))s) - continuing"
    return 0
}

log_probe() { # log_probe <标签> <命令…>：替代条件里的「cmd >/dev/null 2>&1」——终端安静，命令 / 输出 / 退出码只进文件
    local label="$1"; shift
    local rc=0 out
    out=$("$@" 2>&1) || rc=$?
    _log_evt_block "probe [$label] rc=$rc :: $*" "$out"
    return "$rc"
}

log_swallow() { # log_swallow <标签> <命令…>：替代「cmd >/dev/null 2>&1 || true」——终端安静、退出码归零
    log_probe "$@" || true
    return 0
}

log_chg() { # log_chg <动作> <对象> [结果 / 备份路径]：终端一行 + 事件 + 跨次台账 LOG_DIR/changes.log
    local act="$1" obj="$2" res="${3:-}"
    if [ -n "$res" ]; then echo "[chg] $act $obj -> $res"; else echo "[chg] $act $obj"; fi
    [ -z "$LOG_EVT" ] || _log_evt "chg   $act $obj${res:+ -> $res}"
    [ -s "$LOG_EVT" ] || return 0
    printf '%s %s %s %s%s\n' "$(_log_ts)" "$LOG_NAME" "$act" "$obj" "${res:+ -> $res}" \
        | _log_mask >> "$LOG_DIR/changes.log" || true
}

log_env_proxy() { # log_env_proxy <用途>：出网前记一行「会话和环境文件各自的代理与豁免」（只进文件）
    local f="${ENV_PROXY_FILE:-${KVM_ENV_PROXY_FILE:-/etc/environment}}" sess file
    sess="session: http_proxy=${http_proxy:-${HTTP_PROXY:-}} https_proxy=${https_proxy:-${HTTPS_PROXY:-}} no_proxy=${no_proxy:-${NO_PROXY:-}}"
    # grep 无匹配返回 1：set -e + pipefail 下会让整条赋值失败、直接中止脚本
    # （没跑过代理接入的机器，环境文件里就没有代理行），必须兜成空串
    file="file($f): $( { grep -iE '^(export[[:space:]]+)?(http|https|no|all)_proxy=' "$f" 2>/dev/null || true; } | tr '\n' ' ')"
    _log_evt "proxy [$1] $sess | $file"
    return 0
}

log_net() { # log_net <标签> <命令…>：出网命令 = 记路线 + log_cmd（起止、耗时、心跳、慢告警）
    local label="$1"; shift
    log_env_proxy "$label"
    log_cmd "$label" "$@"
}

log_diag_register() { LOG_DIAG_DOMAIN="$*"; }   # 领域（可写多个）：network / kvm / containerd / k8s / docker / registry / time / net

_log_diag_cmds() { # 每个领域一份清单，一行一条命令；写进事件文件，逐条超时，失败不影响脚本
    case "$1" in
        network) cat <<'D'
ip -br addr
ip route
nmcli -t -f NAME,DEVICE,STATE con show
netplan status
ls -l /etc/netplan
journalctl -u NetworkManager -u systemd-networkd -n 30 --no-pager
cat /run/linux-setup-net-rollback/state 2>/dev/null
cat /run/linux-setup-net-rollback/apply.log 2>/dev/null
cat /run/linux-setup-net-rollback/last.log 2>/dev/null
D
            ;;
        kvm) cat <<'D'
virsh list --all
systemctl is-active libvirtd virtqemud
journalctl -u libvirtd -u virtqemud -n 30 --no-pager
df -h /var/lib/libvirt
cat /run/linux-setup-net-rollback/state 2>/dev/null
cat /run/linux-setup-net-rollback/apply.log 2>/dev/null
cat /run/linux-setup-net-rollback/last.log 2>/dev/null
D
            ;;
        containerd) cat <<'D'
containerd --version
crictl info
crictl images
systemctl show -p MainPID,ActiveEnterTimestamp containerd
journalctl -u containerd -n 40 --no-pager
D
            ;;
        k8s) cat <<'D'
kubectl get node -o wide
kubectl get pod -A -o wide
crictl pods
crictl ps -a
journalctl -u kubelet -n 40 --no-pager
D
            ;;
        docker) cat <<'D'
docker info
docker ps -a
systemctl show -p MainPID,ActiveEnterTimestamp docker
journalctl -u docker -n 30 --no-pager
D
            ;;
        registry) cat <<'D'
docker ps -a --filter name=registry
docker logs --tail 30 registry
ss -ltnp
df -h /data
D
            ;;
        time) cat <<'D'
timedatectl
chronyc sources -v
chronyc tracking
systemctl status chrony systemd-timesyncd --no-pager
D
            ;;
        net) cat <<'D'
ip route
cat /etc/resolv.conf
grep -iE '^(export[[:space:]]+)?(http|https|no|all)_proxy=' /etc/environment
systemctl show -p MainPID,ActiveEnterTimestamp containerd docker
D
            ;;
        *)  printf '# unknown diag domain: %s\n' "$1" ;;
    esac
}

log_diag() { # log_diag <领域>：现场写进事件文件；die / on_error 自动调用，也可以手工调
    local domain="$1" cmd
    [ -n "$LOG_EVT" ] || return 0
    _log_evt "--- diag($domain) begin ---"
    local -a args
    while IFS= read -r cmd; do
        case "$cmd" in ''|'#'*) continue ;; esac
        read -r -a args <<< "$cmd"
        log_diag_run "${args[@]}"
    done <<< "$(_log_diag_cmds "$domain")"
    _log_evt "--- diag($domain) end ---"
    return 0
}

log_diag_run() { # $@=一条命令：10 秒超时，输出（截断）与退出码写进事件文件
    local rc=0 out
    out=$(timeout 10 "$@" 2>&1) || rc=$?
    _log_evt_block "diag  rc=$rc :: $*" "$out"
    return 0
}

_log_diag_all() { # 登记了哪些领域就采哪些。采集期间终端各打一行，不让 GUI 看门狗误判
    local d
    [ -n "$LOG_EVT" ] || return 0
    for d in $LOG_DIAG_DOMAIN; do
        printf '[info] diag: collecting %s ...\n' "$d"
        log_diag "$d"
    done
    printf '[info] diag: saved to %s\n' "$LOG_EVT"
    return 0
}

log_on_die() { # die() 里 exit 1 之前调用（die 自己的终端文案先出完）：记「谁在哪一行 die」并采现场
    local src="${BASH_SOURCE[2]:-${BASH_SOURCE[1]:-}}"
    _log_evt "die  $* (at ${FUNCNAME[2]:-}-${src##*/}:${BASH_LINENO[1]:-0})"
    _log_diag_all
    return 0
}

log_on_error() { # on_error() 里 local 那行之后调用：$1=rc $2=失败的命令 $3=行号
    _log_evt "abort rc=$1 at line $3 :: $2"
    _log_diag_all
    return 0
}
````

### A.2 `tools/embed-modules.sh`

`bash tools/embed-modules.sh <retry|log> [--add]`：刷新各独立脚本里的模块块；`--add` 给还没有标记的脚本插一对标记和正文。3 个生成物由模板负责，脚本会跳过；内容没变的文件不重写（不扰动 mtime）。


````bash path=tools/embed-modules.sh
#!/usr/bin/env bash
# ============================================================
# embed-modules.sh —— 把规范模块内嵌进各独立脚本
#
# 用法: bash tools/embed-modules.sh <retry|log> [--add]
#   <模块>  规范源是 tools/script-src/<模块>.sh
#   不带 --add：只刷新 scripts/ 下已经带「>>> XXX-MODULE-BEGIN」标记行的脚本
#   --add     对还没有该标记的独立脚本，在第一个函数定义之前插一对空标记行，再一起刷新
#
# 脚本按单文件分发（脚本内嵌进 exe，远端机器只有这一个文件），所以规范模块要整段复制进
# 每个独立脚本；逐字一致由 scripts/__tests__ 的 parity 用例把关，改了规范源就跑一遍本脚本。
# 生成物（setup-deb.sh / setup-rhel.sh / kvm-setup.sh）走模板占位符，由 gen-setup.sh 注入，这里不碰。
# 内容没变的文件不重写（避免无谓的 mtime 变化）。
# ============================================================
set -Eeuo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SRC="$ROOT/tools/script-src"
GENERATED="setup-deb.sh setup-rhel.sh kvm-setup.sh"

die() { echo "[ERROR] embed-modules.sh: $*" >&2; exit 1; }

[ $# -ge 1 ] || { sed -n '2,/^# =====*$/p' "${BASH_SOURCE[0]}" | sed '$d' | sed 's/^# \{0,1\}//'; exit 1; }
name="$1"; shift
add=0
while [ $# -gt 0 ]; do
    case "$1" in
        --add) add=1; shift ;;
        *) die "unknown argument: $1" ;;
    esac
done
[ -s "$SRC/$name.sh" ] || die "missing canonical module: tools/script-src/$name.sh"
upper="$(printf '%s' "$name" | tr '[:lower:]' '[:upper:]')"
begin="# >>> $upper-MODULE-BEGIN (copied from tools/script-src/$name.sh; keep in sync) >>>"
end="# <<< $upper-MODULE-END <<<"

is_generated() {
    local g
    for g in $GENERATED; do [ "$1" = "$g" ] && return 0; done
    return 1
}

# 在第一个函数定义（行首 name() {）之前插一对空标记行；已经在别的模块块（如 RETRY）里的函数不算，
# 没有函数定义的文件跳过
add_markers() { # $1=文件
    local tmp="$1.tmp.$$"
    if ! grep -q '^[A-Za-z_][A-Za-z0-9_]*() *{' "$1"; then
        echo "[warn] no function definition found, markers not added: ${1#$ROOT/}"
        return 0
    fi
    awk -v begin="$begin" -v end="$end" '
        BEGIN { inmod = 0; done = 0 }
        /^# >>> [A-Z]+-MODULE-BEGIN/ { inmod = 1 }
        /^# <<< [A-Z]+-MODULE-END/ { inmod = 0; print; next }
        !inmod && !done && /^[A-Za-z_][A-Za-z0-9_]*\(\) *\{/ { print begin; print end; print ""; done = 1 }
        { print }
    ' "$1" > "$tmp"
    mv -f "$tmp" "$1"
}

# 标记块之间的内容整段换成规范源；标记行原样保留
refresh() { # $1=文件
    local tmp="$1.tmp.$$"
    awk -v begin="# >>> $upper-MODULE-BEGIN" -v end="# <<< $upper-MODULE-END" -v mod="$SRC/$name.sh" '
        index($0, begin) == 1 { print; while ((getline line < mod) > 0) print line; inblock = 1; next }
        inblock && index($0, end) == 1 { inblock = 0; print; next }
        !inblock { print }
    ' "$1" > "$tmp"
    if cmp -s "$1" "$tmp"; then
        rm -f "$tmp"
    else
        mv -f "$tmp" "$1"
        echo "[ok] embedded $name.sh -> ${1#$ROOT/}"
    fi
}

f=""
for f in "$ROOT"/scripts/*.sh; do
    is_generated "${f##*/}" && continue
    if ! grep -q "^# >>> $upper-MODULE-BEGIN" "$f"; then
        [ "$add" = "1" ] || continue
        add_markers "$f"
    fi
    refresh "$f"
done
````

### A.3 `tools/log-gaps.sh`

盘点 + 棘轮。只读扫描，不改任何文件（`--update` 只写基线文件）。


````bash path=tools/log-gaps.sh
#!/usr/bin/env bash
# ============================================================
# log-gaps.sh —— 日志缺口盘点与棘轮
#
# 用法: bash tools/log-gaps.sh                  打印每个脚本的缺口表
#       bash tools/log-gaps.sh --list-unwrapped  另列出到现在还没有计时 / 心跳包装的出网命令（文件:行）
#       bash tools/log-gaps.sh --check          与 scripts/__tests__/log-gaps.baseline 比较：
#                                               「坏」指标只许下降，「好」指标只许上升，否则非零退出
#       bash tools/log-gaps.sh --update         用当前结果覆盖基线（修好一批后跑一次并一起提交）
#
# 指标都是按行扫描得到的量级数据（不看语义），回答「接入到哪了、有没有回退」：
#   swallow      函数体内把输出丢给 /dev/null 的行
#   full         其中 stdout / stderr 都丢掉的行
#   ortrue       「|| true」的行
#   unlogged     改了系统却一条输出都没有的函数（改系统的命令清单见 MUT_RE，是启发式）
#   outbound     出网命令所在的行
#   unwrapped    出网行里，既不在包装器调用行上、所在函数也没被 log_cmd / log_net / log_try /
#                run_with_heartbeat / retry_run 包住的（目标是 0：每个出网动作都有起止与耗时）
#   logcalls     用了日志模块的行（只许涨）
#   init/die/err main() 里有 log_init；die / on_error 接了钩子（1 = 是）
# 生成物（setup-deb / setup-rhel / kvm-setup）按 scripts/ 下的产物统计，和分发出去的一致。
# 扫描会跳过注释和 heredoc 正文。
# ============================================================
set -Eeuo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BASE="$ROOT/scripts/__tests__/log-gaps.baseline"
# shellcheck disable=SC2016
FILES="$(ls "$ROOT"/scripts/*.sh | LC_ALL=C sort)"

mode="${1:-}"
LIST=0
case "$mode" in
    --list-unwrapped) LIST=1 ;;
    ''|--check|--update) ;;
    *) echo "usage: bash tools/log-gaps.sh [--list-unwrapped|--check|--update]" >&2; exit 2 ;;
esac

# 被包装器调用的函数名（包装行上的每个词，只要是本仓库定义过的函数，都算）
WRAPPED="$(awk -v q="'" '
    FNR == 1 { n = split(files, fl, "\n"); for (i = 1; i <= n; i++) while ((getline l < fl[i]) > 0) if (match(l, /^[A-Za-z_][A-Za-z0-9_]*\(\) *\{/)) { f = substr(l, 1, RLENGTH); sub(/\(\).*/, "", f); known[f] = 1 } }
    /log_(cmd|net|try)[[:space:]]|run_with_heartbeat[[:space:]]|retry_run(_to)?[[:space:]]/ {
        for (i = 1; i <= NF; i++) { t = $i; gsub(/["\\]/, "", t); gsub(q, "", t); if (t in known) hit[t] = 1 }
    }
    END { for (t in hit) printf "%s ", t }
' files="$FILES" $FILES)"

scan() { # $1=1 时把未包装的出网行按「文件:行」列出来
    awk -v wrapped="$WRAPPED" -v list="$1" -v q="'" '
        function flush_fn() {
            if (fn != "" && f_mut > 0 && f_log == 0) unlogged++
            f_mut = 0; f_log = 0
        }
        function flush() {
            flush_fn()
            printf "%-24s %8d %6d %7d %9d %9d %11d %10d %5d %5d %5d\n", file, swallow, full, ortrue, unlogged, outbound, unwrapped, logcalls, init, dieh, errh
            ts += swallow; tf += full; to += ortrue; tu += unlogged; tb += outbound; tw += unwrapped; tl += logcalls
            ti += init; td += dieh; te += errh; tn++
        }
        function heredoc_name(line,    rest, i, m) {   # 一行里最后一个 << 名称（没有则空串）；忽略 <<< 和位移
            rest = line; m = ""
            while ((i = index(rest, "<<")) > 0) {
                rest = substr(rest, i + 2)
                if (substr(rest, 1, 1) == "<") { rest = substr(rest, 2); continue }
                if (match(rest, hd_re)) { m = substr(rest, 1, RLENGTH); gsub(/^-/, "", m); gsub(q, "", m) }
            }
            return m
        }
        BEGIN {
            n = split(wrapped, w, " "); for (i = 1; i <= n; i++) if (w[i] != "") isw[w[i]] = 1
            hd_re = "^-?" q "?[A-Za-z_][A-Za-z0-9_]*" q "?"
            MUT_RE = "nmcli|virsh|systemctl[[:space:]]+(restart|start|stop|enable|disable|daemon-reload|mask|unmask|reload)|\
^(apt-get|apt)[[:space:]]+install|(apt-get|apt)[[:space:]]+install|(dnf|yum)[[:space:]].*install|\
(^|[^[:alnum:]_])(rm|mv|cp|mkdir|chmod|chown|ln|tee|truncate)[[:space:]]+-|write_file|cat[[:space:]]+[24&]?[>]|\
>[[:space:]]*\"?\\$?[A-Za-z_{]*(/etc/|/usr/|/var/)|sysctl[[:space:]]+-w|timedatectl[[:space:]]+set|useradd|groupadd|\
kubectl[[:space:]]+(apply|create|delete|patch|edit|label|annotate|taint|cordon|uncordon|drain)|\
kubeadm[[:space:]]+(init|reset|join|upgrade)|crictl[[:space:]]+(rmi|pullo)"
            LOG_RE = "echo[[:space:]]|printf[[:space:]]|log_(cmd|net|try|probe|swallow|chg|info|ok|warn|error|diag)|\
(^|[^[:alnum:]_])(ok|warn|err|info|log|die)[[:space:]]|\\\$\{?(GREEN|RED|YELLOW|NC)"
            OUT_RE = "curl[[:space:]]|wget[[:space:]]|wget_for_url|proxy_route_wget|ctr[[:space:]].*[[:space:]]pull|\
crictl[[:space:]].*[[:space:]]pull|docker[[:space:]].*[[:space:]]pull|skopeo[[:space:]]|\
apt-get[[:space:]]+(install|update)|apt[[:space:]]+(install|update)|(dnf|yum)[[:space:]]+-y[[:space:]]+(install|upgrade)|\
kubeadm[[:space:]]+(init|upgrade apply)"
            # 只是提到命令、并没有执行它的行：echo/printf 文案、need_cmd、command -v、字符串赋值
            NOTCMD_RE = "^[[:space:]]*(echo|printf)[[:space:]]|need_cmd[[:space:]]|command[[:space:]]+-v[[:space:]]|^[[:space:]]*[A-Za-z_][A-Za-z0-9_]*=[" q "]"
            WRAP_RE = "log_(cmd|net|try)[[:space:]]|run_with_heartbeat[[:space:]]|retry_run(_to)?[[:space:]]"
            printf "%-24s %8s %6s %7s %9s %9s %11s %10s %5s %5s %5s\n", "script", "swallow", "full", "||true", "unlogged", "outbound", "unwrapped", "logcalls", "init", "die", "err"
        }
        FNR == 1 { if (NR > 1) flush(); file = FILENAME; sub(/.*\//, "", file); sub(/\.sh$/, "", file); fn = ""; infn = 0; hd = ""
                    swallow = 0; full = 0; ortrue = 0; unlogged = 0; outbound = 0; unwrapped = 0; logcalls = 0; init = 0; dieh = 0; errh = 0; f_mut = 0; f_log = 0 }
        hd != "" { if ($0 == hd) hd = ""; next }          # heredoc 正文：跳过
        /^[[:space:]]*#/ { next }                           # 注释：跳过（heredoc 起始行不能是注释，先判 heredoc）
        {
            code = $0
            h = heredoc_name(code)
            if (h != "") hd = h
        }
        /^[A-Za-z_][A-Za-z0-9_]*\(\) *\{/ {
            if ($0 ~ /\}[[:space:]]*$/) next                  # 单行函数（ok() { echo …; }）：同一行就闭合了
            if (!infn) { fn = $0; sub(/\(\).*/, "", fn); infn = 1 }
            next
        }
        infn && /^}/ { flush_fn(); fn = ""; infn = 0; next }
        infn {
            if (fn ~ /^_?log_/) next                       # 日志模块自身（内嵌的 log_* / _log_*）不计
            if (code ~ />[[:space:]]*\/dev\/null/) { swallow++; if (code ~ />[[:space:]]*\/dev\/null[[:space:]]+2>&1|&>[[:space:]]*\/dev\/null/) full++ }
            if (code ~ /\|\|[[:space:]]*true/) ortrue++
            if (code ~ MUT_RE) f_mut++
            if (code ~ LOG_RE) f_log++
            if (code ~ /log_(cmd|net|try|probe|swallow|chg|info|ok|warn|error|diag)[[:space:]]|run_with_heartbeat[[:space:]]/) logcalls++
            if (code ~ OUT_RE && code !~ NOTCMD_RE) {
                outbound++
                if (code !~ WRAP_RE && !(fn in isw)) { unwrapped++; if (list == "1") lst[++nl] = sprintf("  %-20s %5d  %-28s %s", file, FNR, fn, code) }
            }
            if (fn == "main" && code ~ /^[[:space:]]+log_init[[:space:]]/) init = 1
            if (fn == "die" && code ~ /log_on_die[[:space:]]/) dieh = 1
            if (fn == "on_error" && code ~ /log_on_error[[:space:]]/) errh = 1
        }
        END {
            if (NR > 0) flush()
            printf "%-24s %8d %6d %7d %9d %9d %11d %10d %5d %5d %5d\n", "TOTAL (" tn ")", ts, tf, to, tu, tb, tw, tl, ti, td, te
            if (list == "1" && nl > 0) {
                printf "\n%-22s %5s  %-28s %s\n", "unwrapped outbound", "line", "function", "command"
                for (i = 1; i <= nl; i++) printf "%s\n", lst[i]
            }
        }
    ' $FILES
}

raw="$(scan "${LIST:-0}")"

case "$mode" in
    --check)
        [ -f "$BASE" ] || { echo "[ERROR] baseline missing: $BASE (run: bash tools/log-gaps.sh --update)" >&2; exit 2; }
        printf '%s\n' "$raw" | awk -v base="$BASE" '
            NR == 1 || /^TOTAL/ { next }
            function bad(m) { return m == "swallow" || m == "full" || m == "ortrue" || m == "unlogged" || m == "unwrapped" }
            { cur[$1, "swallow"] = $2; cur[$1, "full"] = $3; cur[$1, "ortrue"] = $4; cur[$1, "unlogged"] = $5; cur[$1, "outbound"] = $6
              cur[$1, "unwrapped"] = $7; cur[$1, "logcalls"] = $8; cur[$1, "init"] = $9; cur[$1, "die"] = $10; cur[$1, "err"] = $11; seen[$1] = 1 }
            END {
                while ((getline line < base) > 0) {
                    if (line == "" || line ~ /^#/) continue
                    split(line, f, /[[:space:]]+/); key = f[1] SUBSEP f[2]; basev[key] = f[3] + 0; metric[f[2]] = 1; anybase = 1
                }
                if (!anybase) { print "[ERROR] baseline is empty"; exit 2 }
                n = 0
                for (k in cur) {
                    split(k, p, SUBSEP); m = p[2]
                    if (!((p[1] SUBSEP m) in basev)) continue          # 新指标 / 新脚本：只提示，不判失败
                    v = cur[k] + 0; b = basev[k]
                    if (bad(m) ? v > b : v < b) { printf "[FAIL] %-22s %-10s %d -> %d (%s)\n", p[1], m, b, v, bad(m) ? "got worse" : "regressed"; n++ }
                }
                if (n > 0) { printf "%d metric(s) worse than %s — fix them, or if the change is intended run: bash tools/log-gaps.sh --update\n", n, base; exit 1 }
                print "[ok] log gaps: no metric is worse than the baseline"
            }'
        ;;
    --update)
        mkdir -p "$(dirname "$BASE")"
        { echo "# log-gaps.sh 的基线：bash tools/log-gaps.sh --update 生成，--check 用来卡「只降不升」。"
          echo "# 格式：<脚本> <指标> <值>。改好一批后重新生成并一起提交。"
          printf '%s\n' "$raw" | awk 'NR > 1 && !/^TOTAL/ {
              n = split("swallow full ortrue unlogged outbound unwrapped logcalls init die err", m, " ")
              for (i = 1; i <= n; i++) printf "%s %s %s\n", $1, m[i], $(i + 1) }'
        } > "$BASE"
        echo "[ok] baseline written: ${BASE#$ROOT/} ($(grep -vc '^#' "$BASE") lines)"
        ;;
    *)
        printf '%s\n' "$raw"
        ;;
esac
````

### A.4 `scripts/__tests__/log-gaps.baseline`

由 `bash tools/log-gaps.sh --update` 生成，不用手写；这里是按 §3.12 接入之后的基线，列出来供对照（格式：脚本 指标 值）。


````text path=scripts/__tests__/log-gaps.baseline
# log-gaps.sh 的基线：bash tools/log-gaps.sh --update 生成，--check 用来卡「只降不升」。
# 格式：<脚本> <指标> <值>。改好一批后重新生成并一起提交。
check-images swallow 3
check-images full 2
check-images ortrue 0
check-images unlogged 0
check-images outbound 0
check-images unwrapped 0
check-images logcalls 0
check-images init 1
check-images die 0
check-images err 0
export-images swallow 17
export-images full 5
export-images ortrue 0
export-images unlogged 0
export-images outbound 1
export-images unwrapped 0
export-images logcalls 0
export-images init 1
export-images die 0
export-images err 0
gen-images swallow 9
gen-images full 4
gen-images ortrue 4
gen-images unlogged 0
gen-images outbound 0
gen-images unwrapped 0
gen-images logcalls 0
gen-images init 1
gen-images die 0
gen-images err 0
import-images swallow 8
import-images full 3
import-images ortrue 0
import-images unlogged 0
import-images outbound 1
import-images unwrapped 1
import-images logcalls 0
import-images init 1
import-images die 0
import-images err 0
k8s-ops swallow 69
k8s-ops full 39
k8s-ops ortrue 49
k8s-ops unlogged 2
k8s-ops outbound 10
k8s-ops unwrapped 10
k8s-ops logcalls 0
k8s-ops init 1
k8s-ops die 1
k8s-ops err 1
kvm-setup swallow 157
kvm-setup full 59
kvm-setup ortrue 93
kvm-setup unlogged 6
kvm-setup outbound 21
kvm-setup unwrapped 21
kvm-setup logcalls 0
kvm-setup init 1
kvm-setup die 1
kvm-setup err 1
push-images swallow 7
push-images full 4
push-images ortrue 1
push-images unlogged 0
push-images outbound 1
push-images unwrapped 1
push-images logcalls 0
push-images init 1
push-images die 0
push-images err 0
setup-deb swallow 90
setup-deb full 43
setup-deb ortrue 58
setup-deb unlogged 0
setup-deb outbound 28
setup-deb unwrapped 26
setup-deb logcalls 5
setup-deb init 1
setup-deb die 1
setup-deb err 1
setup-ip swallow 46
setup-ip full 16
setup-ip ortrue 31
setup-ip unlogged 3
setup-ip outbound 0
setup-ip unwrapped 0
setup-ip logcalls 0
setup-ip init 1
setup-ip die 1
setup-ip err 1
setup-proxy swallow 11
setup-proxy full 6
setup-proxy ortrue 3
setup-proxy unlogged 0
setup-proxy outbound 1
setup-proxy unwrapped 1
setup-proxy logcalls 0
setup-proxy init 1
setup-proxy die 1
setup-proxy err 1
setup-registry-client swallow 21
setup-registry-client full 15
setup-registry-client ortrue 4
setup-registry-client unlogged 0
setup-registry-client outbound 4
setup-registry-client unwrapped 4
setup-registry-client logcalls 0
setup-registry-client init 1
setup-registry-client die 0
setup-registry-client err 0
setup-registry swallow 18
setup-registry full 6
setup-registry ortrue 6
setup-registry unlogged 0
setup-registry outbound 4
setup-registry unwrapped 3
setup-registry logcalls 0
setup-registry init 1
setup-registry die 0
setup-registry err 0
setup-rhel swallow 94
setup-rhel full 45
setup-rhel ortrue 59
setup-rhel unlogged 0
setup-rhel outbound 13
setup-rhel unwrapped 13
setup-rhel logcalls 0
setup-rhel init 1
setup-rhel die 1
setup-rhel err 1
setup-time swallow 27
setup-time full 12
setup-time ortrue 12
setup-time unlogged 0
setup-time outbound 0
setup-time unwrapped 0
setup-time logcalls 0
setup-time init 1
setup-time die 1
setup-time err 1
sync-images swallow 12
sync-images full 8
sync-images ortrue 4
sync-images unlogged 0
sync-images outbound 9
sync-images unwrapped 5
sync-images logcalls 0
sync-images init 1
sync-images die 0
sync-images err 0
````

## 附录 B：测试助手增补（追加到 `scripts/__tests__/bats-helper.sh` 末尾）

整段追加在 `bats-helper.sh` 末尾（原文件一个字不改）。其中 `stub_precheck_tools` / `write_precheck_config` / `PRECHECK_FAKE_CMDS` 是从 `setup-deb.bats` 原样挪来的，追加后把 `setup-deb.bats` 里那一段删掉（§4.11 第 2 步）。


````bash path=scripts/__tests__/bats-helper.sh append

# ============================================================
# 增补（docs/脚本改进计划-POSIX日志与测试.md §4.2）：跨脚本套件、幂等套件、环境断言要用到的助手
# ============================================================

# 断言命令退出码为 0：内部吞掉预期非零，避免触发 Bats 的 errexit
assert_rc0() { # $1=说明 其余=命令
    local msg="$1" rc=0
    shift
    "$@" || rc=$?
    assert_eq 0 "$rc" "$msg"
}

# 断言命令退出码非零
assert_fails() { # $1=说明 其余=命令
    local msg="$1" rc=0
    shift
    "$@" || rc=$?
    if [ "$rc" -eq 0 ]; then
        echo "  FAIL [${BATS_TEST_DESCRIPTION:-}] $msg (expected a non-zero exit)" >&2
        return 1
    fi
}

# 断言 $2（文件）里匹配 $1（正则）的行数等于 $3
assert_grep_count() { # $1=正则 $2=文件 $3=期望行数 $4=说明
    local n
    n="$(grep -cE "$1" "$2" || true)"
    assert_eq "$3" "${n:-0}" "${4:-grep count of $1 in $2}"
}

# 被测函数在子 shell 里跑，export 不会外泄——NO_PROXY 之类只能从桩这一侧观察。
# 生成的桩先把自己看到的代理变量记到 $TMP_DIR/<命令名>.env，再执行 stdin 给的正文
mk_env_stub() { # $1=命令名；stdin=桩正文
    { echo '#!/usr/bin/env bash'
      echo 'env | grep -iE "^(https?|no|all)_proxy=" | sort > "$TMP_DIR/'"$1"'.env"'
      cat ; } > "$STUB_DIR/$1"
    chmod +x "$STUB_DIR/$1"
}

# 同一 $TMP_DIR 上把被测函数连跑两次；结果在 FIRST_RC/OUT/ERR 与 SECOND_RC/OUT/ERR
# shellcheck disable=SC2034
run_twice() { # 参数=函数与参数
    FIRST_RC=0; SECOND_RC=0
    FIRST_OUT=$( ("$@") 2>"$TMP_DIR/first.err" ) || FIRST_RC=$?
    FIRST_ERR=$(cat "$TMP_DIR/first.err")
    SECOND_OUT=$( ("$@") 2>"$TMP_DIR/second.err" ) || SECOND_RC=$?
    SECOND_ERR=$(cat "$TMP_DIR/second.err")
    return 0
}

# deb/rhel 对称：每个家族在独立子 shell 里各自加载脚本、执行同名检查函数
#   用法：foreach_family check_fn  →  依次执行  check_fn setup-deb.sh、check_fn setup-rhel.sh
#   检查函数用 $1 区分家族；写桩日志时带上 $1，两边的记录才不会混在一起
# 注意：这个子 shell 是 if 的条件，errexit 在里面不生效（实测），所以断言函数在子 shell 里被包了一层：
# 一失败就 exit，否则失败会被后面语句的退出码盖掉、用例假绿。
foreach_family() { # $1=检查函数名
    local s a rc=0
    for s in setup-deb.sh setup-rhel.sh; do
        if ! (
            bats_load_script "$s"
            for a in assert_eq assert_contains assert_rc0 assert_fails assert_grep_count; do
                eval "_fam_$a() $(declare -f "$a" | sed '1d')"
                eval "$a() { local q=0; _fam_$a \"\$@\" || q=\$?; [ \"\$q\" -eq 0 ] || exit \"\$q\"; }"
            done
            "$1" "$s"
        ); then
            echo "  FAIL [$BATS_TEST_DESCRIPTION] ($s)" >&2
            rc=1
        fi
    done
    return "$rc"
}

# 在子进程 bash 里跑被测函数：保留脚本自己的 set -e / ERR trap 语义。
# run_fn 的子 shell 处在「|| rc=$?」里，errexit 是关着的，测不了「失败即中止」；要测中止用这个。
# 假的 command -v 查询表靠 export -f 带进子进程；其余与 run_fn 相同：OUT / ERR / RC
run_sh() { # $1=scripts/ 下的文件名；其余=函数与参数
    local s="$1"; shift
    export -f command
    export FAKE_CMDS FAKE_ONLY FAKE_STUBS_ONLY
    run_fn bash -c 'unset DEBUG; set -Eeuo pipefail; source "$1"; shift; "$@"' _ "$SCRIPTS_DIR/$s" "$@"
}

# ---------- precheck：init 前的只读环境预检（原在 setup-deb.bats，挪到这里给 test_network.bats 共用） ----------
# 桩的输出由 $TMP_DIR 下的文件控制：ctr-images（本地镜像）、curl-v2-status、curl-manifest-code、
# swapon-show、df-free。需要别的 curl 行为时，在调用之后重新 stub curl（同目录后写的生效）。
stub_precheck_tools() {
    stub id <<'EOF'
#!/usr/bin/env bash
echo 0
EOF
    stub containerd <<'EOF'
#!/usr/bin/env bash
echo "containerd github.com/containerd/containerd/v2 v2.2.1 abc"
EOF
    stub kubeadm <<'EOF'
#!/usr/bin/env bash
if [ "$1" = "version" ]; then echo "v1.38.0"; exit 0; fi
if [ "$1" = "config" ] && [ "$2" = "images" ] && [ "$3" = "list" ]; then
    echo "registry.aliyuncs.com/google_containers/kube-apiserver:v1.38.0"
    echo "registry.aliyuncs.com/google_containers/coredns:v1.15.0"
    exit 0
fi
exit 0
EOF
    stub kubectl <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
    stub crictl <<'EOF'
#!/usr/bin/env bash
if [ "$1" = "images" ]; then
    printf 'REPOSITORY TAG IMAGE ID SIZE\n'
    exit 0
fi
for a in "$@"; do
    if [ "$a" = "info" ]; then echo "runtime ok"; exit 0; fi
done
exit 0
EOF
    stub ctr <<'EOF'
#!/usr/bin/env bash
if [ "$1" = "-n" ] && [ "$2" = "k8s.io" ] && [ "$3" = "images" ] && [ "$4" = "ls" ]; then
    [ -f "$TMP_DIR/ctr-images" ] && cat "$TMP_DIR/ctr-images"
    exit 0
fi
exit 0
EOF
    stub curl <<'EOF'
#!/usr/bin/env bash
args="$*"
case "$args" in
    *"/manifests/"*)
        cat "$TMP_DIR/curl-manifest-code" 2>/dev/null || printf '200'
        ;;
    *"%{http_code}"*)
        printf '200'
        ;;
    *"-D -"*)
        stat="$(cat "$TMP_DIR/curl-v2-status" 2>/dev/null || echo '200 OK')"
        printf 'HTTP/1.1 %s\r\n\r\n' "$stat"
        ;;
esac
exit 0
EOF
    stub df <<'EOF'
#!/usr/bin/env bash
printf 'Filesystem 1048576-blocks Used Available Capacity Mounted on\n'
printf '/dev/vda1 100000 10000 %s 10%% /var/lib/containerd\n' "$(cat "$TMP_DIR/df-free" 2>/dev/null || echo 90000)"
EOF
    stub swapon <<'EOF'
#!/usr/bin/env bash
cat "$TMP_DIR/swapon-show" 2>/dev/null || true
EOF
    stub systemctl <<'EOF'
#!/usr/bin/env bash
exit 1
EOF
    stub getenforce <<'EOF'
#!/usr/bin/env bash
echo "Permissive"
EOF
    stub timedatectl <<'EOF'
#!/usr/bin/env bash
echo "yes"
EOF
    stub sysctl <<'EOF'
#!/usr/bin/env bash
echo "1"
EOF
}

write_precheck_config() {
    local certs="$TMP_DIR/containerd-certs.d"
    cat > "$TMP_DIR/containerd-config.toml" <<EOF
version = 3
[plugins.'io.containerd.cri.v1.images'.pinned_images]
  sandbox = 'registry.k8s.io/pause:3.10.2'
[plugins."io.containerd.cri.v1.images".registry]
  config_path = "$certs"
EOF
    mkdir -p "$certs/docker.io"
    printf '# generated by setup script\nserver = "https://registry-1.docker.io"\n\n[host."https://docker.1ms.run"]\n  capabilities = ["pull", "resolve"]\n' \
        > "$certs/docker.io/hosts.toml"
    export CONTAINERD_CERTS_DIR="$certs"
    export CONTAINERD_CONFIG="$TMP_DIR/containerd-config.toml"
    export CONTAINERD_PROXY_DROPIN="$TMP_DIR/containerd-proxy.conf"
    export K8S_ETC_DIR="$TMP_DIR/k8s-etc"
    rm -f "$CONTAINERD_PROXY_DROPIN"
    rm -f "$TMP_DIR/swapon-show" "$TMP_DIR/curl-v2-status" "$TMP_DIR/curl-manifest-code"
}

# command -v 假查询表：precheck 会用到这些命令（都是桩）
# shellcheck disable=SC2034
PRECHECK_FAKE_CMDS="kubeadm kubectl containerd crictl ctr systemctl getenforce timedatectl sysctl swapon"

# ---------- 发行版套件（§4.7）：/etc/os-release 夹具 ----------
# 按关键字参数生成一份 os-release 到 $TMP_DIR/os-release，并把 OS_RELEASE_FILE 指过去
# （两家族的 detect_distro 都读 ${OS_RELEASE_FILE:-/etc/os-release}；rhel 这一侧是 T2 改造）。
#   mk_os_release id=debian version_id=13 codename=trixie like="rhel fedora centos" pretty="Debian GNU/Linux 13 (trixie)"
# 值为空的关键字不写这一行（用来模拟「没有 VERSION_CODENAME」的发行版）。
mk_os_release() {
    local f="$TMP_DIR/os-release" kv v
    : > "$f"
    for kv in "$@"; do
        v="${kv#*=}"
        case "$kv" in
            id=*)        printf 'ID=%s\n' "$v" >> "$f" ;;
            version_id=*) if [ -n "$v" ]; then printf 'VERSION_ID="%s"\n' "$v" >> "$f"; fi ;;
            codename=*)   if [ -n "$v" ]; then printf 'VERSION_CODENAME=%s\n' "$v" >> "$f"; fi ;;
            like=*)       if [ -n "$v" ]; then printf 'ID_LIKE="%s"\n' "$v" >> "$f"; fi ;;
            pretty=*)     if [ -n "$v" ]; then printf 'PRETTY_NAME="%s"\n' "$v" >> "$f"; fi ;;
            name=*)       if [ -n "$v" ]; then printf 'NAME="%s"\n' "$v" >> "$f"; fi ;;
        esac
    done
    # shellcheck disable=SC2034
    OS_RELEASE_FILE="$f"
}

# detect_distro 只设全局变量，run_fn 的子 shell 里带不出来；这个包装把结果打成一行 "DIST|MAJOR|CODENAME"
peek_distro() { detect_distro && echo "$DIST|${MAJOR:-}|${CODENAME:-}"; }
````

## 附录 C：10 个新套件（`scripts/__tests__/`）

都是新文件。`skip` 的用例是规格或红测，原因写在 `skip` 的参数里；前置条件到位后把断言补全、去掉 `skip`。

### C.1 `scripts/__tests__/test_log.bats`

日志底座的行为用例 + 接入后的 4 条验收。跑法：`bash scripts/__tests__/run.sh test_log`。


````bash path=scripts/__tests__/test_log.bats
#!/usr/bin/env bats
# 日志底座（tools/script-src/log.sh）的单元测试。
# 底座被 15 个脚本共用，它自己必须先被测住：这里直接加载规范源；各脚本的内嵌副本由
# t_log_module_parity 逐字比对。文件末尾「接入后的验收」三条在脚本接入后才有意义。
#
# 跑法与别的套件不同：log_init 会 exec 重定向 stdout、挂 EXIT trap、依赖 set -e 中止脚本，
# 而 run_fn 的子 shell 里 errexit 是关着的，所以示例都放进一个「和真实脚本同构」的夹具
# （set -Eeuo pipefail + ERR trap + die 钩子），用子进程 bash 跑（run_demo）。
# 不碰系统：现场采集的命令清单在用例里被替换成桩。运行: bash scripts/__tests__/run.sh test_log

source "$BATS_TEST_DIRNAME/bats-helper.sh"
ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
LOG_SRC="$ROOT/tools/script-src/log.sh"
export LOG_SRC
# command -v 只看桩目录，不受宿主机装了什么影响
# shellcheck disable=SC2034
FAKE_STUBS_ONLY=1

# 真正的 sleep（lib.sh 把 sleep 换成了 no-op 桩）：心跳 / 实时性用例要用
real_sleep() { (PATH=/usr/bin:/bin; export PATH; exec sleep "$@"); }
evt_of() { cat "$LOG_DIR"/demo/*.evt; }       # 事件文件全文
log_of() { cat "$LOG_DIR"/demo/*.log; }       # 抄送文件全文
run_demo() { run_fn bash "$TMP_DIR/demo.sh" "$@"; }   # 其余参数=示例函数名与参数
term() { printf '%s\n' "$OUT" | sed '/^\[info\] log: /d'; }   # 终端输出去掉最后一行日志路径

stub fake-diag <<'EOF'
#!/usr/bin/env bash
echo "diag output from $1"
EOF
stub fake-login <<'EOF'
#!/usr/bin/env bash
exit 0
EOF

setup() {
    export LOG_DIR="$TMP_DIR/logs"
    export HEARTBEAT_INTERVAL=0   # 默认关心跳：sleep 是 no-op 桩，开了会空转
    # 夹具：与真实脚本同构——set -Eeuo pipefail、ERR trap、die 第一行交给 log_on_die
    cat > "$TMP_DIR/demo.sh" <<'DEMO'
#!/usr/bin/env bash
set -Eeuo pipefail
VERSION="t"
# shellcheck disable=SC1090
source "$LOG_SRC"
die() {
    echo "[ERROR] $*" >&2
    log_on_die "$@"      # 文件：谁在哪一行 die + 现场；终端文案不变
    exit 1
}
on_error() {
    local rc=$1 cmd=$2 line=$3
    log_on_error "$rc" "$cmd" "$line"
    echo "[ERROR] demo aborted (exit code $rc) at line $line: $cmd" >&2
}
trap 'on_error $? "$BASH_COMMAND" "$LINENO"' ERR
# 现场采集只跑桩命令（真实清单会读宿主机的网络 / 服务状态）
_log_diag_cmds() { printf '%s\n' 'fake-diag one' 'fake-diag two' 'missing-diag-cmd'; }
# shellcheck disable=SC1090
source "$DEMO_FUNCS"
"$@"
DEMO
    cat > "$DEMO_FUNCS" <<'DEMOS'
_demo_ok() {
    log_init demo
    echo "plain echo line"
    echo "[STATUS] changed"
}
_demo_contract() {
    log_init demo
    echo "---RESULT-BEGIN---"
    echo "[STATUS] failed" >&2
    echo "---END---"
}
_demo_swallow() {
    log_init demo
    log_swallow "rm stale lock" bash -c 'echo "rm: cannot remove: busy" >&2; exit 1'
    echo "after"
}
_demo_cmd_fail() {
    log_init demo
    echo "before"
    log_cmd "pull pause" bash -c 'echo "pulling"; echo "ctr: failed to resolve reference" >&2; exit 7'
    echo "unreachable"
}
_demo_slow() {
    log_init demo
    log_cmd "apt update" true
}
_demo_try() {
    log_init demo
    log_try "addon kube-proxy" bash -c 'echo "addon failed" >&2; exit 2'
    echo "continued"
}
_demo_probe() {
    log_init demo
    if log_probe "has flannel" bash -c 'echo "not found" >&2; exit 1'; then echo "yes"; else echo "no"; fi
}
_demo_mask() {
    log_init demo
    log_info "via http://proxyuser:topsecret@10.0.0.1:8888"
    log_cmd "login" fake-login --password hunter2 --token abc.def
    log_swallow "read stdin secrets" bash -c 'echo "__SECRET__vmpass=VmPass456"'
    log_chg write /etc/x "ok"
}
_demo_chg_before_init() { log_chg write /etc/a "ok"; }
_demo_ledger() {
    log_init demo
    log_chg write /etc/netplan/99-static-ip.yaml "ok (backup: none)"
}
_demo_die() {
    log_init demo
    log_diag_register net
    log_at_exit _cleanup            # 脚本自己的退出清理改成登记，不再挂 EXIT trap
    die "etcd pod not found"
}
_cleanup() { echo cleaned > "$TMP_DIR/cleaned"; }
_demo_abort() {                    # 没走 die、被 set -e 中止：走 ERR trap
    log_init demo
    log_diag_register net
    false
    echo "unreachable"
}
_demo_pipe() {                     # 管道两端的子 shell 会继承 EXIT trap，不该有副作用
    log_init demo
    printf 'a\nb\n' | grep -q a
    ( echo "in subshell" )
    echo "pipe ok"
}
_demo_live() {                     # 先出一行，等测试放行后再出一行：证明 log_cmd 下输出是实时的
    log_init demo
    log_cmd "long step" bash -c 'echo "first"; while [ ! -e "$TMP_DIR/go" ]; do /bin/sleep 0.02; done; echo "second"'
}
_demo_heartbeat() {
    log_init demo
    log_cmd "silent apt" sleep 3
}
_demo_trace() {
    TRACE=1
    log_init demo
    x=1
    echo "visible"
}
_demo_net() {
    log_init demo
    log_net "curl flannel" true
}
_demo_envproxy_only() {   # 只调 log_env_proxy：夹具自带 set -Eeuo pipefail，能抓「赋值失败中止」类回归
    log_init demo
    log_env_proxy probe
    echo "REACHED"
}
DEMOS
}
teardown() {
    rm -rf "$TMP_DIR"
}
DEMO_FUNCS="$TMP_DIR/demo-funcs.sh"
export DEMO_FUNCS

# ---------------------------------------------------------------- 底座行为
@test "t_log_transcript_captures_terminal_verbatim" {
    run_demo _demo_ok
    assert_eq 0 "$RC" "rc"
    assert_eq "plain echo line
[STATUS] changed" "$(term | sed -n '1,2p')" "terminal: own output unchanged"
    assert_eq 1 "$(printf '%s\n' "$OUT" | grep -c "^\[info\] log: $LOG_DIR/demo/")" "then exactly one log-path line"
    assert_eq "plain echo line" "$(log_of | sed -n '1p')" "transcript line 1 verbatim, no prefix"
    assert_eq "[STATUS] changed" "$(log_of | sed -n '2p')" "transcript line 2 verbatim, [STATUS] at line start"
    assert_eq 0 "$(log_of | grep -c '+\[')" "transcript carries no timestamps"
    assert_contains "# name: demo" "$(evt_of)" "event file has the header"
    assert_contains "exit  rc=0" "$(evt_of)" "event file ends with a conclusion line"
}

@test "t_log_contract_lines_untouched" {
    run_demo _demo_contract
    assert_eq 0 "$RC" "rc"
    assert_eq "---RESULT-BEGIN---
[STATUS] failed
---END---" "$(log_of | sed -n '1,3p')" "sentinels and [STATUS] pass through at line start, stderr merged in order"
    assert_eq "" "$ERR" "nothing left on stderr after log_init (merged into the transcript)"
}

@test "t_log_swallowed_error_is_in_log" {
    run_demo _demo_swallow
    assert_eq 0 "$RC" "swallowed failure does not abort"
    assert_eq "after" "$(term)" "terminal stays quiet"
    assert_contains "probe [rm stale lock] rc=1 :: bash -c" "$(evt_of)" "event file has the label and the command"
    assert_contains "| rm: cannot remove: busy" "$(evt_of)" "event file has the command output"
}

@test "t_log_cmd_failure_warns_and_propagates_rc" {
    run_demo _demo_cmd_fail
    assert_eq 7 "$RC" "set -e aborted the script with the failing command's status"
    assert_contains "pulling" "$OUT" "stdout of the command passed through"
    assert_contains "ctr: failed to resolve reference" "$OUT" "stderr of the command passed through"
    assert_contains "[warn] pull pause failed (exit=7," "$OUT" "terminal gets a one-line warning with the exit code"
    assert_eq 0 "$(printf '%s\n' "$OUT" | sed -n '/^unreachable/p' | wc -l)" "script did not continue past the failed log_cmd"
    assert_contains "run   [pull pause]" "$(evt_of)" "event file has the start line"
    assert_contains "done  [pull pause] rc=7" "$(evt_of)" "event file has the result line"
    assert_contains "abort rc=7 at line" "$(evt_of)" "ERR trap hook recorded the abort"
    assert_contains "exit  rc=7" "$(evt_of)" "conclusion line records the exit code"
}

@test "t_log_cmd_records_duration_and_warns_slow" {
    LOG_SLOW_SECS=0 run_demo _demo_slow
    assert_eq 0 "$RC" "rc"
    assert_contains "[warn] apt update slow: took 0s (threshold 0s)" "$OUT" "slow command is flagged on the terminal"
    assert_contains "done  [apt update] rc=0 0s" "$(evt_of)" "event line carries the duration"
}

@test "t_log_try_continues_but_warns" {
    run_demo _demo_try
    assert_eq 0 "$RC" "log_try never aborts"
    assert_contains "[warn] addon kube-proxy failed (exit=2," "$OUT" "terminal gets the warning"
    assert_contains "continued" "$OUT" "script continued"
    assert_contains "done  [addon kube-proxy] rc=2" "$(evt_of)" "event file records the failure"
}

@test "t_log_probe_returns_rc_and_stays_quiet" {
    run_demo _demo_probe
    assert_eq 0 "$RC" "rc"
    assert_eq "no" "$(term)" "terminal only shows the caller's own output"
    assert_contains "probe [has flannel] rc=1" "$(evt_of)" "event file records the probe"
    assert_contains "| not found" "$(evt_of)" "event file records the probe output"
}

@test "t_log_masks_credentials" {
    run_demo _demo_mask
    assert_contains "info] via http://proxyuser:***@10.0.0.1:8888" "$(evt_of)" "event file masks the URL password"
    assert_contains "run   [login] fake-login --password *** --token ***" "$(evt_of)" "password / token values masked in command lines"
    assert_contains "[redacted: contains __SECRET__]" "$(evt_of)" "lines carrying __SECRET__ are replaced"
    assert_eq 0 "$(evt_of | grep -c 'topsecret\|hunter2\|abc\.def\|VmPass456')" "raw secrets never reach the event file"
    assert_contains "topsecret" "$OUT" "log_info does not alter what the caller prints (masking is the file's job)"
    assert_eq "[chg] write /etc/x -> ok" "$(term | sed -n '2p')" "log_chg prints one terminal line"
    assert_eq 0 "$(grep -c 'topsecret\|VmPass456' "$LOG_DIR/changes.log")" "ledger is masked too"
}

@test "t_log_chg_ledger_appends_across_runs" {
    run_demo _demo_chg_before_init                # 还没 log_init：不能报错，也不写台账
    assert_eq 0 "$RC" "rc (before log_init)"
    assert_eq "" "$(ls "$LOG_DIR/changes.log" 2>/dev/null)" "no ledger before log_init"
    run_demo _demo_ledger
    assert_eq 0 "$RC" "rc (run 1)"
    run_demo _demo_ledger
    assert_eq 0 "$RC" "rc (run 2)"
    assert_eq 2 "$(grep -c ' demo write /etc/netplan/99-static-ip.yaml -> ok (backup: none)$' "$LOG_DIR/changes.log")" "ledger has one line per run"
    assert_contains "chg   write /etc/netplan/99-static-ip.yaml -> ok (backup: none)" "$(evt_of)" "event file has the change"
}

@test "t_log_diag_on_die" {
    run_demo _demo_die
    assert_eq 1 "$RC" "die exits 1 as before"
    assert_contains "[ERROR] etcd pod not found" "$OUT" "die's own terminal text unchanged"
    assert_contains "die  etcd pod not found (at _demo_die-demo-funcs.sh:" "$(evt_of)" "event file records who called die and where"
    assert_contains "--- diag(net) begin ---" "$(evt_of)" "diag block starts"
    assert_contains "diag  rc=0 :: fake-diag one" "$(evt_of)" "diag runs the first command"
    assert_contains "| diag output from one" "$(evt_of)" "diag output is captured"
    assert_contains "diag  rc=127 :: missing-diag-cmd" "$(evt_of)" "a failing diag command is recorded, not fatal"
    assert_contains "--- diag(net) end ---" "$(evt_of)" "diag block ends"
    assert_eq "cleaned" "$(cat "$TMP_DIR/cleaned")" "functions registered with log_at_exit ran"
}

@test "t_log_diag_on_error_trap" {
    run_demo _demo_abort
    assert_eq 1 "$RC" "set -e abort exits 1"
    assert_eq "" "$(printf '%s\n' "$OUT" | sed -n '/^unreachable/p')" "script did not continue"
    assert_contains "[ERROR] demo aborted (exit code 1) at line" "$OUT" "on_error's own terminal text unchanged"
    assert_contains "abort rc=1 at line" "$(evt_of)" "log_on_error recorded the abort"
    assert_contains "--- diag(net) begin ---" "$(evt_of)" "diag collected on ERR trap too"
}

@test "t_log_pipeline_subshells_have_no_side_effects" {
    run_demo _demo_pipe
    assert_eq 0 "$RC" "rc"
    assert_eq "in subshell
pipe ok" "$(term)" "no stray output from subshells inheriting the EXIT trap"
    assert_eq 1 "$(log_of | grep -c '^\[info\] log: ')" "the log-path line is printed exactly once"
    assert_eq 1 "$(evt_of | grep -c '^.*\[+[0-9]*s\] exit  rc=')" "exactly one conclusion line"
}

@test "t_log_live_output_under_log_cmd" {
    local f="" i
    ( bash "$TMP_DIR/demo.sh" _demo_live ) 3>&- &
    for i in $(seq 1 100); do
        f="$(ls "$LOG_DIR"/demo/*.log 2>/dev/null | sed -n '1p')"
        if [ -n "$f" ] && grep -q '^first$' "$f" 2>/dev/null; then break; fi
        real_sleep 0.05
    done
    assert_contains "first" "$(cat "$f" 2>/dev/null)" "first line arrived while the command was still blocked"
    : > "$TMP_DIR/go"
    wait
    assert_contains "second" "$(cat "$f")" "second line arrived after the command finished"
}

@test "t_log_cmd_heartbeat_when_silent" {
    stub sleep <<'EOF'
#!/usr/bin/env bash
exec /bin/sleep "$@"
EOF
    export HEARTBEAT_INTERVAL=2 LOG_HB_POLL=1
    run_demo _demo_heartbeat
    assert_eq 0 "$RC" "rc"
    assert_contains "[info] still running: silent apt (" "$OUT" "a silent command gets heartbeat lines"
}

@test "t_log_trace_goes_to_event_file_only" {
    run_demo _demo_trace
    assert_contains "visible" "$(term)" "TRACE=1 keeps the terminal clean"
    assert_eq "" "$(printf '%s\n' "$OUT" | sed -n '/^+/p')" "no xtrace line reaches the terminal"
    assert_contains "demo-funcs.sh:" "$(evt_of | sed -n '/^+\[[0-9]*s\] /p')" "TRACE=1 writes xtrace lines (with relative seconds, file:line:function) into the event file"
}

@test "t_log_disabled_without_log_dir" {
    LOG_DIR="" run_demo _demo_ok
    assert_eq 0 "$RC" "rc (LOG_DIR empty)"
    assert_eq "plain echo line
[STATUS] changed" "$(term)" "no extra terminal output when logging is off"
    : > "$TMP_DIR/afile"
    LOG_DIR="$TMP_DIR/afile/logs" run_demo _demo_ok     # 目录建不出来：静默降级
    assert_eq 0 "$RC" "rc (LOG_DIR not creatable)"
    assert_eq "plain echo line
[STATUS] changed" "$(term)" "unwritable LOG_DIR: script runs on, nothing added to the terminal"
}

@test "t_log_events_only_mode" {
    LOG_TEE=0 run_demo _demo_ok
    assert_eq 0 "$RC" "rc"
    assert_eq "plain echo line
[STATUS] changed" "$(term)" "LOG_TEE=0 adds no terminal line"
    assert_eq 0 "$(ls "$LOG_DIR"/demo/*.log 2>/dev/null | wc -l)" "no transcript file"
    assert_eq 1 "$(ls "$LOG_DIR"/demo/*.evt | wc -l)" "event file still written"
}

@test "t_log_rotation_keeps_newest_runs" {
    local d="$LOG_DIR/demo" i
    mkdir -p "$d"
    for i in 20000101-000000-1 20000102-000000-2 20000103-000000-3; do : > "$d/$i.log"; : > "$d/$i.evt"; done
    LOG_KEEP=3 run_demo _demo_ok
    assert_eq 0 "$RC" "rc (run 1)"
    assert_eq 3 "$(ls "$d"/*.evt | wc -l)" "run 1: LOG_KEEP=3 rotates the 3 fake runs + current down to 3"
    assert_eq "" "$(ls "$d"/20000101-* 2>/dev/null)" "run 1: oldest fake run removed"
    LOG_KEEP=3 run_demo _demo_ok
    assert_eq 0 "$RC" "rc (run 2)"
    assert_eq 3 "$(ls "$d"/*.evt | wc -l)" "run 2: still 3"
    assert_eq "" "$(ls "$d"/20000102-* 2>/dev/null)" "run 2: next oldest removed"
    assert_eq 1 "$(ls "$d"/20000103-000000-3.evt | wc -l)" "newer fake runs survive"
}

@test "t_log_env_proxy_records_session_and_file" {
    export ENV_PROXY_FILE="$TMP_DIR/env"
    printf '%s\n' 'http_proxy="http://fileuser:filepass@10.0.0.9:3128"' 'no_proxy="localhost,10.0.0.0/8"' > "$ENV_PROXY_FILE"
    export http_proxy=http://sessproxy:8080 no_proxy=localhost,127.0.0.1
    run_demo _demo_net
    assert_eq 0 "$RC" "rc"
    assert_contains "proxy [curl flannel] session: http_proxy=http://sessproxy:8080 https_proxy= no_proxy=localhost,127.0.0.1 |" "$(evt_of)" "session proxy recorded"
    assert_contains "file($ENV_PROXY_FILE): http_proxy=\"http://fileuser:***@10.0.0.9:3128\" no_proxy=\"localhost,10.0.0.0/8\"" "$(evt_of)" "env-file proxy recorded, password masked"
    assert_contains "run   [curl flannel] true" "$(evt_of)" "log_net still runs the command through log_cmd"
}

@test "t_log_env_proxy_empty_env_file_survives_errexit" {
    # 回归：环境文件里一行代理都没有（没跑过代理接入的直连机器）时，grep 无匹配返回 1，
    # set -e + pipefail 会把整条赋值判失败、直接中止脚本。run_fn 的子 shell 不开 -e 抓不到，
    # 所以走 demo 夹具（自带 set -Eeuo pipefail 的真实 bash）实跑。
    export ENV_PROXY_FILE="$TMP_DIR/env_empty"
    : > "$ENV_PROXY_FILE"
    run_demo _demo_envproxy_only
    assert_eq 0 "$RC" "rc (empty env file must not abort the script)"
    assert_contains "REACHED" "$OUT" "script keeps running after log_env_proxy"
    assert_contains "proxy [probe] session:" "$(evt_of)" "event line written even with nothing to record"
    assert_contains "| file($ENV_PROXY_FILE):" "$(evt_of)" "empty file section still recorded"
}

# ---------------------------------------------------------------- 接入后的验收
@test "t_log_module_parity" {
    local s n out
    for s in "$SCRIPTS_DIR"/*.sh; do
        s="${s##*/}"
        n="$(grep -c '^# >>> LOG-MODULE-BEGIN' "$SCRIPTS_DIR/$s" || true)"
        assert_eq 1 "$n" "$s has the LOG-MODULE block"
        out="$TMP_DIR/log-$s"
        awk '/^# >>> LOG-MODULE-BEGIN/ { on = 1; next } /^# <<< LOG-MODULE-END/ { on = 0 } on' \
            "$SCRIPTS_DIR/$s" > "$out"
        if ! cmp -s "$LOG_SRC" "$out"; then
            echo "  FAIL [$BATS_TEST_DESCRIPTION] $s does not embed the canonical log module byte-for-byte" >&2
            return 1
        fi
    done
}

@test "t_log_every_script_calls_log_init_in_main" {
    local s n
    for s in "$SCRIPTS_DIR"/*.sh; do
        n="$(awk '/^main\(\) \{/ { on = 1; next } on && /^}/ { exit } on && /^[[:space:]]+log_init / { c++ } END { print c + 0 }' "$s")"
        assert_eq 1 "$n" "${s##*/}: main() calls log_init exactly once"
    done
}

@test "t_log_no_exit_trap_outside_module" {
    # log_init 靠 EXIT trap 收尾（结论行、退出事件、清理钩子）。脚本在 log_init 之后再挂 EXIT trap 会把它盖掉：
    # 清理一律用 log_at_exit 登记（export-images / gen-images 原来各有一个）。模块块里的 trap 不算。
    local s hits
    for s in "$SCRIPTS_DIR"/*.sh; do
        hits="$(awk '/^# >>> LOG-MODULE-BEGIN/ { skip = 1 }
                     !skip && /^[[:space:]]*trap / && /EXIT/ { print FILENAME ":" NR ": " $0 }
                     /^# <<< LOG-MODULE-END/ { skip = 0 }' "$s")"
        assert_eq "" "$hits" "${s##*/}: no EXIT trap outside the log module (use log_at_exit)"
    done
}

@test "t_log_gap_ratchet" {
    assert_rc0 "no log-gap metric is worse than scripts/__tests__/log-gaps.baseline" \
        bash "$ROOT/tools/log-gaps.sh" --check
}

@test "t_log_gap_ratchet_bites" {
    local repo="$TMP_DIR/repo" rc=0 out
    mkdir -p "$repo"
    cp -R "$ROOT/scripts" "$ROOT/tools" "$repo/"
    # 在副本里多塞一处「吞掉全部输出」，棘轮必须报出来（只动临时副本）
    printf '%s\n' 'make_gap_worse() {' '    true >/dev/null 2>&1' '}' >> "$repo/scripts/setup-time.sh"
    out="$(bash "$repo/tools/log-gaps.sh" --check 2>&1)" || rc=$?
    if [ "$rc" -eq 0 ]; then
        echo "  FAIL [$BATS_TEST_DESCRIPTION] --check must fail when a metric gets worse (out: $out)" >&2
        return 1
    fi
    assert_contains "[FAIL] setup-time" "$out" "the regression is reported for the right script"
}
````

### C.2 `scripts/__tests__/test_network.bats`

NO_PROXY / 代理 / 私服探测。`mk_env_stub` 让桩记录自己看到的代理变量。


````bash path=scripts/__tests__/test_network.bats
#!/usr/bin/env bats
# 代理 / NO_PROXY / 出网路线的用例（docs/脚本改进计划-POSIX日志与测试.md §4.3）。
# 背景：冒烟测试的 no_proxy 一直零覆盖——手工导出过 KUBECONFIG 时豁免被跳过、smoke_prepull 失败完全静默，
# 都是加了日志才发现的。这里从桩那一侧把「谁出网、带什么代理、豁免了什么」断言住。
# 全部走桩，不碰系统、不联网。运行: bash scripts/__tests__/run.sh test_network

source "$BATS_TEST_DIRNAME/bats-helper.sh"
ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
bats_load_script k8s-ops.sh
# command -v 只看桩目录
# shellcheck disable=SC2034
FAKE_STUBS_ONLY=1

NP_BASE="localhost,127.0.0.1,::1,10.0.0.0/8,172.16.0.0/12,192.168.0.0/16,.svc,.cluster.local"

mk_env_stub kubectl <<'EOF'
exit 0
EOF

# 在 setup_kube 之后调一次 kubectl：桩会把当时的环境记到 $TMP_DIR/kubectl.env
_kubectl_after_setup() {
    setup_kube
    kubectl get node >/dev/null
}

# ---------------------------------------------------------------- NO_PROXY
@test "t_net_setup_kube_exports_noproxy" {
    unset KUBECONFIG
    export K8S_ADMIN_CONF="$TMP_DIR/admin.conf"
    : > "$K8S_ADMIN_CONF"
    run_fn _kubectl_after_setup
    assert_eq 0 "$RC" "rc"
    assert_contains "NO_PROXY=$NP_BASE" "$(cat "$TMP_DIR/kubectl.env")" "kubectl sees the full NO_PROXY baseline"
    assert_contains "no_proxy=$NP_BASE" "$(cat "$TMP_DIR/kubectl.env")" "lower-case variant too"
}

@test "t_net_setup_kube_keeps_noproxy_with_kubeconfig" {
    # 回归：KUBECONFIG 已设时曾在 export 之前就 return（§6-1）
    export KUBECONFIG="$TMP_DIR/kubeconfig"
    : > "$KUBECONFIG"
    run_fn _kubectl_after_setup
    assert_eq 0 "$RC" "rc"
    assert_contains "NO_PROXY=$NP_BASE" "$(cat "$TMP_DIR/kubectl.env")" "NO_PROXY exported even when KUBECONFIG is preset"
    assert_contains "no_proxy=$NP_BASE" "$(cat "$TMP_DIR/kubectl.env")" "lower-case variant too"
}

@test "t_net_setup_kube_overrides_stale_session_noproxy" {
    # 模拟旧 GUI 会话：只有 localhost 的豁免
    unset KUBECONFIG
    export K8S_ADMIN_CONF="$TMP_DIR/admin.conf" no_proxy=localhost NO_PROXY=localhost
    : > "$K8S_ADMIN_CONF"
    run_fn _kubectl_after_setup
    assert_contains "NO_PROXY=$NP_BASE" "$(cat "$TMP_DIR/kubectl.env")" "stale session value replaced by the baseline"
    assert_contains "no_proxy=$NP_BASE" "$(cat "$TMP_DIR/kubectl.env")" "lower-case variant too"
}

@test "t_net_setup_kube_without_credentials_fails" {
    unset KUBECONFIG
    export K8S_ADMIN_CONF="$TMP_DIR/missing.conf"
    run_fn setup_kube
    assert_eq 1 "$RC" "rc"
    assert_contains "kubectl credentials not found" "$ERR" "explains what is missing"
}

@test "t_net_noproxy_parity" {
    local re='localhost,127\.0\.0\.1,::1,10\.0\.0\.0/8,172\.16\.0\.0/12,192\.168\.0\.0/16,\.svc,\.cluster\.local'
    # 脚本侧的字面量：k8s-ops 三处、setup-proxy 一处、两家族各两处（export_kube_noproxy + prepull_pause_image）
    assert_grep_count "np=\"$re\"" "$SCRIPTS_DIR/k8s-ops.sh" 3 "k8s-ops.sh has the baseline in setup_kube / smoke_image_source / smoke_prepull"
    assert_grep_count "NO_PROXY_LIST=\"$re\"" "$SCRIPTS_DIR/setup-proxy.sh" 1 "setup-proxy.sh NO_PROXY_LIST"
    bats_load_script setup-deb.sh
    assert_grep_count "np=\"$re\"" "$SCRIPTS_DIR/setup-deb.sh" 2 "setup-deb.sh baseline literals"
    declare -f export_kube_noproxy > "$TMP_DIR/np-deb.txt"
    bats_load_script setup-rhel.sh
    assert_grep_count "np=\"$re\"" "$SCRIPTS_DIR/setup-rhel.sh" 2 "setup-rhel.sh baseline literals"
    declare -f export_kube_noproxy > "$TMP_DIR/np-rhel.txt"
    assert_eq "$(cat "$TMP_DIR/np-deb.txt")" "$(cat "$TMP_DIR/np-rhel.txt")" "export_kube_noproxy is identical in both families"
    # 全部字面量逐字相同（grep -o 取出来只剩一种）
    local lits
    lits="$(cat "$SCRIPTS_DIR"/k8s-ops.sh "$SCRIPTS_DIR"/setup-proxy.sh "$SCRIPTS_DIR"/setup-deb.sh "$SCRIPTS_DIR"/setup-rhel.sh \
        | grep -oE "$re" | sort -u)"
    assert_eq "$NP_BASE" "$lits" "every script-side baseline is byte-identical"
    # GUI 侧两个常量（仓库里有 Rust 源码才比）：BASE_NO_PROXY（scripts.rs）、OPS_NO_PROXY（ui/ops.rs）
    if [ -f "$ROOT/setup-gui/src/scripts.rs" ] && [ -f "$ROOT/setup-gui/src/ui/ops.rs" ]; then
        lits="$(sed -n 's/.*"\(localhost,127\.0\.0\.1,::1,10\.0\.0\.0\/8[^"]*\)".*/\1/p' \
            "$ROOT/setup-gui/src/scripts.rs" "$ROOT/setup-gui/src/ui/ops.rs" | sort -u)"
        assert_eq "$NP_BASE" "$lits" "GUI BASE_NO_PROXY / OPS_NO_PROXY match the scripts"
        assert_eq 2 "$(sed -n 's/.*"\(localhost,127\.0\.0\.1,::1,10\.0\.0\.0\/8[^"]*\)".*/\1/p' \
            "$ROOT/setup-gui/src/scripts.rs" "$ROOT/setup-gui/src/ui/ops.rs" | wc -l)" "one baseline constant in each GUI file"
    fi
}

# ---------------------------------------------------------------- smoke_image_source / smoke_prepull
_prep_smoke_src() { # config.toml 带 config_path；$1 = docker.io 的 mirror（可空 = 不配 mirror）
    local certs="$TMP_DIR/certs.d"
    export CONTAINERD_CONFIG="$TMP_DIR/config.toml" CONTAINERD_CERTS_DIR="$certs"
    printf 'version = 3\n[plugins."io.containerd.cri.v1.images".registry]\n  config_path = "%s"\n' "$certs" > "$CONTAINERD_CONFIG"
    rm -rf "$certs"
    if [ -n "${1:-}" ]; then
        mkdir -p "$certs/docker.io"
        printf 'server = "https://registry-1.docker.io"\n\n[host."%s"]\n  capabilities = ["pull", "resolve"]\n' "$1" \
            > "$certs/docker.io/hosts.toml"
    fi
}
_stub_curl_log() {   # curl 桩：记参数，返回 FAKE_CURL_CODE
    stub curl <<'EOF'
#!/usr/bin/env bash
echo "curl $*" >> "$TMP_DIR/curl.log"
printf '%s' "${FAKE_CURL_CODE:-200}"
EOF
}
_stub_ctr_env() {    # ctr 桩：记参数和环境；FAKE_CTR_NO_HOSTS_DIR=1 模拟 ctr 1.x，FAKE_CTR_FAIL=1 模拟拉取失败
    mk_env_stub ctr <<'EOF'
echo "ctr $*" >> "$TMP_DIR/ctr.log"
case "$*" in
    *" --hosts-dir "*) [ -z "${FAKE_CTR_NO_HOSTS_DIR:-}" ] || { echo "ctr: unknown flag: --hosts-dir" >&2; exit 1; } ;;
esac
if [ -n "${FAKE_CTR_FAIL:-}" ]; then echo "ctr: failed to resolve reference \"docker.io/library/busybox:1.36\"" >&2; exit 1; fi
exit 0
EOF
}

@test "t_net_smoke_image_source_injects_env_file_proxy" {
    export ENV_PROXY_FILE="$TMP_DIR/env"
    printf '%s\n' 'http_proxy="http://puser:ppass@192.168.40.198:8888"' 'no_proxy="localhost,10.0.0.0/8"' > "$ENV_PROXY_FILE"
    _prep_smoke_src "http://192.168.40.9:5001"
    _stub_curl_log
    _stub_ctr_env
    run_fn smoke_image_source
    assert_eq 0 "$RC" "rc"
    assert_contains "http_proxy=http://puser:ppass@192.168.40.198:8888" "$(cat "$TMP_DIR/ctr.env")" "ctr gets the proxy read from the env file"
    assert_contains "no_proxy=$NP_BASE,localhost,10.0.0.0/8" "$(cat "$TMP_DIR/ctr.env")" "no_proxy = baseline + env file"
    assert_contains "NO_PROXY=$NP_BASE,localhost,10.0.0.0/8" "$(cat "$TMP_DIR/ctr.env")" "upper-case variant too"
    assert_contains "[ok] mirror http://192.168.40.9:5001 serves" "$OUT" "mirror probe reported"
}

@test "t_net_smoke_image_source_warns_when_env_lacks_rfc1918" {
    export ENV_PROXY_FILE="$TMP_DIR/env"
    printf '%s\n' 'http_proxy="http://192.168.40.198:8888"' 'no_proxy="localhost"' > "$ENV_PROXY_FILE"
    _prep_smoke_src "http://192.168.40.9:5001"
    _stub_curl_log
    _stub_ctr_env
    run_fn smoke_image_source
    assert_contains "no_proxy lacks RFC1918 CIDRs" "$OUT" "warns that private registries may hit the proxy"
}

@test "t_net_smoke_image_source_no_warn_with_rfc1918" {
    export ENV_PROXY_FILE="$TMP_DIR/env"
    printf '%s\n' 'http_proxy="http://192.168.40.198:8888"' 'no_proxy="localhost,192.168.0.0/16"' > "$ENV_PROXY_FILE"
    _prep_smoke_src "http://192.168.40.9:5001"
    _stub_curl_log
    _stub_ctr_env
    run_fn smoke_image_source
    assert_eq 0 "$(printf '%s\n' "$OUT" | grep -c 'lacks RFC1918')" "no warning when the env file exempts RFC1918"
}

@test "t_net_smoke_image_source_curl_noproxy_for_private_mirror" {
    export ENV_PROXY_FILE="$TMP_DIR/no-env"
    _prep_smoke_src "http://192.168.40.9:5001"
    _stub_curl_log
    _stub_ctr_env
    run_fn smoke_image_source
    assert_eq 1 "$(grep -c -- "--noproxy \*" "$TMP_DIR/curl.log")" "private mirror is probed with --noproxy '*'"
    rm -f "$TMP_DIR/curl.log"
    _prep_smoke_src "https://docker.1ms.run"
    run_fn smoke_image_source
    assert_eq 0 "$(grep -c -- "--noproxy" "$TMP_DIR/curl.log")" "public mirror is probed through the ambient proxy"
}

@test "t_net_smoke_image_source_ctr_flag_fallback" {
    export ENV_PROXY_FILE="$TMP_DIR/no-env" FAKE_CTR_NO_HOSTS_DIR=1
    _prep_smoke_src "http://192.168.40.9:5001"
    _stub_curl_log
    _stub_ctr_env
    run_fn smoke_image_source
    assert_eq 0 "$RC" "rc"
    assert_eq 2 "$(wc -l < "$TMP_DIR/ctr.log")" "ctr called twice"
    assert_contains -- "--hosts-dir" "$(sed -n '1p' "$TMP_DIR/ctr.log")" "first try carries --hosts-dir (ctr 2.x)"
    assert_eq "" "$(sed -n '2p' "$TMP_DIR/ctr.log" | grep -- '--hosts-dir')" "fallback call drops --hosts-dir (ctr 1.x)"
}

@test "t_net_smoke_prepull_injects_env_file_proxy" {
    export ENV_PROXY_FILE="$TMP_DIR/env"
    printf '%s\n' 'http_proxy="http://192.168.40.198:8888"' 'no_proxy="localhost,10.0.0.0/8"' > "$ENV_PROXY_FILE"
    _stub_ctr_env
    run_fn smoke_prepull docker.io/library/busybox:1.36
    assert_eq 0 "$RC" "rc"
    assert_contains "http_proxy=http://192.168.40.198:8888" "$(cat "$TMP_DIR/ctr.env")" "ctr gets the proxy from the env file"
    assert_contains "no_proxy=$NP_BASE,localhost,10.0.0.0/8" "$(cat "$TMP_DIR/ctr.env")" "no_proxy = baseline + env file"
    assert_eq "" "$OUT" "successful prepull is silent on the terminal"
}

@test "t_net_smoke_prepull_failure_is_logged" {
    # 回归：预拉失败曾完全静默（§6-5）
    export ENV_PROXY_FILE="$TMP_DIR/no-env" FAKE_CTR_FAIL=1
    _stub_ctr_env
    run_fn smoke_prepull docker.io/library/busybox:1.36
    assert_eq 0 "$RC" "prepull failure does not abort"
    assert_contains "[warn] prepull docker.io/library/busybox:1.36 failed" "$OUT" "terminal gets a warning naming the image"
    assert_contains "failed to resolve reference" "$OUT" "warning carries the reason from ctr"
}

# ---------------------------------------------------------------- pause 预拉（两家族共用的 common 片段）
@test "t_net_prepull_pause_image_gets_noproxy" {
    # 回归：只注入了代理、没注入 no_proxy，pause 指向内网私服时会被送进代理（§6-2）
    export ENV_PROXY_FILE="$TMP_DIR/env"
    printf '%s\n' 'http_proxy="http://192.168.40.198:8888"' 'no_proxy="localhost,10.0.0.0/8"' > "$ENV_PROXY_FILE"
    stub ctr <<'EOF'
#!/usr/bin/env bash
case "$1 $2 $3 $4" in
    "-n k8s.io images inspect") exit 1 ;;      # 本地没有 → 触发拉取
    "-n k8s.io images pull") env | grep -iE '^(https?|no|all)_proxy=' | sort > "$TMP_DIR/ctr.env" ;;
esac
exit 0
EOF
    bats_load_script setup-deb.sh
    run_fn prepull_pause_image "registry.aliyuncs.com/google_containers/pause:3.10" "registry.aliyuncs.com/google_containers/pause:3.10"
    assert_eq 0 "$RC" "rc"
    assert_contains "http_proxy=http://192.168.40.198:8888" "$(cat "$TMP_DIR/ctr.env")" "ctr gets the proxy"
    assert_contains "no_proxy=$NP_BASE,localhost,10.0.0.0/8" "$(cat "$TMP_DIR/ctr.env")" "and the no_proxy baseline + env file"
    assert_contains "NO_PROXY=$NP_BASE,localhost,10.0.0.0/8" "$(cat "$TMP_DIR/ctr.env")" "upper-case variant too"
}

# ---------------------------------------------------------------- precheck 的私服探测
_stub_curl_token_flow() {   # /v2/ 回 401 + Bearer；token 端点发 tok123；manifest 带 Bearer 才 200
    stub curl <<'EOF'
#!/usr/bin/env bash
echo "curl $*" >> "$TMP_DIR/curl.log"
case "$*" in
    *"-D -"*)
        printf 'HTTP/1.1 401 Unauthorized\r\nWww-Authenticate: Bearer realm="https://auth.example/token",service="registry.example",scope="repository:*:pull"\r\n\r\n' ;;
    *"auth.example/token?service="*) printf '{"token":"tok123"}' ;;
    *"/manifests/"*)
        case "$*" in *"Authorization: Bearer tok123"*) printf '200' ;; *) printf '401' ;; esac ;;
esac
exit 0
EOF
}

@test "t_net_precheck_registry_token_flow" {
    stub_precheck_tools
    write_precheck_config
    printf 'registry.k8s.io/pause:3.10.2\n' > "$TMP_DIR/ctr-images"     # 本地已有 pause：只让私服探测这一项说话
    _stub_curl_token_flow
    # shellcheck disable=SC2034
    FAKE_ONLY=1
    # shellcheck disable=SC2034
    FAKE_CMDS="$PRECHECK_FAKE_CMDS"
    bats_load_script setup-deb.sh
    run_fn do_precheck
    assert_eq 0 "$RC" "precheck rc"
    assert_contains "[ok] registry reachable: https://registry.aliyuncs.com/v2/ (HTTP 401)" "$OUT" "401 counts as reachable"
    assert_contains "[ok] all 2 kubeadm images reachable" "$OUT" "both images verified with the token"
    assert_eq 2 "$(grep -c -- 'Authorization: Bearer tok123' "$TMP_DIR/curl.log")" "one bearer-authenticated manifest request per image"
    assert_contains "scope=repository:google_containers/kube-apiserver:pull" "$(cat "$TMP_DIR/curl.log")" "token is requested with the image scope"
}

@test "t_net_precheck_registry_unreachable" {
    stub_precheck_tools
    write_precheck_config
    printf 'registry.k8s.io/pause:3.10.2\n' > "$TMP_DIR/ctr-images"     # 本地已有 pause：只让私服探测这一项说话
    stub curl <<'EOF'
#!/usr/bin/env bash
case "$*" in *"-D -"*) exit 7 ;; esac      # 直连丢包：curl 自己失败
esac
exit 0
EOF
    # shellcheck disable=SC2034
    FAKE_ONLY=1
    # shellcheck disable=SC2034
    FAKE_CMDS="$PRECHECK_FAKE_CMDS"
    bats_load_script setup-deb.sh
    run_fn do_precheck
    assert_eq 1 "$RC" "precheck fails"
    assert_contains "[fail] registry unreachable: https://registry.aliyuncs.com/v2/ (HTTP 000" "$OUT" "reports HTTP 000 with the registry host"
}

@test "t_net_precheck_registry_502" {
    stub_precheck_tools
    write_precheck_config
    printf 'registry.k8s.io/pause:3.10.2\n' > "$TMP_DIR/ctr-images"     # 本地已有 pause：只让私服探测这一项说话
    stub curl <<'EOF'
#!/usr/bin/env bash
case "$*" in *"-D -"*) printf 'HTTP/1.1 502 Bad Gateway\r\n\r\n' ;; esac
exit 0
EOF
    # shellcheck disable=SC2034
    FAKE_ONLY=1
    # shellcheck disable=SC2034
    FAKE_CMDS="$PRECHECK_FAKE_CMDS"
    bats_load_script setup-deb.sh
    run_fn do_precheck
    assert_eq 1 "$RC" "precheck fails"
    assert_contains "[fail] registry unreachable: https://registry.aliyuncs.com/v2/ (HTTP 502" "$OUT" "502 from an outbound proxy is reported"
}

@test "t_net_precheck_kubeadm_images_partial" {
    stub_precheck_tools
    write_precheck_config
    printf 'registry.k8s.io/pause:3.10.2\n' > "$TMP_DIR/ctr-images"     # 本地已有 pause：只让私服探测这一项说话
    stub curl <<'EOF'
#!/usr/bin/env bash
case "$*" in
    *"-D -"*) printf 'HTTP/1.1 200 OK\r\n\r\n' ;;
    *"/manifests/"*)
        case "$*" in *coredns*) printf '404' ;; *) printf '200' ;; esac ;;
esac
exit 0
EOF
    # shellcheck disable=SC2034
    FAKE_ONLY=1
    # shellcheck disable=SC2034
    FAKE_CMDS="$PRECHECK_FAKE_CMDS"
    bats_load_script setup-deb.sh
    run_fn do_precheck
    assert_eq 1 "$RC" "precheck fails"
    assert_contains "[fail] registry image unavailable: registry.aliyuncs.com/google_containers/coredns:v1.15.0 (manifest HTTP 404)" "$OUT" "names the missing image and the code"
    assert_contains "[fail] 1 of 2 kubeadm images unreachable" "$OUT" "summarizes how many are unreachable"
}
````

### C.3 `scripts/__tests__/test_mock_kubeadm.bats`

kubeadm 编排（init / join / reset / cni）与升级链路；5 条 `skip` 是手册 9.2 的目标行为。


````bash path=scripts/__tests__/test_mock_kubeadm.bats
#!/usr/bin/env bats
# kubeadm / kubectl 编排的用例（docs/脚本改进计划-POSIX日志与测试.md §4.4）。
# 背景：init / join / reset / cni 此前只有反向用例（已有集群状态时拒绝 init），正常路径零断言。
# kubeadm / kubectl / curl 全部是桩：调用记进合并日志 $CALLS，用来断言「跑了什么、什么顺序」；
# 碰系统的前置函数（sysctl、CNI 二进制、主机名…）换成记日志的桩。
# 不碰系统、不联网。运行: bash scripts/__tests__/run.sh test_mock_kubeadm
#
# 末尾带 skip 的几条是按《升级维护手册》9.2 的目标行为写的规格，9.2 落地时去掉 skip。

source "$BATS_TEST_DIRNAME/bats-helper.sh"
bats_load_script k8s-ops.sh          # 版本解析 / 升级用例；init / cni / reset 走 foreach_family
# command -v 只看桩目录
# shellcheck disable=SC2034
FAKE_STUBS_ONLY=1
export CALLS="$TMP_DIR/calls.log"    # 合并调用日志
NP_BASE="localhost,127.0.0.1,::1,10.0.0.0/8,172.16.0.0/12,192.168.0.0/16,.svc,.cluster.local"

stub kubeadm <<'EOF'
#!/usr/bin/env bash
echo "kubeadm $*" >> "$CALLS"
env | grep -iE '^no_proxy=' | sort > "$TMP_DIR/kubeadm.noproxy"
case "$*" in
    "version -o short") printf 'v%s\n' "${FAKE_KUBEADM_VERSION:-1.37.2}" ;;
    "config images list"*) cat "$TMP_DIR/kubeadm-images.txt" 2>/dev/null ;;
    "init --image-repository"*)
        echo "kubeadm: init stdout"
        if [ "${FAKE_KUBEADM_INIT_RC:-0}" -ne 0 ]; then
            echo "[preflight] some fatal error" >&2
            echo "error execution phase" >&2
            exit "$FAKE_KUBEADM_INIT_RC"
        fi
        mkdir -p "$K8S_ETC_DIR/manifests"
        : > "$K8S_ETC_DIR/admin.conf"       # 模拟真实副作用：init 成功后才有 admin.conf
        ;;
    "token create --print-join-command")
        echo "kubeadm join 10.0.0.1:6443 --token abc.123 --discovery-token-ca-cert-hash sha256:deadbeef" ;;
    "reset -f") rm -rf "$K8S_ETC_DIR" ;;
    "init phase addon all") ;;
esac
exit 0
EOF
stub kubectl <<'EOF'
#!/usr/bin/env bash
echo "kubectl $*" >> "$CALLS"
case "$*" in
    *"get ds kube-proxy"*) exit "${FAKE_KUBEPROXY_RC:-0}" ;;
    "apply -f "*) [ -f "$3" ] || { echo "kubectl: no such file: $3" >&2; exit 1; } ;;
esac
exit 0
EOF
# CNI 清单下载桩：把夹具写到 -o 指定的文件；FAKE_CURL_FAIL_FIRST / FAKE_CURL_FAIL_ALL 模拟源不可用
stub curl <<'EOF'
#!/usr/bin/env bash
echo "curl $*" >> "$CALLS"
out="" prev=""
for a in "$@"; do [ "$prev" = "-o" ] && out="$a"; prev="$a"; done
case "$*" in
    *raw.githubusercontent.com*) [ -z "${FAKE_CURL_FAIL_FIRST:-}" ] || exit 22 ;;
esac
[ -z "${FAKE_CURL_FAIL_ALL:-}" ] || exit 28
[ -n "$out" ] && cat "$TMP_DIR/manifest.fixture" > "$out"
exit 0
EOF
stub systemctl <<'EOF'
#!/usr/bin/env bash
echo "systemctl $*" >> "$CALLS"
case "$*" in
    "is-active --quiet firewalld") [ -n "${FAKE_FIREWALLD_ACTIVE:-}" ] ;;
    *) exit 0 ;;
esac
EOF
stub swapon <<'EOF'
#!/usr/bin/env bash
cat "$TMP_DIR/swapon-show" 2>/dev/null || true
EOF

# 在 bats_load_script 之后调用：把碰系统的前置函数换成往合并日志里记一步的桩
_init_overrides() {
    need_root() { :; }
    verify_containerd_cri() { echo "step: verify_containerd_cri" >> "$CALLS"; return 0; }
    set_hostname() { echo "step: set_hostname ${1:-}" >> "$CALLS"; }
    k8s_kernel_sysctl() { echo "step: k8s_kernel_sysctl" >> "$CALLS"; }
    cni_binaries() { echo "step: cni_binaries" >> "$CALLS"; }
    disable_swap_permanent() { echo "step: disable_swap_permanent" >> "$CALLS"; }
    use_apt_proxy() { :; }
    cluster_pod_cidr() { printf '%s' "${FAKE_CLUSTER_CIDR:-}"; }
    dump_kube_init_diag() { echo "step: dump_kube_init_diag" >> "$CALLS"; echo "--- crictl pods ---" >&2; }
}

# ---------------------------------------------------------------- init
@test "t_kubeadm_init_default_flags" {
    _chk_init() {
        _init_overrides
        export HOME="$TMP_DIR/home" K8S_ETC_DIR="$TMP_DIR/k8s-etc-$1"
        : > "$CALLS"
        run_fn do_init
        assert_eq 0 "$RC" "$1: init rc"
        assert_eq "kubeadm init --image-repository registry.aliyuncs.com/google_containers --pod-network-cidr 10.244.0.0/16" \
            "$(grep '^kubeadm init ' "$CALLS")" "$1: default flags, no empty argument"
        assert_contains "[ok] control plane initialized" "$OUT" "$1: success message"
        assert_eq 1 "$(test -f "$HOME/.kube/config" && echo 1 || echo 0)" "$1: kubeconfig copied from \$k8s_etc for the invoking user"
    }
    foreach_family _chk_init
}

@test "t_kubeadm_init_custom_flags" {
    _chk_init() {
        _init_overrides
        export HOME="$TMP_DIR/home" K8S_ETC_DIR="$TMP_DIR/k8s-etc-$1"
        : > "$CALLS"
        run_fn do_init -a 192.168.1.10 -c 10.10.0.0/16 --hostname node-1
        assert_eq 0 "$RC" "$1: init rc"
        assert_contains -- "--apiserver-advertise-address 192.168.1.10" "$(grep '^kubeadm init ' "$CALLS")" "$1: -a"
        assert_contains -- "--pod-network-cidr 10.10.0.0/16" "$(grep '^kubeadm init ' "$CALLS")" "$1: -c"
        assert_eq "step: set_hostname node-1" "$(grep '^step: set_hostname' "$CALLS")" "$1: --hostname reaches set_hostname"
    }
    foreach_family _chk_init
}

@test "t_kubeadm_init_runs_with_noproxy" {
    export no_proxy=localhost NO_PROXY=localhost       # 旧会话：只有 localhost
    _chk_init() {
        _init_overrides
        export HOME="$TMP_DIR/home" K8S_ETC_DIR="$TMP_DIR/k8s-etc-$1"
        run_fn do_init
        assert_eq 0 "$RC" "$1: init rc"
        assert_eq "no_proxy=$NP_BASE" "$(grep '^no_proxy=' "$TMP_DIR/kubeadm.noproxy")" "$1: kubeadm sees the full no_proxy baseline"
        assert_eq "NO_PROXY=$NP_BASE" "$(grep '^NO_PROXY=' "$TMP_DIR/kubeadm.noproxy")" "$1: upper-case variant too"
    }
    foreach_family _chk_init
}

@test "t_kubeadm_init_refuses_existing_state" {
    _chk_init() {
        _init_overrides
        export HOME="$TMP_DIR/home" K8S_ETC_DIR="$TMP_DIR/k8s-etc-$1"
        mkdir -p "$K8S_ETC_DIR"; : > "$K8S_ETC_DIR/admin.conf"
        : > "$CALLS"
        run_fn do_init
        assert_eq 1 "$RC" "$1: refuses"
        assert_contains "existing control-plane state found" "$ERR" "$1: explains"
        assert_eq "" "$(grep '^kubeadm init ' "$CALLS")" "$1: kubeadm init never runs"
    }
    foreach_family _chk_init
}

@test "t_kubeadm_init_swap_requires_flag" {
    printf '/swapfile file 2G 0B -1 /swapfile\n' > "$TMP_DIR/swapon-show"
    _chk_init() {
        _init_overrides
        export HOME="$TMP_DIR/home" K8S_ETC_DIR="$TMP_DIR/k8s-etc-$1"
        : > "$CALLS"
        run_fn do_init
        assert_eq 1 "$RC" "$1: swap on + no flag -> refuses"
        assert_contains "swap is ON" "$ERR" "$1: says why"
        assert_eq "" "$(grep '^kubeadm init ' "$CALLS")" "$1: kubeadm init not attempted"
        rm -rf "$K8S_ETC_DIR"; : > "$CALLS"
        run_fn do_init --disable-swap
        assert_eq 0 "$RC" "$1: with the flag init proceeds"
        assert_eq "step: disable_swap_permanent" "$(grep '^step: disable_swap' "$CALLS")" "$1: swap is turned off first"
        assert_eq 1 "$(grep -c '^kubeadm init ' "$CALLS")" "$1: then init runs"
    }
    foreach_family _chk_init
}

@test "t_kubeadm_init_failure_dumps_diagnostics" {
    export FAKE_KUBEADM_INIT_RC=1
    _chk_init() {
        _init_overrides
        export HOME="$TMP_DIR/home" K8S_ETC_DIR="$TMP_DIR/k8s-etc-$1"
        : > "$CALLS"
        run_fn do_init
        assert_eq 1 "$RC" "$1: init rc"
        assert_contains "error execution phase" "$ERR" "$1: kubeadm's own stderr is not hidden"
        assert_contains "[ERROR] kubeadm init failed - diagnostics below" "$ERR" "$1: announces diagnostics"
        assert_contains "--- crictl pods ---" "$ERR" "$1: diagnostics collected"
        assert_contains "reset -y" "$ERR" "$1: tells how to retry"
        assert_contains "step: dump_kube_init_diag" "$(cat "$CALLS")" "$1: diag hook ran"
    }
    foreach_family _chk_init
}

@test "t_kubeadm_init_preflight_before_kubeadm" {
    # 「半好半坏」那次的回归：内核参数、CNI 二进制必须在 kubeadm init 之前就位
    # （rhel 的 CNI 二进制在 k8s 安装步骤里做，do_init 里没有这一步）
    _chk_init() {
        _init_overrides
        export HOME="$TMP_DIR/home" K8S_ETC_DIR="$TMP_DIR/k8s-etc-$1"
        : > "$CALLS"
        run_fn do_init
        assert_eq 0 "$RC" "$1: init rc"
        local init_line sys_line cni_line
        init_line="$(grep -n '^kubeadm init ' "$CALLS" | cut -d: -f1)"
        sys_line="$(grep -n '^step: k8s_kernel_sysctl' "$CALLS" | cut -d: -f1)"
        assert_eq 1 "$(( ${sys_line:-999} < ${init_line:-0} ))" "$1: kernel sysctl before kubeadm init"
        if [ "$1" = setup-deb.sh ]; then
            cni_line="$(grep -n '^step: cni_binaries' "$CALLS" | cut -d: -f1)"
            assert_eq 1 "$(( ${cni_line:-999} < ${init_line:-0} ))" "setup-deb.sh: CNI binaries before kubeadm init"
        fi
    }
    foreach_family _chk_init
}

@test "t_kubeadm_init_rhel_guards_die_without_flags" {
    export FAKE_FIREWALLD_ACTIVE=1
    _chk_init() {
        _init_overrides
        export HOME="$TMP_DIR/home" K8S_ETC_DIR="$TMP_DIR/k8s-etc-$1"
        : > "$CALLS"
        run_fn do_init
        if [ "$1" = setup-rhel.sh ]; then
            assert_eq 1 "$RC" "rhel: active firewalld without --disable-firewall refuses"
            assert_contains "firewalld is ACTIVE" "$ERR" "rhel: explains"
            rm -rf "$K8S_ETC_DIR"; : > "$CALLS"
            run_fn do_init --disable-firewall
            assert_eq 0 "$RC" "rhel: --disable-firewall proceeds"
            assert_contains "systemctl disable --now firewalld" "$(cat "$CALLS")" "rhel: firewalld disabled first"
        else
            assert_eq 0 "$RC" "deb: has no firewalld step, init proceeds"
        fi
    }
    foreach_family _chk_init
}

# ---------------------------------------------------------------- join / reset
@test "t_kubeadm_join_prints_command" {
    _chk_join() {
        need_root() { :; }
        run_fn do_join
        assert_eq 0 "$RC" "$1: rc"
        assert_contains "Run this ON EACH WORKER node" "$OUT" "$1: says where to run it"
        assert_contains "kubeadm join 10.0.0.1:6443 --token abc.123" "$OUT" "$1: join command printed verbatim"
    }
    foreach_family _chk_join
}

@test "t_kubeadm_reset_confirmation_matrix" {
    _chk_reset() {
        need_root() { :; }
        export K8S_ETC_DIR="$TMP_DIR/k8s-etc-$1"
        mkdir -p "$K8S_ETC_DIR"; : > "$K8S_ETC_DIR/admin.conf"
        : > "$CALLS"
        run_fn do_reset                     # stdin 不是终端、没有 -y
        assert_eq 1 "$RC" "$1: refuses without -y"
        assert_contains "Non-interactive; add -y to confirm" "$ERR" "$1: explains"
        assert_eq "" "$(grep 'kubeadm reset' "$CALLS")" "$1: kubeadm reset not called"
        run_fn do_reset -y
        assert_eq 0 "$RC" "$1: -y runs"
        assert_eq "kubeadm reset -f" "$(grep 'kubeadm reset' "$CALLS")" "$1: exactly 'kubeadm reset -f'"
    }
    foreach_family _chk_reset
}

# ---------------------------------------------------------------- CNI
_FLANNEL_FIXTURE='apiVersion: v1
kind: Namespace
metadata:
  name: kube-flannel
---
  net-conf.json: |
    {
      "Network": "10.244.0.0/16",
      "Backend": {
        "Type": "vxlan"
      }
    }
---
        image: docker.io/rancher/mirrored-flannelcni-flannel-cni-plugin:v1.5.1
---
        image: docker.io/rancher/mirrored-flannelcni-flannel:v0.25.1
---
        image: docker.io/rancher/mirrored-flannel:v0.26.7
---
        image: ghcr.io/flannel-io/flannel-cni-plugin:v1.5.1
---
        image: ghcr.io/flannel-io/flannel:v0.26.7
'
_CALICO_FIXTURE='# - name: CALICO_IPV4POOL_CIDR
#   value: "192.168.0.0/16"
        image: docker.io/calico/node:v3.33.0
'

@test "t_kubeadm_cni_flannel_rewrites_both_image_generations" {
    printf '%s' "$_FLANNEL_FIXTURE" > "$TMP_DIR/manifest.fixture"
    _chk_cni() {
        _init_overrides
        export K8S_MANIFEST_TMP="$TMP_DIR/manifest-$1"
        mkdir -p "$K8S_MANIFEST_TMP"; : > "$CALLS"
        run_fn do_cni flannel -c 10.244.0.0/16
        assert_eq 0 "$RC" "$1: cni rc"
        local f="$K8S_MANIFEST_TMP/kube-flannel.yml"
        assert_grep_count 'image: docker.io/flannel/flannel-cni-plugin:v1.5.1$' "$f" 2 "$1: cni-plugin images -> flannel/flannel-cni-plugin"
        assert_grep_count 'image: docker.io/flannel/flannel:v0.26.7$' "$f" 2 "$1: flannel images -> flannel/flannel (not truncated by the prefix rule)"
        assert_grep_count 'image: docker.io/flannel/flannel:v0.25.1$' "$f" 1 "$1: the old mirrored-flannelcni-flannel name is rewritten too"
        assert_eq 0 "$(grep -c 'rancher/mirrored\|ghcr.io/flannel-io' "$f")" "$1: no upstream reference left"
        assert_eq 1 "$(grep -c '"Network": "10.244.0.0/16"' "$f")" "$1: network kept"
        assert_eq "kubectl apply -f $f" "$(grep '^kubectl apply' "$CALLS")" "$1: applies the rewritten file"
    }
    foreach_family _chk_cni
}

@test "t_kubeadm_cni_flannel_cidr_from_cluster" {
    printf '%s' "$_FLANNEL_FIXTURE" > "$TMP_DIR/manifest.fixture"
    export FAKE_CLUSTER_CIDR=10.33.0.0/16
    _chk_cni() {
        _init_overrides
        export K8S_MANIFEST_TMP="$TMP_DIR/manifest-$1"
        mkdir -p "$K8S_MANIFEST_TMP"; : > "$CALLS"
        run_fn do_cni flannel
        assert_eq 0 "$RC" "$1: cni rc"
        assert_eq 1 "$(grep -c '"Network": "10.33.0.0/16"' "$K8S_MANIFEST_TMP/kube-flannel.yml")" "$1: -c not given -> cluster pod CIDR"
        assert_eq "" "$(printf '%s\n' "$OUT" | sed -n '/differs from cluster pod CIDR/p')" "$1: no mismatch warning"
        rm -f "$K8S_MANIFEST_TMP/kube-flannel.yml"; : > "$CALLS"
        run_fn do_cni flannel -c 10.99.0.0/16
        assert_contains "[warn] -c 10.99.0.0/16 differs from cluster pod CIDR 10.33.0.0/16" "$OUT" "$1: explicit -c differing from the cluster warns"
    }
    foreach_family _chk_cni
}

@test "t_kubeadm_cni_source_fallback" {
    printf '%s' "$_FLANNEL_FIXTURE" > "$TMP_DIR/manifest.fixture"
    export FAKE_CURL_FAIL_FIRST=1
    _chk_cni() {
        _init_overrides
        export K8S_MANIFEST_TMP="$TMP_DIR/manifest-$1"
        mkdir -p "$K8S_MANIFEST_TMP"; : > "$CALLS"
        run_fn do_cni flannel
        assert_eq 0 "$RC" "$1: cni rc with the first source timing out"
        assert_eq 2 "$(grep -c '^curl ' "$CALLS")" "$1: two sources tried"
        assert_contains "[ok] downloaded from: https://gitee.com/mirrors/flannel/raw/master/Documentation/kube-flannel.yml" "$OUT" "$1: second source used"
    }
    foreach_family _chk_cni
    export FAKE_CURL_FAIL_ALL=1
    unset FAKE_CURL_FAIL_FIRST
    _chk_cni() {
        _init_overrides
        export K8S_MANIFEST_TMP="$TMP_DIR/manifest-$1"
        mkdir -p "$K8S_MANIFEST_TMP"; : > "$CALLS"
        run_fn do_cni flannel
        assert_eq 1 "$RC" "$1: all sources down -> die"
        assert_contains "download failed: all flannel manifest sources unreachable" "$ERR" "$1: explains"
        assert_eq "" "$(grep '^kubectl apply' "$CALLS")" "$1: nothing applied"
    }
    foreach_family _chk_cni
}

@test "t_kubeadm_cni_calico_pool_cidr" {
    printf '%s' "$_CALICO_FIXTURE" > "$TMP_DIR/manifest.fixture"
    _chk_cni() {
        _init_overrides
        export K8S_MANIFEST_TMP="$TMP_DIR/manifest-$1"
        mkdir -p "$K8S_MANIFEST_TMP"; : > "$CALLS"
        run_fn do_cni calico -c 10.10.0.0/16
        assert_eq 0 "$RC" "$1: cni rc"
        local f="$K8S_MANIFEST_TMP/calico.yaml"
        assert_grep_count '^ *- name: CALICO_IPV4POOL_CIDR$' "$f" 1 "$1: pool CIDR block uncommented"
        assert_grep_count '^ *value: "10.10.0.0/16"$' "$f" 1 "$1: pool CIDR = pod CIDR"
        assert_eq "" "$(grep '^kubeadm init ' "$CALLS")" "$1: calico path does not touch kubeadm"
    }
    foreach_family _chk_cni
}

@test "t_kubeadm_cni_addon_backfill_only_when_kube_proxy_missing" {
    printf '%s' "$_FLANNEL_FIXTURE" > "$TMP_DIR/manifest.fixture"
    export FAKE_KUBEPROXY_RC=1
    _chk_cni() {
        _init_overrides
        export K8S_MANIFEST_TMP="$TMP_DIR/manifest-$1"
        mkdir -p "$K8S_MANIFEST_TMP"; : > "$CALLS"
        run_fn do_cni flannel
        assert_eq 0 "$RC" "$1: cni rc"
        assert_contains "kubeadm init phase addon all" "$(cat "$CALLS")" "$1: kube-proxy missing -> addon phase"
        export FAKE_KUBEPROXY_RC=0
        rm -f "$K8S_MANIFEST_TMP/kube-flannel.yml"; : > "$CALLS"
        run_fn do_cni flannel
        assert_eq "" "$(grep 'init phase addon' "$CALLS")" "$1: kube-proxy present -> no addon phase"
    }
    foreach_family _chk_cni
}

# ---------------------------------------------------------------- 版本解析 / 升级（k8s-ops.sh）
stub apt-get <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
stub apt-cache <<'EOF'
#!/usr/bin/env bash
echo "   kubeadm | ${FAKE_APT_KUBEADM:-1.37.2-1.1} | https://pkgs.k8s.io/core:/stable:/v1.37/deb  Packages"
echo "   kubeadm | 1.37.1-1.1 | https://pkgs.k8s.io/core:/stable:/v1.37/deb  Packages"
EOF
stub dnf <<'EOF'
#!/usr/bin/env bash
echo "Available Packages"
echo "kubeadm.x86_64            ${FAKE_DNF_KUBEADM:-1.37.2-150500.1.1}            kubernetes"
EOF

@test "t_kubeadm_series_version_parsing" {
    # shellcheck disable=SC2034
    PKG=apt
    run_fn resolve_series_version 1.37
    assert_eq "1.37.2 1.37.2-1.1" "$OUT" "apt: upstream version + full package version"
    PKG=dnf
    run_fn resolve_series_version 1.37
    assert_eq "1.37.2 1.37.2-150500.1.1" "$OUT" "dnf: distro suffix stripped for kubeadm"
}

@test "t_kubeadm_series_version_strips_apt_epoch" {
    # 回归（升级维护手册 9.1 第二行）：apt-cache 带 epoch 时，传给 kubeadm upgrade apply 的版本不能带 "1:"
    # shellcheck disable=SC2034
    PKG=apt
    export FAKE_APT_KUBEADM=1:1.38.2-1.1
    run_fn resolve_series_version 1.38
    assert_eq "1.38.2 1:1.38.2-1.1" "$OUT" "apt epoch stripped from the upstream version, kept for the package version"
    unset FAKE_APT_KUBEADM
}

@test "t_kubeadm_upgrade_already_latest" {
    # shellcheck disable=SC2034
    PKG=apt
    run_fn resolve_upgrade_target ""
    assert_eq 0 "$RC" "already at the latest patch -> exit 0"
    assert_contains "using current series: v1.37" "$OUT" "series defaults to the running one"
    assert_eq "[STATUS] skipped" "$(printf '%s\n' "$OUT" | sed -n '$p')" "reports skipped (last line, as the GUI reads it)"
}

@test "t_kubeadm_upgrade_no_package_for_series" {
    # shellcheck disable=SC2034
    PKG=apt
    export FAKE_APT_KUBEADM=1.36.2-1.1          # 仓库里只剩 1.36 / 1.37
    run_fn resolve_upgrade_target 1.30
    assert_eq 1 "$RC" "no package -> die"
    assert_contains "no package found for series v1.30 (pkgs.k8s.io keeps only the last 3 minors)" "$ERR" "explains the 3-minor window"
}

# ---- 以下按《升级维护手册》9.2 的目标行为占位：落地时把断言写全、去掉 skip（规格见改进文档 §7.2 / §7.3）----
@test "t_kubeadm_install_pkgs_unlock_scope" { skip "手册 9.2 P1-3 剩余：仍带 --allow-change-held-packages（按实际安装面解锁已做）"; }
@test "t_kubeadm_upgrade_control_sequence" { skip "手册 9.2 P1-1 已大半落地：首控制面校验/etcd 备份/drain(5m)/uncordon 见 k8s-ops.bats t_upgrade_control_full_flow_backup_apply_drain_uncordon；这里只剩 upgrade-precheck 未落地"; }
@test "t_upgrade_node_role_order" { skip "手册 9.2 P1-1：控制面 / Worker 各自的顺序，默认 drain"; }
@test "t_upgrade_target_refuses_downgrade_and_minor_skip" { skip "改进文档 §7.3-4：装包之前拒绝降级和跳 minor"; }
@test "t_k8s_update_refuses_minor_bump" { skip "改进文档 §7.3-3：k8s-update -k <新系列> 不能跨 minor"; }
````

### C.4 `scripts/__tests__/test_idempotent.bats`

连跑两次：不报错、不重复、无事可做时不吭声。


````bash path=scripts/__tests__/test_idempotent.bats
#!/usr/bin/env bats
# 幂等性用例（docs/脚本改进计划-POSIX日志与测试.md §4.5）：同一个动作连跑两次，第二次不许报错、
# 不许再改东西。全部走桩 + 临时路径，不碰系统、不联网。
# 运行: bash scripts/__tests__/run.sh test_idempotent
#
# 判定四条：① 第二次 rc=0；② 结果文件不重复、不膨胀（逐字节一致，或除时间戳注释行外一致）；
# ③ 第二次不再打印「已变更」类提示；④ 备份/轮转类动作按保留数收敛。
# 带 skip 的是规格（见文档 §4.5 的表）：对应脚本补上路径覆盖变量、或口径定了之后把断言写全、去掉 skip。

source "$BATS_TEST_DIRNAME/bats-helper.sh"
bats_load_script k8s-ops.sh
# command -v 只看桩目录，不受开发机装了什么影响
# shellcheck disable=SC2034
FAKE_STUBS_ONLY=1

# ---------------------------------------------------------------- containerd certs.d（两家族共用 common 片段）
# 两种起点：① 模板里有旧式 registry.mirrors 段（原地改写）；② 模板里压根没有 registry 段（追加一段）。
# ② 走的是 `cat >> "$cfg"`，是最容易在第二次运行时追加出重复段的路径。
_chk_certs_d() { # $1=脚本名
    local cfg="$TMP_DIR/config-$1.toml" certs="$TMP_DIR/certs-$1.d" first
    cat > "$cfg" <<'EOF'
version = 3
[plugins."io.containerd.cri.v1.images".registry.mirrors."docker.io"]
  endpoint = ["https://docker.1ms.run"]
EOF
    run_fn enable_containerd_certs_d "$cfg" "$certs"
    assert_eq 0 "$RC" "$1: first run rc"
    first="$(cat "$cfg")"
    run_fn enable_containerd_certs_d "$cfg" "$certs"
    assert_eq 0 "$RC" "$1: second run rc"
    assert_eq "$first" "$(cat "$cfg")" "$1: second run leaves the file byte-identical"
    assert_grep_count '^[[:space:]]*config_path = ' "$cfg" 1 "$1: config_path written exactly once"

    cat > "$cfg" <<'EOF'
version = 3
[plugins."io.containerd.cri.v1.images"]
  sandbox_image = "registry.aliyuncs.com/google_containers/pause:3.10"
EOF
    run_fn enable_containerd_certs_d "$cfg" "$certs"
    assert_eq 0 "$RC" "$1: registry section absent, first run rc"
    first="$(cat "$cfg")"
    assert_grep_count '^[[:space:]]*config_path = ' "$cfg" 1 "$1: registry section appended once"
    run_fn enable_containerd_certs_d "$cfg" "$certs"
    assert_eq 0 "$RC" "$1: registry section absent, second run rc"
    assert_eq "$first" "$(cat "$cfg")" "$1: second run does not append a second registry section"
    assert_grep_count '^[[:space:]]*config_path = ' "$cfg" 1 "$1: still exactly one config_path"
}

@test "t_idem_enable_containerd_certs_d" {
    foreach_family _chk_certs_d
}

# ---------------------------------------------------------------- /etc/hosts 自解析（common 片段）
_chk_hosts() { # $1=脚本名
    local hosts="$TMP_DIR/hosts-$1" orig
    export HOSTS_FILE="$hosts"
    printf '127.0.0.1 localhost\n::1 localhost\n' > "$hosts"
    orig="$(cat "$hosts")"
    run_fn ensure_self_hosts_entry node1
    assert_eq 0 "$RC" "$1: first run rc"
    assert_contains "[ok] /etc/hosts self-resolution added: 192.168.1.10 node1" "$OUT" "$1: tells what it added"
    run_fn ensure_self_hosts_entry node1
    assert_eq 0 "$RC" "$1: second run rc"
    assert_eq "" "$OUT" "$1: second run has nothing to do"
    assert_grep_count 'node1$' "$hosts" 1 "$1: exactly one node1 line"
    assert_eq "$orig" "$(grep -v ' node1$' "$hosts")" "$1: existing lines untouched"

    # 用户手工写过指向别的 IP 的映射：尊重，不再追加
    printf '127.0.0.1 localhost\n10.0.0.5 node1\n' > "$hosts"
    run_fn ensure_self_hosts_entry node1
    assert_eq 0 "$RC" "$1: user mapping present, rc"
    assert_eq "" "$OUT" "$1: user mapping is left alone"
    assert_eq 2 "$(wc -l < "$hosts")" "$1: nothing appended next to the user mapping"
}

@test "t_idem_ensure_self_hosts_entry" {
    stub ip <<'EOF'
#!/usr/bin/env bash
echo "1.1.1.1 via 192.168.1.1 dev eth0 src 192.168.1.10 uid 0"
EOF
    foreach_family _chk_hosts
}

# ---------------------------------------------------------------- etcd 备份：按 -k 收敛
@test "t_idem_etcd_backup_rotation" {
    local dir="$TMP_DIR/backups" i
    need_root() { :; }
    need_control_plane() { :; }
    export ETCD_DATA_DIR="$TMP_DIR/etcd"
    mkdir -p "$ETCD_DATA_DIR" "$dir"
    stub kubectl <<'EOF'
#!/usr/bin/env bash
case "$*" in
    *"get pods"*) echo "etcd-master" ;;
    *"snapshot save"*) : > "${!#}" ;;   # Pod 里写快照：最后一个参数是落点（hostPath）
    *"snapshot status"*) echo "hash: 1234, revision: 7, total keys: 100" ;;
esac
exit 0
EOF
    # 三份旧快照，越往后越新；-k 2 跑完后应只剩「新快照 + 最新的那份旧快照」
    for i in 1 2 3; do
        : > "$dir/etcd-snapshot-2026010${i}-000000.db"
        touch -d "2026-01-0${i} 00:00:00" "$dir/etcd-snapshot-2026010${i}-000000.db"
    done
    run_fn do_etcd_backup "$dir" -k 2
    assert_eq 0 "$RC" "backup rc"
    assert_contains "[STATUS] changed" "$OUT" "reports changed"
    assert_eq 2 "$(ls "$dir"/etcd-snapshot-*.db | wc -l)" "-k 2 keeps exactly two snapshots"
    assert_eq 1 "$(ls "$dir"/etcd-snapshot-2026010[23]-*.db | wc -l)" "newest old snapshot survives, older two rotated out"
    assert_contains "Removing old snapshots (keeping 2)" "$OUT" "tells what was rotated"
}

@test "t_idem_etcd_backup_rejects_bad_keep" {
    local dir="$TMP_DIR/backups"
    need_root() { :; }
    need_control_plane() { :; }
    mkdir -p "$dir"
    run_fn do_etcd_backup "$dir" -k abc
    assert_fails "-k abc is rejected" test "$RC" -eq 0
    assert_contains "-k expects a number" "$ERR" "says why"
    assert_eq "" "$(ls "$dir")" "nothing written"
}

# ---------------------------------------------------------------- setup-proxy：环境文件重跑不膨胀
@test "t_idem_proxy_env_file_rerun" {
    local first v
    bats_load_script setup-proxy.sh
    need_root() { :; }
    # shellcheck disable=SC2034
    APT_CONF="$TMP_DIR/apt/95proxy"
    # shellcheck disable=SC2034
    DNF_CONF="$TMP_DIR/dnf/dnf.conf"
    ENV_FILE="$TMP_DIR/environment"
    BACKUP_DIR="$TMP_DIR/proxy-backup"
    # 环境文件里有脚本不认识的行（运维手写的），重跑后必须还在
    printf 'LANG="en_US.UTF-8"\nhttp_proxy="http://stale:1"\n' > "$ENV_FILE"
    # shellcheck disable=SC2034
    FAKE_ONLY=1
    # shellcheck disable=SC2034
    FAKE_CMDS="apt-get dnf"
    run_fn do_apply
    assert_eq 0 "$RC" "first apply rc"
    first="$(cat "$ENV_FILE")"
    assert_contains 'LANG="en_US.UTF-8"' "$first" "unrelated line kept"
    assert_grep_count '^http_proxy=' "$ENV_FILE" 1 "stale proxy line replaced, not duplicated"
    run_fn do_apply
    assert_eq 0 "$RC" "second apply rc"
    assert_eq "$first" "$(cat "$ENV_FILE")" "second apply leaves the env file byte-identical"
    # http/https/all/ALL/no 五个变量各一行
    local v
    for v in http_proxy https_proxy all_proxy ALL_PROXY no_proxy; do
        assert_grep_count "^$v=" "$ENV_FILE" 1 "exactly one $v line"
    done
}

# ---------------------------------------------------------------- setup-time：chrony 配置重跑只差时间戳注释
@test "t_idem_chrony_conf_rerun" {
    local conf="$TMP_DIR/chrony/chrony.conf" first
    bats_load_script setup-time.sh
    # shellcheck disable=SC2034
    BACKUP_DIR="$TMP_DIR/time-backup"
    run_fn write_chrony_conf "$conf" "ntp1.lan,10.0.0.1"
    assert_eq 0 "$RC" "first write rc"
    first="$(grep -v '^# written by' "$conf")"
    run_fn write_chrony_conf "$conf" "ntp1.lan,10.0.0.1"
    assert_eq 0 "$RC" "second write rc"
    assert_eq "$first" "$(grep -v '^# written by' "$conf")" "second write differs only in the timestamp comment"
    assert_grep_count '^server ' "$conf" 2 "no duplicate server lines"
}

# ---------------------------------------------------------------- 规格（待对应脚本补齐后再打开）
@test "t_idem_smoke_test_rerunnable" {
    skip "待 k8s-ops.sh 的 smoke 链路桩补齐：连跑两次 rc=0，default 命名空间不残留 deployment/svc/pod"
}

@test "t_idem_drain_second_run_reports_skipped" {
    skip "§6-4 口径待定：节点已 Drained 时第二次 drain 应只打一行 [STATUS] skipped（现在打两行）"
}

@test "t_idem_kvm_osdb_update_rerun" {
    skip "待 kvm-setup.sh 的 osdb/img-url 落点支持路径覆盖：连跑两次 rc=0，清单不出现重复条目"
}

@test "t_idem_gen_images_main_rerun" {
    skip "待 gen-images.sh 的声明清单落点支持路径覆盖：同一份 images.txt 两次输出逐字节一致"
}
````

### C.5 `scripts/__tests__/test_portability.bats`

可移植性基线的静态用例（§2.5）。


````bash path=scripts/__tests__/test_portability.bats
#!/usr/bin/env bats
# 可移植性基线（docs/脚本改进计划-POSIX日志与测试.md §2.5）的静态用例：只读扫描 scripts/*.sh，不改任何文件。
# 三类用例：① 守住现状（今天就绿）；② 棘轮（数字只能降，降下来就改上限）；③ 红测——规则落地前 skip 并注明编号。
# 运行: bash scripts/__tests__/run.sh portability

source "$BATS_TEST_DIRNAME/bats-helper.sh"
ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
SCRIPTS="$ROOT/scripts"

# 去掉注释行和空行之后的代码行，带「文件名:行号:」前缀
_code_lines() { # $@=文件
    grep -nHvE '^[[:space:]]*(#|$)' "$@"
}

# ---------- ① 守住现状 ----------

# P14：bash 版本底线 4.0——4.2 及以后才有的写法一个都不该出现（新代码默认 POSIX 写法，见 §2.5 对照表）
@test "t_port_bash_floor_40" {
    local hits
    hits=$(_code_lines "$SCRIPTS"/*.sh \
        | grep -E 'declare -n|local -n|\$\{[A-Za-z_0-9]+@|declare -g|local -g|\[\[ -v |wait -n|%\([a-zA-Z]\)T|lastpipe' \
        || true)
    assert_eq "" "$hits" "bash 4.2+ constructs found"
}

# AGENTS.md：脚本一律 LF（离线拷贝 scripts/ 目录到 Linux 机器，CRLF 会让 shebang 和 heredoc 一起坏）
@test "t_port_lf_only" {
    local f
    for f in "$SCRIPTS"/*.sh; do
        assert_eq 0 "$(grep -c $'\r' "$f" || true)" "$(basename "$f"): CR bytes"
    done
}

# P2 的现状锚点：已有防呆段的 8 个脚本，段的位置（紧跟 shebang 注释）和 exec 行要一致。
# 日志底座的 log_header 也引用 $BASH_VERSION，所以只认「^if [ -z … ]; then」这一整行
@test "t_port_sh_guard_shape" {
    local f guard='if \[ -z "\${BASH_VERSION:-}" \]; then' n=0
    for f in "$SCRIPTS"/*.sh; do
        grep -q "^$guard\$" "$f" || continue
        n=$((n + 1))
        assert_eq 3 "$(grep -n "^$guard\$" "$f" | head -n1 | cut -d: -f1)" "$(basename "$f"): guard sits below the shebang comment"
        assert_eq 1 "$(grep -c "^$guard\$" "$f")" "$(basename "$f"): exactly one guard"
        assert_eq 'if [ -z "${BASH_VERSION:-}" ]; then
  exec bash "$0" "$@"' "$(grep -A1 "^$guard\$" "$f")" "$(basename "$f"): guard and exec lines"
    done
    assert_eq 8 "$n" "scripts carrying the guard today"
}

# P2 的验收：用 dash 调用时自动改用 bash 重跑，输出用法而不是语法错误。
# 只跑「--help 在任何写操作之前」的 4 个脚本；其余脚本的帮助路径有副作用，等 P2 补齐防呆段时一起加进来。
@test "t_port_reexec_under_dash" {
    command -v dash >/dev/null 2>&1 || skip "需要 dash（Debian/Ubuntu 的 /bin/sh）"
    local f out rc names="export-images import-images push-images sync-images"
    # 防呆之后是 bash 真跑：日志底座在非 root 下不落盘，这里再明确关一次
    export LOG_DIR=""
    for f in $names; do
        rc=0
        out=$(dash "$SCRIPTS/$f.sh" --help 2>&1) || rc=$?
        assert_eq 0 "$rc" "$f --help under dash: exit code"
        case "$out" in
            *[Uu]sage*|*用法*) ;;
            *)
                echo "  FAIL [$BATS_TEST_DESCRIPTION] $f: no usage printed; got:" >&2
                printf '%s\n' "$out" >&2
                return 1 ;;
        esac
        case "$out" in
            *"Syntax error"*|"*not found"*)
                echo "  FAIL [$BATS_TEST_DESCRIPTION] $f: dash error leaked: $out" >&2
                return 1 ;;
        esac
    done
}

# ---------- ② 棘轮 ----------

# P3：输出统一 printf。echo -e / echo -n 的处数只能降；改到 0 之后把这条换成 assert_eq 0
@test "t_port_echo_flags_ratchet" {
    local n
    n=$(_code_lines "$SCRIPTS"/*.sh | grep -cE '(^|[^-])echo (-e|-n)( |$)' || true)
    assert_fails "echo -e/-n must not exceed 12 (now ${n:-0})" test "$n" -gt 12
}

# ---------- ③ 红测：规则落地前 skip，编号见 §2.5 ----------

@test "t_port_shebang_parity" {
    skip "P1 待处理：现在 8 个 #!/bin/bash、7 个 #!/usr/bin/env bash，目标 15 个一致"
}

@test "t_port_sh_guard_parity" {
    skip "P2 待处理：15 个脚本都要有逐字一致的防呆段（现在 8 个有，7 个没有；t_port_sh_guard_shape / t_port_reexec_under_dash 守现状）"
}

@test "t_port_color_only_on_tty" {
    skip "P4 待处理：check-images / export-images / import-images 无条件输出 ANSI 颜色"
}

@test "t_port_lc_all_on_sorted_pipes" {
    skip "P5 待处理：解析命令输出的管道前补 LC_ALL=C（12 处 sort）"
}

@test "t_port_deps_checked" {
    skip "P15 待处理：外部命令首次使用前 command -v（virt-install、systemctl、ip、curl、setsid、systemd-run…）"
}

@test "t_port_early_exit_pipes" {
    skip "P9 待处理：长输出后接 head -n1 / awk … exit 的 4 处改为读完全部输入"
}

@test "t_port_awk_dual_implementation" {
    skip "P6 / §4.9 I2：RHEL 家族目标是 gawk，全量只用 mawk 验过"
}
````

### C.6 `scripts/__tests__/debian_13.bats`

Debian 系：识别、独立 security 套件、keyring、组件集、docker 源代号回退。


````bash path=scripts/__tests__/debian_13.bats
#!/usr/bin/env bats
# Debian 系基础测试（docs/脚本改进计划-POSIX日志与测试.md §4.7）。
# 夹具 = 各版本官方镜像里 /etc/os-release 的字段（2026-12 对照各发行版 base-files 包核对），
# 通过 OS_RELEASE_FILE 喂给 setup-deb.sh；写文件一律落在 APT_DIR / DOCKER_APT_* 指向的临时目录。
# 全部走桩，不碰系统、不联网。运行: bash scripts/__tests__/run.sh debian

source "$BATS_TEST_DIRNAME/bats-helper.sh"
bats_load_script setup-deb.sh
# command -v 只看桩目录
# shellcheck disable=SC2034
FAKE_STUBS_ONLY=1

need_root() { :; }
APT_DIR="$TMP_DIR/apt"
# shellcheck disable=SC2034
DOCKER_APT_KEYRING="$TMP_DIR/apt/keyrings/docker.asc"
DOCKER_APT_SOURCES="$TMP_DIR/apt/sources.list.d/docker.sources"

# apt 链路的四个桩：只记调用日志。wget 由 WGET_MISSING_SUITE 控制「镜像站没有这个代号目录」
_stub_apt_chain() {
    stub apt-get <<'EOF'
#!/usr/bin/env bash
echo "apt-get $*" >> "$TMP_DIR/apt.log"
exit 0
EOF
    stub apt-config <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
    stub wget <<'EOF'
#!/usr/bin/env bash
echo "wget $*" >> "$TMP_DIR/wget.log"
case "$*" in *"dists/${WGET_MISSING_SUITE:-none}/Release"*) exit 8 ;; esac
exit 0
EOF
    stub curl <<'EOF'
#!/usr/bin/env bash
echo "curl $*" >> "$TMP_DIR/curl.log"
while [ $# -gt 0 ]; do
    [ "$1" = "-o" ] && : > "$2"
    shift
done
exit 0
EOF
}

# detect_distro + setup_docker_apt_repo 连着跑（真机上 DIST / CODENAME 就是这么来的）
_docker_repo() { detect_distro; setup_docker_apt_repo mirrors.aliyun.com; }

# ---------- 识别 ----------

@test "t_debian13_detect_distro" {
    mk_os_release name="Debian GNU/Linux" version_id=13 id=debian \
        pretty="Debian GNU/Linux 13 (trixie)" codename=trixie
    run_fn peek_distro
    assert_eq 0 "$RC" "detect rc"
    assert_eq "debian|13|trixie" "$OUT" "DIST|MAJOR|CODENAME"
}

@test "t_debian_supported_versions" {
    local v
    for v in "12 bookworm" "11 bullseye"; do
        set -- $v
        mk_os_release version_id="$1" id=debian codename="$2"
        run_fn peek_distro
        assert_eq 0 "$RC" "Debian $1 rc"
        assert_eq "debian|$1|$2" "$OUT" "Debian $1"
    done
    # 点版本取主版本号
    mk_os_release version_id=13.1 id=debian codename=trixie
    run_fn peek_distro
    assert_eq "debian|13|trixie" "$OUT" "13.1 -> MAJOR 13"
}

@test "t_debian10_rejected" {
    mk_os_release version_id=10 id=debian codename=buster
    run_fn peek_distro
    assert_fails "Debian 10 is refused" test "$RC" -eq 0
    assert_contains "Debian 10 not supported" "$ERR" "says which version and why"
}

@test "t_debian_without_codename_rejected" {
    mk_os_release version_id=13 id=debian
    run_fn peek_distro
    assert_fails "no VERSION_CODENAME is refused" test "$RC" -eq 0
    assert_contains "Cannot read VERSION_CODENAME" "$ERR" "names the missing field"
}

@test "t_debian_derivative_via_id_like" {
    # ID 不在白名单、ID_LIKE 提到 debian 的衍生版按 debian 处理，后面的版本门槛照常
    mk_os_release version_id=12 id=raspbian like=debian codename=bookworm
    run_fn peek_distro
    assert_eq 0 "$RC" "debian-blooded derivative rc"
    assert_eq "debian|12|bookworm" "$OUT" "derivative treated as debian"
    mk_os_release version_id=12 id=deepin like=deepin codename=bookworm
    run_fn peek_distro
    assert_fails "ID_LIKE without debian/ubuntu is refused" test "$RC" -eq 0
    assert_contains "Ubuntu/Debian only, detected: deepin 12" "$ERR" "reports the detected id"
}

# ---------- 换源：独立 security 套件、keyring、组件集 ----------

@test "t_debian13_mirror_security_suite_and_keyring" {
    _stub_apt_chain
    mk_os_release version_id=13 id=debian codename=trixie
    run_fn do_mirror 1
    assert_eq 0 "$RC" "mirror rc"
    local src="$APT_DIR/sources.list.d/debian.sources" body
    body="$(cat "$src")"
    assert_contains "URIs: https://mirrors.aliyun.com/debian/" "$body" "main repo under /debian"
    assert_contains "URIs: https://mirrors.aliyun.com/debian-security/" "$body" "security suite is a separate path on Debian"
    assert_contains "Suites: trixie trixie-updates trixie-backports" "$body" "suites use the codename"
    assert_contains "Suites: trixie-security" "$body" "security suite name"
    assert_contains "Signed-By: /usr/share/keyrings/debian-archive-keyring.gpg" "$body" "debian keyring"
    assert_grep_count 'non-free-firmware' "$src" 2 "trixie has non-free-firmware in both stanzas"
    assert_contains "update" "$(cat "$TMP_DIR/apt.log")" "refreshes the index"
}

@test "t_debian11_components_without_firmware" {
    _stub_apt_chain
    mk_os_release version_id=11 id=debian codename=bullseye
    run_fn do_mirror 1
    assert_eq 0 "$RC" "mirror rc"
    local src="$APT_DIR/sources.list.d/debian.sources"
    assert_contains "Components: main contrib non-free" "$(cat "$src")" "bullseye components"
    assert_grep_count 'non-free-firmware' "$src" 0 "non-free-firmware only exists from bookworm on"
}

# ---------- docker-ce 源：代号回退 ----------

@test "t_debian_docker_repo_falls_back_to_bookworm" {
    _stub_apt_chain
    mk_os_release version_id=13 id=debian codename=trixie
    export WGET_MISSING_SUITE=trixie
    run_fn _docker_repo
    assert_eq 0 "$RC" "docker repo rc"
    assert_contains "dists/trixie/Release" "$(cat "$TMP_DIR/wget.log")" "probes the mirror for trixie first"
    assert_contains "falling back to bookworm" "$OUT" "tells the operator about the fallback"
    assert_contains "Suites: bookworm" "$(cat "$DOCKER_APT_SOURCES")" "sources use the fallback suite"
    assert_contains "URIs: https://mirrors.aliyun.com/docker-ce/linux/debian" "$(cat "$DOCKER_APT_SOURCES")" "repo path follows DIST"
    assert_contains "/docker-ce/linux/debian/gpg" "$(cat "$TMP_DIR/curl.log")" "keyring downloaded from the same path"
}

@test "t_debian13_docker_repo_keeps_trixie_when_mirror_has_it" {
    _stub_apt_chain
    mk_os_release version_id=13 id=debian codename=trixie
    run_fn _docker_repo
    assert_eq 0 "$RC" "docker repo rc"
    assert_contains "Suites: trixie" "$(cat "$DOCKER_APT_SOURCES")" "no fallback when the mirror has trixie"
    case "$OUT" in
        *"falling back"*)
            echo "  FAIL [$BATS_TEST_DESCRIPTION] must not warn about a fallback" >&2
            return 1 ;;
    esac
}

# ---------- 规格（待前置改造后打开） ----------

@test "t_debian_derivative_mirror_layout" {
    skip "§2.4 第 3 步：镜像站没有该衍生版的仓库时要明确跳过换源并说明（现在只有代号回退）"
}
````

### C.7 `scripts/__tests__/ubuntu_2404.bats`

Ubuntu：ID_LIKE 归入、security 同路径、docker 源代号 noble。


````bash path=scripts/__tests__/ubuntu_2404.bats
#!/usr/bin/env bats
# Ubuntu 24.04 套件（docs/脚本改进计划-POSIX日志与测试.md §4.7）。
# 夹具 = Ubuntu 24.04 官方镜像的 /etc/os-release（VERSION_CODENAME 不带引号、ID_LIKE=debian）。
# 换源的通用路径已有用例（setup-deb.bats 的 t_mirror_*、setup-deb.bats:817 用的就是 24.04 夹具），
# 这里只放 Ubuntu 特有的分支：ID_LIKE 归入 ubuntu、security 与主仓库同路径、docker 源代号 noble。
# 全部走桩，不碰系统、不联网。运行: bash scripts/__tests__/run.sh ubuntu

source "$BATS_TEST_DIRNAME/bats-helper.sh"
bats_load_script setup-deb.sh
# command -v 只看桩目录
# shellcheck disable=SC2034
FAKE_STUBS_ONLY=1

need_root() { :; }
APT_DIR="$TMP_DIR/apt"
# shellcheck disable=SC2034
DOCKER_APT_KEYRING="$TMP_DIR/apt/keyrings/docker.asc"
DOCKER_APT_SOURCES="$TMP_DIR/apt/sources.list.d/docker.sources"

# Ubuntu 24.04.1 LTS 的 os-release（字段顺序照原文件）
_ubuntu_noble() {
    mk_os_release pretty="Ubuntu 24.04.1 LTS" name=Ubuntu version_id=24.04 codename=noble \
        id=ubuntu like=debian
}

_stub_apt_chain() {
    stub apt-get <<'EOF'
#!/usr/bin/env bash
echo "apt-get $*" >> "$TMP_DIR/apt.log"
exit 0
EOF
    stub apt-config <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
    stub wget <<'EOF'
#!/usr/bin/env bash
echo "wget $*" >> "$TMP_DIR/wget.log"
case "$*" in *"dists/${WGET_MISSING_SUITE:-none}/Release"*) exit 8 ;; esac
exit 0
EOF
    stub curl <<'EOF'
#!/usr/bin/env bash
echo "curl $*" >> "$TMP_DIR/curl.log"
while [ $# -gt 0 ]; do
    [ "$1" = "-o" ] && : > "$2"
    shift
done
exit 0
EOF
}

_docker_repo() { detect_distro; setup_docker_apt_repo mirrors.aliyun.com; }

# ---------- 识别 ----------

@test "t_ubuntu2404_detect_distro" {
    _ubuntu_noble
    run_fn peek_distro
    assert_eq 0 "$RC" "detect rc"
    assert_eq "ubuntu||noble" "$OUT" "DIST|MAJOR|CODENAME (Ubuntu has no MAJOR gate)"
}

@test "t_ubuntu_derivative_via_id_like" {
    # ID_LIKE 同时提到 ubuntu 和 debian：归 ubuntu（debian 只排在后面才会命中）
    mk_os_release version_id=22.04 id=linuxmint like="ubuntu debian" codename=jammy
    run_fn peek_distro
    assert_eq 0 "$RC" "ubuntu-blooded derivative rc"
    assert_eq "ubuntu||jammy" "$OUT" "linuxmint is handled as ubuntu"
    mk_os_release version_id=24.04 id=pop like=ubuntu codename=noble
    run_fn peek_distro
    assert_eq "ubuntu||noble" "$OUT" "Pop!_OS is handled as ubuntu"
    mk_os_release version_id=24.04 id=fedora like="rhel centos fedora" codename=""
    run_fn peek_distro
    assert_fails "rpm-blooded distro is refused" test "$RC" -eq 0
    assert_contains "Ubuntu/Debian only, detected: fedora 24.04" "$ERR" "reports the detected id"
}

# ---------- 换源：security 与主仓库同路径 ----------

@test "t_ubuntu_mirror_single_path_for_security" {
    _stub_apt_chain
    _ubuntu_noble
    run_fn do_mirror 1
    assert_eq 0 "$RC" "mirror rc"
    local src="$APT_DIR/sources.list.d/ubuntu.sources" body
    body="$(cat "$src")"
    assert_grep_count 'URIs: https://mirrors.aliyun.com/ubuntu/' "$src" 2 "main and security share /ubuntu/"
    assert_grep_count 'debian' "$src" 0 "no debian path on ubuntu"
    assert_contains "Suites: noble noble-updates noble-backports" "$body" "suites"
    assert_contains "Suites: noble-security" "$body" "security suite"
    assert_contains "Components: main restricted universe multiverse" "$body" "ubuntu components"
    assert_contains "Signed-By: /usr/share/keyrings/ubuntu-archive-keyring.gpg" "$body" "ubuntu keyring"
    assert_grep_count 'non-free' "$src" 0 "no non-free component on ubuntu"
}

# ---------- docker-ce 源：代号 noble，回退目标也是 noble ----------

@test "t_ubuntu_docker_repo_suite_noble" {
    _stub_apt_chain
    _ubuntu_noble
    run_fn _docker_repo
    assert_eq 0 "$RC" "docker repo rc"
    assert_contains "URIs: https://mirrors.aliyun.com/docker-ce/linux/ubuntu" "$(cat "$DOCKER_APT_SOURCES")" "repo path follows DIST"
    assert_contains "Suites: noble" "$(cat "$DOCKER_APT_SOURCES")" "suite is the codename"
}

@test "t_ubuntu_docker_repo_no_fallback_warning_when_target_equals_fallback" {
    _stub_apt_chain
    _ubuntu_noble
    # 镜像站连 noble 都没有：代号保持 noble（回退目标就是自己），但不能再写「回退到 noble」误导人
    export WGET_MISSING_SUITE=noble
    run_fn _docker_repo
    assert_eq 0 "$RC" "docker repo rc"
    assert_contains "Suites: noble" "$(cat "$DOCKER_APT_SOURCES")" "suite unchanged"
    case "$OUT" in
        *"falling back"*)
            echo "  FAIL [$BATS_TEST_DESCRIPTION] fallback to itself must not be announced" >&2
            return 1 ;;
    esac
}

# ---------- 规格（待定口径 / 待前置改造后打开） ----------

@test "t_ubuntu_version_floor_enforced" {
    skip "文件头写 Ubuntu 18.04+，detect_distro 没有版本门槛：更老的版本要不要拒绝待定"
}

@test "t_ubuntu_swap_zram_disabled" {
    skip "待 disable_swap_permanent 的落点支持路径覆盖：桌面版 Ubuntu 的 zram swap 也要关掉"
}

@test "t_ubuntu_cloud_image_url_and_cloud_init" {
    skip "kvm create --cloud -o ubuntu24.04 的镜像 URL 与 cloud-init 参数（t_cloud_img_* 已覆盖镜像，参数拼装待补）"
}
````

### C.8 `scripts/__tests__/rocky_9.bats`

RHEL 系：识别、dnf4 旗标、CNI 插件复制、firewalld / SELinux 提示、docker-ce 的 centos 目录。


````bash path=scripts/__tests__/rocky_9.bats
#!/usr/bin/env bats
# Rocky Linux 9 套件（docs/脚本改进计划-POSIX日志与测试.md §4.7）：RHEL 系 + SELinux / firewalld 提示。
# 夹具 = Rocky Linux 9.5 官方镜像的 /etc/os-release，通过 OS_RELEASE_FILE 喂给 setup-rhel.sh
# （T2 改造后 rhel 的 detect_distro 才读这个变量）。全部走桩，不碰系统、不联网。
# 运行: bash scripts/__tests__/run.sh rocky

source "$BATS_TEST_DIRNAME/bats-helper.sh"
bats_load_script setup-rhel.sh
# command -v 只看桩目录
# shellcheck disable=SC2034
FAKE_STUBS_ONLY=1

need_root() { :; }
CNI_BIN_DIR="$TMP_DIR/cni-bin"
export CNI_SRC_DIR="$TMP_DIR/cni-src"

# dnf 桩：记日志；--version 由 DNF_VERSION_OUT 决定（dnf4 裸版本号 / dnf5 "dnf5 version x.y.z"）；
# install containernetworking-plugins 时把插件放进 CNI_SRC_DIR，模拟 Fedora 包落在 /usr/libexec/cni
_stub_dnf() {
    stub dnf <<'EOF'
#!/usr/bin/env bash
echo "dnf $*" >> "$TMP_DIR/dnf.log"
case "$1" in
    --version) echo "${DNF_VERSION_OUT:-4.20.0}" ;;
    install)
        mkdir -p "$CNI_SRC_DIR"
        for p in loopback bridge portmap host-local; do : > "$CNI_SRC_DIR/$p"; done ;;
esac
exit 0
EOF
}

_rocky() { # Rocky Linux 9.5 (Blue Onyx)
    mk_os_release name="Rocky Linux" version_id=9.5 id=rocky like="rhel centos fedora" \
        pretty="Rocky Linux 9.5 (Blue Onyx)"
}

# ---------- 识别 ----------

@test "t_rocky9_detect_distro" {
    _rocky
    run_fn peek_distro
    assert_eq 0 "$RC" "detect rc"
    assert_eq "rocky|9|" "$OUT" "DIST|MAJOR|CODENAME"
}

@test "t_rhel_family_ids_accepted" {
    local v
    for v in "almalinux 9.6" "rhel 8.10" "centos 9"; do
        set -- $v
        mk_os_release version_id="$2" id="$1" like="rhel centos fedora"
        run_fn peek_distro
        assert_eq 0 "$RC" "$1 $2 rc"
        assert_eq "$1|${2%%.*}|" "$OUT" "$1 $2"
    done
}

@test "t_rhel7_rejected" {
    mk_os_release version_id=7.9 id=centos like="rhel fedora"
    run_fn peek_distro
    assert_fails "EL7 is refused" test "$RC" -eq 0
    assert_contains "Only RHEL-family 8+ supported" "$ERR" "names the floor"
}

@test "t_rhel_unknown_id_rejected" {
    mk_os_release version_id=2023 id=amzn
    run_fn peek_distro
    assert_fails "Amazon Linux is refused today" test "$RC" -eq 0
    assert_contains "Rocky/AlmaLinux/RHEL/CentOS/Fedora only, detected: amzn 2023" "$ERR" "reports the detected id"
}

# ---------- dnf4 代际：排 Exclude 的旗标、升级子命令 ----------

@test "t_rocky_dnf4_excl_flags_and_update" {
    _stub_dnf
    run_fn dnf_major
    assert_eq 4 "$OUT" "dnf4 prints a bare version number"
    run_fn excl_flags
    assert_eq "--disableexcludes=kubernetes" "$OUT" "dnf4 flag"
    run_fn pkg_upgrade check-update
    assert_contains "dnf update check-update" "$(cat "$TMP_DIR/dnf.log")" "dnf4 keeps update"
}

# ---------- CNI 二进制：包落在 /usr/libexec/cni，要复制到 /opt/cni/bin ----------

@test "t_rocky_cni_binaries_copied_from_libexec" {
    _stub_dnf
    run_fn cni_binaries
    assert_eq 0 "$RC" "cni_binaries rc"
    assert_contains "cni binaries installed -> $CNI_BIN_DIR" "$OUT" "reports the target"
    assert_eq "bridge host-local loopback portmap" "$(ls "$CNI_BIN_DIR" | sort | paste -sd' ' -)" "plugins copied"
    assert_contains "install -y containernetworking-plugins" "$(cat "$TMP_DIR/dnf.log")" "package installed"
    run_fn cni_binaries
    assert_contains "cni binaries already in $CNI_BIN_DIR" "$OUT" "second run has nothing to do"
}

# ---------- 预检：firewalld 在跑、SELinux Enforcing 都要提示 ----------

@test "t_rocky_precheck_warns_firewalld_and_selinux" {
    stub_precheck_tools
    write_precheck_config
    printf 'registry.k8s.io/pause:3.10.2\n' > "$TMP_DIR/ctr-images"     # 本地已有 pause：让别的检查项闭嘴
    stub systemctl <<'EOF'
#!/usr/bin/env bash
case "$*" in *"firewalld"*) exit 0 ;; esac
exit 1
EOF
    stub getenforce <<'EOF'
#!/usr/bin/env bash
echo "Enforcing"
EOF
    # shellcheck disable=SC2034
    FAKE_ONLY=1
    # shellcheck disable=SC2034
    FAKE_CMDS="$PRECHECK_FAKE_CMDS"
    run_fn do_precheck
    assert_eq 0 "$RC" "warnings do not fail the precheck"
    assert_contains "[warn] firewalld is active - RHEL family needs --disable-firewall" "$OUT" "firewalld hint"
    assert_contains "[warn] SELinux is Enforcing - RHEL family needs --selinux-permissive" "$OUT" "selinux hint"
    assert_contains "PASSED WITH WARNINGS" "$OUT" "summary line names the outcome"
}

# ---------- docker-ce 仓库地址：RHEL 系走 centos 目录 ----------

@test "t_rocky_docker_repo_uses_centos_dir" {
    _rocky
    DIST=rocky MIRROR="" run_fn docker_ce_repo_url
    assert_eq "https://download.docker.com/linux/centos/docker-ce.repo" "$OUT" "official"
    DIST=rocky MIRROR=mirrors.aliyun.com run_fn docker_ce_repo_url
    assert_eq "https://mirrors.aliyun.com/docker-ce/linux/centos/docker-ce.repo" "$OUT" "mirror"
}

# ---------- 规格（待前置改造后打开） ----------

@test "t_rocky_repo_rewrite_keeps_local_overrides" {
    skip "待 do_mirror 的 repo 落点支持路径覆盖：rocky.repo / rocky-addons 改写，baseurl 之外的本地设置保留"
}

@test "t_rocky_selinux_permissive_flag_sets_config" {
    skip "待 --selinux-permissive 的落点支持路径覆盖：setenforce 0 + config 文件，重启后仍是 Permissive"
}
````

### C.9 `scripts/__tests__/fedora.bats`

Fedora：版本门槛、dnf5 旗标与 upgrade、docker-ce 的 fedora 目录。


````bash path=scripts/__tests__/fedora.bats
#!/usr/bin/env bats
# Fedora 套件（docs/脚本改进计划-POSIX日志与测试.md §4.7）：RHEL 系的前沿版本，重点是 dnf5 代际。
# 夹具 = Fedora Workstation 官方镜像的 /etc/os-release（没有 ID_LIKE，VERSION_ID 是整数）。
# kvm 的 Fedora 云镜像解析已有用例（kvm-setup.bats 的 t_fedora_cloud_image_follows_arch），这里不重复。
# 全部走桩，不碰系统、不联网。运行: bash scripts/__tests__/run.sh fedora

source "$BATS_TEST_DIRNAME/bats-helper.sh"
bats_load_script setup-rhel.sh
# command -v 只看桩目录
# shellcheck disable=SC2034
FAKE_STUBS_ONLY=1

need_root() { :; }

_stub_dnf() {
    stub dnf <<'EOF'
#!/usr/bin/env bash
echo "dnf $*" >> "$TMP_DIR/dnf.log"
case "$1" in
    --version) echo "${DNF_VERSION_OUT-dnf5 version 5.2.5.0}" ;;
esac
exit 0
EOF
}

_fedora() { # Fedora Linux 41 (Workstation Edition)
    mk_os_release name="Fedora Linux" version_id=41 id=fedora \
        pretty="Fedora Linux 41 (Workstation Edition)"
}

# ---------- 识别 ----------

@test "t_fedora41_detect_distro" {
    _fedora
    run_fn peek_distro
    assert_eq 0 "$RC" "detect rc"
    assert_eq "fedora|41|" "$OUT" "DIST|MAJOR|CODENAME"
}

@test "t_fedora39_is_the_floor" {
    mk_os_release version_id=39 id=fedora
    run_fn peek_distro
    assert_eq 0 "$RC" "39 rc"
    mk_os_release version_id=38 id=fedora
    run_fn peek_distro
    assert_fails "38 is refused" test "$RC" -eq 0
    assert_contains "Only Fedora 39+ supported (metalink layout)" "$ERR" "names the floor and why"
}

# ---------- dnf5 代际：旗标换了、升级子命令也换了 ----------

@test "t_fedora_dnf5_excl_flags_and_upgrade" {
    _stub_dnf
    run_fn dnf_major
    assert_eq 5 "$OUT" "dnf5 first line starts with the tool name"
    run_fn excl_flags
    assert_eq "--setopt=disable_excludes=kubernetes" "$OUT" "dnf5 flag"
    run_fn pkg_upgrade -y
    assert_contains "dnf upgrade -y" "$(cat "$TMP_DIR/dnf.log")" "dnf5 uses upgrade"
}

@test "t_fedora_dnf_version_unparseable_falls_back_to_dnf4" {
    _stub_dnf
    DNF_VERSION_OUT="something went wrong" run_fn dnf_major
    assert_eq 4 "$OUT" "unknown output means dnf4 behaviour"
    DNF_VERSION_OUT="" run_fn dnf_major
    assert_eq 4 "$OUT" "empty output means dnf4 behaviour"
}

# ---------- docker-ce 仓库地址：Fedora 有自己的目录 ----------

@test "t_fedora_docker_repo_uses_fedora_dir" {
    _fedora
    DIST=fedora MIRROR="" run_fn docker_ce_repo_url
    assert_eq "https://download.docker.com/linux/fedora/docker-ce.repo" "$OUT" "official"
    DIST=fedora MIRROR=mirrors.aliyun.com run_fn docker_ce_repo_url
    assert_eq "https://mirrors.aliyun.com/docker-ce/linux/fedora/docker-ce.repo" "$OUT" "mirror"
}

# ---------- 规格（待前置改造后打开） ----------

@test "t_fedora_cisco_openh264_disabled" {
    skip "待 do_mirror 的 repo 落点支持路径覆盖：Fedora 要禁用 cisco-openh264（rhel.sh do_mirror）"
}

@test "t_fedora_kvm_modular_libvirt_daemons" {
    skip "t_enable_libvirt_follows_distro_default 已覆盖判定；virtqemud 起停的命令拼装待补"
}
````

### C.10 `scripts/__tests__/openeuler.bats`

openEuler：kvm 靠能力探测今天就能用；setup-rhel 今天会 die（P0-1 的红测占位）。


````bash path=scripts/__tests__/openeuler.bats
#!/usr/bin/env bats
# openEuler 套件（docs/脚本改进计划-POSIX日志与测试.md §4.7 / §2.4）：国产系统的代表。
# 夹具 = openEuler 24.03 LTS 的 /etc/os-release：ID 带大写（openEuler）、ID_LIKE 是空格分隔的三个值。
# 三条线：kvm-setup.sh 靠「机器上有什么命令」判家族，今天就能用；setup-deb.sh / setup-rhel.sh 靠 ID 白名单，
# 今天都会 die——这是 docs/云主机接入说明.md P0-1 的红测。
# 全部走桩，不碰系统、不联网。运行: bash scripts/__tests__/run.sh openeuler

source "$BATS_TEST_DIRNAME/bats-helper.sh"

_openeuler() { # openEuler 24.03 LTS
    mk_os_release name=openEuler version_id=24.03 id=openEuler like="rhel fedora centos" \
        pretty="openEuler 24.03 LTS"
}

# ---------- kvm-setup.sh：能力探测，不查 ID ----------

@test "t_openeuler_kvm_family_and_label" {
    bats_load_script kvm-setup.sh
    _openeuler
    run_fn distro_label
    assert_eq "openEuler 24.03 LTS (openEuler)" "$OUT" "mixed-case ID kept as is"
    # shellcheck disable=SC2034
    FAKE_ONLY=1
    # shellcheck disable=SC2034
    FAKE_CMDS=dnf
    run_fn detect_family
    assert_eq 0 "$RC" "family rc"
    assert_eq "rhel" "$OUT" "dnf on the box -> rhel family, whatever the ID says"
    run_fn require_family install
    assert_eq 0 "$RC" "install guidance rc"
    assert_eq "rhel" "$OUT" "install passes through"
    # shellcheck disable=SC2034
    FAKE_ONLY=""
}

# ---------- setup-rhel.sh：今天会 die ----------

@test "t_openeuler_setup_rhel_rejected_today" {
    # 现状的锚点：detect_distro 只放行 5 个 ID。P0-1（§2.4 能力探测）落地时这条用例要删掉，
    # 换成下面那条 skip 的目标行为。
    bats_load_script setup-rhel.sh
    _openeuler
    run_fn peek_distro
    assert_fails "openEuler is refused by setup-rhel.sh" test "$RC" -eq 0
    assert_contains "Rocky/AlmaLinux/RHEL/CentOS/Fedora only, detected: openEuler 24.03" "$ERR" "names the distro it saw"
}

@test "t_openeuler_setup_rhel_accepted" {
    skip "P0-1 待处理（§2.4 第 2 步）：ID_LIKE 含 rhel 的衍生版按 RHEL 系处理，detect_distro 返回 rhel 家族"
}

# ---------- setup-deb.sh：ID_LIKE 不含 debian / ubuntu，拒绝是对的 ----------

@test "t_openeuler_setup_deb_rejected" {
    bats_load_script setup-deb.sh
    _openeuler
    run_fn peek_distro
    assert_fails "openEuler is refused by setup-deb.sh" test "$RC" -eq 0
    assert_contains "Ubuntu/Debian only, detected: openEuler 24.03" "$ERR" "names the distro it saw"
}

# ---------- 规格：§2.4 标准步骤剩下的几条 ----------

@test "t_openeuler_mirror_source_skipped_with_reason" {
    skip "§2.4 第 3 步：镜像站没有 openEuler 仓库时明确跳过换源并说明"
}

@test "t_openeuler_external_repo_mapping" {
    skip "§2.4 第 4 步：docker-ce / kubernetes 仓库按发行版给映射表，没有官方路径时指向离线方案"
}
````

## 附录 D：把附录里的文件抽回仓库

附录 A–C 的每个代码块首行都标了 `path=`。不想手工复制时，用下面这段（POSIX awk，mawk / gawk 都行）一次性写回：


````bash path=tools/extract-doc-files.sh
#!/usr/bin/env bash
# 从改进文档里把带 path= 标注的代码块抽回仓库（docs/脚本改进计划-POSIX日志与测试.md 的附录 A–C）。
# 用法: bash extract-doc-files.sh <文档> <仓库根目录>
#   path=<路径>            整文件写入（覆盖同名文件——先确认工作区干净）
#   path=<路径> append     追加到该文件末尾
# 注意：附录是文档定稿时的快照，实现已并入仓库并继续演进；重抽取会用旧内容**覆盖** HEAD。
# 只在对照 git diff 确认没有覆盖到新实现后，才把抽取结果留在工作区。
# 只用 POSIX awk（mawk / gawk / busybox 都能跑）。
set -Eeuo pipefail
doc=${1:?usage: extract-doc-files.sh <doc.md> <repo-root>}
root=${2:?usage: extract-doc-files.sh <doc.md> <repo-root>}
[ -f "$doc" ] || { echo "not found: $doc" >&2; exit 1; }
[ -d "$root" ] || { echo "not a directory: $root" >&2; exit 1; }

# 目标目录不存在时 awk 的 > 会直接失败；先把每个 path= 的父目录建出来
# （文档里没有任何 path= 块时 grep 无匹配，|| true 兜住 pipefail，让 END 报 extracted 0）
grep -oE '^````[a-z]+ path=[^ ]+' "$doc" | sed -E 's/^````[a-z]+ path=//' \
    | while IFS= read -r p; do mkdir -p "$(dirname "$root/$p")"; done || true

awk -v root="$root" '
    # 围栏开始：四个反引号 + 语言 + path=路径 [append]
    /^````[a-z]+ path=/ {
        tag = $0
        sub(/^````[a-z]+ path=/, "", tag)
        n = split(tag, f, /[ \t]+/)
        out = root "/" f[1]
        # awk 的 > 只在本次运行里第一次写到该文件时清空，之后都是追加；>> 永远追加
        if (!(n > 1 && f[2] == "append")) printf "" > out
        on = 1
        count++
        next
    }
    /^````$/ && on { on = 0; next }
    on { print >> out }
    END { printf "extracted %d blocks into %s\n", count, root }
' "$doc"
````

用法：`bash tools/extract-doc-files.sh "docs/脚本改进计划-POSIX日志与测试.md" .`——不带 `append` 标注的块按路径整文件写入（会覆盖同名文件，先确认工作区干净），带 `append` 的接在原文件末尾。**重复运行之前先把 `scripts/__tests__/bats-helper.sh` 还原**：整文件块是覆盖、幂等，追加块每跑一次就多一段。本文档自己也是用这个脚本反向抽取、再按 §3.12 / §4.11 重放验证的。
