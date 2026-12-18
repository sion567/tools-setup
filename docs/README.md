# Linux 装机助手（setup-gui）

Rust + egui 桌面应用：通过 SSH 远程执行 `scripts/` 目录的装机脚本（setup-deb.sh / setup-rhel.sh /
setup-ip.sh / setup-proxy.sh / kvm-setup.sh / k8s-ops.sh / docker_bakcup_scripts），点点点完成新机器初始化。
不修改任何原始脚本；脚本随 exe 内嵌分发，上传前仅在内存中做代理常量注入。

> 后续规划、已知边界与设计决策记录见 [ROADMAP.md](ROADMAP.md)。

## 构建与运行

```bash
cargo build --release          # 产出单文件 target/release/linux-setup-gui.exe（~13MB）
linux-setup-gui.exe            # GUI（SSH 连接真实机器）
linux-setup-gui.exe --selftest # 无窗口自检：SSH/SFTP/sudo -S 全链路（默认连本机 WSL 测试机）
```

依赖：Windows 直接构建（glow/OpenGL 渲染后端，不依赖 wgpu/NASM）。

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
  密码默认不落盘（勾选"记住密码"才写入 state.json）
- **探测 + 连通性体检**：发行版/架构识别；直连与代理出网测试 → 自动给代理步骤"建议跳过/建议执行"
- **单机向导**：静态IP → 代理 → 换源 → Docker → K8s → containerd → init → CNI → join → status/reset；
  每步三态（勾选/单独执行/跳过），支持"连跑勾选步骤（失败即停）"
- **模板（仅新建预设）**：普通机器 / K8s 节点，只在添加机器时作为初始勾选套用；
  之后步骤勾选在向导里自由增减（向导里切预设为追加式，不清除已有勾选）。
  KVM 用途不设预设：KVM 管理页按"已探测为 Ubuntu"列出宿主机，独立操作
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

## k8s-ops.sh 子命令（v1.0，GUI 已封装为步骤，order 240+）

装机/进集群在 setup-deb/rhel（k8s → runtime → init → cni → join），集群跑起来之后的
day-2 运维在本脚本——与发行版无关，单文件，deb/rhel 通用：

```
status                            # 巡检: 节点/异常 Pod/kubelet/etcd 健康/证书到期（异常→退出码 1）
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

国内源探测失败（`wget --spider`）自动回退官方源；`--cloud` 手动指定 URL 不做回退。
无论默认还是手填，执行日志里都会有一行来源标签，一眼可判：
`[info] cloud image (CN mirror, direct): https://mirrors...` = 国内源直连；
`[info] cloud image (OFFICIAL, proxy may be needed): ...` = 官方源（内网需代理）。
登录密码：填了就用填的（经 `-p` 传入），留空才随机 16 位生成；
创建日志里的 `login pass :` 行就是这台 VM 的真实密码（GUI 从该行捕获高亮）。

## 脚本踩坑的防护（GUI 代答/接管）

| 坑 | GUI 对策 |
|---|---|
| `reset` 交互确认词 | PTY 模式 + 预喂确认词 "reset"（两脚本现也已支持 CLI `reset -y`） |
| `netplan try` 60 秒确认 | GUI 倒计时对话框：接受=发回车，回滚=发 Ctrl+C |
| 残留 netplan try 锁挡住 apply（unbridge 卡死） | netplan 类操作前预检 `pgrep`+ready 锁，一键清理三步（pkill → rm → apply）|
| setup-ip 非交互无回滚 | PTY 模式让 `netplan try` 生效 |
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

- state.json（`%APPDATA%\linux-setup-gui\`）为明文 JSON，"记住密码"才写密码
- 首次接入：新机器有 DHCP 时先用租约 IP 连接，改完静态 IP 会自动更新机器地址；
  完全隔离的内网用「首配命令」生成器去物理控制台粘贴
- 主机指纹当前为接受策略（内网工具），如需严格校验可在 `ssh/real.rs` 的 `AcceptAll` 中实现
