//! 分组批量页：并行执行每台机器各自勾选的步骤 + join 编排。

use crate::app::App;
use std::collections::BTreeSet;

#[derive(Default)]
pub struct BatchState {
    pub group_sel: i32, // -1 = 未选择
    pub include: BTreeSet<String>,
    pub join_preview: String,
}

/// 组数可能在本帧内因"删除空组"变为 0（或索引越界）；
/// `i32::clamp(0, -1)` 会 panic（闪退），这里统一返回安全索引
fn safe_group_idx(group_sel: i32, len: usize) -> usize {
    if len == 0 {
        0
    } else {
        group_sel.clamp(0, len as i32 - 1) as usize
    }
}

pub(crate) fn render(app: &mut App, ui: &mut egui::Ui) {
    if app.state.groups.is_empty() {
        ui.vertical_centered(|ui| {
            ui.add_space(40.0);
            ui.label("还没有分组。在「添加/编辑机器」里点 +新组 即可创建。");
            ui.label(egui::RichText::new("典型用法：1 控制面 + N worker 一组；批量页并行跑「换源→Docker→K8s→containerd」，然后一键 join").weak());
        });
        return;
    }

    // 组选择
    ui.horizontal(|ui| {
        ui.label("分组：");
        let idx = safe_group_idx(app.batch.group_sel, app.state.groups.len());
        let sel_name = app
            .state
            .groups
            .get(idx)
            .map(|g| g.name.clone())
            .unwrap_or_default();
        egui::ComboBox::from_id_salt("batch_group")
            .selected_text(sel_name)
            .show_ui(ui, |ui| {
                for (i, g) in app.state.groups.iter().enumerate() {
                    ui.selectable_value(&mut app.batch.group_sel, i as i32, g.name.as_str());
                }
            });
        // 重命名
        if let Some(g) = app.state.groups.get_mut(idx) {
            let mut name = g.name.clone();
            if ui
                .add(egui::TextEdit::singleline(&mut name).desired_width(140.0))
                .changed()
            {
                g.name = name;
                app.mark_dirty();
            }
        }
        if ui.small_button("删除空组").clicked() {
            let gid = app.state.groups.get(idx).map(|g| g.id.clone());
            let can_delete = gid
                .as_ref()
                .map(|g| !app.state.machines.iter().any(|m| m.group_id.as_ref() == Some(g)))
                .unwrap_or(false);
            if can_delete {
                app.state.groups.remove(idx);
                app.batch.group_sel = 0;
                app.mark_dirty();
            } else {
                app.toast("组内有机器，先移出成员再删除");
            }
        }
    });
    ui.separator();

    let group = app
        .state
        .groups
        .get(safe_group_idx(app.batch.group_sel, app.state.groups.len()))
        .cloned();
    let Some(group) = group else { return };

    // 成员表
    ui.heading(format!("成员（{}）", group.name));
    let members: Vec<crate::model::Machine> = app
        .state
        .machines
        .iter()
        .filter(|m| m.group_id == Some(group.id.clone()))
        .cloned()
        .collect();
    if members.is_empty() {
        ui.label("组内没有机器（编辑机器时选所属组）");
        return;
    }

    egui::ScrollArea::vertical()
        .auto_shrink([false, false])
        .max_height(220.0)
        .show(ui, |ui| {
            egui::Grid::new("batch_members")
                .num_columns(6)
                .spacing([10.0, 3.0])
                .show(ui, |ui| {
                    ui.label(egui::RichText::new("加入").weak());
                    ui.label(egui::RichText::new("机器").weak());
                    ui.label(egui::RichText::new("角色").weak());
                    ui.label(egui::RichText::new("勾选步骤数").weak());
                    ui.label(egui::RichText::new("运行中").weak());
                    ui.label(egui::RichText::new("操作").weak());
                    ui.end_row();

                    let mut role_change: Option<(String, crate::model::Role)> = None;
                    for m in &members {
                        let mut inc = app.batch.include.contains(&m.id);
                        if ui.checkbox(&mut inc, "").changed() {
                            if inc {
                                app.batch.include.insert(m.id.clone());
                            } else {
                                app.batch.include.remove(&m.id);
                            }
                        }
                        ui.label(&m.name);
                        ui.label(format!("{}@{}", m.username, m.host));
                        let mut role = m.role;
                        egui::ComboBox::from_id_salt(("role", m.id.clone()))
                            .selected_text(role.label())
                            .show_ui(ui, |ui| {
                                ui.selectable_value(
                                    &mut role,
                                    crate::model::Role::ControlPlane,
                                    "控制面",
                                );
                                ui.selectable_value(&mut role, crate::model::Role::Worker, "Worker");
                                ui.selectable_value(
                                    &mut role,
                                    crate::model::Role::Standalone,
                                    "独立",
                                );
                            });
                        if role != m.role {
                            role_change = Some((m.id.clone(), role));
                        }
                        ui.label(format!("{}", m.enabled_steps.len()));
                        let running = app.running.get(&m.id).copied().unwrap_or(0);
                        ui.label(if running > 0 {
                            format!("运行中×{running}")
                        } else {
                            "—".into()
                        });
                        ui.horizontal(|ui| {
                            if ui.small_button("向导").clicked() {
                                app.selected = Some(m.id.clone());
                                app.tab = crate::app::Tab::Wizard;
                            }
                        });
                        ui.end_row();
                    }
                    if let Some((mid, role)) = role_change {
                        if let Some(m) = app.state.machine_mut(&mid) {
                            m.role = role;
                        }
                        app.mark_dirty();
                    }
                });
        });

    let included: Vec<_> = members
        .iter()
        .filter(|m| app.batch.include.contains(&m.id))
        .cloned()
        .collect();
    ui.horizontal(|ui| {
        if ui.button("全选").clicked() {
            for m in &members {
                app.batch.include.insert(m.id.clone());
            }
        }
        if ui.button("清空选择").clicked() {
            app.batch.include.clear();
        }
        ui.separator();
        ui.checkbox(&mut app.continue_on_fail, "失败继续");
        if ui
            .button(format!("并行执行勾选机器的步骤 ({})", included.len()))
            .on_hover_text("每台机器按各自向导里勾选的步骤顺序执行；参数也用各自的")
            .clicked()
        {
            if included.is_empty() {
                app.toast("先勾选要执行的机器");
            } else {
                let reg = app.registry.clone();
                app.begin_batch("batch");
                let mut launched = 0;
                for m in &included {
                    let order: Vec<String> = reg
                        .iter()
                        .filter(|s| {
                            // KVM 基础三步属于向导流水线，随批量执行；其余 kvm-* 与备份在各自页
                            (!s.id.starts_with("kvm-")
                                || crate::steps::builtin::is_kvm_basic_step(&s.id))
                                && !s.id.starts_with("bk-")
                                && s.applies_to(m.distro.as_ref(), m.role)
                        })
                        .map(|s| s.id.clone())
                        .filter(|sid| m.enabled_steps.contains(sid))
                        .collect();
                    if !order.is_empty() {
                        app.start_run_queue(&m.id, order);
                        launched += 1;
                    }
                }
                app.end_batch();
                if launched > 0 {
                    app.toast(format!("已为 {launched} 台机器启动批量执行"));
                } else {
                    app.toast("勾选的机器没有可执行的步骤");
                }
            }
        }
    });

    result_matrix(app, ui, &included);

    ui.separator();

    // ---- join 编排 ----
    ui.heading("Join 编排");
    let has_cp = included
        .iter()
        .any(|m| m.role == crate::model::Role::ControlPlane);
    let workers: Vec<_> = included
        .iter()
        .filter(|m| m.role == crate::model::Role::Worker)
        .collect();
    let stored = app.state.join_commands.get(&group.id).cloned();

    ui.horizontal(|ui| {
        if ui
            .button("① 从控制面获取 join 命令")
            .on_hover_text("在勾选的控制面机器上执行 kubeadm token create --print-join-command")
            .clicked()
        {
            let cp = included
                .iter()
                .find(|m| m.role == crate::model::Role::ControlPlane);
            match cp {
                Some(m) => app.launch_step(&m.id, "join-cp"),
                None => app.toast("勾选的机器里没有控制面（把某台的角色设为控制面）"),
            }
        }
        if ui
            .button(format!("② 一键 join 所有 worker ({})", workers.len()))
            .clicked()
        {
            if stored.is_none() {
                app.toast("还没有 join 命令，先执行 ①");
            } else if workers.is_empty() {
                app.toast("勾选的机器里没有 worker");
            } else {
                for w in &workers {
                    app.launch_step(&w.id, crate::steps::builtin::NATIVE_JOIN_WORKER);
                }
                app.toast(format!("已对 {} 台 worker 下发 join", workers.len()));
            }
        }
    });
    match &stored {
        Some(cmd) => {
            let mut shown = cmd.clone();
            ui.add(
                egui::TextEdit::multiline(&mut shown)
                    .code_editor()
                    .desired_rows(2),
            );
            if app.batch.join_preview != *cmd {
                app.batch.join_preview = cmd.clone();
            }
            if ui.small_button("复制 join 命令").clicked() {
                ui.ctx().copy_text(cmd.clone());
            }
        }
        None => {
            ui.label(egui::RichText::new("（该组还没有存储的 join 命令）").weak());
        }
    }
    let _ = has_cp;
}

// ---------- 执行结果矩阵（机器 × 步骤，数据来自每台机器的 step_states） ----------

fn result_matrix(app: &mut App, ui: &mut egui::Ui, included: &[crate::model::Machine]) {
    if included.is_empty() {
        return;
    }
    let reg = app.registry.clone();
    // 列 = 勾选机器启用步骤的并集（按 registry order）
    let mut cols: Vec<String> = Vec::new();
    for m in included {
        for s in &reg {
            if s.id.starts_with("kvm-") && !crate::steps::builtin::is_kvm_basic_step(&s.id) {
                continue;
            }
            if s.id.starts_with("bk-") {
                continue;
            }
            if m.enabled_steps.contains(&s.id) && !cols.contains(&s.id) {
                cols.push(s.id.clone());
            }
        }
    }
    if cols.is_empty() {
        return;
    }

    ui.separator();
    ui.heading("执行结果矩阵");
    ui.horizontal(|ui| {
        for (label, color) in [
            ("√ 成功", egui::Color32::from_rgb(70, 180, 100)),
            ("≈ 已变更", egui::Color32::from_rgb(60, 180, 190)),
            ("– 跳过", egui::Color32::GRAY),
            ("× 失败", egui::Color32::from_rgb(220, 80, 80)),
            ("… 运行中", egui::Color32::from_rgb(90, 170, 250)),
            ("取消", egui::Color32::from_rgb(220, 160, 70)),
        ] {
            ui.label(egui::RichText::new(label).color(color).small());
            ui.add_space(4.0);
        }
    });

    egui::ScrollArea::horizontal().max_height(240.0).show(ui, |ui| {
        egui::Grid::new(("result_matrix", app.batch.group_sel))
            .num_columns(cols.len() + 1)
            .spacing([8.0, 3.0])
            .show(ui, |ui| {
                ui.label(egui::RichText::new("机器 \\ 步骤").weak());
                for cid in &cols {
                    let title = reg
                        .iter()
                        .find(|s| s.id == *cid)
                        .map(|s| s.title.as_str())
                        .unwrap_or(cid);
                    ui.label(
                        egui::RichText::new(format!("{title}"))
                            .weak()
                            .small(),
                    )
                    .on_hover_text(cid.as_str());
                }
                ui.end_row();
                for m in included {
                    ui.label(&m.name);
                    for cid in &cols {
                        let st = m.step_states.get(cid).map(|s| s.status);
                        let (txt, color) = match st {
                            Some(crate::model::StepStatus::Ok) => ("√", egui::Color32::from_rgb(70, 180, 100)),
                            Some(crate::model::StepStatus::Changed) => ("≈", egui::Color32::from_rgb(60, 180, 190)),
                            Some(crate::model::StepStatus::Skipped) => ("–", egui::Color32::GRAY),
                            Some(crate::model::StepStatus::Failed) => ("×", egui::Color32::from_rgb(230, 90, 90)),
                            Some(crate::model::StepStatus::Running) => ("…", egui::Color32::from_rgb(90, 170, 250)),
                            Some(crate::model::StepStatus::Canceled) => ("已取消", egui::Color32::from_rgb(220, 160, 70)),
                            _ => ("·", egui::Color32::from_rgb(110, 110, 118)),
                        };
                        // 失败格子可点击跳到该机器的日志
                        let resp = ui.label(
                            egui::RichText::new(format!(" {txt} "))
                                .color(color)
                                .background_color(egui::Color32::from_rgba_unmultiplied(255, 255, 255, 12)),
                        );
                        if st == Some(crate::model::StepStatus::Failed) && resp.clicked() {
                            app.selected = Some(m.id.clone());
                            app.log_view_machine = Some(m.id.clone());
                            app.toast(format!("已切换到 {} 的日志", m.name));
                        }
                    }
                    ui.end_row();
                }
            });
    });
}
