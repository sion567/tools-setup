//! K8s 管理页：按集群编排生命周期动作（① 初始化 → ② 加入 → ③ 升级 → ④ 销毁）。
//! 集群是独立实体（model::Cluster），与分组（项目/资产维度）平行：成员记在
//! Machine.cluster_id，一台机器可以既属于某项目组、又是某集群成员。
//! 步骤本体是 builtin::K8S_MGMT_STEPS（向导/批量页隐藏，见 is_k8s_mgmt_step）；
//! 执行复用 wizard::step_card（参数/预览/确认弹窗）与 App::launch_step，
//! join 命令按集群 id 缓存（state.join_commands）——本页把
//! "哪步在哪台跑、按什么顺序"变成界面引导，脚本与执行链零改动。

use crate::app::App;
use crate::model::{Cluster, Group, Machine, Role, StepStatus};
use crate::steps::{builtin, find_step};
use crate::ui::machine_combo::{machine_parents, pick_tree};
use std::collections::BTreeSet;

pub struct K8sMgmtState {
    /// 集群索引；-1 = 未手动选过（渲染时自动挑第一个含控制面的集群）
    pub cluster_sel: i32,
    /// 成员管理弹窗（树形勾选）开关
    pub pick_open: bool,
    /// 弹窗里勾选的机器 id（打开时预勾现有成员；确定 = 整份成员清单）
    pub pick_sel: BTreeSet<String>,
    /// 「查看节点状态」只显示当前选中机器对应的节点行
    pub only_selected_node: bool,
    /// 成员表筛选关键字（名称/IP/用户/角色）
    pub member_filter: String,
}

impl Default for K8sMgmtState {
    fn default() -> Self {
        Self {
            cluster_sel: -1,
            pick_open: false,
            pick_sel: BTreeSet::new(),
            only_selected_node: false,
            member_filter: String::new(),
        }
    }
}

/// 控制面侧的步骤，按执行顺序：init 前只读环境预检 → init → cni → join-cp（抓取 join 命令存入集群）
const CP_INIT_STEPS: [&str; 4] = ["init-precheck", "init", "cni", "join-cp"];
/// 与"这台机器在集群里做到哪一步"绑定的进度步骤：reset 成功或移出集群后全部作废，
/// 否则成员表的「初始化/加入/升级节点」徽章还亮着旧 ✓，看起来像操作没生效
const CLUSTER_PROGRESS_STEPS: [&str; 12] = [
    "init-precheck",
    "init",
    "cni",
    "join-cp",
    builtin::NATIVE_JOIN_WORKER,
    "kops-upgrade-plan",
    "kops-upgrade-control",
    "kops-drain",
    "kops-uncordon",
    "kops-upgrade-node",
    "kops-workload-on",
    "kops-workload-off",
];
/// 控制面侧的升级步骤：先只读 precheck/plan，再升控制面；drain/uncordon 是升级伴生动作。
/// repo-switch（向导 GROUP_K8S 卡片）不在本组：它是每个节点都要先做的切源动作
const CP_UPGRADE_STEPS: [&str; 5] = [
    "kops-upgrade-precheck",
    "kops-upgrade-plan",
    "kops-upgrade-control",
    "kops-drain",
    "kops-uncordon",
];
/// worker 侧升级：预检 + kubeadm upgrade node（控制面必须先升；切源在向导 repo-switch 卡片）
const WORKER_UPGRADE_STEPS: [&str; 2] = ["kops-upgrade-precheck", "kops-upgrade-node"];
/// worker 侧本机连跑步骤（按顺序）：节点准备 → 加入集群
const WORKER_PREP_JOIN_STEPS: [&str; 2] = ["k8s-node-prep", builtin::NATIVE_JOIN_WORKER];

/// 当前角色可「连跑勾选步骤」的步骤（按执行顺序）：控制面 init → cni → join-cp，
/// worker 节点准备 → join。升级/运维/重置等仍按提示单步执行。
pub(crate) fn k8s_batch_steps_for_role(role: Role) -> &'static [&'static str] {
    match role {
        Role::ControlPlane => &CP_INIT_STEPS,
        Role::Worker => &WORKER_PREP_JOIN_STEPS,
        Role::Standalone => &[],
    }
}

/// 不可连跑的原因（可连跑返回 None），用于置灰复选框的悬停提示
pub(crate) fn k8s_batch_disabled_reason(step_id: &str, has_join_cmd: bool) -> Option<&'static str> {
    match step_id {
        "init-precheck" | "init" | "cni" | "join-cp" | "k8s-node-prep" => None,
        builtin::NATIVE_JOIN_WORKER if has_join_cmd => None,
        builtin::NATIVE_JOIN_WORKER => {
            Some("所属集群还没有 join 命令：先在控制面执行「生成 worker join 命令」，再连跑节点准备+加入")
        }
        "reset" => Some("重置会清空本机集群数据：必须单步执行并确认，不能连跑"),
        "kops-upgrade-node"
        | "kops-upgrade-precheck"
        | "kops-upgrade-plan"
        | "kops-upgrade-control"
        | "kops-drain"
        | "kops-uncordon" => Some("升级步骤有官方顺序与人工检查点：当前请按提示单步执行"),
        _ => Some("该步骤暂不参与本机连跑：请单步执行"),
    }
}

/// 当前操作目标已勾选且允许连跑的步骤（按固定顺序）
pub(crate) fn k8s_selected_batch_steps(m: &Machine, has_join_cmd: bool) -> Vec<String> {
    k8s_batch_steps_for_role(m.role)
        .iter()
        .filter(|sid| k8s_batch_disabled_reason(sid, has_join_cmd).is_none())
        .filter(|sid| m.enabled_steps.contains(**sid))
        .map(|sid| sid.to_string())
        .collect()
}

/// 当前角色的标准连跑链（忽略勾选）：控制面 init→cni→join-cp；worker 节点准备→join
pub(crate) fn k8s_standard_batch_steps(role: Role) -> Vec<String> {
    k8s_batch_steps_for_role(role).iter().map(|sid| sid.to_string()).collect()
}

/// 把该角色标准连跑链预勾选到机器：先让操作者看清具体步骤，
/// 再点「连跑勾选步骤」执行（不直接入队）。
pub(crate) fn preselect_standard_chain(m: &mut Machine, role: Role) {
    for sid in k8s_batch_steps_for_role(role) {
        m.enabled_steps.insert((*sid).to_string());
    }
}

/// 清掉一台机器的集群生命周期进度（reset 成功 / 移出或转入别的集群后调用）。
/// 保留 reset 自身的完成状态（成员表据此显示「已重置」），重新 init 时再清掉。
pub(crate) fn clear_cluster_progress(m: &mut Machine) {
    for sid in CLUSTER_PROGRESS_STEPS {
        m.step_states.remove(sid);
    }
}

/// init 成功 = 这台控制面开始建新集群：上一轮的 CNI/join/升级/销毁记录都作废。
/// 保留本次 init 前刚跑过的 `init-precheck` 结果——否则收尾插入 init Ok 后，
/// 预检卡片反而被清成灰色「未执行」，看起来像预检没生效。
pub(crate) fn clear_progress_before_init(m: &mut Machine) {
    let precheck = m.step_states.get("init-precheck").cloned();
    clear_cluster_progress(m);
    m.step_states.remove("reset");
    if let Some(st) = precheck {
        m.step_states.insert("init-precheck".into(), st);
    }
}

/// reset 成功后的状态联动（纯数据层）：清掉该机的集群进度；若它曾是控制面，
/// 返回所属集群 id（调用方据此清掉已失效的 join 命令缓存）。
pub(crate) fn apply_reset_progress(
    state: &mut crate::model::AppState,
    machine_id: &str,
) -> Option<String> {
    let cp_cluster = state.machine(machine_id).and_then(|m| {
        (m.role == Role::ControlPlane).then(|| m.cluster_id.clone()).flatten()
    });
    if let Some(m) = state.machine_mut(machine_id) {
        clear_cluster_progress(m);
    }
    cp_cluster
}

/// 集群内成员：控制面在前（流水线从控制面开始），其余按名字排
fn members_ordered(machines: &[Machine], cluster_id: &str) -> Vec<Machine> {
    let mut ms: Vec<Machine> = machines
        .iter()
        .filter(|m| m.cluster_id == Some(cluster_id.to_string()))
        .cloned()
        .collect();
    ms.sort_by(|a, b| {
        let ka = (a.role != Role::ControlPlane, a.name.to_lowercase());
        let kb = (b.role != Role::ControlPlane, b.name.to_lowercase());
        ka.cmp(&kb)
    });
    ms
}

/// 操作目标：成员表点选的机器（在本集群内）优先；没选/选的不是本集群成员 →
/// 第一个成员（members_ordered 保证控制面在前，默认落在控制面上）
fn selected_member<'a>(members: &'a [Machine], selected: Option<&str>) -> Option<&'a Machine> {
    if let Some(sid) = selected
        && let Some(m) = members.iter().find(|m| m.id == sid)
    {
        return Some(m);
    }
    members.first()
}

/// 成员表筛选：空关键字全显；否则按名称 / 主机(IP) / 登录用户 / 角色标签子串匹配（忽略大小写）
fn member_matches_filter(m: &Machine, filter: &str) -> bool {
    let f = filter.trim().to_lowercase();
    if f.is_empty() {
        return true;
    }
    m.name.to_lowercase().contains(&f)
        || m.host.to_lowercase().contains(&f)
        || m.username.to_lowercase().contains(&f)
        || m.role.label().to_lowercase().contains(&f)
}

/// 机器在 K8s 里的 Node 名：优先节点准备 / init 里填的主机名，
/// 否则按 GUI 动态默认规则取机器名（仅合法小写 DNS 名才用）
pub(crate) fn node_name_of(m: &Machine) -> String {
    let explicit = m
        .params
        .get("k8s-node-prep")
        .and_then(|p| p.get("hostname"))
        .or_else(|| m.params.get("init").and_then(|p| p.get("hostname")))
        .map(|s| s.trim())
        .filter(|s| !s.is_empty());
    match explicit {
        Some(s) => s.to_string(),
        None => crate::steps::dynamic_param_default(m, "init", "hostname").unwrap_or_default(),
    }
}

fn is_ip_literal(s: &str) -> bool {
    let s = s.trim();
    if s.contains(':') {
        return true;
    }
    let parts: Vec<&str> = s.split('.').collect();
    parts.len() == 4 && parts.iter().all(|p| !p.is_empty() && p.chars().all(|c| c.is_ascii_digit()))
}

/// 单台机器的 /etc/hosts 映射行（"<IP> <Node 名>"）。
/// IP 优先取探测到的主 IP，其次取纯 IP 字面量的 SSH host；Node 名取
/// node-prep/init 显式值，回落机器名（合法 DNS 名才认）；推不出的返回 None。
fn machine_hosts_entry(m: &Machine) -> Option<String> {
    let probe_ip = m.probe.as_ref().map(|p| p.primary_ip.trim()).unwrap_or("");
    let ip = if is_ip_literal(probe_ip) {
        probe_ip
    } else if is_ip_literal(&m.host) {
        m.host.trim()
    } else {
        return None;
    };
    let node = node_name_of(m);
    if node.is_empty() || node == "localhost" {
        return None;
    }
    Some(format!("{ip} {node}"))
}

/// 所属集群全部成员的 /etc/hosts 映射行（每行 "<IP> <Node 名>"）。
/// 无法推断 IP / Node 名的成员跳过。
pub(crate) fn cluster_hosts_entries(
    state: &crate::model::AppState,
    cluster_id: Option<&str>,
) -> String {
    let Some(cid) = cluster_id else { return String::new() };
    let mut out = Vec::new();
    for m in &state.machines {
        if m.cluster_id.as_deref() != Some(cid) {
            continue;
        }
        if let Some(line) = machine_hosts_entry(m) {
            out.push(line);
        }
    }
    out.join("\n")
}

/// 「配置集群 hosts 解析」entries 空参的推导结果。Err 文案直接给 toast/日志。
/// 卡片预填（param_dynamic_default）只在渲染期带入，连跑/单步执行走 ensure_params
/// 拿不到 AppState——留空就会把空参命令发到远端，hosts-add 以 "no entries given"
/// exit 1（现场踩过）。执行/入队预检统一走这里补齐。
///
/// 未归属集群（单机装机不走「K8s 管理」页的集群功能，cluster_id 永远为空）：
/// 没有"跨节点互认"可补，退化为本机自解析——节点准备/init 已写过同一映射，
/// 幂等无害；连本机映射都推导不出（无 IP、机器名非法且没填过 Node 名）才报错。
pub(crate) fn derive_cluster_hosts_entries(
    state: &crate::model::AppState,
    m: &Machine,
) -> Result<String, String> {
    let entries = match m.cluster_id.as_deref() {
        Some(cid) => cluster_hosts_entries(state, Some(cid)),
        None => machine_hosts_entry(m).unwrap_or_default(),
    };
    if entries.is_empty() {
        Err(match m.cluster_id.as_deref() {
            Some(_) => {
                "无法推导集群 hosts 映射：请先探测集群成员的主 IP、为每台机器设置合法主机名\
                 （或在「配置集群 hosts 解析」参数里手填每行 'IP 主机名'）"
                    .to_string()
            }
            None => {
                format!(
                    "机器「{}」未归属集群，且推导不出本机映射：需要连接地址为 IP（或先跑探测）、\
                     机器名为合法 DNS 名（或在「节点准备」里填过 Node 名）；\
                     也可在「配置集群 hosts 解析」参数里手填每行 'IP 主机名'",
                    m.name
                )
            }
        })
    } else {
        Ok(entries)
    }
}

/// 执行前补种 k8s-hosts 的 entries：留空（未手填）时注入集群推导结果，已手填的不动。
pub(crate) fn fill_cluster_hosts_entries(
    state: &mut crate::model::AppState,
    machine_id: &str,
) -> Result<(), String> {
    let Some(m) = state.machine(machine_id) else {
        return Ok(());
    };
    let filled = m
        .params
        .get("k8s-hosts")
        .and_then(|p| p.get("entries"))
        .map(|v| !v.trim().is_empty())
        .unwrap_or(false);
    if filled {
        return Ok(());
    }
    let entries = derive_cluster_hosts_entries(state, m)?;
    if let Some(mm) = state.machine_mut(machine_id) {
        mm.params
            .entry("k8s-hosts".to_string())
            .or_default()
            .insert("entries".to_string(), entries);
    }
    Ok(())
}

/// 「查看节点状态」命令：在控制面执行 `kubectl get nodes -o wide`；
/// only_selected=true 时用 awk 只保留表头与选中机器对应的节点行，
/// 匹配选中机器的 host（IP/主机名）、node-prep/init 里填的 Node 名，
/// 以及 `-o wide` 的 INTERNAL-IP / EXTERNAL-IP 列。
fn k8s_nodes_cmd(only_selected: bool, m: &Machine) -> String {
    let base = "KUBECONFIG=/etc/kubernetes/admin.conf kubectl get nodes -o wide";
    if !only_selected {
        return base.to_string();
    }
    let host = m.host.trim();
    let node = node_name_of(m);
    let host_q = crate::util::shell_quote(host);
    let node_q = crate::util::shell_quote(&node);
    format!(
        "{base} | awk -v host={host_q} -v node={node_q} \
         'NR==1 {{ print; next }} \
          $1==node || $1==host || $6==host || $7==host {{ print; found=1 }} \
          END {{ if (!found && NR>1) print \"  (no node matched host=\" host \" node=\" node \")\" }}'"
    )
}

/// 未手动选过集群（cluster_sel = -1）时，默认挑第一个含控制面的集群；没有则 0
fn default_cluster_idx_of(clusters: &[Cluster], machines: &[Machine]) -> usize {
    clusters
        .iter()
        .position(|c| {
            machines
                .iter()
                .any(|m| m.cluster_id == Some(c.id.clone()) && m.role == Role::ControlPlane)
        })
        .unwrap_or(0)
}

/// 成员勾选树：层级 = jump_via（深链/成环机器自动提根，见 machine_parents），
/// 行 = 复选框 + 名字（IP·角色区分重名）+ 已属集群标记。
/// 成员勾选行的行尾说明：IP·角色（重名机器靠它区分）+ 已属其他集群标记
fn member_suffix(clusters: &[Cluster]) -> impl Fn(&Machine) -> String + '_ {
    move |m: &Machine| {
        let owned = m
            .cluster_id
            .as_ref()
            .and_then(|c| clusters.iter().find(|x| x.id == *c))
            .map(|c| format!("　已属 {}", c.name))
            .unwrap_or_default();
        format!("（{}·{}）{}", m.host, m.role.label(), owned)
    }
}

/// 把勾选清单落成成员归属：勾上的进本集群（属其他集群 = 转入），清单里没有的
/// 原成员移出；返回改动台数。语义 = 勾选清单就是整份成员名单。
fn apply_membership(machines: &mut [Machine], cluster_id: &str, sel: &BTreeSet<String>) -> usize {
    let mut changed = 0;
    for m in machines {
        let want = sel.contains(&m.id);
        let cur = m.cluster_id.as_deref() == Some(cluster_id);
        if want != cur {
            // 离开原集群（移出/转入别的集群）：原集群的初始化/加入/升级进度作废
            if m.cluster_id.is_some() {
                clear_cluster_progress(m);
            }
            m.cluster_id = if want { Some(cluster_id.to_string()) } else { None };
            changed += 1;
        }
    }
    changed
}

/// 「从分组导入」候选：含有控制面成员的组 → (组 id, 组名, 成员机器 id)。
/// 已导入过的组跳过——其控制面成员都已有 cluster_id 时视为已导入。
fn import_candidates(groups: &[Group], machines: &[Machine]) -> Vec<(String, String, Vec<String>)> {
    let mut out = Vec::new();
    for g in groups {
        let members: Vec<String> = machines
            .iter()
            .filter(|m| m.group_id == Some(g.id.clone()))
            .map(|m| m.id.clone())
            .collect();
        if members.is_empty() {
            continue;
        }
        let has_cp = machines
            .iter()
            .any(|m| m.group_id == Some(g.id.clone()) && m.role == Role::ControlPlane);
        let imported = machines.iter().all(|m| {
            m.group_id != Some(g.id.clone())
                || m.role != Role::ControlPlane
                || m.cluster_id.is_some()
        });
        if has_cp && !imported {
            out.push((g.id.clone(), g.name.clone(), members));
        }
    }
    out
}

/// 步骤状态缩写徽章（成员表用）：取该机该步骤的 step_states
fn state_badge(ui: &mut egui::Ui, m: &Machine, step_id: &str) {
    let Some(s) = m.step_states.get(step_id) else {
        // 该步进度已被 reset 清掉，而 reset 本身成功过 → 明确显示「已重置」，
        // 否则「初始化/加入」列只是变回 ·，用户会以为 reset 没生效
        let reset_ok = m
            .step_states
            .get("reset")
            .is_some_and(|r| matches!(r.status, StepStatus::Ok | StepStatus::Changed));
        if reset_ok {
            ui.label(
                egui::RichText::new("已重置")
                    .color(egui::Color32::from_rgb(230, 150, 60))
                    .small(),
            );
        } else {
            ui.label(egui::RichText::new("·").weak());
        }
        return;
    };
    let (text, color) = match s.status {
        StepStatus::Pending => ("待执行", egui::Color32::GRAY),
        StepStatus::Running => ("执行中", egui::Color32::from_rgb(33, 150, 243)),
        StepStatus::Ok => ("✓ 完成", egui::Color32::from_rgb(76, 175, 80)),
        StepStatus::Changed => ("✓ 已变更", egui::Color32::from_rgb(76, 175, 80)),
        StepStatus::Skipped => ("跳过", egui::Color32::GRAY),
        StepStatus::Failed => ("✗ 失败", egui::Color32::from_rgb(244, 67, 54)),
        StepStatus::Canceled => ("已取消", egui::Color32::GRAY),
    };
    ui.label(egui::RichText::new(text).color(color).small());
}

/// 新建集群并立即进入成员勾选：选中它 + 弹出树形勾选窗 + toast 反馈。
/// 之前只默默往下拉里加一项，界面毫无变化，看起来像按钮没反应。
fn create_cluster_and_pick(app: &mut App) {
    let n = app.state.clusters.len() + 1;
    let cluster =
        Cluster { id: uuid::Uuid::new_v4().to_string(), name: format!("集群{n}") };
    app.k8sm.cluster_sel = app.state.clusters.len() as i32;
    app.state.clusters.push(cluster);
    app.k8sm.pick_sel.clear();
    app.k8sm.pick_open = true;
    app.mark_dirty();
    app.toast(format!("已创建 集群{n}：在弹窗里勾选成员（勾 = 成员清单）"));
}

pub(crate) fn render(app: &mut App, ui: &mut egui::Ui) {
    let candidates = import_candidates(&app.state.groups, &app.state.machines);

    if app.state.clusters.is_empty() {
        ui.add_space(10.0);
        crate::ui::wizard::fieldset(ui, |ui| {
            ui.horizontal_wrapped(|ui| {
                ui.label(egui::RichText::new("K8s 集群").strong().size(15.0));
            });
            ui.separator();
            ui.label("还没有 K8s 集群。集群和分组是两回事：分组=项目/资产，集群=一套 K8s（成员从所有机器里勾选，可跨组）。");
            ui.add_space(6.0);
            ui.horizontal_wrapped(|ui| {
                if ui.button("+ 新建集群").clicked() {
                    create_cluster_and_pick(app);
                }
                if !candidates.is_empty() && ui.button("从分组导入").on_hover_text(
                    "把含有控制面的分组各生成一个同名集群：成员机器与已缓存的 join 命令一起搬过去",
                ).clicked() {
                    import_from_groups(app, &candidates);
                }
            });
            ui.add_space(6.0);
            ui.label(
                egui::RichText::new(
                    "前置：先用装机向导给每台装好 kubelet/kubeadm/kubectl + containerd，\
                     并把 master 的角色设为「控制面」、worker 设为 Worker",
                )
                .weak(),
            );
        });
        return;
    }

    // 顶部集群选择/成员表固定，仅下方动作区滚动（与向导/KVM 页一致）。
    // 底部留 8px 外边距：滚动区若一直顶到面板边界，会盖住日志面板拖动条的
    // 上半段命中区（egui 命中同距并列取最后注册者），日志面板就拖不大了
    egui::Frame::new()
        .outer_margin(egui::Margin { bottom: 8, ..Default::default() })
        .show(ui, |ui| body(app, ui, &candidates));
}

fn body(app: &mut App, ui: &mut egui::Ui, candidates: &[(String, String, Vec<String>)]) {
    // ---- 集群选择 + 管理 ----
    let idx = if app.k8sm.cluster_sel < 0 {
        default_cluster_idx_of(&app.state.clusters, &app.state.machines)
    } else {
        crate::ui::batch::safe_group_idx(app.k8sm.cluster_sel, app.state.clusters.len())
    };
    crate::ui::wizard::fieldset(ui, |ui| {
    ui.horizontal_wrapped(|ui| {
        ui.label(egui::RichText::new("集群").strong().size(15.0));
        ui.label(egui::RichText::new("选择 / 重命名 / 导入").weak().small());
    });
    ui.separator();
    ui.horizontal_wrapped(|ui| {
        ui.label("选择：");
        let sel_name = app
            .state
            .clusters
            .get(idx)
            .map(|c| c.name.clone())
            .unwrap_or_default();
        egui::ComboBox::from_id_salt("k8sm_cluster")
            .selected_text(sel_name)
            .show_ui(ui, |ui| {
                for (i, c) in app.state.clusters.iter().enumerate() {
                    let n = app
                        .state
                        .machines
                        .iter()
                        .filter(|m| m.cluster_id == Some(c.id.clone()))
                        .count();
                    ui.selectable_value(
                        &mut app.k8sm.cluster_sel,
                        i as i32,
                        format!("{}（{}台）", c.name, n),
                    );
                }
            });
        // 重命名
        if let Some(c) = app.state.clusters.get_mut(idx) {
            let mut name = c.name.clone();
            if ui
                .add(egui::TextEdit::singleline(&mut name).desired_width(120.0))
                .changed()
            {
                c.name = name;
                app.mark_dirty();
            }
        }
        if ui.small_button("+ 新建集群").clicked() {
            create_cluster_and_pick(app);
        }
        let cid = app.state.clusters.get(idx).map(|c| c.id.clone());
        let empty = cid.as_ref().map(|cid| {
            !app.state.machines.iter().any(|m| m.cluster_id.as_ref() == Some(cid))
        }).unwrap_or(false);
        if ui.small_button("删除空集群").clicked() {
            if empty {
                app.state.clusters.remove(idx);
                app.k8sm.cluster_sel = -1;
                app.mark_dirty();
            } else {
                app.toast("集群内还有机器，先在成员表「移出」再删除");
            }
        }
        if !candidates.is_empty()
            && ui.small_button("从分组导入").on_hover_text(
                "把含有控制面的分组各生成一个同名集群：成员机器与已缓存的 join 命令一起搬过去",
            ).clicked()
        {
            import_from_groups(app, &candidates);
        }
        let cluster_id_hdr = app.state.clusters.get(idx).map(|c| c.id.clone());
        let stored = cluster_id_hdr
            .as_ref()
            .and_then(|c| app.state.join_commands.get(c));
        match stored {
            Some(_) => ui.label(egui::RichText::new("join 命令：已缓存").weak()),
            None => ui.label(egui::RichText::new("join 命令：未生成").weak()),
        };
    });
    });

    let Some(cluster) = app.state.clusters.get(idx).cloned() else { return };
    // step_card 需要 &mut App，registry 先克隆出来（向导/KVM 页同款做法）
    let registry = app.registry.clone();
    let mut members = members_ordered(&app.state.machines, &cluster.id);
    let stored = app.state.join_commands.get(&cluster.id).cloned();

    // ---- 成员与状态表 ----
    crate::ui::wizard::fieldset(ui, |ui| {
    if members.is_empty() {
        ui.horizontal_wrapped(|ui| {
            ui.label(egui::RichText::new("成员（0）").strong().size(15.0));
            ui.label("集群内还没有成员：点「成员管理」按树勾选（master 角色需为控制面、worker 为 Worker）");
            if ui.button("成员管理…").clicked() {
                app.k8sm.pick_sel.clear();
                app.k8sm.pick_open = true;
            }
        });
    } else {
        let filter_now = app.k8sm.member_filter.trim().to_string();
        let shown_now = members.iter().filter(|m| member_matches_filter(m, &filter_now)).count();
        ui.horizontal_wrapped(|ui| {
            let title = if filter_now.is_empty() {
                format!("成员（{}）", members.len())
            } else {
                format!("成员（{shown_now}/{} 匹配）", members.len())
            };
            ui.label(egui::RichText::new(title).strong().size(15.0));
            if ui
                .small_button("成员管理…")
                .on_hover_text("树形勾选成员（层级 = 跳板链）；确定后勾选清单就是整份成员名单")
                .clicked()
            {
                // 预勾现有成员：打开即所见即所得
                app.k8sm.pick_sel = members.iter().map(|m| m.id.clone()).collect();
                app.k8sm.pick_open = true;
            }
            ui.add(
                egui::TextEdit::singleline(&mut app.k8sm.member_filter)
                    .hint_text("搜索 名称/IP/角色…")
                    .desired_width(160.0),
            );
            if !app.k8sm.member_filter.is_empty()
                && ui.small_button("×").on_hover_text("清空筛选").clicked()
            {
                app.k8sm.member_filter.clear();
            }
        });
        ui.separator();
        // 成员多时限高内部滚动，固定顶部不被 100+ 行撑满整屏
        let filter = app.k8sm.member_filter.clone();
        egui::ScrollArea::vertical()
            .id_salt("k8sm_members_scroll")
            .max_height(260.0)
            .show(ui, |ui| {
        egui::Grid::new("k8sm_members")
            .num_columns(9)
            .spacing([10.0, 3.0])
            .show(ui, |ui| {
                for h in ["机器", "角色", "主机", "所属组", "初始化", "加入", "升级节点", "操作"] {
                    ui.label(egui::RichText::new(h).weak());
                }
                ui.end_row();
                // iter_mut：角色改动同步进本地副本，本帧后续区块（节点准备/①②③）即时生效
                let mut shown_rows = 0usize;
                for m in members.iter_mut() {
                    if !member_matches_filter(m, &filter) {
                        continue;
                    }
                    shown_rows += 1;
                    if ui
                        .selectable_label(app.selected.as_deref() == Some(m.id.as_str()), &m.name)
                        .clicked()
                    {
                        app.selected = Some(m.id.clone());
                    }
                    // 角色 = "这台是 master 还是 worker"：直接在表里改（init/join/升级步骤按它显隐）
                    let mut role = m.role;
                    egui::ComboBox::from_id_salt(("k8sm_role", m.id.clone()))
                        .selected_text(role.label())
                        .show_ui(ui, |ui| {
                            ui.selectable_value(&mut role, Role::ControlPlane, "控制面 (master)");
                            ui.selectable_value(&mut role, Role::Worker, "Worker");
                            ui.selectable_value(&mut role, Role::Standalone, "独立");
                        });
                    if role != m.role {
                        m.role = role;
                        if let Some(mm) = app.state.machine_mut(&m.id) {
                            mm.role = role;
                        }
                        app.mark_dirty();
                    }
                    ui.label(egui::RichText::new(format!("{}@{}", m.username, m.host)).weak());
                    let gname = m
                        .group_id
                        .as_ref()
                        .and_then(|g| app.state.groups.iter().find(|x| &x.id == g))
                        .map(|x| x.name.clone())
                        .unwrap_or_else(|| "—".into());
                    ui.label(egui::RichText::new(gname).weak());
                    state_badge(ui, m, "init");
                    state_badge(ui, m, builtin::NATIVE_JOIN_WORKER);
                    state_badge(ui, m, "kops-upgrade-node");
                    ui.horizontal(|ui| {
                        if m.role == Role::Worker
                            && ui.small_button("join").on_hover_text("执行集群里缓存的 join 命令加入集群").clicked()
                        {
                            match &stored {
                                Some(_) => app.launch_step(&m.id, builtin::NATIVE_JOIN_WORKER),
                                None => app.toast("还没有 join 命令，先在控制面执行「生成 join 命令」"),
                            }
                        }
                        if ui
                            .small_button("reset")
                            .on_hover_text("kubeadm reset：清空本机集群数据，初始化/加入/升级进度随之作废（成员归属保留，可直接重装；确认词 reset）")
                            .clicked()
                        {
                            crate::ui::wizard::request_run(app, &m.id, "reset");
                        }
                        if ui
                            .small_button("移出")
                            .on_hover_text("把本机移出集群（只改归属，不动远程机器；本集群的初始化/加入进度一并清除）")
                            .clicked()
                        {
                            if let Some(mm) = app.state.machine_mut(&m.id) {
                                mm.cluster_id = None;
                                clear_cluster_progress(mm);
                            }
                            app.mark_dirty();
                        }
                    });
                    ui.end_row();
                }
                if shown_rows == 0 {
                    ui.label(egui::RichText::new("（无匹配成员）").weak());
                    ui.end_row();
                }
            });
            });
    }
    });

    // 角色改动已在成员表里同步进 members，这里重算：集群动作区当帧即反映新角色
    let workers: Vec<&Machine> = members.iter().filter(|m| m.role == Role::Worker).collect();
    let has_cp = members.iter().any(|m| m.role == Role::ControlPlane);

    // ---- 操作目标面板：成员表点选谁，下面就显示谁的卡片 ----
    // （100 台 worker 也不怕：卡片只按"选中的一台"渲染，集群级动作单独成条）
    let Some(sel) = selected_member(&members, app.selected.as_deref()) else {
        // 空集群没有操作目标：仍要渲染成员管理弹窗，否则刚新建集群点「成员管理」
        // /「+ 新建集群」打开的勾选窗会被这里的提前返回跳过，看起来像按钮没反应
        member_pick_window(app, ui, &cluster.id);
        return;
    };
    let has_join_cmd = stored.is_some();
    // 查看节点状态要在有集群凭据的机器上跑：选中的本身就是控制面就在它上面跑，
    // 选中的是 worker 就取成员列表里排在最前面的控制面（members_ordered 控制面在前、按名字排）
    let cp_target: Option<(String, String)> = if sel.role == Role::ControlPlane {
        Some((sel.id.clone(), sel.name.clone()))
    } else {
        members
            .iter()
            .find(|m| m.role == Role::ControlPlane)
            .map(|m| (m.id.clone(), m.name.clone()))
    };
    // 下方操作区独立滚动（顶部集群/成员表固定不动，与向导/KVM 页一致）
    egui::ScrollArea::vertical()
        .auto_shrink([false, false])
        .show(ui, |ui| {
    crate::ui::wizard::fieldset(ui, |ui| {
    ui.horizontal_wrapped(|ui| {
        ui.label(
            egui::RichText::new(format!("操作目标：{}（{}）", sel.name, sel.role.label()))
                .strong()
                .size(15.0),
        );
    });
    ui.label(
        egui::RichText::new(
            "流程：控制面 init → CNI → join-cp → 逐台 worker 节点准备 → join；\
             在成员表点选机器切换操作目标",
        )
        .weak()
        .small(),
    );
    ui.separator();
    // ---- 本机连跑控制（不跨机：控制面只连跑 init→cni→join-cp，worker 只连跑节点准备→join）----
    let batch_steps = k8s_selected_batch_steps(sel, has_join_cmd);
    let batch_titles: Vec<String> = batch_steps
        .iter()
        .filter_map(|sid| find_step(&registry, sid).map(|s| s.title.clone()))
        .collect();
    let standard_steps = k8s_standard_batch_steps(sel.role);
    let standard_block: Option<&str> = match sel.role {
        Role::Worker if !has_join_cmd => {
            Some("所属集群还没有 join 命令：先在控制面执行「生成 worker join 命令」，再连跑节点准备+加入")
        }
        _ => None,
    };
    ui.horizontal_wrapped(|ui| {
        ui.checkbox(&mut app.continue_on_fail, "失败继续");
        let batch_hover = if batch_steps.is_empty() {
            "先在下方步骤卡片左侧勾选可连跑步（控制面仅 init/CNI/join-cp；worker 仅节点准备/join；\
             升级/重置等需单步执行）"
                .to_string()
        } else {
            format!(
                "按顺序连跑：{}（失败策略跟随「失败继续」）",
                batch_titles.join(" → ")
            )
        };
        if ui
            .add_enabled(
                !batch_steps.is_empty(),
                egui::Button::new(format!("连跑勾选步骤（{}）", batch_steps.len())),
            )
            .on_hover_text(batch_hover)
            .clicked()
        {
            app.start_run_queue(&sel.id, batch_steps.clone());
        }
        if !standard_steps.is_empty() {
            let label = match sel.role {
                Role::ControlPlane => format!("连跑初始化标准链（{} 步）", standard_steps.len()),
                Role::Worker => format!("连跑节点准备+加入（{} 步）", standard_steps.len()),
                _ => String::new(),
            };
            let hover = match standard_block {
                Some(why) => why.to_string(),
                None => match sel.role {
                    Role::ControlPlane => {
                        "执行前先勾选下方标准链步骤（便于查看具体要跑哪些），再按顺序连跑：\
                         初始化控制面 → 安装 CNI → 生成 worker join 命令（join-cp 成功后自动缓存命令）".into()
                    }
                    Role::Worker => {
                        "执行前先勾选下方标准链步骤（便于查看具体要跑哪些），再按顺序连跑：\
                         节点准备 → 加入集群（需要集群已缓存 join 命令；master Ready 后执行）".into()
                    }
                    _ => String::new(),
                },
            };
            if ui
                .add_enabled(standard_block.is_none(), egui::Button::new(label))
                .on_hover_text(hover)
                .clicked()
            {
                // 先勾选卡片复选框，让界面清楚显示本次要执行的具体步骤，再照常入队连跑
                if let Some(m) = app.state.machine_mut(&sel.id) {
                    preselect_standard_chain(m, sel.role);
                }
                app.mark_dirty();
                app.start_run_queue(&sel.id, standard_steps.clone());
            }
        }
        let queued = app.run_queue.get(&sel.id).map(|q| q.len()).unwrap_or(0);
        if queued > 0 {
            ui.label(format!("队列 {queued} 步…"));
            if ui.small_button("× 清空队列").clicked() {
                app.run_queue.remove(&sel.id);
                app.queue_nofail_remove(&sel.id);
                app.finish_batch_if_idle();
            }
        }
        let running = app.running.get(&sel.id).copied().unwrap_or(0);
        if running > 0 && ui.small_button(format!("停止全部作业({running})")).clicked() {
            app.jobs.cancel_all_for_machine(&sel.id);
        }
    });
    if !batch_titles.is_empty() {
        ui.label(
            egui::RichText::new(format!("已勾连跑顺序：{}", batch_titles.join(" → ")))
                .weak()
                .small(),
        );
    }
    ui.label(
        egui::RichText::new(
            "复选框=选入本机连跑队列；控制面可连跑 init/CNI/join-cp，worker 可连跑节点准备/join；\
             升级/重置等需单步执行（跨机一键编排见 docs/ROADMAP.md）",
        )
        .weak()
        .small(),
    );
    });
    match sel.role {
        Role::ControlPlane => {
            let init_ids: Vec<String> = CP_INIT_STEPS.iter().map(|s| s.to_string()).collect();
            crate::ui::wizard::fieldset(ui, |ui| {
                k8s_group_header(
                    ui,
                    "初始化控制面",
                    "① 初始化控制面（先跑环境预检；hostname 必须唯一，firewalld 激活要勾关闭）",
                    sel,
                    &init_ids,
                );
                for sid in CP_INIT_STEPS {
                    if let Some(step) = find_step(&registry, sid) {
                        k8s_step_card(app, ui, &sel.id, step, has_join_cmd);
                        ui.add_space(4.0);
                    }
                }
            });

            // join 编排属控制面视角：join 命令展示 + 一键下发（放主控面板）
            crate::ui::wizard::fieldset(ui, |ui| {
                k8s_group_header(
                    ui,
                    "Worker 加入编排",
                    "join 命令展示与一键下发；单台 join 用成员表行「join」或 worker 面板的 join 卡",
                    sel,
                    &[],
                );
                match &stored {
                    Some(cmd) => {
                        ui.label(egui::RichText::new("已缓存的 join 命令：").weak());
                        crate::ui::highlight::code_preview(ui, cmd, ui.available_width());
                        if ui.small_button("复制 join 命令").clicked() {
                            ui.ctx().copy_text(cmd.clone());
                        }
                    }
                    None => {
                        ui.label(
                            egui::RichText::new("（上面 join-cp 执行后，join 命令会自动存到这里）")
                                .weak(),
                        );
                    }
                }
                ui.horizontal_wrapped(|ui| {
                    if ui
                        .button(format!("下发集群 hosts 解析（{}台）", members.len()))
                        .on_hover_text(
                            "按集群成员自动生成 <IP> <Node 名> 映射，幂等写入每台机器的 /etc/hosts\
                             （改前备份；init/节点准备只补本机自解析，本按钮补齐跨节点互认）",
                        )
                        .clicked()
                    {
                        let entries = cluster_hosts_entries(&app.state, Some(&cluster.id));
                        let ids: Vec<String> = members.iter().map(|m| m.id.clone()).collect();
                        if entries.is_empty() {
                            app.toast("无法推导集群 hosts 映射：请先探测成员主 IP，并为每台机器设置合法主机名");
                        } else {
                            for id in &ids {
                                if let Some(mm) = app.state.machine_mut(id) {
                                    mm.params
                                        .entry("k8s-hosts".into())
                                        .or_default()
                                        .insert("entries".into(), entries.clone());
                                }
                                app.launch_step(id, "k8s-hosts");
                            }
                            app.toast(format!("已对 {} 台机器下发 /etc/hosts 解析", ids.len()));
                        }
                    }
                    if ui
                        .button(format!("一键 join 全部 worker（{}台）", workers.len()))
                        .on_hover_text(
                            "join 前置：master Ready（kubectl get nodes）+ 每台 worker 已跑「节点准备」\
                             （hostname/swap/ip_forward 全覆盖，worker 上也需装过 k8s 包与 containerd）",
                        )
                        .clicked()
                    {
                        if stored.is_none() {
                            app.toast("还没有 join 命令：先执行上面的「生成 join 命令」");
                        } else if workers.is_empty() {
                            app.toast("集群内没有 worker：把 worker 机器的角色设为 Worker 并加入集群");
                        } else {
                            for w in &workers {
                                app.launch_step(&w.id, builtin::NATIVE_JOIN_WORKER);
                            }
                            app.toast(format!("已对 {} 台 worker 下发 join", workers.len()));
                        }
                    }
                });
            });

            let up_ids: Vec<String> =
                CP_UPGRADE_STEPS.iter().map(|s| s.to_string()).collect();
            crate::ui::wizard::fieldset(ui, |ui| {
                k8s_group_header(
                    ui,
                    "升级控制面",
                    "③ 升级控制面（官方顺序：每个节点先在向导跑 repo-switch 切源 → \
                     precheck 预检 → plan 只读 → 仅首控制面 upgrade-control）",
                    sel,
                    &up_ids,
                );
                for sid in CP_UPGRADE_STEPS {
                    if let Some(step) = find_step(&registry, sid) {
                        k8s_step_card(app, ui, &sel.id, step, has_join_cmd);
                        ui.add_space(4.0);
                    }
                }
            });

            // 机器不够的经典玩法：单节点集群 / 小集群让 master 也调度业务 Pod
            let wl_ids: Vec<String> = ["kops-workload-on", "kops-workload-off"]
                .iter()
                .map(|s| s.to_string())
                .collect();
            crate::ui::wizard::fieldset(ui, |ui| {
                k8s_group_header(
                    ui,
                    "控制面兼跑业务（机器不够时）",
                    "kubeadm 默认给控制面打调度污点，业务 Pod 不会往上调；\
                     「去污点」= master 兼当 worker（单节点集群即成，业务系统也跟着装 master 上）；\
                     「重加污点」= 恢复纯控制面（已在跑的业务 Pod 不驱逐，重排时才挪走）",
                    sel,
                    &wl_ids,
                );
                for sid in ["kops-workload-on", "kops-workload-off"] {
                    if let Some(step) = find_step(&registry, sid) {
                        k8s_step_card(app, ui, &sel.id, step, has_join_cmd);
                        ui.add_space(4.0);
                    }
                }
            });

            // 集群冒烟测试：一键验证 调度 / Service / DNS（自动创建+清理测试资源）
            crate::ui::wizard::fieldset(ui, |ui| {
                k8s_group_header(
                    ui,
                    "集群冒烟测试",
                    "「测试当前环境」只读巡检 节点/Pod/kubelet/etcd/证书；\
                     「部署测试应用并验证」部署 2 副本 nginx → 验证调度 → NodePort 连通 → 集群 DNS → 自动清理测试资源，\
                     缺 kube-proxy/CoreDNS 插件时会自动补齐（恢复自夭折 init 的集群建议跑一次）",
                    sel,
                    &[],
                );
                ui.horizontal_wrapped(|ui| {
                    if ui
                        .button("测试当前环境")
                        .on_hover_text(
                            "只读巡检当前集群：节点状态、异常 Pod、kubelet、etcd、证书；不部署或删除任何资源",
                        )
                        .clicked()
                    {
                        crate::ui::ops::run_k8sops_env_test(app, &sel.id);
                    }
                    if ui.button("部署测试应用并验证").clicked() {
                        crate::ui::ops::run_k8sops_smoke(app, &sel.id);
                    }
                });
            });
        }
        Role::Worker => {
            let prep_ids = vec!["k8s-node-prep".to_string()];
            crate::ui::wizard::fieldset(ui, |ui| {
                k8s_group_header(
                    ui,
                    "节点准备",
                    "只有 worker 需要：唯一 hostname = k8s Node 名 + 关 swap + 内核前置；\
                     控制面的这些在它自己的 init 卡片里",
                    sel,
                    &prep_ids,
                );
                if let Some(step) = find_step(&registry, "k8s-node-prep") {
                    k8s_step_card(app, ui, &sel.id, step, has_join_cmd);
                    ui.add_space(4.0);
                }
            });

            let join_ids = vec![builtin::NATIVE_JOIN_WORKER.to_string()];
            crate::ui::wizard::fieldset(ui, |ui| {
                k8s_group_header(
                    ui,
                    "加入集群",
                    "执行集群缓存的 join 命令；master Ready 后执行",
                    sel,
                    &join_ids,
                );
                if let Some(step) = find_step(&registry, builtin::NATIVE_JOIN_WORKER) {
                    k8s_step_card(app, ui, &sel.id, step, has_join_cmd);
                    ui.add_space(4.0);
                }
            });

            let up_ids: Vec<String> =
                WORKER_UPGRADE_STEPS.iter().map(|s| s.to_string()).collect();
            crate::ui::wizard::fieldset(ui, |ui| {
                k8s_group_header(
                    ui,
                    "升级本节点",
                    "控制面必须先升；升级前先在向导跑 repo-switch 切源，再预检",
                    sel,
                    &up_ids,
                );
                for sid in WORKER_UPGRADE_STEPS {
                    if let Some(step) = find_step(&registry, sid) {
                        k8s_step_card(app, ui, &sel.id, step, has_join_cmd);
                        ui.add_space(4.0);
                    }
                }
            });
        }
        Role::Standalone => {
            crate::ui::wizard::fieldset(ui, |ui| {
                k8s_group_header(ui, "操作步骤", "", sel, &[]);
                ui.label(
                    egui::RichText::new(
                        "这台还是「独立」角色：在成员表的角色下拉里设为 控制面 或 Worker，卡片才会出现",
                    )
                    .weak(),
                );
            });
        }
    }

    // ---- 集群动作（跨成员；成员多时也不随台数膨胀） ----
    crate::ui::wizard::fieldset(ui, |ui| {
        ui.horizontal_wrapped(|ui| {
            ui.label(egui::RichText::new("集群动作").strong().size(15.0));
            ui.label(egui::RichText::new("跨成员操作与销毁指引").weak().small());
        });
        ui.separator();
        if !has_cp {
            ui.label(
                egui::RichText::new(
                    "集群里还没有控制面：在成员表把 master 的角色设为「控制面」，再点选它做 init",
                )
                .weak(),
            );
        } else {
            ui.label(
                egui::RichText::new("join 编排（join 命令 / 一键 join）在上方控制面面板里").weak(),
            );
        }
        ui.horizontal_wrapped(|ui| {
            if let Some((cp_id, cp_name)) = cp_target.as_ref() {
                let only_sel = app.k8sm.only_selected_node;
                let cmd = k8s_nodes_cmd(only_sel, sel);
                if ui
                    .button("查看节点状态")
                    .on_hover_text(format!(
                        "在控制面 {cp_name} 上执行 KUBECONFIG=/etc/kubernetes/admin.conf kubectl get nodes -o wide；\
                         输出是全集群节点列表（包含当前选中的机器）。\
                         选中控制面时就在该控制面执行，选中 worker 时取成员列表里第一台控制面"
                    ))
                    .clicked()
                {
                    crate::ui::ops::run_ops_cmd(
                        app,
                        cp_id,
                        "查看节点状态",
                        &cmd,
                        "ops-nodes",
                        60,
                    );
                }
                ui.checkbox(&mut app.k8sm.only_selected_node, "仅看选中节点")
                    .on_hover_text(
                        "勾选后只显示当前选中机器对应的节点行：按机器主机（IP/主机名）、\
                         节点准备/初始化里填的 Node 名，以及 INTERNAL-IP / EXTERNAL-IP 匹配",
                    );
                let only_sel_now = app.k8sm.only_selected_node;
                ui.label(
                    egui::RichText::new(format!("执行位置：控制面 {cp_name}（{}）", if only_sel_now {
                        format!("仅看 {}", sel.name)
                    } else {
                        "返回全集群节点列表".to_string()
                    }))
                    .weak()
                    .small(),
                );
            } else {
                ui.add_enabled(false, egui::Button::new("查看节点状态"))
                    .on_disabled_hover_text("集群里还没有控制面：先在成员表把 master 角色设为「控制面」");
            }
        });
        ui.label(
            egui::RichText::new(
                "④ 销毁：成员表行「reset」按钮（确认词 reset），先逐台 worker 最后控制面；\
                 reset 只清本机集群数据，重装从操作目标重新开始",
            )
            .weak(),
        );
    });
        });

    // ---- 成员管理弹窗：按跳板层级的树形勾选 ----
    member_pick_window(app, ui, &cluster.id);
}

/// 分组字段集头部：标题 + 可选进度徽标 + 说明 + 分隔线
fn k8s_group_header(
    ui: &mut egui::Ui,
    title: &str,
    hint: &str,
    m: &Machine,
    step_ids: &[String],
) {
    ui.horizontal_wrapped(|ui| {
        ui.label(egui::RichText::new(title).strong().size(15.0));
        if !step_ids.is_empty() {
            let (done, total, badge, color) = crate::ui::wizard::group_summary(m, step_ids);
            ui.label(
                egui::RichText::new(format!("{done}/{total} 完成"))
                    .color(color)
                    .strong(),
            );
            ui.label(egui::RichText::new(format!("（{badge}）")).color(color));
        }
    });
    if !hint.is_empty() {
        ui.label(egui::RichText::new(hint).weak().small());
    }
    ui.separator();
}

/// K8s 管理页步骤卡片：只有本机连跑白名单步骤可勾选连跑，其余置灰说明原因
fn k8s_step_card(
    app: &mut App,
    ui: &mut egui::Ui,
    machine_id: &str,
    step: &crate::steps::schema::StepDef,
    has_join_cmd: bool,
) {
    let reason = k8s_batch_disabled_reason(&step.id, has_join_cmd);
    crate::ui::wizard::step_card_batched(
        app,
        ui,
        machine_id,
        step,
        reason.is_none(),
        reason.unwrap_or(""),
    );
}

/// 成员管理弹窗：按跳板层级的树形勾选，确定后把勾选清单落成该集群的成员名单。
/// 独立成函数以便空集群（没有操作目标）也能渲染，不被 body 的提前返回跳过。
fn member_pick_window(app: &mut App, ui: &mut egui::Ui, cluster_id: &str) {
    if !app.k8sm.pick_open {
        return;
    }
    // 克隆成 owned：弹窗回调里要 machine_mut 落成员清单，不能持着 app 的借用
    let machines: Vec<Machine> = app.state.machines.clone();
    let parents = machine_parents(&machines);
    let clusters = app.state.clusters.clone();
    let mut open = app.k8sm.pick_open;
    // 弹窗内按钮通过 action 传出结果；闭包里直接改 pick_open 会被下面
    // `pick_open = open` 写回覆盖（曾导致确定/取消关不掉弹窗）
    let mut action: Option<bool> = None; // Some(true)=确定保存，Some(false)=取消
    egui::Window::new("集群成员（树形勾选）")
        .open(&mut open)
        .default_width(480.0)
        .show(ui, |ui| {
            ui.label(
                egui::RichText::new(
                    "层级 = 跳板链（vmvm1 挂在 vm1 之下，深链机器自动提到顶层保证可选）；\
                     勾选 = 本集群成员清单（取消勾选现有成员 = 移出；勾选别集群的机器 = 转入）。\
                     重名机器看 IP 区分",
                )
                .weak()
                .small(),
            );
            egui::ScrollArea::vertical()
                .id_salt("k8sm_pick_tree")
                .max_height(360.0)
                .show(ui, |ui| {
                    pick_tree(
                        ui,
                        None,
                        1,
                        &machines,
                        &parents,
                        &mut app.k8sm.pick_sel,
                        &member_suffix(&clusters),
                    );
                });
            ui.separator();
            ui.horizontal(|ui| {
                ui.label(format!("已勾 {} 台", app.k8sm.pick_sel.len()));
                if ui.button("确定（保存成员清单）").clicked() {
                    action = Some(true);
                }
                if ui.button("取消").clicked() {
                    action = Some(false);
                }
            });
        });
    // × 关闭 = open 变 false；确定/取消 = action。任一途径都关窗并清勾选
    app.k8sm.pick_open = open && action.is_none();
    if let Some(save) = action {
        if save {
            let changed =
                apply_membership(&mut app.state.machines, cluster_id, &app.k8sm.pick_sel);
            if changed > 0 {
                app.mark_dirty();
            }
        }
        app.k8sm.pick_sel.clear();
    } else if !open {
        app.k8sm.pick_sel.clear();
    }
}

/// 「从分组导入」：每组生成同名集群，成员机器的 cluster_id 与缓存 join 命令一起搬过去。
/// 幂等性由 import_candidates 保证（已导入的组不再是候选）。
fn import_from_groups(app: &mut App, candidates: &[(String, String, Vec<String>)]) {
    let mut imported = 0;
    for (gid, gname, member_ids) in candidates {
        let cluster = Cluster {
            id: uuid::Uuid::new_v4().to_string(),
            name: gname.clone(),
        };
        let cid = cluster.id.clone();
        app.state.clusters.push(cluster);
        for mid in member_ids {
            if let Some(m) = app.state.machine_mut(mid) {
                m.cluster_id = Some(cid.clone());
            }
        }
        // join 命令按旧 key（组 id）搬到新 key（集群 id）
        if let Some(cmd) = app.state.join_commands.remove(gid) {
            app.state.join_commands.insert(cid, cmd);
        }
        imported += 1;
    }
    app.k8sm.cluster_sel = -1;
    app.mark_dirty();
    app.toast(format!("已从分组导入 {imported} 个集群（成员与 join 命令已搬过去）"));
}

#[cfg(test)]
mod tests {
    use crate::model::{Cluster, Group, Machine, Role};

    use super::{
        apply_membership, apply_reset_progress, clear_progress_before_init, cluster_hosts_entries,
        default_cluster_idx_of, derive_cluster_hosts_entries, fill_cluster_hosts_entries,
        import_candidates, k8s_nodes_cmd, k8s_selected_batch_steps, k8s_standard_batch_steps,
        member_matches_filter, members_ordered, node_name_of, preselect_standard_chain,
        selected_member,
    };
    use std::collections::BTreeSet;

    fn m(name: &str, role: Role, group: Option<&str>, cluster: Option<&str>) -> Machine {
        let mut m = Machine::new(name, "10.0.0.1");
        m.id = name.to_string(); // 显式 id，勾选清单直接用名字
        m.role = role;
        m.group_id = group.map(|g| g.to_string());
        m.cluster_id = cluster.map(|c| c.to_string());
        m
    }

    #[test]
    fn preselect_standard_chain_matches_batch_steps() {
        for (role, has_join) in [(Role::ControlPlane, false), (Role::Worker, true)] {
            let mut machine = m("n1", role, None, Some("c"));
            preselect_standard_chain(&mut machine, role);
            assert_eq!(
                k8s_selected_batch_steps(&machine, has_join),
                k8s_standard_batch_steps(role),
                "预勾选后，「连跑勾选步骤」的清单应正好是标准链"
            );
        }
    }

    #[test]
    fn members_ordered_puts_control_plane_first() {
        let a = m("alpha", Role::Worker, Some("g"), Some("c"));
        let b = m("beta", Role::ControlPlane, Some("g"), Some("c"));
        let c = m("gamma", Role::Worker, Some("g"), Some("c"));
        let out = m("delta", Role::Worker, Some("g"), None); // 别集群的要被过滤掉
        let ms = members_ordered(&[a, b, c, out], "c");
        let names: Vec<&str> = ms.iter().map(|x| x.name.as_str()).collect();
        assert_eq!(names, vec!["beta", "alpha", "gamma"]);
    }

    #[test]
    fn selected_member_prefers_clicked_else_first() {
        let ms = vec![
            m("cp1", Role::ControlPlane, None, Some("c")),
            m("w1", Role::Worker, None, Some("c")),
        ];
        // 点选谁就是谁
        assert_eq!(selected_member(&ms, Some("w1")).unwrap().name, "w1");
        // 选的是集群外机器 / 没选 → 第一个成员（控制面在前）
        assert_eq!(selected_member(&ms, Some("other")).unwrap().name, "cp1");
        assert_eq!(selected_member(&ms, None).unwrap().name, "cp1");
        // 空集群无操作目标
        assert!(selected_member(&[], None).is_none());
    }

    #[test]
    fn default_cluster_prefers_one_with_control_plane() {
        let c1 = Cluster { id: "c1".into(), name: "无控制面".into() };
        let c2 = Cluster { id: "c2".into(), name: "有控制面".into() };
        let ms = vec![
            m("a", Role::Worker, None, Some("c1")),
            m("b", Role::ControlPlane, None, Some("c2")),
        ];
        assert_eq!(default_cluster_idx_of(&[c1.clone(), c2], &ms), 1);
        // 谁都没有控制面 → 回退第一个
        assert_eq!(default_cluster_idx_of(&[c1], &ms), 0);
        assert_eq!(default_cluster_idx_of(&[], &ms), 0);
    }

    #[test]
    fn k8s_nodes_cmd_filters_selected_node() {
        let mut m = m("o2", Role::Worker, None, Some("c1"));
        m.host = "192.168.122.35".into();
        m.params
            .entry("k8s-node-prep".into())
            .or_default()
            .insert("hostname".into(), "o2".into());
        let all = k8s_nodes_cmd(false, &m);
        assert_eq!(
            "KUBECONFIG=/etc/kubernetes/admin.conf kubectl get nodes -o wide",
            all
        );
        let one = k8s_nodes_cmd(true, &m);
        assert!(one.contains("-v host=192.168.122.35"));
        assert!(one.contains("-v node=o2"));
        assert!(one.contains("$1==node"));
        assert!(one.contains("$6==host"));
        assert!(one.contains("$7==host"));
        // 特殊字符的 host 会经过 shell_quote，避免命令注入
        m.host = "o2;rm -rf /".into();
        let quoted = k8s_nodes_cmd(true, &m);
        assert!(quoted.contains("-v host='o2;rm -rf /'"));
    }

    #[test]
    fn member_filter_matches_name_host_and_role() {
        let mut w = m("o57", Role::Worker, None, Some("c1"));
        w.host = "192.168.122.57".into();
        w.username = "root".into();
        assert!(member_matches_filter(&w, ""));
        assert!(member_matches_filter(&w, "  "));
        assert!(member_matches_filter(&w, "o57"));
        assert!(member_matches_filter(&w, "122.57"));
        assert!(member_matches_filter(&w, "ROOT"));
        assert!(member_matches_filter(&w, "worker"));
        assert!(member_matches_filter(&w, " 192.168.122.57 "));
        assert!(!member_matches_filter(&w, "control"));
        assert!(!member_matches_filter(&w, "o58"));
    }

    #[test]
    fn import_candidates_filtering() {
        let groups = vec![
            Group { id: "g1".into(), name: "有控制面".into() },
            Group { id: "g2".into(), name: "纯worker".into() },
            Group { id: "g3".into(), name: "已导入".into() },
            Group { id: "g4".into(), name: "空组".into() },
        ];
        let machines = vec![
            m("cp1", Role::ControlPlane, Some("g1"), None),
            m("w1", Role::Worker, Some("g1"), None),
            m("w2", Role::Worker, Some("g2"), None),
            // g3 的控制面已入集群 → 视为已导入
            m("cp2", Role::ControlPlane, Some("g3"), Some("other")),
            m("w3", Role::Worker, Some("g3"), None),
        ];
        let got = import_candidates(&groups, &machines);
        let names: Vec<&str> = got.iter().map(|(_, n, _)| n.as_str()).collect();
        assert_eq!(names, vec!["有控制面"]);
        let (_, _, members) = &got[0];
        assert_eq!(members.len(), 2, "成员含控制面+worker");
    }

    #[test]
    fn apply_membership_joins_leaves_and_moves() {
        let mut ms = vec![
            m("cp1", Role::ControlPlane, None, None),
            m("w1", Role::Worker, None, None),
            // w2 已属别的集群，被勾进本集群 = 转入
            m("w2", Role::Worker, None, Some("other")),
            // w3 是本集群现有成员，不在勾选清单 = 移出
            m("w3", Role::Worker, None, Some("c1")),
            // w4 属别的集群且不被勾选 = 不动
            m("w4", Role::Worker, None, Some("other")),
        ];
        let mut sel = BTreeSet::new();
        sel.insert("cp1".to_string());
        sel.insert("w1".to_string());
        sel.insert("w2".to_string());
        let changed = apply_membership(&mut ms, "c1", &sel);
        assert_eq!(changed, 4, "cp1/w1 加入、w2 转入、w3 移出");
        let cid = |name: &str| {
            ms.iter().find(|x| x.name == name).unwrap().cluster_id.clone().unwrap_or_default()
        };
        assert_eq!(cid("cp1"), "c1");
        assert_eq!(cid("w1"), "c1");
        assert_eq!(cid("w2"), "c1", "别集群的机器被勾进本集群 = 转入");
        assert_eq!(cid("w3"), "", "未勾选的现有成员 = 移出");
        assert_eq!(cid("w4"), "other", "别集群且未勾选 = 不动");
        // 幂等：同样清单再跑一遍改动为 0
        assert_eq!(apply_membership(&mut ms, "c1", &sel), 0);
    }

    fn ok_state() -> crate::model::StepState {
        crate::model::StepState {
            status: crate::model::StepStatus::Ok,
            ..Default::default()
        }
    }

    #[test]
    fn reset_clears_cluster_progress_and_keeps_membership() {
        let mut st = crate::model::AppState::default();
        let mut cp = m("cp1", Role::ControlPlane, None, Some("c1"));
        for sid in ["init", "cni", "join-cp", "join-worker", "kops-upgrade-node", "k8s"] {
            cp.step_states.insert(sid.into(), ok_state());
        }
        st.machines.push(cp);
        let mut w = m("w1", Role::Worker, None, Some("c1"));
        w.step_states.insert("join-worker".into(), ok_state());
        st.machines.push(w);

        let cid = apply_reset_progress(&mut st, "cp1");
        assert_eq!(cid.as_deref(), Some("c1"), "control plane reset yields cluster id for join cache cleanup");
        let cp = st.machine("cp1").unwrap();
        assert!(!cp.step_states.contains_key("init"), "init badge reset");
        assert!(!cp.step_states.contains_key("cni"));
        assert!(!cp.step_states.contains_key("join-cp"));
        assert!(!cp.step_states.contains_key("join-worker"), "join badge reset");
        assert!(!cp.step_states.contains_key("kops-upgrade-node"), "upgrade badge reset");
        assert!(cp.step_states.contains_key("k8s"), "node-level install state survives reset");
        assert_eq!(cp.cluster_id.as_deref(), Some("c1"), "membership kept so it can be reinstalled");

        // worker reset 不清控制面的缓存；worker 自己的加入进度同样清零
        assert_eq!(apply_reset_progress(&mut st, "w1"), None);
        assert!(!st.machine("w1").unwrap().step_states.contains_key("join-worker"));
    }

    #[test]
    fn reinit_and_leave_cluster_clear_stale_progress() {
        let mut cp = m("cp1", Role::ControlPlane, None, Some("c1"));
        cp.step_states.insert("init-precheck".into(), ok_state());
        cp.step_states.insert("init".into(), ok_state());
        cp.step_states.insert("join-worker".into(), ok_state());
        cp.step_states.insert("reset".into(), ok_state());
        cp.step_states.insert("k8s".into(), ok_state());
        clear_progress_before_init(&mut cp);
        assert!(cp.step_states.contains_key("init-precheck"), "本次 init 的预检结果保留");
        assert!(cp.step_states.contains_key("k8s"), "install state untouched");
        assert!(!cp.step_states.contains_key("join-worker"), "old join cleared before new init");
        assert!(!cp.step_states.contains_key("reset"), "old reset marker cleared before new init");
        // init 本身随后由收尾逻辑写成 Ok，这里只验证清理范围不误伤 k8s

        let mut w1 = m("w1", Role::Worker, None, Some("c1"));
        w1.step_states.insert("join-worker".into(), ok_state());
        let mut w2 = m("w2", Role::Worker, None, Some("other"));
        w2.step_states.insert("join-worker".into(), ok_state());
        let mut ms = vec![w1, w2];
        let mut sel = BTreeSet::new();
        sel.insert("w2".to_string());
        apply_membership(&mut ms, "c1", &sel);
        assert!(!ms[0].step_states.contains_key("join-worker"), "removed member progress cleared");
        assert!(!ms[1].step_states.contains_key("join-worker"), "transferred member progress cleared");
    }

    #[test]
    fn k8s_batch_selection_respects_role_and_join_command() {
        use super::{
            k8s_batch_disabled_reason, k8s_batch_steps_for_role, k8s_selected_batch_steps,
            k8s_standard_batch_steps,
        };

        let mut cp = m("cp1", Role::ControlPlane, None, Some("c1"));
        for sid in ["init-precheck", "init", "cni", "join-cp", "kops-upgrade-control"] {
            cp.enabled_steps.insert(sid.into());
        }
        assert_eq!(
            k8s_selected_batch_steps(&cp, false),
            vec!["init-precheck", "init", "cni", "join-cp"]
        );
        assert_eq!(
            k8s_standard_batch_steps(Role::ControlPlane),
            vec!["init-precheck", "init", "cni", "join-cp"]
        );
        assert!(k8s_batch_disabled_reason("kops-upgrade-control", true).is_some());
        assert!(k8s_batch_disabled_reason("kops-upgrade-precheck", true).is_some());
        assert!(k8s_batch_disabled_reason("reset", true).is_some());

        let mut w = m("w1", Role::Worker, None, Some("c1"));
        for sid in ["k8s-node-prep", "join-worker", "kops-upgrade-node"] {
            w.enabled_steps.insert(sid.into());
        }
        assert_eq!(
            k8s_selected_batch_steps(&w, false),
            vec!["k8s-node-prep"],
            "no cached join command: join-worker must not enter the queue"
        );
        assert_eq!(k8s_selected_batch_steps(&w, true), vec!["k8s-node-prep", "join-worker"]);
        assert_eq!(k8s_standard_batch_steps(Role::Worker), vec!["k8s-node-prep", "join-worker"]);
        assert!(k8s_batch_disabled_reason("join-worker", false).is_some());
        assert!(k8s_batch_disabled_reason("join-worker", true).is_none());
        assert!(k8s_batch_disabled_reason("kops-upgrade-node", true).is_some());
        assert!(k8s_batch_steps_for_role(Role::Standalone).is_empty());
    }

    #[test]
    fn cluster_hosts_entries_builds_cluster_mappings() {
        let mut st = crate::model::AppState::default();
        let mut cp = m("k8s-master", Role::ControlPlane, None, Some("c1"));
        cp.host = "192.168.122.79".into();
        cp.probe = Some(crate::model::ProbeReport {
            primary_ip: "192.168.122.79".into(),
            ..Default::default()
        });
        let mut w1 = m("k8s-worker1", Role::Worker, None, Some("c1"));
        w1.host = "192.168.122.80".into();
        w1.params.entry("k8s-node-prep".into()).or_default()
            .insert("hostname".into(), "worker-one".into());
        let mut w2 = m("主节点", Role::Worker, None, Some("c1"));
        w2.host = "192.168.122.81".into();
        let other = m("foreign", Role::Worker, None, Some("c2"));
        st.machines.extend([cp, w1, w2, other]);

        let entries = cluster_hosts_entries(&st, Some("c1"));
        assert_eq!(
            entries,
            "192.168.122.79 k8s-master\n192.168.122.80 worker-one",
            "显式 Node 名优先，无法推断的中文机器名与别集群成员跳过"
        );
        assert_eq!(node_name_of(&st.machines[2]), "", "非法 DNS 名不作为 Node 名默认");
        assert_eq!(cluster_hosts_entries(&st, None), "");
    }

    // entries 空参防线：执行/入队预检推导失败要拦在 GUI 侧，不发必死的
    // "hosts-add"（远端 no entries given exit 1，现场踩过）
    #[test]
    fn cluster_hosts_entries_fill_and_derive_guard() {
        let mut st = crate::model::AppState::default();
        let mut cp = m("k8s-master", Role::ControlPlane, None, Some("c1"));
        cp.host = "192.168.122.79".into();
        cp.probe = Some(crate::model::ProbeReport {
            primary_ip: "192.168.122.79".into(),
            ..Default::default()
        });
        st.machines.push(cp);
        // 未归属集群（单机装机不走集群功能）：退化为本机自解析
        let orphan = m("lonely", Role::Standalone, None, None);
        st.machines.push(orphan);
        // 未归属集群且本机映射也推不出（host 非 IP 字面量、没探测、机器名非法）
        let mut cn = m("主节点", Role::Standalone, None, None);
        cn.host = "myhost.example".into();
        st.machines.push(cn);
        // 归属了集群，但唯一成员（它自己）也推不出：中文机器名 + host 非 IP + 没探测
        let mut empty_cluster = m("孤节点", Role::ControlPlane, None, Some("c9"));
        empty_cluster.host = "myhost.example".into();
        st.machines.push(empty_cluster);

        // 归属集群 + 探测主 IP：推导成功；fill 注入到 params
        derive_cluster_hosts_entries(&st, &st.machines[0])
            .expect("clustered+probed machine: entries derivable");
        assert!(fill_cluster_hosts_entries(&mut st, "k8s-master").is_ok());
        assert_eq!(
            st.machines[0].params["k8s-hosts"]["entries"], "192.168.122.79 k8s-master",
            "empty entries: cluster mappings injected"
        );

        // 未归属集群：本机自解析兜底（单机装机的 k8s-hosts 由此可用）
        let self_entry = derive_cluster_hosts_entries(&st, &st.machines[1])
            .expect("cluster-less machine falls back to self mapping");
        assert_eq!(self_entry, "10.0.0.1 lonely", "self mapping from host IP + machine name");

        // 已手填的不被覆盖
        st.machines[0]
            .params
            .get_mut("k8s-hosts")
            .unwrap()
            .insert("entries".into(), "10.9.9.9 manual".into());
        assert!(fill_cluster_hosts_entries(&mut st, "k8s-master").is_ok());
        assert_eq!(
            st.machines[0].params["k8s-hosts"]["entries"], "10.9.9.9 manual",
            "manually filled entries are kept"
        );

        // 无集群且本机映射也推不出：报错说明缺什么（fill 同样 Err，执行侧拦下）
        let err = derive_cluster_hosts_entries(&st, &st.machines[2])
            .expect_err("no cluster + no self mapping: must refuse");
        assert!(err.contains("未归属集群"), "names the machine: {err}");
        assert!(fill_cluster_hosts_entries(&mut st, "主节点").is_err());

        // 归属集群但成员全推不出：报集群侧原因
        let err = derive_cluster_hosts_entries(&st, &st.machines[3])
            .expect_err("cluster whose members are all undeducible: must refuse");
        assert!(err.contains("集群成员的主 IP"), "points at cluster members: {err}");

        // 机器 id 不存在：fill 视为无事可做（不拦）
        assert!(fill_cluster_hosts_entries(&mut st, "ghost").is_ok());
    }
}
