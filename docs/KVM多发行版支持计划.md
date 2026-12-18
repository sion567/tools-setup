# KVM 宿主机多发行版支持计划

> 日期：2026-12-18 · 状态：**待拍板**（本文档只做分析与计划，未动任何代码）
> 前置调研：脚本/GUI 全量排查 + 国产系/ARM 实况检索，关键结论均有出处。

---

## 1. 背景与问题

当前这套工具的内置 KVM 宿主机路径是 Ubuntu-only，硬编码点共四处：

| # | 位置 | 现状 |
|---|------|------|
| 1 | `scripts/kvm-setup.sh:605-606` | `do_install` 硬卡：`[ "${ID:-}" = "ubuntu" ] || die "Ubuntu hosts only"`；包名/`apt-get` 全套 apt 假设 |
| 2 | `setup-gui/src/steps/schema.rs:200` | `applies_to` 里 `ubuntu_only && d.id != "ubuntu"` → 非 Ubuntu 机器**隐藏**全部 18 个 kvm-* 步骤（向导/批量页同理，等于也不执行） |
| 3 | `setup-gui/src/ui/kvm.rs:446,465,484` | 宿主机判定 `is_kvm_host` 要求 `d.id == "ubuntu"`（精确匹配，ID_LIKE 不参与）；候选探测、未列入清单同样按 ubuntu 过滤 |
| 4 | `setup-gui/src/steps/builtin.rs:38,40` | 探测命令只认 `qemu-system-x86_64` 二进制 + `systemctl is-active libvirtd` 单一服务（ARM 宿主机、Fedora 模块化 daemon 会被误判） |

目标：让 apt 系 / dnf 系主流发行版（含国产系、含 aarch64）都能当 KVM 宿主机，脚本与 GUI 行为一致。

**一个关键事实**：GUI 的 `parse_os_release`（scripts.rs:241-258）已有 `ID_LIKE` 兜底，openEuler / Anolis / 银河麒麟 V10 / Alibaba Cloud Linux（`ID_LIKE="rhel fedora centos"`）现在就会被归入 `Family::Rhel`；UOS 桌面版（`ID_LIKE="debian"`）归入 `Family::Deb`。**家族识别的底子已经在了**，缺的只是"家族识别之后怎么办"。

---

## 2. 决策记录

### 2.1 为什么 kvm-setup 不拆分成多个脚本

对比对象是 setup-deb.sh / setup-rhel.sh 的"一家族一文件"模式。结论：**kvm-setup 保持单脚本、内部按家族分派**。

| 对比维度 | setup-deb / setup-rhel | kvm-setup |
|---------|----------------------|-----------|
| 内容性质 | 核心工作就是包管理器本身（apt deb822 换源 vs dnf repo、Docker/K8s 源），**家族是骨架** | **约 80%（1300+ 行）是发行版无关的 virsh/libvirt 操作**（list/start/stop/console/snapshot/clone/destroy/natrange/img-url/oslist…）；家族相关的只有 install/uninstall（~40 行）和 bridge 后端选择 |
| 拆分后果 | — | 1300 行管理逻辑双份维护，每加功能改两处，漂移风险高；抽公共文件则 GUI「一步一脚本」上传机制（`include_str!` 内嵌 → SFTP 上传 → `{script}` 占位替换）从单脚本变多脚本编排，纯增复杂度 |
| 仓库先例 | — | `setup-ip.sh` 单文件内部分派 netplan/nmcli/ifupdown/systemd-networkd 四后端；`kvm-setup.sh osdb-update` 已在内部做 dnf/yum/apt-get 三分派——**单脚本内部分派是本仓库既有模式** |
| 未来加家族 | 新文件 + GUI 内嵌枚举 + 上传链路全套 | `detect_family` 分派表加一个分支（zypper ≈5 行）即可 |

### 2.2 deb + rhel 两家族够不够：够

- **宿主机维度**：Tier A 全部成员都落在 deb 或 rhel 血统（Ubuntu/Debian/Mint；Rocky/Alma/RHEL/CentOS Stream/Fedora；openEuler/Anolis/银河麒麟 V10 服务器版/Alibaba Cloud Linux/TencentOS/openCloudOS 的 `ID_LIKE` 均含 rhel fedora centos）。
- **唯一的第三家族 openSUSE（zypper）是 Tier B**：默认网络后端是 wicked，本工具的桥接路径（netplan/nmcli）本来就覆盖不了，装机单独支持意义有限。本轮对 suse 明确报错 + 指引即可，不占结构性成本。
- **guest 维度是另一回事**：`create --cloud` 支持哪些 guest 镜像与宿主机家族正交，脚本里已有的 ubuntu/centos-stream/debian/fedora 四行镜像表照常保留，本轮补 arm64 变体。

---

## 3. 成熟度矩阵

> 图例：宿主机成熟度指 install/管理（生命周期/快照/克隆等 virsh 操作）+ 桥接 + NAT 的完整度。
> ARM 列指该发行版的 aarch64 变体是否同样可用。

### Tier A —— 成熟可做（本轮实施范围）

| 系统 | os-release 标识 | 包管理 | x64 | ARM(aarch64) | 桥接条件 | guest 云镜像（国内源） |
|------|----------------|--------|-----|--------------|----------|----------------------|
| Ubuntu 20.04–25.10 | `ID=ubuntu` | apt | ✅ 现状 | ✅（包名/镜像按架构切换） | netplan ✅ | TUNA ubuntu-cloud-images ✅ |
| Debian 11–14 | `ID=debian` | apt | ✅（包名同 Ubuntu） | ✅ | 需 NM 或 netplan；传统 ifupdown 不可桥接（见限制列） | 南大 debian-cdimage ✅ |
| Fedora 40+ | `ID=fedora` | dnf | ✅ | ✅ | NM ✅（DHCP 兜底需修，见 P2-7） | 中科大动态解析 ✅ |
| Rocky 8/9 | `ID=rocky` | dnf | ✅ | ✅ | NM ✅ | 官方/手填 URL |
| AlmaLinux 8/9/10 | `ID=almalinux` | dnf | ✅ | ✅ | NM ✅ | 官方/手填 URL |
| RHEL 8/9 | `ID=rhel` | dnf | ✅（需订阅源） | ✅ | NM ✅ | 无公开云镜像（ISO） |
| CentOS Stream 9/10 | `ID=centos` | dnf | ✅ | ✅ | NM ✅ | 南大 centos-cloud ✅ |
| openEuler 22.03/24.03 | `ID=openeuler` `ID_LIKE=rhel…` | dnf | ✅ | ✅ | NM ✅（需实测） | TUNA `virtual_machine_img/` ✅ |
| Anolis OS 8/23 | `ID=anolis` `ID_LIKE=rhel…` | dnf | ✅ | ✅ | NM ✅（需实测） | TUNA `anolis/*/images/` ✅ |
| 银河麒麟 V10 服务器版 | `ID=Kylin`（大写！）`ID_LIKE=rhel,fedora,centos` | yum/dnf | ✅ | ✅ 飞腾/鲲鹏 | NM ✅（需实测） | 无公开云镜像（授权体系，ISO） |

**Tier A 限制列**：Debian 服务器默认 ifupdown（无 netplan、无 NM）→ 桥接不可用，但装机与管理不受影响；die 信息会指路（装 NM 或先用 setup-ip.sh 静态化）。

### Tier B —— 能做一部分（本轮不专门做，机制上自动受益）

| 系统 | 说明 |
|------|------|
| openSUSE Leap 15 / SLES | 默认 wicked → 桥接不可用（装 NM 后可桥接）；Leap 16/SLES 16 起模块化 daemon。**需要时在 `detect_family` 加 zypper 分支 ≈5 行** |
| 统信 UOS 服务器版 | dnf/yum（ID_LIKE 需实测，桌面分支是 debian）；rhel 分支自动覆盖 |
| UOS 桌面版 / deepin / openKylin | apt 分支可通；桌面定位，装机场景少 |
| Alibaba Cloud Linux / TencentOS / openCloudOS | rhel 血统 dnf，机制自动覆盖；内网物理机场景少见 |
| ARM64 的 `create --cloud` | Ubuntu/Debian/CentOS 有 arm64 云镜像 ✅；Fedora 动态解析需加 aarch64 变体；console 交互安装需 UEFI 适配（qemu-efi-aarch64） |
| Windows guest（--iso） | 与宿主机发行版无关，本就可用 |

### Tier C —— 完全做不了 / 不纳入

| 系统 | 理由 |
|------|------|
| Alpine Linux | musl + openrc，无 systemd，脚本依赖（bash/systemd）整体不成立 |
| FreeBSD / OpenBSD | hypervisor 是 bhyve/pf-hyperv，不是 KVM，路径完全不同 |
| Arch / Manjaro | pacman + rolling；技术可行但内网运维场景外，维护成本高，**不纳入** |
| Gentoo / NixOS | 源码编译 / 声明式，运维场景外 |
| 中标麒麟 NeoKylin | 老 CentOS 6 血统，EOL |
| Windows / macOS 宿主机 | 非 KVM 路径（Hyper-V 等），超出本工具定位 |

---

## 4. 实施计划

### Phase 1：docs/todo.md 分析矩阵

新建 `docs/todo.md`：本文第 3 节矩阵的完整展开（每行附对应落地改动点），加「为什么不拆分 kvm-setup」决策记录（第 2.1 节），末尾实施清单与「故意不做」清单。风格对齐 docs/ROADMAP.md。
（若本文档直接拍板，Phase 1 可与实施合并为同一批改动。）

### Phase 2：kvm-setup.sh 多发行版化（v1.15 → v1.16）

1. **`detect_family()`**（新增）：source /etc/os-release，ID 小写化（应对 `ID=Kylin` 大写）+ ID_LIKE 兜底 → 输出 `deb|rhel`。deb = ubuntu|debian|linuxmint|pop|deepin|uos(桌面)；rhel = rhel|centos|rocky|almalinux|fedora|ol|openeuler|anolis|kylin|alinux|opencloudos|tencentos 及 ID_LIKE 兜底。**仅 `do_install`/`do_uninstall` 调用**——其余子命令只依赖 virsh，天然发行版无关。suse/其他 → die 打印检测到的 ID + 手动安装指引
2. **`do_install`**（:594-634）：删 Ubuntu 硬卡；按家族选包名——
   deb: `qemu-system-x86 libvirt-daemon-system libvirt-clients virtinst qemu-utils`（aarch64 追加 `qemu-system-arm`）
   rhel: `qemu-kvm libvirt virt-install`
   安装命令 apt-get / dnf|yum 分派；`--gui` 两家都是 `virt-manager`
3. **服务启用**（:618）：`systemctl list-unit-files libvirtd.service` 存在则 `enable --now libvirtd`，否则启用模块化 `virtqemud.socket virtnetworkd.socket virtstoraged.socket`（Fedora 新版 / 未来 Leap 16 兼容）
4. **`do_uninstall`**（:1014-1016）：按家族 remove（apt purge+autoremove / dnf remove）；提示文案包名同步
5. **`do_check`**（:334-388）：删 "written for Ubuntu" 警告改打印家族+架构；aarch64 分支跳过 vmx/svm grep（ARM cpuinfo 无此 flag），改查 `/dev/kvm` 存在性
6. **`do_oslist` 提示文案**（:454,465,471）：`apt install osinfo-tools` 字样改包管理器中性表述
7. **`_bridge_nmcli` DHCP 兜底**（:678-707）：`ipv4.addresses` 为空且 method=auto 时，网桥走 `ipv4.method auto` 并警告宿主机 IP 将由 DHCP 重新分配。**现状是 Fedora/Rocky 默认 DHCP 连接，装完即试必死**（:684-687 读空直接 die）；ifupdown-only（无 netplan 无 NM）die 信息改指路
8. **`APP_DIR` 修复**（:555）：脚本引用了未定义的 `$APP_DIR`（set -u 下中断；定义在 GUI 侧 scripts.rs:96 但执行时不导出）→ `APP_DIR="${APP_DIR:-.config/linux-setup-gui}"`
9. **cloud-init groups 修复**（:1147-1158）：删 `groups: [adm, sudo]` 行——RHEL 系 guest 无 `sudo` 组（是 `wheel`）；`sudo:` 指令本身经 /etc/sudoers.d 授权，跨发行版通用，groups 行是多余的
10. **ARM64 云镜像**：`cloud_img_pair` 按 `uname -m` 切 amd64/arm64 后缀（Ubuntu TUNA `-arm64`、Debian generic `-arm64`、CentOS Stream `-aarch64`）；`resolve_fedora_cloud` grep 加 aarch64 变体
11. 头注释（:3-44）与 `usage` 同步多发行版定位

### Phase 3：setup-gui 同步改造

1. **`steps/schema.rs`**：删 `ubuntu_only` 字段（:163）及 `applies_to` 判定（:200-203）。KVM 步骤的 `families` 保持空 = 全部放行，发行版适配下沉到脚本侧（脚本 die 即为权威）；serde 默认忽略未知字段，旧自定义 TOML 兼容；同步 custom.rs（:60,79,207）与 schema 测试（:304）
2. **`steps/builtin.rs`**：
   - `kvm_base` 删 `ubuntu_only: true`（:1118）；段落注释去 apt 假设（:1108-1110）
   - `DETECT_CMD`（:38）：`HAS_QEMU` 同时探测 `qemu-system-x86_64` 与 `qemu-system-aarch64`
   - `DETECT_CMD`（:40）：libvirtd 探测加 virtqemud 兜底（`systemctl is-active libvirtd || systemctl is-active virtqemud`，保证单行输出、active 优先——解析端 parse_probe 按"最后出现的 active/inactive 行"取值）
   - kvm-install 描述文案（:1153）去 "apt 装"
   - kvm-create osvar 帮助文案（:1194-1196）微调（默认仍 ubuntu24.04，os-variant 不决定装什么系统）
3. **`ui/kvm.rs`**：`is_kvm_host`（:445-449）删 ubuntu 门 → 「distro 已探测 + kvm_installed + libvirtd==active」；候选探测过滤（:465）删 `d.id == "ubuntu"`；未列入清单（:484）同步放开（所有非达标机器显示原因）；文案去 Ubuntu（:524,568-570）；测试（:1449-1492）改为家族化断言（debian/fedora/openEuler 候选）
4. **`ui/mod.rs`**：状态栏 hover（:376）「宿主机下拉只收 Ubuntu + 已装 KVM」改中性表述
5. **`ui/machines.rs`**：VM 注册默认用户硬编码 "ubuntu"（:467）——create 输出已有 `login user :` 行，扩展现有 `parse_vm_password`（builtin.rs:432-442）顺带捕获用户名，捕获不到回落 "ubuntu"
6. **测试**：scripts.rs `test_parse_os_release`（:298-311）增加 kylin（大写 ID）/openEuler/UOS fixture；kvm.rs 宿主机判定六例改家族化断言

### Phase 4：docs 同步

- docs/README.md:58「KVM 管理页按已探测为 Ubuntu 列出宿主机」改家族化表述；v1.13 云镜像对照表补 arm64 列
- docs/ROADMAP.md 不动（多发行版支持由本文档 + todo.md 承载）

---

## 5. 验证方案

1. `bash -n scripts/kvm-setup.sh` 语法检查；有 shellcheck 则过一遍
2. `cargo test`（setup-gui/）全绿
3. 本机 WSL Debian 13 测试机（docs 记载 127.0.0.1:2222）：GUI 探测 → 确认 Debian 机器 KVM 步骤可见、宿主机判定正确（未装 KVM → 未列入带原因）
4. 家族分派逻辑用伪造 os-release（`ID=fedora` / `ID=Kylin` / `ID=openeuler`）在 WSL 里 dry 验证 install 包名拼装与服务选择（不实际装）
5. 真实 Rocky/Alma 宿主机的 install/bridge 由用户后续实测（内网存量有 RHEL 系机器，见审查报告 P2-1）

---

## 6. 明确不做

- kvm-setup 拆分多文件（决策记录见 §2.1）
- zypper/openSUSE 分支（本轮 die + 指引；需要时加分支 ≈5 行）
- 桥接的 ifupdown / wicked 后端（die + 指路即可；setup-ip.sh 有四后端先例但桥接语义不同，成本高）
- Arch/pacman、Alpine、FreeBSD 支持
- GUI 增加 Family::Suse 枚举（families 空 = 全部放行 + 脚本侧报错兜底）
- VM HA / 在线迁移 / 存储池（ROADMAP 既定不做清单）

---

## 7. 待拍板的决策点

| # | 决策点 | 推荐 | 备注 |
|---|--------|------|------|
| 1 | 单脚本 vs 拆分多脚本 | **单脚本内部分派** | 理由见 §2.1 |
| 2 | 家族范围 | **deb + rhel 两家** | openSUSE 搁置，需要时 ≈5 行加上 |
| 3 | ARM64 适配是否本轮做 | **做**（探测/check/云镜像属低成本高收益） | console 的 UEFI 适配可后置到 Tier B |
| 4 | Phase 1 todo.md 是否单独走 | **合并**：本计划拍板后直接实施，矩阵随 docs/todo.md 一起落 | 少一轮往返 |
| 5 | kvm-create 默认 os-variant 是否按宿主机家族切换 | **不动**（保持 ubuntu24.04） | os-variant 只影响虚拟硬件调优，不影响装什么系统；切换默认值反而让"默认下载 Ubuntu 镜像"变成隐性变化 |
