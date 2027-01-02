//! UI 模块：顶栏、中央页面分发、对话框、Toast。

pub mod backup;
pub mod batch;
pub mod config_transfer;
pub mod highlight;
pub mod history;
pub mod k8s_mgmt;
pub mod ops;
pub mod kvm;
pub mod logs;
pub mod machines;
pub(crate) mod machine_combo;
pub mod scriptcenter;
pub(crate) mod searchable_combo;
pub mod settings;
pub mod wizard;


use crate::app::{App, ConfirmAction, FirstConfig, MachineEdit, Tab};
use crate::model::StepStatus;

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
                (Tab::K8sMgmt, "K8s管理"),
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
                    if tab == Tab::Kvm {
                        crate::ui::kvm::sync_host_from_selected(app);
                    }
                    if tab == Tab::SettingsPage {
                        app.settings_draft = app.state.settings.clone();
                        app.settings_dirty = false;
                    }
                }
            }
            ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                ui.label(format!("机器 {} 台", app.state.machines.len()));
                // 全局停止入口：作业跨页面共享（装机向导/运维台/K8s管理），不必切页找停止按钮
                let total: usize = app.running.values().sum();
                if total > 0
                    && ui
                        .button(format!("■ 停止全部作业({total})"))
                        .on_hover_text("取消所有机器上的运行中作业（含运维台 / K8s 管理 / 装机向导）")
                        .clicked()
                {
                    app.jobs.cancel_all();
                }
            });
        });
        ui.add_space(4.0);
    });
}

/// 底部状态栏：按页面切换内容——
/// 机器型页面（向导/KVM/运维/备份）显示选中机器的探测现状；
/// 批量/历史/脚本/设置各有自己的摘要条
pub(crate) fn draw_status_bar(app: &mut App, root: &mut egui::Ui) {
    match app.tab {
        Tab::Batch => batch_status_bar(app, root),
        Tab::History => history_status_bar(app, root),
        Tab::ScriptCenter => script_status_bar(app, root),
        Tab::SettingsPage => settings_status_bar(app, root),
        // 向导 / KVM / 运维 / 备份都以选中机器为核心，共用探测现状条
        _ => machine_probe_bar(app, root),
    }
}

fn batch_status_bar(app: &mut App, root: &mut egui::Ui) {
    let ok = egui::Color32::from_rgb(70, 180, 100);
    let warn = egui::Color32::from_rgb(230, 170, 60);
    let neutral = egui::Color32::from_rgb(165, 165, 175);
    egui::Panel::bottom("status_bar")
        .exact_size(36.0)
        .resizable(false)
        .show(root, |ui| {
            ui.horizontal(|ui| {
                // 当前组与组内机器数
                let groups = app.state.groups.clone();
                let (group_label, group_count) = if app.batch.group_sel >= 0
                    && !groups.is_empty()
                {
                    let i = (app.batch.group_sel as usize).min(groups.len() - 1);
                    let cnt = app
                        .state
                        .machines
                        .iter()
                        .filter(|m| m.group_id.as_deref() == Some(groups[i].id.as_str()))
                        .count();
                    (format!("组 {}", groups[i].name), cnt)
                } else {
                    ("未选组".to_string(), 0)
                };
                ui.label(egui::RichText::new(group_label).strong().size(14.0));
                ui.separator();
                item_label(
                    ui,
                    format!("组内 {group_count} 台"),
                    neutral,
                    "当前组内机器总数（在下方列表勾选要执行的机器）".into(),
                );
                ui.separator();
                let included = app.batch.include.len();
                item_label(
                    ui,
                    format!("已勾选 {included} 台"),
                    if included > 0 { ok } else { warn },
                    "本轮批量将执行的机器数".into(),
                );
                ui.separator();
                let running = app.running.values().filter(|&&n| n > 0).count();
                let queued: usize = app.run_queue.values().map(|q| q.len()).sum();
                let act_color = if running > 0 { ok } else { neutral };
                item_label(
                    ui,
                    format!("运行中 {running} 台 · 队列 {queued} 步"),
                    act_color,
                    "正在执行步骤的机器数；各机器连跑队列中等待的步骤总数".into(),
                );
                ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                    ui.label(
                        egui::RichText::new("失败即停可在页内切换；日志见底部面板 ")
                            .weak()
                            .size(14.0),
                    );
                });
            });
        });
}

fn history_status_bar(app: &mut App, root: &mut egui::Ui) {
    let ok = egui::Color32::from_rgb(70, 180, 100);
    let neutral = egui::Color32::from_rgb(165, 165, 175);
    egui::Panel::bottom("status_bar")
        .exact_size(36.0)
        .resizable(false)
        .show(root, |ui| {
            ui.horizontal(|ui| {
                match app.last_batch.clone() {
                    Some(b) => {
                        let machines = b.steps_by_machine.len();
                        let steps: usize = b.steps_by_machine.values().map(|v| v.len()).sum();
                        let failed = app.history.first_failed_of_batch(b.id).unwrap_or_default();
                        ui.label(
                            egui::RichText::new(format!("最近批次 #{}（{}）", b.id, b.kind))
                                .strong()
                                .size(14.0),
                        );
                        ui.separator();
                        item_label(
                            ui,
                            format!("{machines} 台 · {steps} 步"),
                            neutral,
                            "该批次涉及的机器与步骤总数".into(),
                        );
                        ui.separator();
                        if failed.is_empty() {
                            item_label(ui, "无失败记录".into(), ok, "该批次没有失败机器".into());
                        } else {
                            item_label(
                                ui,
                                format!("失败 {} 台", failed.len()),
                                egui::Color32::from_rgb(230, 90, 90),
                                "可用页内「只重跑失败机器」一键重跑".into(),
                            );
                        }
                    }
                    None => {
                        ui.label(
                            egui::RichText::new("尚无批次记录——执行步骤后逐条入库")
                                .weak()
                                .size(14.0),
                        );
                    }
                }
                ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                    ui.label(
                        egui::RichText::new("点击行可回放归档日志 ")
                            .weak()
                            .size(14.0),
                    );
                });
            });
        });
}

fn script_status_bar(app: &mut App, root: &mut egui::Ui) {
    let neutral = egui::Color32::from_rgb(165, 165, 175);
    egui::Panel::bottom("status_bar")
        .exact_size(36.0)
        .resizable(false)
        .show(root, |ui| {
            ui.horizontal(|ui| {
                ui.label(
                    egui::RichText::new(format!("步骤 {} 个", app.registry.len()))
                        .strong()
                        .size(14.0),
                );
                ui.separator();
                let dir = crate::steps::custom::custom_dir(&app.state.settings);
                item_label(
                    ui,
                    format!("自定义目录: {}", dir.display()),
                    neutral,
                    "exe 旁 scripts/ 目录；同名 .toml 声明参数，可覆盖内嵌脚本".into(),
                );
                ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                    ui.label(
                        egui::RichText::new("改动脚本后点「重新加载注册表」生效 ")
                            .weak()
                            .size(14.0),
                    );
                });
            });
        });
}

fn settings_status_bar(app: &mut App, root: &mut egui::Ui) {
    let ok = egui::Color32::from_rgb(70, 180, 100);
    let warn = egui::Color32::from_rgb(230, 170, 60);
    egui::Panel::bottom("status_bar")
        .exact_size(36.0)
        .resizable(false)
        .show(root, |ui| {
            ui.horizontal(|ui| {
                item_label(
                    ui,
                    format!("配置: {}", app.state_path.display()),
                    egui::Color32::from_rgb(165, 165, 175),
                    "机器/分组/设置落盘位置（state.json）".into(),
                );
                ui.separator();
                if app.settings_dirty {
                    item_label(
                        ui,
                        "有未保存的更改".into(),
                        warn,
                        "点页内「保存」后写入配置文件".into(),
                    );
                } else {
                    item_label(ui, "设置已保存".into(), ok, "草稿与配置文件一致".into());
                }
                ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                    let p = &app.state.patrol;
                    let text = if p.enabled {
                        format!("定时巡检: 每 {} 分钟 ", p.interval_min.max(1))
                    } else {
                        "定时巡检: 关 ".to_string()
                    };
                    ui.label(
                        egui::RichText::new(text)
                            .weak()
                            .size(14.0)
                            .color(if p.enabled { ok } else { egui::Color32::GRAY }),
                    );
                });
            });
        });
}

fn item_label(ui: &mut egui::Ui, text: String, color: egui::Color32, tip: String) {
    ui.label(egui::RichText::new(text).size(14.0).color(color))
        .on_hover_text(tip);
}

/// 机器型页面共用的状态栏：选中机器的探测现状（网卡/源/容器/时间/KVM）。
/// 容器未装、时间未同步、KVM 未装时整项隐藏；详情窗口与资产台账仍展示完整信息
fn machine_probe_bar(app: &mut App, root: &mut egui::Ui) {
    let ok = egui::Color32::from_rgb(70, 180, 100);
    let warn = egui::Color32::from_rgb(230, 170, 60);
    let neutral = egui::Color32::from_rgb(165, 165, 175);
    egui::Panel::bottom("status_bar")
        .exact_size(36.0)
        .resizable(false)
        .show(root, |ui| {
            ui.horizontal(|ui| {
                let Some(mid) = app.selected.clone() else {
                    ui.label(egui::RichText::new("未选择机器").weak().size(14.0));
                    return;
                };
                let Some(m) = app.state.machine(&mid) else { return };
                let Some(p) = &m.probe else {
                    ui.label(
                        egui::RichText::new(format!(
                            "{}：未探测——执行「探测 + 连通性体检」后，此处显示 网卡 / 软件源 / 容器 / 时间 / KVM 现状",
                            m.name
                        ))
                        .weak()
                        .size(14.0),
                    );
                    return;
                };
                ui.label(egui::RichText::new(format!(" {}", m.name)).strong().size(14.0));
                ui.separator();
                let item = |ui: &mut egui::Ui, text: String, color: egui::Color32, tip: String| {
                    ui.label(egui::RichText::new(text).size(14.0).color(color))
                        .on_hover_text(tip);
                };
                // 网卡
                let nic = p.primary_nic_summary();
                if nic.is_empty() {
                    item(ui, "网卡: 未识别".into(), neutral, "未采集到网卡 IPv4 地址".into());
                } else {
                    let all: Vec<String> = p
                        .nics
                        .iter()
                        .map(|n| format!("{} {}", n.iface, n.ipv4))
                        .collect();
                    item(
                        ui,
                        format!("网卡 {nic}"),
                        neutral,
                        format!(
                            "默认路由网卡: {}; 全部网卡: {}",
                            p.primary_iface,
                            all.join("，")
                        ),
                    );
                }
                ui.separator();
                // 软件源
                let mirror_tip = if p.mirror_hosts.is_empty() {
                    "未采集到软件源配置（apt/yum 源文件为空或缺失）".to_string()
                } else {
                    format!("采集到的源域名: {}", p.mirror_hosts.join("，"))
                };
                let mirror_color = match p.mirror_kind.as_str() {
                    "domestic" => ok,
                    "official" => warn,
                    _ => neutral,
                };
                item(ui, p.mirror_summary(), mirror_color, mirror_tip);
                ui.separator();
                // 容器运行时：docker / containerd 任一在装才显示（都未装整项隐藏）
                let container_summary = p.container_summary();
                if !container_summary.is_empty() {
                    let mut container_tip = String::new();
                    if !p.docker_version.is_empty() {
                        container_tip.push_str(&format!("docker: {}\n", p.docker_version));
                    }
                    if !p.containerd_version.is_empty() {
                        container_tip.push_str(&format!("containerd: {}\n", p.containerd_version));
                    }
                    if !p.docker_mirrors.is_empty() {
                        container_tip.push_str(&format!("加速器: {}", p.docker_mirrors.join("，")));
                    }
                    item(ui, container_summary, ok, container_tip);
                    ui.separator();
                }
                // 时间同步（探测段 ---TIME---；etcd/K8s 对时钟敏感）：未同步/未采集不占状态栏
                let time_summary = p.status_bar_time_summary();
                if !time_summary.is_empty() {
                    let mut time_tip = if p.ntp_detail.is_empty() {
                        "未采集到 chrony 状态（未安装 chrony 或 chronyc 不可用）".to_string()
                    } else {
                        p.ntp_detail.clone()
                    };
                    time_tip.push_str("。已同步，无需处理");
                    item(ui, time_summary, ok, time_tip);
                    ui.separator();
                }
                // KVM（与 KVM 页宿主机下拉同口径：qemu 已装 + libvirtd 运行中才算"可用"）；
                // 未装 qemu 时不占状态栏
                let kvm_text = p.status_bar_kvm_summary();
                if !kvm_text.is_empty() {
                    let kvm_good = p.libvirtd == "active";
                    let kvm_tip = format!(
                        "qemu 已安装；/dev/kvm: {}；libvirtd: {}。点击直达「KVM 管理」页（宿主机自动选此机）",
                        if p.kvm_dev { "可用" } else { "不存在（BIOS 未开虚拟化或 kvm 模块未加载）" },
                        if p.libvirtd.is_empty() { "未知" } else { p.libvirtd.as_str() }
                    );
                    let kvm_resp = ui
                        .label(egui::RichText::new(kvm_text).size(14.0).color(if kvm_good { ok } else { warn }))
                        .on_hover_text(kvm_tip);
                    if kvm_resp.clicked() {
                        app.tab = crate::app::Tab::Kvm;
                        // 宿主机下拉只收「qemu 已装 + libvirt 可用」的机器；未装的不抢占当前选择
                        if crate::ui::kvm::is_kvm_host(m)
                            && !app.kvm.probe_failed.contains_key(&mid)
                        {
                            app.kvm.machine_sel = mid.clone();
                        }
                    }
                    if kvm_resp.hovered() {
                        ui.ctx().set_cursor_icon(egui::CursorIcon::PointingHand);
                    }
                }
                // 右侧：探测时间
                ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                    ui.label(
                        egui::RichText::new(format!("探测于 {} ", p.checked_at)).weak().size(14.0),
                    );
                });
            });
        });
}

pub(crate) fn draw_central(app: &mut App, root: &mut egui::Ui) {
    egui::CentralPanel::default().show(root, |ui| match app.tab {
        Tab::Wizard => wizard::render(app, ui),
        Tab::K8sMgmt => k8s_mgmt::render(app, ui),
        Tab::Batch => batch::render(app, ui),
        Tab::Kvm => kvm::render(app, ui),
        Tab::Ops => ops::render(app, ui),
        Tab::Backup => backup::render(app, ui),
        Tab::History => history::render(app, ui),
        Tab::ScriptCenter => scriptcenter::render(app, ui),
        Tab::SettingsPage => settings::render(app, ui),
    });
}

/// 属性窗口正文的字号（比原来的 small 9pt 大一档，与状态栏/日志一致）。
const PROPS_FONT_SIZE: f32 = 14.0;

fn step_status_label(status: StepStatus) -> &'static str {
    match status {
        StepStatus::Pending => "待执行",
        StepStatus::Running => "执行中",
        StepStatus::Ok => "成功",
        StepStatus::Changed => "成功(有变更)",
        StepStatus::Skipped => "跳过",
        StepStatus::Failed => "失败",
        StepStatus::Canceled => "取消",
    }
}

fn k8s_step_label(id: &str) -> &str {
    match id {
        "k8s-node-prep" => "节点准备",
        "init" => "初始化",
        "cni" => "网络插件",
        "join-cp" => "加入控制面",
        "join-worker" => "加入 Worker",
        "reset" => "重置",
        "kops-upgrade-plan" => "升级计划",
        "kops-upgrade-control" => "升级控制面",
        "kops-drain" => "排水",
        "kops-uncordon" => "恢复调度",
        "kops-upgrade-node" => "升级节点",
        "kops-workload-on" => "恢复负载",
        "kops-workload-off" => "暂停负载",
        _ => id,
    }
}

/// 右侧属性窗口（参考 IDE 的属性面板）：展示选中机器的硬件/系统/网络属性。
/// 内容来自探测采集（多为固定不变的属性，随机器持久化，探测一次长期有效），
/// 只读、文本可选中复制，随选中机器切换；机器型页面（向导/K8s管理/KVM/运维/备份）显示。
/// 面板可折叠：折叠后保留一条窄边，点击「◀」或向右拖动边界即可再次展开。
pub(crate) fn props_panel(app: &mut App, root: &mut egui::Ui) {
    if !matches!(
        app.tab,
        Tab::Wizard | Tab::K8sMgmt | Tab::Kvm | Tab::Ops | Tab::Backup
    ) {
        return;
    }
    let Some(mid) = app.selected.clone() else { return };
    let Some(m) = app.state.machine(&mid).cloned() else { return };

    let mut expanded = app.props_expanded;
    let mut expand_clicked = false;
    let mut collapse_clicked = false;
    let collapsed = egui::Panel::right("props_panel_collapsed")
        .resizable(true)
        .exact_size(38.0);
    let full = egui::Panel::right("props_panel")
        .resizable(true)
        .default_size(300.0)
        .min_size(220.0);

    egui::Panel::show_switched(root, &mut expanded, collapsed, full, |ui, is_expanded| {
        if !is_expanded {
            ui.vertical_centered(|ui| {
                if ui.button("◀").on_hover_text("展开属性窗口").clicked() {
                    expand_clicked = true;
                }
                ui.label(egui::RichText::new("属性").size(PROPS_FONT_SIZE));
            });
            return;
        }
        ui.horizontal(|ui| {
            ui.heading("属性");
            ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                if ui.button("▶").on_hover_text("折叠属性窗口").clicked() {
                    collapse_clicked = true;
                }
            });
        });
        ui.separator();
        egui::ScrollArea::vertical().auto_shrink([false, false]).scroll_bar_visibility(egui::scroll_area::ScrollBarVisibility::AlwaysVisible).show(ui, |ui| {
            let section = |ui: &mut egui::Ui, title: &str| {
                ui.label(egui::RichText::new(title).strong().size(PROPS_FONT_SIZE));
                ui.end_row();
            };
            let row = |ui: &mut egui::Ui, k: &str, v: String| {
                if v.is_empty() {
                    return;
                }
                ui.label(egui::RichText::new(k).weak().size(PROPS_FONT_SIZE));
                ui.add(egui::Label::new(egui::RichText::new(v).monospace().size(PROPS_FONT_SIZE)).selectable(true));
                ui.end_row();
            };
            egui::Grid::new("props_grid")
                .num_columns(2)
                .spacing([10.0, 3.0])
                .show(ui, |ui| {
                    // ---- 连接 ----
                    section(ui, "连接");
                    row(ui, "名称", m.name.clone());
                    row(ui, "地址", format!("{}:{}", m.host, m.port));
                    row(ui, "登录用户", m.username.clone());
                    if let Some(gid) = &m.group_id {
                        let gname = app
                            .state
                            .groups
                            .iter()
                            .find(|g| &g.id == gid)
                            .map(|g| g.name.clone())
                            .unwrap_or_else(|| "（已删除）".into());
                        row(ui, "分组", gname);
                    }
                    let conn = if m.conn_fail_at.is_some() {
                        "连接失败"
                    } else if m.health.is_some() {
                        "体检可达"
                    } else {
                        "未体检"
                    };
                    row(ui, "连接状态", conn.into());
                    row(ui, "最近连接失败", m.conn_fail_at.clone().unwrap_or_default());
                    let running = app.running.get(&mid).copied().unwrap_or(0);
                    if running > 0 {
                        row(ui, "运行中作业", running.to_string());
                    }
                    if let Some(h) = &m.health {
                        let reach = if h.direct_ok {
                            "直连可达"
                        } else if h.proxy_ok {
                            "经代理可达"
                        } else {
                            "出网不可达"
                        };
                        let proxy = if h.has_proxy_env { " · 已配代理" } else { "" };
                        row(ui, "出网体检", format!("{reach}{proxy} · {}", h.checked_at));
                    }
                    row(ui, "备注", m.notes.clone());
                    // 跳板链（如 241 → vm2）
                    if let Some(jid) = &m.jump_via {
                        let mut names: Vec<String> = Vec::new();
                        let mut cur = Some(jid.clone());
                        let mut guard = 0;
                        while let Some(id) = cur {
                            guard += 1;
                            if guard > 8 {
                                names.push("…".into());
                                break;
                            }
                            match app.state.machine(&id) {
                                Some(mm) => {
                                    names.push(mm.name.clone());
                                    cur = mm.jump_via.clone();
                                }
                                None => {
                                    names.push("（已删除）".into());
                                    cur = None;
                                }
                            }
                        }
                        row(ui, "跳板链", names.join(" → "));
                    }
                    // ---- 系统 ----
                    if m.distro.is_some() || m.probe.is_some() {
                        section(ui, "系统");
                        if let Some(d) = &m.distro {
                            row(ui, "发行版", d.pretty.clone());
                            row(ui, "架构", d.arch.clone());
                        }
                        if let Some(p) = &m.probe {
                            row(ui, "软件源", p.mirror_summary());
                            row(ui, "时间", p.time_summary());
                            let cs = p.container_summary();
                            row(ui, "容器运行时", if cs.is_empty() { "未使用".into() } else { cs });
                        }
                    }
                    // ---- K8s（集群归属 / 版本 / 网络 / 步骤状态） ----
                    let param = |step: &str, key: &str| -> String {
                        m.params
                            .get(step)
                            .and_then(|p| p.get(key))
                            .cloned()
                            .unwrap_or_default()
                    };
                    let cluster_name = m
                        .cluster_id
                        .as_ref()
                        .and_then(|cid| app.state.clusters.iter().find(|c| &c.id == cid))
                        .map(|c| c.name.clone())
                        .unwrap_or_else(|| {
                            if m.cluster_id.is_some() {
                                "（已删除）".into()
                            } else {
                                String::new()
                            }
                        });
                    let has_k8s = m.cluster_id.is_some()
                        || !matches!(m.role, crate::model::Role::Standalone)
                        || ["k8s", "k8s-node-prep", "init", "cni", "kops-upgrade-control", "kops-upgrade-node"]
                            .iter()
                            .any(|id| m.params.contains_key(*id))
                        || crate::steps::builtin::K8S_MGMT_STEPS
                            .iter()
                            .any(|id| m.step_states.contains_key(*id));
                    if has_k8s {
                        section(ui, "K8s");
                        row(ui, "所属集群", cluster_name);
                        row(ui, "角色", m.role.label().into());
                        row(ui, "K8s 系列", param("k8s", "series"));
                        row(ui, "Node 名", param("k8s-node-prep", "hostname"));
                        row(ui, "Pod CIDR", param("init", "cidr"));
                        row(ui, "CNI", param("cni", "cni"));
                        let upgrade = param("kops-upgrade-control", "series");
                        let upgrade = if upgrade.is_empty() {
                            param("kops-upgrade-node", "series")
                        } else {
                            upgrade
                        };
                        row(ui, "升级系列", upgrade);
                    }
                    let done_steps: Vec<_> = crate::steps::builtin::K8S_MGMT_STEPS
                        .iter()
                        .filter_map(|id| m.step_states.get(*id).map(|st| (*id, st)))
                        .filter(|(_, st)| st.status != StepStatus::Pending)
                        .collect();
                    if !done_steps.is_empty() {
                        section(ui, "K8s 步骤");
                        for (id, st) in done_steps {
                            let value = if st.summary.is_empty() {
                                step_status_label(st.status).to_string()
                            } else {
                                format!("{} · {}", step_status_label(st.status), st.summary)
                            };
                            row(ui, k8s_step_label(id), value);
                        }
                    }
                    // ---- 硬件/内核（探测采集） ----
                    match &m.probe {
                        Some(p) => {
                            section(ui, "硬件");
                            row(ui, "主机名", p.hostname.clone());
                            row(ui, "内核", p.kernel.clone());
                            row(ui, "CPU", p.cpu_summary());
                            row(ui, "内存", p.mem_total_display());
                            for d in &p.disks {
                                row(
                                    ui,
                                    &format!("磁盘 {}", d.name),
                                    if d.model.is_empty() {
                                        d.size.clone()
                                    } else {
                                        format!("{} · {}", d.size, d.model)
                                    },
                                );
                            }
                            // ---- 网络 ----
                            section(ui, "网络");
                            row(ui, "默认路由", p.primary_nic_summary());
                            row(ui, "网关", p.primary_gateway.clone());
                            for n in &p.nics {
                                row(ui, &n.iface, n.ipv4.clone());
                            }
                            // ---- KVM ----
                            section(ui, "KVM");
                            row(ui, "qemu", if p.kvm_installed { "已安装".into() } else { "未安装".into() });
                            row(ui, "/dev/kvm", if p.kvm_dev { "可用".into() } else { "不可用".into() });
                            if !p.libvirtd.is_empty() {
                                row(ui, "libvirtd", p.libvirtd.clone());
                            }
                            if let Some(n) = p.vm_count {
                                row(ui, "虚拟机数", n.to_string());
                            }
                            row(ui, "探测时间", p.checked_at.clone());
                        }
                        None => {
                            ui.label(
                                egui::RichText::new(
                                    "（未探测：执行「探测 + 连通性体检」后，此处显示硬件 / 系统 / 网络属性）",
                                )
                                .weak()
                                .size(PROPS_FONT_SIZE),
                            );
                            ui.end_row();
                        }
                    }
                    // ---- 端口面（sec-ports 盘点；内存缓存，重跑卡片即刷新） ----
                    if let Some(a) = app.port_audit.get(&mid) {
                        let trunc90 = |s: &str| -> String {
                            if s.chars().count() > 90 {
                                format!("{}…", s.chars().take(90).collect::<String>())
                            } else {
                                s.to_string()
                            }
                        };
                        section(ui, "端口面 (sec-ports)");
                        row(ui, "盘点时间", a.at.clone());
                        for e in a.entries.iter().take(200) {
                            let (k, v) = match e.kind.as_str() {
                                "listen" => (
                                    format!("listen {}", e.cols.first().cloned().unwrap_or_default()),
                                    e.cols.get(1..).map(|c| c.join(" · ")).unwrap_or_default(),
                                ),
                                "dnat" => (
                                    "dnat".to_string(),
                                    trunc90(e.cols.first().cloned().unwrap_or_default().as_str()),
                                ),
                                "nodeport" => ("NodePort".to_string(), e.cols.join(" ")),
                                "vm" => (
                                    format!("vm {}", e.cols.first().cloned().unwrap_or_default()),
                                    e.cols.get(1..).map(|c| c.join(" · ")).unwrap_or_default(),
                                ),
                                _ => (e.kind.clone(), e.cols.join(" ")),
                            };
                            row(ui, &k, v);
                        }
                        if a.entries.len() > 200 {
                            ui.label(
                                egui::RichText::new(format!(
                                    "…另有 {} 条，详见作业日志",
                                    a.entries.len() - 200
                                ))
                                .weak()
                                .size(PROPS_FONT_SIZE),
                            );
                            ui.end_row();
                        }
                        row(ui, "刷新", "重跑「端口面盘点 (只读)」卡".into());
                    }
                });
        });
    });
    if expand_clicked {
        expanded = true;
    }
    if collapse_clicked {
        expanded = false;
    }
    app.props_expanded = expanded;
}

// ---------- 对话框 ----------

pub(crate) fn draw_dialogs(app: &mut App, ctx: &egui::Context) {
    machine_edit_dialog(app, ctx);
    confirm_dialog(app, ctx);
    netplan_dialog(app, ctx);
    net_guard_dialog(app, ctx);
    first_config_dialog(app, ctx);
    config_transfer::export_dialog(app, ctx);
    kvm::console_window(app, ctx);
    kvm::clone_dialog(app, ctx);
    kvm::cred_dialog(app, ctx);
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
                        let user_resp =
                            ui.add(egui::TextEdit::singleline(&mut e.username).desired_width(120.0));
                        // 改用户名时自动同步：只有登录用户确实是 root 才算「root 直登」，
                        // 避免改成普通用户后残留勾选，导致需要提权的命令被裸跑
                        if user_resp.changed() {
                            e.is_root = e.username.trim() == "root";
                        }
                        ui.checkbox(&mut e.is_root, "root 直登（免 sudo）")
                            .on_hover_text("仅登录用户就是 root 时勾选；普通用户请勿勾选（sudo 命令会自动喂密码）");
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
                            ui.checkbox(
                                &mut e.remember_password,
                                if crate::secrets::store().available() {
                                    "记住密码（存入系统钥匙串，不写 state.json）"
                                } else {
                                    "记住密码（钥匙串不可用，明文存本地 state.json）"
                                },
                            );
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
                            ui.checkbox(
                                &mut e.remember_password,
                                if crate::secrets::store().available() {
                                    "记住口令（存入系统钥匙串，不写 state.json）"
                                } else {
                                    "记住口令（钥匙串不可用，明文存本地 state.json）"
                                },
                            );
                        }
                    });
                    ui.end_row();

                    // K8s 角色：只影响 K8s 步骤的显示与 join 编排，随时可改
                    ui.label("K8s 角色");
                    ui.vertical(|ui| {
                        ui.horizontal(|ui| {
                            ui.radio_value(&mut e.role, crate::model::Role::ControlPlane, "控制面");
                            ui.radio_value(&mut e.role, crate::model::Role::Worker, "Worker");
                            ui.radio_value(&mut e.role, crate::model::Role::Standalone, "独立");
                        });
                        ui.label(
                            egui::RichText::new(
                                "只影响 K8s 步骤的显示与 join 编排；不装 K8s 保持「独立」即可，以后在编辑或批量页随时可改，不影响已勾选的步骤",
                            )
                            .weak()
                            .small(),
                        );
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

                    ui.label("K8s 集群");
                    ui.horizontal(|ui| {
                        ui.radio_value(&mut e.cluster_idx, -1, "不入集群");
                        let clusters = app.state.clusters.clone();
                        for (i, c) in clusters.iter().enumerate() {
                            ui.radio_value(&mut e.cluster_idx, i as i32, c.name.as_str());
                        }
                        if ui.small_button("+ 新集群").clicked() {
                            let n = app.state.clusters.len() + 1;
                            app.state.clusters.push(crate::model::Cluster {
                                id: uuid::Uuid::new_v4().to_string(),
                                name: format!("集群{n}"),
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
                                .cloned()
                                .collect();
                            crate::ui::machine_combo::machine_combo(
                                ui,
                                "jump_via_combo",
                                &others,
                                &mut e.jump_via,
                            );
                        });
                        ui.label(
                            egui::RichText::new(
                                "NAT 段 VM 等不可直达的机器经此机器跳转。按层级缩进显示，选上级机器作跳板。\
                                支持跳板链：vm2 的跳板选 241、x1 的跳板选 vm2，连接时自动逐跳串联\
                                （等价 ssh -J 241,vm2 目标机，各跳用各自账号）",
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
        if let Err(msg) = apply_machine_edit(app, &mut e) {
            app.toast(msg);
            app.machine_edit = Some(e); // 校验失败：窗口保持打开，保留已输入内容
        }
    } else {
        app.machine_edit = Some(e);
    }
}

/// 校验并应用机器表单；失败返回提示，窗口不关闭
fn apply_machine_edit(app: &mut App, e: &mut MachineEdit) -> Result<(), String> {
    e.host = e.host.trim().to_string();
    e.username = e.username.trim().to_string();
    if e.host.is_empty() {
        return Err("主机地址不能为空（IP 或域名）".into());
    }
    if e.name.trim().is_empty() {
        e.name = e.host.clone(); // 名称缺省用主机地址
    }
    if e.username.is_empty() {
        e.username = "root".into();
    }
    if e.is_root && e.username.trim() != "root" {
        return Err(format!(
            "登录用户是「{}」却勾选了「root 直登」：两者矛盾，需要提权的命令会被裸跑失败。请取消勾选，或确认登录用户确实是 root",
            e.username.trim()
        ));
    }
    let port: u16 = e
        .port
        .trim()
        .parse()
        .map_err(|_| format!("端口不是有效数字: {}", e.port.trim()))?;
    if port == 0 {
        return Err("端口不能为 0".into());
    }
    match e.auth_kind {
        0 => {
            if e.password.is_empty() {
                return Err("密码为空：请输入密码，或改用私钥认证".into());
            }
        }
        _ => {
            if e.key_path.trim().is_empty() {
                return Err("私钥文件路径为空：请选择私钥文件，或改用密码认证".into());
            }
        }
    }
    apply_machine_edit_inner(app, e, port);
    Ok(())
}

fn apply_machine_edit_inner(app: &mut App, e: &MachineEdit, port: u16) {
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
    let cluster_id = if e.cluster_idx >= 0 && (e.cluster_idx as usize) < app.state.clusters.len() {
        Some(app.state.clusters[e.cluster_idx as usize].id.clone())
    } else {
        None
    };

    match &e.id {
        Some(id) => {
            if let Some(m) = app.state.machine_mut(id) {
                m.name = e.name.clone();
                m.host = e.host.clone();
                m.port = port;
                m.username = e.username.clone();
                m.auth = auth;
                m.is_root = e.is_root;
                m.role = e.role;
                m.group_id = group_id;
                m.cluster_id = cluster_id;
                m.jump_via = if e.jump_via.is_empty() { None } else { Some(e.jump_via.clone()) };
                m.remember_password = e.remember_password;
                m.notes = e.notes.clone();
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
            m.cluster_id = cluster_id;
            m.jump_via = if e.jump_via.is_empty() { None } else { Some(e.jump_via.clone()) };
            m.remember_password = e.remember_password;
            m.notes = e.notes.clone();
            let reg = app.registry.clone();
            crate::steps::apply_default_steps(&mut m, &reg, &app.state.settings);
            app.selected = Some(m.id.clone());
            app.state.machines.push(m);
        }
    }
    app.mark_dirty();
}

fn confirm_dialog(app: &mut App, ctx: &egui::Context) {
    let Some(mut dlg) = app.confirm.take() else { return };
    // S3 二次口令确认门（同会话、同密钥的轻量档）：预取该机器记住的口令快照，逐帧判定 gate_ok
    let (has_gate, stored, gate_ok) = match &dlg.gate {
        Some(crate::app::ConfirmGate::MachinePassword(mid)) => {
            let stored = app
                .state
                .machine(&mid)
                .and_then(|m| m.login_password())
                .unwrap_or("")
                .to_string();
            let ok = if stored.is_empty() {
                // 机器没存口令：退化为「输入任意 ≥6 字符」（人工在场确认）
                dlg.gate_input.chars().count() >= 6
            } else {
                dlg.gate_input == stored
            };
            (true, stored, ok)
        }
        None => (false, String::new(), true),
    };
    let mut open = true;
    let mut yes = false;
    let mut cancel = false;
    egui::Window::new(dlg.title.clone())
        .open(&mut open)
        .resizable(false)
        .collapsible(false)
        .show(ctx, |ui| {
            ui.label(dlg.body.clone());
            if has_gate {
                ui.separator();
                ui.horizontal(|ui| {
                    ui.label("二次口令确认：");
                    let hint = if stored.is_empty() {
                        "机器未保存登录口令：输入任意 6 位以上内容确认"
                    } else {
                        "再输一遍该机器的登录口令"
                    };
                    ui.add(
                        egui::TextEdit::singleline(&mut dlg.gate_input)
                            .password(true)
                            .hint_text(hint)
                            .desired_width(220.0),
                    );
                });
            }
            ui.separator();
            ui.horizontal(|ui| {
                if ui
                    .add_enabled(
                        gate_ok,
                        egui::Button::new(egui::RichText::new(dlg.yes_label.as_str()).strong()),
                    )
                    .clicked()
                {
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
            let jump_parent = app
                .state
                .machine(&id)
                .and_then(|m| m.jump_via.clone());
            let deleted_name = app
                .state
                .machine(&id)
                .map(|m| m.name.clone())
                .unwrap_or_default();
            app.state.machines.retain(|m| m.id != id);
            if let Some(parent) = &jump_parent {
                app.state
                    .vm_created_creds
                    .retain(|c| !(c.host_machine_id == *parent && c.vm_name == deleted_name));
            }
            app.run_queue.remove(&id);
            app.logs.remove(&id);
            app.running.remove(&id);
            app.kvm.tree_expanded.remove(&id);
            app.kvm.probe_failed.remove(&id);
            app.kvm.inventory.remove(&id);
            app.kvm.inventory_at.remove(&id);
            app.kvm.storage.remove(&id);
            app.kvm.bridges.remove(&id);
            if app.selected.as_deref() == Some(id.as_str()) {
                app.selected = jump_parent
                    .clone()
                    .filter(|p| app.state.machine(p).is_some())
                    .or_else(|| app.state.machines.first().map(|m| m.id.clone()));
                app.log_view_machine = app.selected.clone();
                crate::ui::kvm::sync_host_from_selected(app);
            } else if app.log_view_machine.as_deref() == Some(id.as_str()) {
                app.log_view_machine = app.selected.clone();
            }
            if app
                .kvm
                .console
                .as_ref()
                .is_some_and(|c| c.machine_id == id)
            {
                app.kvm.console = None;
            }
            let pool = app.pool.clone();
            app.jobs.spawn_future(async move { pool.drop_machine(&id).await });
            app.mark_dirty();
            app.toast("机器已从列表移除（不影响远程机器）");
        }
        ConfirmAction::CleanupStaleVmMachines(host_id) => {
            let removed = crate::ui::kvm::cleanup_stale_vm_machines(app, &host_id);
            if removed.is_empty() {
                app.toast("没有需要清理的失效登记");
            } else {
                let msg = format!("已清理失效 VM 登记：{}", removed.join("、"));
                app.toast(msg.clone());
                app.push_log(&host_id, &format!("[ok] {msg}\n"));
            }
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
        ConfirmAction::RunRawCmd { machine_id, title, command, tag } => {
            crate::ui::ops::run_ops_cmd(app, &machine_id, &title, &command, &tag, 300);
        }
        ConfirmAction::Reboot { machine_id } => {
            // 确认框非模态：开框后可能需要重查有无作业启动（patrol/采样），
            // 分发时再看一眼，避免重启打断刚启动的根操作。
            let running = app.running.get(&machine_id).copied().unwrap_or(0);
            if !crate::ui::machines::reboot_allowed(running) {
                app.toast("该机器有作业在跑，等结束再重启");
                return;
            }
            let title = app
                .state
                .machine(&machine_id)
                .map(|m| format!("重启 {}", m.name))
                .unwrap_or_else(|| "重启机器".into());
            let command = crate::ui::machines::reboot_command();
            crate::ui::ops::run_ops_cmd(app, &machine_id, &title, &command, "ops-reboot", 300);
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
                if ui.button(egui::RichText::new("√ 接受新配置（发送回车）").strong()).clicked() {
                    accept = true;
                }
                if ui.button(egui::RichText::new("← 立即回滚（发送 Ctrl+C）")).clicked() {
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

/// 改网络的步骤的"确认或回滚"窗口（状态机见 netguard.rs）。
/// 通常不需要人操作: GUI 自己用新连接确认，连不上就等宿主机自动回滚。
/// 窗口把进度摆出来，并留两个手动出口——连不上时「重试」、看着不对劲时「立即回滚」
fn net_guard_dialog(app: &mut App, ctx: &egui::Context) {
    let now = std::time::Instant::now();
    // 先把要显示的抄出来，渲染时不再借用 App
    struct Row {
        mid: String,
        name: String,
        step: String,
        status: String,
        left: u64,
        seconds: u64,
        last_error: String,
        busy: bool,
        done: bool,
    }
    let rows: Vec<Row> = app
        .net_guards
        .iter()
        .map(|(mid, g)| Row {
            mid: mid.clone(),
            name: app
                .state
                .machine(mid)
                .map(|m| m.name.clone())
                .unwrap_or_else(|| mid.clone()),
            step: g.step_title.clone(),
            status: g.status(now),
            left: g.left(now),
            seconds: g.seconds,
            last_error: g.last_error.clone(),
            busy: g.confirm_job.is_some(),
            done: g.result.is_some(),
        })
        .collect();
    let mut retry: Vec<String> = Vec::new();
    let mut rollback: Vec<String> = Vec::new();
    for r in &rows {
        egui::Window::new(format!("! 网络变更待确认：{}", r.name))
            .id(egui::Id::unique(("net-guard", r.mid.clone())))
            .collapsible(false)
            .resizable(false)
            .show(ctx, |ui| {
                ui.label(format!("步骤「{}」改了这台机器的网络。", r.step));
                ui.label(&r.status);
                let frac = 1.0 - (r.left as f32 / r.seconds.max(1) as f32);
                ui.add(egui::ProgressBar::new(frac.clamp(0.0, 1.0)).show_percentage());
                if !r.last_error.is_empty() && !r.done {
                    ui.label(
                        egui::RichText::new(format!("最近一次：{}", r.last_error))
                            .color(egui::Color32::from_rgb(240, 190, 90)),
                    );
                }
                ui.label(
                    egui::RichText::new(
                        "宿主机上的自动回滚倒计时：到点还没有确认，就还原成变更前的配置。\
                         平时不用管——连得上会自动确认",
                    )
                    .weak()
                    .small(),
                );
                ui.horizontal(|ui| {
                    if ui
                        .add_enabled(!r.busy && !r.done, egui::Button::new("重试"))
                        .on_hover_text("立刻再试一次连接（默认隔几秒自动重试）")
                        .clicked()
                    {
                        retry.push(r.mid.clone());
                    }
                    if ui
                        .add_enabled(!r.done, egui::Button::new(egui::RichText::new("立即回滚").color(egui::Color32::from_rgb(235, 95, 95))))
                        .on_hover_text("不等倒计时，现在就还原成变更前的配置")
                        .clicked()
                    {
                        rollback.push(r.mid.clone());
                    }
                });
            });
    }
    for mid in retry {
        if let Some(g) = app.net_guards.get_mut(&mid) {
            g.retry_now(now);
            app.toast("马上重试连接");
        }
    }
    for mid in rollback {
        if let Some(g) = app.net_guards.get_mut(&mid) {
            g.request_rollback(now);
            app.push_log(&mid, "[warn] 用户要求立即回滚这次网络变更\n");
        }
    }
}

/// 首配命令全文：U盘挂载段 + 通用静态 IP 段。
/// 用途：GUI 与目标机无网络路径，命令经 U 盘带到目标机——
/// 装完系统插 U 盘，按生成文本里的顺序 lsblk → 挂载到 /mnt/usb → cd 过去 → 配静态 IP。
/// 静态 IP 段是通用版：首配时机上不知道目标机是什么系统，
/// 脚本在目标机上自检——有 netplan 走 Ubuntu、有 nmcli 走 RHEL 系/桌面版、
/// 有 /etc/debian_version 走 Debian 的 interfaces。
/// 显示与「复制命令」共用这一个构造，保证两处永远一致。
fn first_config_cmd(fc: &FirstConfig) -> String {
    let iface = if fc.iface.trim().is_empty() { "<网卡>" } else { fc.iface.trim() };
    let ip = if fc.ip.trim().is_empty() { "<IP/前缀>" } else { fc.ip.trim() };
    let gw = if fc.gw.trim().is_empty() { "<网关>" } else { fc.gw.trim() };
    let dns = if fc.dns.trim().is_empty() { "223.5.5.5,114.114.114.114" } else { fc.dns.trim() };
    let lines = vec![
        "# ---- U盘段：本命令先拷进U盘；目标机插U盘后逐行执行 ----".to_string(),
        "lsblk                                  # 找U盘分区：按容量认，一般是 sdb1".into(),
        "sudo mkdir -p /mnt/usb".into(),
        "sudo mount /dev/sdX1 /mnt/usb          # sdX1 换成上一步 lsblk 看到的U盘分区".into(),
        "cd /mnt/usb".into(),
        "# ---- 静态 IP 首配（通用版，自动适配系统）：可整段粘贴控制台，或存成 .sh 放 U 盘执行 ----".into(),
        format!("IFACE=\"{iface}\""),
        format!("IPADDR=\"{ip}\""),
        format!("GW=\"{gw}\""),
        format!("DNS=\"{dns}\""),
        String::new(),
        "if command -v netplan >/dev/null 2>&1; then".into(),
        "    echo \"== Ubuntu 系：netplan ==\"".into(),
        "    sudo tee /etc/netplan/99-console-static.yaml >/dev/null <<EOF".into(),
        "network:".into(),
        "  version: 2".into(),
        "  ethernets:".into(),
        "    $IFACE:".into(),
        "      dhcp4: false".into(),
        "      addresses: [$IPADDR]".into(),
        "      routes:".into(),
        "        - to: default".into(),
        "          via: $GW".into(),
        "      nameservers:".into(),
        "        addresses: [$DNS]".into(),
        "EOF".into(),
        "    sudo chmod 600 /etc/netplan/99-console-static.yaml".into(),
        "    sudo netplan apply".into(),
        "elif command -v nmcli >/dev/null 2>&1; then".into(),
        "    echo \"== RHEL 系 / 桌面版：NetworkManager ==\"".into(),
        // 幂等：已有同名连接则改配置，没有则新建
        "    sudo nmcli con add type ethernet ifname \"$IFACE\" con-name \"static-$IFACE\" \\".into(),
        "        ipv4.method manual ipv4.addresses \"$IPADDR\" ipv4.gateway \"$GW\" ipv4.dns \"$DNS\" \\".into(),
        "        || sudo nmcli con mod \"static-$IFACE\" ipv4.method manual ipv4.addresses \"$IPADDR\" ipv4.gateway \"$GW\" ipv4.dns \"$DNS\"".into(),
        "    sudo nmcli con up \"static-$IFACE\"".into(),
        "elif [ -f /etc/debian_version ]; then".into(),
        "    echo \"== Debian 系：/etc/network/interfaces ==\"".into(),
        "    sudo sh -c \"cat >> /etc/network/interfaces\" <<EOF".into(),
        String::new(),
        "auto $IFACE".into(),
        "iface $IFACE inet static".into(),
        "    address $IPADDR".into(),
        "    gateway $GW".into(),
        "EOF".into(),
        // Debian 的 dns-nameservers 依赖 resolvconf，不装就直接写 resolv.conf
        "    for d in $(echo \"$DNS\" | tr ',' ' '); do".into(),
        "        echo \"nameserver $d\" | sudo tee -a /etc/resolv.conf >/dev/null".into(),
        "    done".into(),
        "    sudo ifdown \"$IFACE\" 2>/dev/null".into(),
        "    sudo ifup \"$IFACE\"".into(),
        "else".into(),
        "    echo '!! 未识别的系统：没有 netplan / nmcli / debian 标记，请手动配置静态 IP'".into(),
        "fi".into(),
        String::new(),
        "echo \"== 结果核对 ==\"".into(),
        "ip -4 addr show \"$IFACE\" 2>/dev/null || ip -4 addr show".into(),
    ];
    lines.join("\n")
}

fn first_config_dialog(app: &mut App, ctx: &egui::Context) {
    let Some(mut fc) = app.first_cfg.take() else { return };
    let mut open = true;
    let mut copy = false;
    egui::Window::new("首配命令生成器（无 DHCP 的隔离内网）")
        .open(&mut open)
        .resizable(true)
        .show(ctx, |ui| {
            ui.label("GUI 需要机器 SSH 可达。新机器有 DHCP 时先用租约 IP 连接即可；完全隔离时在本页填好参数，\
            把生成的命令拷进U盘带到目标机执行（文本自带 U 盘挂载步骤），或直接拿到物理控制台粘贴。\
            命令是通用的：不知道目标机是什么系统也没关系，脚本会在目标机上自检，\
            自动走 Ubuntu(netplan) / RHEL 系(nmcli) / Debian(interfaces) 之一。");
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
            let cmd = first_config_cmd(&fc);
            ui.separator();
            // 复制按钮放在文本框上方——命令很长，文本框限制高度后按钮也不会被顶出窗口
            ui.horizontal(|ui| {
                if ui.button(egui::RichText::new("复制命令").strong()).clicked() {
                    copy = true;
                }
                ui.label(
                    egui::RichText::new("执行后用新 IP 添加机器即可接管")
                        .weak()
                        .small(),
                );
            });
            // 固定高度 + 内部滚动：全文较长，必须套 ScrollArea 限高
            egui::ScrollArea::vertical().max_height(240.0).show(ui, |ui| {
                crate::ui::highlight::code_preview(ui, &cmd, ui.available_width());
            });
        });
    if !open {
        return; // 丢弃
    }
    if copy {
        ctx.copy_text(first_config_cmd(&fc));
    }
    app.first_cfg = Some(fc);
}

/// 从提示文案推断强调色（左侧色条 + 图标）
fn toast_accent(msg: &str) -> egui::Color32 {
    let l = msg.to_ascii_lowercase();
    if l.contains("error") || l.contains("失败") || l.contains("异常") {
        egui::Color32::from_rgb(240, 100, 100)
    } else if l.contains("warn") || l.contains("警告") || l.contains("未") {
        egui::Color32::from_rgb(240, 185, 80)
    } else if l.contains("ok") || l.contains("成功") || l.contains("完成") || l.contains("已") {
        egui::Color32::from_rgb(100, 210, 130)
    } else {
        egui::Color32::from_rgb(120, 180, 250)
    }
}

pub(crate) fn draw_toasts(app: &mut App, ctx: &egui::Context) {
    let msgs: Vec<String> = app.toasts.iter().map(|(_, m)| m.clone()).collect();
    // 每条 toast 的唯一标识（用索引定位；同一帧只 showing 一次，稳定）
    let keys: Vec<usize> = (0..msgs.len()).collect();
    let mut to_close: Vec<usize> = Vec::new();
    #[allow(deprecated)] // Area::new 需要 Id；固定锚点区域用稳定 id 更合适
    let toast_area_id = egui::Id::new("toasts");
    // 锚在日志面板上沿的右下角（底部提示不遮挡顶部工具栏/机器头）；
    // 面板位置未知时退回屏幕右下角
    let bottom_y = app
        .log_panel_rect
        .map(|r| r.top() - 8.0 - r.bottom())
        .unwrap_or(-12.0);
    egui::Area::new(toast_area_id)
        .anchor(egui::Align2::RIGHT_BOTTOM, [-14.0, bottom_y])
        .show(ctx, |ui| {
            // 由下往上绘制（最新的在最下面），倒序遍历
            for &idx in keys.iter().rev() {
                let msg = &msgs[idx];
                let accent = toast_accent(msg);
                let mut card = egui::Frame::new()
                    .fill(egui::Color32::from_rgba_unmultiplied(38, 42, 50, 240))
                    .corner_radius(egui::CornerRadius::same(8))
                    .stroke(egui::Stroke::new(1.0, egui::Color32::from_rgba_unmultiplied(255, 255, 255, 22)))
                    .inner_margin(egui::Margin {
                        left: 12,
                        right: 8,
                        top: 9,
                        bottom: 9,
                    })
                    .shadow(egui::Shadow {
                        offset: [0, 3],
                        blur: 8,
                        spread: 0,
                        color: egui::Color32::from_rgba_unmultiplied(0, 0, 0, 90),
                    });
                card.outer_margin = egui::Margin::symmetric(0, 3);
                card.show(ui, |ui| {
                    ui.horizontal(|ui| {
                        // 左侧强调色竖条
                        let (rect, _) = ui.allocate_exact_size(
                            egui::vec2(3.0, 18.0),
                            egui::Sense::hover(),
                        );
                        ui.painter().rect_filled(rect, egui::CornerRadius::same(2), accent);
                        ui.add_space(6.0);
                        // 文案：禁止换行，让卡片按文本自然宽度展开
                        ui.add(
                            egui::Label::new(
                                egui::RichText::new(msg)
                                    .size(13.5)
                                    .color(egui::Color32::from_rgb(235, 235, 240)),
                            )
                            .wrap_mode(egui::TextWrapMode::Extend),
                        );
                        ui.add_space(6.0);
                        // 关闭按钮 ×
                        let btn = ui.small_button("×").on_hover_text("关闭此提示");
                        if btn.clicked() {
                            to_close.push(idx);
                        }
                    });
                });
            }
        });
    if !to_close.is_empty() {
        app.toasts = app
            .toasts
            .iter()
            .enumerate()
            .filter(|(i, _)| !to_close.contains(i))
            .map(|(_, v)| v.clone())
            .collect();
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn sample_fc() -> FirstConfig {
        FirstConfig {
            iface: "enp2s0".into(),
            ip: "192.168.1.100/24".into(),
            gw: "192.168.1.1".into(),
            dns: String::new(), // 空 → 默认 DNS 兜底
        }
    }

    #[test]
    fn first_config_cmd_usb_and_universal() {
        let cmd = first_config_cmd(&sample_fc());
        // U盘段四步齐全且有序：lsblk → mkdir → mount → cd
        let ls = cmd.find("lsblk").expect("缺 lsblk");
        let mkdir = cmd.find("mkdir -p /mnt/usb").expect("缺挂载点");
        let mount = cmd.find("mount /dev/sdX1 /mnt/usb").expect("缺 mount");
        let cd = cmd.find("cd /mnt/usb").expect("缺 cd");
        assert!(ls < mkdir && mkdir < mount && mount < cd);
        // 参数落位在脚本头部的变量区（分支引用变量，改一处全生效）
        assert!(cmd.contains("IFACE=\"enp2s0\""));
        assert!(cmd.contains("IPADDR=\"192.168.1.100/24\""));
        assert!(cmd.contains("GW=\"192.168.1.1\""));
        assert!(cmd.contains("DNS=\"223.5.5.5,114.114.114.114\""));
        // 三个系统分支齐全，且判定顺序 netplan → nmcli → debian
        let netplan = cmd.find("command -v netplan").expect("缺 netplan 分支");
        let nmcli = cmd.find("command -v nmcli").expect("缺 nmcli 分支");
        let debian = cmd.find("/etc/debian_version").expect("缺 Debian 分支");
        assert!(netplan < nmcli && nmcli < debian);
        assert!(cmd.contains("sudo netplan apply"));
        assert!(cmd.contains("nmcli con add type ethernet"));
        assert!(cmd.contains("cat >> /etc/network/interfaces"));
        // heredoc 结构保持：netplan yaml 与 debian 追加段各自有起止
        assert!(cmd.contains("<<EOF\nnetwork:"));
        assert!(cmd.contains("\nauto $IFACE"));
        // 空字段回退占位符（提示操作者必须替换）
        let mut fc = sample_fc();
        fc.iface = "  ".into();
        assert!(first_config_cmd(&fc).contains("IFACE=\"<网卡>\""));
    }
}
