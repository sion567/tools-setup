# openEuler 容器运行时选型调研

> 状态：**调研中，未拍板**（2027-01-01）。在拍板之前，国产支持（ROADMAP 第 7 项）只做「认发行版 + 换源映射」，
> 凡是装容器运行时的动作在 openEuler 上一律提前 `die "not supported yet"`。
> 「已核实」都是在 WSL openEuler 25.09（x86_64）上真查出来的；「待验证」没有实测过，不要当结论用。

## 1. 问题

K8s 这条线需要一个 CRI 运行时。我们的脚本现在是围绕 containerd 写的，openEuler 上有三个候选：

| 候选 | 是什么 | 怎么来 |
|---|---|---|
| A. 静态二进制 containerd | Docker 官方发布的 containerd / runc / CNI 插件压缩包 | 自己下载、解压、写 systemd 单元 |
| B. 发行版的 moby | openEuler 自带的 Docker 兼容引擎 `moby-engine` | `dnf install moby-engine` |
| C. iSula（iSulad） | openEuler 自研的轻量容器引擎，内置 CRI 服务 | `dnf install iSulad` |

## 2. 已核实的事实（openEuler 25.09，2027-01-01）

仓库（OS / everything / update / EPOL）里与容器相关的包：

| 包 | 版本 | 备注 |
|---|---|---|
| `containerd` | 1.6.22 | 低于我们 1.7 的门槛；1.6 上游已停止维护 |
| `runc` | 1.1.8 | |
| `moby-engine` | 25.0.7 | Docker 兼容引擎，依赖上面的 containerd |
| `docker-engine` | 18.09 | 更老 |
| `docker-compose` | 1.29.2 | Python 版 v1 |
| `cri-o` | 1.29.2 | 对应 K8s 1.29 系；CRI-O 按设计跟随 K8s minor，不适配 1.37（按其版本策略判断，未实测） |
| `cri-tools` | 1.29.0 | crictl |
| `iSulad` | 2.1.5 | 包名首字母大写；补丁列表含 CRI v1 启用、CRI 1.29 更新设计、systemd cgroup 驱动、cgroup v2、CDI |
| `kuasar` | 1.0.0 | iSula 体系的虚拟化/沙箱运行时（配 StratoVirt） |
| `isula-build` | 0.9.6 | 镜像构建工具 |
| `podman` / `skopeo` | 4.9.4 / 1.16.1 | |

- 没有 `dnf5`，没有 docker-ce 官方源（脚本拼的 `centos/$releasever` 在 25.09 上必然 404）。
- os-release 没有 `ID_LIKE`，`detect_distro` 现在直接拒绝（归 ROADMAP 第 7 项 ①，与本调研无关）。

## 3. 三个候选对比

| 维度 | A. 静态二进制 | B. 发行版 moby | C. iSula |
|---|---|---|---|
| 版本能否满足 K8s 1.37 | 能，自己选（2.x） | **不能**（containerd 1.6.22） | 待验证（iSulad 2.1.5 自称 CRI v1，与 kubelet 1.37 的兼容性没测过） |
| 包管理器管理 | 否，升级要自己写动作 | 是，`dnf update` | 是，`dnf update` |
| systemd 单元 / 配置 | 自己写 | 自带 | 自带 |
| 我们脚本的改动量 | **小**：只多一条「安装」路径；config.toml、`ctr`、`crictl`、certs.d、pause 预拉全部沿用 | 中：要加 moby 分支，且 K8s 线走不通 | **大**：整条 K8s 链要加第二条运行时分支（见 §4） |
| 其它国产发行版能否复用 | 能，装法与发行版无关 | 每个发行版包名、版本不同 | 只有 openEuler 系有 |
| 供应链 | 下载要配 SHA256 校验（接安全加固 S4） | 发行版签名 | 发行版签名 |
| 离线 | 要带压缩包 | 走仓库镜像 | 走仓库镜像 |
| 厂商支持 | 无 | 有 | 有（openEuler 原生） |

**初步倾向**：K8s 走 A（改动最小、所有发行版一套装法）；如果单位要求「必须用发行版支持的容器栈」，才考虑 C。
B 不适合 K8s，只适合「只要 Docker」的场景，而 K8s 不需要 Docker。

## 4. C（iSula）要接进我们工具链得改哪些地方

现在写死 containerd 的地方（改动量估算的依据）：

- kubeadm init / join 的 CRI socket（containerd 是默认值，iSulad 要显式指定）。
- `crictl` 的 endpoint 配置、`verify_containerd_cri` 探测的 socket。
- pause 镜像的配置位置与预拉方式（现在是 config.toml + `ctr`，iSulad 是 `daemon.json` + `isula`）。
- 镜像仓库加速、私服、自签 HTTPS（现在是 `certs.d/hosts.toml`）。
- 代理注入（现在是 containerd 的 systemd drop-in）。
- 离线镜像导入与预拉（现在走 `ctr`，iSulad 是 `isula`）。
- `mirror_cni_to_bin_dir` 读 config.toml 的 `bin_dir`。
- `containerd_version_ok` 的版本分档逻辑（针对 containerd 的 minor）。

## 5. 待验证清单

### C（iSula）

1. 装 `iSulad` + `cri-tools`，起服务，`crictl --runtime-endpoint unix:///var/run/isulad.sock version` 看 CRI 版本。
2. `crictl info` 看 cgroup 驱动（应为 systemd）、存储驱动、默认 sandbox 镜像配置。
3. 用私服里的 pause 镜像跑一个 sandbox（验证镜像拉取、仓库加速、自签配置）。
4. 把一台 openEuler 节点用 kubelet 1.37 加进现有集群，跑一个真实 Pod。
5. `isula load` 导入离线镜像包；`isula` 命令与 `docker` 命令的差异清单。
6. 上游对 K8s 版本的支持声明（gitee.com/openeuler/iSulad 文档）。
7. 其它国产发行版（麒麟、UOS）有没有 iSulad；没有的话 C 只对 openEuler 有效。

### A（静态二进制）

1. 钉哪个版本（containerd 2.x、runc、CNI 插件），各版本的 SHA256 从哪里取、国内镜像是否同步。
2. systemd 单元与 config.toml 能否与现有包安装路线完全一致（目标是只多一条安装路径）。
3. 在 openEuler / Alma / Fedora 上各装一次，跑通 `kubeadm init`。
4. 升级动作怎么做（现在的升级链假设 containerd 来自包管理器）。

### B（moby）

- 只需确认一件事：K8s 以外的场景（用户只要 Docker）值不值得在 openEuler 上支持；不值得就不做。

## 6. 相关文档

- 路线图：[ROADMAP.md](ROADMAP.md) 第 7 项（国产支持）
- 台账：[脚本升级日程与版本兼容台账.md](脚本升级日程与版本兼容台账.md)（2027-01-01 openEuler 真机核实）
- 安全加固 S4（供应链校验）：[2027-0101-todo.md](2027-0101-todo.md)
