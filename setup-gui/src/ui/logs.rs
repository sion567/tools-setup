//! 底部日志面板：按机器分 tab、着色、自动滚动、导出。

use crate::app::App;
use crate::util::LogLevel;

pub(crate) fn bottom_panel(app: &mut App, root: &mut egui::Ui) {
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
                    .map(|m| (m.id.clone(), m.name.clone()))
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
            let lines: Vec<(LogLevel, String)> = buf.lines.iter().cloned().collect();
            egui::ScrollArea::vertical()
                .auto_shrink([false, false])
                .stick_to_bottom(true)
                .show(ui, |ui| {
                    for (level, text) in lines {
                        let color = match level {
                            LogLevel::Info => egui::Color32::from_rgb(215, 215, 222),
                            LogLevel::Ok => egui::Color32::from_rgb(110, 220, 130),
                            LogLevel::Warn => egui::Color32::from_rgb(240, 190, 90),
                            LogLevel::Error => egui::Color32::from_rgb(240, 110, 110),
                            LogLevel::Dim => egui::Color32::from_rgb(140, 145, 155),
                        };
                        // 保留空行视觉
                        let t = text.trim_end_matches('\n');
                        if t.is_empty() {
                            ui.add_space(4.0);
                        } else {
                            ui.label(egui::RichText::new(t).monospace().color(color).size(12.5));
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
    let content: String = buf.lines.iter().map(|(_, l)| l.as_str()).collect();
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
