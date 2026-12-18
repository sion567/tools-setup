//! 单机装机向导：步骤卡片（三态）、连跑、参数表单。
//! step_card 是共享渲染器，KVM/备份页复用。

use crate::app::App;
use crate::model::{StepStatus};
use crate::steps::builtin;
use crate::steps::schema::{ParamType, StepDef};
use std::collections::BTreeSet;

#[derive(Default)]
pub struct WizardState {
    pub expanded: BTreeSet<String>,
    pub preview: Option<(String, String)>,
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
        // 预设可随时切换：只追加勾选（不清除已有勾选/手调参数）
        let mut tpl = m.template_id.clone();
        let before = tpl.clone();
        egui::ComboBox::from_id_salt(("preset", machine_id.clone()))
            .selected_text(
                builtin::templates()
                    .iter()
                    .find(|(id, _, _)| *id == tpl)
                    .map(|(_, l, _)| *l)
                    .unwrap_or(tpl.as_str()),
            )
            .show_ui(ui, |ui| {
                for (id, label, _) in builtin::templates() {
                    ui.selectable_value(&mut tpl, id.to_string(), label);
                }
            })
            .response
            .on_hover_text(
                "预设只决定向导里初始勾选哪些步骤；切换时只追加勾选，不清除已有勾选。\n\
                 要把这台机用作 KVM 宿主机：切「KVM 宿主机」预设执行「安装 KVM」，\
                 成功后自动出现在「KVM 管理」页的宿主机下拉里",
            );
        if tpl != before {
            let reg = app.registry.clone();
            if let Some(mm) = app.state.machine_mut(&machine_id) {
                crate::steps::apply_template_additive(mm, &reg, &tpl);
            }
            app.mark_dirty();
            let label = builtin::templates()
                .iter()
                .find(|(id, _, _)| *id == tpl)
                .map(|(_, l, _)| *l)
                .unwrap_or(tpl.as_str());
            app.toast(format!("已追加预设勾选：{label}（已有勾选保留）"));
        }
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
        if ui.button("连跑勾选步骤").clicked() {
            let reg_order: Vec<String> = app.registry.iter().map(|s| s.id.clone()).collect();
            let m2 = app.state.machine(&machine_id).cloned();
            if let Some(m2) = m2 {
                let steps: Vec<String> = reg_order
                    .into_iter()
                    .filter(|sid| m2.enabled_steps.contains(sid))
                    .collect();
                if steps.is_empty() {
                    app.toast("没有勾选任何步骤");
                } else {
                    // start_run_queue 会替换该机器的队列；不动其他机器的队列
                    app.start_run_queue(&machine_id, steps);
                }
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

    // ---- 步骤卡片 ----
    let registry = app.registry.clone();
    egui::ScrollArea::vertical().auto_shrink([false, false]).show(ui, |ui| {
        for step in &registry {
            // 向导显示流水线步骤：含 KVM 基础三步（硬件检查/os-variant/安装 KVM）；
            // 其余 KVM 操作在 KVM 管理页、备份在备份页
            if step.id.starts_with("bk-") {
                continue;
            }
            if step.id.starts_with("kvm-") && !builtin::is_kvm_basic_step(&step.id) {
                continue;
            }
            if !step.applies_to(m.distro.as_ref(), m.role) {
                continue;
            }
            step_card(app, ui, &machine_id, step);
            ui.add_space(4.0);
        }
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
        // qemu 已装（libvirtd 是否在跑由 KVM 页下拉判定）
        "kvm-install" if p.kvm_installed => Some("已安装"),
        _ => None,
    }
}

fn status_badge(
    ui: &mut egui::Ui,
    state: Option<&crate::model::StepState>,
    running_now: bool,
    m: &crate::model::Machine,
    step_id: &str,
) {
    let (text, color) = match state.map(|s| s.status) {
        _ if running_now => ("运行中", egui::Color32::from_rgb(90, 170, 250)),
        Some(StepStatus::Ok) => ("成功", egui::Color32::from_rgb(70, 180, 100)),
        Some(StepStatus::Changed) => ("已变更", egui::Color32::from_rgb(60, 180, 190)),
        Some(StepStatus::Failed) => ("失败", egui::Color32::from_rgb(220, 80, 80)),
        Some(StepStatus::Skipped) => ("已跳过", egui::Color32::GRAY),
        Some(StepStatus::Canceled) => ("已取消", egui::Color32::from_rgb(220, 160, 70)),
        Some(StepStatus::Running) => ("运行中", egui::Color32::from_rgb(90, 170, 250)),
        None | Some(StepStatus::Pending) => {
            // 从未有效执行过：探测显示目标已满足 → 蓝「已设置/已安装」；否则灰「未执行」
            if let Some(text) = probe_satisfied(step_id, m) {
                ui.label(egui::RichText::new(text).color(egui::Color32::from_rgb(90, 170, 250)))
                    .on_hover_text(
                        "探测到目标已满足（IP 已填入参数 / 已是国内源 / 软件已在），\
                        蓝色 = 无需执行，不是「未执行」；仍可手动执行，脚本会按现状自行处理",
                    );
                return;
            }
            ("未执行", egui::Color32::GRAY)
        }
    };
    ui.label(egui::RichText::new(text).color(color));
}

/// 渲染一个步骤卡片（向导 / KVM / 备份页共用）
pub(crate) fn step_card(app: &mut App, ui: &mut egui::Ui, machine_id: &str, step: &StepDef) {
    let Some(m) = app.state.machine(machine_id).cloned() else { return };
    let enabled = m.enabled_steps.contains(&step.id);
    let state = m.step_states.get(&step.id);
    let running_now = state.map(|s| s.status == StepStatus::Running).unwrap_or(false);

    let mut changed = false;
    let mut enabled2 = enabled;

    egui::Grid::new(("card", machine_id, step.id.clone()))
        .num_columns(3)
        .spacing([6.0, 2.0])
        .show(ui, |ui| {
            if ui.checkbox(&mut enabled2, "").changed() {
                changed = true;
            }
            status_badge(ui, state, running_now, &m, &step.id);
            // 标题行（点击标题展开/收起）
            ui.horizontal(|ui| {
                let expanded = app.wizard.expanded.contains(&step.id);
                let title = egui::RichText::new(step.title.as_str()).strong();
                if ui.selectable_label(expanded, title).clicked() {
                    if expanded {
                        app.wizard.expanded.remove(&step.id);
                    } else {
                        app.wizard.expanded.insert(step.id.clone());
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
                        } else if h.proxy_ok && h.has_proxy_env {
                            ui.label(
                                egui::RichText::new(" 代理已配置·无需执行 ")
                                    .size(14.0)
                                    .color(egui::Color32::WHITE)
                                    .background_color(egui::Color32::from_rgb(60, 180, 190)),
                            )
                            .on_hover_text(
                                "机器上已有代理配置（环境变量/apt），且经代理验证出网可用；\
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
        if let Some(mm) = app.state.machine_mut(machine_id) {
            if enabled2 {
                mm.enabled_steps.insert(step.id.clone());
            } else {
                mm.enabled_steps.remove(&step.id);
            }
        }
        if enabled2 {
            if let Some(mm) = app.state.machine_mut(machine_id) {
                crate::steps::ensure_params(mm, &step.id, &reg);
            }
        }
        app.mark_dirty();
    }

    // ---- 展开区 ----
    if app.wizard.expanded.contains(&step.id) {
        #[allow(deprecated)] // ui.indent 需要 Id
        let indent_id = egui::Id::new(("indent", machine_id.to_string(), step.id.clone()));
        ui.indent(indent_id, |ui| {
            if !step.description.is_empty() {
                ui.label(egui::RichText::new(step.description.as_str()).weak());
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
                            ui.label(&p.label);
                            let mut val = params.get(&p.key).cloned().unwrap_or_default();
                            // 未设置过（空）的参数 → 带入动态默认
                            // （如 VM 登录用户 = 宿主机登录账号、桥接网卡 = 探测到的默认路由网卡）；
                            // 带入即写回参数表，用户随后可自由修改，不会被反复覆盖
                            if val.is_empty() {
                                val = crate::ui::kvm::param_dynamic_default(
                                    app, machine_id, &step.id, &p.key,
                                )
                                .filter(|d| !d.is_empty())
                                .unwrap_or_else(|| p.default_value());
                            }
                            match &p.ptype {
                                ParamType::Text { prefix, .. } => {
                                    // 动态下拉候选（值, 标签）：
                                    // * kvm-create 的 os-variant ← 该宿主机「列出可用 os-variant」的解析
                                    // * kvm-bridge 的 宿主机网卡 ← 探测到的网卡列表（标签带 IP）
                                    let dynamic = crate::ui::kvm::param_dynamic_options(
                                        app, machine_id, &step.id, &p.key,
                                    );
                                    if let Some(mut opts) = dynamic {
                                        // 已有手输值不在候选里时保留为第一项，避免丢配置
                                        if !val.trim().is_empty() && !opts.iter().any(|(v, _)| *v == val) {
                                            opts.insert(0, (val.clone(), format!("{val}（当前值）")));
                                        }
                                        let shown = opts
                                            .iter()
                                            .find(|(v, _)| *v == val)
                                            .map(|(_, l)| l.clone())
                                            .unwrap_or_else(|| {
                                                if val.is_empty() { "选择…".into() } else { val.clone() }
                                            });
                                        egui::ComboBox::from_id_salt((
                                            "param_dyn", machine_id.to_string(),
                                            step.id.clone(), p.key.clone(),
                                        ))
                                        .selected_text(shown)
                                        .show_ui(ui, |ui| {
                                            for (v, l) in &opts {
                                                ui.selectable_value(&mut val, v.clone(), l);
                                            }
                                        })
                                        .response
                                        .on_hover_text(format!(
                                            "候选 {} 项，来自本机的探测/检测结果（未检测到候选时此参数是手输文本框）",
                                            opts.len()
                                        ));
                                    } else {
                                        let mut fe = egui::TextEdit::singleline(&mut val)
                                            .desired_width(240.0);
                                        if !p.help.is_empty() {
                                            fe = fe.hint_text(&p.help);
                                        }
                                        ui.add(fe);
                                    }
                                    if let Some(px) = prefix {
                                        ui.label(egui::RichText::new(format!("(前缀 {px})")).weak().small());
                                    }
                                }
                                ParamType::Select { options } => {
                                    // 动态选项（值, 标签, 是否可选）：
                                    // * kvm-create 的 网络 ← 本机网桥探测（br0 不存在时桥接项置灰）
                                    // 未探测过的宿主机回退静态选项（全部可选）
                                    let dyn_opts = crate::ui::kvm::param_dynamic_select_options(
                                        app, machine_id, &step.id, &p.key,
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
                                    ui.checkbox(&mut b, flag);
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
                    crate::steps::schema::Danger::Destructive => {
                        egui::RichText::new("! 执行此步骤（有风险）").color(egui::Color32::from_rgb(230, 90, 90))
                    }
                    crate::steps::schema::Danger::Warn => {
                        egui::RichText::new("执行此步骤").color(egui::Color32::from_rgb(230, 170, 60))
                    }
                    _ => egui::RichText::new("执行此步骤"),
                };
                if ui.button(run_label).clicked() {
                    request_run(app, machine_id, &step.id);
                }
            });

            if let Some((sid, cmd)) = &app.wizard.preview {
                if sid == &step.id {
                    let mut shown = cmd.clone();
                    ui.add(
                        egui::TextEdit::multiline(&mut shown)
                            .code_editor()
                            .desired_rows(2)
                            .desired_width(720.0),
                    );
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
        if step.id == builtin::NATIVE_JOIN_WORKER {
            return m
                .group_id
                .as_ref()
                .and_then(|g| app.state.join_commands.get(g).cloned())
                .unwrap_or_else(|| "<所属组尚无 join 命令>".into());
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
                body: format!("{}可能修改机器配置（脚本会自动备份原配置）。继续？", step.description),
                yes_label: "执行".into(),
                action: crate::app::ConfirmAction::RunStep {
                    machine_id: machine_id.to_string(),
                    step_id: step_id.to_string(),
                },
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
}
