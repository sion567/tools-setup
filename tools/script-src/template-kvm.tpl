#!/usr/bin/env bash
# 防呆：用 sh 调用时（Ubuntu 的 sh 是 dash，不支持数组/shopt 等）自动改用 bash 重跑
if [ -z "${BASH_VERSION:-}" ]; then
  exec bash "$0" "$@"
fi
# AUTO-GENERATED, DO NOT EDIT. Edit tools/script-src/ and run:
#   bash tools/gen-setup.sh
# ============================================================
# kvm-setup.sh —— Linux 宿主机的 KVM 装机与虚拟机管理工具
#
# 把一台新装好的 Linux 机器变成 KVM 宿主机，并负责后续虚拟机的
# 日常管理。与本内网工具链配套使用。
#
# 支持范围（v1.16 起）:
#   宿主机 = apt 系（Ubuntu/Debian 及衍生）或 dnf/yum 系（Fedora/RHEL/Rocky/
#   Alma/CentOS Stream 及 openEuler、麒麟 V10 等 RHEL 血统衍生版），x86_64 与
#   aarch64。除 install/uninstall 外的子命令只依赖 virsh，与发行版无关。
#   openSUSE/SLES(zypper)、Alpine、Arch 不在范围内：install 会明确报错并给出
#   手动安装指引。aarch64 宿主机上的 create --cloud 尚未在真机验证（缺测试机），
#   其余路径与 x86_64 相同。
#
# 用法:
#
#   kvm-setup.sh check                 # 硬件就绪检查（VT-x/AMD-V、嵌套虚拟化）
#   kvm-setup.sh oslist                # 列出本机能指定的系统代号（create 的 -o 值）
#   kvm-setup.sh osdb-update           # 更新 oslist 的数据源 osinfo-db（缺新 Fedora 条目时用）
#   kvm-setup.sh img-url [-o XX] [--cloud URL]   # 预览云镜像 URL（只探测不下载）
#   kvm-setup.sh install [--gui]       # 安装 qemu-kvm + libvirt（--gui 加图形界面）
#   kvm-setup.sh bridge -i ens18       # 桥接宿主机网卡 -> br0（VM 直接进内网）
#   kvm-setup.sh natrange 192.168.100.0/24   # 修改 default NAT 网段（勿与内网重叠）
#   kvm-setup.sh create -n vm1 --cloud # 创建 VM（cloud-init 自动注入账号密码）
#   kvm-setup.sh list | console NAME | start NAME | stop NAME [-f]
#   kvm-setup.sh destroy NAME [-y]     # ⚠️ 永久删除 VM + 磁盘，不是停机！
#   kvm-setup.sh autostart NAME on|off # 控制宿主机开机时是否自动启动该 VM
#   kvm-setup.sh unbridge [-b br0]     # 撤销桥接（网卡恢复直连 IP）
#   kvm-setup.sh uninstall [-y] [--purge-disks]   # 卸载 KVM 本体
#
# 新机器的典型流程:
#   1. setup-ip.sh     宿主机静态 IP
#   2. setup-proxy.sh  代理接入（本内网无直接出网能力）
#   3. kvm-setup.sh install
#   4. kvm-setup.sh bridge -i <网卡>     ← 可选: 不做则 VM 走 NAT，
#                                          只能从宿主机访问，进不了内网
#   5. kvm-setup.sh create -n vm1 --cloud
#   6. 进 VM 里再跑一遍 setup-ip.sh + setup-proxy.sh
#
# 注意:
#   * bridge/unbridge 会把宿主机 IP 在网卡与网桥之间挪，SSH 会话大概率断掉。
#     改网络带"确认或回滚"兜底（与 netplan/NetworkManager 后端无关）: 变更前登记一个
#     N 秒后自动还原的定时器（默认 180 秒），确认了才取消。交互终端默认开启
#     （回车确认 / Ctrl+C 立即回滚）；会话断了就从新地址另开一条 SSH 执行
#     `sudo bash kvm-setup.sh net-confirm`。没人确认就自动回滚，不用去捞物理控制台
#   * 兜底出现以前 netplan 路径靠 netplan try: 它只在本会话活着时才等得到确认，
#     而会话必断，于是它收到挂断信号就自己回滚（v1.17 起不再使用）
#   * create --cloud 通过代理环境下载云镜像（先跑 setup-proxy.sh 并重新登录）
#   * stop 是优雅关机（保留 VM）；destroy 是永久删除 VM+磁盘，两者别混
#   * 旧版脚本留下的 netplan try 残留仍可能挡住后续 netplan apply: 网络切换瞬间
#     旧会话冻住时，残留的 netplan try 进程会持有 /run/netplan/netplan-try.ready 锁。清理三步:
#       pkill -f "netplan try"
#       rm -f /run/netplan/netplan-try.ready
#       netplan apply
#     预防: 这类命令别带 | tee 管道；有条件就在物理控制台跑
#   * 本文件注释为中文说明；所有运行时输出保持英文，避免服务器终端乱码
# ============================================================
set -Eeuo pipefail

VERSION="1.19"
# v1.19 destroy 新增 --snapshot：删除前先打内部快照（tag 自动 snap-<时间戳>，随磁盘走），
#       快照失败直接中止、原 VM 不动；清单行「销毁」按钮始终直接删，快照只在
#       GUI「永久删除 VM」卡片勾选时走（原 KVM 页全局复选框已移除）
# v1.18 emit_osids 兼容 virt-install 4.x 的别名格式: --osinfo list 每行是"id, 别名, 别名"
#       （没有 osinfo-tools 的宿主机就是这种输出），此前只取行首字段导致带别名的 ID
#       全部拖着尾逗号（如 "ubuntu25.10,"）——GUI 端校验不过，ubuntu 系列整族从候选里消失。
#       现在表格取 | 前、2.x 取 : 前、4.x 按逗号拆开逐个输出（别名也是合法 -o 值）
# v1.17 改网络带"确认或回滚"兜底: bridge/unbridge 变更前登记 N 秒后自动还原的定时器，
#       与 netplan/NetworkManager 后端无关，新增 net-confirm/net-rollback；
#       变更本体在独立于会话的子进程里跑，SSH 断了也做得完；nmcli 桥接的备份挪到变更之前
# v1.17 机器可读输出契约: 新增只读子命令 inventory（GUI 清单刷新改跑它，逻辑可单测），
#       oslist 末尾追加 ---OSIDS--- 短 ID 块；磁盘占用改为问 libvirt（domblklist），
#       不再只认默认目录的同名文件
# v1.16 多发行版: 按包管理器能力判定家族(detect_family)，install/uninstall 支持 deb/rhel；
#                libvirt 判活兼容模块化 daemon(Fedora)；探测/check/云镜像适配 aarch64；
#                新增 AlmaLinux/Rocky 云镜像；未知 os-variant 回落 generic；
#                nmcli 桥接在 DHCP 连接上不再直接失败
# v1.15 快照/克隆/按 os-variant 选云镜像/osinfo-db 更新

# 调试模式: sudo DEBUG=1 bash kvm-setup.sh <action> ... 打印每一步执行轨迹
if [ "${DEBUG:-0}" = "1" ]; then
    set -x
fi

# >>> LOG-MODULE-BEGIN (copied from tools/script-src/log.sh; keep in sync) >>>
@@LOG@@
# <<< LOG-MODULE-END <<<
@@KVM_IMAGE_OS@@
@@KVM_COMMON@@
@@KVM_NETGUARD@@
@@KVM_INVENTORY@@
@@KVM_ACTIONS@@

# 直接执行才跑 main；被 source（scripts/__tests__/ 的脚本测试）时只加载函数。
# 注意脚本顶部的 set -Eeuo pipefail 与 ERR trap 在 source 时同样生效，测试侧自行接手。
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
