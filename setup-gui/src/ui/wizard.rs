//! 单机装机向导：步骤卡片（三态）、连跑、参数表单。
//! step_card 是共享渲染器，KVM/备份页复用。

use crate::app::App;
use crate::model::{Machine, StepState, StepStatus};
use crate::steps::{builtin, find_step, grouped_step_ids};
use crate::steps::schema::{Danger, ParamType, StepDef};
use std::collections::{BTreeMap, BTreeSet};

#[derive(Default)]
pub struct WizardState {
    /// 当前展开的步骤，键 = (machine_id, step_id)
    pub expanded: BTreeSet<(String, String)>,
    /// 用户手动点过标题的步骤：本次会话内不再按状态自动改它的展开状态
    pub manual_toggled: BTreeSet<(String, String)>,
    /// 可搜索下拉的过滤状态（词 + 弹层开合），键 = (machine_id, step_id, param key)。
    /// 过滤词只在弹层开着时有意义，开合检测与清理由 searchable_combo 负责
    pub combo_filters: BTreeMap<(String, String, String), crate::ui::searchable_combo::SearchFilter>,
    pub preview: Option<(String, String)>,
}

/// 向导可见性谓词，三处共用（分组导航 / 全局连跑 / 批量页并行与结果矩阵）：
/// bk-* 归镜像备份页、非基础 kvm-* 归 KVM 管理页、集群级 K8s 步骤归「K8s 管理」页，
/// 剩余步骤再按发行版/角色过滤。连跑与卡片显示同一清单，隐藏步骤不进队列。
pub(crate) fn wizard_step_visible(s: &StepDef, m: &Machine) -> bool {
    if s.id.starts_with("bk-") {
        return false;
    }
    if s.id.starts_with("kvm-") && !builtin::is_kvm_basic_step(&s.id) {
        return false;
    }
    if builtin::is_k8s_mgmt_step(&s.id) {
        return false;
    }
    s.applies_to(m.distro.as_ref(), m.role)
}

/// 单步状态归约：卡片徽标与分组聚合共用同一判定，避免两处漂移。
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum BadgeKind {
    Done,
    Changed,
    Failed,
    Running,
    Skipped,
    Canceled,
    ProbeSatisfied,
    Idle,
}

impl BadgeKind {
    /// 完成态：执行成功 / 已变更 / 探测已满足
    fn is_done(self) -> bool {
        matches!(self, BadgeKind::Done | BadgeKind::Changed | BadgeKind::ProbeSatisfied)
    }
}

/// 聚合结果：done/total/failed/running/probe 均是组内计数。
#[derive(Clone, Copy, Debug, Default)]
struct GroupProgress {
    done: usize,
    total: usize,
    failed: usize,
    running: usize,
    probe: usize,
}

fn badge_kind(
    state: Option<&StepState>,
    running_now: bool,
    m: &Machine,
    step_id: &str,
) -> BadgeKind {
    if running_now {
        return BadgeKind::Running;
    }
    match state.map(|s| s.status) {
        Some(StepStatus::Ok) => BadgeKind::Done,
        Some(StepStatus::Changed) => BadgeKind::Changed,
        Some(StepStatus::Failed) => BadgeKind::Failed,
        Some(StepStatus::Running) => BadgeKind::Running,
        Some(StepStatus::Skipped) => BadgeKind::Skipped,
        Some(StepStatus::Canceled) => BadgeKind::Canceled,
        Some(StepStatus::Pending) | None => {
            if probe_satisfied(step_id, m).is_some() {
                BadgeKind::ProbeSatisfied
            } else {
                BadgeKind::Idle
            }
        }
    }
}

fn group_progress(m: &Machine, step_ids: &[String]) -> GroupProgress {
    let mut p = GroupProgress { total: step_ids.len(), ..Default::default() };
    for sid in step_ids {
        let state = m.step_states.get(sid);
        let running_now = state.map(|s| s.status == StepStatus::Running).unwrap_or(false);
        match badge_kind(state, running_now, m, sid) {
            k if k.is_done() => {
                p.done += 1;
                if k == BadgeKind::ProbeSatisfied {
                    p.probe += 1;
                }
            }
            BadgeKind::Failed => p.failed += 1,
            BadgeKind::Running => p.running += 1,
            _ => {}
        }
    }
    p
}

/// 分组徽标优先级：运行中 > 有失败 > 全完成 > 探测满足 > 未开始。
fn group_badge(p: GroupProgress) -> (String, egui::Color32) {
    if p.total == 0 {
        return ("—".into(), egui::Color32::GRAY);
    }
    if p.running > 0 {
        return ("运行中".into(), egui::Color32::from_rgb(90, 170, 250));
    }
    if p.failed > 0 {
        return (format!("{} 失败", p.failed), egui::Color32::from_rgb(220, 80, 80));
    }
    if p.done == p.total {
        return ("完成 ✓".into(), egui::Color32::from_rgb(70, 180, 100));
    }
    if p.probe > 0 {
        return ("探测满足".into(), egui::Color32::from_rgb(90, 170, 250));
    }
    ("未开始".into(), egui::Color32::GRAY)
}

/// 分组大框（fieldset）：装机向导 / KVM 管理 / K8s 管理共用的视觉样式。
/// 调用方在闭包里自行摆放标题行、说明与内容（标题行 → 可选 separator → 内容）。
pub(crate) fn fieldset(ui: &mut egui::Ui, add_contents: impl FnOnce(&mut egui::Ui)) {
    let border = ui.visuals().widgets.noninteractive.bg_stroke.color;
    let fill = ui.visuals().faint_bg_color;
    egui::Frame::new()
        .fill(fill)
        .stroke(egui::Stroke::new(1.0, border))
        .corner_radius(6.0)
        .inner_margin(egui::Margin::same(10))
        .outer_margin(egui::Margin::symmetric(0, 6))
        .show(ui, |ui| {
            ui.set_width(ui.available_width());
            add_contents(ui);
        });
}

/// 分组头进度摘要：供 KVM / K8s 管理页的字段集复用
/// 返回 (完成数, 总数, 徽标文本, 徽标颜色)，口径与装机向导分组一致
pub(crate) fn group_summary(
    m: &Machine,
    step_ids: &[String],
) -> (usize, usize, String, egui::Color32) {
    let p = group_progress(m, step_ids);
    let (badge, color) = group_badge(p);
    (p.done, p.total, badge, color)
}

pub(crate) fn render(app: &mut App, ui: &mut egui::Ui) {
    let Some(machine_id) = app.selected.clone() else {
        ui.vertical_centered(|ui| {
            ui.add_space(60.0);
            ui.label("← 从左侧添加或选择一台机器");
        });
        return;
    };
    let Some(m) = app.state.machine(&machine_id).cloned() else {
        return;
    };

    // ---- 机器头 ----
    ui.horizontal(|ui| {
        ui.heading(format!("{}", m.name));
        if let Some(d) = &m.distro {
            let (family_tag, color) = match d.family {
                Some(crate::model::Family::Deb) => ("apt 系", egui::Color32::from_rgb(80, 140, 220)),
                Some(crate::model::Family::Rhel) => ("yum/dnf 系", egui::Color32::from_rgb(220, 130, 60)),
                None => ("未知家族", egui::Color32::GRAY),
            };
            ui.label(
                egui::RichText::new(format!(" {family_tag} "))
                    .color(egui::Color32::WHITE)
                    .background_color(color),
            );
            ui.label(egui::RichText::new(format!("{} · {}", d.pretty, d.arch)).weak());
        } else {
            ui.label(egui::RichText::new("（未探测发行版，先跑「探测 + 连通性体检」）").weak());
        }
        if let Some(h) = &m.health {
            let tag = if h.direct_ok {
                "直连 √"
            } else if h.proxy_ok {
                "仅代理可达"
            } else {
                "均不通"
            };
            let color = if h.direct_ok || h.proxy_ok {
                egui::Color32::from_rgb(60, 160, 90)
            } else {
                egui::Color32::from_rgb(200, 70, 70)
            };
            ui.label(egui::RichText::new(format!(" {tag} ")).color(egui::Color32::WHITE).background_color(color))
                .on_hover_text(&h.detail);
        }
        // 现状报告（网卡/源/Docker/KVM）已迁至底部状态栏
    });
    ui.horizontal(|ui| {
        ui.label(format!("{}@{}:{}", m.username, m.host, m.port)).on_hover_text(&m.notes);
        if ui
            .small_button("重新执行探测")
            .on_hover_text("重新执行「探测 + 连通性体检」步骤（等价于在下方步骤卡点执行）：刷新发行版徽标与直连/代理建议，过程记入日志")
            .clicked()
        {
            app.launch_step(&machine_id, builtin::NATIVE_DETECT);
        }
    });
    ui.separator();

    // ---- 连跑控制 ----
    ui.horizontal(|ui| {
        ui.checkbox(&mut app.continue_on_fail, "失败继续");
        ui.checkbox(
            &mut app.auto_detect_after_queue,
            "完成后重新探测",
        )
        .on_hover_text("连跑队列全部完成后自动补跑一次「探测 + 连通性体检」，刷新系统/网络现状");
        // 与分组导航同一可见性谓词：本页隐藏的步骤（备份/KVM/K8s管理）不进队列
        let steps: Vec<String> = app
            .state
            .machine(&machine_id)
            .map(|m2| {
                app.registry
                    .iter()
                    .filter(|s| wizard_step_visible(s, m2) && m2.enabled_steps.contains(&s.id))
                    .map(|s| s.id.clone())
                    .collect()
            })
            .unwrap_or_default();
        if ui.button(format!("连跑勾选步骤（{}）", steps.len())).clicked() {
            if steps.is_empty() {
                app.toast("没有勾选任何步骤");
            } else {
                // start_run_queue 会替换该机器的队列；不动其他机器的队列
                app.start_run_queue(&machine_id, steps);
            }
        }
        let queued = app.run_queue.get(&machine_id).map(|q| q.len()).unwrap_or(0);
        if queued > 0 {
            ui.label(format!("队列 {queued} 步…"));
            if ui.small_button("× 清空队列").clicked() {
                app.run_queue.remove(&machine_id);
                app.queue_nofail_remove(&machine_id);
                app.finish_batch_if_idle();
            }
        }
        let running = app.running.get(&machine_id).copied().unwrap_or(0);
        if running > 0 && ui.button(format!("停止全部作业({running})")).clicked() {
            app.jobs.cancel_all_for_machine(&machine_id);
        }
    });
    ui.separator();

    // ---- 分组 fieldset：一页纵向展示全部可见组，每组一个带边框的大框 ----
    let registry = app.registry.clone();
    // 过滤规则统一在 wizard_step_visible 执行；隐藏步骤（bk-*/非基础 kvm-*/集群级 K8s）不显示
    let grouped: Vec<(String, Vec<String>)> = grouped_step_ids(&registry, &app.step_groups, |s| {
        wizard_step_visible(s, &m)
    })
    .into_iter()
    .filter(|(_, ids)| !ids.is_empty())
    .collect();

    egui::ScrollArea::vertical().auto_shrink([false, false]).show(ui, |ui| {
        if grouped.is_empty() {
            ui.label("没有适合本机的步骤");
            return;
        }
        let failed_color = egui::Color32::from_rgb(220, 80, 80);
        let running_color = egui::Color32::from_rgb(90, 170, 250);

        for (gid, ids) in &grouped {
            let p = group_progress(&m, ids);
            let (title, hint) = app
                .step_groups
                .iter()
                .find(|g| g.id.as_str() == gid.as_str())
                .map(|g| (g.title.clone(), g.hint.clone()))
                .unwrap_or_else(|| (gid.clone(), String::new()));
            let (badge, color) = group_badge(p);
            let enabled_in_group: Vec<String> = ids
                .iter()
                .filter(|sid| m.enabled_steps.contains(*sid))
                .cloned()
                .collect();
            let has_danger = enabled_in_group.iter().any(|sid| {
                matches!(
                    find_step(&registry, sid).map(|s| s.danger),
                    Some(Danger::Destructive) | Some(Danger::Warn)
                )
            });
            let hover = if has_danger {
                "只连跑本组已勾选步骤（队列按全局 order）；含危险操作，与全局连跑一致不再单独确认"
            } else {
                "只连跑本组已勾选步骤（队列按全局 order），与全局连跑同一入口"
            };

            fieldset(ui, |ui| {
                ui.horizontal_wrapped(|ui| {
                    ui.label(egui::RichText::new(title.as_str()).strong().size(16.0));
                    ui.label(
                        egui::RichText::new(format!("{}/{} 完成", p.done, p.total))
                            .color(color)
                            .strong(),
                    );
                    ui.label(egui::RichText::new(format!("（{badge}）")).color(color));
                    if p.failed > 0 {
                        ui.label(
                            egui::RichText::new(format!("{} 失败", p.failed))
                                .color(failed_color),
                        );
                    }
                    if p.running > 0 {
                        ui.label(
                            egui::RichText::new(format!("{} 运行中", p.running))
                                .color(running_color),
                        );
                    }
                    if p.probe > 0 {
                        ui.label(
                            egui::RichText::new(format!("{} 探测满足", p.probe))
                                .color(running_color),
                        );
                    }
                    if ui
                        .small_button("连跑本组")
                        .on_hover_text(hover)
                        .clicked()
                    {
                        if enabled_in_group.is_empty() {
                            app.toast("本组没有勾选任何步骤");
                        } else {
                            // start_run_queue 按传入顺序排队；ids 已由 grouped_step_ids 按全局 order 排好
                            app.start_run_queue(&machine_id, enabled_in_group.clone());
                        }
                    }
                });
                if !hint.is_empty() {
                    ui.label(egui::RichText::new(hint.as_str()).weak().small());
                }
                ui.separator();
                for sid in ids {
                    if let Some(step) = find_step(&registry, sid) {
                        step_card(app, ui, &machine_id, step);
                        ui.add_space(4.0);
                    }
                }
            });
        }
        ui.add_space(4.0);
    });
}

// ---------- 共享步骤卡片 ----------

/// 未执行过的步骤，若探测现状显示"目标已满足"，用蓝色徽标替代灰「未执行」：
/// 让"这台机这件事已经成了/信息已拿到"与"还没任何信息"区分开（用户不必再惦记执行）
fn probe_satisfied(step_id: &str, m: &crate::model::Machine) -> Option<&'static str> {
    let p = m.probe.as_ref()?;
    match step_id {
        // 当前 IP/网关已探测到并预填进参数表单（无论 DHCP 还是静态，信息已在）
        "static-ip" if !p.primary_ip.is_empty() => Some("已设置"),
        // 已是国内镜像源，换源目标已达成
        "mirror" if p.mirror_is_domestic() => Some("已设置"),
        // Docker 已安装
        "docker" if !p.docker_version.is_empty() => Some("已安装"),
        // containerd 已装且 ≥1.7（kubeadm 要 CRI v1；<1.7 仍需执行 containerd-install 升级）
        "containerd-install" if p.containerd_version_at_least(1, 7) => Some("已安装"),
        // qemu 已装（libvirtd 是否在跑由 KVM 页下拉判定）
        "kvm-install" if p.kvm_installed => Some("已安装"),
        _ => None,
    }
}

/// 「代理已配置·无需执行」徽章的守卫：容器代理卡的目标是写 daemon drop-in，
/// 而体检的 has_proxy_env 只覆盖 apply 的产物（环境变量/apt//etc/environment）——
/// apply 跑过但 drop-in 没写时不能说"无需执行"，否则恰好漏掉最该跑的一步
fn daemon_proxy_dropin_ok(step_id: &str, h: &crate::model::HealthReport) -> bool {
    match step_id {
        "proxy-docker" => h.docker_proxy_dropin,
        "proxy-containerd" => h.containerd_proxy_dropin,
        _ => true,
    }
}

fn status_badge(
    ui: &mut egui::Ui,
    state: Option<&StepState>,
    running_now: bool,
    m: &Machine,
    step_id: &str,
) {
    let kind = badge_kind(state, running_now, m, step_id);
    if kind == BadgeKind::ProbeSatisfied {
        // 探测满足：保留原来的「已设置/已安装」文案与说明
        let text = probe_satisfied(step_id, m).unwrap_or("已满足");
        ui.label(egui::RichText::new(text).color(egui::Color32::from_rgb(90, 170, 250)))
            .on_hover_text(
                "探测到目标已满足（IP 已填入参数 / 已是国内源 / 软件已在），\
                蓝色 = 无需执行，不是「未执行」；仍可手动执行，脚本会按现状自行处理",
            );
        return;
    }
    let (text, color) = match kind {
        BadgeKind::Done => ("成功", egui::Color32::from_rgb(70, 180, 100)),
        BadgeKind::Changed => ("已变更", egui::Color32::from_rgb(60, 180, 190)),
        BadgeKind::Failed => ("失败", egui::Color32::from_rgb(220, 80, 80)),
        BadgeKind::Running => ("运行中", egui::Color32::from_rgb(90, 170, 250)),
        BadgeKind::Skipped => ("已跳过", egui::Color32::GRAY),
        BadgeKind::Canceled => ("已取消", egui::Color32::from_rgb(220, 160, 70)),
        BadgeKind::Idle => ("未执行", egui::Color32::GRAY),
        BadgeKind::ProbeSatisfied => unreachable!(),
    };
    ui.label(egui::RichText::new(text).color(color));
}

/// 渲染一个步骤卡片（向导 / KVM / K8s 管理 / 备份页共用）
pub(crate) fn step_card(app: &mut App, ui: &mut egui::Ui, machine_id: &str, step: &StepDef) {
    step_card_batched(app, ui, machine_id, step, true, "");
}

/// 带连跑约束的步骤卡片：batchable=false 时左侧复选框置灰并悬停说明原因
/// （KVM/K8s 管理页只允许白名单步骤进入「连跑勾选步骤」队列，
/// 其余步骤仍需在卡片上单步执行；向导/批量页传 true，行为不变）
pub(crate) fn step_card_batched(
    app: &mut App,
    ui: &mut egui::Ui,
    machine_id: &str,
    step: &StepDef,
    batchable: bool,
    disabled_reason: &str,
) {
    let Some(m) = app.state.machine(machine_id).cloned() else { return };
    let enabled = m.enabled_steps.contains(&step.id);
    let state = m.step_states.get(&step.id);
    let running_now = state.map(|s| s.status == StepStatus::Running).unwrap_or(false);

    // 默认全部折叠：成功/未执行/失败都一样，不自动展开；用户手动点过的本次会话内保留。
    let key = (machine_id.to_string(), step.id.clone());
    if !app.wizard.manual_toggled.contains(&key) {
        app.wizard.expanded.remove(&key);
    }

    let mut changed = false;
    let mut enabled2 = enabled;

    egui::Grid::new(("card", machine_id, step.id.clone()))
        .num_columns(3)
        .spacing([6.0, 2.0])
        .show(ui, |ui| {
            if batchable {
                if ui
                    .checkbox(&mut enabled2, "")
                    .on_hover_text("勾选 = 选入「连跑勾选步骤」队列（不影响单步执行）")
                    .changed()
                {
                    changed = true;
                }
            } else {
                let mut off = false;
                ui.add_enabled(false, egui::Checkbox::new(&mut off, ""))
                    .on_hover_text(disabled_reason);
            }
            status_badge(ui, state, running_now, &m, &step.id);
            // 标题行（点击标题展开/收起）
            ui.horizontal(|ui| {
                let expanded = app.wizard.expanded.contains(&key);
                let title = egui::RichText::new(step.title.as_str()).strong();
                if ui.selectable_label(expanded, title).clicked() {
                    app.wizard.manual_toggled.insert(key.clone());
                    if expanded {
                        app.wizard.expanded.remove(&key);
                    } else {
                        app.wizard.expanded.insert(key.clone());
                    }
                }
                // 体检驱动的代理建议徽标（四态）：
                // 真直连 → 跳过；已配置代理且可用 → 无需重复执行；
                // 代理可用但未配置 → 建议执行；配置了但验证失败 → 先查代理；均不通 → 先查网络
                if step.suggest_skip_if_direct {
                    if let Some(h) = &m.health {
                        if h.direct_ok {
                            ui.label(
                                egui::RichText::new(" 直连可达·建议跳过 ")
                                    .size(14.0)
                                    .color(egui::Color32::WHITE)
                                    .background_color(egui::Color32::from_rgb(60, 160, 90)),
                            );
                        } else if h.proxy_ok && h.has_proxy_env && daemon_proxy_dropin_ok(&step.id, h) {
                            ui.label(
                                egui::RichText::new(" 代理已配置·无需执行 ")
                                    .size(14.0)
                                    .color(egui::Color32::WHITE)
                                    .background_color(egui::Color32::from_rgb(60, 180, 190)),
                            )
                            .on_hover_text(
                                "机器上已有代理配置（环境变量/apt//etc/environment；容器代理卡还会核对 \
                                docker/containerd 的代理 drop-in 已写入），且经代理验证出网可用；\
                                重复执行只会重写相同配置，无必要",
                            );
                        } else if h.proxy_ok {
                            ui.label(
                                egui::RichText::new(" 直连不通·代理可用·建议执行 ")
                                    .size(14.0)
                                    .color(egui::Color32::WHITE)
                                    .background_color(egui::Color32::from_rgb(210, 140, 40)),
                            );
                        } else if h.has_proxy_env {
                            ui.label(
                                egui::RichText::new(" 已配置代理·验证失败·先查代理 ")
                                    .size(14.0)
                                    .color(egui::Color32::WHITE)
                                    .background_color(egui::Color32::from_rgb(200, 120, 60)),
                            )
                            .on_hover_text("机器有代理配置但经代理访问体检地址失败：代理服务/凭据/网络可能有问题");
                        } else {
                            ui.label(
                                egui::RichText::new(" 直连与代理均不通·先查网络 ")
                                    .size(14.0)
                                    .color(egui::Color32::WHITE)
                                    .background_color(egui::Color32::from_rgb(200, 70, 70)),
                            );
                        }
                    }
                }
                // 探测驱动的换源建议徽标：已是国内源 → 建议跳过；官方源 → 建议执行
                if step.id == "mirror" {
                    if let Some(p) = &m.probe {
                        if p.mirror_is_domestic() {
                            ui.label(
                                egui::RichText::new(format!(" 已是{}源·建议跳过 ", p.mirror_provider))
                                    .size(14.0)
                                    .color(egui::Color32::WHITE)
                                    .background_color(egui::Color32::from_rgb(60, 160, 90)),
                            )
                            .on_hover_text(format!("当前源域名: {}", p.mirror_hosts.join("，")));
                        } else if p.mirror_kind == "official" {
                            ui.label(
                                egui::RichText::new(" 当前为官方源·建议执行 ")
                                    .size(14.0)
                                    .color(egui::Color32::WHITE)
                                    .background_color(egui::Color32::from_rgb(210, 140, 40)),
                            )
                            .on_hover_text(format!("当前源域名: {}", p.mirror_hosts.join("，")));
                        }
                    }
                }
                // Docker 已安装时给安装步骤提示
                if step.id == "docker" {
                    if let Some(p) = &m.probe {
                        if !p.docker_version.is_empty() {
                            let acc = if p.docker_mirrors.is_empty() {
                                "未配加速器"
                            } else {
                                "已配加速器"
                            };
                            ui.label(
                                egui::RichText::new(format!(" 已安装·{acc} "))
                                    .size(14.0)
                                    .color(egui::Color32::WHITE)
                                    .background_color(egui::Color32::from_rgb(60, 160, 90)),
                            )
                            .on_hover_text(format!(
                                "{}；daemon.json 加速器: {}",
                                p.docker_version,
                                if p.docker_mirrors.is_empty() { "无".to_string() } else { p.docker_mirrors.join("，") }
                            ));
                        }
                    }
                }
                if let Some(s) = state {
                    if !s.summary.is_empty() {
                        let (txt, color) = match s.status {
                            StepStatus::Ok => (s.summary.clone(), egui::Color32::from_rgb(70, 180, 100)),
                            StepStatus::Failed => (s.summary.clone(), egui::Color32::from_rgb(220, 80, 80)),
                            _ => (s.summary.clone(), egui::Color32::GRAY),
                        };
                        ui.label(egui::RichText::new(txt).color(color).small());
                        if !s.finished_at.is_empty() {
                            ui.label(egui::RichText::new(s.finished_at.as_str()).weak().small());
                        }
                    }
                }
                if running_now {
                    ui.spinner();
                }
            });
            ui.end_row();
        });

    if changed {
        let reg = app.registry.clone();
        let settings = app.state.settings.clone();
        if let Some(mm) = app.state.machine_mut(machine_id) {
            if enabled2 {
                mm.enabled_steps.insert(step.id.clone());
            } else {
                mm.enabled_steps.remove(&step.id);
            }
        }
        if enabled2 {
            if let Some(mm) = app.state.machine_mut(machine_id) {
                crate::steps::ensure_params(mm, &step.id, &reg, &settings);
            }
        }
        app.mark_dirty();
    }

    // ---- 展开区 ----
    if app.wizard.expanded.contains(&key) {
        #[allow(deprecated)] // ui.indent 需要 Id
        let indent_id = egui::Id::new(("indent", machine_id.to_string(), step.id.clone()));
        ui.indent(indent_id, |ui| {
            if !step.description.is_empty() {
                // 长说明按句读自动分行（一段一事一行），细节见 schema::fmt_description
                ui.label(
                    egui::RichText::new(crate::steps::schema::fmt_description(&step.description))
                        .weak(),
                );
            }
            ui.add_space(2.0);

            // 参数表单
            if !step.params.is_empty() {
                let mut params = m.params.get(&step.id).cloned().unwrap_or_default();
                egui::Grid::new(("params", machine_id, step.id.clone()))
                    .num_columns(2)
                    .spacing([8.0, 3.0])
                    .show(ui, |ui| {
                        for p in &step.params {
                            // 渲染联动：visible_if 不满足的参数整行不画（值仍留在参数表，
                            // 命中条件时执行语义不变——如 mirror=custom 才显示自定义域名框）
                            if !p.is_visible(&params) {
                                continue;
                            }
                            // 标签悬停也给完整 help：占位短提示看不够时，鼠标移过来就能看全
                            let lab = ui.label(&p.label);
                            if !p.help.is_empty() {
                                lab.on_hover_text(&p.help);
                            }
                            let mut val = params.get(&p.key).cloned().unwrap_or_default();
                            // 未设置过（空）的参数 → 带入动态默认
                            // （如 VM 登录用户 = 宿主机登录账号、桥接网卡 = 探测到的默认路由网卡）；
                            // 带入即写回参数表，用户随后可自由修改，不会被反复覆盖
                            if val.is_empty() {
                                val = crate::ui::kvm::param_dynamic_default(
                                    app, machine_id, &step.id, &p.key,
                                )
                                .filter(|d| !d.is_empty())
                                .unwrap_or_else(|| {
                                    // 设置页「默认参数」的覆盖（如 K8s 大版本/Pod CIDR/DNS），
                                    // 命中后同样写回参数表，用户随后可自由修改
                                    crate::steps::settings_param_default(
                                        &step.id, &p.key, &app.state.settings,
                                    )
                                    .unwrap_or_else(|| p.default_value())
                                });
                            }
                            match &p.ptype {
                                ParamType::Text { prefix, .. } => {
                                    // 动态下拉候选（值, 标签）：
                                    // * kvm-create 的 os-variant ← 该宿主机「列出可用 os-variant」的解析
                                    // * kvm-bridge 的 宿主机网卡 ← 探测到的网卡列表（标签带 IP）
                                    let dynamic = crate::ui::kvm::param_dynamic_options(
                                        app, machine_id, &step.id, &p.key,
                                    );
                                    let host = app
                                        .state
                                        .machine(machine_id)
                                        .map(|m| m.name.clone())
                                        .unwrap_or_else(|| machine_id.to_string());
                                    let is_osvar = step.id == "kvm-create" && p.key == "osvar";
                                    let hover = if is_osvar {
                                        let saved_at = crate::ui::kvm::os_variants_saved_at(app, machine_id)
                                            .map(|t| format!("，{t}"))
                                            .unwrap_or_default();
                                        format!(
                                            "候选 {} 项，来自宿主机 {host} 跑「列出可用 os-variant」的结果{saved_at}；\
                                            输入可实时过滤，选不到的值也允许手输（脚本会回落 generic）",
                                            dynamic.as_ref().map(|o| o.len()).unwrap_or(0)
                                        )
                                    } else {
                                        format!(
                                            "候选 {} 项，来自宿主机 {} 的探测/检测结果（未检测到候选时此参数是手输文本框）",
                                            dynamic.as_ref().map(|o| o.len()).unwrap_or(0), host
                                        )
                                    };
                                    if is_osvar {
                                        // 下拉与「刷新候选」并排放进同一个格（Grid 里格子内
                                        // 多控件必须包 horizontal，否则会串到下一列）
                                        ui.horizontal(|ui| {
                                            // os-variant 候选几十条，用可搜索下拉；过滤状态跨帧保存。
                                            // 当前值不往候选列表里插“xxx（当前值）”——那是陈旧默认值时
                                            // 它永远占着列表第一行当默认项，喧宾夺主；按钮上已显示当前值，
                                            // 弹层里改为弱提示，点任一候选即覆盖
                                            if let Some(opts) = dynamic {
                                                let filter_key = (
                                                    machine_id.to_string(),
                                                    step.id.clone(),
                                                    p.key.clone(),
                                                );
                                                let filter = app
                                                    .wizard
                                                    .combo_filters
                                                    .entry(filter_key)
                                                    .or_default();
                                                crate::ui::searchable_combo::searchable_combo(
                                                    ui,
                                                    (
                                                        "param_dyn_search",
                                                        machine_id.to_string(),
                                                        step.id.clone(),
                                                        p.key.clone(),
                                                    ),
                                                    &opts,
                                                    &mut val,
                                                    filter,
                                                    "输入过滤 os-variant…",
                                                    200.0,
                                                )
                                                .on_hover_text(&hover);
                                            } else {
                                                let fe = egui::TextEdit::singleline(&mut val)
                                                    .desired_width(200.0)
                                                    .hint_text("如 ubuntu24.04；跑一次 oslist 后变下拉");
                                                ui.add(fe).on_hover_text(&hover);
                                            }
                                            // 顺手刷新候选：不用再跑回装机向导找「列出可用 os-variant」
                                            if ui
                                                .small_button("刷新候选")
                                                .on_hover_text(
                                                    "重跑「列出可用 os-variant」刷新候选；\
                                                    结果保存到本机（state.json），重启后无需重跑",
                                                )
                                                .clicked()
                                            {
                                                crate::ui::kvm::refresh_oslist(app, machine_id);
                                            }
                                        });
                                    } else if let Some(mut opts) = dynamic {
                                        // 已有手输值不在候选里时保留为第一项，避免丢配置
                                        // （普通下拉没有搜索，列表里看不到当前值会以为丢了）
                                        if !val.trim().is_empty() && !opts.iter().any(|(v, _)| *v == val) {
                                            opts.insert(0, (val.clone(), format!("{val}（当前值）")));
                                        }
                                        egui::ComboBox::from_id_salt((
                                            "param_dyn", machine_id.to_string(),
                                            step.id.clone(), p.key.clone(),
                                        ))
                                        .selected_text(
                                            opts.iter()
                                                .find(|(v, _)| *v == val)
                                                .map(|(_, l)| l.clone())
                                                .unwrap_or_else(|| {
                                                    if val.is_empty() {
                                                        "选择…".into()
                                                    } else {
                                                        val.clone()
                                                    }
                                                }),
                                        )
                                        .show_ui(ui, |ui| {
                                            for (v, l) in &opts {
                                                ui.selectable_value(&mut val, v.clone(), l);
                                            }
                                        })
                                        .response
                                        .on_hover_text(hover);
                                    } else {
                                        // 占位只放 help 第一句的短形态（整段 help 240px 只能
                                        // 放约 17 个汉字，会被剪得看不懂）；完整说明挂输入框悬停
                                        let fe = egui::TextEdit::singleline(&mut val)
                                            .desired_width(240.0)
                                            .hint_text(p.short_hint());
                                        let resp = ui.add(fe);
                                        if !p.help.is_empty() {
                                            resp.on_hover_text(&p.help);
                                        }
                                    }
                                    if let Some(px) = prefix {
                                        ui.label(egui::RichText::new(format!("(前缀 {px})")).weak().small());
                                    }
                                }
                                ParamType::Select { options } => {
                                    // 动态选项（值, 标签, 是否可选）：
                                    // * kvm-create 的 网络 ← 本机网桥探测（br0 不存在时桥接项置灰）
                                    // * K8s series 的 窗口缓存 ← 设置页探测 pkgs.k8s.io（ui/kvm.rs）
                                    // 未探测过的宿主机回退静态选项（全部可选）
                                    let dyn_opts = crate::ui::kvm::param_dynamic_select_options(
                                        app, machine_id, &step.id, &p.key, &val,
                                    );
                                    let dynamic = dyn_opts.is_some();
                                    let opts: Vec<(String, String, bool)> =
                                        dyn_opts.unwrap_or_else(|| {
                                            options
                                                .iter()
                                                .map(|(v, l)| (v.clone(), l.clone(), true))
                                                .collect()
                                        });
                                    // 当前值指向置灰项（默认值或陈旧保存值）→ 自动改选第一个可用项，
                                    // 不让表单停在必然被脚本拒绝的选项上
                                    if opts.iter().any(|(v, _, en)| !en && *v == val)
                                        && let Some((fallback, _, _)) =
                                            opts.iter().find(|(_, _, en)| *en)
                                    {
                                        val = fallback.clone();
                                    }
                                    let combo = egui::ComboBox::from_id_salt((
                                        "param", machine_id.to_string(), step.id.clone(), p.key.clone(),
                                    ))
                                    .selected_text(
                                        opts.iter()
                                            .find(|(v, _, _)| *v == val)
                                            .map(|(_, l, _)| l.clone())
                                            .unwrap_or_else(|| val.clone()),
                                    )
                                    .show_ui(ui, |ui| {
                                        for (v, l, en) in &opts {
                                            // 置灰项仍显示但不响应点击；Button::selectable =
                                            // egui 0.38 里 SelectableLabel 的替身
                                            let resp = ui.add_enabled(
                                                *en,
                                                egui::Button::selectable(*v == val, l.clone()),
                                            );
                                            if resp.clicked() {
                                                val = v.clone();
                                            }
                                        }
                                    });
                                    // help 原本只有 Text 参数渲染（hint_text）；Select 参数改挂
                                    // ComboBox 的 hover，动态选项的说明优先于静态 help
                                    let hover = if dynamic {
                                        "选项按本机网桥探测自动调整（点「刷新」虚拟机清单后更新）"
                                    } else if !p.help.is_empty() {
                                        p.help.as_str()
                                    } else {
                                        ""
                                    };
                                    if !hover.is_empty() {
                                        combo.response.on_hover_text(hover);
                                    }
                                }
                                ParamType::Checkbox { flag, .. } => {
                                    let mut b = val == "true";
                                    let resp = ui.checkbox(&mut b, flag);
                                    // checkbox 的 help 此前完全不渲染（Text 走占位、Select 走
                                    // ComboBox 悬停，唯独它哪里都没有）——补挂悬停
                                    if !p.help.is_empty() {
                                        resp.on_hover_text(&p.help);
                                    }
                                    val = if b { "true".into() } else { "false".into() };
                                }
                            }
                            params.insert(p.key.clone(), val);
                            ui.end_row();
                        }
                    });
                if params != m.params.get(&step.id).cloned().unwrap_or_default() {
                    if let Some(mm) = app.state.machine_mut(machine_id) {
                        mm.params.insert(step.id.clone(), params.clone());
                    }
                    app.mark_dirty();
                }
            }

            ui.horizontal(|ui| {
                if ui.button("预览命令").clicked() {
                    let cmd = preview_command(app, machine_id, step);
                    app.wizard.preview = Some((step.id.clone(), cmd));
                }
                let run_label = match step.danger {
                    Danger::Destructive => {
                        egui::RichText::new("! 执行此步骤（有风险）").color(egui::Color32::from_rgb(230, 90, 90))
                    }
                    Danger::Warn => {
                        egui::RichText::new("执行此步骤").color(egui::Color32::from_rgb(230, 170, 60))
                    }
                    Danger::Normal => egui::RichText::new("执行此步骤"),
                };
                let danger_tip = match step.danger {
                    Danger::Warn => Some("黄色：会修改机器配置，脚本会自动备份；执行前需确认。"),
                    Danger::Destructive => Some("红色：不可恢复操作；执行前需强确认。"),
                    Danger::Normal => None,
                };
                let run = ui.button(run_label);
                let run = if let Some(tip) = danger_tip {
                    run.on_hover_text(tip)
                } else {
                    run
                };
                if run.clicked() {
                    request_run(app, machine_id, &step.id);
                }
                if let Some(tip) = danger_tip {
                    ui.label(egui::RichText::new("?").weak().small())
                        .on_hover_text(tip);
                }
            });

            if let Some((sid, cmd)) = &app.wizard.preview {
                if sid == &step.id {
                    crate::ui::highlight::code_preview(ui, cmd, 720.0);
                }
            }
        });
        ui.separator();
    }
}

fn preview_command(app: &App, machine_id: &str, step: &StepDef) -> String {
    let Some(m) = app.state.machine(machine_id) else { return String::new() };
    if step.native {
        if step.id == builtin::NATIVE_DETECT {
            return format!(
                "{}; echo ---HEALTH---; {}",
                builtin::DETECT_CMD,
                builtin::health_cmd(&app.state.settings.health_url, &app.state.settings.proxy)
            );
        }
        if step.id == builtin::NATIVE_REGISTRY_FACTS {
            return builtin::REGISTRY_FACTS_CMD.to_string();
        }
        if step.id == builtin::NATIVE_JOIN_WORKER {
            // 预览实际执行的命令：含心跳包装（kubeadm kubelet-check 静默期喂狗），不只裸 join 命令
            return match m
                .cluster_id
                .as_ref()
                .and_then(|c| app.state.join_commands.get(c).cloned())
            {
                Some(jc) => builtin::join_worker_cmd(crate::ui::ops::OPS_NO_PROXY, &jc),
                None => "<所属集群尚无 join 命令>".into(),
            };
        }
        return String::new();
    }
    let mut params = m.params.get(&step.id).cloned().unwrap_or_default();
    if step.id == "kvm-img-url" {
        // 预览按钮永远跟随「创建虚拟机」卡片的 os-variant——预览的就是创建时用的
        let cv = m.params.get("kvm-create").and_then(|p| p.get("osvar")).cloned();
        params = builtin::img_url_params(&params, cv.as_deref());
    }
    match builtin::command_for(step, &params, m.distro.as_ref()) {
        Ok(c) => crate::steps::schema::wrap_final(
            &c,
            step.needs_root && !m.root_login(),
            false,
        ),
        Err(e) => format!("<构造失败: {e}>"),
    }
}

/// 执行入口：危险操作先弹确认
pub(crate) fn request_run(app: &mut App, machine_id: &str, step_id: &str) {
    let Some(step) = app.registry.iter().find(|s| s.id == step_id).cloned() else { return };
    let m = app.state.machine(machine_id).cloned();
    use crate::steps::schema::Danger;
    match step.danger {
        Danger::Normal => app.launch_step(machine_id, step_id),
        Danger::Warn => {
            app.confirm = Some(crate::app::ConfirmDialog {
                title: format!("执行：{}", step.title),
                // 说明走与步骤卡相同的排版（按句读分行/剥 ** 字面星号），
                // 与警示语之间留空行——此前拼一行，长说明在弹窗里更没法读
                body: format!(
                    "{}\n\n可能修改机器配置（脚本会自动备份原配置）。继续？",
                    crate::steps::schema::fmt_description(&step.description)
                ),
                yes_label: "执行".into(),
                action: crate::app::ConfirmAction::RunStep {
                    machine_id: machine_id.to_string(),
                    step_id: step_id.to_string(),
                },
                gate: None,
                gate_input: String::new(),
            });
        }
        Danger::Destructive => {
            let body = if step_id == "reset" {
                "kubeadm reset 会销毁该节点上的整个集群（工作负载/证书/etcd）。确认执行？".to_string()
            } else if step_id == "kvm-uninstall" {
                "卸载 KVM（可选删除全部 VM 磁盘）。确认执行？".to_string()
            } else {
                format!("{} 是不可恢复操作。确认执行？", step.title)
            };
            app.confirm = Some(crate::app::ConfirmDialog {
                title: format!("! {}", step.title),
                body,
                yes_label: "确认执行".into(),
                gate: Some(crate::app::ConfirmGate::MachinePassword(machine_id.to_string())),
                gate_input: String::new(),
                action: crate::app::ConfirmAction::RunStep {
                    machine_id: machine_id.to_string(),
                    step_id: step_id.to_string(),
                },
            });
        }
    }
    let _ = m;
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn daemon_proxy_badge_requires_dropin() {
        // apply 跑过（has_proxy_env）但 daemon drop-in 没写：容器代理卡不得标「无需执行」
        let h = crate::model::HealthReport {
            proxy_ok: true,
            has_proxy_env: true,
            ..Default::default()
        };
        assert!(!daemon_proxy_dropin_ok("proxy-docker", &h));
        assert!(!daemon_proxy_dropin_ok("proxy-containerd", &h));
        assert!(daemon_proxy_dropin_ok("proxy", &h), "基础环境 apply 卡不受 drop-in 门槛约束");
        // drop-in 已写入：容器代理卡可以标「无需执行」
        let h2 = crate::model::HealthReport {
            proxy_ok: true,
            has_proxy_env: true,
            docker_proxy_dropin: true,
            containerd_proxy_dropin: true,
            ..Default::default()
        };
        assert!(daemon_proxy_dropin_ok("proxy-docker", &h2));
        assert!(daemon_proxy_dropin_ok("proxy-containerd", &h2));
    }

    #[test]
    fn probe_satisfied_badges() {
        let mut m = crate::model::Machine::new("t", "127.0.0.1");
        // 未探测：所有步骤都是灰「未执行」
        assert_eq!(probe_satisfied("static-ip", &m), None);
        assert_eq!(probe_satisfied("mirror", &m), None);
        assert_eq!(probe_satisfied("docker", &m), None);
        assert_eq!(probe_satisfied("kvm-install", &m), None);
        // 探测到现状已满足：IP 已知 / 已是国内源 / Docker 已在 / qemu 已装
        m.probe = Some(crate::model::ProbeReport {
            primary_ip: "192.168.40.241".into(),
            mirror_kind: "domestic".into(),
            docker_version: "Docker version 27.5.1".into(),
            kvm_installed: true,
            ..Default::default()
        });
        assert_eq!(probe_satisfied("static-ip", &m), Some("已设置"));
        assert_eq!(probe_satisfied("mirror", &m), Some("已设置"));
        assert_eq!(probe_satisfied("docker", &m), Some("已安装"));
        assert_eq!(probe_satisfied("kvm-install", &m), Some("已安装"));
        // containerd ≥1.7：安装 containerd 卡标「已安装」；<1.7（kubeadm 要 CRI v1）不标
        m.probe = Some(crate::model::ProbeReport {
            containerd_version: "containerd github.com/containerd/containerd v2.2.1 h".into(),
            ..Default::default()
        });
        assert_eq!(probe_satisfied("containerd-install", &m), Some("已安装"));
        m.probe = Some(crate::model::ProbeReport {
            containerd_version: "containerd github.com/containerd/containerd v1.5.12 h".into(),
            ..Default::default()
        });
        assert_eq!(probe_satisfied("containerd-install", &m), None);
        // 官方源 / 未装 Docker：目标未达成，保持灰「未执行」
        m.probe = Some(crate::model::ProbeReport {
            mirror_kind: "official".into(),
            ..Default::default()
        });
        assert_eq!(probe_satisfied("mirror", &m), None);
        assert_eq!(probe_satisfied("docker", &m), None);
        assert_eq!(probe_satisfied("static-ip", &m), None);
        // 已执行过的步骤不受影响（状态由 step_states 表达，badge 不会走到 probe_satisfied）
        assert_eq!(probe_satisfied("reset", &m), None);
    }

    #[test]
    fn group_badge_priority() {
        // 运行中 > 有失败 > 全完成 > 探测满足 > 未开始
        let p = GroupProgress { done: 2, total: 4, failed: 1, running: 1, probe: 0 };
        assert_eq!(group_badge(p).0, "运行中");
        let p = GroupProgress { done: 2, total: 4, failed: 1, running: 0, probe: 0 };
        assert_eq!(group_badge(p).0, "1 失败");
        let p = GroupProgress { done: 4, total: 4, failed: 0, running: 0, probe: 0 };
        assert_eq!(group_badge(p).0, "完成 ✓");
        let p = GroupProgress { done: 1, total: 4, failed: 0, running: 0, probe: 1 };
        assert_eq!(group_badge(p).0, "探测满足");
        let p = GroupProgress { done: 0, total: 4, failed: 0, running: 0, probe: 0 };
        assert_eq!(group_badge(p).0, "未开始");
    }

    #[test]
    fn group_progress_counts_badge_kinds() {
        let mut m = crate::model::Machine::new("t", "127.0.0.1");
        let ids: Vec<String> = ["a", "b", "c", "d", "e"].iter().map(|s| s.to_string()).collect();
        for (id, status) in [
            ("a", StepStatus::Ok),
            ("b", StepStatus::Changed),
            ("c", StepStatus::Failed),
            ("d", StepStatus::Skipped),
            ("e", StepStatus::Canceled),
        ] {
            m.step_states.insert(
                id.into(),
                StepState {
                    status,
                    finished_at: String::new(),
                    exit_code: None,
                    summary: String::new(),
                },
            );
        }
        // Ok + Changed 算完成，Failed 单列；Skipped/Canceled 既不算完成也不算失败
        let p = group_progress(&m, &ids);
        assert_eq!(p.done, 2);
        assert_eq!(p.failed, 1);
        assert_eq!(p.total, 5);
        assert_eq!(p.probe, 0);
    }

    #[test]
    fn group_progress_counts_probe_satisfied() {
        let mut m = crate::model::Machine::new("t", "127.0.0.1");
        m.probe = Some(crate::model::ProbeReport {
            mirror_kind: "domestic".into(),
            ..Default::default()
        });
        let p = group_progress(&m, &["mirror".to_string()]);
        assert_eq!(p.done, 1);
        assert_eq!(p.probe, 1);
    }

    #[test]
    fn worker_group_filter_keeps_expected_steps() {
        use crate::model::{DistroInfo, Family, Role};
        // 用已探测的发行版隔离角色过滤：distro=None 会连带过滤掉所有家族专属步骤，
        // 那是既有语义（见 applies_to），不是本测试要验证的角色收窄。
        let distro = DistroInfo {
            family: Some(Family::Deb),
            id: "ubuntu".into(),
            version: "24.04".into(),
            codename: String::new(),
            arch: "x86_64".into(),
            pretty: String::new(),
        };
        let reg = builtin::builtin_steps();
        let groups = builtin::step_groups();
        let m = Machine {
            distro: Some(distro),
            role: Role::Worker,
            ..Machine::new("t", "127.0.0.1")
        };
        let grouped = grouped_step_ids(&reg, &groups, |s| wizard_step_visible(s, &m));
        let ids: Vec<String> = grouped.into_iter().flat_map(|(_, ids)| ids).collect();
        assert!(!ids.iter().any(|id| id == "init"), "init 仅控制面");
        assert!(!ids.iter().any(|id| id == "join-cp"), "join-cp 仅控制面");
        assert!(!ids.iter().any(|id| id == "kops-etcd-restore"), "etcd 恢复仅控制面");
        // 集群级步骤已迁去「K8s 管理」页，worker 的向导里不再出现
        assert!(!ids.iter().any(|id| id == "join-worker"), "join-worker 在 K8s 管理页");
        assert!(!ids.iter().any(|id| id == "kops-upgrade-node"), "升级节点在 K8s 管理页");
        // 单机安装步骤仍在向导
        assert!(ids.iter().any(|id| id == "k8s"), "装包仍在向导");
        assert!(ids.iter().any(|id| id == "containerd-config"), "containerd 配置仍在向导");
    }
}
