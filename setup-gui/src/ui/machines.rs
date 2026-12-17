//! 左侧机器列表侧栏。

use crate::app::App;

pub(crate) fn side_panel(app: &mut App, root: &mut egui::Ui) {
    egui::Panel::left("machines_panel")
        .resizable(true)
        .default_size(260.0)
        .min_size(200.0)
        .show(root, |ui| {
            ui.add_space(6.0);
            ui.horizontal(|ui| {
                ui.heading("机器");
                ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                    if ui.small_button("+ 添加").clicked() {
                        app.machine_edit = Some(crate::app::MachineEdit::new());
                    }
                    if ui.small_button("首配命令").on_hover_text("无 DHCP 机器的物理控制台首配").clicked() {
                        app.first_cfg = Some(crate::app::FirstConfig {
                            iface: String::new(),
                            ip: String::new(),
                            gw: String::new(),
                            dns: String::new(),
                        });
                    }
                });
            });
            ui.separator();

            egui::ScrollArea::vertical().auto_shrink([false, false]).show(ui, |ui| {
                let groups = app.state.groups.clone();
                let mut shown_ids: Vec<String> = vec![];
                for g in &groups {
                    let members: Vec<crate::model::Machine> = app
                        .state
                        .machines
                        .iter()
                        .filter(|m| m.group_id == Some(g.id.clone()))
                        .cloned()
                        .collect();
                    egui::CollapsingHeader::new(
                        egui::RichText::new(format!("[组] {}", g.name)).strong(),
                    )
                    .default_open(true)
                    .show(ui, |ui| {
                        for m in &members {
                            machine_row(app, ui, m);
                            shown_ids.push(m.id.clone());
                        }
                    });
                }
                ui.add_space(4.0);
                ui.label(egui::RichText::new("未分组").weak());
                let ungrouped: Vec<crate::model::Machine> = app
                    .state
                    .machines
                    .iter()
                    .filter(|m| m.group_id.is_none())
                    .cloned()
                    .collect();
                if ungrouped.is_empty() {
                    ui.label(egui::RichText::new("（空）").weak());
                }
                for m in &ungrouped {
                    machine_row(app, ui, m);
                    shown_ids.push(m.id.clone());
                }
            });

            ui.separator();
            ui.label(egui::RichText::new("选中机器的维护操作").weak());
            let Some(sel) = app.selected.clone() else {
                ui.label(egui::RichText::new("（未选中机器）").weak());
                return;
            };
            let running = app.running.get(&sel).copied().unwrap_or(0);
            ui.horizontal(|ui| {
                if ui.button("探测/体检").clicked() {
                    app.launch_step(&sel, crate::steps::builtin::NATIVE_DETECT);
                }
                if ui
                    .button("清理 netplan 残留")
                    .on_hover_text("pkill netplan try → 删 ready 锁 → netplan apply")
                    .clicked()
                {
                    app.confirm = Some(crate::app::ConfirmDialog {
                        title: "清理 netplan try 残留".into(),
                        body: "将执行：pkill -f \"netplan try\"；rm /run/netplan/netplan-try.ready；netplan apply\n执行后自动复验 ip -br addr。".into(),
                        yes_label: "清理".into(),
                        action: crate::app::ConfirmAction::CleanLockOnly(sel.clone()),
                    });
                }
            });
            ui.horizontal(|ui| {
                if ui.button("断开并重连").on_hover_text("清空连接池，下次操作新建连接").clicked() {
                    let pool = app.pool.clone();
                    let mid = sel.clone();
                    app.jobs.spawn_future(async move { pool.drop_machine(&mid).await });
                    app.toast("连接池已清空");
                }
                if running > 0 && ui.button(format!("停止作业({running})")).clicked() {
                    app.jobs.cancel_all_for_machine(&sel);
                }
            });
        });
}

fn machine_row(app: &mut App, ui: &mut egui::Ui, m: &crate::model::Machine) {
    let selected = app.selected.as_deref() == Some(m.id.as_str());
    let running = app.running.get(&m.id).copied().unwrap_or(0);
    let mut name_rich = egui::RichText::new(m.name.as_str());
    if selected {
        name_rich = name_rich.strong();
    }
    let role_tag = match m.role {
        crate::model::Role::ControlPlane => " [控制面]",
        crate::model::Role::Worker => " [W]",
        crate::model::Role::Standalone => "",
    };
    // KVM 宿主机候选：探测到已装 KVM，或已有清单缓存
    let kvm_host = m.probe.as_ref().map(|p| p.kvm_installed).unwrap_or(false)
        || app.kvm.inventory.contains_key(&m.id);
    let expanded = app.kvm.tree_expanded.contains(&m.id);
    ui.horizontal(|ui| {
        if kvm_host {
            let arrow = if expanded { "▾" } else { "▸" };
            if ui
                .small_button(arrow)
                .on_hover_text("展开/收起此宿主机的虚拟机")
                .clicked()
            {
                if expanded {
                    app.kvm.tree_expanded.remove(&m.id);
                } else {
                    app.kvm.tree_expanded.insert(m.id.clone());
                    // 懒刷新：无清单或超过 60 秒
                    let stale = app
                        .kvm
                        .inventory_at
                        .get(&m.id)
                        .map(|t| crate::util::now_unix_secs() - t > 60)
                        .unwrap_or(true);
                    if stale && !app.kvm.inventory_loading {
                        crate::ui::kvm::refresh_inventory(app, &m.id);
                    }
                }
            }
        }
        let _label = format!("{}{}", m.name, role_tag);
        let jump_txt = m
            .jump_via
            .as_ref()
            .and_then(|jid| {
                app.state
                    .machines
                    .iter()
                    .find(|x| &x.id == jid)
                    .map(|x| format!("\n[跳板] 经跳板机「{}」", x.name))
            })
            .unwrap_or_default();
        if ui
            .selectable_label(selected, name_rich)
            .on_hover_text(format!(
                "{}@{}:{}  {}{}\n{}",
                m.username,
                m.host,
                m.port,
                m.distro
                    .as_ref()
                    .map(|d| d.pretty.clone())
                    .unwrap_or_else(|| "未探测".into()),
                jump_txt,
                m.notes.lines().last().unwrap_or("")
            ))
            .clicked()
        {
            app.selected = Some(m.id.clone());
            app.log_view_machine = Some(m.id.clone());
        }
        if running > 0 {
            ui.label(
                egui::RichText::new(format!("运行中×{running}"))
                    .color(egui::Color32::from_rgb(90, 170, 250)),
            );
        }
        if ui.small_button("编辑").clicked() {
            app.machine_edit = Some(crate::app::MachineEdit::from_machine(m, &app.state.groups));
        }
        if ui.small_button("删除").clicked() {
            app.confirm = Some(crate::app::ConfirmDialog {
                title: format!("删除机器 {}", m.name),
                body: format!("将从列表移除 {}（不影响远程机器本身）。", m.display()),
                yes_label: "删除".into(),
                action: crate::app::ConfirmAction::DeleteMachine(m.id.clone()),
            });
        }
    });

    // ---- 虚拟机子节点（展开的 KVM 宿主机）----
    if kvm_host && expanded {
        let loading = app.kvm.inventory_loading;
        let vms = app.kvm.inventory.get(&m.id).cloned().unwrap_or_default();
        let fetched = app.kvm.inventory_at.contains_key(&m.id);
        if loading && !fetched {
            ui.label(egui::RichText::new("      拉取虚拟机清单…").weak().small());
        }
        for vm in &vms {
            vm_child_row(app, ui, m, vm);
        }
        if fetched && vms.is_empty() {
            ui.label(
                egui::RichText::new("      （没有已定义的虚拟机）").weak().small(),
            );
        }
    }
}

/// 把宿主机上的 VM 注册为装机目标（SSH 机器）：IP = domifaddr，凭据 = 创建时的随机密码
fn add_machine_for_vm(
    app: &mut App,
    host: &crate::model::Machine,
    vm: &crate::ui::kvm::VmInfo,
) -> Result<String, String> {
    // 去重：同一 IP 的机器已存在 → 直接选中它
    if let Some(existing) = app
        .state
        .machines
        .iter()
        .find(|m| m.host == vm.ip)
        .map(|m| m.id.clone())
    {
        return Ok(existing);
    }
    // 凭据：宿主机备注里的 [VM 随机密码] 行
    // 新格式: "[VM 随机密码] vm=vm1 pass=xxx（时间）"；旧格式: "[VM 随机密码] xxx（时间）"
    let mut password = String::new();
    for line in host.notes.lines() {
        if !line.contains("[VM 随机密码]") {
            continue;
        }
        let vm_match = line.contains(&format!("vm={}", vm.name));
        let old_format = !line.contains("vm=");
        if !(vm_match || old_format) {
            continue;
        }
        let extracted = if let Some(p) = line.split("pass=").nth(1) {
            p.split(['（', ' ', '\u{ff08}'])
                .next()
                .unwrap_or("")
                .trim()
                .to_string()
        } else if old_format {
            line.split(']')
                .nth(1)
                .map(|s| {
                    s.trim()
                        .split(['（', ' ', '\u{ff08}'])
                        .next()
                        .unwrap_or("")
                        .trim()
                        .to_string()
                })
                .unwrap_or_default()
        } else {
            String::new()
        };
        if !extracted.is_empty() {
            password = extracted;
        }
        if vm_match {
            break; // 精确匹配优先，取最后一次
        }
    }
    if password.is_empty() {
        return Err(format!(
            "没有 {} 的登录密码记录：可在侧栏「＋ 添加」手动加入（主机={}, 用户 ubuntu，密码见 {} 备注里的 [VM 随机密码] 行）",
            vm.name, vm.ip, host.name
        ));
    }
    let mut m = crate::model::Machine::new(&vm.name, &vm.ip);
    m.username = "ubuntu".into();
    m.auth = crate::model::AuthMethod::Password { password };
    m.is_root = false; // VM 内为 ubuntu 普通用户，提权走 sudo -S（密码已知）
    m.remember_password = true;
    m.notes = format!("{} 上的虚拟机 {}（{} 加入装机）", host.name, vm.name, crate::util::now_string());
    let id = m.id.clone();
    app.state.machines.push(m);
    app.mark_dirty();
    app.toast(format!("已把 {} 加入机器列表（{}），向导里可对它探测/装机", vm.name, vm.ip));
    Ok(id)
}

/// 侧栏树里的虚拟机子节点：状态点 + 名称（点击跳 KVM 页）+ 快捷操作
fn vm_child_row(
    app: &mut App,
    ui: &mut egui::Ui,
    host: &crate::model::Machine,
    vm: &crate::ui::kvm::VmInfo,
) {
    let running = vm.state == "running";
    ui.horizontal(|ui| {
        ui.add_space(22.0);
        ui.label(
            egui::RichText::new("●").small().color(if running {
                egui::Color32::from_rgb(70, 180, 100)
            } else {
                egui::Color32::GRAY
            }),
        );
        if ui
            .selectable_label(false, vm.name.as_str())
            .on_hover_text(format!(
                "{} · {} {}（点击打开 KVM 管理页：快照/克隆/删除等完整操作）",
                vm.state,
                vm.name,
                if vm.ip.is_empty() { "无 IP".into() } else { vm.ip.clone() }
            ))
            .clicked()
        {
            app.tab = crate::app::Tab::Kvm;
            app.kvm.machine_sel = host.id.clone();
        }
        if !vm.ip.is_empty() {
            ui.label(egui::RichText::new(vm.ip.as_str()).weak().small());
        }
        // VM 有 IP 即可作为 SSH 目标接入装机向导（凭据取创建时捕获的随机密码）
        if !vm.ip.is_empty() && ui.small_button("＋ 装机").on_hover_text("把此 VM 加入机器列表：之后在向导里对它探测/换源/装 Docker/K8s（登录用户 ubuntu，密码取创建时记录）").clicked() {
            match add_machine_for_vm(app, host, vm) {
                Ok(id) => {
                    app.selected = Some(id.clone());
                    app.log_view_machine = Some(id);
                    app.tab = crate::app::Tab::Wizard;
                }
                Err(msg) => app.toast(msg),
            }
        }
        if running && ui.small_button("控制台").clicked() {
            crate::ui::kvm::open_console(app, &host.id, &vm.name);
        }
        if running && ui.small_button("停止").clicked() {
            crate::ui::kvm::set_step_param(app, &host.id, "kvm-stop", "name", &vm.name);
            app.launch_step(&host.id, "kvm-stop");
        }
        if !running && ui.small_button("启动").clicked() {
            crate::ui::kvm::set_step_param(app, &host.id, "kvm-start", "name", &vm.name);
            app.launch_step(&host.id, "kvm-start");
        }
    });
}
