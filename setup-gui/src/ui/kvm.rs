//! KVM 管理页（Ubuntu 宿主机）。
//!
//! 除脚本封装的动作外，本页内置「虚拟机清单」：
//! 组合 virsh list --all --name / domstate / domifaddr / 磁盘文件大小 拉取
//! 名称|状态|IP|MAC|磁盘，外加宿主存储余量一行；行按钮下发
//! 启动/关机/控制台/快照/克隆/删除（删除可选先打快照，仍走红色确认）。
//! 串行控制台 = virsh console 经既有 PTY 作业系统（任务历史/取消白送）。

use crate::app::App;
use std::collections::BTreeMap;

#[derive(Default)]
pub struct KvmState {
    pub machine_sel: String,
    /// machine_id -> 虚拟机清单
    pub inventory: BTreeMap<String, Vec<VmInfo>>,
    /// machine_id -> 清单最近一次拉取时间（unix 秒；侧栏树懒刷新用）
    pub inventory_at: BTreeMap<String, i64>,
    /// machine_id -> 宿主镜像目录存储行（df -h）
    pub storage: BTreeMap<String, String>,
    pub inventory_loading: bool,
    /// 侧栏机器树里展开的宿主机（machine_id）
    pub tree_expanded: std::collections::BTreeSet<String>,
    /// 串行控制台会话（同一时间一个）
    pub console: Option<ConsoleSession>,
    /// 克隆对话框（machine_id, 源 VM, 目标名草稿）
    pub clone_dlg: Option<CloneDialog>,
    /// 删除 VM 前先自动打快照
    pub snap_before_destroy: bool,
}

#[derive(Clone, Debug)]
pub struct VmInfo {
    pub name: String,
    pub state: String,
    pub ip: String,
    pub mac: String,
    /// 磁盘文件占用（ls -lh 的可读大小；N/A = 没找到约定路径的 qcow2）
    pub disk: String,
}

/// 串行控制台会话（virsh console 经 PTY）
pub struct ConsoleSession {
    #[allow(dead_code)] // 会话归属（控制台关闭时按机器推送提示等后续功能用）
    pub machine_id: String,
    pub machine_name: String,
    pub vm: String,
    pub job_id: u64,
    /// 连续终端缓冲（保留 ANSI，渲染端解释颜色）
    pub term: crate::app::TermBuf,
    pub input: String,
    /// 登录密码输入掩码（串口登录输密码时打开，避免明文留在输入框）
    pub pwd_mode: bool,
}

pub struct CloneDialog {
    pub machine_id: String,
    pub vm: String,
    pub dst: String,
}

/// 清单组合命令：每台 VM 一行 `名称|状态|IP|MAC|磁盘`，末尾 ---STORAGE--- 存储行
pub const VM_INVENTORY_CMD: &str = r#"echo '---VMINV---'; for vm in $(virsh list --all --name 2>/dev/null | grep -v '^$'); do state=$(virsh domstate "$vm" 2>/dev/null); line=$(virsh domifaddr "$vm" 2>/dev/null | awk '/ipv4/ {print $2, $4; exit}'); mac=$(echo $line | awk '{print $1}'); ip=$(echo $line | awk '{print $2}'); disk=$(ls -lh /var/lib/libvirt/images/$vm.qcow2 2>/dev/null | awk '{print $5}'); echo "$vm|$state|$ip|$mac|${disk:-N/A}"; done; echo '---STORAGE---'; df -h /var/lib/libvirt/images 2>/dev/null | tail -1"#;

pub fn parse_inventory(out: &str) -> Vec<VmInfo> {
    let body = out.split("---VMINV---").nth(1).unwrap_or("");
    let body = body.split("---STORAGE---").next().unwrap_or(body);
    let mut vms = Vec::new();
    for line in body.lines() {
        let t = line.trim();
        if t.is_empty() || t.contains("未识别") {
            continue;
        }
        let parts: Vec<&str> = t.split('|').collect();
        if parts.len() >= 2 && !parts[0].is_empty() {
            vms.push(VmInfo {
                name: parts[0].trim().to_string(),
                state: parts.get(1).map(|s| s.trim().to_string()).unwrap_or_default(),
                ip: parts.get(2).map(|s| s.trim().to_string()).unwrap_or_default(),
                mac: parts.get(3).map(|s| s.trim().to_string()).unwrap_or_default(),
                disk: parts.get(4).map(|s| s.trim().to_string()).unwrap_or_default(),
            });
        }
    }
    vms
}

/// 解析 ---STORAGE--- 后的 df 行（宿主镜像目录余量）
pub fn parse_storage(out: &str) -> String {
    let body = out.split("---STORAGE---").nth(1).unwrap_or("");
    body.lines()
        .map(str::trim)
        .find(|l| !l.is_empty())
        .unwrap_or("")
        .to_string()
}

/// 下发清单刷新作业
pub fn refresh_inventory(app: &mut App, machine_id: &str) {
    let Some(m) = app.state.machine(machine_id).cloned() else { return };
    let use_sudo = !m.is_root;
    let cmd = crate::steps::schema::wrap_final(VM_INVENTORY_CMD, use_sudo, false);
    let mut stdin_data = String::new();
    if use_sudo {
        if let Some(pw) = m.login_password() {
            if !pw.is_empty() {
                stdin_data.push_str(pw);
                stdin_data.push('\n');
            }
        }
    }
    let req = crate::ssh::ExecRequest {
        command: cmd,
        stdin_data,
        pty: false,
        timeout: std::time::Duration::from_secs(60),
        no_output_watchdog: None,
        cancel: None,
    };
    app.kvm.inventory_loading = true;
    app.spawn_raw(m, "刷新虚拟机清单".into(), "kvm-inventory".into(), req, vec![]);
}

/// 打开某 VM 的串行控制台（virsh console，PTY 交互；Ctrl+] 或「断开」退出）
pub(crate) fn open_console(app: &mut App, machine_id: &str, vm: &str) {
    if app.kvm.console.is_some() {
        app.toast("已有控制台会话，请先断开它");
        return;
    }
    let Some(m) = app.state.machine(machine_id).cloned() else { return };
    let machine_name = m.name.clone();
    let use_sudo = !m.is_root;
    let inner = format!("virsh console {}", crate::util::shell_quote(vm));
    let cmd = crate::steps::schema::wrap_final(&inner, use_sudo, false);
    let mut stdin_data = String::new();
    if use_sudo {
        if let Some(pw) = m.login_password() {
            if !pw.is_empty() {
                stdin_data.push_str(pw);
                stdin_data.push('\n');
            }
        }
    }
    let req = crate::ssh::ExecRequest {
        command: cmd,
        stdin_data,
        pty: true,
        // 控制台是长会话：24h 总超时、不看门狗（空闲不动手）
        timeout: std::time::Duration::from_secs(24 * 3600),
        no_output_watchdog: None,
        cancel: None,
    };
    let title = format!("串行控制台 {vm}");
    let job_id = app.spawn_raw(
        m,
        title,
        format!("kvm-console:{vm}"),
        req,
        vec![],
    );
    app.kvm.console = Some(ConsoleSession {
        machine_id: machine_id.to_string(),
        machine_name,
        vm: vm.to_string(),
        job_id,
        term: crate::app::TermBuf::with_cap(512 * 1024),
        input: String::new(),
        pwd_mode: false,
    });
    app.toast(format!("控制台已连接 {vm}（Ctrl+] 或断开按钮退出）"));
}

/// 给某步骤的参数表写入一个值
pub(crate) fn set_step_param(app: &mut App, machine_id: &str, step_id: &str, key: &str, value: &str) {
    if let Some(m) = app.state.machine_mut(machine_id) {
        m.params
            .entry(step_id.to_string())
            .or_default()
            .insert(key.to_string(), value.to_string());
    }
    app.mark_dirty();
}

pub(crate) fn render(app: &mut App, ui: &mut egui::Ui) {
    // 机器选择（优先 Ubuntu）
    ui.horizontal(|ui| {
        ui.label("宿主机：");
        let ubuntu: Vec<_> = app
            .state
            .machines
            .iter()
            .filter(|m| m.distro.as_ref().map(|d| d.id == "ubuntu").unwrap_or(false))
            .map(|m| (m.id.clone(), m.name.clone()))
            .collect();
        if app.kvm.machine_sel.is_empty() {
            app.kvm.machine_sel = ubuntu.first().map(|(id, _)| id.clone()).unwrap_or_default();
        }
        if ubuntu.is_empty() {
            ui.label(egui::RichText::new("（没有已探测为 Ubuntu 的机器；先在向导里跑「探测」）").weak());
            return;
        }
        egui::ComboBox::from_id_salt("kvm_machine")
            .selected_text(
                ubuntu
                    .iter()
                    .find(|(id, _)| *id == app.kvm.machine_sel)
                    .map(|(_, n)| n.as_str())
                    .unwrap_or("选择…"),
            )
            .show_ui(ui, |ui| {
                for (id, name) in &ubuntu {
                    ui.selectable_value(&mut app.kvm.machine_sel, id.clone(), name);
                }
            });
        if ui.small_button("硬件检查").clicked() {
            let mid = app.kvm.machine_sel.clone();
            app.launch_step(&mid, "kvm-check");
        }
        if ui.small_button("os-variant 列表").clicked() {
            let mid = app.kvm.machine_sel.clone();
            app.launch_step(&mid, "kvm-oslist");
        }
        ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
            ui.checkbox(&mut app.kvm.snap_before_destroy, "删除 VM 前先打快照");
        });
    });
    ui.separator();

    let machine_sel = app.kvm.machine_sel.clone();

    // KVM 操作完成后自动刷新清单（等该机器作业清零）
    if app.kvm_refresh_after {
        let busy = app.running.get(&machine_sel).copied().unwrap_or(0) > 0
            || app.kvm.inventory_loading;
        if !busy {
            app.kvm_refresh_after = false;
            refresh_inventory(app, &machine_sel);
        }
    }

    // ---- 虚拟机清单 ----
    inventory_section(app, ui, &machine_sel);
    ui.separator();

    let registry = app.registry.clone();
    egui::ScrollArea::vertical().auto_shrink([false, false]).show(ui, |ui| {
        ui.label(
            egui::RichText::new("以下动作都经作业系统执行（任务历史/日志归档/取消可用）；\
            快照与克隆的详细参数展开卡片可见").weak().small(),
        );
        ui.add_space(2.0);
        for step in &registry {
            if !step.id.starts_with("kvm-") {
                continue;
            }
            crate::ui::wizard::step_card(app, ui, &machine_sel.clone(), step);
            ui.add_space(4.0);
        }
    });
}

fn inventory_section(app: &mut App, ui: &mut egui::Ui, machine_sel: &str) {
    ui.horizontal(|ui| {
        ui.heading("虚拟机清单");
        if app.kvm.inventory_loading {
            ui.spinner();
        }
        if ui.button("刷新").on_hover_text("virsh list + domstate + domifaddr + 磁盘大小 + df").clicked() {
            refresh_inventory(app, machine_sel);
        }
        ui.label(egui::RichText::new("NAT 网段（默认 192.168.122.x）只能从宿主机访问；桥接 VM 的 IP 可直接进内网").weak());
    });
    if let Some(st) = app.kvm.storage.get(machine_sel) {
        if !st.is_empty() {
            ui.label(
                egui::RichText::new(format!("镜像目录：{st}"))
                    .weak()
                    .small()
                    .monospace(),
            );
        }
    }

    let Some(vms) = app.kvm.inventory.get(machine_sel).cloned() else {
        ui.label(egui::RichText::new("（未加载，点「刷新」获取；virsh 不可用时先跑「安装 KVM」）").weak());
        return;
    };
    if vms.is_empty() {
        ui.label(egui::RichText::new("（没有虚拟机，或 virsh 不可用）").weak());
        return;
    }

    egui::ScrollArea::vertical()
        .id_salt("vm_inventory")
        .max_height(240.0)
        .show(ui, |ui| {
            egui::Grid::new(("vm_inv", machine_sel))
                .num_columns(6)
                .spacing([12.0, 3.0])
                .show(ui, |ui| {
                    ui.label(egui::RichText::new("名称").weak());
                    ui.label(egui::RichText::new("状态").weak());
                    ui.label(egui::RichText::new("IP").weak());
                    ui.label(egui::RichText::new("MAC").weak());
                    ui.label(egui::RichText::new("磁盘").weak());
                    ui.label(egui::RichText::new("操作").weak());
                    ui.end_row();

                    for vm in &vms {
                        ui.label(vm.name.as_str());
                        let running = vm.state == "running";
                        let (tag, color) = if running {
                            ("running", egui::Color32::from_rgb(70, 180, 100))
                        } else {
                            (vm.state.as_str(), egui::Color32::GRAY)
                        };
                        ui.label(egui::RichText::new(tag).color(color));
                        if vm.ip.is_empty() {
                            ui.label(egui::RichText::new("—").weak());
                        } else {
                            ui.horizontal(|ui| {
                                ui.label(vm.ip.as_str());
                                if ui.small_button("复制").on_hover_text("复制 IP").clicked() {
                                    ui.ctx().copy_text(vm.ip.clone());
                                    app.toast(format!("已复制 {}", vm.ip));
                                }
                                // NAT 段 VM 外部不可直达：生成 ProxyJump 跳板命令
                                if ui
                                    .small_button("跳板-J")
                                    .on_hover_text("复制经宿主机跳板的 SSH 命令（NAT 段 VM 用）：ssh -J 宿主机 <vm用户>@<ip>")
                                    .clicked()
                                {
                                    let ip0 = vm.ip.split('/').next().unwrap_or(&vm.ip);
                                    let jump = app
                                        .state
                                        .machine(machine_sel)
                                        .map(|m| {
                                            format!("ssh -J {}@{} <vm用户>@{}", m.username, m.host, ip0)
                                        })
                                        .unwrap_or_default();
                                    ui.ctx().copy_text(jump);
                                    app.toast("已复制跳板 SSH 命令（把 <vm用户> 换成 VM 里的用户名）");
                                }
                            });
                        }
                        ui.label(egui::RichText::new(vm.mac.as_str()).weak());
                        ui.label(egui::RichText::new(vm.disk.as_str()).weak());
                        ui.horizontal(|ui| {
                            let mid = machine_sel.to_string();
                            if running {
                                if ui.small_button("控制台").on_hover_text("virsh console 串行控制台（Ctrl+] 退出）").clicked() {
                                    open_console(app, &mid, &vm.name);
                                }
                                if ui.small_button("关机").clicked() {
                                    set_step_param(app, &mid, "kvm-stop", "name", &vm.name);
                                    app.launch_step(&mid, "kvm-stop");
                                }
                            } else if ui.small_button("启动").clicked() {
                                set_step_param(app, &mid, "kvm-start", "name", &vm.name);
                                app.launch_step(&mid, "kvm-start");
                            }
                            if ui
                                .small_button("快照")
                                .on_hover_text("打一个内部快照（tag 自动按时间生成）")
                                .clicked()
                            {
                                set_step_param(app, &mid, "kvm-snapshot", "name", &vm.name);
                                set_step_param(app, &mid, "kvm-snapshot", "tag", "");
                                app.launch_step(&mid, "kvm-snapshot");
                            }
                            if !running && ui
                                .small_button("克隆")
                                .on_hover_text("从该 VM 全量克隆出新 VM（关机状态才能克隆）")
                                .clicked()
                            {
                                app.kvm.clone_dlg = Some(CloneDialog {
                                    machine_id: mid.clone(),
                                    vm: vm.name.clone(),
                                    dst: format!("{}-clone", vm.name),
                                });
                            }
                            if ui
                                .small_button("删除")
                                .on_hover_text("永久删除 VM + 磁盘（不可恢复）")
                                .clicked()
                            {
                                set_step_param(app, &mid, "kvm-destroy", "name", &vm.name);
                                if app.kvm.snap_before_destroy {
                                    let tag = format!(
                                        "snap-{}",
                                        chrono::Local::now().format("%Y%m%d-%H%M%S")
                                    );
                                    app.confirm = Some(crate::app::ConfirmDialog {
                                        title: format!("删除虚拟机 {}（先打快照）", vm.name),
                                        body: format!(
                                            "将先打快照「{tag}」，成功后删除 VM「{}」的定义和磁盘（irreversible）。\n\
                                             快照失败则不会动原 VM。\n执行：kvm-setup.sh snapshot {} {tag} && kvm-setup.sh destroy {} -y",
                                            vm.name, vm.name, vm.name
                                        ),
                                        yes_label: "打快照并删除".into(),
                                        action: crate::app::ConfirmAction::SnapshotThenDestroy {
                                            machine_id: mid.clone(),
                                            vm: vm.name.clone(),
                                            tag,
                                        },
                                    });
                                } else {
                                    app.confirm = Some(crate::app::ConfirmDialog {
                                        title: format!("删除虚拟机 {}", vm.name),
                                        body: format!(
                                            "将删除 VM「{}」的定义和磁盘镜像（irreversible）。\n执行：kvm-setup.sh destroy {} -y",
                                            vm.name, vm.name
                                        ),
                                        yes_label: "确认删除".into(),
                                        action: crate::app::ConfirmAction::RunStep {
                                            machine_id: mid.clone(),
                                            step_id: "kvm-destroy".into(),
                                        },
                                    });
                                }
                            }
                        });
                        ui.end_row();
                    }
                });
        });
    ui.add_space(2.0);
}

// ---------- 控制台窗口 ----------

/// ANSI SGR 颜色（One Dark 观感的终端配色，参考 MobaXterm 深色主题）
fn ansi_color(code: u8, bold: bool) -> egui::Color32 {
    let normal = [
        egui::Color32::from_rgb(110, 118, 130),   // 0 black
        egui::Color32::from_rgb(224, 108, 117),// 1 red
        egui::Color32::from_rgb(152, 195, 121),// 2 green
        egui::Color32::from_rgb(229, 192, 123),// 3 yellow
        egui::Color32::from_rgb(97, 175, 239), // 4 blue
        egui::Color32::from_rgb(198, 120, 221),// 5 magenta
        egui::Color32::from_rgb(86, 182, 194), // 6 cyan
        egui::Color32::from_rgb(171, 178, 191),// 7 white
    ];
    let bright = [
        egui::Color32::from_rgb(154, 163, 174),
        egui::Color32::from_rgb(240, 113, 120),
        egui::Color32::from_rgb(174, 214, 166),
        egui::Color32::from_rgb(240, 205, 150),
        egui::Color32::from_rgb(130, 190, 250),
        egui::Color32::from_rgb(214, 148, 236),
        egui::Color32::from_rgb(120, 200, 210),
        egui::Color32::from_rgb(220, 223, 228),
    ];
    match code {
        30..=37 => {
            let c = normal[(code - 30) as usize];
            if bold { bright[(code - 30) as usize] } else { c }
        }
        90..=97 => bright[(code - 90) as usize],
        _ => {
            if bold {
                egui::Color32::from_rgb(240, 242, 246)
            } else {
                egui::Color32::from_rgb(220, 223, 228)
            }
        }
    }
}

/// 把含 ANSI 转义的终端文本解析成 egui LayoutJob（SGR 颜色 + 粗体；其余 CSI 序列丢弃）
fn terminal_job(text: &str, wrap_width: f32) -> egui::text::LayoutJob {
    let default_fg = egui::Color32::from_rgb(220, 223, 228);
    let mut job = egui::text::LayoutJob {
        wrap: egui::text::TextWrapping {
            max_width: wrap_width.max(200.0),
            ..Default::default()
        },
        ..Default::default()
    };
    let mut run = String::new();
    let mut fg = default_fg;
    let mut bold = false;
    let mut chars = text.chars().peekable();
    let flush = |run: &mut String, fg: &mut egui::Color32, job: &mut egui::text::LayoutJob| {
        if !run.is_empty() {
            job.append(
                run,
                0.0,
                egui::TextFormat {
                    font_id: egui::FontId::monospace(12.5),
                    color: *fg,
                    ..Default::default()
                },
            );
            run.clear();
        }
        let _ = fg;
    };
    while let Some(ch) = chars.next() {
        if ch == '\x1b' && chars.peek() == Some(&'[') {
            chars.next();
            // 读到 CSI 终止字节（@-~）
            let mut seq = String::new();
            let mut final_byte = 'm';
            while let Some(c) = chars.next() {
                final_byte = c;
                if ('@'..='~').contains(&c) {
                    break;
                }
                seq.push(c);
            }
            flush(&mut run, &mut fg, &mut job);
            if final_byte == 'm' {
                // SGR
                for p in seq.split([';', ':']).filter(|s| !s.is_empty()) {
                    match p.parse::<u8>() {
                        Ok(0) => {
                            fg = default_fg;
                            bold = false;
                        }
                        Ok(1) => bold = true,
                        Ok(2) => bold = false, // dim：简化当普通
                        Ok(n @ 30..=37) => fg = ansi_color(n, bold),
                        Ok(n @ 90..=97) => fg = ansi_color(n, false),
                        Ok(39) => fg = default_fg,
                        _ => {} // 背景色/光标类忽略
                    }
                }
            }
            continue;
        }
        if run.is_empty() || run.chars().count() < 8192 {
            run.push(ch);
        } else {
            flush(&mut run, &mut fg, &mut job);
            run.push(ch);
        }
    }
    flush(&mut run, &mut fg, &mut job);
    job
}

pub(crate) fn console_window(app: &mut App, ctx: &egui::Context) {
    let Some(c) = app.kvm.console.as_ref() else { return };
    let job_id = c.job_id;
    let vm = c.vm.clone();
    let mname = c.machine_name.clone();
    let mut input = c.input.clone();
    let mut pwd_mode = c.pwd_mode;
    // 只渲染尾部（性能）；从行边界截断避免半行
    let mut term_text = if c.term.data.len() > 64 * 1024 {
        let tail = &c.term.data[c.term.data.len() - 64 * 1024..];
        let cut = tail.find('\n').map(|p| p + 1).unwrap_or(0);
        &tail[cut..]
    } else {
        c.term.data.as_str()
    };
    // 去掉末尾 \r 残留，避免布局抖动
    term_text = term_text.trim_end_matches(['\r', '\n']);

    let mut open = true;
    let mut send = false;
    let mut send_ctrl = false;
    let mut disconnect = false;
    egui::Window::new(format!("串行控制台 {vm} @ {mname}"))
        .open(&mut open)
        .default_width(780.0)
        .default_height(440.0)
        .show(ctx, |ui| {
            ui.label(
                egui::RichText::new("virsh console 串行口（grub/kernel 输出需要 VM 配置了 console=ttyS0）")
                    .weak()
                    .small(),
            );
            ui.separator();
            let term_bg = egui::Color32::from_rgb(22, 24, 29);
            egui::Frame::new()
                .fill(term_bg)
                .corner_radius(4.0)
                .inner_margin(egui::Margin::symmetric(8, 6))
                .show(ui, |ui| {
                    let wrap_width = ui.available_width() - 4.0;
                    let job = terminal_job(term_text, wrap_width);
                    egui::ScrollArea::vertical()
                        .auto_shrink([false, false])
                        .stick_to_bottom(true)
                        .max_height(320.0)
                        .show(ui, |ui| {
                            ui.set_min_height(300.0);
                            ui.add(egui::Label::new(job).wrap_mode(egui::TextWrapMode::Wrap));
                        });
                });
            ui.separator();
            ui.horizontal(|ui| {
                let mut edit = egui::TextEdit::singleline(&mut input)
                    .desired_width(520.0)
                    .hint_text("输入回车发送到串行口…");
                if pwd_mode {
                    edit = edit.password(true);
                }
                let resp = ui.add(edit);
                if resp.lost_focus() && ui.input(|i| i.key_pressed(egui::Key::Enter)) {
                    send = true;
                }
                if ui.button("发送").clicked() {
                    send = true;
                }
                if ui
                    .toggle_value(&mut pwd_mode, "密码模式")
                    .on_hover_text("登录/输密码时打开：输入框掩码显示，避免明文留在输入框（串口本身不会回显密码）")
                    .changed()
                {
                    if pwd_mode {
                        input.clear();
                    }
                }
                if ui.button("发送 Ctrl+]").on_hover_text("virsh console 的标准退出键").clicked() {
                    send_ctrl = true;
                }
                if ui.button("断开").clicked() {
                    disconnect = true;
                }
            });
        });

    if send && !input.is_empty() {
        let _ = app.jobs.send_stdin(job_id, &format!("{input}\n"));
        input.clear();
        if let Some(c) = app.kvm.console.as_mut() {
            c.input = input.clone();
            c.pwd_mode = pwd_mode;
        }
    } else if input != app.kvm.console.as_ref().map(|c| c.input.clone()).unwrap_or_default()
        || app.kvm.console.as_ref().map(|c| c.pwd_mode) != Some(pwd_mode)
    {
        if let Some(c) = app.kvm.console.as_mut() {
            c.input = input;
            c.pwd_mode = pwd_mode;
        }
    }
    if send_ctrl {
        let _ = app.jobs.send_stdin(job_id, "\x1d");
        app.toast("已发送 Ctrl+]，等 virsh 退出…");
    }
    if disconnect || !open {
        app.jobs.cancel_job(job_id);
        if app.kvm.console.as_ref().map(|c| c.job_id) == Some(job_id) {
            app.kvm.console = None;
        }
    }
}

// ---------- 克隆对话框 ----------

pub(crate) fn clone_dialog(app: &mut App, ctx: &egui::Context) {
    let Some(dlg) = app.kvm.clone_dlg.take() else { return };
    let mut open = true;
    let mut go = false;
    let mut cancel = false;
    let vm = dlg.vm.clone();
    let mid = dlg.machine_id.clone();
    let mut dst = dlg.dst.clone();
    egui::Window::new(format!("克隆 VM {vm}"))
        .open(&mut open)
        .resizable(false)
        .collapsible(false)
        .show(ctx, |ui| {
            ui.label(format!(
                "将全量复制 {vm} 的磁盘为新 VM（virt-clone，源 VM 需处于关机状态）。\
                目标 VM 网卡 MAC 会自动重新生成。"
            ));
            ui.label(
                egui::RichText::new(
                    "注意：克隆出的 VM 与源机的 /etc/machine-id 相同，同一 NAT 网段可能分到相同 IP；\
                     首次登录后执行一次 `sudo truncate -s 0 /etc/machine-id && sudo reboot` 可修复。",
                )
                .weak()
                .small(),
            );
            egui::Grid::new("clone_grid").num_columns(2).show(ui, |ui| {
                ui.label("新 VM 名称");
                ui.add(
                    egui::TextEdit::singleline(&mut dst)
                        .desired_width(220.0)
                        .hint_text("如 vm1-clone"),
                );
                ui.end_row();
            });
            ui.separator();
            ui.horizontal(|ui| {
                if ui.button(egui::RichText::new("开始克隆").strong()).clicked() {
                    go = true;
                }
                if ui.button("取消").clicked() {
                    cancel = true;
                }
            });
        });
    if cancel {
        open = false;
    }
    if go && !dst.trim().is_empty() {
        let dst = dst.trim().to_string();
        set_step_param(app, &mid, "kvm-clone", "src", &vm);
        set_step_param(app, &mid, "kvm-clone", "dst", &dst);
        // 对话框本身就是确认，直接走 launch_step
        app.launch_step(&mid, "kvm-clone");
        return;
    }
    if open {
        app.kvm.clone_dlg = Some(CloneDialog { machine_id: mid, vm, dst });
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parse_inventory_basic() {
        let out = "other output
---VMINV---
vm1|running|192.168.122.117/24|52:54:00:8d:b1:06|2.4G
vm4|shut off|||N/A
---STORAGE---
/dev/sda3 98G 12G 81G 13% /var/lib/libvirt/images
";
        let vms = parse_inventory(out);
        assert_eq!(vms.len(), 2);
        assert_eq!(vms[0].name, "vm1");
        assert_eq!(vms[0].state, "running");
        assert_eq!(vms[0].ip, "192.168.122.117/24");
        assert_eq!(vms[0].mac, "52:54:00:8d:b1:06");
        assert_eq!(vms[0].disk, "2.4G");
        assert_eq!(vms[1].state, "shut off");
        assert!(vms[1].ip.is_empty());
        assert_eq!(vms[1].disk, "N/A");
        assert_eq!(parse_storage(out), "/dev/sda3 98G 12G 81G 13% /var/lib/libvirt/images");
    }

    #[test]
    fn parse_inventory_old_format() {
        // 兼容旧版四列输出（无磁盘列）
        let out = "---VMINV---\nvm1|running|192.168.122.5/24|52:54:00:aa:bb:cc\n";
        let vms = parse_inventory(out);
        assert_eq!(vms.len(), 1);
        assert_eq!(vms[0].disk, "");
        assert_eq!(parse_storage(out), "");
    }

    #[test]
    fn parse_inventory_empty() {
        assert!(parse_inventory("---VMINV---\n").is_empty());
        assert!(parse_inventory("virsh: command not found").is_empty());
    }
}
