//! 底部日志面板：按机器分 tab、着色、自动滚动、导出。

use crate::app::{App, Tab};
use crate::util::{LogLevel, ansi_layout_job};

/// 行级语义色（脚本未着色时整行使用，也作为 ANSI 默认前景的回退色）。
fn semantic_color(level: LogLevel) -> egui::Color32 {
    match level {
        // 与串行控制台同一基色（util::TERM_FG），共用一套 ANSI 渲染。
        LogLevel::Info => crate::util::TERM_FG,
        LogLevel::Ok => egui::Color32::from_rgb(152, 230, 160),
        LogLevel::Warn => egui::Color32::from_rgb(250, 205, 110),
        LogLevel::Error => egui::Color32::from_rgb(255, 130, 130),
        LogLevel::Dim => egui::Color32::from_rgb(160, 166, 178),
    }
}

/// 日志面板正文字号：与串行控制台/状态栏一致，避免 12.5 太小看不清。
/// 串行控制台渲染时也取这个值，保证两处字号不漂移。
pub(crate) const LOG_FONT_SIZE: f32 = 14.0;

pub(crate) fn bottom_panel(app: &mut App, root: &mut egui::Ui) {
    // 按机器的运行日志只对"执行类"页面有意义；
    // 历史 / 脚本中心 / 设置页不显示，把底部空间还给内容
    if !matches!(
        app.tab,
        Tab::Wizard | Tab::K8sMgmt | Tab::Batch | Tab::Kvm | Tab::Ops | Tab::Backup
    ) {
        return;
    }
    egui::Panel::bottom("logs_panel")
        .resizable(true)
        .default_size(230.0)
        .min_size(70.0)
        .show(root, |ui| {
            // 记录面板矩形：toast 锚在其上沿（见 ui::draw_toasts）
            app.log_panel_rect = Some(ui.max_rect());
            // tab 行
            ui.horizontal(|ui| {
                ui.label(egui::RichText::new("日志").strong());
                let machines_with_logs: Vec<(String, String)> = app
                    .state
                    .machines
                    .iter()
                    .filter(|m| app.logs.contains_key(&m.id) || app.running.get(&m.id).copied().unwrap_or(0) > 0)
                    .map(|m| {
                        // 页签显示 宿主机/机器名：重名 VM（多台 vm1）靠宿主区分
                        let name = match m.jump_via.as_deref().and_then(|pid| {
                            app.state.machines.iter().find(|x| x.id == pid)
                        }) {
                            Some(host) => format!("{}/{}", host.name, m.name),
                            None => m.name.clone(),
                        };
                        (m.id.clone(), name)
                    })
                    .collect();
                if machines_with_logs.is_empty() {
                    ui.label(egui::RichText::new("（暂无输出；执行步骤后显示）").weak());
                }
                let mut switch_to: Option<String> = None;
                for (id, name) in &machines_with_logs {
                    let active = app
                        .log_view_machine
                        .as_deref()
                        .unwrap_or(app.selected.as_deref().unwrap_or(""))
                        == id.as_str();
                    let running = app.running.get(id).copied().unwrap_or(0);
                    let label = if running > 0 {
                        format!("运行中 {name}")
                    } else {
                        name.clone()
                    };
                    if ui.selectable_label(active, label).clicked() {
                        switch_to = Some(id.clone());
                    }
                }
                if let Some(s) = switch_to {
                    app.log_view_machine = Some(s);
                }
                ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                    if ui.small_button("清空").clicked() {
                        let view = app
                            .log_view_machine
                            .clone()
                            .or_else(|| app.selected.clone());
                        if let Some(v) = view {
                            app.logs.remove(&v);
                        }
                    }
                    if ui.small_button("导出").clicked() {
                        export_log(app);
                    }
                });
            });
            ui.separator();

            let view_id = app
                .log_view_machine
                .clone()
                .or_else(|| app.selected.clone());
            let Some(view_id) = view_id else { return };
            let Some(buf) = app.logs.get(&view_id) else {
                ui.label(egui::RichText::new("（无日志）").weak());
                return;
            };
            let lines: Vec<_> = buf.lines.iter().cloned().collect();
            egui::ScrollArea::vertical()
                .auto_shrink([false, false])
                .stick_to_bottom(true)
                .show(ui, |ui| {
                    let wrap_width = ui.available_width().max(200.0);
                    for line in lines {
                        let color = semantic_color(line.level);
                        // 保留空行视觉
                        if line.clean.trim_end_matches('\n').is_empty() {
                            ui.add_space(4.0);
                            continue;
                        }
                        // 用清洗后的文本判断：含 ESC 才算带脚本色，走分段着色；
                        // 否则沿用整行语义色（与旧行为一致，避免无谓的 LayoutJob 开销）。
                        let visible = line.clean.trim_end_matches('\n');
                        if line.raw.contains('\x1b') {
                            let raw = line.raw.trim_end_matches('\n');
                            let job = ansi_layout_job(raw, wrap_width, color, LOG_FONT_SIZE);
                            ui.label(job);
                        } else {
                            ui.label(
                                egui::RichText::new(visible)
                                    .monospace()
                                    .color(color)
                                    .size(LOG_FONT_SIZE),
                            );
                        }
                    }
                });
        });
}

fn export_log(app: &mut App) {
    let view_id = app
        .log_view_machine
        .clone()
        .or_else(|| app.selected.clone());
    let Some(id) = view_id else { return };
    let Some(buf) = app.logs.get(&id) else { return };
    let name = app
        .state
        .machine(&id)
        .map(|m| m.name.clone())
        .unwrap_or_else(|| id.clone());
    let content: String = buf.lines.iter().map(|l| l.clean.as_str()).collect();
    let file = rfd::FileDialog::new()
        .set_file_name(format!("{name}-log.txt"))
        .save_file();
    if let Some(p) = file {
        match std::fs::write(&p, content) {
            Ok(_) => app.toast(format!("日志已导出到 {}", p.display())),
            Err(e) => app.toast(format!("导出失败: {e}")),
        }
    }
}
