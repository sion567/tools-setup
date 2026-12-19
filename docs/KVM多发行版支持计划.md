# KVM 宿主机多发行版支持计划

> 日期：2026-12-18 · 状态：**已按 §9 的推荐实施（2026-12-19，改动在工作区、未提交）** · v2（核对修订）
> v1 已随 `94f2506` 提交；v2 是对 v1 的逐条核对修订（见 §0），仍未动任何代码。
> **行号基线**：提交 `20605f2`（核对期间另有 11 个文件的并行改动提交，含 `kvm-setup.sh`、`builtin.rs`、`kvm.rs`，文中"工作区"即指该版本）。行号会随代码漂移——以函数名/代码片段为锚点，行号仅供定位。

---

## 0. 核对结果：v1 哪里写错了

核对方式：代码点逐个对当前工作区重取；行为类结论能实测的实测；镜像源直接访问目录；发行版行为查一手资料。

| # | v1 的说法 | 核实结论 | 处理 |
|---|-----------|----------|------|
| 1 | `$APP_DIR` 未定义，"set -u 下中断" | **两处都不对**。实测（`set -Eeuo pipefail` + ERR trap）：只向 stderr 报 `unbound variable`，脚本不中断，`from` 为空后继续执行。且工作区已在 `kvm-setup.sh:56` 定义 | 从计划移除 |
| 2 | cloud-init `groups: [adm, sudo]` 是存量 bug | **不是 bug**。cloud-init 源码 `distros/__init__.py` 的 `add_user`：`create_groups` 默认开启，缺失的组会自动 `create_group`，失败也只告警 | 降级为可选清理 |
| 3 | 银河麒麟 `ID=Kylin`（大写） | **写反了**。4 个独立来源一致为 `ID="kylin"`；`ID_LIKE` 没找到任何样本 | 更正；也说明不能靠 ID 表判家族 |
| 4 | Anolis 云镜像在 TUNA ✅ | **不存在**。TUNA 无 `anolis/` 目录（404）；阿里云有 Anolis 仓库和 isos，未见云镜像目录 | 改为"未发现" |
| 5 | openEuler 云镜像 ✅ | **有但不直接可用**。TUNA 有 x86_64 / aarch64 / loongarch64 / riscv64 四种，全是 `.qcow2.xz`；现有 create 流程直接 `cp` 会得到一个压缩文件 | 改为"需解压，cloud-init 未验证" |
| 6 | AlmaLinux 云镜像"官方/手填" | **低估了**。阿里云有 8 / 9 的 GenericCloud，x86_64 与 aarch64 都有 | 升级为可内置分支 |
| 7 | `libvirtd.service` 单元存在就启用单体 | **规则错**。Fedora 仍附带单体单元、只是默认不启用，按这条规则会在 Fedora 上把两套都拉起来 | 改为"跟随发行版默认" |
| 8 | 探测 `systemctl is-active virtqemud` | **不准**。模块化下 virtqemud 由 socket 按需拉起，平时 inactive，该查 `virtqemud.socket`；解析也要"任一 active"而不是"最后一行" | 更正 |
| 9 | 扩展解析以捕获 VM 登录用户名 | **已实现**。工作区并行改动已有 `parse_vm_login_user` 与 `VmCreatedCred` | 从计划移除 |
| 10 | 全部行号 | 基于会话开始时的快照，工作区已变 | 全部重新对齐 |
| 11 | Tier C"完全做不了" | 混了两类：Alpine / Arch 是"不做"，不是"做不了"；真正做不了的只有非 Linux 宿主机 | 重新标注 |

v1 中**经核实成立**的：四处 Ubuntu-only 硬编码点（§1）；`_bridge_nmcli` 在 DHCP 连接下直接 die；Fedora 默认启用模块化 libvirt、`systemctl is-active libvirtd` 为 inactive 导致 GUI 误判；Debian 13 的 `virtinst` 包名未变；Ubuntu / Debian / CentOS Stream / Fedora / AlmaLinux 的 arm64 云镜像都在国内源上（§3 中标 ✅ 的均为本次直接访问镜像站核实）。

v1 **漏掉的风险**见 §6。

---

## 实施记录（2026-12-19）

按 §9 的全部推荐落地，改动在工作区、未提交。

| 范围 | 改动 | 验证 |
|------|------|------|
| `scripts/kvm-setup.sh` → v1.16 | Phase 2 全部 10 项；`main` 加执行守卫，脚本可被测试加载 | `bash -n` 通过；`scripts/__tests__/kvm-setup.bash` 87 条断言全过 |
| 脚本测试底座 | 新增 `scripts/__tests__/`（`lib.sh` 断言库 + `run.sh` 入口）：假的 `command -v` 表 + PATH 桩命令，不碰系统不联网 | — |
| GUI 步骤模型 | 删 `ubuntu_only`（`schema.rs` / `custom.rs` / `builtin.rs` 共 21 处）；KVM 步骤 `families` 为空 = 任何 Linux 都适用 | `cargo test` 76 通过（原 73 + 新增 3） |
| GUI 探测 | qemu 按宿主机架构探测（`qemu-system-$(uname -m)`）；libvirt 判活取 `libvirtd` / `virtqemud.socket` 任一 active，解析端同步 | 新增 `parse_probe_libvirt_any_daemon_active` |
| KVM 页 | `is_kvm_host` 去掉发行版门；"未列入"改为只点名 KVM 相关机器（§9-8）；`kvm-list` 恢复需要 root（§6 R1） | 新增 `not_ready_lists_only_kvm_related_machines`，宿主机判定改为家族化断言 |
| 家族识别 | GUI `parse_os_release` 补 openEuler / 麒麟 / UOS / openSUSE 的用例 | 新增 `test_parse_os_release_derivatives` |
| 文档 | README 补 v1.16 说明、脚本测试一节、云镜像表加 AlmaLinux / Rocky | — |

实施中的两个发现：

- **Rocky 也有官方云镜像**（`download.rockylinux.org/pub/rocky/N/images/<架构>/`，9 / 10 两种架构均实测 200），一并内置为"仅官方源"分支。
- **测试底座第一轮就抓到一个回归**：重写 `cloud_img_pair` 时把 `${v#-}` 误打成 `${1#-}`，Ubuntu 默认镜像会永远解析不到代号表、生成 404 的 URL。已修正并有用例覆盖。

自定义脚本 TOML 里的 `ubuntu_only` 键随字段一起移除，旧文件里的该键会被忽略（步骤变为所有发行版可见）。

仍未在真机验证（§5-5、§6 R2 / R3）：模块化与单体 libvirt 的识别、RHEL 系非 root 访问 libvirt socket、旧 osinfo-db 下 `virt-install` 的行为、aarch64 上的 `create --cloud`、nmcli 桥接的 DHCP 分支。脚本侧对这些都做了防御（任一 active 判活、未知 os-variant 回落 generic），但需要 RHEL 系与 ARM 真机确认。

### 后续批次（同日，v1.17）

- **机器可读输出契约**：新增只读子命令 `inventory`（`---VMINV---/---STORAGE---/---BRIDGES---/---END---`
  四段标记，磁盘占用问 libvirt `domblklist`）；`oslist` 末尾追加 `---OSIDS---` 短 ID 块。
  GUI 清单刷新改为上传脚本执行该子命令（`ui/kvm.rs` 不再维护内联 shell），输出缺收尾
  标记即判截断、不再误报"VM 凭空消失"
- **改网络的确认或回滚**：bridge/unbridge 接入与 setup-ip.sh 相同的兜底原语
  （systemd-run 定时器 + 独立子进程跑变更本体 + `net-confirm`/`net-rollback` 子命令），
  取代只对 netplan 有效、且会话一断就自己回滚的 `netplan try`；nmcli 桥接的备份挪到变更之前
  （原先是改完才拷，备份到的是新配置，想回滚时用不上）。GUI 侧状态机见 `netguard.rs`
- 测试底座扩到四个套件：kvm-setup（178 条）、setup-ip（94 条）、net-guard（同步用例，
  保证两份兜底原语逐字一致）、setup-time（41 条，新脚本 chrony 时间同步）

---

## 1. 背景与问题

当前内置 KVM 宿主机路径是 Ubuntu-only，硬编码点共四处：

| # | 位置（工作区行号） | 现状 |
|---|------|------|
| 1 | `scripts/kvm-setup.sh` `do_install()`（:658，硬卡在 :670） | `ID` 不是 ubuntu 就 `die "Ubuntu hosts only"`；包名与 `apt-get` 全套 apt 假设；`do_uninstall()` 同样写死 `apt-get purge`（:1079） |
| 2 | `setup-gui/src/steps/schema.rs:200` | `applies_to` 里 `ubuntu_only && d.id != "ubuntu"` → 非 Ubuntu 机器**隐藏**全部 kvm-\* 步骤（向导、批量页同理，等于不执行） |
| 3 | `setup-gui/src/ui/kvm.rs:457, :476, :495` | 宿主机判定 `is_kvm_host` 要求 `d.id == "ubuntu"`（精确匹配，ID_LIKE 不参与）；候选探测、未列入清单同样按 ubuntu 过滤 |
| 4 | `setup-gui/src/steps/builtin.rs:51, :53` | 探测命令只认 `qemu-system-x86_64` 二进制 + `systemctl is-active libvirtd` 单一单元（ARM 宿主机、Fedora 模块化 daemon 都会被误判） |

目标：让 apt 系 / dnf 系主流发行版（含国产衍生版、含 aarch64）都能当 KVM 宿主机，脚本与 GUI 行为一致。

**一个有利条件**：GUI 的 `parse_os_release`（`scripts.rs:241-258`）已有 `ID_LIKE` 兜底——ID_LIKE 含 rhel / fedora / centos 的发行版现在就会被归入 `Family::Rhel`，含 debian / ubuntu 的归入 `Family::Deb`。家族识别的底子已经在了，缺的是"识别之后怎么办"。注意麒麟的 ID_LIKE 没有可靠样本，所以本计划不让正确性依赖它（见 Phase 2 第 1 条）。

---

## 2. 决策记录

### 2.1 为什么 kvm-setup 不拆分成多个脚本

对比对象是 setup-deb.sh / setup-rhel.sh 的"一家族一文件"模式。结论：**kvm-setup 保持单脚本、内部按能力分派**。

| 对比维度 | setup-deb / setup-rhel | kvm-setup |
|---------|----------------------|-----------|
| 内容性质 | 核心工作就是包管理器本身（apt deb822 换源 vs dnf repo、Docker/K8s 源），**家族是骨架** | **约 80% 是发行版无关的 virsh/libvirt 操作**（list/start/stop/console/snapshot/clone/destroy/natrange/img-url/oslist…）；家族相关的只有 install/uninstall（约 40 行）和 bridge 后端选择 |
| 拆分后果 | — | 1300+ 行管理逻辑双份维护，每加功能改两处；抽公共文件则 GUI「一步一脚本」上传机制（`include_str!` 内嵌 → SFTP 上传 → `{script}` 占位替换）变成多脚本编排 |
| 仓库先例 | — | `setup-ip.sh` 单文件内部分派 netplan/nmcli/ifupdown/systemd-networkd 四后端；`kvm-setup.sh` 的 `do_osdb_update` 已在内部按 `command -v dnf/yum/apt-get` 分派 |
| 未来加家族 | 新文件 + GUI 内嵌枚举 + 上传链路全套 | 分派处加一个分支（zypper 约 5 行） |

### 2.2 deb + rhel 两家族够不够

- **对 KVM 宿主机：够**。§3 Tier A 的全部成员都用 apt 或 dnf/yum。
- **openSUSE（zypper）不在本轮**：装 KVM 本身不难，卡在桥接——Leap 15 默认网络后端是 wicked，本工具的桥接路径（netplan/nmcli）覆盖不了（Leap 16 起改用 NetworkManager 的说法未实证）。本轮对 suse 明确报错并给指引。
- **guest 维度是另一回事**：`create --cloud` 支持哪些 guest 镜像与宿主机家族无关，按镜像表逐个加。

---

## 3. 成熟度矩阵

> 宿主机成熟度拆成三件事看：**装 KVM / 管理 VM / 桥接**。"支持某系统"不是二元的——Debian 装和管理都成熟，但默认网络后端下桥接做不了。
> guest 云镜像列中 ✅ = 2026-12-18 直接访问镜像站核实；镜像站路径会变，实施时需复查。

### Tier A —— 本轮实施（装 KVM + 管理 VM 成熟；桥接见备注）

| 系统 | os-release 标识 | 包管理 | x64 | ARM(aarch64) | 桥接条件 | guest 云镜像（国内源） |
|------|----------------|--------|-----|--------------|----------|----------------------|
| Ubuntu 20.04–25.10 | `ID=ubuntu` | apt | ✅ 现状 | ✅ | netplan ✅ | TUNA ✅ amd64/arm64 |
| Debian 11–14 | `ID=debian` | apt | ✅ 包名同 Ubuntu | ✅ | **默认 ifupdown 不可桥接**，需装 NM | 南大 ✅ 12/13 的 amd64/arm64 |
| Fedora 40+ | `ID=fedora` | dnf | ✅ libvirt 走模块化 | ✅ | NM（DHCP 兜底需修） | 中科大 ✅ x86_64/aarch64 |
| Rocky 8/9 | `ID=rocky` | dnf | ✅ | ✅ | NM | 国内源未找到（阿里云 `rocky/9` 为 404），官方/手填 |
| AlmaLinux 8/9/10 | `ID=almalinux` | dnf | ✅ | ✅ | NM | 阿里云 ✅ 8/9 的 x86_64/aarch64（10 未查） |
| RHEL 8/9 | `ID=rhel` | dnf | ✅ 需订阅源 | ✅ | NM | 无公开云镜像 |
| CentOS Stream 9/10 | `ID=centos` | dnf | ✅ | ✅ | NM | 南大 ✅ 9 的 x86_64/aarch64 |
| openEuler 22.03/24.03 | 样本为 `ID="openEuler"`（带大写 E，未实证） | dnf | ✅ | ✅ | NM（未实测） | TUNA 有，但是 `.qcow2.xz`，cloud-init 未验证 |
| Anolis OS 8/23 | `ID=anolis` | dnf | ✅ | ✅ | NM（未实测） | 未发现云镜像（阿里云仅 isos） |
| 银河麒麟 V10 服务器版 | `ID="kylin"` | yum/dnf | ✅ | ✅ 飞腾/鲲鹏 | NM（未实测） | 无公开国内镜像（TUNA、阿里云均无 kylin 目录） |

### Tier B —— 机制上自动受益，不专门做

| 系统 / 场景 | 说明 |
|------|------|
| openSUSE Leap 15 / SLES | Leap 16 起与 Fedora 一样走模块化 libvirt；需要时在分派处加 zypper 分支 |
| 统信 UOS（服务器版、桌面版） | 两版的 ID_LIKE 与包管理器归属**均未证实**（v1 的"服务器版 dnf、桌面版 apt"来自不可靠的搜索摘要）。按能力检测后不需要事先知道答案 |
| deepin / openKylin / Alibaba Cloud Linux / TencentOS / openCloudOS | 落在 deb 或 rhel 血统内，按能力检测自动覆盖；未逐一实测 |
| ARM64 宿主机上的 `create --cloud` | 镜像齐备（见上表），但 aarch64 guest 需 UEFI 启动、`virt-install` 是否会自动处理未验证 |
| 龙芯 loongarch64 | openEuler 有 loongarch64 镜像（✅ 已核实）；KVM 在 LoongArch 上的支持细节未证实，本轮不承诺 |

### Tier C —— 不在本工具范围内

| 类别 | 系统 | 原因 |
|------|------|------|
| **真的做不了** | FreeBSD / OpenBSD、Windows、macOS 宿主机 | 不是 KVM（bhyve / Hyper-V / 商用虚拟化），另一条技术路径 |
| **能做但不纳入** | Alpine（musl + openrc，无 systemd/bash）、Arch / Manjaro（pacman + rolling）、Gentoo / NixOS | 运行假设不同，要另写一套，内网运维场景收益低 |
| **已 EOL** | 中标麒麟 NeoKylin（CentOS 6 血统） | 无维护价值 |

**国产 CPU 对应关系**：海光 / 兆芯 / Intel / AMD = x86_64；鲲鹏 / 飞腾 = aarch64；龙芯 = loongarch64；申威 = sw_64（未调研）。前两类被本计划完整覆盖。

---

## 4. 实施计划

### Phase 2：kvm-setup.sh 多发行版化（v1.15 → v1.16）

1. **`detect_family()`（新增）——按能力判定，不按 ID 表**。先看 `command -v apt-get` / `dnf` / `yum` / `zypper` 哪个存在；os-release 只用于日志显示和兜底（ID 小写化，`ID_LIKE` 同时按空格和逗号切分）。ID 表每漏一个衍生版就要发版，能力检测天然覆盖；`do_osdb_update` 已经是这种写法，等于推广既有模式。仅 `do_install` / `do_uninstall` 调用，其余子命令只依赖 virsh。无已知包管理器 → die 并打印检测到的 ID 与手动安装指引。
2. **`do_install`（:658）**：删 Ubuntu 硬卡（:670）。包名按家族 + 架构选——deb x86_64：`qemu-system-x86 libvirt-daemon-system libvirt-clients virtinst qemu-utils`；deb aarch64：把 `qemu-system-x86` 换成 `qemu-system-arm`（内含 aarch64 二进制）并加 `qemu-efi-aarch64`；rhel：`qemu-kvm libvirt virt-install`。`--gui` 两家都是 `virt-manager`。
3. **服务启用（:682）——跟随发行版默认**。装完看包管理器把谁设成了 enabled：`libvirtd` enabled → 单体，保持现状；`virtqemud.socket` enabled → 模块化，无需额外动作（socket 按需拉起）；都没启用 → 兜底 `enable --now libvirtd`。
4. **`do_uninstall`（:1048，purge 在 :1079）**：按家族 remove（apt purge + autoremove / dnf remove）；提示文案包名同步。
5. **`do_check`（:383）**：删 "written for Ubuntu"（:412），改为打印家族 + 架构；aarch64 的 cpuinfo 没有 vmx/svm 标志（:386），改查 `/dev/kvm`。
6. **`do_oslist` 的 apt 提示（:502, :513, :519）**：改包管理器中性表述。
7. **`_bridge_nmcli` DHCP 兜底（:742，die 在 :751）**：`ipv4.addresses` 为空且 method=auto 时，网桥走 `ipv4.method auto` 并警告宿主机 IP 将由 DHCP 重新分配。Fedora / Rocky 默认就是 DHCP 连接，现状是装完即试必死。无 netplan 也无 NM 时的 die（:735）改为指路（装 NM，或先用 setup-ip.sh）。
8. **云镜像按架构切换**：`cloud_img_pair` 按 `uname -m` 切 amd64/arm64 后缀，CentOS 的路径段 `x86_64/` 同步切 `aarch64/`；`resolve_fedora_cloud`（:86）目录段切 `Cloud/aarch64/images`、后缀 `.aarch64.qcow2`。**注意**这个函数刚在 `20605f2` 里被重写过（现在返回"国内 官方"一对 URL），在它基础上改。新增 AlmaLinux 分支（阿里云，8/9）。openEuler 因是 .xz 且 cloud-init 未验证，放到之后单独做。
9. **未知 os-variant 的处理**：见 §6 R3，先在 RHEL 系真机确认 `virt-install` 的实际行为再定方案。
10. 头注释与 `usage` 同步多发行版定位。

### Phase 3：setup-gui 同步改造

1. **`steps/schema.rs`**：删 `ubuntu_only` 字段（:163）及 `applies_to` 判定（:200-203）。kvm-\* 步骤的 `families` 保持空 = 全部放行，发行版适配下沉到脚本侧。旧自定义 TOML 兼容（serde 忽略未知字段需确认）；同步 `custom.rs`（:10, :60, :79, :207）与 schema 测试（:304）。
2. **`steps/builtin.rs` 探测 `DETECT_CMD`（:51-53）**：`HAS_QEMU` 同时探测 `qemu-system-x86_64` 与 `qemu-system-aarch64`；libvirt 判活改为 `libvirtd` 与 `virtqemud.socket` **任一** active。`parse_probe` 的 KVM 段（:405 起）现在是"后一行覆盖前一行"，必须同步改成"任一 active 即 active"。
3. **`steps/builtin.rs` KVM 段**：`kvm_base` 删 `ubuntu_only: true`（:1158）；段注释（:1148-1150）去掉"先换国内源再 apt 装 KVM"的假设；kvm-install 描述（:1190 起）里的 `virtinst` 是 Debian 包名。
4. **`ui/kvm.rs`**：`is_kvm_host`（:456）去掉 ubuntu 门 → "已探测 + qemu 已装 + libvirt 活着"；候选探测过滤（:476）放开；**"未列入"清单（:495）不能简单放开**，否则每台没装 KVM 的机器都会出现（§6 R4）；文案（:535, :579）去 Ubuntu；测试 `machine_for_host_filter`（:1470）改家族化断言。
5. **`ui/mod.rs:376`**：状态栏 hover 文案改中性。
6. **测试**：`scripts.rs` 的 `test_parse_os_release`（:299）补 openEuler（混合大小写 ID）、麒麟 fixture。

### Phase 1 / Phase 4：文档

- `docs/todo.md`：§3 矩阵的完整展开 + 实施清单 + "不做"清单。若本计划直接拍板，可与实施合并为同一批改动。
- `docs/README.md:58`"KVM 管理页按已探测为 Ubuntu 列出宿主机"改家族化表述；v1.13 云镜像对照表补 arm64 列。
- `docs/ROADMAP.md` 不动。

---

## 5. 验证方案

1. `bash -n scripts/kvm-setup.sh`；有 shellcheck 则过一遍。
2. `cargo test`（`setup-gui/`）全绿。
3. 家族分派用伪造环境 dry 验证（不实际安装）：构造只含 `dnf` 的 PATH 与 `ID=fedora` 的 os-release，观察 install 的包名与服务选择；再构造只含 `apt-get` 的 PATH 配 `ID=Kylin`（故意大写），确认仍判为 deb。
4. WSL Debian 13 测试机：探测后 KVM 步骤可见；未装 KVM 时按新口径出现在"未列入"并带原因。
5. **RHEL 系真机必测**（本轮无法在本地验证的三项）：
   - 模块化 / 单体 libvirt 的识别（Fedora 一台、Rocky 或 Alma 一台）
   - §6 R2：非 root 用户经 SSH 能否访问 libvirt socket
   - §6 R3：旧 osinfo-db 下 `virt-install --os-variant ubuntu24.04` 的实际行为
6. ARM64：有真机则测 install + `create --cloud`（重点看 UEFI 是否被自动处理）；没有则本项明确标注"未验证"，不写成已支持。

---

## 6. v1 漏掉的风险

| # | 风险 | 依据 | 处理 |
|---|------|------|------|
| R1 | **`kvm-list` 步骤在非 root 登录用户下必然失败**（存量问题，与发行版无关） | GUI 配置 `needs_root = false`（`builtin.rs:1252-1254`），但脚本 `do_list`（`kvm-setup.sh:1255`）调用 `need_root` | 实施时确认并二选一：脚本去掉 `need_root`，或 GUI 改为需要 root |
| R2 | KVM 页清单探测不带 sudo，依赖非 root 访问 libvirt socket | deb 系靠 `libvirt` 组对 socket 的权限；RHEL 系可能走 polkit，SSH 远程会话会被拒 | 真机验证；必要时清单命令加 sudo |
| R3 | RHEL 稳定版仓库的 osinfo-db 偏旧，默认 `ubuntu24.04` 可能不被识别 | 脚本自己的注释写明"Ubuntu/RHEL 稳定版仓库常年停在旧版本"；`virt-install` 对未知 os-variant 的处理随版本不同（新版报错、旧版警告后用 generic）——**未在真机验证** | 真机确认；若报错，把 `osdb-update` 在非 Ubuntu 宿主机上列为装机必经步骤，或 create 回落 `generic` |
| R4 | "未列入"清单刷屏 | 去掉 Ubuntu 过滤后，所有没装 KVM 的机器都符合"非达标" | 换判定口径：只列"装了 qemu 但 libvirtd 没起来"的机器，或限制条数 |
| R5 | 并行改动撞车 | 核对期间 `resolve_fedora_cloud`、`do_create` 的镜像缓存逻辑、`builtin.rs` 的凭据捕获被同时修改并提交（`20605f2`），v1 因此有两项已过时（§0-1、§0-9） | 动 `kvm-setup.sh` 与 `builtin.rs` 前先确认没有新的并行改动在进行 |

---

## 7. 这份计划与"通用运维软件"目标的关系

如果目标是**一个支持不同 CPU、不同 Linux 的通用运维软件**，需要先说清楚"通用"的边界，再看现状离它多远。

### "通用"能承诺的边界

Linux + systemd + bash + SSH 可达，apt 或 dnf 家族（含其衍生版），x86_64 与 aarch64（预留 loongarch64）。边界之外的（Alpine、NixOS、Arch、BSD、Windows/macOS）不是"适配一下"，而是另一套运行假设——应当明确说"不支持"，而不是留一个会出错入口。

### 现状按两个维度盘点

| 维度 | 现状 | 结论 |
|------|------|------|
| **CPU** | GUI 已探测并保存 `arch`（`DistroInfo.arch`），除 `qemu-system-x86_64` 探测外没有任何架构相关逻辑，只用于显示；`setup-rhel.sh` 用 `$basearch`；`setup-deb.sh` 的内核包名已含 arm64 | GUI 基本已是架构中立。缺口集中在 `kvm-setup.sh`（镜像文件名、vmx/svm 检测、包名），**本计划即覆盖** |
| **发行版** | 家族模型是写死的两值，出现在四处：`Family::{Deb, Rhel}` 枚举（`model.rs`）、`ScriptSource::EmbeddedPerFamily { deb, rhel }`（`schema.rs:125`）、17 个步骤的 `families: both`、自定义 TOML 只认 `"deb"` / `"rhel"`（`custom.rs:179-180`）。家族未知的机器看不到任何家族绑定步骤；家族未知时 `file_name()` 默认回落到 deb 脚本 | **这才是"不同 Linux"的结构性限制**。KVM 计划只是第一个松绑的模块 |

另外，"这是什么系统"现在有四处各自判定：GUI 的 `parse_os_release`、`setup-deb.sh` 的 `detect_distro()`、`setup-ip.sh` 的网络后端探测、`kvm-setup.sh` 里 `do_osdb_update` 的 `command -v`。它们目前结论一致只是因为只支持两个家族。

### 本计划的定位

KVM 是最适合先做的切片：它 80% 与发行版无关，只需把 install/uninstall 改成能力检测，就能验证"**脚本按能力分派、GUI 不按家族拦截**"这套模式。**计划方向没问题，但它单独完成，软件还不能称为通用。**

### 后续切片（不在本计划内，需单独规划）

1. **统一能力探测**：把包管理器、网络后端、init、CPU 虚拟化标志一次探测并存入 `ProbeReport`，GUI 与脚本共用同一份判定，取代上面四处各判各的。
2. **`applies_to` 降级策略**：家族未知时仍展示家族无关步骤（静态 IP、代理、KVM、k8s 运维、备份），只隐藏确实依赖 apt/dnf 的（换源、装 Docker）。
3. **架构映射集中一处**：deb 的 amd64/arm64 与 rpm 的 x86_64/aarch64 换算，目前散落在镜像 URL 里。
4. **`EmbeddedPerFamily` 泛化**：只有当真要支持第三家族时再做，不预先抽象。

---

## 8. 明确不做

- kvm-setup 拆分多文件（§2.1）
- zypper / openSUSE 分支（报错 + 指引；需要时约 5 行）
- 桥接的 ifupdown / wicked 后端（报错 + 指路）
- openEuler 云镜像的解压与 cloud-init 验证（单独做）
- Arch、Alpine、FreeBSD 支持
- GUI 增加 `Family::Suse` 枚举
- VM HA / 在线迁移 / 存储池（ROADMAP 既定不做）

---

## 9. 待拍板的决策点

| # | 决策点 | 推荐 | 备注 |
|---|--------|------|------|
| 1 | 单脚本 vs 拆分多脚本 | **单脚本内部分派** | §2.1 |
| 2 | 家族判定依据 | **按包管理器能力检测**，os-release 只做显示 | ID 表不可靠的证据见 §0-3、Tier B 的 UOS |
| 3 | 家族范围 | **deb + rhel 两家** | openSUSE 报错 + 指引 |
| 4 | libvirt 判活口径 | **libvirtd 或 virtqemud.socket 任一 active**；启用时跟随发行版默认 | §0-7、§0-8 |
| 5 | ARM64 适配是否本轮做 | **做探测、check、云镜像三处** | `create --cloud` 在 ARM 上标注"未验证"直到有真机 |
| 6 | Phase 1 的 todo.md 是否单独走 | **合并**：拍板后随实施一起落 | 少一轮往返 |
| 7 | kvm-create 默认 os-variant 是否按宿主机家族切换 | **不动**（保持 `ubuntu24.04`） | os-variant 只影响虚拟硬件调优；但 R3 需要先在 RHEL 真机确认 |
| 8 | "未列入"清单的新口径 | **只列"装了 qemu 但 libvirtd 没起来"的机器** | §6 R4 |
| 9 | 通用化路线 | **KVM 先行，再按 §7 的后续切片做 GUI 能力模型** | 一次性重构面太大；且 `20605f2` 刚改过同一批文件，避免同时大面积改动 |
