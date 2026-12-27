# Kubernetes 版本升级与基本维护命令手册

**版本：v0.31**

> 适用场景：使用 kubeadm 部署的集群（控制平面 + Linux Worker 节点）  
> 包管理器：`apt`（Debian/Ubuntu）与 `dnf`（RHEL/CentOS/Fedora，含 DNF4/DNF5 差异）  
> 示例版本：补丁升级 `1.37.0 -> 1.37.2`；次版本升级 `1.37.x -> 1.38.2`  
> **说明**：示例版本号为流程示范用占位，并非当前真实发布版本；仓库里通常查不到这两个版本号。**apt 安装表达式以 `apt-cache madison kubeadm` 输出的完整版本串为准**，不要凭示例猜通配符。**执行 `kubeadm upgrade apply` 时必须使用完整 semver（如 `v1.38.2`），不能使用 `v1.38.x` 这类占位写法，否则会直接报错。**

**版本历史**

- v0.31：第九节 9.1 剩余项全部落地（脚本侧，2026-12-26 第二批）：新增 `upgrade-precheck`（cgroup v2/时间同步/containerd 按目标系列分档/CRI/CNI/版本偏差/目标镜像清单/pause 对齐；弃用 API 打提示人工对照）与 `repo-switch`（deb/rhel 两家族，复用 `k8s_repo` 只切源不装包）；`k8s-update` 加跨 minor 闸、`resolve_upgrade_target` 拒绝降级与跳 minor（装包之前）；`upgrade-node` 默认 drain（`--no-drain` 退出）+ 首控制面拒绝 + drain `--timeout=5m`（`do_drain` 同步）；`upgrade-control` 升级前自动备份 `/etc/kubernetes/pki`、etcd 快照带 `--pre-upgrade` 标记免轮转、装包后 `daemon-reload`、结尾按节点 Ready + kubelet 版本验收（不过按 `[STATUS] failed` 收尾）；单控制面 drain 打 CoreDNS 提示；去掉 `--allow-change-held-packages`；5.0.1 与 9.3 措辞同步。GUI 同步（2026-12-27）：`repo-switch` / `kops-upgrade-precheck` 两张步骤卡、升级区标题与排水复选框按新链路改写。手册化（2026-12-27）：5.1 步骤 4 展开 flannel 升级 runbook（重跑 `cni` / 手工改写两路线 + 验证块），4.3 新增 GUI 逐台编排顺序（六步序列表）。
- v0.30：按真机包清单与代码核对修正 v0.29：核实 Debian trixie `etcd-client` 只含 `etcdctl`（`etcdutl` 在 `etcd-server` 包里，且该包会带出宿主机 `etcd.service`、可能与静态 Pod etcd 抢 2379/2380），方式 A 只承担 `snapshot save`、校验改用容器内 `etcdutl`，第七节恢复工具段同步并把 `etcd-server` 路线加警告降为备选；5.0 cgroup v1 按官方页改为「1.35 起弃用、kubelet 默认拒启（`failCgroupV1: false` 可绕过）」、containerd 2.x 门槛注明出处层级；步骤 5 注释补「仅 etcdutl 3.6+ 支持」，删「不成对被拒」（官方未写此约束），方式 B 的 `crictl exec` 提示改为「限制来自 distroless 无 shell」；第九节按代码核对修正：删 AGENTS.md 引用（无此条）、epoch 缺口改写为「awk 正则匹配不上带 epoch 串、提前 no package found」，缺口表补 HA 两项（`etcd_pod()` 未限定本节点、恢复清单无分段），P0 增补 bats 用例要求（etcd 链路零用例）、repo-switch 限定本机、`containerd_version_ok` 标注生成物流程，9.3 推进方式改为「首控制面手工按 5.1、其余控制面 `upgrade-node --drain`」；5.3 措辞「dnf versionlock 方式」→「dnf 方式」。
- v0.29：5.0 前置检查写实 K8s 1.35+ 必须 cgroup v2（1.38 `FailCgroupV1` 默认 true）与 1.36+ containerd ≥2.0，并与《脚本升级日程与版本兼容台账》§6 P1 对齐；第三节方式 A 的 `snapshot status` 改为 `etcdutl`（etcd 3.6+ 已从 `etcdctl` 移除），方式 B 统一为 `etcdutl` 优先、容器 ID 取法改用 `sed -n '1p'` 且 `--state running` 小写；第七节步骤 5 的 `--bump-revision --mark-compacted` 由「出问题再追加」改为恢复时默认带，并写明两者必须成对；第八节 `kubectl convert` 措辞统一为「已从 kubectl 移除」；4.2 补 drain 后 `upgrade node` 失败时的 uncordon 提示；新增第九节「本仓库落地对应与实施顺序」（脚本/GUI 映射表、P0/P1 落地顺序、纯手工实施禁区）。
- v0.28：DNS 中断说明删去“拉镜像”（kubelet/containerd 拉镜像走宿主机 DNS，不受 CoreDNS 影响，受影响的是集群内 Service 域名的服务发现）；5.0.1 写明切源要在每个节点上执行（首控制面、其余控制面、Worker 都要切），避免只在首节点切源后其余节点装包时才发现找不到版本；步骤 8 路径 2 补“降级前先把源切回旧 minor（或临时保留两个源）”，做过 5.0.1 后源只指向新系列、旧版本装不到。
- v0.27：DNS 中断提示收窄适用范围（只有单节点集群才“无处重建”；有 Worker 时 CoreDNS 迁移到 Worker 重建，中断很短）；CoreDNS 位置表述改条件式（“若本节点上有 CoreDNS Pod”而非断言“CoreDNS 就在控制面节点”），4.1 drain 提示与 5.1 步骤 5 同步；第一节 versionlock 初始化代码块加引导语（只用 repo exclude 的机器跳过）；exclude 绕过参数说明改中性表述（本仓库机器本来就是 exclude 锁，不是小众偏好）；步骤 8 的 dnf 锁定命令限定适用机器（只用 exclude 的机器无需操作）；步骤 7 末尾补 CM/scheduler 重启确认提示（官方 etcd 页建议恢复后重启，通常因 leader lock 丢失已自行重启，看 AGE 判断、必要时 delete pod 重建）。
- v0.26：第一节 versionlock 说明改为明确分流（本仓库装机脚本装出的机器只有 repo exclude、未装插件，照抄 dnf 块时删掉 versionlock 行；插件提示只针对用 versionlock 锁定的机器；两种锁并存只是解锁要解两层，删除“不要叠加”的过强说法），第二节/第四节/第八节的插件提示同步加限定；删除不存在的 `versionlock remove` 子命令（对照 DNF4 插件文档确认子命令只有 add/exclude/list/delete/clear）；步骤 3 的 HA 时序说明改为“步骤 6 前两条命令在所有节点做完后再做健康检查、通过后才进步骤 7”，消除与步骤 6“暂不放回 apiserver”的冲突；步骤 6 混合状态说明的“尽快拉齐”改为“尽快结束混合状态”；步骤 7“按上面的说明”改为“按下面的说明”；4.2 步骤 2 kubelet 二进制表述改为不自相矛盾；第八节恢复步骤 7 汇总条目改为条件式；补单控制面 drain 驱逐 CoreDNS 的 DNS 中断提示；k8s-update 警告点名具体入口（setup-deb.sh / setup-rhel.sh 子命令、GUI「更新 K8s 组件」按钮）。
- v0.25：清理 v0.24 的残留与补漏：5.5 表与第八节“容器重启”说法与正文对齐；步骤 7 的 CM/scheduler 评估改为条件式（默认路径下 apiserver/CM/scheduler 均为升级后版本、彼此一致，无需处理）；步骤 8 路径 1 删除“apiserver 连旧 etcd 数据受偏差约束”的误述，只保留 ConfigMap/Node 记录旧版本、下次 apply 重走的提醒。5.0.1 补 deb822 源文件（kubernetes.sources）写法、dnf 示例补 gpgkey 同步修改、验证命令补 exclude 绕过旗标，并补“不要用装机脚本 k8s-update 代替切源”提示；4.1 其余控制平面 dnf 块补 DNF5 版本；`disable_excludes` 的 `*` 通配改为合法取值 `main`（无通配符写法）；恢复流程补 HA 时序（步骤 2/3 标注“在每个控制平面节点上执行”、所有节点完成步骤 2–3 后才可 restore、步骤 6 全部节点放回后再做健康检查）与容器退出等待上限；控制面 drain 补 CoreDNS emptyDir 提示；4.2 步骤 2 的 kubelet 二进制表述改为不断言写法；versionlock 说明改为可选锁定方式（官方 k8s 源自带 repo exclude，二者不要叠加）；备份口径统一（补丁建议、次版本必须）；docs/README.md 收录本文。
- v0.24：以 v0.22 完整内容为基线，只应用本轮 review 修正：第七节恢复时序改为“先移清单、等容器退出、再停 kubelet”；第五节补充“先切换软件包仓库”；DNF5 恢复 `--setopt=disable_excludes=kubernetes`，DNF4 使用 `--disableexcludes=kubernetes`；控制面升级补入 CNI 升级与 drain；etcdctl 命令补 `sudo`；更正 kubelet 重启作用的描述；Worker 顺序措辞与官方文档区分；修正 5.3 版本偏差矛盾；修正回退表述；删除 apt epoch“常带”断言；统一备份口径；补充 apt 失败后手动 hold 提醒；删除 `ls -ld /etc/kubernetes/tmp`。未删除 v0.22 的解释性注释、命令块和注意事项。
- v0.22：删除步骤 7 残留的 `[reference:6]`、`[reference:7]` 悬空标记；步骤 6 补充“放回的 etcd.yaml 是升级后清单、etcd 二进制与旧快照数据的混合状态”的说明与回退指引；6.5 清理命令前加“确认无需按第七节回退静态 Pod 清单”的提示，并注明升级前后未变化的组件不生成备份；第二节 apt 管道块补 `set -o pipefail`；恢复步骤 2 容器退出校验补充重试提示。
- v0.21：apt 安装表达式改为以 `apt-cache madison` 完整版本串为准并给出 epoch 示例；SSA 变更 apiVersion 的“官方确认”措辞降级为“需先在非生产环境验证”，补充 `kubectl replace` 的 `resourceVersion` 冲突提示；第七节步骤 8 区分“仅 etcd 回滚（包不降级）”与“同时降级软件包”两条路径，修正锁定逻辑；恢复步骤补入 controller-manager / scheduler 清单的回退评估；步骤 5 的 `--data-dir` 改用步骤 1 记录的变量；删除无条件的 `chown etcd:etcd`；4.2 步骤 1 措辞改为“报错后必须追加 `--delete-emptydir-data`”；补充 apiserver 版本偏差的实践限定；第二节加 `pipefail` 提示；方式 B 补充跨分区 `mv` 双倍磁盘占用提示。
- v0.20：4.1 步骤 3 的 apt 块第二段补回 `apt-get update`，保证整块命令可单独复制执行时索引不过期；4.2 取舍注释改为“kubeadm 的完整版本 ≥ 上次更新该节点时的 kubeadm 版本即可，不必严格同 minor”；4.3 起至第八节完整贴出。
- v0.19：4.1 步骤 3 其余控制平面命令块补充“重启时机原因同步骤 4”的回指；apt 块删除重复的第二次 `apt-get update`；apt/dnf 块在 `daemon-reload` 前各加 `kubelet --version` 验证；4.2 取舍注释按 kubeadm 实际规则改为“升级时所用 kubeadm 版本 ≥ 创建/上次更新该节点时的 kubeadm 版本，实践中通常与目标 kubelet 同 minor 即可”。
- v0.18：4.1 步骤 3 就地补全“其余控制平面节点（补丁升级 1.37.2）”的 apt/dnf 完整命令，避免读者从 5.2 换算版本；第一节 apt blockquote 补充“三包同升时三个一起 unhold，见 4.2 步骤 2”；4.2 取舍注释改为“同一 minor 版本、或高一个 minor”，与括号解释自洽；v0.17 历史条目的“第八节”措辞改为“第五至第八节完整贴出”。
- v0.17：第一节解锁示例的 `versionlock delete` 补 `2>/dev/null || true`，与全文升级片段统一；第七节路线 B 补充“执行前确认其余控制平面已移除、不会以旧数据重新加入”的提示；第五至第八节完整贴出。
- v0.16：第七节 etcd 恢复路径按 review 重写：强制 `--data-dir` 与权限修正；恢复参数必须从 `etcd.yaml` 现取并标注示例为占位；明确“先停 kubelet 再移清单、先恢复 etcd 再放回 apiserver”的时序；多控制平面给出路线 A（同快照各节点 restore）与路线 B（单成员 `--force-new-cluster` + `member add`）并推荐 A；恢复后重新锁定版本的具体命令；补充 `etcdutl` 包来源与统一使用 `etcdutl` 的说明。
- v0.15：4.2 步骤 2 取舍注释收紧为“kubeadm 与目标 kubelet 同一 minor 版本”的具体判据；第七节 etcd 恢复路径实质性补全。
- v0.14：第三节方式 B 补充 SELinux enforcing 环境下的 `restorecon`/`chcon` 提示；4.3 金丝雀第一步补充回指 4.2 步骤 1–4。
- v0.13：4.1 步骤 3 回指 5.2 措辞改为“操作序列同 5.2、版本一律用 1.37.2”；5.2 步骤 2 补充 `upgrade node` 在控制平面与 Worker 上行为不同的说明。
- v0.12：方式 B 命令块内就地加 `snapshot status` 的 3.6+ 注释；补充 `crictl exec` 只接受单条命令的提醒；5.1 步骤 3 HA 提示改为回指 4.1 步骤 3；5.2 步骤 2 合并说明“不需再执行 upgrade plan 或 upgrade apply，只跑 upgrade node”。
- v0.11：5.2 步骤 3 补充 kubelet 重启时机的回指（4.1 步骤 4）；方式 B 校验改为容器内 `etcdctl snapshot status`；etcd 静态 Pod 取法改为 `crictl pods --name etcd` + `crictl ps --pod <id>`；`kubectl drain` 示例补 `--timeout=5m`。
- v0.10：4.1 步骤 3 回指 5.2 时显式点出把 `1.38.2` 替换为 `1.37.2`；5.4 主命令补同款“字段结构兼容”限定并与兜底合并说明；方式 B 预检改为 `etcdctl version` 直接探测二进制；5.0 移除已弃用的 `kubectl convert`；开头补充“仓库通常查不到示例版本号”。
- v0.9：5.4 补充 server-side apply 兜底的字段结构兼容性限定；第二节及升级章节补充 versionlock 插件依赖提示；4.1/5.1 步骤 3 补充多控制平面 HA 负载均衡健康检查提示；第一节 dnf 块补充锁定面说明与 apt 对齐；5.3 回指 4.2 步骤 2 的 Worker 三包取舍说明；版本历史补记 DNF4 保留 `--disableexcludes=kubernetes` 为有意设计。
- v0.8：第五节统一改为具体示例 `1.38.2`，去掉会断行的行尾注释；4.1 步骤 3 增加指向 5.2 的说明；Worker 三包升级加取舍注释；5.0 每项前置检查补判据与处置方向；5.4 参考指引写得更明确；方式 B 补充文件名映射注释。
- v0.7：etcd 备份方式 B 重写，保留 crictl exec 作为备选；第五节增加 `v1.38.x` 必须替换 x 的警告；4.1 步骤 4 补充 kubelet 重启时机原因；`kubectl replace` 兜底改为 server-side apply；补丁/次版本容器重启差异区分；锁定原则在第一节强化。
- v0.6.1：恢复 v0.6 重构时被压缩的完整命令块，保留 v0.6 全部修正。
- v0.6：DNF5 统一改为 versionlock，移除 `--disableexcludes`/`--setopt=disable_excludes`；etcd 备份抽为通用小节；收紧 `--force` 语义；备份清理前增加确认步骤。
- v0.5：明确 `kubeadm upgrade apply` 只在第一个控制平面节点执行。
- v0.4：修正控制平面步骤 1 的 dnf 解锁面，只解锁 `kubeadm`。
- v0.3：控制平面 dnf 片段补全重新锁定；4.4 增加 `kubectl replace` 失败兜底。
- v0.2：补充补丁升级前 etcd 备份、versionlock 解锁步骤、金丝雀策略、PDB 提示、PKI 备份等。
- v0.1：初版。

---

## 一、版本锁定：为什么必须做

Kubernetes 组件之间存在严格的版本偏差策略：

- `kubelet` 不能比 `kube-apiserver` 新。
- `kubelet` 最多只能比 `kube-apiserver` 旧 3 个小版本。
- HA 集群中**最老与最新的 `kube-apiserver` 实例最多相差 1 个小版本**。这是官方允许的最大偏差；**升级窗口内应尽快把全部 apiserver 拉到同一版本**，不应长期维持偏差，因为偏差会缩小 kubelet、kube-proxy、kubectl 等其他组件的允许版本范围。

如果放任 `apt upgrade` / `dnf update` 自动升级，可能单独把 `kubelet` 推到更高版本，破坏版本一致性。因此，`kubeadm`、`kubelet`、`kubectl` 在非升级窗口应保持锁定。

**锁定原则（全文贯穿）：初始全锁，升级时只解锁本步骤要安装的包，装完立即重锁。** 下面各升级片段均严格遵循这一原则。

### apt（Debian/Ubuntu）

```bash
# 初始锁定（三个包一起锁是安全的）
sudo apt-mark hold kubeadm kubelet kubectl

# 查看锁定状态
apt-mark showhold
```

> 升级时**不需要**把三个包一起 unhold。按本步骤实际要安装的包单独 `apt-mark unhold`，装完立即 `hold`，具体见第四节。若本步骤确实要安装三个包（如 Worker 三包同升），则三个一起 unhold，见 4.2 步骤 2。
>
> **安装失败时的注意**：在 `unhold && install && hold` 的 `&&` 链中，如果 install 失败，命令会停在 unhold 状态，包不会被重新锁住。排查完安装问题后，**记得手动执行 `apt-mark hold kubeadm kubelet kubectl` 恢复锁定**。
>
> **apt 安装表达式的写法（重要）**：不要凭示例猜版本串。先 `apt-cache madison kubeadm` 看完整版本号，安装表达式以输出为准。如果输出带 `1:` epoch，则写成 `kubeadm='1:1.37.2-*'` 或精确版本；如果输出是 `1.37.2-1.1` 这种不带 epoch 的形式，使用 `kubeadm='1.37.2-*'`。**下面所有 apt 块中的版本表达式均为示例，请以 `apt-cache madison` 输出为准替换。**

### dnf（RHEL/CentOS/Fedora）

dnf 有两种常见锁定方式，全文按下面的分流执行：

- **repo `exclude=`**：官方 k8s 仓库自带（repo 段 `exclude=kubelet kubeadm kubectl`），**本仓库装机脚本装出来的机器就是这种**，且未安装 versionlock 插件。这类机器照抄全文 dnf 块时，**删掉 `versionlock delete` / `versionlock add` 行**，只保留安装行（带 exclude 绕过参数）；exclude 本身就是锁，装完无需额外“重锁”操作。
- **versionlock 插件**（DNF4 `python3-dnf-plugin-versionlock`，DNF5 `dnf5-plugin-versionlock`）：独立于 repo exclude 的另一种锁。只有用这种方式锁定的机器才需要执行全文的 `versionlock` 行，相关插件提示也只针对这类机器。

两种锁并存没有危害，只是解锁时要各解一层；选一种并保持一致即可。

**采用 versionlock 的机器按下面初始化；只用 repo `exclude=` 锁定的机器跳过这两个块。**

**DNF4 环境：**

```bash
sudo dnf install -y python3-dnf-plugin-versionlock
sudo dnf versionlock add kubeadm kubelet kubectl
sudo dnf versionlock list
# 解锁用 delete（对照 DNF4 插件文档，子命令只有 add/exclude/list/delete/clear，没有 remove）
sudo dnf versionlock delete kubeadm kubelet kubectl 2>/dev/null || true
```

**DNF5 环境：**

```bash
sudo dnf install -y dnf5-plugin-versionlock
sudo dnf versionlock add kubeadm kubelet kubectl
sudo dnf versionlock list
sudo dnf versionlock delete kubeadm kubelet kubectl 2>/dev/null || true
```

> 原则：**解锁面应与本步骤安装面一致**，只解锁本次要装的包，装完立即重新锁定。以下各 dnf 升级片段均以 versionlock 方式给出，并在安装行按 DNF 版本附带 exclude 绕过参数；**只用 repo `exclude=` 锁定的机器（含本仓库装机脚本装出的机器）跳过全部 `versionlock` 行**。
>
> **versionlock 命令要求对应插件已安装**（仅用 versionlock 锁定的机器适用）：DNF4 为 `python3-dnf-plugin-versionlock`，DNF5 为 `dnf5-plugin-versionlock`。未安装时 `versionlock delete/add` 会失败，且可能被 `|| true` 吞掉，造成“以为锁着、实际没锁”的假象。
>
> **exclude 的绕过参数写法**（exclude 可写在 `/etc/dnf/dnf.conf` 的 `[main]` 段或 `[kubernetes]` repo 段；本仓库装机脚本写在 repo 段）：exclude 写在名为 `kubernetes` 的仓库段时，DNF4 用 `--disableexcludes=kubernetes`、DNF5 用 `--setopt=disable_excludes=kubernetes` 临时覆盖；exclude 写在 `[main]` 全局段时，改用 DNF4 `--disableexcludes=main` / DNF5 `--setopt=disable_excludes=main`，或临时移除 exclude 行。这两个参数只接受 `all`、`main` 或仓库 ID，**没有通配符写法**。

---

## 二、查看可用版本

### apt

```bash
# 建议在脚本块开头加 set -o pipefail，否则管道退出码只取 grep，
# apt 自身失败会被掩盖。grep 无输出 ≠ 命令成功。
set -o pipefail

sudo apt update
apt-cache madison kubeadm | grep '1.37'
```

> **看完整版本串**：`apt-cache madison` 输出的第二列是完整版本号。如果看到 `1:1.37.2-00`，后续安装表达式要带 `1:`；如果看到 `1.37.2-1.1`，使用 `kubeadm='1.37.2-*'` 即可。以实际输出为准。

### dnf（DNF4）

```bash
# 建议在脚本块开头加 set -o pipefail，否则管道退出码只取 grep，
# dnf 自身失败会被掩盖。grep 无输出 ≠ 命令成功。
set -o pipefail

# 用 versionlock 锁定的机器需已安装插件（python3-dnf-plugin-versionlock）；
# 只用 repo exclude 锁定的机器删掉下面 versionlock delete/add 两行
sudo dnf versionlock delete kubeadm 2>/dev/null || true
sudo dnf list --showduplicates kubeadm --disableexcludes=kubernetes | grep '1.37'
sudo dnf versionlock add kubeadm
```

> `--disableexcludes=kubernetes` 只禁用名为 `kubernetes` 的仓库上的 exclude。如果 exclude 写在 `[main]` 全局段，或仓库名不是 `kubernetes`（用 `dnf repolist` 确认），该参数不生效；此时改用 `--disableexcludes=main`（DNF4）/ `--setopt=disable_excludes=main`（DNF5），或在查版本时临时移除全局 exclude。

### dnf（DNF5）

```bash
set -o pipefail

# 用 versionlock 锁定的机器需已安装插件（dnf5-plugin-versionlock）；
# 只用 repo exclude 锁定的机器删掉下面 versionlock delete/add 两行
sudo dnf versionlock delete kubeadm 2>/dev/null || true
sudo dnf list --showduplicates kubeadm --setopt=disable_excludes=kubernetes | grep '1.37'
sudo dnf versionlock add kubeadm
```

> DNF5 使用 `--setopt=disable_excludes=kubernetes` 临时禁用名为 `kubernetes` 的仓库上的 exclude。如果 exclude 写在 `[main]` 全局段，使用 `--setopt=disable_excludes=main` 或临时移除 exclude 行。

---

## 三、通用：升级前备份 etcd

**补丁升级建议执行，次版本升级必须执行**（口径与 5.5 速查表一致）。第七节的手动回滚路径依赖这份备份。成本很低、收益很高，不要跳过。

kubeadm 集群中的 etcd 通常以静态 Pod 运行，宿主机上**默认没有 `etcdctl`**。根据你的环境选择一种方式：

### 方式 A：宿主机 `etcdctl snapshot save`（推荐；校验用容器内 `etcdutl`）

```bash
# 如未安装（注意：Debian 的 etcd-client 与 RHEL 的 etcd 包都只含 etcdctl，不含 etcdutl）：
#   Debian/Ubuntu: sudo apt-get install -y etcd-client
#   RHEL/CentOS/Fedora: sudo dnf install -y etcd   # 基础仓库不一定有，可能需要 EPEL

sudo mkdir -p /var/backups/etcd
SNAPSHOT=/var/backups/etcd/etcd-$(date +%F-%H%M).db

sudo ETCDCTL_API=3 etcdctl snapshot save "$SNAPSHOT" \
  --endpoints=https://127.0.0.1:2379 \
  --cacert=/etc/kubernetes/pki/etcd/ca.crt \
  --cert=/etc/kubernetes/pki/etcd/server.crt \
  --key=/etc/kubernetes/pki/etcd/server.key

# 校验不要用宿主机 etcdctl：etcd 3.6+ 已把 snapshot status 从 etcdctl 移除，
# 而 etcd-client/etcd 包不带 etcdutl。用容器内 etcdutl（etcd 镜像自带，3.6 默认）。
# 取 Pod/容器 ID 的完整流程见方式 B：
sudo crictl exec <etcd容器ID> etcdutl snapshot status "$SNAPSHOT" --write-out=table
```

> **包来源的坑（已核对 Debian trixie 包清单）**：`etcd-client` 只装 `/usr/bin/etcdctl`；`etcdutl` 在 `etcd-server` 包里——而 `etcd-server` 会同时装上宿主机 `etcd.service`（可能开机自启、与静态 Pod etcd 抢 2379/2380），**控制面节点不要装它**。`snapshot save` 在 etcd 3.6 仍由 `etcdctl` 承担，所以方式 A 的 save 可用；校验（status）和恢复（restore）一律用容器内 `etcdutl`，或从 etcd 官方 release 下载匹配版本二进制。恢复场景容器已停、`crictl exec` 不可用时，可 `sudo ctr -n k8s.io images mount <etcd镜像> <目录>` 从镜像层里取 `etcdutl`（`scripts/k8s-ops.sh` 的 etcd-restore 即此做法）。`server.key` 是 root 0600，命令加 `sudo`。安装的 etcdctl 版本应尽量与集群内 etcd 版本匹配。如果宿主机不便安装软件，直接用方式 B。

### 方式 B：通过 `crictl exec` 进入 etcd 静态 Pod（仅当镜像内含 `etcdctl` 时可用）

**注意**：近期 kubeadm 拉取的 etcd 镜像可能是 distroless 构建，**不一定包含 `etcdctl`**，也可能没有 `/bin/sh` 或 `which`。因此**不要用 `which etcdctl` 做预检**（`which` 自身可能不存在），而是直接用二进制本身探活。校验也在**容器内**完成，整个流程不依赖宿主机安装 etcd 套件。

> **distroless 镜像没有 shell**：不要写成 `crictl exec ... "sh -c '... && ...'"` 之类的组合——`crictl exec` 本身能执行 `sh -c`，限制来自镜像：distroless 里没有 shell，`&&` / `||` 串多条会失败。本节的 `|| echo ...` 是**宿主机 shell** 解析的，不是容器内解析，因此安全。

```bash
# 用 crictl pods 拿 Pod ID 更稳（crictl ps --name 的正则支持因版本而异，不保证 ^...$ 锚定）
sudo crictl pods --name etcd --namespace kube-system

# 从上面输出取 Pod ID（确认是 kube-system 下的 etcd 静态 Pod，而非其他名字含 etcd 的容器）
ETCD_POD_ID=<上一步输出中的 etcd Pod ID>

# 再取该 Pod 下的容器 ID（--state 用小写 running；sed -n '1p' 读完全部输入，
# 避免 set -o pipefail 下 head -n1 提前退出触发 141/SIGPIPE）
ETCD_CONTAINER_ID=$(sudo crictl ps --pod "$ETCD_POD_ID" --state running -q | sed -n '1p')

# 直接用 etcdctl 自身探活，不依赖 /bin/sh 或 which
sudo crictl exec "$ETCD_CONTAINER_ID" etcdctl version || echo "镜像不含 etcdctl，请改用方式 A"

# 容器内先用固定文件名写入 etcd 数据目录（hostPath 挂载）
# 随后从宿主机 mv 到带时间戳的备份变量 SNAPSHOT_B，避免 /var/lib/etcd 中残留备份文件
# 注意：如果 /var/lib/etcd 与 /var/backups/etcd 跨分区，mv 是 copy+unlink，
# 大快照会瞬时占用双倍磁盘。mv 前先用 df -h 确认两个目录所在分区有足够剩余空间；
# 如果容器有挂载到备份目录的 hostPath，可直接 snapshot save 到该目录，避免二次复制。
SNAPSHOT_B=/var/backups/etcd/etcd-$(date +%F-%H%M).db

sudo crictl exec "$ETCD_CONTAINER_ID" etcdctl snapshot save /var/lib/etcd/etcd-backup.db \
  --endpoints=https://127.0.0.1:2379 \
  --cacert=/etc/kubernetes/pki/etcd/ca.crt \
  --cert=/etc/kubernetes/pki/etcd/server.crt \
  --key=/etc/kubernetes/pki/etcd/server.key

# 在 mv 之前，容器内校验刚保存的快照（不依赖宿主机 etcdutl/etcdctl）
# etcd 3.6+ 优先用 etcdutl；老镜像若不含 etcdutl，再退回 etcdctl snapshot status
sudo crictl exec "$ETCD_CONTAINER_ID" etcdutl snapshot status /var/lib/etcd/etcd-backup.db --write-out=table || \
  sudo crictl exec "$ETCD_CONTAINER_ID" etcdctl snapshot status /var/lib/etcd/etcd-backup.db --write-out=table

# 将快照从 /var/lib/etcd 移到备份目录，不要留在 etcd 数据目录中
sudo mkdir -p /var/backups/etcd
sudo mv /var/lib/etcd/etcd-backup.db "$SNAPSHOT_B"

# SELinux enforcing 环境（RHEL/CentOS）：mv 后修正文件上下文，
# 避免后续用其他服务/容器读取该快照时权限不足
# sudo restorecon -v "$SNAPSHOT_B"     # 或：sudo chcon -t var_backups_t "$SNAPSHOT_B"
```

> **重要**：快照文件不要留在 `/var/lib/etcd`。该目录是 etcd 数据目录，清理或重建时可能连带删除备份。务必 `mv` 到 `/var/backups/etcd` 等独立位置。
>
> **跨分区 mv 的磁盘占用**：`/var/lib/etcd` 与 `/var/backups/etcd` 如果不在同一分区，`mv` 会退化为 copy+unlink，大快照（数百 MB 到 GB 级）在执行期间会瞬时占用双倍空间。`mv` 前先用 `df -h` 确认备份目录所在分区有足够余量；如果容器有挂载到备份目录的 hostPath，直接 `snapshot save` 到备份目录更稳妥，可避免二次复制。
>
> **SELinux 上下文**：在 RHEL/CentOS 的 SELinux enforcing 环境中，etcd 进程在 `/var/lib/etcd` 内创建的文件带有 `etcd_var_lib_t` 上下文。`mv` 到 `/var/backups/etcd` 时，同分区 rename 会保留原上下文、跨分区 copy+unlink 会继承目标目录的上下文。无论哪种情况，都可能出现“备份文件已就位，但后续读取受 SELinux 拒绝”的问题。**建议 `mv` 后执行 `sudo restorecon -v "$SNAPSHOT_B"` 让策略自动修正上下文；如 SELinux 策略未覆盖该路径，可用 `sudo chcon -t var_backups_t "$SNAPSHOT_B"` 手工修正。** 不确定时，先 `ls -Z "$SNAPSHOT_B"` 看上下文，再决定是否处理。
>
> **取容器 ID 的注意事项**：`crictl ps --name` 的正则匹配行为在不同 `crictl` 版本中不一致，`^etcd$` 锚定不保证生效。先 `crictl pods --name etcd --namespace kube-system` 确认 Pod，再 `crictl ps --pod <PodID>` 取容器，可避免误选名字含 etcd 的其他容器。
>
> **校验命令的可用性**：etcd 3.6+ 已把 `snapshot status` 从 `etcdctl` 移到 `etcdutl`，所以命令块优先试 `etcdutl`、失败再退回 `etcdctl`；两者都不依赖宿主机安装 etcd 套件。若镜像两者都不含，只能跳过容器内校验，回到方式 A 在宿主机用 `etcdutl` 校验。

以上示例针对 kubeadm **内置 etcd**。如果使用外部 etcd，请按实际 endpoints 与证书路径调整。

---

## 四、补丁版本升级：1.37.0 -> 1.37.2

补丁升级只包含错误修复和安全补丁，不引入 API 变更。核心流程：

> **备份 etcd（见第三节）→ 解除锁定 → 逐个控制平面升级 → 逐个 Worker 排空升级 → 重新锁定**

> **versionlock 依赖提示（仅 versionlock 锁定的机器适用）**：本节及后续章节的 dnf 片段包含 `versionlock` 行。用 versionlock 锁定的机器执行前请确认插件已安装（DNF4：`python3-dnf-plugin-versionlock`；DNF5：`dnf5-plugin-versionlock`）；只用 repo `exclude=` 锁定的机器（含本仓库装机脚本装出的机器）跳过这些行，见第一节的分流说明。

> **apt 版本表达式提示**：本节及后续 apt 块中的 `kubeadm='1.37.2-*'` 等写法是**示例**。实际执行前先用 `apt-cache madison kubeadm` 看完整版本串；如果带 `1:` epoch，改为 `kubeadm='1:1.37.2-*'` 或精确版本。

### 4.1 控制平面节点（逐个执行）

#### 步骤 1：升级 kubeadm

apt（版本表达式以 `apt-cache madison` 输出为准）：

```bash
# 示例：如果 madison 输出带 1: epoch，用 kubeadm='1:1.37.2-*'
sudo apt-mark unhold kubeadm && \
sudo apt-get update && \
sudo apt-get install -y kubeadm='1.37.2-*' && \
sudo apt-mark hold kubeadm
```

dnf（DNF4 / DNF5 分别给出安装参数）：

```bash
# DNF4
sudo dnf versionlock delete kubeadm 2>/dev/null || true
sudo dnf install -y kubeadm-'1.37.2-*' --disableexcludes=kubernetes
sudo dnf versionlock add kubeadm

# DNF5
sudo dnf versionlock delete kubeadm 2>/dev/null || true
sudo dnf install -y kubeadm-'1.37.2-*' --setopt=disable_excludes=kubernetes
sudo dnf versionlock add kubeadm
```

验证：

```bash
kubeadm version
```

#### 步骤 2：查看升级计划

```bash
sudo kubeadm upgrade plan
```

#### 步骤 3：执行控制平面升级（仅第一个控制平面节点）

```bash
sudo kubeadm upgrade apply v1.37.2
```

看到 `[upgrade/successful] SUCCESS!` 表示该节点升级成功。

**其余控制平面节点**：升级 kubeadm 包后执行 `sudo kubeadm upgrade node`，**不要**再次执行 `upgrade apply`。其操作序列同 5.2（升 kubeadm → `kubeadm upgrade node` → drain → 升 kubelet/kubectl 并重启 kubelet → uncordon），**版本一律用 `1.37.2`**。为避免版本换算，下面直接给出补丁升级场景的就地命令。

**其余控制平面节点（补丁升级 1.37.2）— apt：**

```bash
# 其余控制平面节点（补丁升级 1.37.2）：不要执行 upgrade apply
# 版本表达式以 apt-cache madison 输出为准（可能带 1: epoch）
sudo apt-mark unhold kubeadm && \
sudo apt-get update && \
sudo apt-get install -y kubeadm='1.37.2-*' && \
sudo apt-mark hold kubeadm
sudo kubeadm upgrade node
kubectl drain <本节点名> --ignore-daemonsets --timeout=5m
sudo apt-mark unhold kubelet kubectl && \
sudo apt-get update && \
sudo apt-get install -y kubelet='1.37.2-*' kubectl='1.37.2-*' && \
sudo apt-mark hold kubelet kubectl
kubelet --version
sudo systemctl daemon-reload
sudo systemctl restart kubelet
kubectl uncordon <本节点名>
```

**其余控制平面节点（补丁升级 1.37.2）— dnf：**

```bash
# 其余控制平面节点（补丁升级 1.37.2）：不要执行 upgrade apply

# DNF4
sudo dnf versionlock delete kubeadm 2>/dev/null || true
sudo dnf install -y kubeadm-'1.37.2-*' --disableexcludes=kubernetes
sudo dnf versionlock add kubeadm
sudo kubeadm upgrade node
kubectl drain <本节点名> --ignore-daemonsets --timeout=5m
sudo dnf versionlock delete kubelet kubectl 2>/dev/null || true
sudo dnf install -y kubelet-'1.37.2-*' kubectl-'1.37.2-*' --disableexcludes=kubernetes
sudo dnf versionlock add kubelet kubectl
kubelet --version
sudo systemctl daemon-reload
sudo systemctl restart kubelet
kubectl uncordon <本节点名>

# DNF5
sudo dnf versionlock delete kubeadm 2>/dev/null || true
sudo dnf install -y kubeadm-'1.37.2-*' --setopt=disable_excludes=kubernetes
sudo dnf versionlock add kubeadm
sudo kubeadm upgrade node
kubectl drain <本节点名> --ignore-daemonsets --timeout=5m
sudo dnf versionlock delete kubelet kubectl 2>/dev/null || true
sudo dnf install -y kubelet-'1.37.2-*' kubectl-'1.37.2-*' --setopt=disable_excludes=kubernetes
sudo dnf versionlock add kubelet kubectl
kubelet --version
sudo systemctl daemon-reload
sudo systemctl restart kubelet
kubectl uncordon <本节点名>
```

> **控制平面升级要 drain**：官方要求在升级控制面 kubelet 之前 drain 节点，因为控制面上可能运行 CoreDNS 等关键负载。补丁升级同样建议执行。上面的其余控制平面命令块已包含 drain/uncordon；第一个控制平面节点在步骤 3 之后、步骤 4 之前执行 `kubectl drain <本节点名> --ignore-daemonsets --timeout=5m`，步骤 4 之后 `kubectl uncordon <本节点名>`。
>
> **控制面 drain 的 emptyDir 坑**：CoreDNS 带 emptyDir，若本节点上正跑着 CoreDNS Pod（单控制面集群里它通常就落在控制面节点，但不保证），`--ignore-daemonsets` 的第一条 drain 会直接失败。与 4.2 步骤 1 的 Worker 场景一样，报错后追加 `--delete-emptydir-data` 重试（CoreDNS 的 emptyDir 数据可重建，通常可接受）。
>
> **drain 控制面会短暂中断集群内 DNS**：有 Worker 时 CoreDNS 会在 Worker 上重建，只有切换瞬间的短暂中断；**单节点集群（没有 Worker）时 CoreDNS 被驱逐后无处重建**，到步骤 4 `uncordon` 之前集群内 DNS 不可用，集群内通过 Service 域名的服务发现会失败（宿主机拉镜像走的是宿主机 DNS，不受影响）。这是预期现象，完成升级、恢复调度后自动恢复。

> **关于重启 kubelet 的作用**：静态 Pod 清单被 `upgrade node` 更新后，**运行中的 kubelet 会感知到清单变化并自动重建容器**，不需要“靠 restart kubelet 触发重建”。重启 kubelet 是为了让**新安装的 kubelet 二进制**生效。先升级控制面再升级 kubelet 的真正原因是**版本偏差**：kubelet 不能比 apiserver 新。

> 从 1.28 起，kubeadm 会等待所有控制平面实例升级完成后，才升级 CoreDNS、kube-proxy 等附加组件。

> **多控制平面 HA 额外校验**：`upgrade apply` 只在第一个控制平面节点执行，此时其余控制平面仍是旧版本，集群对外仍应可用。但前提是负载均衡（如 LB/keepalived）对其他旧版本 `kube-apiserver` 的健康检查仍然通过。升级第一个控制平面期间，请确认 LB 后端健康检查状态正常，避免因健康检查异常导致流量只打到正在升级的节点，造成短暂全站不可用。

#### 步骤 4：升级该节点的 kubelet 和 kubectl，并重启 kubelet

先排空本节点（如果步骤 3 后尚未执行）：

```bash
kubectl drain <本节点名> --ignore-daemonsets --timeout=5m
# 若因 emptyDir 报错（单控制面集群常见：CoreDNS 带 emptyDir），追加 --delete-emptydir-data 重试：
# kubectl drain <本节点名> --ignore-daemonsets --delete-emptydir-data --timeout=5m
```

apt：

```bash
sudo apt-mark unhold kubelet kubectl && \
sudo apt-get update && \
sudo apt-get install -y kubelet='1.37.2-*' kubectl='1.37.2-*' && \
sudo apt-mark hold kubelet kubectl
```

dnf（DNF4 / DNF5 分别给出安装参数）：

```bash
# DNF4
sudo dnf versionlock delete kubelet kubectl 2>/dev/null || true
sudo dnf install -y kubelet-'1.37.2-*' kubectl-'1.37.2-*' --disableexcludes=kubernetes
sudo dnf versionlock add kubelet kubectl

# DNF5
sudo dnf versionlock delete kubelet kubectl 2>/dev/null || true
sudo dnf install -y kubelet-'1.37.2-*' kubectl-'1.37.2-*' --setopt=disable_excludes=kubernetes
sudo dnf versionlock add kubelet kubectl
```

```bash
kubelet --version
sudo systemctl daemon-reload
sudo systemctl restart kubelet
kubectl uncordon <本节点名>
```

> **kubelet 不能比 apiserver 新**：这是版本偏差策略的硬约束。控制平面先升完，kubelet 后升，顺序不能颠倒。重启 kubelet 只是让新二进制生效，**重启 kubelet 本身不会重启任何 Pod**；Pod 重建是因为控制面清单变化导致 spec hash 变化。

### 4.2 Worker 节点（逐个执行）

**注意**：本手册采用的顺序是“**先 drain，再升级三包，然后 `upgrade node`，最后重启 kubelet**”。官方文档的顺序是“升级 kubeadm/kubectl → `upgrade node` → **drain** → 升级 kubelet → 重启 → uncordon”。两种顺序都可工作；本文档的顺序是为了与 drain 先行的运维习惯一致，**不是“与官方文档完全一致”**。采用本手册顺序时若 `kubeadm upgrade node` 失败，节点会停在 cordoned 状态，排查修复后需显式 `kubectl uncordon <节点名>`（或排障完成再续跑），不要以为 drain 会自动撤销。

#### 步骤 1：在控制平面节点排空 Worker

```bash
kubectl drain <worker-node-name> --ignore-daemonsets --timeout=5m
```

如果节点上有使用 `emptyDir` 的 Pod，**第一条 drain 会直接失败**（报错提示不能驱逐使用 emptyDir 的 Pod）。此时**必须**追加 `--delete-emptydir-data` 重试；该参数会删除 Pod 的 emptyDir 数据，仅在你确认可丢弃时使用：

```bash
kubectl drain <worker-node-name> --ignore-daemonsets --delete-emptydir-data --timeout=5m
```

> **PDB 提示**：`kubectl drain` 使用 Eviction API，会遵守 PodDisruptionBudget。`--timeout=5m` 让“被 PDB 卡住”在 5 分钟后显式失败，而不是无限挂起。如果 drain 超时，先用 `kubectl get pdb -A` 检查是否有 PDB 阻塞。确认业务可接受后，才考虑 `--force` 或 `--disable-eviction` 等绕过手段；这些参数会直接删除 Pod/忽略 PDB，风险较高，生产环境需谨慎评估。

#### 步骤 2：在 Worker 节点升级 kubeadm、kubelet、kubectl 到同一目标版本

apt（版本表达式以 `apt-cache madison` 输出为准）：

```bash
sudo apt-mark unhold kubeadm kubelet kubectl && \
sudo apt-get update && \
sudo apt-get install -y kubeadm='1.37.2-*' kubelet='1.37.2-*' kubectl='1.37.2-*' && \
sudo apt-mark hold kubeadm kubelet kubectl
```

dnf（DNF4 / DNF5 分别给出安装参数）：

```bash
# DNF4
sudo dnf versionlock delete kubeadm kubelet kubectl 2>/dev/null || true
sudo dnf install -y kubeadm-'1.37.2-*' kubelet-'1.37.2-*' kubectl-'1.37.2-*' --disableexcludes=kubernetes
sudo dnf versionlock add kubeadm kubelet kubectl

# DNF5
sudo dnf versionlock delete kubeadm kubelet kubectl 2>/dev/null || true
sudo dnf install -y kubeadm-'1.37.2-*' kubelet-'1.37.2-*' kubectl-'1.37.2-*' --setopt=disable_excludes=kubernetes
sudo dnf versionlock add kubeadm kubelet kubectl
```

> **官方推荐 kubelet 与 kubeadm 版本一致**。现版官方文档把升级 kubeadm 作为 Worker 的常规步骤，并建议两者匹配。本手册三包一起升与此一致。如果只升 `kubelet` 和 `kubectl`，前提是节点上现有 `kubeadm` 满足：**升级时所用 kubeadm 版本 ≥ 创建/上次更新该节点时的 kubeadm 版本**。完整版本不低于上次更新该节点时的版本即可，不必严格同 minor；实践中通常与目标 kubelet 同 minor 即可。这与第一节的 kubelet-apiserver 偏差规则是两套不同的约束。

> 装包会把新二进制写到磁盘；运行中的 kubelet 是否已切换取决于包脚本是否自动重启，步骤 4 的显式 `restart kubelet` 保证最终生效。`kubeadm upgrade node` 读的是磁盘上的新 kubeadm，因此可以在重启 kubelet 之前安全执行。

#### 步骤 3：更新 Worker 节点 kubelet 配置

```bash
sudo kubeadm upgrade node
```

#### 步骤 4：重启 kubelet 并恢复调度

```bash
kubelet --version
sudo systemctl daemon-reload
sudo systemctl restart kubelet
kubectl uncordon <worker-node-name>
```

验证：

```bash
kubectl get nodes
```

确认该节点 `Ready` 且版本已更新，再升级下一个 Worker。

### 4.3 推进节奏：金丝雀 + 逐批

不要一次性批量升级所有 Worker。推荐节奏：

1. **先选 1 个非关键 Worker 做金丝雀**，完成 drain → 升级 → uncordon 全流程（drain / 升级 / uncordon 的具体命令见 4.2 步骤 1–4）。
2. 金丝雀验证通过后，再按批次推进（例如每次 1–3 个节点），批与批之间保留观察窗口。
3. **每批验证点**：
   - `kubectl get nodes`：所有节点 `Ready`，版本符合预期且一致。
   - 被驱逐的 Pod 已在其他节点重建并 `Ready`。
   - `journalctl -xeu kubelet` 无持续错误。
   - CoreDNS、Ingress、监控等系统组件 Pod 正常。
   - 关键业务接口/探针抽检正常。

#### GUI 逐台编排顺序（脚本侧 9.2 落地后的标准序列）

GUI 把升级步骤刻意设为**单步执行**（保留人工检查点），逐台编排就是按下面的序列重复下发；每一步的收尾看终端/任务日志里的 `[STATUS]` 行与验收输出（`acceptance: <node> Ready, kubelet vX.Y.Z`），**`[STATUS] failed` 的机器停下来查，不要推进下一台**：

| 序 | 对谁 | GUI 动作（卡片） | 内部做什么 | 通过标志 |
|---|---|---|---|---|
| 1 | **每个节点**（含 Worker） | 向导「切 K8s 软件源到目标系列」`repo-switch -k <目标>` | 改本机 kubernetes 源文件 + 刷新索引，不动包 | `[STATUS] changed` |
| 2 | **每个节点** | 管理页「升级前置检查 (只读)」`upgrade-precheck -k <目标>` | cgroup v2 / containerd 分档 / CRI / CNI / 版本偏差 / 目标镜像清单 | `[STATUS] ok`；failed 按提示修环境后重跑 |
| 3 | **仅第一个控制平面**（4.1 判定） | 管理页「升级控制面 (仅首节点)」`upgrade-control -k <目标> -y` | pki 备份 → etcd 快照（pre-upgrade 标记）→ plan → 装 kubeadm → apply → drain(5m) → 装 kubelet → daemon-reload + 重启 → uncordon → 验收 | `[STATUS] changed` + `acceptance: … Ready`；中途失败会打印 uncordon 提醒，按 5.1 手工续 |
| 4 | 其余控制面，**逐台**（上一台验收完再下一台） | 管理页 worker 区「升级本节点」`upgrade-node -k <目标> -y` | 默认 drain(5m) → upgrade node → 装 kubelet/kubectl → daemon-reload + 重启 → 恢复调度 → 验收 | 同上；首控制面上跑会被拒绝 |
| 5 | Worker：金丝雀 1 台 → 按批次 | 同上（单节点集群勾「不排水本机」） | 同上 | 每批做一次本节开头的「每批验证点」 |
| 6 | 仅首控制面、apply 之后一次 | 向导「安装 CNI」重跑（5.1 步骤 4 的 flannel runbook） | 重新下载+改写+apply flannel 清单 | rollout complete + 测试 Pod 网络抽检 |

补充说明：

- 步骤 1/2 是只读或低危动作，可在**批量页**勾选多台机器一次下发（GUI 步骤批量的既有能力）；步骤 3–5 保持单台单步，人工确认后再推下一台。
- 跨 minor 时 `k8s-update`（「更新 K8s 组件」卡片）会被脚本拒绝——它只用于系列内补丁，别排进这个序列。
- 单控制面集群：步骤 3 的 drain 会让 CoreDNS 跟着搬走，集群 DNS 中断到 uncordon 为止（脚本会打 `[WARN]`，属预期）；单节点集群步骤 5 勾「不排水本机」。
- 中断续推：任何一台在 drain 后失败，重跑对应卡片前先确认节点状态（`kubectl get nodes`，Cordoned 则先手工 uncordon 或修好 PDB 后重跑，脚本 drain 成功后会继续走完剩余步骤）。

---

## 五、次版本升级：1.37.x -> 1.38.2

> **⚠️ 重要**：本节示例使用 `1.38.2` / `v1.38.2`。请把它们替换为你的实际目标补丁版本。`kubeadm upgrade apply` 要求完整 semver（如 `v1.38.2`），**不能使用 `v1.38.x` 这类占位写法**，否则会直接报错。apt 版本表达式以 `apt-cache madison` 输出为准。

次版本升级会引入新功能、弃用或移除 API，并可能改变默认行为。注意：

- 必须阅读目标版本 Release Notes。
- 不能跳过次版本，例如 1.37 不能直接升级到 1.39。
- 建议升级到目标次版本的最新补丁版本，而不是 `.0`。
- 升级前备份 etcd（见第三节）。

### 5.0 升级前置环境兼容检查（建议）

实际升级中最常见的翻车点往往不是命令敲错，而是前置条件未核对。次版本升级前建议逐项确认：

- **容器运行时版本**：containerd / CRI-O 版本是否满足目标 Kubernetes 版本的兼容要求。**上游对 containerd 1.x 的支持只到 K8s 1.35**（官方 "Container runtimes" 页未列最低版本号；1.36 起各发行版兼容矩阵均列 containerd 2.x）。本仓库 `containerd_version_ok` 已按档校验：基础门槛 ≥1.7，kubeadm ≥1.36 在场时直接拒绝 1.x 并提示要求 2.x（`CONTAINERD_REQ_DESC` 带出），放行的 1.x 打 EOL `[warn]`；老发行版自带或 docker-ce 源装出的 1.7.x 不能直接用于 1.37/1.38。
  - 判断：`containerd --version`；查 Kubernetes 官方 "Container runtimes" 兼容表与目标版本 release notes 比对 `containerd` / `crio` 版本，目标 ≥1.36 时应使用 2.x，`crictl info` 实测 CRI 可用。
  - 不满足：先升级容器运行时到兼容版本，再升级 K8s。
- **cgroup 模式**：节点必须已切换到 cgroup v2。**K8s 1.35 起官方弃用 cgroup v1，kubelet 默认不再在 cgroup v1 节点启动**（管理员可显式设 `failCgroupV1: false` 绕过，不建议）；目标 1.37/1.38 时按 cgroup v2 处理是硬门槛。
  - 判断：`stat -fc %T /sys/fs/cgroup`，输出必须是 `cgroup2fs`。
  - 不满足：按发行版指引切换到 cgroup v2（改内核启动参数、重启节点），再升级 K8s。
- **CNI / 存储 / Ingress 等插件**：确认其兼容矩阵覆盖目标 Kubernetes 版本。
  - 判断：查对应项目（Calico、Cilium、CSI 驱动、Ingress Controller 等）的 release notes / 兼容矩阵。
  - 不满足：先升级插件到支持目标 K8s 版本的版本，或规划替换。
- **内核与系统依赖**：确认节点内核、iptables/nftables、systemd 等满足要求。
  - 判断：对照目标版本 Release Notes 的 "System requirements" 章节。
  - 不满足：升级内核或相关系统包，重启节点后再升级 K8s。
- **弃用/移除 API**：对照 Release Notes，提前迁移清单和 Helm Chart 中的旧 API。
  - 判断：关注 Release Notes 的 "Deprecations and Removals" 章节；用 `kubectl api-resources` 盘点集群内已有资源类型；用 `kubectl get <resource> -o yaml --output-version=<new-api-version>` 试转单个对象；也可用第三方扫描工具（如 `pluto`、`kubent`）批量扫描清单和存量对象。
  - 说明：`kubectl convert` 子命令已从 kubectl 移除，功能迁到需要单独安装的 kubectl-convert 插件。
  - 不满足：先迁移清单/Chart 中的旧 API，再升级 K8s。

### 5.0.1 切换 Kubernetes 软件包仓库（跨 minor 必需；在每个节点上执行，含 Worker）

pkgs.k8s.io 按 minor 版本分仓库。从 1.37 升 1.38，**必须先把源切换到 v1.38**，否则 `1.38.2-*` 找不到包。**本节命令要在所有参与升级的节点上各执行一遍——首控制面、其余控制面（5.2）和 Worker（5.3）都要切**，否则到对应节点装包时才发现找不到版本。官方升级文档把“Changing the Kubernetes package repository”列为前置步骤。

**apt（Debian/Ubuntu）示例：**

```bash
# 查看当前源文件。两种格式都存在，取决于安装时的写法：
#   one-line 旧格式: /etc/apt/sources.list.d/kubernetes.list
#   deb822 新格式:   /etc/apt/sources.list.d/kubernetes.sources（本仓库装机脚本写入的是这种）
cat /etc/apt/sources.list.d/kubernetes.list 2>/dev/null || cat /etc/apt/sources.list.d/kubernetes.sources
# one-line 格式：将 URL 中的 v1.37 替换为 v1.38，例如：
#   deb [signed-by=/etc/apt/keyrings/kubernetes-apt-keyring.gpg] https://pkgs.k8s.io/core:/stable:/v1.38/deb/ /
# deb822 格式：将 URIs: 一行中的 v1.37 替换为 v1.38，例如：
#   URIs: https://pkgs.k8s.io/core:/stable:/v1.38/deb/
sudo apt-get update
```

**dnf（RHEL/CentOS/Fedora）示例：**

```bash
# 查看当前 repo 文件（通常 /etc/yum.repos.d/kubernetes.repo）
cat /etc/yum.repos.d/kubernetes.repo
# 将 baseurl 和 gpgkey 两处 URL 中的 v1.37 都替换为 v1.38（gpgkey 也带 minor 版本，漏改会留下指向旧系列的 key 地址）
sudo dnf makecache
```

> 切换源后，用 `apt-cache madison kubeadm | grep 1.38` 或 `dnf list --showduplicates kubeadm`（DNF4 加 `--disableexcludes=kubernetes`，DNF5 加 `--setopt=disable_excludes=kubernetes`；如果机器用 versionlock 锁定，先临时 delete，见第二节）确认目标版本可见。
>
> **不要用 `setup-deb.sh` / `setup-rhel.sh` 的 `k8s-update -k <新系列>` 子命令（对应 GUI「更新 K8s 组件」按钮）代替本步骤**：它会把本机 kubelet/kubeadm/kubectl 直接升到新系列，早于 `kubeadm upgrade apply`，违反第一节 kubelet 不能比 apiserver 新的偏差规则。跨 minor 升级请用 `repo-switch -k <系列>` 切源（2026-12-26 起脚本侧已加闸：本机已装 kubeadm 的系列与 `-k` 目标不同时，`k8s-update` 直接拒绝并给出升级链路提示），再按 5.1–5.3 的顺序执行。

### 5.1 第一个控制平面节点

#### 步骤 1：升级 kubeadm 到 1.38.2

apt（版本表达式以 `apt-cache madison` 输出为准；示例版本 `1.38.2`）：

```bash
sudo apt-mark unhold kubeadm && \
sudo apt-get update && \
sudo apt-get install -y kubeadm='1.38.2-*' && \
sudo apt-mark hold kubeadm
```

dnf（DNF4 / DNF5 分别给出安装参数；示例版本 `1.38.2`）：

```bash
# DNF4
sudo dnf versionlock delete kubeadm 2>/dev/null || true
sudo dnf install -y kubeadm-'1.38.2-*' --disableexcludes=kubernetes
sudo dnf versionlock add kubeadm

# DNF5
sudo dnf versionlock delete kubeadm 2>/dev/null || true
sudo dnf install -y kubeadm-'1.38.2-*' --setopt=disable_excludes=kubernetes
sudo dnf versionlock add kubeadm
```

#### 步骤 2：查看升级计划

```bash
sudo kubeadm upgrade plan
```

#### 步骤 3：执行次版本升级

```bash
sudo kubeadm upgrade apply v1.38.2
```

> **多控制平面 HA 额外校验**：同 4.1 步骤 3 的 HA 校验——升级第一个控制平面期间确认负载均衡对其他旧版本 `kube-apiserver` 的健康检查仍通过，避免短暂全站不可用。

#### 步骤 4：升级 CNI 插件（仅首控制平面节点）

手动升级你的 CNI 驱动插件到兼容目标 K8s 版本的版本。如果 CNI 以 DaemonSet 运行，其余控制平面节点不需要这一步。

flannel 在本仓库有两条等价路线，**都不要直接 `kubectl apply -f` 上游原版清单**——原版镜像在 `docker.io/rancher/mirrored-*` / `ghcr.io/flannel-io`，国内环境直接拉会 `ImagePullBackOff`，必须按本仓库改写口径换镜像、改 CIDR：

**路线 A（推荐）：重跑本仓库 `cni` 步骤**。GUI 向导的「安装 CNI」卡片，或手工：

```bash
sudo bash setup-deb.sh cni     # 或 setup-rhel.sh cni；已装 flannel 时重跑 = 升级
```

该步骤每次都重新下载上游 master 清单（官方源走代理 → gitee → ghproxy 三源回退），自动把 `net-conf.json` 的 Network 改成**集群实际 pod CIDR**（从集群反读，不用手填），镜像统一改写到 Docker Hub 官方仓（`docker.io/flannel/flannel` 与 `flannel/flannel-cni-plugin`，cni-plugin 规则在前防止被前缀规则截断），然后 `kubectl apply`——DaemonSet 自动滚动更新。注意事项：

- 清单来自 **master 分支**（会漂移）。apply 前先瞄一眼下载产物（`/tmp/kube-flannel.yml`，可用 `K8S_MANIFEST_TMP` 重定向）里的 `image:` 行；改写失配脚本会打 `[warn]`。
- 重跑前记录当前版本，便于回退：`kubectl -n kube-flannel get ds kube-flannel-ds -o jsonpath='{.spec.template.spec.containers[0].image}'`。

**路线 B（手工、锁 tag）**：下载清单后按脚本同款 sed 改写再 apply（与 `do_cni` 逐字一致）：

```bash
curl -fsSL https://raw.githubusercontent.com/flannel-io/flannel/master/Documentation/kube-flannel.yml -o /tmp/kube-flannel.yml
# 第二个参数换成集群实际 pod CIDR（查法：kubectl -n kube-system get cm kubeadm-config -o yaml | grep podSubnet；
# 装机时 init -c 传的那个）
sed -i 's|"Network": "10\.244\.0\.0/16"|"Network": "<集群podCIDR>"|' /tmp/kube-flannel.yml
# 镜像改写：cni-plugin 规则必须放在通用 flannel 规则之前（前缀包含）
sed -i \
  -e 's|docker.io/rancher/mirrored-flannelcni-flannel-cni-plugin|docker.io/flannel/flannel-cni-plugin|g' \
  -e 's|docker.io/rancher/mirrored-flannelcni-flannel|docker.io/flannel/flannel|g' \
  -e 's|docker.io/rancher/mirrored-flannel|docker.io/flannel/flannel|g' \
  -e 's|ghcr.io/flannel-io/flannel-cni-plugin|docker.io/flannel/flannel-cni-plugin|g' \
  -e 's|ghcr.io/flannel-io/flannel|docker.io/flannel/flannel|g' \
  /tmp/kube-flannel.yml
kubectl apply -f /tmp/kube-flannel.yml
```

**升级后验证**（两条路线通用）：

```bash
kubectl -n kube-flannel get ds kube-flannel-ds -o wide        # 镜像 tag 已换代，DESIRED=READY
kubectl -n kube-flannel rollout status ds/kube-flannel-ds     # rollout complete
kubectl get pods -A | grep -v Running                         # 无 ImagePullBackOff / CrashLoop
kubectl get nodes                                             # 全部 Ready
# 起一个测试 Pod 抽查网络与 DNS（跨节点 ping + Service 解析）
kubectl run nettest --rm -it --image=registry.cn-hangzhou.aliyuncs.com/google_containers/busybox:1.28 --restart=Never -- nslookup kubernetes.default
```

`/opt/cni/bin` 与升级无关（装机时装好、清单升级不动它），但顺手核对一次：`ls /opt/cni/bin/loopback`（rhel 家族来自 containernetworking-plugins 包）。回退 = 对旧版本清单（路线 B 改写后留档）重新 apply。

#### 步骤 5：排空控制平面节点

```bash
kubectl drain <control-plane-node> --ignore-daemonsets --timeout=5m
```

> 官方要求在升级控制面 kubelet 之前 drain 节点，因为控制面上可能运行 CoreDNS 等关键负载。CoreDNS 带 emptyDir，若本节点上正跑着 CoreDNS Pod，第一条 drain 会失败，报错后追加 `--delete-emptydir-data` 重试；单节点集群（无 Worker）时 drain 还会导致集群内 DNS 不可用、直到 uncordon（见 4.1 的 drain 说明）。

#### 步骤 6：升级 kubelet 和 kubectl，并重启 kubelet

apt（示例版本 `1.38.2`）：

```bash
sudo apt-mark unhold kubelet kubectl && \
sudo apt-get update && \
sudo apt-get install -y kubelet='1.38.2-*' kubectl='1.38.2-*' && \
sudo apt-mark hold kubelet kubectl
```

dnf（DNF4 / DNF5 分别给出安装参数；示例版本 `1.38.2`）：

```bash
# DNF4
sudo dnf versionlock delete kubelet kubectl 2>/dev/null || true
sudo dnf install -y kubelet-'1.38.2-*' kubectl-'1.38.2-*' --disableexcludes=kubernetes
sudo dnf versionlock add kubelet kubectl

# DNF5
sudo dnf versionlock delete kubelet kubectl 2>/dev/null || true
sudo dnf install -y kubelet-'1.38.2-*' kubectl-'1.38.2-*' --setopt=disable_excludes=kubernetes
sudo dnf versionlock add kubelet kubectl
```

```bash
kubelet --version
sudo systemctl daemon-reload
sudo systemctl restart kubelet
kubectl uncordon <control-plane-node>
```

### 5.2 其余控制平面节点

#### 步骤 1：升级 kubeadm 到 1.38.2

apt（示例版本 `1.38.2`）：

```bash
sudo apt-mark unhold kubeadm && \
sudo apt-get update && \
sudo apt-get install -y kubeadm='1.38.2-*' && \
sudo apt-mark hold kubeadm
```

dnf（DNF4 / DNF5 分别给出安装参数；示例版本 `1.38.2`）：

```bash
# DNF4
sudo dnf versionlock delete kubeadm 2>/dev/null || true
sudo dnf install -y kubeadm-'1.38.2-*' --disableexcludes=kubernetes
sudo dnf versionlock add kubeadm

# DNF5
sudo dnf versionlock delete kubeadm 2>/dev/null || true
sudo dnf install -y kubeadm-'1.38.2-*' --setopt=disable_excludes=kubernetes
sudo dnf versionlock add kubeadm
```

#### 步骤 2：执行节点升级

```bash
sudo kubeadm upgrade node
```

> 从第二个控制平面节点开始，**不需要**再执行 `kubeadm upgrade plan` 或 `kubeadm upgrade apply`，只跑 `kubeadm upgrade node`。
>
> **`upgrade node` 在控制平面与 Worker 上行为不同**：在控制平面节点上，它会更新本节点的静态 Pod 清单（apiserver、controller-manager、scheduler、etcd）；在 Worker 上（见 4.2 步骤 3）只更新 kubelet 配置。同一个命令、两种行为，不要把 5.2 与 4.2 步骤 3 当成完全一样。

#### 步骤 3：排空、升级 kubelet/kubectl、重启、恢复

```bash
kubectl drain <本节点名> --ignore-daemonsets --timeout=5m
# 若因 emptyDir 报错（CoreDNS 带 emptyDir），追加 --delete-emptydir-data 重试
```

apt（示例版本 `1.38.2`）：

```bash
sudo apt-mark unhold kubelet kubectl && \
sudo apt-get update && \
sudo apt-get install -y kubelet='1.38.2-*' kubectl='1.38.2-*' && \
sudo apt-mark hold kubelet kubectl
```

dnf（DNF4 / DNF5 分别给出安装参数；示例版本 `1.38.2`）：

```bash
# DNF4
sudo dnf versionlock delete kubelet kubectl 2>/dev/null || true
sudo dnf install -y kubelet-'1.38.2-*' kubectl-'1.38.2-*' --disableexcludes=kubernetes
sudo dnf versionlock add kubelet kubectl

# DNF5
sudo dnf versionlock delete kubelet kubectl 2>/dev/null || true
sudo dnf install -y kubelet-'1.38.2-*' kubectl-'1.38.2-*' --setopt=disable_excludes=kubernetes
sudo dnf versionlock add kubelet kubectl
```

```bash
kubelet --version
sudo systemctl daemon-reload
sudo systemctl restart kubelet
kubectl uncordon <本节点名>
```

> **重启时机的原因回指**：见 4.1 步骤 4 的说明。此处虽然是 `kubeadm upgrade node`（而非 `upgrade apply`），同样要求控制平面静态 Pod 已由 `upgrade node` 更新完成后再重启 kubelet。静态 Pod 重建由清单变化触发，不是重启 kubelet 触发的；重启 kubelet 是让新二进制生效。

### 5.3 Worker 节点

Worker 节点的次版本升级流程与补丁升级一致，按 4.2 的步骤执行，只需将目标版本从 `1.37.2` 替换为你的实际目标版本（示例 `1.38.2`）：

1. `kubectl drain <node> --ignore-daemonsets --timeout=5m`
2. 在 Worker 上升级 `kubeadm`、`kubelet`、`kubectl` 到 `1.38.2`（apt 或 dnf 方式，同 4.2 步骤 2，替换版本号）
3. `sudo kubeadm upgrade node`
4. 重启 kubelet
5. `kubectl uncordon <node>`

> **版本偏差说明**：`kubelet` **最终需要升到 1.38.x**，但在升级窗口内**允许暂时落后**于 apiserver（最多 3 个小版本）。不要理解为“必须立刻同步”——分批推进时，部分 Worker 暂时停留在旧版本是符合偏差策略的。应尽快拉齐，但不必在单个维护窗口内强行完成。

> **关于 Worker 是否同步升级 `kubeadm` 的取舍**：见 4.2 步骤 2 的说明。官方推荐 `kubelet` 与 `kubeadm` 版本一致；本手册选择三包一起升与此一致。次版本升级时 kubelet 跨小版本，三包一起升的理由更强，但最小升级面仍是可选方案。

### 5.4 次版本升级后：存储 API 版本切换

次版本升级后，etcd 中序列化的对象可能仍引用旧版 API。如果该 API 在新版本中已被移除或不再支持，相关对象可能无法被 API Server 正确解码。需要根据目标版本 Release Notes 中的弃用/移除列表，对受影响资源执行“用新 API 读取并写回”的操作。

**前提限定（主命令与兜底均适用）**：下面两种写法都依赖“只改 `apiVersion`、字段结构不变”。如果目标资源在新旧 API 之间**字段结构有实质变化**（例如 `extensions/v1beta1` Ingress 与 `networking.k8s.io/v1` Ingress 的 `pathType`/`backend` 结构不同；`extensions/v1beta1` Deployment 与 `apps/v1` 的 `selector` 要求不同），**必须手工按新版本 schema 改写清单**，再 `kubectl apply`，不能只靠 `--output-version`。

可执行示例：

```bash
# 查看某资源的 preferred API version
kubectl api-resources | grep <resource>

# 以新 API 版本读取并写回（集群级资源去掉 -n）
kubectl get <resource> <name> -n <namespace> \
  --output-version=<new-api-version> -o yaml \
  | kubectl replace -f -
```

说明：

- 将 `<resource>`、`<name>`、`<namespace>`、`<new-api-version>` 替换为实际值。
- `--output-version` 让 `kubectl get` 按指定 API 版本输出对象，再通过 `kubectl replace` 写回，从而完成存储层版本切换。
- **`kubectl replace` 的 `resourceVersion` 冲突**：`replace` 是条件更新，对象必须带 `resourceVersion`。从 `kubectl get -o yaml` 管道过来通常带，但如果中间对象被 controller 或其他人更新，API Server 会返回 `409 Conflict`。此时重新 `get` 再 `replace` 即可；批量场景不要盲目重试，先确认冲突原因。
- **兜底**：`kubectl replace` 对 `resourceVersion`、`uid`、`status` 等字段较敏感，旧对象有时会被拒绝。此时可改用 Server-Side Apply：

```bash
kubectl get <resource> <name> -n <namespace> \
  --output-version=<new-api-version> -o yaml \
  | kubectl apply --server-side -f -
```

> **SSA 的限定**：Server-Side Apply 对**已存在对象**变更 `apiVersion` 的支持**需先在非生产环境验证**，不要假定它一定成功。`apiVersion` 参与对象身份识别，SSA 在这类变更上的行为与 `kubectl replace` 不同，社区存在失败案例。官方 Deprecated API Migration Guide 的标准做法仍是 `kubectl get --output-version=... -o yaml | kubectl replace -f -`；SSA 可作为 `replace` 因字段冲突失败时的备选，但**不应作为首选**，也不应写成“官方确认支持”。
>
> 如果 SSA 报字段冲突，可追加 `--force-conflicts`。**不要**改用普通 `kubectl apply`（client-side），它在对象没有 `last-applied` 注解时行为不确定，可能触发意外的创建或忽略。

- 批量处理时，可先列出所有受影响资源，再逐个或分批执行，并先在非生产环境验证。
- 具体哪些资源需要切换，以目标版本 Release Notes 的弃用/移除列表为准；也可参考 Kubernetes 官方 "Deprecated API Migration Guide"（`https://kubernetes.io/docs/reference/using-api/deprecation-guide/`）核对。

### 5.5 补丁升级 vs 次版本升级速查

| 项目 | 补丁升级 | 次版本升级 |
|---|---|---|
| 示例 | 1.37.0 -> 1.37.2 | 1.37.x -> 1.38.2（`1.38.2` 为示例，请替换） |
| etcd 备份 | 建议执行（回滚依赖） | 必须执行（回滚依赖） |
| 切换软件源 | 不需要 | **需要**（pkgs.k8s.io 按 minor 分仓库） |
| 控制面 CNI 升级 | 不需要 | 首节点需要 |
| 控制面 drain | 建议执行 | 需要 |
| 第一个控制平面 | `kubeadm upgrade apply v1.37.2` | `kubeadm upgrade apply v1.38.2`（替换为实际版本） |
| 其余控制平面 | `kubeadm upgrade node` | `kubeadm upgrade node` |
| Worker 升级 | drain → 升级三包 → `upgrade node` → 重启 kubelet → uncordon | 同左 |
| 存储 API 版本切换 | 不需要 | 需要 |
| 是否允许跳版本 | 不涉及 | **不允许** |
| 容器重启 | 控制面静态 Pod 随清单重建、Worker Pod 随 drain 重建 | 同左，另含 API/组件配置变更，影响面更大 |

---

## 六、基本维护命令

### 6.1 集群与节点状态

```bash
kubectl cluster-info
kubectl get nodes
kubectl get nodes -o wide
kubectl describe node <node-name>
```

`describe node` 输出的 `Conditions` 部分（`MemoryPressure`、`DiskPressure`、`PIDPressure`）是判断节点资源是否耗尽的首要依据，`Events` 部分则记录节点状态变化的相关事件。

### 6.2 节点调度管理

```bash
kubectl cordon <node-name>
kubectl drain <node-name> --ignore-daemonsets --timeout=5m
kubectl drain <node-name> --ignore-daemonsets --delete-emptydir-data --timeout=5m
kubectl uncordon <node-name>
```

> 若 drain 超时无进展，检查 PDB：`kubectl get pdb -A`。确认业务可接受后，才考虑 `--force` 或 `--disable-eviction` 等绕过手段。

### 6.3 Pod 与资源查看

```bash
kubectl get pods
kubectl get pods --all-namespaces
kubectl describe pod <pod-name>
kubectl logs <pod-name>
kubectl get pods --show-labels
kubectl get pod <pod-name> -o yaml
```

### 6.4 kubelet 服务状态

```bash
systemctl status kubelet
journalctl -xeu kubelet
```

### 6.5 升级备份与清理

`kubeadm upgrade` 会在 `/etc/kubernetes/tmp` 下生成两类备份：

- `kubeadm-backup-etcd-<date>-<time>`：本地 etcd 成员数据备份（外部 etcd 时为空）。
- `kubeadm-backup-manifests-<date>-<time>`：静态 Pod 清单备份。**注意**：官方文档明确，升级前后清单未变化的组件不会生成备份，因此备份目录里不一定包含所有组件的旧清单。

**第一步：查看备份目录，人工确认**

```bash
ls -d /etc/kubernetes/tmp/kubeadm-backup-*
```

**第二步：确认无需按第七节回退静态 Pod 清单、且回滚窗口已过，再执行删除**

> **与第七节的依赖关系**：第七节步骤 7 回退 controller-manager / scheduler（以及步骤 6 评估 etcd 清单）恰恰依赖 `kubeadm-backup-manifests-*` 里的旧清单。如果你尚未确认“不需要按第七节回退静态 Pod 清单”，**不要删除这个目录**。确认回滚窗口已过（例如升级后稳定运行 24–72 小时）且不再需要回退清单后，再执行：

```bash
sudo rm -rf /etc/kubernetes/tmp/kubeadm-backup-*
```

> **先 `ls` 再删**。不要刚升级完就删除备份，以免需要回滚时缺少恢复材料。

---

## 七、故障恢复与幂等性

`kubeadm upgrade` 是幂等的。如果升级因节点意外关闭等原因失败且未自动回滚，可以直接重新执行（示例版本 `1.38.2`，请替换为实际目标版本）：

```bash
sudo kubeadm upgrade apply v1.38.2
```

或 Worker 节点：

```bash
sudo kubeadm upgrade node
```

### 已处于目标版本、需重新应用升级

示例版本 `1.38.2`，请替换为实际目标版本：

```bash
sudo kubeadm upgrade apply v1.38.2 --force
```

> `--force` 的真实作用是**跳过部分前置确认**，用于集群已处于目标版本但需要重新应用升级流程的场景（例如组件配置被改动、需要幂等重跑）。它**不会降级或切换版本**。

### 手动恢复路径：etcd 快照回滚（kubeadm 内置 etcd）

**这是破坏性操作**：快照时间点之后的所有集群状态变更都会丢失。**务必先在非生产环境演练**，确认快照文件完整且哈希正确。

**前提**：已按第三节备份了 etcd 快照；每个控制平面节点都能访问到同一份快照文件（或已复制到各节点）。

**恢复工具**：使用 `etcdutl`（ETCD 3.6+ 的 `snapshot restore` 和 `snapshot status` 都在 `etcdutl` 中；`etcdctl` 的两者已在 3.6 移除）。宿主机上取得 `etcdutl` 的方式（按优先级）：

- **从 etcd 镜像层取（推荐）**：`sudo ctr -n k8s.io images mount <etcd镜像> <挂载目录>`，在镜像层里找到 `etcdutl` 拷到 `/usr/local/bin` 后 `umount`（`scripts/k8s-ops.sh` 的 etcd-restore 对 `etcdctl` 即此做法）。
- **官方 release 二进制**：从 etcd GitHub release 下载**与集群 etcd 版本匹配**的 `etcdutl`，放到 `/usr/local/bin`。
- **发行版包（谨慎）**：Debian/Ubuntu 的 `etcd-server` 包含 `/usr/bin/etcdutl`，但会同时装上宿主机 `etcd.service`（可能开机自启、与静态 Pod etcd 抢 2379/2380 端口）；RHEL 系的 `etcd` 包通常需 EPEL。装这类包前先确认服务不会自动拉起（`systemctl is-enabled etcd`，必要时 `systemctl disable --now etcd`）。

> 恢复关键步骤上**统一使用 `etcdutl`**，不要在 `etcdctl` / `etcdutl` 之间来回切换，以免在紧急恢复时踩 `unknown command`。

**路线选择**：多控制平面 etcd 恢复有两条路线。**路线 A（推荐）**：每个控制平面节点都从**同一份快照**执行 `etcdutl snapshot restore`，`--initial-cluster` 和 `--initial-cluster-token` 保持一致，各自用本节点的 `--name` 和 peer URL。**路线 B（单成员重建）**：在一个节点用 `--force-new-cluster=true` 恢复并启动 etcd，其余节点通过 `etcdctl member add` 逐个加入。路线 B 步骤更多、出错面更大；**生产环境优先路线 A**。下面的步骤按路线 A 展开，并在末尾给出路线 B 的差异点。

#### 步骤 1：记录每个控制平面节点的 etcd 参数（在每个控制平面节点上执行）

恢复参数不能抄示例，必须从本节点原 `etcd.yaml` 中现取：

```bash
sudo grep -E -- '--name|--initial-cluster|--initial-advertise-peer-urls|--initial-cluster-token|--data-dir' /etc/kubernetes/manifests/etcd.yaml
```

记录本节点的 `--name` 和 `--initial-advertise-peer-urls`，以及所有节点共享的 `--initial-cluster` 和 `--initial-cluster-token`，以及**本节点实际使用的 `--data-dir`**。**下面的示例值全部是占位，必须替换为这里记录的真实值。**

#### 步骤 2：移走静态 Pod 清单，让容器真正退出（kubelet 保持运行；在每个控制平面节点上执行）

**不要先 `systemctl stop kubelet`**。静态 Pod 容器归 containerd 管理，停 kubelet 不会杀死它们；`systemctl stop kubelet` 之后容器仍可能运行，导致后续恢复失败。正确做法是**在 kubelet 运行中把清单移出目录**，kubelet 感知到清单消失后才会停止对应容器。

```bash
sudo mkdir -p /root/manifests-backup
sudo mv /etc/kubernetes/manifests/etcd.yaml /root/manifests-backup/
sudo mv /etc/kubernetes/manifests/kube-apiserver.yaml /root/manifests-backup/
```

**等待容器退出**：

```bash
sudo crictl ps | grep -E 'etcd|kube-apiserver'
```

输出应为空。kubelet 感知清单删除通常几秒内生效，慢的话可能等到它的同步周期（默认约 1 分钟）；若仍有残留，等待后重试确认，不要过早就判定卡住。**确认输出为空后**，再执行下一步。

#### 步骤 3：现在停止 kubelet（在每个控制平面节点上执行）

```bash
sudo systemctl stop kubelet
```

> 此时 etcd 和 apiserver 容器已经因清单被移走而停止，kubelet 停掉后不会再重新创建它们。
>
> **HA 时序要求**：多控制平面集群中，**所有控制平面节点都要完成步骤 2 和步骤 3 之后**，任何一台才可以开始步骤 4/5 的快照恢复——只要还有旧成员在运行，恢复出来的集群就会与之冲突。步骤 6 的放回 `etcd.yaml` + 启动 kubelet 也是**全部节点都做完之后**才做 `endpoint health` 检查（单个成员没有 quorum，检查不会通过；见步骤 6）；健康检查通过后才进入步骤 7 放回 apiserver 清单。

#### 步骤 4：移走旧的 etcd 数据目录（在每个控制平面节点上执行）

```bash
# 用步骤 1 记录的 --data-dir 替换 /var/lib/etcd
sudo mv <data-dir> <data-dir>.bak.$(date +%F-%H%M)
```

> **移走，不是删除**。保留原数据目录，万一恢复失败可以回退。`etcdutl snapshot restore` 拒绝写入已存在的数据目录。**不要硬编码 `/var/lib/etcd`**；自定义 `--data-dir` 的集群必须用步骤 1 记录的实际路径。

#### 步骤 5：执行快照恢复（在每个控制平面节点上，用同一份快照、各自的本节点参数）

```bash
# 以下参数全部是占位，必须替换为步骤 1 中记录的真实值
sudo etcdutl snapshot restore /var/backups/etcd/<snapshot>.db \
  --data-dir <步骤 1 记录的 data-dir> \
  --name=<本节点 etcd 成员名> \
  --initial-cluster=<cp1>=https://<ip1>:2380,<cp2>=https://<ip2>:2380,<cp3>=https://<ip3>:2380 \
  --initial-cluster-token=<原 token> \
  --initial-advertise-peer-urls=https://<本节点IP>:2380 \
  --bump-revision 1000000000 --mark-compacted
```

> **关键点**：
> - `--data-dir` **必须显式指定**为步骤 1 记录的实际路径，且该目录在恢复前已被移走、是空的。不指定或指错路径会导致 etcd 启动后读不到恢复数据。**自定义数据目录的集群不要照抄 `/var/lib/etcd`。**
> - **每个控制平面节点都要执行**，所有节点用**同一份快照**，`--initial-cluster` 和 `--initial-cluster-token` 所有节点相同，`--name` 和 `--initial-advertise-peer-urls` 用**本节点**的值。
> - **不要无条件 `chown -R etcd:etcd`**。kubeadm 静态 Pod 默认以 root 运行，宿主机上通常不存在 `etcd` 用户，`chown etcd:etcd` 会报“无效的用户”。如果原数据目录属主非 root 且你确认需要（例如自定义了 `runAsUser`），再按原属主调整；默认 root 运行的 etcd 不需要这一步。
> - **默认带 `--bump-revision 1000000000 --mark-compacted`**（etcd 官方恢复页对 Kubernetes 场景的强烈建议，示例命令两者一起给）：恢复后 revision 回退会让 informer/watch 缓存陈旧、控制器行为异常；`--mark-compacted` 把 bump 后的 revision 标记为已压缩，强制重建 watch。**仅 `etcdutl` 3.6+ 支持这两个参数**（v3.6.0 引入）；若从 3.5- 的 etcd 镜像退回 `etcdctl snapshot restore`，不要带。HA 各节点使用同一份快照与同一组参数。

#### 步骤 6：放回 `etcd.yaml`，启动 kubelet，等 etcd 健康（在每个控制平面节点上执行）

```bash
sudo mv /root/manifests-backup/etcd.yaml /etc/kubernetes/manifests/
sudo systemctl start kubelet
```

> 先只放回 `etcd.yaml`，**暂时不放回 `kube-apiserver.yaml`**。**HA 集群要先把所有控制平面节点的 `etcd.yaml` 都放回并启动 kubelet**——单个成员没有 quorum，`endpoint health` 不会通过。等待 kubelet 重建 etcd 静态 Pod，然后检查 etcd 健康（这里用到宿主机 `etcdctl`；若备份走的是第三节方式 B、宿主机没装过，先按方式 A 安装 `etcd-client`，或改为在 etcd 容器内执行）：

```bash
sudo ETCDCTL_API=3 etcdctl endpoint health \
  --endpoints=https://<cp1>:2379,https://<cp2>:2379,https://<cp3>:2379 \
  --cacert=/etc/kubernetes/pki/etcd/ca.crt \
  --cert=/etc/kubernetes/pki/etcd/server.crt \
  --key=/etc/kubernetes/pki/etcd/server.key
```

确认所有 member 健康后，再继续下一步。如果 etcd 没有形成集群，检查步骤 1 记录的 `--initial-cluster` 和 token 是否与所有节点一致。

> **放回的是“升级后”的 etcd.yaml**：步骤 2 移走的 `etcd.yaml` 是 `kubeadm upgrade node` 更新过的清单，其中的 etcd 镜像可能已是新版本。也就是说，恢复后是**旧快照数据 + 新 etcd 二进制**的混合状态。etcd 支持用新版本二进制恢复旧快照，通常可以正常启动，但属于混合状态，应与步骤 8“路径 1”的“尽快结束混合状态”一并规划。如果需要**完整回退**（连 etcd 二进制也回到旧版本），应从 `/etc/kubernetes/tmp/kubeadm-backup-manifests-*` 取回升级前的 `etcd.yaml`，覆盖 `/etc/kubernetes/manifests/etcd.yaml`，再让 kubelet 重建——注意备份目录里不一定有旧清单（升级前后清单未变化的组件不生成备份），取回前先 `ls` 确认。

#### 步骤 7：放回 `kube-apiserver.yaml`，评估 controller-manager / scheduler / etcd，验证集群（在每个控制平面节点上执行）

```bash
sudo mv /root/manifests-backup/kube-apiserver.yaml /etc/kubernetes/manifests/
```

**同时评估 `kube-controller-manager`、`kube-scheduler` 以及 etcd 本身的清单**。`kubeadm upgrade node` 在控制平面节点上会更新本节点的 apiserver、controller-manager、scheduler、etcd 四个静态 Pod 清单。**默认路径（仅回滚 etcd 数据）下，放回的 apiserver / CM / scheduler 清单都是升级后的版本，三者一致，不需要额外处理**。只有当你按下面的说明把 apiserver 清单也退回旧版时，才需要同步评估 CM/scheduler：**CM/scheduler 不能比与之通信的 apiserver 新**。新 CM/scheduler 连旧 apiserver 超出允许范围时，同样从 `/etc/kubernetes/tmp/kubeadm-backup-manifests-*` 取回升级前的 CM/scheduler 清单，放回 `/etc/kubernetes/manifests/` 覆盖新版本，让 kubelet 重建：

```bash
# 仅在确认需要回退 CM/scheduler 清单时执行
# 先从备份目录确认旧清单存在，再覆盖
ls /etc/kubernetes/tmp/kubeadm-backup-manifests-*/kube-controller-manager.yaml
ls /etc/kubernetes/tmp/kubeadm-backup-manifests-*/kube-scheduler.yaml
# 确认后复制到 /etc/kubernetes/manifests/，kubelet 会重建静态 Pod
```

> **etcd 清单的回退评估**见步骤 6 的说明：放回的 `etcd.yaml` 可能是升级后的新镜像版本，与旧快照数据构成混合状态。如需完整回退，同样从 `kubeadm-backup-manifests-*` 取回旧版 `etcd.yaml`。
>
> **步骤 7 放回的是升级后的 `kube-apiserver.yaml`**：apiserver 本身并未被回退到旧版本。如果需要完整回退 apiserver 二进制，同样从 `kubeadm-backup-manifests-*` 取回旧版 `kube-apiserver.yaml`，覆盖后再让 kubelet 重建。

等待 kubelet 重建 apiserver（以及 CM/scheduler/etcd，如需），然后验证：

```bash
kubectl get nodes
kubectl get pods -n kube-system
```

> **确认 CM/scheduler 已重启**：官方 etcd 运维页建议恢复后重启 kube-scheduler、kube-controller-manager（以及 kubelet），避免它们继续使用陈旧数据。实践中它们通常会在恢复期间因丢失 leader lock 自行重启；kubelet 已在步骤 3/6 重启过。若上面验证输出显示 CM/scheduler 的 Pod 还是旧实例（看 AGE 判断），用 `kubectl -n kube-system delete pod <pod-name>` 强制重建，静态 Pod 会被 kubelet 立即重建。

#### 步骤 8：明确恢复路径，重新建立版本锁定

**先区分两条路径**——etcd 快照回滚**不包含软件包降级**：

- **路径 1：仅回滚 etcd 数据，软件包不降级（快照回滚的默认路径）**  
  kubeadm/kubelet/kubectl 二进制仍停在升级后的版本（如 1.38.2），只是 etcd 数据回到了旧状态。此时执行 `apt-mark hold` / `dnf versionlock add` **锁住的是当前未降级的二进制版本**，防止后续被意外推走。注意：集群数据回到旧状态后，`kubeadm-config` ConfigMap 和 Node 对象中记录的仍是旧版本，而二进制是新的；下次 `kubeadm upgrade apply` 会按旧版本重走一遍升级流程。这个混合状态是快照回滚的正常结果，不要长期停留，尽快决定后续是重新升级还是降级。

- **路径 2：同时降级软件包（需要显式执行）**  
  如果目标是让 kubeadm/kubelet/kubectl 也回到旧版本，必须**按 Release Notes 手动降级软件包**（`apt-get install kubeadm='1.37.2-*'` 或 `dnf downgrade`）。注意：做过 5.0.1 切源后，节点上的源只指向新 minor，**降级前要先把源切回旧 minor**（或临时保留新旧两个源），否则装不到旧版本。降级完成后再执行锁定。**不要**在快照回滚后直接锁定，误以为二进制已经降级——快照回滚不会动软件包。

**锁定命令（无论哪条路径，都在确认集群正常后执行）：**

- **apt**：

```bash
sudo apt-mark hold kubeadm kubelet kubectl
```

- **dnf**（仅 versionlock 锁定的机器执行；只用 repo exclude 锁定的机器无需操作）：

```bash
sudo dnf versionlock add kubeadm kubelet kubectl
```

> 恢复期间不要动软件包锁定。**锁的是你执行锁定那一刻磁盘上的二进制版本**；如果走路径 2，必须在降级完成之后再锁定。如果走路径 1（仅 etcd 回滚），锁定后仍需规划后续是重新升级还是降级软件包，尽快结束混合状态。

#### 路线 B（单成员重建）的差异点

如果选择路线 B，而不是路线 A：

1. 在**一个**控制平面节点上用 `etcdutl snapshot restore` 恢复，并在 `etcd.yaml` 中追加 `--force-new-cluster=true` 和 `--initial-cluster-state=new`，启动 etcd。
2. etcd 启动后，把 `etcd.yaml` 改回 `--force-new-cluster=false`、`--initial-cluster-state=existing`，让 etcd 以正常集群模式重启。
3. 其余控制平面节点**不**从快照 restore，而是先清空数据目录，用 `etcdctl member add` 把新成员加入集群，再以空目录启动 etcd。
4. 逐个执行 `member add` 和启动，直到集群恢复 quorum。

> 路线 B 的每一步都更容易出错（尤其是 `member add` 的 peer URL 必须精确匹配），**除非有明确理由，优先路线 A**。
>
> **路线 B 执行前必须确认其余控制平面已从集群移除、且不会再以旧数据重新加入**。`--force-new-cluster` 是破坏性操作：它会丢弃其他成员、以本成员重建单节点集群。如果旧节点之后带着旧 term 的数据重新启动并试图加入，会与重建后的集群打架，导致 quorum 异常或数据不一致。在路线 B 中，先确认旧成员已 `member remove`，旧节点上旧 data-dir 已移走，再逐个 `member add`。

#### 补充：静态 Pod 清单与 PKI 证书

- **静态 Pod 清单**：`kubeadm upgrade` 会在 `/etc/kubernetes/tmp/kubeadm-backup-manifests-*` 下保留升级前的清单备份。etcd 恢复后，如果 apiserver / controller-manager / scheduler / etcd 清单也需要回到旧版本，可从该备份目录取回对应文件（但注意：etcd 恢复本身不会自动回退这些清单，需要人工判断是否一并恢复）。**再次提醒**：升级前后清单未变化的组件不会生成备份，备份目录里不一定有对应文件，取回前先 `ls` 确认。
- **PKI 证书**：建议升级前额外备份 `/etc/kubernetes/pki`：

```bash
sudo tar czf /var/backups/k8s-pki-$(date +%F).tar.gz -C /etc/kubernetes pki
```

恢复时解压回 `/etc/kubernetes/pki`，并注意文件权限与属主。etcd 证书路径 `/etc/kubernetes/pki/etcd/` 在恢复命令中需要用到，确保其未被误删。

---

## 八、关键注意事项汇总

- `kubeadm`、`kubelet`、`kubectl` 在非升级窗口保持锁定。
- **初始全锁，升级时只解锁本步骤要安装的包，装完立即重锁。** apt `&&` 链失败会停在 unhold，排查后手动 `apt-mark hold`。
- apt 安装表达式以 `apt-cache madison` 完整版本串为准；不要凭示例猜通配符。
- DNF4 用 `--disableexcludes=kubernetes`；DNF5 用 `--setopt=disable_excludes=kubernetes`。如果 exclude 写在 `[main]` 全局段，用 `--disableexcludes=main`（DNF4）/ `--setopt=disable_excludes=main`（DNF5），或临时移除。两个参数只接受 `all`/`main`/仓库 ID，无通配。
- dnf 片段里的 `versionlock` 行仅适用于用 versionlock 锁定的机器；只用 repo exclude 锁定的机器（含本仓库装机脚本装出的机器）跳过这些行，见第一节的分流说明。
- versionlock 命令要求对应插件已安装（仅 versionlock 锁定的机器适用；DNF4：`python3-dnf-plugin-versionlock`；DNF5：`dnf5-plugin-versionlock`）；全文 `versionlock delete` 均带 `2>/dev/null || true`。
- 管道命令（`apt-cache madison | grep`、`dnf list | grep`）在脚本块中加 `set -o pipefail`，避免上游失败被 grep 退出码掩盖。
- 升级前备份 etcd：补丁升级建议执行，次版本升级必须执行；外部 etcd 按实际证书路径调整。
- 宿主机默认没有 `etcdctl`；优先在控制平面节点安装 `etcd-client` 后执行快照。`etcdctl` 命令加 `sudo`。
- 方式 A 与方式 B 的快照校验一律用容器内 `etcdutl snapshot status`（宿主机 `etcd-client`/`etcd` 包不带 `etcdutl`，etcdctl 的 snapshot status 在 3.6 已移除；方式 B 仅在老镜像不含 `etcdutl` 时退回 `etcdctl snapshot status`）。
- 方式 B（`crictl exec`）仅当 etcd 镜像内含 `etcdctl`/`etcdutl` 时可用；预检直接用 `etcdctl version`（不依赖 `which`，适配 distroless）；校验在容器内完成（在 `mv` 之前）；取容器 ID 用 `crictl ps --pod <id> --state running -q | sed -n '1p'`（避免 `head -n1` 在 `pipefail` 下触发 141）；快照不要留在 `/var/lib/etcd`。
- 方式 B 跨分区 `mv` 大快照会瞬时占用双倍磁盘，先 `df -h` 确认余量；容器有备份目录 hostPath 时可直接写入。
- SELinux enforcing 环境下，方式 B 的 `mv` 后用 `restorecon -v` / `chcon` 修正备份文件上下文，避免后续读取被拒绝。
- **distroless 镜像没有 shell**，不要在容器内用 `sh -c` / `&&` 串多条（限制来自镜像而非 `crictl exec` 本身）；宿主机 shell 层面的 `|| echo` 不受此限制。
- 方式 B 取容器 ID 用 `crictl pods --name etcd --namespace kube-system` + `crictl ps --pod <id>`，避免 `--name` 正则支持差异导致误选。
- `kubeadm upgrade apply` 只在第一个控制平面节点执行，其余控制平面用 `kubeadm upgrade node`；其余节点也不需要再跑 `upgrade plan`。
- `kubeadm upgrade node` 在控制平面上更新本节点静态 Pod 清单（apiserver、controller-manager、scheduler、etcd），在 Worker 上只更新 kubelet 配置；同一命令两种行为。
- 多控制平面 HA 场景下，升级第一个控制平面期间确认负载均衡对其他旧版本 apiserver 的健康检查仍通过。
- HA 集群中最老与最新 apiserver 最多相差 1 个小版本；升级窗口内应尽快拉齐，不要长期维持偏差。
- **跨 minor 升级必须先切换 pkgs.k8s.io 软件包仓库**。
- 控制面 minor 升级：首节点升级 CNI、**drain 节点**、再升级 kubelet/kubectl、重启、uncordon。补丁升级控制面同样建议 drain。控制面 drain 常因 CoreDNS 的 emptyDir 失败，需追加 `--delete-emptydir-data`。
- Worker 先升级三包（含 kubelet），再执行 `kubeadm upgrade node`；官方推荐 kubelet 与 kubeadm 版本一致，本手册三包一起升与此一致。若只升 kubelet+kubectl，前提是节点上现有 `kubeadm` 满足：**升级时所用 kubeadm 版本 ≥ 创建/上次更新该节点时的 kubeadm 版本**；完整版本不低于上次更新时的版本即可，不必严格同 minor。
- **静态 Pod 容器归 containerd 管；停 kubelet 不会杀容器**。恢复 etcd 时，**先移清单，等 `crictl ps` 中容器消失，再停 kubelet**。
- **kubelet 重启的作用**：让新二进制生效。静态 Pod 重建由清单变化触发，不是重启 kubelet 触发的。先升控制面再升 kubelet 的原因是版本偏差。
- 控制平面必须先完成 `upgrade apply`（或其余节点的 `upgrade node`）再重启 kubelet，顺序不可颠倒。
- 第五节使用 `1.38.2` 作为具体示例，**执行时必须替换为你的实际目标补丁版本**；`kubeadm upgrade apply` 要求完整 semver，不能使用 `v1.38.x` 这类占位写法。
- **shell 续行符 `\` 后不能有任何字符（含空格和注释）**；本手册已去掉行尾注释，复制命令时也不要在 `\` 后追加内容。
- 次版本升级必读 Release Notes，处理弃用/移除 API 与存储 API 切换。
- 存储 API 切换的主命令 `kubectl replace` 是条件更新，`resourceVersion` 冲突返回 409 时重新 `get` 再 `replace`。兜底 Server-Side Apply 对已存在对象变更 `apiVersion` **需先在非生产环境验证**，不应写成“官方确认支持”。
- `kubectl convert` 子命令**已从 kubectl 移除**（功能迁到单独安装的 kubectl-convert 插件），不作为检查旧 API 的主力工具；改用 `--output-version` 试转或 pluto/kubent 等工具。
- 不能跳过次版本。
- `--force` 用于已处于目标版本时的幂等重跑，不改变版本。
- 补丁升级：控制面静态 Pod 随清单重建、Worker Pod 随 drain 重建；次版本升级：另含 API/组件配置变更，影响面更大。
- 推荐金丝雀 + 分批推进（具体命令见 4.2 步骤 1–4）。
- `kubectl drain` 有 `emptyDir` Pod 时会直接失败，必须追加 `--delete-emptydir-data` 重试；`--timeout=5m` 让 PDB 阻塞显式失败。
- 备份清理前先 `ls` 确认，确认回滚窗口已过再删除；**清理 `/etc/kubernetes/tmp/kubeadm-backup-*` 前，必须确认无需按第七节回退静态 Pod 清单**。升级前后清单未变化的组件不生成备份，备份目录里不一定有旧清单。
- **etcd 恢复使用 `etcdutl`**（不是 `etcdctl`）；`--data-dir` 用步骤 1 记录的**实际路径**，不要硬编码 `/var/lib/etcd`；`snapshot restore` 默认带 `--bump-revision 1000000000 --mark-compacted`（两者必须成对，防 revision 回退令 informer/watch 缓存陈旧）。
- **不要无条件 `chown etcd:etcd`**：kubeadm 静态 Pod 默认以 root 运行，宿主机通常没有 `etcd` 用户；仅在确认原属主非 root 且需要时调整。
- **恢复前先移清单、等容器退出、再停 kubelet**；移走清单后容器退出有延迟（通常几秒，最长约一个 kubelet 同步周期），若 `crictl ps` 仍有残留，等待后重试确认。HA 集群所有控制平面完成步骤 2–3 后才开始 restore。
- **恢复 etcd 后先放回 `etcd.yaml`、等 etcd 健康，再放回 `kube-apiserver.yaml`**。
- **放回的 `etcd.yaml` 和 `kube-apiserver.yaml` 是升级后清单**：其中的镜像可能已是新版本，与旧快照数据构成混合状态；etcd 支持新二进制恢复旧快照，但如需完整回退，从 `kubeadm-backup-manifests-*` 取回旧版清单。
- **恢复步骤 7 评估 controller-manager / scheduler / etcd 清单**：默认路径（仅回滚 etcd 数据）下 apiserver/CM/scheduler 均为升级后版本、彼此一致，无需处理；仅当 apiserver 清单也退回旧版时，CM/scheduler 才需同步评估并从备份清单回退。
- 多控制平面优先**路线 A**（所有节点同一份快照、相同 `--initial-cluster` 和 token）；路线 B（`--force-new-cluster` + `member add`）步骤更多、出错面更大。路线 B 执行前必须确认其余控制平面已从集群移除、旧节点不会以旧数据重新加入。
- **快照回滚不包含软件包降级**：仅回滚 etcd 时，锁定的仍是当前未降级的二进制版本；如需回退控制平面组件，按 Release Notes 手动降级软件包，降级完成后再锁定。
- 次版本升级前确认容器运行时、cgroup 模式、CNI/存储/Ingress 等前置兼容性。

---

## 九、本仓库落地对应与实施顺序

本手册以手工命令为主，而本仓库已经有对应的自动化入口（`scripts/k8s-ops.sh`、`scripts/setup-deb.sh` / `setup-rhel.sh` 的 `k8s-update`、GUI 的 `k8s-update` 与 `kops-*` 步骤）。**按本手册实施前，先对照下表确认「哪些能直接用、哪些必须先补」**，避免以为点一下 GUI 就等于走完了手册流程。

### 9.1 手册章节 → 本仓库实现映射

| 手册章节 | 现有脚本 / GUI 入口 | 现状与缺口 |
|---|---|---|
| 一、版本锁定 | `setup-deb.sh` `apt-mark hold`；`setup-rhel.sh` repo `exclude`；`k8s-ops.sh` `install_k8s_pkgs` | 装机脚本的锁定口径与手册一致；但 `k8s-ops.sh` 每次把 `kubelet kubeadm kubectl` 三个一起 `unhold`，违背「解锁面=安装面」，且已带 `--allow-change-held-packages`，unhold 本就不必要 |
| 二、查可用版本 | `k8s-ops.sh` `resolve_series_version` | apt 分支的 awk 用 `^<series>\.` 匹配 madison 版本串：若仓库带 `1:` epoch，`1:1.38.2-1.1` 匹配不上，脚本会提前以 `no package found for series` 退出（走不到 `upgrade apply`）。修法是在匹配**之前**剥 epoch（或放宽正则）；pkgs.k8s.io 是否带 epoch 尚未核实，按带 epoch 防御 |
| 三、etcd 备份 | `k8s-ops.sh` `etcd-backup` / `etcd-verify`；GUI `kops-etcd-backup` | 借运行中的 etcd 静态 Pod 执行 `snapshot save`（hostPath 直落宿主机），但 `etcdctl_in_pod` 写死 `etcdctl snapshot status`（3.6+ 已移除，要改容器内 `etcdutl`）；`etcd_pod()` 未限定本节点——HA 下可能拿到其他成员的 Pod，快照落远端、本机 `mv` 失败；跨分区 `mv` 双倍空间与 SELinux 上下文未处理 |
| 四、补丁升级 | `k8s-ops.sh` `upgrade-plan` / `upgrade-control` / `upgrade-node` / `drain` / `uncordon`；GUI `kops-upgrade-*` | `upgrade-control` 不 drain 控制面、不升 CNI、不自动备份 etcd，且不校验「只在首个控制面执行」；`upgrade-node` 不区分控制面/Worker 顺序 |
| 五、次版本升级（含 5.0 前置、5.0.1 切源、5.1 CNI、5.4 存储 API） | `setup-deb.sh` / `setup-rhel.sh` 的 `k8s-update -k <series>`（GUI「更新 K8s 组件」） | **`upgrade-control` / `upgrade-node` 不切 pkgs.k8s.io 源**，跨 minor 必须先在所有节点手工切源（5.0.1）；无 5.0 前置检查自动化；CNI/flannel 升级未沿用本仓库镜像改写；5.4 存储 API 切换无对应动作 |
| 六、基本维护 | `k8s-ops.sh` `status` / `pods` / `describe` / `logs` / `delete` / `certs-check` / `certs-renew` | 基本齐备；`do_drain` 固定带 `--delete-emptydir-data`，比手册（报错后再追加）激进，GUI 提示需讲清 emptyDir 数据丢失风险 |
| 七、etcd 恢复 | `k8s-ops.sh` `etcd-restore`；GUI `kops-etcd-restore` | **冲突最多**：① `systemctl stop kubelet` 在移清单之前（静态 Pod 容器归 containerd 管，停 kubelet 不会杀容器），与手册步骤 2/3 相反；② 从镜像挂载取 `etcdctl` 跑 `snapshot restore`，3.6+ 该命令已移除（要用 `etcdutl`）；③ 无 `--bump-revision --mark-compacted`；④ HA 无路线 A 编排，仅 `--force` 单机恢复后打 WARN，且恢复后清单一次性全部放回、没有「先 etcd、健康后再放 apiserver」的分段；⑤ 无 PKI 备份、无 CM/scheduler 清单回退评估；⑥ 用 `pgrep -x` 而非 `crictl ps` 判断容器退出 |
| 八、关键注意事项 | `docs/README.md` 收录本文；GUI 步骤描述与悬停提示 | 升级步骤在 GUI 被刻意设为单步执行（保留人工检查点，合理），但缺「切源」「升级前预检」「首/次控制面区分」入口；`k8s-update` 与 `kops-upgrade-*` 并列，跨 minor 误点会违反版本偏差 |

### 9.2 建议的落地顺序

> **实施状态（2026-12-26 第一批）**：P0 的 etcd 链路 1–3、跨 minor 前置 1、3 与 P1 的 3 已落地（`k8s-ops.sh` v1.3：`snapshot_cmd_in_pod` 探测、恢复改「先移清单→等容器退出→再停 kubelet」+ `etcdutl` restore 默认带 `--bump-revision/--mark-compacted`、`etcd_pod()` 限定本节点、apt epoch 兼容、`install_k8s_pkgs` 解锁面=安装面、`upgrade-control` 首节点校验+自动备份+drain；顺带修复 `resolve_series_version` 无尾换行与管道 read 子 shell 两个原有 bug；`containerd_version_ok` 按 kubeadm 系列分档）。下表与条目按当时的缺口陈述，供追剩余项时对照。
> **实施状态（2026-12-26 第二批）**：9.1 剩余项已全部落地——`upgrade-precheck`（cgroup v2、时间同步、containerd 按**目标系列**分档、CRI 实测、CNI 二进制+flannel DS、版本偏差、目标镜像清单、pause 对齐）与 `repo-switch`（deb/rhel 两家族，源文件写法复用 `k8s_repo`，只切源不装包）、`k8s-update` 跨 minor 闸（两家族对称，红测 `t_k8s_update_refuses_minor_bump` 转实）、`resolve_upgrade_target` 降级/跳 minor 硬闸（红测转实）、`upgrade-node` 默认 drain（`--no-drain` 退出）+ 首控制面拒绝 + drain `--timeout=5m`（`do_drain` 同步）、升级前自动备份 `/etc/kubernetes/pki`、`etcd-backup --pre-upgrade` 标记（不参与轮转）、装包后 `systemctl daemon-reload`、升级后验收（节点 Ready + kubelet 版本，不过按 `[STATUS] failed` 收尾）、`install_k8s_pkgs` 去掉 `--allow-change-held-packages`。
> **GUI 同步（2026-12-27）**：新增两张步骤卡——向导「切 K8s 软件源到目标系列」（`repo-switch`，GROUP_K8S，每节点角色可用）与「K8s 管理」页「升级前置检查 (只读)」（`kops-upgrade-precheck`，控制面/Worker 都在各自升级区首位）；升级区标题按官方链路改写（切源 → 预检 → plan → 仅首控制面 upgrade-control）；`upgrade-node` 卡片的排水复选框反转为「不排水本机 (--no-drain)」（脚本默认排水）；`builtin_group_snapshot` 步骤数 81→83、分组快照与连跑禁用臂同步。
> **手册化（2026-12-27）**：5.1 步骤 4 展开为 flannel 升级 runbook（路线 A 重跑 `cni` 步骤 / 路线 B 手工改写，含逐字 sed 与升级后验证）；4.3 新增「GUI 逐台编排顺序」——六步标准序列表（切源→预检→首控制面→次控制面→Worker 金丝雀分批→CNI），含通过标志、批量页适用范围与中断续推。**仍未落地**：HA 路线 A 的**自动化**编排（逐台下发仍靠人按 4.3 序列点，保留人工检查点是有意设计）、弃用 API 离线检查（precheck 打提示人工对照 release notes）。

**P0 · 修 `scripts/k8s-ops.sh` 的 etcd 链路**（对应第三节、第七节）
1. `etcdctl_in_pod` 拆出快照类子命令探测：优先容器内 `etcdutl`（3.6+），退回 `etcdctl`（3.5-）；`do_etcd_backup` / `do_etcd_verify` 的校验改走探测结果。
2. `do_etcd_restore` 改为「先移清单 → 等容器退出 → 再停 kubelet」；恢复改用 `etcdutl snapshot restore`（从镜像层取 `etcdutl`；若镜像只有 3.5- 的 `etcdctl` 则退回、且不带 `--bump-revision/--mark-compacted`），默认带 `--bump-revision 1000000000 --mark-compacted`。
3. `etcd_pod()` 限定本节点（HA 下快照必须落本机 hostPath）；HA 按路线 A 给出逐节点编排提示（脚本只在本节点执行，多节点靠 GUI 逐台下发）；恢复后清单分段放回（先 `etcd.yaml`、健康后再放其余）。
4. 配套测试：`k8s-ops.bats` 目前**没有任何 etcd 备份/恢复用例**——改停服顺序、换 `etcdutl`、加 flag 都必须补用例，尤其钉住「先移清单、等容器退出、再停 kubelet」的顺序与 `etcdutl` 探测分支。

**P0 · 补跨 minor 前置**（对应 5.0、5.0.1）
1. `resolve_series_version` 在 awk 匹配**之前**剥掉 apt 版本串的 `1:` epoch（带 epoch 时当前写法连匹配都过不了，直接 `no package found`）。
2. 新增 `upgrade-precheck`（cgroup v2、containerd ≥2.0、CRI 实测、CNI 兼容、弃用 API）与 `repo-switch`（**只能切本机源**——脚本只在自己所在的节点上运行；其余节点靠 GUI 逐台下发或按 5.0.1 手工）；或让 `upgrade-*` 在 `-k` 换系列时先切本机源并刷新索引，跨节点切源在 GUI/手册层完成。
3. 同步落地台账 §6 P1：`containerd_version_ok` 按 K8s 系列分档（≥1.36 要求 ≥2.0）。**注意它是生成物**：定义在 `tools/script-src/common.sh`，改完要走 `bash tools/gen-setup.sh` → `bash scripts/__tests__/run.sh gen-parity` → 对应套件 → 重建 GUI。

**P1 · 对齐升级动作**（对应 4.1、5.1–5.3）
1. `upgrade-control` 加「仅首控制面」校验、drain/uncordon 与升级前 etcd 备份；`upgrade-node` 按控制面/Worker 区分顺序。
2. CNI 升级沿用本仓库的 flannel 镜像/CIDR 改写逻辑，不直接套上游原版清单。
3. `install_k8s_pkgs` 按实际安装面解锁，去掉多余的 `apt-mark unhold kubelet kubeadm kubectl`。

**P1 · GUI 同步与交付校验**
1. 新增/修改步骤需同步 `setup-gui/src/steps/builtin.rs` 固定步骤表、`setup-gui/src/ui/k8s_mgmt.rs` 的 `CLUSTER_PROGRESS_STEPS` 与 `k8s_batch_disabled_reason`、`setup-gui/src/ui/mod.rs` 标题、`setup-gui/src/ui/wizard.rs` 断言、`setup-gui/src/steps/mod.rs` 分组映射；`kops-etcd-restore` 帮助文案按 HA 路线 A 更新。
2. 按 `AGENTS.md` 流程验证：`k8s-ops.sh` 是独立脚本，直接改 `scripts/k8s-ops.sh` → `bash -n scripts/k8s-ops.sh` → `bash scripts/__tests__/run.sh k8s-ops` → `bash tools/shellcheck.sh` → WSL 全量 → `cd setup-gui && cargo test && cargo build --release`（脚本内嵌 exe，不重建 GUI 远端拿不到新脚本）。
3. 若顺带改 `k8s-update`，必须改 `tools/script-src/deb.sh` / `rhel.sh` → `bash tools/gen-setup.sh` → `bash scripts/__tests__/run.sh gen-parity` → 对应套件 → 重建 GUI（生成物 `scripts/setup-deb.sh` / `setup-rhel.sh` 勿手改）。

### 9.3 纯手工按本手册实施时的必查与禁区

不修改代码、直接照手册操作时，先做三件手册外的本机核对：

1. 所有节点 `stat -fc %T /sys/fs/cgroup` 必须是 `cgroup2fs`（1.35 起官方弃用 cgroup v1、kubelet 默认拒启）。
2. 目标 ≥1.36 时 `containerd --version` 必须 ≥2.0，并用 `crictl info` 实测 CRI 可用（本仓库 `containerd_version_ok` 已按 kubeadm minor 分档：≤1.35 放行 ≥1.7，≥1.36 拒绝 1.x 并要求 2.x）。
3. 先在**所有节点**按 5.0.1 切 `pkgs.k8s.io` 到目标系列，并备份 etcd（第三节）与 `/etc/kubernetes/pki`（第七节补充）。

**禁区**：跨 minor 升级全程**不要点 GUI「更新 K8s 组件」或跑 `setup-deb.sh` / `setup-rhel.sh` 的 `k8s-update -k <新系列>`**——它会把 kubelet/kubeadm/kubectl 直接推到新系列，早于 `kubeadm upgrade apply`，违反第一节版本偏差。脚本侧已加双闸（2026-12-26）：`k8s-update` 在已装系列与 `-k` 目标不同时直接拒绝；`resolve_upgrade_target` 在装包之前拒绝降级与跳 minor。标准升级链：`repo-switch -k <目标>`（每个节点切源）→ `upgrade-precheck -k <目标>`（只读前置检查）→ `upgrade-control`（仅首控制面：pki + etcd 备份 → apply → drain(5m) → uncordon → 验收）→ `upgrade-node`（其余控制面与 Worker：**默认 drain**(5m) → 升级 → uncordon → 验收；单节点集群或不想排空用 `--no-drain`）。CNI 沿用本仓库改写后的 flannel 清单，不要直接 apply 上游原版。