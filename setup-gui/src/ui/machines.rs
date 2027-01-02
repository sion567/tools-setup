//! 左侧机器列表侧栏。

use crate::app::App;

/// 返回应作为“子机”（挂在跳板宿主机下、不在顶层平铺）的机器 id 集合。
/// 判定：机器有 jump_via，且该跳板机也在传入的列表里。
/// 后者保证搜索过滤掉宿主机时，子机不会被误藏成孤儿（退回顶层显示）。
fn nested_child_ids(machines: &[crate::model::Machine]) -> std::collections::BTreeSet<String> {
    let ids: std::collections::BTreeSet<&str> =
        machines.iter().map(|m| m.id.as_str()).collect();
    machines
        .iter()
        .filter(|m| {
            m.jump_via
                .as_ref()
                .map(|jid| ids.contains(jid.as_str()))
                .unwrap_or(false)
        })
        .map(|m| m.id.clone())
        .collect()
}

/// 导出台账: 内容生成在 crate::inventory（可单测），这里只管选路径与写文件
fn export_inventory(app: &mut App, kind: &str) {
    let (content, file_name) = match kind {
        "csv" => (
            crate::inventory::csv(&app.state.machines, &app.state.groups),
            "机器台账.csv",
        ),
        _ => (
            crate::inventory::markdown(&app.state.machines, &app.state.groups),
            "机器台账.md",
        ),
    };
    let Some(path) = rfd::FileDialog::new().set_file_name(file_name).save_file() else {
        return;
    };
    match std::fs::write(&path, content) {
        Ok(_) => app.toast(format!("台账已导出到 {}", path.display())),
        Err(e) => app.toast(format!("导出失败: {e}")),
    }
}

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
                    ui.menu_button("台账", |ui| {
                        if ui.button("CSV（Excel 可直接打开）").clicked() {
                            export_inventory(app, "csv");
                        }
                        if ui.button("Markdown（文档）").clicked() {
                            export_inventory(app, "md");
                        }
                    })
                    .response
                    .on_hover_text("把机器清单与探测现状导出成台账文件（现状 = 最近一次探测）");
                    ui.menu_button("配置", |ui| {
                        if ui.button("导出配置…（勾选机器）").clicked() {
                            app.config_export = Some(crate::ui::config_transfer::ExportDlg::new());
                        }
                        if ui.button("导入配置…（合并）").clicked() {
                            crate::ui::config_transfer::import_config(app);
                        }
                    })
                    .response
                    .on_hover_text(
                        "把勾选的机器（自动带跳板机/分组，VM 凭据标记）导出成单个 JSON，\
                         换电脑/出差带配置用；导入按 id 合并。密码与任务历史不随包",
                    );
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
            // 搜索过滤框
            ui.horizontal(|ui| {
                ui.add(
                    egui::TextEdit::singleline(&mut app.machine_filter)
                        .hint_text("搜索 名称/IP/用户…")
                        .desired_width(150.0),
                );
                if !app.machine_filter.is_empty() && ui.small_button("×").clicked() {
                    app.machine_filter.clear();
                }
            });
            ui.separator();

            egui::ScrollArea::vertical().auto_shrink([false, false]).show(ui, |ui| {
                let filter = app.machine_filter.trim().to_ascii_lowercase();
                // 过滤 + 按名称排序
                let mut all: Vec<crate::model::Machine> = app
                    .state
                    .machines
                    .iter()
                    .filter(|m| {
                        if filter.is_empty() {
                            return true;
                        }
                        m.name.to_ascii_lowercase().contains(&filter)
                            || m.host.to_ascii_lowercase().contains(&filter)
                            || m.username.to_ascii_lowercase().contains(&filter)
                            || m.notes.to_ascii_lowercase().contains(&filter)
                    })
                    .cloned()
                    .collect();
                all.sort_by(|a, b| a.name.to_ascii_lowercase().cmp(&b.name.to_ascii_lowercase()));
                if all.is_empty() && !filter.is_empty() {
                    ui.label(egui::RichText::new("（无匹配机器）").weak());
                    return;
                }

                // 子机 id 集合：有 jump_via 的机器挂到宿主机下，不在顶层平铺。
                // 仅当跳板机本身也在当前列表里才算子机——否则搜索/过滤时子机会变孤儿而消失。
                let child_ids = nested_child_ids(&all);
                let mut shown_ids: Vec<String> = vec![];

                // 分组（只列顶层机器；子机随宿主机显示）
                let groups = app.state.groups.clone();
                for g in &groups {
                    let members: Vec<crate::model::Machine> = all
                        .iter()
                        .filter(|m| {
                            m.group_id == Some(g.id.clone()) && !child_ids.contains(&m.id)
                        })
                        .cloned()
                        .collect();
                    if members.is_empty() {
                        continue;
                    }
                    egui::CollapsingHeader::new(
                        egui::RichText::new(format!("[组] {}", g.name)).strong(),
                    )
                    .default_open(true)
                    .show(ui, |ui| {
                        for m in &members {
                            machine_row(app, ui, m, &all);
                            shown_ids.push(m.id.clone());
                        }
                    });
                }
                // 未分组顶层机
                let top_ungrouped: Vec<crate::model::Machine> = all
                    .iter()
                    .filter(|m| m.group_id.is_none() && !child_ids.contains(&m.id))
                    .cloned()
                    .collect();
                if !top_ungrouped.is_empty() {
                    ui.add_space(4.0);
                    ui.label(egui::RichText::new("未分组").weak());
                    for m in &top_ungrouped {
                        machine_row(app, ui, m, &all);
                        shown_ids.push(m.id.clone());
                    }
                }
                let _ = shown_ids; // 预留：后续可做“全选/批量”用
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
                        gate: None,
                        gate_input: String::new(),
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

/// 探测状态徽标：(符号, 颜色, 悬停提示)
fn status_badge(m: &crate::model::Machine) -> (&'static str, egui::Color32, String) {
    // 连接失败优先：health 是"上次成功探测"的快照，连接失败不经过它——
    // 不在这里拦截的话，机器关机后点依旧绿着（历史上 91 的教训）
    if let Some(t) = &m.conn_fail_at {
        return (
            "●",
            egui::Color32::from_rgb(230, 80, 80),
            format!("最近连接失败（{t}）：SSH 连不上，机器可能关机/网络不通。\n连通后任一操作成功即恢复；KVM 页的「重测」也会自动复测"),
        );
    }
    if m.distro.is_none() {
        return ("○", egui::Color32::from_gray(120), "未探测——执行「探测/体检」识别发行版".into());
    }
    let ok = m.health.as_ref().map(|h| h.direct_ok || h.proxy_ok).unwrap_or(false);
    let distro = m.distro.as_ref().map(|d| d.pretty.clone()).unwrap_or_default();
    if ok {
        ("●", egui::Color32::from_rgb(70, 180, 100), format!("{distro} · 出网正常"))
    } else {
        ("●", egui::Color32::from_rgb(230, 170, 60), format!("{distro} · 直连/代理均未通"))
    }
}

fn machine_row(
    app: &mut App,
    ui: &mut egui::Ui,
    m: &crate::model::Machine,
    all: &[crate::model::Machine],
) {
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
    // KVM 宿主机候选：与 KVM 页下拉同一口径（qemu 已装 + libvirtd 运行中），
    // 或已有清单缓存（刚装完探测还没跟上时树不闪没）
    let kvm_host = crate::ui::kvm::is_kvm_host(m)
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
        let (badge, bcolor, btip) = status_badge(m);
        ui.label(egui::RichText::new(badge).color(bcolor)).on_hover_text(&btip);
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
            crate::ui::kvm::sync_host_from_selected(app);
        }
        if running > 0 {
            ui.label(
                egui::RichText::new(format!("运行中×{running}"))
                    .color(egui::Color32::from_rgb(90, 170, 250)),
            );
        }
        if ui
            .small_button("重启")
            .on_hover_text("远程重启整机（后台延迟执行，机器会短暂离线）")
            .clicked()
        {
            if !reboot_allowed(running) {
                app.toast("该机器有作业在跑，等结束再重启");
            } else {
                app.confirm = Some(crate::app::ConfirmDialog {
                    title: format!("重启机器 {}", m.name),
                    body: format!(
                        "将下发 reboot 重启「{}」，机器会短暂离线、所有 SSH 连接中断。\n\
                         重启后需重测恢复连通。确认继续？",
                        m.name
                    ),
                    yes_label: "重启".into(),
                    gate: Some(crate::app::ConfirmGate::MachinePassword(m.id.clone())),
                    gate_input: String::new(),
                    action: crate::app::ConfirmAction::Reboot {
                        machine_id: m.id.clone(),
                    },
                });
            }
        }
        if ui.small_button("编辑").clicked() {
            app.machine_edit = Some(crate::app::MachineEdit::from_machine(
                m,
                &app.state.groups,
                &app.state.clusters,
            ));
        }
        if ui
            .small_button("移除")
            .on_hover_text("仅从本工具机器列表移除登记，不影响远程机器本身；销毁虚拟机本体请到 KVM 管理页")
            .clicked()
        {
            app.confirm = Some(crate::app::ConfirmDialog {
                title: format!("移除机器 {}", m.name),
                body: format!("将从列表移除 {}（不影响远程机器本身）。", m.display()),
                yes_label: "移除".into(),
                action: crate::app::ConfirmAction::DeleteMachine(m.id.clone()),
                gate: None,
                gate_input: String::new(),
            });
        }
    });

    // ---- 子节点（展开时）----
    if kvm_host && expanded {
        // 1) 已登记的装机目标 Machine：jump_via 指向本机。
        //    支持跳板链递归：vm2 的跳板是 241、vm2 里的 x1/x2/x3 跳板是 vm2——
        //    展开 241 看到 vm2，vm2 有自己的小箭头，展开后看到 x1/x2/x3
        let children: Vec<&crate::model::Machine> = all
            .iter()
            .filter(|c| c.jump_via.as_deref() == Some(m.id.as_str()))
            .collect();
        if !children.is_empty() {
            ui.label(
                egui::RichText::new(format!("      └ 装机目标 {}：", children.len()))
                    .weak()
                    .small(),
            );
            for c in &children {
                render_machine_child(app, ui, all, c, 1);
            }
        }

        // 2) virsh 清单里尚未登记的 VM（按纯 IP 排除已登记，避免重复）
        let loading = app.kvm.inventory_loading;
        let vms = app.kvm.inventory.get(&m.id).cloned().unwrap_or_default();
        let fetched = app.kvm.inventory_at.contains_key(&m.id);
        let registered_ips: std::collections::BTreeSet<String> = children
            .iter()
            .map(|c| crate::ui::kvm::plain_ip(&c.host).to_string())
            .collect();
        let pending: Vec<_> = vms
            .iter()
            .filter(|v| {
                let ip0 = crate::ui::kvm::plain_ip(&v.ip);
                ip0.is_empty() || !registered_ips.contains(ip0)
            })
            .collect();
        if !pending.is_empty() {
            ui.label(egui::RichText::new("      └ 未登记的虚拟机：").weak().small());
        }
        if loading && !fetched {
            ui.label(egui::RichText::new("        拉取虚拟机清单…").weak().small());
        }
        for vm in pending {
            vm_child_row(app, ui, m, vm);
        }
    }
}

/// 侧栏树里已登记子机的递归渲染（支持跳板链）：
/// x1.jump_via=vm2、vm2.jump_via=241 → 展开 241 看到 vm2，vm2 有自己的小箭头，
/// 展开后看到 x1/x2/x3。深度上限 8 兜底（配置成环时最多渲染 8 层，不死循环）。
fn render_machine_child(
    app: &mut App,
    ui: &mut egui::Ui,
    all: &[crate::model::Machine],
    c: &crate::model::Machine,
    depth: usize,
) {
    if depth > 8 {
        return;
    }
    let grand: Vec<&crate::model::Machine> = all
        .iter()
        .filter(|x| x.jump_via.as_deref() == Some(c.id.as_str()) && x.id != c.id)
        .collect();
    let has_grand = !grand.is_empty();
    ui.horizontal(|ui| {
        ui.add_space(30.0 + 14.0 * (depth - 1) as f32);
        let (badge, bcolor, btip) = status_badge(c);
        ui.label(egui::RichText::new(badge).color(bcolor)).on_hover_text(&btip);
        let expanded = app.kvm.tree_expanded.contains(&c.id);
        if has_grand {
            let arrow = if expanded { "▾" } else { "▸" };
            if ui
                .small_button(arrow)
                .on_hover_text("展开/收起此机的下级子机（跳板链下一级）")
                .clicked()
            {
                if expanded {
                    app.kvm.tree_expanded.remove(&c.id);
                } else {
                    app.kvm.tree_expanded.insert(c.id.clone());
                }
            }
        }
        let sel = app.selected.as_deref() == Some(c.id.as_str());
        if ui
            .selectable_label(sel, c.name.as_str())
            .on_hover_text(format!(
                "{}@{} · {}\n点击选中，在向导里装机（跳板链自动逐跳解析）",
                c.username,
                c.host,
                c.distro
                    .as_ref()
                    .map(|d| d.pretty.clone())
                    .unwrap_or_else(|| "未探测".into())
            ))
            .clicked()
        {
            app.selected = Some(c.id.clone());
            app.log_view_machine = Some(c.id.clone());
            crate::ui::kvm::sync_host_from_selected(app);
        }
        if ui
            .small_button("移除")
            .on_hover_text("仅从本工具机器列表移除登记，不影响远程机器本身（销毁虚拟机本体请到 KVM 管理页该 VM 行）")
            .clicked()
        {
            app.confirm = Some(crate::app::ConfirmDialog {
                title: format!("移除机器 {}", c.name),
                body: format!("将从列表移除 {}（不影响远程机器本身）。", c.display()),
                yes_label: "移除".into(),
                action: crate::app::ConfirmAction::DeleteMachine(c.id.clone()),
                gate: None,
                gate_input: String::new(),
            });
        }
    });
    if has_grand && app.kvm.tree_expanded.contains(&c.id) {
        for g in &grand {
            render_machine_child(app, ui, all, g, depth + 1);
        }
    }
}

/// 把宿主机上的 VM 注册为装机目标（SSH 机器）：IP = domifaddr，凭据 = 创建时记录的账号密码
fn add_machine_for_vm(
    app: &mut App,
    host: &crate::model::Machine,
    vm: &crate::ui::kvm::VmInfo,
) -> Result<String, String> {
    // 去重：同一台 VM 已登记 → 直接选中它（用纯 IP 比较，vm.ip 带 /24 掩码）
    let ip0 = crate::ui::kvm::plain_ip(&vm.ip);
    if let Some(existing) = app
        .state
        .machines
        .iter()
        .find(|m| crate::ui::kvm::plain_ip(&m.host) == ip0)
        .map(|m| m.id.clone())
    {
        return Ok(existing);
    }
    let Some((username, password)) = resolve_vm_install_cred(&app.state, host, &vm.name) else {
        return Err(format!(
            "没有 {} 的登录密码记录：请到 KVM 管理页该 VM 行点「记录凭据」填账号密码，或在侧栏「＋ 添加」手动加入（主机={}）",
            vm.name, ip0
        ));
    };
    // 复用统一的建/复用逻辑：host 存纯 IP，与去重口径一致
    Ok(crate::ui::kvm::upsert_vm_machine(
        app,
        &host.id,
        &vm.name,
        ip0,
        &username,
        &password,
        username.trim() == "root",
    ))
}

/// 「＋装机」的凭据解析：kvm-create 记录的凭据（vm_created_creds，脚本实际注入值，
/// 带真实用户名）优先；宿主机备注里的 [VM 随机密码] 行兜底（旧版写备注，新版只进
/// vm_created_creds 不写备注——见 app.rs apply_vm_pass）。备注来源没有用户名记录，
/// 沿用创建时默认的 ubuntu。
fn resolve_vm_install_cred(
    state: &crate::model::AppState,
    host: &crate::model::Machine,
    vm_name: &str,
) -> Option<(String, String)> {
    if let Some((u, p)) = crate::ui::kvm::find_created_cred(state, &host.id, vm_name) {
        return Some((u, p));
    }
    // 旧版凭据：备注行格式 "[VM 随机密码] vm=vm1 pass=xxx（时间）"；
    // 更旧的格式没有 vm= 段："[VM 随机密码] xxx（时间）"
    let mut password = String::new();
    for line in host.notes.lines() {
        if !line.contains("[VM 随机密码]") {
            continue;
        }
        let vm_match = line.contains(&format!("vm={}", vm_name));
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
    (!password.is_empty()).then(|| ("ubuntu".to_string(), password))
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
                "{} · {} {}（点击打开 KVM 管理页：快照/克隆/销毁等完整操作）",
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
        // VM 有 IP 即可作为 SSH 目标接入装机向导（凭据取创建时记录的账号密码）
        if !vm.ip.is_empty() && ui.small_button("＋ 装机").on_hover_text("把此 VM 加入机器列表：之后在向导里对它探测/换源/装 Docker/K8s（凭据取创建时记录的账号密码，无需先去「记录凭据」保存）").clicked() {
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

/// 整机重启命令：后台延迟 2 秒执行 reboot，命令本身秒回、SSH 正常结束。
/// 经 run_ops_cmd 的 `bash -c` 整体提权（reboot 需要 root），stdout 只留回显。
pub(crate) fn reboot_command() -> String {
    // </dev/null 让后台子进程不继承 SSH stdin 读端，SSH 服务器等 stdin EOF 时也能立即返回
    // </dev/null 让后台子进程不继承 SSH stdin 读端，SSH 服务器等 stdin EOF 时也能立即返回
    "nohup sh -c 'sleep 2; reboot' </dev/null >/dev/null 2>&1 & echo \"[ok] reboot scheduled\""
        .into()
}

/// 重启守卫：只有空闲（无在途作业）机器才允许重启。
/// 确认框非模态，开框到点确认之间可能有 patrol/采样作业启动，分发时须重查。
pub(crate) fn reboot_allowed(running: usize) -> bool {
    running == 0
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::model::{AuthMethod, Machine};

    fn machine(id: &str, name: &str, jump: Option<&str>) -> Machine {
        let mut m = Machine::new(name, "192.168.122.5");
        m.id = id.to_string();
        m.jump_via = jump.map(|j| j.to_string());
        m.auth = AuthMethod::Password { password: "x".into() };
        m
    }

    #[test]
    fn vm_install_cred_prefers_created_cred_then_notes() {
        // 「＋装机」曾被砍成只读宿主机备注：kvm-create 新版把密码只记进 vm_created_creds
        // （不写备注，见 app.rs apply_vm_pass），导致创建完直接点「＋装机」报"没有登录密码记录"，
        // 必须先去「记录凭据」点一次保存。这里锁定新优先级：创建记录 > 备注旧行 > None。
        use crate::model::{AppState, VmCreatedCred};
        let mut st = AppState::default();
        let mut host = Machine::new("host", "192.168.40.241");
        host.id = "h".into();
        // 新版：kvm-create 只把凭据记进 vm_created_creds，用户名是脚本实际注入的（未必 ubuntu）
        st.vm_created_creds.push(VmCreatedCred {
            host_machine_id: "h".into(),
            vm_name: "vm1".into(),
            username: "admin".into(),
            password: "p1".into(),
            password_in_keychain: false,
        });
        assert_eq!(
            resolve_vm_install_cred(&st, &host, "vm1"),
            Some(("admin".into(), "p1".into()))
        );
        // 创建记录优先于备注（备注里留着旧值也不能盖掉真实注入的凭据）
        host.notes = "[VM 随机密码] vm=vm1 pass=old（2025-01-01）\n".into();
        assert_eq!(
            resolve_vm_install_cred(&st, &host, "vm1"),
            Some(("admin".into(), "p1".into()))
        );
        // 旧版兜底：只写宿主机备注（新格式带 vm= 段；更旧格式无 vm= 段）
        let mut host2 = Machine::new("host2", "192.168.40.242");
        host2.id = "h2".into();
        host2.notes = "[VM 随机密码] vm=vm1 pass=old（2025-01-01）\n".into();
        assert_eq!(
            resolve_vm_install_cred(&st, &host2, "vm1"),
            Some(("ubuntu".into(), "old".into()))
        );
        host2.notes = "[VM 随机密码] legacy（2024-01-01）\n".into();
        assert_eq!(
            resolve_vm_install_cred(&st, &host2, "vm1"),
            Some(("ubuntu".into(), "legacy".into()))
        );
        // 同宿主机别的 VM：创建记录不串用，备注行带 vm= 段也不串用 → None
        assert_eq!(resolve_vm_install_cred(&st, &host, "vm9"), None);
        // 完全无凭据的宿主机 → None（「＋装机」提示去「记录凭据」）
        let mut host3 = Machine::new("host3", "192.168.40.243");
        host3.id = "h3".into();
        assert_eq!(resolve_vm_install_cred(&st, &host3, "vm1"), None);
    }

    #[test]
    fn status_dot_marks_connection_failure() {
        // 91 的教训：连接失败不经过 health（那是上次成功探测的快照），
        // 状态点必须读 conn_fail_at，否则机器关机后依旧绿着
        let mut m = machine("m1", "91", None);
        m.distro = Some(crate::model::DistroInfo {
            id: "ubuntu".into(),
            ..Default::default()
        });
        m.health = Some(crate::model::HealthReport {
            direct_ok: true,
            ..Default::default()
        });
        // 只有旧探测快照 → 绿（出网正常）
        assert_eq!(status_badge(&m).1, egui::Color32::from_rgb(70, 180, 100));
        // 连接失败标记 → 红，提示文案带时间和恢复说明
        m.conn_fail_at = Some("01-01 10:00:00".into());
        let (dot, color, tip) = status_badge(&m);
        assert_eq!(dot, "●");
        assert_eq!(color, egui::Color32::from_rgb(230, 80, 80));
        assert!(tip.contains("连接失败") && tip.contains("01-01 10:00:00"));
        // 恢复连通（标记清除）→ 回绿
        m.conn_fail_at = None;
        assert_eq!(status_badge(&m).1, egui::Color32::from_rgb(70, 180, 100));
        // 未探测 + 连接失败：连接状态优先于灰点
        let mut m2 = machine("m2", "t", None);
        m2.conn_fail_at = Some("x".into());
        assert_eq!(status_badge(&m2).1, egui::Color32::from_rgb(230, 80, 80));
    }

    #[test]
    fn nested_children_excludes_vm_not_host() {
        // 回归：241（宿主机）必须留在顶层，vm1（子机）才挂到宿主下
        let host = machine("host-241", "241", None);
        let vm1 = machine("vm1-id", "vm1", Some("host-241"));
        let all = vec![host, vm1];
        let children = nested_child_ids(&all);
        assert!(children.contains("vm1-id"), "vm1 应识别为子机");
        assert!(!children.contains("host-241"), "宿主机不能被当成子机隐藏");
    }

    #[test]
    fn nested_child_orphan_stays_visible() {
        // 搜索只剩 vm1（宿主被过滤掉）时，vm1 不应被藏起来
        let vm1 = machine("vm1-id", "vm1", Some("host-241"));
        let all = vec![vm1];
        assert!(nested_child_ids(&all).is_empty(), "跳板机不在列表时子机退回顶层");
    }

    #[test]
    fn reboot_command_is_backgrounded_and_delayed() {
        let c = reboot_command();
        assert!(c.contains("nohup"), "必须 nohup 脱离 SSH 会话: {c}");
        assert!(c.contains("sleep 2"), "必须延迟让命令先回显: {c}");
        assert!(c.contains("reboot"), "必须真的重启: {c}");
        assert!(c.contains("</dev/null"), "后台子进程须脱离 SSH stdin: {c}");
        assert!(c.contains(">/dev/null 2>&1 &"), "必须后台化且不吞掉回显: {c}");
        assert!(c.contains("echo"), "必须有回显供日志/看门狗: {c}");
    }

    #[test]
    fn reboot_allowed_only_when_idle() {
        // 确认框非模态，开框后到点确认之间可能有作业启动（patrol/采样）；
        // 分发时必须重新检查，有在途作业就拒绝，避免重启打断根操作。
        assert!(reboot_allowed(0), "空闲才允许重启");
        assert!(!reboot_allowed(1), "1 个在途作业就拒绝");
        assert!(!reboot_allowed(3), "多个在途作业更应拒绝");
    }
}
