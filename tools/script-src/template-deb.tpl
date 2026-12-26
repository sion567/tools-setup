#!/usr/bin/env bash
# 防呆：用 sh 调用时（Ubuntu 的 sh 是 dash，不支持数组/shopt 等）自动改用 bash 重跑
if [ -z "${BASH_VERSION:-}" ]; then
  exec bash "$0" "$@"
fi
# AUTO-GENERATED, DO NOT EDIT. Edit tools/script-src/ and run:
#   bash tools/gen-setup.sh
# ============================================================
# setup-deb.sh —— Debian/Ubuntu 系工具链
#                 apt 换源 + Docker + Kubernetes
# （与 RHEL 系的 setup-rhel.sh 结构对称，一个文件管全家）
#
# 用法:
#   sudo bash setup-deb.sh mirror [1|2|3|4|域名]    # apt 源换国内镜像
#        1)阿里(默认) 2)清华 3)中科大 4)官方(恢复)
#   sudo bash setup-deb.sh docker [1|2|3|4|域名] [--test]   # 装 Docker CE
#        1)阿里 2)清华 3)中科大 4)download.docker.com(官方)
#   sudo bash setup-deb.sh k8s [-k 1.34]            # 装 kubelet/kubeadm/kubectl
#   sudo bash setup-deb.sh containerd-install       # 安装/升级 containerd >= 1.7
#   sudo bash setup-deb.sh containerd-config        # containerd 配置(certs.d 开关, 必做!)
#   sudo bash setup-deb.sh precheck                 # init 前只读环境预检(仓库/CRI/pause/代理)
#   sudo bash setup-deb.sh init [-a IP] [-c CIDR] [--hostname NAME] [--disable-swap]
#   sudo bash setup-deb.sh cni [flannel|calico] [-c CIDR] | join | status | reset [-y] | version | help
#
# 支持发行版: Ubuntu 18.04+ / Debian 11+（含 ID_LIKE 衍生版识别）
# Debian 10 及更老不支持（安全源命名规则不同）
#
# 三条通道自动打通:
#   apt 源           -> deb822 文件（国内镜像可选）
#   GPG/文件下载      -> 自动复用 apt 已配置的代理（95proxy）
#   docker/k8s 镜像   -> 设置公共加速器/私服（certs.d + daemon.json）+ registry.aliyuncs.com/google_containers
#
# 注意: 本文件注释为中文；运行时输出保持英文，避免终端乱码
# ============================================================
set -Eeuo pipefail

VERSION="1.1"

# >>> RETRY-MODULE-BEGIN (copied from tools/script-src/retry.sh; keep in sync) >>>
@@RETRY@@
# <<< RETRY-MODULE-END <<<
# >>> LOG-MODULE-BEGIN (copied from tools/script-src/log.sh; keep in sync) >>>
@@LOG@@
# <<< LOG-MODULE-END <<<
@@COMMON@@
@@DEB@@

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
