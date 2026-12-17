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
| 其他 | 探测/体检驱动的步骤建议跳过；Join 编排（控制面抓 join → 下发 worker）；定时巡检 |

---

## 近期规划（下一步就做，都是小刀）

1. **凭证进系统钥匙串**（优先级最高）
   现状："记住密码"把明文写进 state.json，是当前唯一安全隐患。
   方案：`keyring` crate 写 Windows Credential Manager（macOS Keychain / libsecret 同理），
   state.json 只存"是否有凭证"标记。改动小、收益大。
2. **步骤级自动重试**
   StepDef / TOML 注册表加 `retries` + `retry_backoff_secs` 字段，波动类步骤
   （下载云镜像、apt/dnf 换源、curl 体检）失败自动重试 N 次；历史里记为最后一次的结果。
3. **脚本侧打标推广**
   GUI 已能解析 `[STATUS]`，但脚本还没打。给 setup-deb/rhel（docker/k8s 已装 → skipped、
   mirror 已是目标源 → skipped）、setup-proxy（已有代理配置 → skipped）、kvm-setup
   （install 已装、start 已在运行 → skipped）的关键路径打标。打标完成前，GUI 的退出码兜底已保证行为不变。
4. **快照浏览器**
   `snapshot-list --name` 输出定界解析进清单行（快照数徽标 + 展开列表），
   行内恢复/删除，替代现在"手敲 tag"的 kvm-snapshot-restore 卡片。
5. **图形控制台**
   串行口只看得到内核输出（需 VM 配 console=ttyS0）；补一个"图形控制台"按钮，
   调起 `virt-viewer qemu+ssh://user@host/system?vm=<name>`（remote-viewer），零新依赖。

## 中期规划（规模驱动：机器过了 30 台再动）

6. **变量分层**（本次顺延的 ⑥）：全局 → 分组 → 机器 逐层覆写 mirror/proxy/DNS 等参数，
   模板占位符从解析链取值。做完后"模板"才成为 Semaphore 意义上的可复用资产。
7. **总览页（fleet dashboard）**：后台定时巡检结果落缓存，机器列表瞬时渲染 + 健康状态标老化时间，
   聚合直连/代理不通、探测失败机器（Rancher fleet 视图的桌面版）。原则：不改变"以真实状态为准"，
   缓存只做展示层。
8. **批量编排增强**：失败机器自动隔离（连续 N 次连不上的机器在批量页默认跳过、可手动解封）；
   批量结果导出 CSV；批次命名。
9. **存储管理**（只读展示的延伸）：qcow2 在线扩容、镜像文件列表/回收（结合快照链大小展示）。
10. **定时任务**：任意"步骤模板 + 机器集合"的 cron 式调度（Semaphore schedules 模式），
    定时巡检是其特例，实现时反转为通用机制。
11. **机器清单批量导入**：粘贴/CSV 一次加多台（host/port/user/分组/模板列）。

## 远期规划（触发条件驱动，不是时间驱动）

12. **可选常驻服务端**——触发条件：团队共用（≥2 人）、需要集中审计、或机器规模让 SSH 扇出吃力。
    形态：独立 Rust 守护进程（复用 jobs/ssh/steps/history 模块）+ GUI 变客户端；
    此时才引入统一认证与 RBAC（Rancher 模式）。桌面纯本机形态必须始终可用（服务端只是可选）。
13. **集群级视图**：K8s 节点状态跨机器聚合（`kubectl get nodes` 汇总）、
    KVM 宿主机资源池视角（各宿主 VM 密度/资源余量对比）。

---

## 已知边界（记录在案，改动需明确理由）

- **主机指纹 AcceptAll**：内网工具定位；要改就在 `ssh/real.rs` 的 Handler 里做 known-hosts。
- **state.json 明文密码**：由近期项 1（钥匙串）解决。
- **串行控制台**：PTY 固定 200x50；VM 未配 `console=ttyS0` 时只有 cloud-init 阶段有输出；
  同一时间只支持一个会话。
- **克隆 machine-id**：virt-clone 不改 guest machine-id，同 NAT 段可能同 IP
  （克隆对话框已警示；修复命令在对话框与脚本输出里都有）。
- **跳板机仅一级**（等价 ssh -J）；更多层时直接把中间机器配置成跳板链需求出现再议。
- **快照为内部快照**（qcow2 内嵌）：适合本工具规模；外部快照（qcow2 外链文件）不打算支持。
- **clone 拒绝克隆运行中的 VM**：磁盘一致性优先于便利，这是故意设计不是缺陷。

## 关键决策记录（为什么这么做）

| 决策 | 理由 |
|---|---|
| 半自研，不用 AWX/Semaphore | AWX = Django+Angular+Postgres+Redis 的服务端全家桶，为几十人团队设计；单管理员桌面工具套它是负重前行。virt-manager 证明小工具活得很好 |
| 薄壳不建 VM 数据库 | Cockpit 哲学：UI 改 = 手改配置，永不漂移；virsh/libvirt 永远是真源 |
| 历史日志归档为文件、DB 只存索引 | 数据库不膨胀；单文件可直接另存/归档；清空历史=删目录 |
| 失败重跑"从失败步骤起"而非整队重跑 | 已成功的步骤重跑虽多数幂等，但省时间是实打实的；配合状态契约，skipped/changed 不算失败 |
| clone/snapshot-restore 强制确认或 -y | 破坏性/大 IO 操作，GUI 对话框即确认、CLI 交互再问一次、非交互必须显式 -y，三层口径一致 |
