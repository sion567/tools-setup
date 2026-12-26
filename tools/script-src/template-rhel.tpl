#!/usr/bin/env bash
# 防呆：用 sh 调用时（Ubuntu 的 sh 是 dash，不支持数组/shopt 等）自动改用 bash 重跑
if [ -z "${BASH_VERSION:-}" ]; then
  exec bash "$0" "$@"
fi
# AUTO-GENERATED, DO NOT EDIT. Edit tools/script-src/ and run:
#   bash tools/gen-setup.sh
# ============================================================
# setup-rhel.sh —— RHEL 系(Rocky/AlmaLinux/Fedora) 工具链
#                 dnf/yum 换源 + Docker + Kubernetes
#
# 等价于 apt 系的 apt-mirror.sh + install-docker.sh + install-k8s.sh。
# 支持: Rocky Linux 8/9、AlmaLinux 8/9（CentOS Stream 部分兼容）、Fedora 39+。
# RHEL 本体需要订阅，不在支持范围。
# dnf 代际兼容: Fedora 41+/RHEL 10 是 dnf5（删了 --disableexcludes 旗标、
# update 别名不可靠），按 `dnf --version` 代际自动分派 setopt 写法与 upgrade 子命令。
#
# 用法:
#   sudo bash setup-rhel.sh mirror [1|2|3|域名]    # 基础仓库换国内镜像
#   sudo bash setup-rhel.sh docker [1|2|3|域名] [--test]   # 装 Docker CE
#   sudo bash setup-rhel.sh k8s [-k 1.34]          # 装 kubelet/kubeadm/kubectl
#   sudo bash setup-rhel.sh containerd-install     # 安装/升级 containerd >= 1.7
#   sudo bash setup-rhel.sh containerd-config      # containerd 配置(certs.d 开关, 必做!)
#   sudo bash setup-rhel.sh precheck               # init 前只读环境预检(仓库/CRI/pause/代理)
#   sudo bash setup-rhel.sh init [-a IP] [-c CIDR] [--hostname NAME]
#                                  [--disable-swap] [--disable-firewall] [--selinux-permissive]
#   sudo bash setup-rhel.sh cni [flannel|calico] [-c CIDR]   # flannel 默认; 网段自动读集群
#   sudo bash setup-rhel.sh join | status
#   sudo bash setup-rhel.sh reset [-y] | version | help
#
# RHEL 系和 apt 系的三条通道对照:
#   apt 源          -> /etc/yum.repos.d/*.repo (dnf)
#   容器镜像仓库     -> containerd sandbox + --image-repository (同 apt 系)
#   出网代理         -> setup-proxy.sh apply（/etc/environment）；容器守护进程按需跑 docker/containerd 动作
#
# 注意:
#   * firewalld/SELinux 是 RHEL 系默认开启的，init 时需要显式放行或关闭
#   * 本文件注释为中文；运行时输出保持英文，避免终端乱码
# ============================================================
set -Eeuo pipefail

VERSION="1.2"

# >>> RETRY-MODULE-BEGIN (copied from tools/script-src/retry.sh; keep in sync) >>>
@@RETRY@@
# <<< RETRY-MODULE-END <<<
# >>> LOG-MODULE-BEGIN (copied from tools/script-src/log.sh; keep in sync) >>>
@@LOG@@
# <<< LOG-MODULE-END <<<
@@COMMON@@
@@RHEL@@

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
