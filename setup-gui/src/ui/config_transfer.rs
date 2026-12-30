//! 配置导出/导入的 UI：勾选机器 → 单文件 JSON 导出；选文件 → 合并导入。
//! 纯逻辑在 crate::config_io（可单测），本模块只管勾选交互、选路径、toast 反馈。

use super::App;
use egui::{Color32, RichText};
use std::collections::BTreeSet;

/// 导出勾选对话框状态（打开时从空选开始，防手滑全量带出）
pub struct ExportDlg {
    pub selected: BTreeSet<String>,
}

impl ExportDlg {
    pub fn new() -> Self {
        Self { selected: BTreeSet::new() }
    }
}

/// 导出对话框：分组/机器勾选树 + 依赖提示 + 导出按钮。
pub fn export_dialog(app: &mut App, ctx: &egui::Context) {
    let Some(mut dlg) = app.config_export.take() else { return };
    let mut open = true;
    let mut close = false;

    egui::Window::new("导出配置（勾选要带走的机器）")
        .open(&mut open)
        .resizable(true)
        .default_width(420.0)
        .show(ctx, |ui| {
            ui.label(
                RichText::new("密码与口令不随包（绑定本机钥匙串，导入后重新填写）；\
                     任务历史不随包。跳板机与所属分组会自动带上。")
                    .weak()
                    .small(),
            );
            ui.separator();

            // 分组 → 组内机器；再列未分组机器
            for g in &app.state.groups {
                let members: Vec<&crate::model::Machine> = app
                    .state
                    .machines
                    .iter()
                    .filter(|m| m.group_id.as_deref() == Some(g.id.as_str()))
                    .collect();
                if members.is_empty() {
                    continue;
                }
                let all = members.iter().all(|m| dlg.selected.contains(&m.id));
                ui.horizontal(|ui| {
                    // 组级勾选框：点了整组选/清（是否全选驱动它的显示值）
                    let mut box_ = all;
                    if ui.add(egui::Checkbox::new(&mut box_, "")).clicked() {
                        for m in &members {
                            if all {
                                dlg.selected.remove(&m.id);
                            } else {
                                dlg.selected.insert(m.id.clone());
                            }
                        }
                    }
                    ui.strong(&g.name);
                });
                for m in &members {
                    machine_checkbox(ui, &mut dlg.selected, m);
                }
                ui.separator();
            }
            let ungrouped: Vec<&crate::model::Machine> = app
                .state
                .machines
                .iter()
                .filter(|m| m.group_id.is_none())
                .collect();
            if !ungrouped.is_empty() {
                ui.strong("未分组");
                for m in &ungrouped {
                    machine_checkbox(ui, &mut dlg.selected, m);
                }
                ui.separator();
            }

            // 依赖提示：勾了的机器会被自动补上哪些跳板机
            let extra = crate::config_io::extra_machines_for_hint(&app.state, &dlg.selected);
            if !extra.is_empty() {
                ui.label(
                    RichText::new(format!(
                        "将自动带上跳板机：{}（被勾选机器经它跳板）",
                        extra.join("、")
                    ))
                    .color(Color32::from_rgb(120, 190, 250))
                    .small(),
                );
            }
            ui.label(
                RichText::new(format!(
                    "已勾选 {} 台（cluster 归属不随包，导入机上是“未归属集群”）",
                    dlg.selected.len()
                ))
                .weak()
                .small(),
            );

            ui.horizontal(|ui| {
                if ui.button("全选").clicked() {
                    dlg.selected = app.state.machines.iter().map(|m| m.id.clone()).collect();
                }
                if ui.button("清空").clicked() {
                    dlg.selected.clear();
                }
                let enabled = !dlg.selected.is_empty();
                if ui
                    .add_enabled(enabled, egui::Button::new(RichText::new("导出…").strong()))
                    .clicked()
                {
                    do_export(app, &dlg.selected);
                    close = true;
                }
                if ui.button("取消").clicked() {
                    close = true;
                }
            });
        });

    if close || !open {
        app.config_export = None;
    } else {
        app.config_export = Some(dlg);
    }
}

fn machine_checkbox(ui: &mut egui::Ui, selected: &mut BTreeSet<String>, m: &crate::model::Machine) {
    let mut on = selected.contains(&m.id);
    ui.indent(m.id.as_str(), |ui| {
        ui.horizontal(|ui| {
            if ui.checkbox(&mut on, &m.name).changed() {
                if on {
                    selected.insert(m.id.clone());
                } else {
                    selected.remove(&m.id);
                }
            }
            ui.label(RichText::new(format!("{} · {}", m.host, m.username)).weak().small());
        });
    });
}

fn do_export(app: &mut App, selected: &BTreeSet<String>) {
    let file = crate::config_io::build_export(&app.state, selected);
    let stamp = chrono::Local::now().format("%Y%m%d-%H%M%S");
    let Some(path) = rfd::FileDialog::new()
        .set_file_name(format!("linux-setup-config-{stamp}.json").as_str())
        .save_file()
    else {
        return;
    };
    match serde_json::to_string_pretty(&file)
        .map_err(|e| e.to_string())
        .and_then(|s| std::fs::write(&path, s).map_err(|e| e.to_string()))
    {
        Ok(()) => app.toast(format!(
            "配置已导出（{} 台机器）到 {}",
            file.machines.len(),
            path.display()
        )),
        Err(e) => app.toast(format!("导出失败: {e}")),
    }
}

/// 「导入配置…」菜单动作：选文件 → 解析 → 合并 → toast 报告
pub fn import_config(app: &mut App) {
    let Some(path) = rfd::FileDialog::new()
        .add_filter("配置包 (*.json)", &["json"])
        .pick_file()
    else {
        return;
    };
    let parsed: Result<crate::config_io::ConfigFile, String> = std::fs::read_to_string(&path)
        .map_err(|e| e.to_string())
        .and_then(|s| serde_json::from_str(&s).map_err(|e| format!("不是有效的配置包: {e}")));
    match parsed {
        Err(e) => app.toast(e),
        Ok(file) => {
            let report = crate::config_io::apply_import(&mut app.state, &file);
            app.mark_dirty();
            app.toast(format!("导入完成：{}", report.summary()));
        }
    }
}
