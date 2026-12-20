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
    /// 本页步骤卡片是否已做过"默认展开"种子（只播一次，之后尊重用户手动收起）
    pub expanded_seeded: bool,
}

impl Default for K8sMgmtState {
    fn default() -> Self {
        Self {
            cluster_sel: -1,
            pick_open: false,
            pick_sel: BTreeSet::new(),
            expanded_seeded: false,
        }
    }
}

/// 控制面侧的步骤，按执行顺序：init → cni → join-cp（抓取 join 命令存入集群）
const CP_INIT_STEPS: [&str; 3] = ["init", "cni", "join-cp"];
/// 控制面侧的升级步骤：先只读 plan，再升控制面；drain/uncordon 是升级伴生动作
const CP_UPGRADE_STEPS: [&str; 4] =
    ["kops-upgrade-plan", "kops-upgrade-control", "kops-drain", "kops-uncordon"];
/// worker 侧升级：kubeadm upgrade node（控制面必须先升）
const WORKER_UPGRADE_STEPS: [&str; 1] = ["kops-upgrade-node"];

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
        ui.label(egui::RichText::new("·").weak());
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
    // 本页步骤卡片默认展开（hostname/swap/CNI/系列这些参数就摆在卡片里，不让用户猜）：
    // 只在首次进页时播种一次；这些步骤在装机向导里被隐藏，播种对向导无副作用
    if !app.k8sm.expanded_seeded {
        for sid in
            ["k8s-node-prep", "init", "cni", "join-cp", "kops-upgrade-plan", "kops-upgrade-control", "kops-drain", "kops-uncordon", "kops-upgrade-node"]
        {
            app.wizard.expanded.insert(sid.to_string());
        }
        app.k8sm.expanded_seeded = true;
    }
    let candidates = import_candidates(&app.state.groups, &app.state.machines);

    if app.state.clusters.is_empty() {
        ui.vertical_centered(|ui| {
            ui.add_space(30.0);
            ui.label("还没有 K8s 集群。集群和分组是两回事：分组=项目/资产，集群=一套 K8s（成员从所有机器里勾选，可跨组）。");
            ui.horizontal(|ui| {
                if ui.button("+ 新建集群").clicked() {
                    create_cluster_and_pick(app);
                }
                if !candidates.is_empty() && ui.button("从分组导入").on_hover_text(
                    "把含有控制面的分组各生成一个同名集群：成员机器与已缓存的 join 命令一起搬过去",
                ).clicked() {
                    import_from_groups(app, &candidates);
                }
            });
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

    // 整页滚动：内容超出一屏（成员表 + 节点准备 + ①②③④）时不被裁掉。
    // 底部留 8px 外边距：滚动区若一直顶到面板边界，会盖住日志面板拖动条的
    // 上半段命中区（egui 命中同距并列取最后注册者），日志面板就拖不大了
    egui::Frame::new()
        .outer_margin(egui::Margin { bottom: 8, ..Default::default() })
        .show(ui, |ui| {
            egui::ScrollArea::vertical()
                .auto_shrink([false, false])
                .show(ui, |ui| body(app, ui, &candidates));
        });
}

fn body(app: &mut App, ui: &mut egui::Ui, candidates: &[(String, String, Vec<String>)]) {
    // ---- 集群选择 + 管理 ----
    let idx = if app.k8sm.cluster_sel < 0 {
        default_cluster_idx_of(&app.state.clusters, &app.state.machines)
    } else {
        crate::ui::batch::safe_group_idx(app.k8sm.cluster_sel, app.state.clusters.len())
    };
    ui.horizontal(|ui| {
        ui.label("集群：");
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
    ui.separator();

    let Some(cluster) = app.state.clusters.get(idx).cloned() else { return };
    // step_card 需要 &mut App，registry 先克隆出来（向导/KVM 页同款做法）
    let registry = app.registry.clone();
    let mut members = members_ordered(&app.state.machines, &cluster.id);
    let stored = app.state.join_commands.get(&cluster.id).cloned();

    // ---- 成员与状态表 ----
    if members.is_empty() {
        ui.horizontal(|ui| {
            ui.label("集群内还没有成员：点「成员管理」按树勾选（master 角色需为控制面、worker 为 Worker）");
            if ui.small_button("成员管理…").clicked() {
                app.k8sm.pick_sel.clear();
                app.k8sm.pick_open = true;
            }
        });
    } else {
        ui.horizontal(|ui| {
            ui.heading(format!("成员（{}）", members.len()));
            if ui
                .small_button("成员管理…")
                .on_hover_text("树形勾选成员（层级 = 跳板链）；确定后勾选清单就是整份成员名单")
                .clicked()
            {
                // 预勾现有成员：打开即所见即所得
                app.k8sm.pick_sel = members.iter().map(|m| m.id.clone()).collect();
                app.k8sm.pick_open = true;
            }
        });
        egui::Grid::new("k8sm_members")
            .num_columns(9)
            .spacing([10.0, 3.0])
            .show(ui, |ui| {
                for h in ["机器", "角色", "主机", "所属组", "初始化", "加入", "升级节点", "操作"] {
                    ui.label(egui::RichText::new(h).weak());
                }
                ui.end_row();
                // iter_mut：角色改动同步进本地副本，本帧后续区块（节点准备/①②③）即时生效
                for m in members.iter_mut() {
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
                            .on_hover_text("kubeadm reset：把本机移出集群并清空集群数据（确认词 reset）")
                            .clicked()
                        {
                            crate::ui::wizard::request_run(app, &m.id, "reset");
                        }
                        if ui
                            .small_button("移出")
                            .on_hover_text("把本机移出集群（只改归属，不动远程机器）")
                            .clicked()
                        {
                            if let Some(mm) = app.state.machine_mut(&m.id) {
                                mm.cluster_id = None;
                            }
                            app.mark_dirty();
                        }
                    });
                    ui.end_row();
                }
            });
        ui.separator();
    }

    // 角色改动已在成员表里同步进 members，这里重算：集群动作区当帧即反映新角色
    let workers: Vec<&Machine> = members.iter().filter(|m| m.role == Role::Worker).collect();
    let has_cp = members.iter().any(|m| m.role == Role::ControlPlane);

    // ---- 操作目标面板：成员表点选谁，下面就显示谁的卡片 ----
    // （100 台 worker 也不怕：卡片只按"选中的一台"渲染，集群级动作单独成条）
    let Some(sel) = selected_member(&members, app.selected.as_deref()) else { return };
    ui.heading(format!("操作目标：{}（{}）", sel.name, sel.role.label()));
    ui.label(
        egui::RichText::new(
            "流程：控制面 init → CNI → join-cp → 逐台 worker 节点准备 → join；\
             在成员表点选机器切换操作目标",
        )
        .weak()
        .small(),
    );
    match sel.role {
        Role::ControlPlane => {
            ui.label(
                egui::RichText::new("① 初始化控制面（hostname 必须唯一，firewalld 激活要勾关闭）").strong(),
            );
            for sid in CP_INIT_STEPS {
                if let Some(step) = find_step(&registry, sid) {
                    crate::ui::wizard::step_card(app, ui, &sel.id, step);
                    ui.add_space(4.0);
                }
            }
            // join 编排属控制面视角：join 命令展示 + 一键下发（放主控面板）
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
                        egui::RichText::new("（上面 join-cp 执行后，join 命令会自动存到这里）").weak(),
                    );
                }
            }
            ui.horizontal(|ui| {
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
                ui.label(egui::RichText::new("单台 join 用成员表行「join」或 worker 面板的 join 卡").weak());
            });
            ui.separator();
            ui.label(
                egui::RichText::new(
                    "③ 升级控制面（官方顺序：先 plan 只读，再逐系列小步走）",
                )
                .strong(),
            );
            for sid in CP_UPGRADE_STEPS {
                if let Some(step) = find_step(&registry, sid) {
                    crate::ui::wizard::step_card(app, ui, &sel.id, step);
                    ui.add_space(4.0);
                }
            }
            ui.separator();
            // 机器不够的经典玩法：单节点集群 / 小集群让 master 也调度业务 Pod
            ui.label(egui::RichText::new("控制面兼跑业务（机器不够时）").strong());
            ui.label(
                egui::RichText::new(
                    "kubeadm 默认给控制面打调度污点，业务 Pod 不会往上调；\
                     「去污点」= master 兼当 worker（单节点集群即成，业务系统也跟着装 master 上）；\
                     「重加污点」= 恢复纯控制面（已在跑的业务 Pod 不驱逐，重排时才挪走）",
                )
                .weak()
                .small(),
            );
            for sid in ["kops-workload-on", "kops-workload-off"] {
                if let Some(step) = find_step(&registry, sid) {
                    crate::ui::wizard::step_card(app, ui, &sel.id, step);
                    ui.add_space(4.0);
                }
            }
            ui.separator();
            // 集群冒烟测试：一键验证 调度 / Service / DNS（自动创建+清理测试资源）
            ui.label(egui::RichText::new("集群冒烟测试（部署测试应用自动验证，约 1-3 分钟）").strong());
            ui.label(
                egui::RichText::new(
                    "部署 2 副本 nginx → 验证调度 → NodePort 连通 → 集群 DNS → 自动清理测试资源；\
                     缺 kube-proxy/CoreDNS 插件时会自动补齐（恢复自夭折 init 的集群建议跑一次）",
                )
                .weak()
                .small(),
            );
            if ui.button("部署测试应用并验证").clicked() {
                crate::ui::ops::run_k8sops_smoke(app, &sel.id);
            }
        }
        Role::Worker => {
            ui.label(
                egui::RichText::new(
                    "节点准备（只有 worker 需要：唯一 hostname = k8s Node 名 + 关 swap + 内核前置；\
                     控制面的这些在它自己的 init 卡片里）",
                )
                .strong(),
            );
            if let Some(step) = find_step(&registry, "k8s-node-prep") {
                crate::ui::wizard::step_card(app, ui, &sel.id, step);
                ui.add_space(4.0);
            }
            ui.separator();
            ui.label(egui::RichText::new("加入集群（执行集群缓存的 join 命令；master Ready 后执行）").strong());
            if let Some(step) = find_step(&registry, builtin::NATIVE_JOIN_WORKER) {
                crate::ui::wizard::step_card(app, ui, &sel.id, step);
                ui.add_space(4.0);
            }
            ui.separator();
            ui.label(egui::RichText::new("升级本节点（控制面必须先升）").strong());
            for sid in WORKER_UPGRADE_STEPS {
                if let Some(step) = find_step(&registry, sid) {
                    crate::ui::wizard::step_card(app, ui, &sel.id, step);
                    ui.add_space(4.0);
                }
            }
        }
        Role::Standalone => {
            ui.label(egui::RichText::new(
                "这台还是「独立」角色：在成员表的角色下拉里设为 控制面 或 Worker，卡片才会出现",
            ).weak());
        }
    }
    ui.separator();

    // ---- 集群动作（跨成员；成员多时也不随台数膨胀） ----
    ui.heading("集群动作");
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
    ui.horizontal(|ui| {
        if ui
            .button("查看节点状态")
            .on_hover_text("在控制面上执行 kubectl get nodes -o wide（输出进日志面板）")
            .clicked()
        {
            crate::ui::ops::run_ops_cmd(
                app,
                &sel.id,
                "查看节点状态",
                "kubectl get nodes -o wide",
                "ops-nodes",
                60,
            );
        }
    });
    ui.label(
        egui::RichText::new(
            "④ 销毁：成员表行「reset」按钮（确认词 reset），先逐台 worker 最后控制面；\
             reset 只清本机集群数据，重装从操作目标重新开始",
        )
        .weak(),
    );

    // ---- 成员管理弹窗：按跳板层级的树形勾选 ----
    if app.k8sm.pick_open {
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
                    apply_membership(&mut app.state.machines, &cluster.id, &app.k8sm.pick_sel);
                if changed > 0 {
                    app.mark_dirty();
                }
            }
            app.k8sm.pick_sel.clear();
        } else if !open {
            app.k8sm.pick_sel.clear();
        }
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
        apply_membership, default_cluster_idx_of, import_candidates, members_ordered,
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
}
