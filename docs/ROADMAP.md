# 路线图与后续规划（ROADMAP）

> 定位：**单管理员的桌面运维台**——Rust + egui，SSH 直连（免 agent），包装装机脚本链
> （setup-ip / setup-proxy / setup-deb / setup-rhel / kvm-setup / docker 备份）。
> 参考对象的"管理模式浓缩版"：Proxmox 的任务中心、Cockpit 的薄壳哲学、
> Ansible+Semaphore 的模板化与审计、Rancher 的多机总览与控制面/数据面分离思想。
>
> 更新约定：做完一项就把对应条目挪进「已完成基线」并注明日期；新增规划写进对应层级。

---

## 设计原则（做任何新功能前先对照）

1. **薄壳、不建私有状态库**：机器/VM/系统状态永远以远端真实状态为准（libvirt/systemd/os-release），
   GUI 只做展示与缓存，不存第二份真相。上次新工具想"自建 VM 数据库"时，答案是不。
2. **一切长操作走作业系统**：新功能 = 一个 StepDef（内置）或一份 TOML（外置 scripts/），
   执行、并发、取消、看门狗、任务历史全部白送。不要在页面里单独开执行通路。
3. **低接入成本**：纳管已有机器靠 SSH，绝不要求对端装 agent 或重装系统。
4. **先单人桌面，服务端是远期选项**：RBAC/统一认证/集中审计在多人服务端出现之前一律不做。
   为此保留的伏笔：`jobs` / `ssh` / `steps` / `history` 都是独立模块，不焊死在 UI 里。
5. **失败要可见、可重跑、可回放**：任何动作都要能回答"谁/何时/对哪台/结果如何/日志在哪"。

---

## 已完成基线（2026-12）

| 项 | 内容 |
|---|---|
| 作业系统 | 并行信号量 + 连接池 + 取消 + 无输出看门狗 + PTY 代答（netplan try 倒计时等） |
| ① 任务历史 | SQLite 索引 + 日志归档（`%APPDATA%\linux-setup-gui\history\`），历史页检索/回放/重跑；批次归属自动记录；「只重跑失败机器」（从各自第一个失败步骤起） |
| ② 状态契约 | `[STATUS] ok\|changed\|skipped\|failed` 解析（最后出现为准），退出码兜底；`changed/skipped` 按成功推进队列；备份汇总行复核提前到入库前，历史/徽标/队列口径一致 |
| ③ VM 管理 | 全部 VM 操作走作业系统；virsh console 串行控制台（PTY、独立窗口、Ctrl+] 断开）；KVM 操作后清单自动刷新 |
| ④ 快照/克隆 | kvm-setup.sh v1.11 新增 snapshot(-list/-restore/-delete) / clone；GUI 封装为步骤；删除 VM 可选"先打快照、失败即停"链；克隆对话框含 machine-id 警示 |
| ⑤ 结果矩阵 | 批量页机器×步骤着色矩阵，失败格点击跳机器日志 |
| ⑦ 存储展示 | 清单含每 VM 磁盘占用 + 宿主镜像目录 df 行（只读） |
| KVM 多发行版 | kvm-setup.sh v1.16：宿主机家族按能力判定（apt / dnf·yum），x86_64 与 aarch64 可装；GUI 去掉 `ubuntu_only`，宿主机判定改为「qemu 已装 + libvirt 可用」（详见 [KVM多发行版支持计划.md](KVM多发行版支持计划.md)） |
| 密钥治理 | 原「近期项 1」。密码/VM 凭据/代理密码进系统钥匙串（Windows 凭据管理器），state.json 只留标记；密钥参数经 stdin 传给脚本（`via_stdin` + `__SECRET__<key>=`），不出现在命令行与远端 `ps`；脚本用 `---RESULT-BEGIN---` 结果块回传凭据，日志面板/任务历史/trace.log 全程脱敏 |
| 改网络自动回滚 | setup-ip v1.2 / kvm-setup v1.17：变更前挂 N 秒自动还原的定时器（systemd-run，与后端无关），变更本体在独立于会话的子进程里跑；GUI（netguard.rs）用新 SSH 连接确认、连不上重试/等回滚，按结论回放作业收尾。脚本测试含"两份兜底原语逐字一致"的同步用例 |
| 输出契约推广 | 原「建议 3/4」。新增 kvm-setup `inventory` 子命令（GUI 清单改跑它，`---END---` 缺失即判截断）与 oslist 的 `---OSIDS---` 块；Rust 侧不再维护内联 shell 清单命令 |
| 时间同步 | setup-time.sh v1.0（chrony，deb/rhel 双家族，装+配+当场验证）；GUI 向导新增步骤（order 20，位于代理接入 order 12 之后）；探测带 `---TIME---` 段，属性面板/巡检显示「时间: 时区 · 已同步/未同步」 |
| 台账导出 | 侧栏「台账」菜单：机器清单 + 探测现状导出 CSV（带 BOM，Excel 直开）/Markdown；密码永不导出 |
| 其他 | 探测/体检驱动的步骤建议跳过；Join 编排（控制面抓 join → 下发 worker）；定时巡检 |
| 宿主机端口面 | 原「近期规划」第 8 项（2026-12-30）：setup-security.sh v1.1 `port` 子命令（限源放行/--any 显式防呆、22+--any 拒绝归 firewall 管、firewalld/ufw 三分支幂等、changed/skipped 打标）+ `ports` 只读盘点（LISTEN/DNAT/K8s NodePort/NAT VM 四段独立降级，---PORTS--- 块）；GUI sec-port(121)/sec-ports(129) 两卡，盘点表进属性窗口「端口面」段；同日运维台新增「端口维护」子页（盘点表 + 放行/撤销表单，与向导卡共用 app.port_audit 缓存）。DNAT 映射卡留中期 15（需求触发） |
| 作业标记定向击杀（LSG_JOB） | 2026-12-30：超时/看门狗/取消收场原本只 channel.close()，远端进程的 SIGHUP 是尽力而为——实测 apt-get 存活 86 分钟持 dpkg 锁（第二次内核更新无输出超时后的残留）。现 launch_step 给命令注入 `env LSG_JOB=lsgjob-<step>-<ms>` 前缀（sudo -E 保留环境穿透进程链），收场时另发独立连接的定向清理：扫 /proc/*/environ 找带标记的进程 TERM→2s→KILL，残留必然释放；清理作业自身入历史（lsg-kill:<tag>）。覆盖向导/管理页单步与连跑队列（唯一入口 launch_step）；Ad-hoc/运维动作短命令未标。回归网 job_marker_prefix_and_kill_leftovers_body
| 长作业打标（包升级/安装链/镜像备份，LONG_JOB_STEPS 集中名单） | 2026-12-30：更新系统内核实测被全局总超时（默认 1h）掐断后推广 long_job——sys-update / kernel-update / docker-update / k8s-update（包下载几百 MB~GB）与 bk-export / bk-import-load / bk-import-registry / bk-import-harbor / bk-push-images（镜像包 GB 级）总超时下限提到 24h（与 kvm-create 同机制，exec_timeout）；取消与无输出看门狗不受影响。次日推广为集中名单 LONG_JOB_STEPS（builtin.rs 唯一事实来源，20 步）：上述 9 步 + 安装链 docker / containerd-install / k8s / k8s-node-prep / init / cni + K8s 管理 join-cp / join-worker + kops-upgrade-control / kops-upgrade-node——慢链路（实测代理 28kB/s）下 1h 全局上限连正常下载都不够，安装 Docker CE 实测被总超时杀过；回归网 long_job_steps_all_marked_with_timeout_floor（清单驱动 + 去重断言 + 轻量对照组）
| VM 规格调整 | kvm-setup.sh v1.20 `resize` 子命令 + GUI「调整 VM 规格」卡（2026-12-30，KVM 管理页「单台 VM 操作」组，order 65）：内存/CPU 仅关机状态改（virsh setmem/setvcpu --config，运行中拒绝并指路「优雅关机 VM」），磁盘只扩不缩（+增量/绝对值，仅 G 单位；运行中 virsh blockresize 在线扩、关机 qemu-img resize），同值重跑 [skip]、[STATUS] changed/skipped 打标；扩盘后提示 VM 内 growpart + resize2fs/xfs_growfs 扩文件系统（VM 已登记装机目标即可对其执行）；徽章会话级；gen-parity 函数数 124→126 |
| 配置导出/导入 | 原「近期规划」第 6 项（2026-12-30 定稿）：台账菜单新增「配置」——勾选导出（跳板机传递闭包 + 所属分组自动带包，VM 凭据按宿主过滤，cluster 归属不随包悬空置空）+ 合并导入（machine_id 已在跳过、同 IP:port 不同 id 跳过、悬空跳板置直连并提示，无整体替换）；导出前与落盘同一套脱敏（密码/口令/via_stdin 参数密钥清空、钥匙串标记重置），导入后重填密码勾记住即入新机钥匙串；history 不随包（作业流水属本机，整目录手拷即可搬迁）。产物为单文件 JSON（`config_io.rs` 纯逻辑 5 组单测），比原 zip 设想轻；无 GUI 应急路径即 `scripts/README.md` 本身 |

---

## 近期规划（下一步就做，都是小刀）

1. **步骤级自动重试**
   StepDef / TOML 注册表加 `retries` + `retry_backoff_secs` 字段，波动类步骤
   （下载云镜像、apt/dnf 换源、curl 体检）失败自动重试 N 次；历史里记为最后一次的结果。
2. **脚本侧打标推广**
   GUI 已能解析 `[STATUS]`，但脚本还没打。给 setup-deb/rhel（docker/k8s 已装 → skipped、
   mirror 已是目标源 → skipped）、setup-proxy（已有代理配置 → skipped）、kvm-setup
   （install 已装、start 已在运行 → skipped）的关键路径打标。打标完成前，GUI 的退出码兜底已保证行为不变。
3. **快照浏览器**
   `snapshot-list --name` 输出定界解析进清单行（快照数徽标 + 展开列表），
   行内恢复/删除，替代现在"手敲 tag"的 kvm-snapshot-restore 卡片。
4. **图形控制台**
   串行口只看得到内核输出（需 VM 配 console=ttyS0）；补一个"图形控制台"按钮，
   调起 `virt-viewer qemu+ssh://user@host/system?vm=<name>`（remote-viewer），零新依赖。
5. **主机指纹 TOFU**（替代 AcceptAll）
   首次连接记录指纹进 state.json；之后指纹变化即弹窗确认
   （"可能重装系统 / IP 被复用 / 中间人"）。known_hosts 的标准模型，
   `ssh/real.rs` Handler 内约百行。附带价值：抓"VM 重建后 IP 复用连错机器"这类内网高频事故。
7. **openEuler / 国产 RHEL 血统支持**（2026-12-26 评审遗留，已拍板：国产系统要支持）
   **2027-01-01 真机核实（WSL openEuler 25.09），原假设有多处不成立**：24.03 LTS 的 os-release 带 `ID_LIKE`，
   `detect_distro` 能放行；**25.09 起 os-release 没有 `ID_LIKE` 这一行，`detect_distro` 直接拒绝**
   （`Rocky/AlmaLinux/RHEL/CentOS/Fedora only, detected: openEuler 25.09`）——openeuler.bats 用的夹具是 24.03 的文件，
   所以套件绿、真机一步都跑不了。25.09 仍是 dnf4（4.16.2）+ `/etc/yum.repos.d`，`/usr/share/dnf5/repos.d` 布局不存在；
   dnf4 的三项（代际助手、exclude 绕过、版本解析出 1.37.4）在它上面实测通过。下游缺口（真查）：docker-ce 没有
   openEuler 源，脚本拼的 `centos/$releasever` 在 25.09 上必 404；自家仓库（含 EPOL）只有 containerd 1.6.22 /
   moby-engine 25.0.7 / docker-engine 18.09，低于 1.7 门槛，更达不到 1.36+ 要求的 2.x；pkgs.k8s.io 的 rpm 路径不带
   `$releasever`，应可直接用。待定：容器运行时走静态二进制还是 moby。接入顺序：① 显式认 `ID=openEuler` +
   装不了的动作提前 `die "not supported yet"`；② 换源映射到 openEuler 自己的镜像站（§2.4 第 3 步）；
   ③ 仓库映射表（§2.4 第 4 步）与容器运行时路线；每步补 openeuler.bats（夹具改用 25.09 的 os-release）。
   **2027-01-01 进展**：① 已落地（脚本 detect_distro + GUI parse_os_release 显式认 `ID=openEuler`；装运行时动作提前 `die ... not supported yet`）；
   ② 已落地（`do_mirror` 映射 `<mirror>/openeuler/`，WSL openEuler 25.09 真机换源+makecache 验证通过）；③ 仍后置（见《openEuler容器运行时选型调研.md》）。

## 中期规划（规模驱动：机器过了 30 台再动）

8. **变量分层**（本次顺延的 ⑥）：全局 → 分组 → 机器 逐层覆写 mirror/proxy/DNS 等参数，
   模板占位符从解析链取值。做完后"模板"才成为 Semaphore 意义上的可复用资产。
9. **总览页（fleet dashboard）**：后台定时巡检结果落缓存，机器列表瞬时渲染 + 健康状态标老化时间，
   聚合直连/代理不通、探测失败机器（Rancher fleet 视图的桌面版）。原则：不改变"以真实状态为准"，
   缓存只做展示层。
10. **批量编排增强**：失败机器自动隔离（连续 N 次连不上的机器在批量页默认跳过、可手动解封；
    死机不隔离会占住并行信号量直到 SSH 超时，批量越跑越慢）；批量结果导出 CSV；批次命名。
11. **存储管理**（只读展示的延伸）：qcow2 在线扩容、镜像文件列表/回收（结合快照链大小展示）。
12. **定时任务**：任意"步骤模板 + 机器集合"的 cron 式调度（Semaphore schedules 模式），
    定时巡检是其特例，实现时反转为通用机制。
13. **机器清单批量导入/导出**：粘贴/CSV 一次加多台（host/port/user/分组/模板列）；
    导出为脱敏清单（多人各自一份 exe 管同一批机器的"伪多人"方案，见决策记录）。
14. **K8s 跨机一键编排（控制面 → 全部 worker）**——本机连跑已落地，跨机留作后续改进：
    - **已有能力**：KVM 管理页白名单连跑（`kvm-img-url → kvm-create → kvm-list`，仅宿主机级/非破坏性步骤；
      单台 VM 操作、改网络、销毁卸载的复选框置灰并说明原因）；K8s 管理页本机连跑
      （控制面 `init → cni → join-cp`、worker `k8s-node-prep → join-worker`，均复用
      `start_run_queue` 的 per-machine 串行队列；join 命令未缓存时 worker 的 join 不可入队/不可连跑）。
    - **缺口**：现有 `App.run_queue` 按 `machine_id` 隔离，只表达单机步骤队列，无法表达
      "控制面链路全部成功 → join 命令已缓存且 master Ready → 再触发各 worker 队列"的跨机依赖。
    - **建议设计**：在 `App` 增加轻量级编排状态（pipeline，按 `cluster_id` 存），阶段固定为：
      ① 控制面链（`init → cni → join-cp`，跑在控制面 `machine_id` 上，优先复用 `run_queue`）；
      ② 等待/校验（join 命令已写入 `state.join_commands`、`kubectl get nodes` 显示控制面 Ready）；
      ③ 逐台/并行 worker 链（每台 `k8s-node-prep → join-worker`，各自走本机队列）；
      ④ 汇总（成功/失败台数，失败项可一键重跑，批次/历史用现有 `begin_batch`/`end_batch` 归档）。
    - **约束与边界**：仍以单机 `StepDef` 为原子单位（不新增脚本）；失败策略沿用 `continue_on_fail`；
      取消/停止需能取消当前阶段并清空后续阶段；`reset` 控制面应使编排失效并提示重新生成 join 命令；
      不自动跨过 `kops-*` 升级步骤（有人工检查点）。
    - **落地点**：`setup-gui/src/app.rs`（编排状态机与队列推进钩子）、`setup-gui/src/ui/k8s_mgmt.rs`
      （集群动作区「一键初始化并加入全部 worker」入口与进度展示）、`docs/ROADMAP.md` 本文档。
15. **NAT VM 端口映射（DNAT，KVM 管理页）**——需求触发才做：现场出现"NAT VM 要对外服务、
    又不想改桥接"。注意典型反代场景（宿主机 nginx → NAT 内 tomcat）不需要它：宿主机本身是
    virbr0 网段成员，出方向直达 VM，天然绕开 DNAT；只有"外部直连 VM 端口"才需要映射。
    归 KVM 页而非运维侧：目标 IP 是 VM 的事实（domifaddr/租约/VM 生命期一体）。
    动手必须一次解决三件事：①持久化——裸 iptables 重启即丢，firewalld 默认关闭且可能被
    sec-firewall 重新拉起（语义冲突见《环境运维安全手册》），方案先定并与 firewalld 两种状态
    共存；②租约钉死——NAT VM 的 IP 是 DHCP，先 virsh net-update 钉 MAC→IP，IP 一变映射指到
    空气；③冲突预检——入队预检拦宿主机端口冲突（NodePort 段 30000-32767 / 其他映射 / 本地
    服务），按惯例"可预判失败必须在预检拦下"；映射默认带限源下发（参照 sec-firewall 的
    22 限源模式），不做裸 0.0.0.0 映射。

## 规模前兆指标（提前于中期项观察）

盯两个数：**一轮巡检的总时长**、**批量页从点执行到全完成的时长**。
超阈值（如巡检 > 10 分钟）先做中期 9/10（缓存+隔离），还不够才触发远期服务端。

### 故意不补的短板（不做清单）

- **VM HA / SDN / 存储池 / 在线迁移**：解决的是多宿主集群问题，该问题出现前不做；
  唯一例外是冷迁移（关机 VM 换宿主机，virsh define + 拷盘），下线宿主机时再说。
- **桌面端 RBAC / 多用户**：伪需求先由脱敏清单导出兜底；真需求即服务端触发条件。
- **MFA / 客户端证书**：服务端出现之前不做。
- **libvirt 原生 API**：Windows 无像样客户端库，SSH + 定界符输出解析是**正确的架构**而非妥协；
  稳定性靠契约（定界符 + golden 单测 + 解析失败降级）保证。

## 远期规划（触发条件驱动，不是时间驱动）

12. **可选常驻服务端**——触发条件：团队共用（≥2 人）、需要集中审计、或机器规模让 SSH 扇出吃力。
    形态：独立 Rust 守护进程（复用 jobs/ssh/steps/history 模块）+ GUI 变客户端；
    此时才引入统一认证与 RBAC（Rancher 模式）。桌面纯本机形态必须始终可用（服务端只是可选）。
13. **集群级视图**：K8s 节点状态跨机器聚合（`kubectl get nodes` 汇总）、
    KVM 宿主机资源池视角（各宿主 VM 密度/资源余量对比）。

---

## 已知边界（记录在案，改动需明确理由）

- **主机指纹 AcceptAll**：由近期项 5（TOFU）解决；在那之前保持内网工具定位。
- **密码的残留暴露面**（钥匙串落地后剩下的三处，都有明确理由）：
  ① 钥匙串不可用的机器上退回明文 state.json（与旧版一致，设置页会提示）；
  ② 升级前已写进宿主机备注/历史日志归档的明文密码不会自动清理——历史归档按"可回放"设计，不做改写；
  ③ 体检/换源步骤命令行里的代理 URL 在远端 `ps` 上短暂可见（本机 trace.log 已打码）——
  要彻底消除需把代理也改成 stdin 传入，等更多脚本采用 `via_stdin` 约定后一并处理。
- **串行控制台**：PTY 固定 200x50；VM 未配 `console=ttyS0` 时只有 cloud-init 阶段有输出；
  同一时间只支持一个会话。
- **克隆 machine-id**：virt-clone 不改 guest machine-id，同 NAT 段可能同 IP
  （克隆对话框已警示；修复命令在对话框与脚本输出里都有）。
- **跳板机仅一级**（等价 ssh -J）；更多层时直接把中间机器配置成跳板链需求出现再议。
- **快照为内部快照**（qcow2 内嵌）：适合本工具规模；外部快照（qcow2 外链文件）不打算支持。
- **clone 拒绝克隆运行中的 VM**：磁盘一致性优先于便利，这是故意设计不是缺陷。
- **管理平面单点**（exe 在一台 PC）：单管理员工具谈 HA 是伪命题；兜底 =
  配置导出/导入（已完成基线，2026-12-30）+ 无 GUI 应急路径（`scripts/README.md`）。管理员本人不可用时的答案在文档不在代码。

## 关键决策记录（为什么这么做）

| 决策 | 理由 |
|---|---|
| 半自研，不用 AWX/Semaphore | AWX = Django+Angular+Postgres+Redis 的服务端全家桶，为几十人团队设计；单管理员桌面工具套它是负重前行。virt-manager 证明小工具活得很好 |
| 薄壳不建 VM 数据库 | Cockpit 哲学：UI 改 = 手改配置，永不漂移；virsh/libvirt 永远是真源 |
| 历史日志归档为文件、DB 只存索引 | 数据库不膨胀；单文件可直接另存/归档；清空历史=删目录 |
| 失败重跑"从失败步骤起"而非整队重跑 | 已成功的步骤重跑虽多数幂等，但省时间是实打实的；配合状态契约，skipped/changed 不算失败 |
| clone/snapshot-restore 强制确认或 -y | 破坏性/大 IO 操作，GUI 对话框即确认、CLI 交互再问一次、非交互必须显式 -y，三层口径一致 |
| SSH + 定界符解析而非 libvirt 原生 API | Windows 无像样 libvirt 客户端库；契约化输出（定界符 + golden 单测 + 解析失败降级）是正确架构而非妥协 |
| "伪多人"用脱敏清单导出兜底，不做桌面端 RBAC | 几个人各自一份 exe 管同一批机器已覆盖绝大多数诉求；RBAC 是共享审计需求的产物，属于服务端触发条件 |
| 短板分类处理：两个近期真做（钥匙串已落地 / TOFU 待做）、两个中期顺延（缓存/隔离）、两个故意不补（广度/多人） | 六个短板不是六件要补的活；向大产品的方向长 = 在自己弱的轴上竞争、丢掉强的轴 |
