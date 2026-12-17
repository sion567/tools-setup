//! UI 模块：顶栏、中央页面分发、对话框、Toast。

pub mod backup;
pub mod batch;
pub mod history;
pub mod ops;
pub mod kvm;
pub mod logs;
pub mod machines;
pub mod scriptcenter;
pub mod settings;
pub mod wizard;


use crate::app::{App, ConfirmAction, MachineEdit, Tab};

pub(crate) fn draw_top_bar(app: &mut App, root: &mut egui::Ui) {
    egui::Panel::top("top_bar").show(root, |ui| {
        ui.add_space(4.0);
        ui.horizontal(|ui| {
            ui.heading("Linux 装机助手");
            ui.separator();
            let tabs = [
                (Tab::Wizard, "装机向导"),
                (Tab::Batch, "分组批量"),
                (Tab::Kvm, "KVM 管理"),
                (Tab::Ops, "运维台"),
                (Tab::Backup, "镜像备份"),
                (Tab::History, "任务历史"),
                (Tab::ScriptCenter, "脚本中心"),
                (Tab::SettingsPage, "设置"),
            ];
            for (tab, label) in tabs {
                if ui
                    .selectable_label(app.tab == tab, egui::RichText::new(label).size(16.0))
                    .clicked()
                {
                    app.tab = tab;
                    if tab == Tab::SettingsPage {
                        app.settings_draft = app.state.settings.clone();
                        app.settings_dirty = false;
                    }
                }
            }
            ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                ui.label(format!("机器 {} 台", app.state.machines.len()));
            });
        });
        ui.add_space(4.0);
    });
}

pub(crate) fn draw_central(app: &mut App, root: &mut egui::Ui) {
    egui::CentralPanel::default().show(root, |ui| match app.tab {
        Tab::Wizard => wizard::render(app, ui),
        Tab::Batch => batch::render(app, ui),
        Tab::Kvm => kvm::render(app, ui),
        Tab::Ops => ops::render(app, ui),
        Tab::Backup => backup::render(app, ui),
        Tab::History => history::render(app, ui),
        Tab::ScriptCenter => scriptcenter::render(app, ui),
        Tab::SettingsPage => settings::render(app, ui),
    });
}

// ---------- 对话框 ----------

pub(crate) fn draw_dialogs(app: &mut App, ctx: &egui::Context) {
    machine_edit_dialog(app, ctx);
    confirm_dialog(app, ctx);
    netplan_dialog(app, ctx);
    first_config_dialog(app, ctx);
    kvm::console_window(app, ctx);
    kvm::clone_dialog(app, ctx);
    history::log_window(app, ctx);
}

fn machine_edit_dialog(app: &mut App, ctx: &egui::Context) {
    // take → 本地编辑 → 保存或还原（避免借用冲突）
    let Some(mut e) = app.machine_edit.take() else { return };
    let mut open_flag = true;
    let mut save = false;
    let mut cancel = false;
    let title = if e.id.is_none() { "添加机器" } else { "编辑机器" };
    egui::Window::new(title)
        .open(&mut open_flag)
        .resizable(false)
        .collapsible(false)
        .show(ctx, |ui| {
            egui::Grid::new("machine_edit_grid")
                .num_columns(2)
                .spacing([10.0, 6.0])
                .show(ui, |ui| {
                    ui.label("名称");
                    ui.text_edit_singleline(&mut e.name);
                    ui.end_row();

                    ui.label("主机");
                    ui.horizontal(|ui| {
                        ui.add(
                            egui::TextEdit::singleline(&mut e.host)
                                .desired_width(220.0)
                                .hint_text("IP 或域名"),
                        );
                        ui.add(
                            egui::TextEdit::singleline(&mut e.port)
                                .desired_width(50.0)
                                .hint_text("22"),
                        );
                    });
                    ui.end_row();

                    ui.label("登录用户");
                    ui.horizontal(|ui| {
                        ui.add(
                            egui::TextEdit::singleline(&mut e.username).desired_width(120.0),
                        );
                        ui.checkbox(&mut e.is_root, "root 直登（免 sudo）");
                    });
                    ui.end_row();

                    ui.label("认证方式");
                    ui.vertical(|ui| {
                        ui.horizontal(|ui| {
                            ui.radio_value(&mut e.auth_kind, 0, "密码");
                            ui.radio_value(&mut e.auth_kind, 1, "私钥");
                        });
                        if e.auth_kind == 0 {
                            ui.add(
                                egui::TextEdit::singleline(&mut e.password)
                                    .password(true)
                                    .desired_width(220.0),
                            );
                            ui.checkbox(&mut e.remember_password, "记住密码（明文存本地 state.json）");
                        } else {
                            ui.horizontal(|ui| {
                                ui.add(
                                    egui::TextEdit::singleline(&mut e.key_path)
                                        .desired_width(220.0)
                                        .hint_text("私钥文件路径"),
                                );
                                if ui.button("浏览…").clicked() {
                                    if let Some(p) =
                                        rfd::FileDialog::new().pick_file()
                                    {
                                        e.key_path = p.display().to_string();
                                    }
                                }
                            });
                            ui.add(
                                egui::TextEdit::singleline(&mut e.key_passphrase)
                                    .password(true)
                                    .hint_text("私钥口令（可选）"),
                            );
                        }
                    });
                    ui.end_row();

                    ui.label("用途模板");
                    ui.horizontal(|ui| {
                        for (id, label, _) in crate::steps::builtin::templates() {
                            ui.radio_value(&mut e.template_id, id.to_string(), label);
                        }
                    });
                    ui.end_row();

                    ui.label("K8s 角色");
                    ui.horizontal(|ui| {
                        ui.radio_value(&mut e.role, crate::model::Role::ControlPlane, "控制面");
                        ui.radio_value(&mut e.role, crate::model::Role::Worker, "Worker");
                        ui.radio_value(&mut e.role, crate::model::Role::Standalone, "独立");
                    });
                    ui.end_row();

                    ui.label("所属组");
                    ui.horizontal(|ui| {
                        ui.radio_value(&mut e.group_idx, -1, "无组");
                        let groups = app.state.groups.clone();
                        for (i, g) in groups.iter().enumerate() {
                            ui.radio_value(&mut e.group_idx, i as i32, g.name.as_str());
                        }
                        if ui.small_button("+ 新组").clicked() {
                            let n = app.state.groups.len() + 1;
                            app.state.groups.push(crate::model::Group {
                                id: uuid::Uuid::new_v4().to_string(),
                                name: format!("组{n}"),
                            });
                            app.mark_dirty();
                        }
                    });
                    ui.end_row();

                    ui.label("跳板机");
                    ui.vertical(|ui| {
                        ui.horizontal(|ui| {
                            ui.radio_value(&mut e.jump_via, String::new(), "直连");
                            let machines = app.state.machines.clone();
                            let others: Vec<_> = machines
                                .iter()
                                .filter(|m| Some(&m.id) != e.id.as_ref())
                                .map(|m| (m.id.clone(), m.name.clone(), m.host.clone()))
                                .collect();
                            let sel_label = others
                                .iter()
                                .find(|(id, _, _)| *id == e.jump_via)
                                .map(|(_, n, _)| n.clone())
                                .unwrap_or_else(|| "选择…".into());
                            egui::ComboBox::from_id_salt("jump_via_combo")
                                .selected_text(sel_label)
                                .show_ui(ui, |ui| {
                                    for (id, name, host) in &others {
                                        ui.selectable_value(
                                            &mut e.jump_via,
                                            id.clone(),
                                            format!("{name} ({host})"),
                                        );
                                    }
                                });
                        });
                        ui.label(
                            egui::RichText::new(
                                "NAT 段 VM 等不可直达的机器经此机器跳转（等价 ssh -J）；仅支持一级跳板",
                            )
                            .weak()
                            .small(),
                        );
                    });
                    ui.end_row();

                    ui.label("备注");
                    ui.add(egui::TextEdit::multiline(&mut e.notes).desired_width(300.0));
                    ui.end_row();
                });
            ui.separator();
            ui.horizontal(|ui| {
                if ui.button("保存").clicked() {
                    save = true;
                }
                if ui.button("取消").clicked() {
                    cancel = true;
                }
            });
        });
    if cancel {
        open_flag = false;
    }
    if !open_flag {
        return; // 直接丢弃
    }
    if save {
        apply_machine_edit(app, &e);
    } else {
        app.machine_edit = Some(e);
    }
}

fn apply_machine_edit(app: &mut App, e: &MachineEdit) {
    let port: u16 = e.port.parse().unwrap_or(22);
    let auth = if e.auth_kind == 0 {
        crate::model::AuthMethod::Password { password: e.password.clone() }
    } else {
        crate::model::AuthMethod::KeyFile {
            path: e.key_path.clone(),
            passphrase: if e.key_passphrase.is_empty() { None } else { Some(e.key_passphrase.clone()) },
        }
    };
    let group_id = if e.group_idx >= 0 && (e.group_idx as usize) < app.state.groups.len() {
        Some(app.state.groups[e.group_idx as usize].id.clone())
    } else {
        None
    };

    match &e.id {
        Some(id) => {
            let template_changed = app
                .state
                .machine(id)
                .map(|m| m.template_id != e.template_id)
                .unwrap_or(false);
            if let Some(m) = app.state.machine_mut(id) {
                m.name = e.name.clone();
                m.host = e.host.clone();
                m.port = port;
                m.username = e.username.clone();
                m.auth = auth;
                m.is_root = e.is_root;
                m.role = e.role;
                m.group_id = group_id;
                m.jump_via = if e.jump_via.is_empty() { None } else { Some(e.jump_via.clone()) };
                m.remember_password = e.remember_password;
                m.notes = e.notes.clone();
            }
            if template_changed {
                let reg = app.registry.clone();
                if let Some(m) = app.state.machine_mut(id) {
                    crate::steps::apply_template(m, &reg, &e.template_id);
                }
            }
            let mid = id.clone();
            let pool = app.pool.clone();
            app.jobs.spawn_future(async move { pool.drop_machine(&mid).await });
        }
        None => {
            let mut m = crate::model::Machine::new(&e.name, &e.host);
            m.port = port;
            m.username = e.username.clone();
            m.auth = auth;
            m.is_root = e.is_root;
            m.role = e.role;
            m.group_id = group_id;
            m.jump_via = if e.jump_via.is_empty() { None } else { Some(e.jump_via.clone()) };
            m.remember_password = e.remember_password;
            m.notes = e.notes.clone();
            let reg = app.registry.clone();
            crate::steps::apply_template(&mut m, &reg, &e.template_id);
            app.selected = Some(m.id.clone());
            app.state.machines.push(m);
        }
    }
    app.mark_dirty();
}

fn confirm_dialog(app: &mut App, ctx: &egui::Context) {
    let Some(dlg) = app.confirm.take() else { return };
    let mut open = true;
    let mut yes = false;
    let mut cancel = false;
    egui::Window::new(dlg.title.clone())
        .open(&mut open)
        .resizable(false)
        .collapsible(false)
        .show(ctx, |ui| {
            ui.label(dlg.body.clone());
            ui.separator();
            ui.horizontal(|ui| {
                if ui.button(egui::RichText::new(dlg.yes_label.as_str()).strong()).clicked() {
                    yes = true;
                }
                if ui.button("取消").clicked() {
                    cancel = true;
                }
            });
        });
    if cancel {
        open = false;
    }
    if yes {
        let action = dlg.action;
        run_confirm(app, action);
    } else if !open {
        // 关闭/取消：丢弃
    } else {
        app.confirm = Some(dlg);
    }
}

fn run_confirm(app: &mut App, action: ConfirmAction) {
    match action {
        ConfirmAction::DeleteMachine(id) => {
            app.state.machines.retain(|m| m.id != id);
            app.run_queue.remove(&id);
            app.logs.remove(&id);
            app.running.remove(&id);
            if app.selected.as_deref() == Some(id.as_str()) {
                app.selected = app.state.machines.first().map(|m| m.id.clone());
            }
            let pool = app.pool.clone();
            app.jobs.spawn_future(async move { pool.drop_machine(&id).await });
            app.mark_dirty();
            app.toast("机器已删除");
        }
        ConfirmAction::CleanThenRun => {
            if let Some((mid, orig)) = app.pending_step.take() {
                app.run_netplan_clean(&mid, Some(&orig));
            }
        }
        ConfirmAction::CleanLockOnly(mid) => {
            app.run_netplan_clean(&mid, None);
        }
        ConfirmAction::RunStep { machine_id, step_id } => {
            app.launch_step(&machine_id, &step_id);
        }
        ConfirmAction::SnapshotThenDestroy { machine_id, vm, tag } => {
            // 快照 →（成功后）销毁；失败即停：快照失败绝不动原 VM
            if let Some(m) = app.state.machine_mut(&machine_id) {
                let e = m.params.entry("kvm-snapshot".into()).or_default();
                e.insert("name".into(), vm.clone());
                e.insert("tag".into(), tag.clone());
                let e = m.params.entry("kvm-destroy".into()).or_default();
                e.insert("name".into(), vm.clone());
            }
            app.mark_dirty();
            let steps = vec!["kvm-snapshot".to_string(), "kvm-destroy".to_string()];
            app.begin_batch("kvm-destroy");
            app.start_run_queue_flagged(&machine_id, steps, true);
            app.end_batch();
            app.toast(format!("已先打快照 {tag}，成功后自动销毁 {vm}"));
        }
        ConfirmAction::RunRawCmd { machine_id, title, command } => {
            crate::ui::ops::run_ops_cmd(app, &machine_id, &title, &command, "ops-act", 300);
        }
    }
}

fn netplan_dialog(app: &mut App, ctx: &egui::Context) {
    let Some(d) = app.netplan.clone() else { return };
    let elapsed = d.started.elapsed().as_secs();
    let remain = d.seconds.saturating_sub(elapsed);
    let mut open = true;
    let mut accept = false;
    let mut rollback = false;
    egui::Window::new("! netplan try 确认")
        .open(&mut open)
        .resizable(false)
        .collapsible(false)
        .show(ctx, |ui| {
            ui.label(
                egui::RichText::new(format!(
                    "机器 {} 的网络配置已应用。\n点「接受」保留新配置；不操作 {} 秒后自动回滚。",
                    app
                        .state
                        .machine(&d.machine_id)
                        .map(|m| m.name.clone())
                        .unwrap_or_default(),
                    remain
                ))
                .size(15.0),
            );
            ui.add(
                egui::ProgressBar::new((remain as f32 / d.seconds as f32).clamp(0.0, 1.0))
                    .show_percentage(),
            );
            ui.separator();
            ui.horizontal(|ui| {
                if ui.button(egui::RichText::new("✓ 接受新配置（发送回车）").strong()).clicked() {
                    accept = true;
                }
                if ui.button(egui::RichText::new("↩ 立即回滚（发送 Ctrl+C）")).clicked() {
                    rollback = true;
                }
            });
        });
    if !open {
        app.netplan = None;
        return;
    }
    if accept {
        let _ = app.jobs.send_stdin(d.job_id, "\n");
        app.netplan = None;
        app.toast("已发送确认：保留新配置");
    } else if rollback {
        let _ = app.jobs.send_stdin(d.job_id, "\x03");
        app.netplan = None;
        app.toast("已发送 Ctrl+C：立即回滚");
    }
}

fn first_config_dialog(app: &mut App, ctx: &egui::Context) {
    let Some(mut fc) = app.first_cfg.take() else { return };
    let mut open = true;
    let mut copy = false;
    egui::Window::new("首配命令生成器（无 DHCP 的隔离内网）")
        .open(&mut open)
        .resizable(true)
        .show(ctx, |ui| {
            ui.label("GUI 需要机器 SSH 可达。新机器有 DHCP 时先用租约 IP 连接即可；完全隔离时在本页填好参数，把生成的命令拿到物理控制台粘贴。");
            ui.separator();
            egui::Grid::new("first_cfg_grid").num_columns(2).show(ui, |ui| {
                ui.label("网卡");
                ui.add(egui::TextEdit::singleline(&mut fc.iface).hint_text("如 enp2s0（ip link 查看）"));
                ui.end_row();
                ui.label("IP/前缀");
                ui.add(egui::TextEdit::singleline(&mut fc.ip).hint_text("192.168.1.100/24"));
                ui.end_row();
                ui.label("网关");
                ui.add(egui::TextEdit::singleline(&mut fc.gw).hint_text("192.168.1.1"));
                ui.end_row();
                ui.label("DNS");
                ui.add(egui::TextEdit::singleline(&mut fc.dns).hint_text("223.5.5.5,114.114.114.114"));
                ui.end_row();
            });
            let iface = if fc.iface.trim().is_empty() { "<网卡>" } else { fc.iface.trim() };
            let ip = if fc.ip.trim().is_empty() { "<IP/前缀>" } else { fc.ip.trim() };
            let gw = if fc.gw.trim().is_empty() { "<网关>" } else { fc.gw.trim() };
            let dns = if fc.dns.trim().is_empty() { "223.5.5.5,114.114.114.114" } else { fc.dns.trim() };
            let yaml = format!(
                "network:\n  version: 2\n  ethernets:\n    {iface}:\n      dhcp4: false\n      addresses: [{ip}]\n      routes:\n        - to: default\n          via: {gw}\n      nameservers:\n        addresses: [{dns}]\n"
            );
            let cmd = format!(
                "sudo sh -c 'mkdir -p /etc/netplan && cat > /etc/netplan/99-console-static.yaml <<EOF'\n{yaml}EOF\nsudo sh -c 'chmod 600 /etc/netplan/99-console-static.yaml && netplan apply'"
            );
            ui.separator();
            ui.label("控制台粘贴命令（heredoc）：");
            let mut shown = cmd.clone();
            ui.add(egui::TextEdit::multiline(&mut shown).code_editor().desired_rows(6));
            ui.horizontal(|ui| {
                if ui.button("复制命令").clicked() {
                    copy = true;
                }
                ui.label(egui::RichText::new("粘贴执行后，用新 IP 添加机器即可接管").weak());
            });
        });
    if !open {
        return; // 丢弃
    }
    if copy {
        let iface = if fc.iface.trim().is_empty() { "<网卡>" } else { fc.iface.trim() };
        let ip = if fc.ip.trim().is_empty() { "<IP/前缀>" } else { fc.ip.trim() };
        let gw = if fc.gw.trim().is_empty() { "<网关>" } else { fc.gw.trim() };
        let dns = if fc.dns.trim().is_empty() { "223.5.5.5,114.114.114.114" } else { fc.dns.trim() };
        let yaml = format!(
            "network:\n  version: 2\n  ethernets:\n    {iface}:\n      dhcp4: false\n      addresses: [{ip}]\n      routes:\n        - to: default\n          via: {gw}\n      nameservers:\n        addresses: [{dns}]\n"
        );
        let cmd = format!(
            "sudo sh -c 'mkdir -p /etc/netplan && cat > /etc/netplan/99-console-static.yaml <<EOF'\n{yaml}EOF\nsudo sh -c 'chmod 600 /etc/netplan/99-console-static.yaml && netplan apply'"
        );
        ctx.copy_text(cmd);
    }
    app.first_cfg = Some(fc);
}

pub(crate) fn draw_toasts(app: &mut App, ctx: &egui::Context) {
    let msgs: Vec<String> = app.toasts.iter().map(|(_, m)| m.clone()).collect();
    #[allow(deprecated)] // Area::new 需要 Id；固定锚点区域用稳定 id 更合适
    let toast_area_id = egui::Id::new("toasts");
    egui::Area::new(toast_area_id)
        .anchor(egui::Align2::RIGHT_TOP, [-12.0, 40.0])
        .show(ctx, |ui| {
            for m in msgs.iter().rev() {
                ui.label(
                    egui::RichText::new(m)
                        .size(13.5)
                        .background_color(egui::Color32::from_rgba_unmultiplied(40, 44, 52, 235))
                        .color(egui::Color32::from_rgb(235, 235, 240)),
                );
                ui.add_space(2.0);
            }
        });
}
