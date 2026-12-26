# Linux 装机助手（setup-gui）

Rust + egui 桌面应用：通过 SSH 远程执行 `scripts/` 目录的装机脚本（setup-deb.sh / setup-rhel.sh /
setup-ip.sh / setup-time.sh / setup-proxy.sh / kvm-setup.sh / k8s-ops.sh / 镜像备份与私服脚本），点点点完成新机器初始化。
不修改任何原始脚本；脚本随 exe 内嵌分发，上传前仅在内存中做代理常量注入。

> 后续规划、已知边界与设计决策记录见 [ROADMAP.md](ROADMAP.md)。
> 脚本版本兼容面、上游版本日历与升级记录见 [脚本升级日程与版本兼容台账.md](脚本升级日程与版本兼容台账.md)。
> Docker Hub 不可达/离线部署所需的镜像清单与私服配置见 [私服镜像清单.md](私服镜像清单.md)。
> EC2 / 华为云 / 移动云等云主机的接入判定（家族、提权、网络）见 [云主机接入说明.md](云主机接入说明.md)。
> kubeadm 集群的版本升级流程与日常维护命令见 [k8s-upgrade-maintenance.md](k8s-upgrade-maintenance.md)。
> 脚本可移植性 / 日志 / 测试改进计划见 [脚本改进计划-POSIX日志与测试.md](脚本改进计划-POSIX日志与测试.md)。

## 构建与运行

```bash
cargo build --release          # 产出单文件 target/release/linux-setup-gui.exe（~13MB）
linux-setup-gui.exe            # GUI（SSH 连接真实机器）
linux-setup-gui.exe --selftest # 无窗口自检：SSH/SFTP/sudo -S 全链路（默认连本机 WSL 测试机）
```

依赖：Windows 直接构建（glow/OpenGL 渲染后端，不依赖 wgpu/NASM）。

## 脚本单元测试

```bash
bash scripts/__tests__/run.sh        # 全部；bash scripts/__tests__/run.sh kvm 只跑文件名含 kvm 的
```

27 套 Bats 桩测试（`scripts/__tests__/*.bats`，444 个用例，其中 21 条 `skip` 规格/红测），测的是不碰系统、不联网的纯逻辑与命令拼装，
覆盖生成物一致性（gen-parity）、装机脚本家族判定/包名/架构/镜像 URL、setup-ip 回滚状态机、
setup-time/proxy/registry*、k8s-ops、镜像导出/导入/推送/同步，以及 net-guard（setup-ip.sh 与
kvm-setup.sh 的兜底原语逐字一致——单文件分发不引共享库，改一边忘另一边当场红）。
系统命令全部由桩替代（见 `scripts/__tests__/lib.sh` / `bats-helper.sh`）；需要 WSL/Linux 的 bats
（1.11.1），全量约 20 秒。这些脚本以 root 运行、会改网络和删虚拟机，而 `bash -n` 查不出逻辑错误——
给脚本加功能时在对应 `scripts/__tests__/*.bats` 里加一个 `@test "t_<name>"` 即可，每个踩过的坑都值得留一条用例。

## 渲染兼容性（RDP / 无 GPU 服务器）

GUI 渲染三级策略：
1. **Glow（OpenGL）**——正常桌面首选；
2. 失败则 **Wgpu(DX12)**；
3. `deploy/mesa-x64/` 里带了 Mesa 软件 OpenGL（opengl32.dll + libgallium_wgl.dll + dxil.dll，
   取自 mesa-dist-win 26.3.1）：把这三个 DLL 复制到 exe 同目录，Glow 会用 CPU 渲染
   （llvmpipe），**RDP 远程会话 / 无显卡服务器上确定性可用**。

典型场景：通过远程桌面连一台没有 GPU 的 Windows 服务器时，GUI 直接过 RDP 的基础显示
驱动只有 OpenGL 1.1（Glow 报 requires opengl 2.0+），Wgpu 探测也可能崩——此时放
Mesa DLL 即解决。当前 `target/release/` 已附带部署。

## 本机 WSL 测试机（无需远程服务器即可联调）

本仓库配套一台 WSL Debian 测试机（192.168.x 之外的本地 Linux）：

1. 双击 `启动WSL测试机.bat`（WSL 内启动 sshd 于 2222 端口并保活）
2. GUI 里添加机器：主机 `127.0.0.1`、端口 `2222`、用户 `dev`、密码 `dev123456`
   （dev 属 sudo 组，sudo 密码同登录密码——正好覆盖 GUI 的 sudo -S 路径）
3. 跑「探测 + 连通性体检」→ 正确识别 Debian 13 → 后续向导/运维台全流程可用
4. 自检（可选）：`linux-setup-gui.exe --selftest` 输出 `SELFTEST PASS` 即链路健康

注意：
- WSL2 默认 NAT 网络下，Hyper-V 防火墙可能拦截宿主到 WSL 的入站。已放行一次
  （`Set-NetFirewallHyperVVMSetting ... -DefaultInboundAction Allow`，该设置在 WSL 重启后生效）。
  若换机器/重装 WSL 后连不上，重新执行一次该命令。
- WSL 重启后 /run 被清空，bat 脚本会自动 `mkdir -p /run/sshd` 再启动 ssh。
- `--selftest` 也支持自定义目标：`--selftest <host> <port> <user> <password>`

## 功能

- **机器管理**：机器列表/分组/角色（控制面·Worker），密码或私钥认证，root 直登或 sudo -S 喂密码；
  密码默认不落盘；勾选"记住密码"的存入系统钥匙串（Windows 凭据管理器），不写 state.json；
  侧栏「台账」菜单把机器清单 + 探测现状导出成 CSV/Markdown（密码永不导出）
- **探测 + 连通性体检**：发行版/架构识别；直连与代理出网测试 → 自动给代理步骤"建议跳过/建议执行"
- **单机向导**：静态IP → 时间同步 → 代理 → 换源 → Docker → K8s → containerd → init → CNI → join → status/reset；
  每步三态（勾选/单独执行/跳过），支持"连跑勾选步骤（失败即停）"
- **模板（仅新建预设）**：普通机器 / K8s 节点，只在添加机器时作为初始勾选套用；
  之后步骤勾选在向导里自由增减（向导里切预设为追加式，不清除已有勾选）。
  KVM 用途不设预设：KVM 管理页列出「qemu 已装 + libvirt 可用」的宿主机（不挑发行版），独立操作
- **分组批量**：勾选成员并行执行各自勾选的步骤；Join 编排（控制面抓 join 命令 → 一键下发 worker）；
  执行结果矩阵（机器×步骤着色，失败格子点击跳日志）
- **KVM 页**：check/install/bridge/create（自动捕获随机密码）/list/start/stop/destroy/autostart/unbridge/uninstall；
  虚拟机清单含 IP/MAC/磁盘占用 + 宿主镜像目录存储行；行按钮：
  控制台（virsh console 串行口，PTY 交互）/ 快照 / 克隆（virt-clone，关机才可克隆）/
  删除（可选先打快照，快照失败绝不动原 VM）；KVM 操作完成后清单自动刷新
- **镜像备份页**：gen-images / check-images / export / import 四模式；images.txt 在线编辑（SFTP 拉取/回传）
- **脚本中心**：内嵌脚本查看/导出/版本解析；自定义脚本目录管理
- **日志面板**：按机器分页、ANSI 清洗、[ok]/[ERROR] 着色、导出文件
- **任务历史**（SQLite 落盘，重启不丢）：每个作业一行——何时/对哪台机器/哪个步骤/状态/耗时，
  日志全文归档为独立文件可回放/导出；按状态/机器/步骤过滤；「只重跑失败机器」
  从各自第一个失败步骤起重新排队（Semaphore rerun 模式）；单行「重跑」走标准危险确认

## 状态契约（脚本可选打标）

脚本可在输出里打 `[STATUS] ok|changed|skipped|failed` 行（行首，允许行尾注释），
GUI 解析后覆盖退出码推导的结果；未打标按退出码兜底（0=ok）。
`skipped/changed` 都按成功语义推进队列——这让连跑和"重跑失败机器"变得安全。
批次归属自动记录（向导连跑/分组批量/巡检/失败重跑各自成批次）。

## k8s-ops.sh 子命令（v1.1，GUI 已封装为步骤，order 240+）

装机/进集群在 setup-deb/rhel（k8s → containerd-install → containerd-config → init → cni → join），集群跑起来之后的
day-2 运维在本脚本——与发行版无关，单文件，deb/rhel 通用：

```
status                            # 巡检: 节点/异常 Pod/kubelet/etcd 健康/证书到期（异常→退出码 1）
pods [-n NS]                      # Pod 列表（默认全部命名空间；应用级排查三件套之一）
describe TYPE NAME [-n NS]        # 资源详情（kubectl describe 原样，Events 在最后）
logs POD [-n NS] [-c CTR] [--tail N] [--previous]  # 日志（截尾 --tail 200 默认；-f 不支持，上节点看）
delete TYPE NAME [-n NS] [-y]     # ⚠️ 删除资源（确认词 delete；GUI 代答）
drain NODE [--force] [-y]         # cordon + drain（确认词 drain；GUI 代答）
uncordon NODE                     # 解除排水
etcd-backup [DIR] [-k N]          # 借运行中的 etcd Pod 做 snapshot save（hostPath 直落宿主机，
                                  #   不依赖容器里有 tar），保存前验证快照，滚动保留 N 份
etcd-verify FILE                  # 校验快照可读
etcd-restore FILE [-y] [--force]  # ⚠️ 全站最高危: 停 kubelet + 摘静态 Pod 清单 + 备份
                                  #   /var/lib/etcd 后按快照重建（确认词 restore；GUI 代答）。
                                  #   member 参数从清单原样带回；HA 集群其余成员需清数据重新 join
certs-check                       # kubeadm certs check-expiration
certs-renew [-y]                  # renew all（先整份备份 pki）+ 重启 kubelet
upgrade-plan                      # kubeadm upgrade plan（只读，先刷新包索引）
upgrade-control [-k 1.34] [-y]    # 装新 kubeadm -> upgrade apply -> 装新 kubelet/kubectl
upgrade-node [-k 1.34] [--drain] [-y]  # 装新 kubeadm -> upgrade node -> 装新 kubelet/kubectl
```

约定与既有脚本一致：控制面动作要求 admin.conf（或 KUBECONFIG）；apt/dnf 自动识别
（deb 自动 unhold→装→hold，rhel 自动 --disableexcludes）；破坏性动作交互终端敲确认词、
非交互 `-y`、GUI 代答，三层口径一致；输出带 `[STATUS]` 打标。

## kvm-setup.sh 新增子命令（v1.11，GUI 已封装为步骤）

```
snapshot <name> [tag]              # virsh 内部快照（运行中可打，含内存）
snapshot-list <name>               # 列出快照
snapshot-restore <name> <tag> [-y] # 回滚到快照（之后的变更丢失）
snapshot-delete <name> <tag>       # 删除快照
clone <src> -n <new> [-y]          # 全量克隆（virt-clone，源必须关机；
                                   #   克隆体 machine-id 与源相同，NAT 段可能同 IP，
                                   #   登录后 truncate /etc/machine-id + reboot 修复）
```

## kvm-setup.sh v1.16：多发行版宿主机

宿主机不再限定 Ubuntu。apt 系（Ubuntu/Debian 及衍生）与 dnf/yum 系（Fedora/RHEL/Rocky/Alma/
CentOS Stream 及 openEuler、麒麟 V10 等 RHEL 血统衍生版）在 x86_64 与 aarch64 上都可以
`install`；其余子命令只依赖 virsh，本来就与发行版无关。

- **家族按能力判定**：`detect_family` 看机器上实际存在 `apt-get` / `dnf` / `yum` / `zypper`
  哪个，不查 os-release 的 ID 表（衍生版的 ID 大小写、`ID_LIKE` 分隔符都不统一）。
  极少见的混装机器可用 `sudo -E KVM_SETUP_FAMILY=deb|rhel` 强制
- **包名按家族 + 架构**：deb x86_64 装 `qemu-system-x86 …`，deb aarch64 换成
  `qemu-system-arm qemu-efi-aarch64`，RHEL 系装 `qemu-kvm libvirt virt-install`；
  install 与 uninstall 共用同一份清单
- **libvirt 启用跟随发行版默认**：Ubuntu/RHEL 8/9 是单体 `libvirtd`，Fedora 35+ 是模块化
  `virtqemud.socket`（按需拉起、平时 inactive）。判活取两者任一 active
- **云镜像跟随宿主机架构**：文件名与目录里的 `amd64/arm64`、`x86_64/aarch64` 自动切换
- **未知 os-variant 回落 generic**：稳定版发行版的 osinfo-db 偏旧，`virt-install` 4.x 遇到
  不认识的值会直接报错；查不到清单时不动原值
- **nmcli 桥接支持 DHCP 连接**：Fedora/Rocky 默认就是 DHCP，此前会直接失败
- **不支持的系统明确报错**：openSUSE（zypper）与没有已知包管理器的机器，install 会给出
  手动安装指引

GUI 同步：KVM 系列步骤不再按发行版隐藏（去掉了 `ubuntu_only`）；KVM 管理页的宿主机判定改为
「qemu 已装 + libvirt 可用」，探测按宿主机架构找 qemu（`qemu-system-$(uname -m)`）；
「未列入」只点名"装了 KVM 但没就绪"和"连不上"的机器，没装 KVM 的不再列出。

未在真机验证的部分：aarch64 宿主机上的 `create --cloud`（ARM guest 需 UEFI，脚本已加
`--boot uefi`）、RHEL 系上非 root 用户经 SSH 访问 libvirt socket（可能走 polkit 被拒）、
nmcli 桥接的 DHCP 分支。

## 改网络的自动回滚（setup-ip v1.2 / kvm-setup v1.17）

改 IP / 桥接 / 撤销桥接会把当前 SSH 会话切断——以前的答案只有 netplan 路径的
`netplan try`（60 秒回滚），而且它有个死结：会话一断它收到挂断信号就自己回滚，
改 IP 的场景会话必断，所以新 IP 根本留不住；nmcli/ifupdown/networkd 路径则完全没有回滚。

现在统一为**确认或回滚兜底**（与网络后端无关）：

- 变更前脚本把一份自包含的还原脚本写进 `/run`（tmpfs，重启即清），用
  `systemd-run --on-active=N` 挂定时器（默认 180 秒；没有 systemd 的机器退到脱离会话的后台进程）
- 变更本体在一个**独立于会话的子进程**里跑：IP 一换 sshd 会挂断终端并打断还在跑的命令，
  让变更"做完了却来不及记下已落地"会让兜底把成功变更回滚掉（netplan try 的病根）——
  子进程成功时自己记下 `applied`，无论如何留下退出码
- 确认来自哪里都行：交互终端回车 / Ctrl+C 立即回滚；会话断了就由 GUI 从**新地址另开
  一条连接**执行 `<脚本> net-confirm`（`net-rollback` 立即还原）。做到一半时
  net-confirm 会答 `not-ready` 拒绝确认，避免把半成品留下
- GUI 侧是一个状态机（`netguard.rs`）：看到脚本的 `---NET-GUARD---` 标记后挂起原作业的
  收尾 → 另开连接确认（连不上就重试）→ 按结论改写结果再回放收尾（历史/徽标/队列照常），
  新地址一直连不上就等宿主机定时器自动还原，机器地址回退到变更前
- 脚本测试里有一条同步用例：这套兜底原语在 setup-ip.sh 与 kvm-setup.sh 里是**两份逐字一致的
  拷贝**（单文件分发不引共享库），改一边忘另一边测试当场红

## setup-time.sh v1.0：时间同步（chrony）

`apply [-z 时区] [-S 服务器列表] -y`：装 chrony（缺才装，家族判定同 setup-ip）、
配置 NTP 服务器与时区（默认 Asia/Shanghai + 阿里云/腾讯 NTP，内网自建 NTP 用 `-S` 指定）、
等服务真正同步并当场验证（`chronyc tracking` 的 Stratum/Leap）；大偏差机器平滑追时
（`makestep 1.0 3`），追不上不算失败但 WARN 说清楚。`status` 只读巡检。

GUI 侧：向导新增「时间同步 (chrony)」步骤（order 20，位于「代理接入」（order 12）之后）；
探测命令带 `---TIME---` 段，属性面板与巡检都会显示「时间: 时区 · 已同步/未同步」——
K8s/etcd 对时钟敏感，装集群前建议先跑本步。

## kvm-setup.sh v1.18：oslist 兼容 virt-install 4.x 的别名格式

没装 osinfo-tools 的宿主机（Ubuntu 服务器常见）oslist 走 `virt-install --osinfo list`，
输出是每行 `id, 别名, 别名`——v1.17 的 `emit_osids` 只取行首字段，带别名的 ID 全部
拖着尾逗号（`ubuntu25.10,`），GUI 端校验不过，almalinux/centos/rocky（无别名）幸存、
ubuntu 整族从候选里消失。v1.18 起按逗号拆开逐个输出（别名也是合法 `-o` 值）；
GUI 的 `parse_os_variants` 也兜底清洗 token 尾部的 `,`/`:`，旧脚本输出照样能救回来。

## kvm-setup.sh v1.17：清单与 oslist 的机器可读契约

- 新增只读子命令 `inventory`：`名称|状态|IP|MAC|磁盘占用` 每台一行 + 存储行 + 网桥列表，
  以 `---VMINV---/---STORAGE---/---BRIDGES---/---END---` 标记分段，输出缺收尾标记即视为
  截断。GUI「刷新清单」改为上传脚本执行该子命令（逻辑可单测、没有 GUI 也能手敲），
  解析端优先校验完整性，命令没跑成/输出截断都不再被误当成"VM 凭空消失"；
  磁盘占用改为问 libvirt（`domblklist` 累加 file 类型的硬盘，cdrom 不算），
  不再只认默认目录的同名文件
- `oslist` 末尾追加 `---OSIDS---` 块（每行一个常用 os-variant 短 ID）：创建虚拟机的
  下拉候选直接读它，不再靠 GUI 猜三种工具的输出格式（旧格式仍兼容）
- 后续 GUI 侧调整：os-variant 候选改为随 state.json 落盘（重启后下拉候选仍在，
  不必每次先重跑 oslist）；「创建虚拟机」卡片的 os-variant 下拉旁有「刷新候选」按钮
  （直接重跑 oslist，不用回装机向导）；可搜索下拉的过滤词在弹层关闭时清空
  （此前残留的过滤词会把候选悄悄筛得只剩几条，看着像"少了 ubuntu"），
  当前值不在候选里时只在弹层里弱提示，不再插一条"xxx（当前值）"占着列表第一行

## kvm-setup.sh v1.13：默认云镜像按 os-variant 自动选择

装什么系统由镜像决定、os-variant 只影响虚拟硬件优化——之前默认镜像写死 Ubuntu 24.04，
选了 CentOS 的 os-variant 也会装出 Ubuntu。v1.13 起默认镜像跟着 os-variant 走：
新增只读子命令 `img-url`（GUI 步骤「预览云镜像 URL」，order 39）：按创建时同样的逻辑
解析 URL 并当场 HEAD 探测，日志打印 `[info] cloud image (CN mirror, direct|OFFICIAL,
proxy may be needed): URL` 与文件大小，URL 不可达（404/断网）当场报错——
把"会不会 404"提前到创建之前回答。

| os-variant | 国内源（实测 200） | 官方回退 |
|---|---|---|
| ubuntu22/24、jammy/noble | 清华 TUNA `ubuntu-cloud-images/<代号>/current/`（旧 `releases/` 路径已 404） | cloud-images.ubuntu.com |
| centos-stream N（≥9） | 南大 NJU `centos-cloud/`（TUNA 无此镜像） | cloud.centos.org |
| debian10/11/12/13/14（buster/bullseye/bookworm/trixie/forky） | 南大 NJU `debian-cdimage/`（实测 NJU 已清理 ≤9 的目录） | cloud.debian.org |
| fedoraNN | 中科大 USTC `fedora/releases/NN/Cloud/`——文件名带点版本号（`...-43-1.6...qcow2`）无稳定名，动态解析目录取最新；EOL 版本自动落到官方重定向（仍 200 可下） | download.fedoraproject.org |
| almalinuxN（≥8） | 阿里云 `almalinux/N/cloud/<架构>/images/`（v1.16 新增） | repo.almalinux.org（目录结构相同） |
| rockyN（≥9） | 无国内镜像（阿里云 `rocky/9` 为 404），只有官方源，内网需代理（v1.16 新增） | download.rockylinux.org |

镜像的架构跟随宿主机：x86_64 取 `amd64` / `x86_64`，aarch64 取 `arm64` / `aarch64`
（上表各行的国内源与官方源在两种架构上均实测 200）。其他架构（ppc64le/s390x/riscv64/loongarch64）
没有内置镜像，脚本会明确提示手填 `--cloud <URL>`，不会拿别的架构的镜像顶包。

**未来版本的自适应**（泛化后无需追着版本改死值）：
- CentOS Stream N、Fedora NN：路径里有版本号/稳定名，**全自动适配**
- Ubuntu/Debian：国内源路径按"代号"（noble/bookworm...）组织，代号无法从版本号推出——
  新版本在脚本的 `ubuntu_codename()`/`debian_codename()` 表里加一行即可直连国内源；
  不加时 Ubuntu 自动落官方直链（需代理）、Debian 警告回落并提示怎么补
- 云镜像 URL 输入框 = 逃生口：未内置的系统（AlmaLinux/Rocky/FreeBSD/Windows）、
  镜像站路径变动救急、EOL 版本手填；日常留空即可，自动选择
- **EOL/未收录系统不再拿 Ubuntu 顶包**：os-variant 对应的镜像解析为空时（centos5-8、
  未收录的 debian/未知系统）直接报错退出并给出手填指引——绝不允许"警告一下然后
  装出错误系统"。centos6/7 官方 cloud.centos.org 还留有 GenericCloud（服务不稳定），
  手填 URL 仍可装；centos5 连云镜像都不存在（pre-cloud-init，密码注入也不工作），只能 ISO

国内源探测按「直连优先，直连不通再走代理」选路线（纯代理内网没有直接出口，只试直连
会每次都误回退官方源；代理若对国内源返回 403 探测同样失败，仍会安全回退）；
两条路都不通时回退官方源；`--cloud` 手动指定 URL 不做回退（同样会先探测路线）。
无论默认还是手填，执行日志里都会有一行来源标签，一眼可判：
`[info] cloud image (CN mirror, direct): https://mirrors...` = 国内源直连；
`[info] cloud image (CN mirror, via proxy): https://mirrors...` = 国内源经代理；
`[info] cloud image (OFFICIAL, proxy may be needed): ...` = 官方源（内网需代理）。
登录密码：填了就用填的（经 stdin 传给脚本的 `--pass-stdin`，不出现在命令行上），留空才随机 16 位生成；
创建完成后账号密码自动记入「记录凭据」。脚本把密码放在 `---RESULT-BEGIN---` 结果块里回传，
GUI 解析后整块不进日志；日志里出现的 `login pass :` 行一律打码。

## 脚本踩坑的防护（GUI 代答/接管）

| 坑 | GUI 对策 |
|---|---|
| `reset` 交互确认词 | PTY 模式 + 预喂确认词 "reset"（两脚本现也已支持 CLI `reset -y`） |
| 改 IP / 桥接把会话踢下线 | 「确认或回滚」兜底（见上文专节）：GUI 用新 SSH 连接确认，连不上等自动回滚 |
| netplan try 残留锁挡住 apply（旧版脚本遗留） | netplan 类操作前预检 `pgrep`+ready 锁，一键清理三步（pkill → rm → apply）|
| rhel `mirror 4` 被当主机名 | rhel 不提供官方恢复；docker 的 "4" 自动替换为 download.docker.com |
| deb init 不认识 rhel 专属 flag | 构造命令时按家族裁剪 |
| `-k/-a/-c` 缺值 set -u 崩溃 | 参数必填校验，永不发射空值 flag |
| export/import 退出码不可靠 | 解析汇总行"失败: N"判定成败 |

## 自定义脚本（免重编译扩展）

exe 旁 `scripts/` 目录放 `xxx.sh + 同名 xxx.toml` 即注册为新步骤（同名可覆盖内嵌脚本）：

```toml
id = "my-step"
title = "我的步骤"
order = 35
script = "my-step.sh"
template = "bash {script} {mirror} {verbose}"
needs_root = true
# families = ["deb"]        # 可选：deb / rhel
# roles = ["worker"]        # 可选：control_plane / worker / standalone
# pty = false
# danger = "warn"           # normal / warn / destructive

[[params]]
key = "mirror"
label = "镜像"
type = "select"             # text / select / checkbox
options = ["1=阿里", "2=清华"]
default = "1"
```

改完在「脚本中心」点"重新加载注册表"即生效。

## 注意

- 密码不写入 state.json：勾选「记住密码」的机器密码、VM 登录凭据、代理密码都保存在系统钥匙串
  （Windows 凭据管理器的 `linux-setup-gui.*` 条目），启动时取回内存。旧版明文 state.json 直接可用，
  下次保存时自动迁入钥匙串。钥匙串不可用时退回明文并给出警告，行为与旧版一致
- 密码不进命令行：步骤参数标了 `via_stdin` 的值（如 kvm-create 的登录密码）经 stdin 传给脚本，
  命令行上只留 flag；自定义脚本 TOML 的参数也可以写 `via_stdin = "--pass-stdin"`，
  脚本里读 stdin 上 `__SECRET__<key>=<值>` 那一行（见 kvm-setup.sh 的 `secret_from_stdin`）
- 日志不落密码：作业输出进日志面板与任务历史之前过一道脱敏——`login pass :` 行打码、
  结果块整段不进日志；trace.log 里的命令行把单引号内的值一律打码
- 首次接入：新机器有 DHCP 时先用租约 IP 连接，改完静态 IP 会自动更新机器地址；
  完全隔离的内网用「首配命令」生成器去物理控制台粘贴
- 主机指纹当前为接受策略（内网工具），如需严格校验可在 `ssh/real.rs` 的 `AcceptAll` 中实现
