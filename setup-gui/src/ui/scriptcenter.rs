//! 脚本中心：内嵌脚本清单 + 自定义脚本目录管理。

use crate::app::App;
use crate::scripts::ScriptName;
use crate::ui::highlight::{self, Syntax};
use std::path::PathBuf;

pub struct ScriptsPageState {
    pub view: Option<ScriptView>,
    /// 脚本查看器是否逐行显示行号（默认开，便于对照日志行号定位）
    pub show_line_numbers: bool,
    /// 左列占比，拖拽中间分隔条调整（默认左窄右宽，右侧代码区更宽）
    pub left_ratio: f32,
}

impl Default for ScriptsPageState {
    fn default() -> Self {
        Self { view: None, show_line_numbers: true, left_ratio: 0.26 }
    }
}

#[derive(Clone)]
pub enum ScriptView {
    Embedded(ScriptName),
    Custom(PathBuf, String),
}

pub(crate) fn render(app: &mut App, ui: &mut egui::Ui) {
    ui.horizontal(|ui| {
        ui.heading("脚本中心");
        ui.label(egui::RichText::new("内嵌脚本随 exe 分发；exe 旁 scripts/ 目录可放自定义脚本（同名 .toml 声明参数，可覆盖内嵌版）").weak());
    });
    ui.separator();

    ui.horizontal(|ui| {
        if ui.button("重新加载注册表（含自定义步骤）").clicked() {
            app.registry = crate::steps::registry(&app.state.settings);
            app.toast(format!("已重新加载，共 {} 个步骤", app.registry.len()));
        }
        let dir = crate::steps::custom::custom_dir(&app.state.settings);
        ui.label(egui::RichText::new(format!("自定义目录: {}", dir.display())).weak());
        if !dir.exists() {
            if ui.small_button("创建目录").clicked() {
                std::fs::create_dir_all(&dir).ok();
            }
        }
    });
    ui.separator();

    // 可拖拽分栏：左列清单默认较窄，右侧代码区占大头；拖动中间分隔条改 left_ratio
    let total_w = ui.available_width();
    let full_h = ui.available_height();
    let gap = 8.0;
    let left_w = (total_w * app.scripts_page.left_ratio).clamp(150.0, (total_w * 0.55).max(150.0));
    ui.horizontal(|ui| {
        // 左列：清单
        ui.allocate_ui_with_layout(
            egui::vec2(left_w, full_h),
            egui::Layout::top_down(egui::Align::Min),
            |ui| {
                ui.label(egui::RichText::new("内嵌脚本").strong());
                egui::ScrollArea::vertical()
                    .id_salt("script_list")
                    .max_height(520.0)
                    .show(ui, |ui| {
                        for name in [
                            ScriptName::SetupDeb,
                            ScriptName::SetupRhel,
                            ScriptName::SetupIp,
                            ScriptName::SetupTime,
                            ScriptName::SetupProxy,
                            ScriptName::SetupSecurity,
                            ScriptName::KvmSetup,
                            ScriptName::K8sOps,
                            ScriptName::BkExport,
                            ScriptName::BkImport,
                            ScriptName::BkGenImages,
                            ScriptName::BkCheckImages,
                            ScriptName::BkSetupRegistry,
                            ScriptName::BkSetupRegistryClient,
                            ScriptName::BkPushImages,
                        ] {
                            let c = name.content();
                            let ver = ScriptName::version_of(c);
                            ui.horizontal(|ui| {
                                let selected = matches!(&app.scripts_page.view, Some(ScriptView::Embedded(n)) if n == &name);
                                let label = format!("{}  v{}", name.file_name(), ver);
                                if ui.selectable_label(selected, label).clicked() {
                                    app.scripts_page.view = Some(ScriptView::Embedded(name));
                                }
                            });
                        }
                        // 自定义目录脚本
                        let dir = crate::steps::custom::custom_dir(&app.state.settings);
                        if dir.exists() {
                            ui.separator();
                            ui.label(egui::RichText::new("自定义脚本").strong());
                            if let Ok(entries) = std::fs::read_dir(&dir) {
                                let mut paths: Vec<PathBuf> = entries
                                    .flatten()
                                    .map(|e| e.path())
                                    .filter(|p| {
                                        matches!(
                                            p.extension().and_then(|e| e.to_str()),
                                            Some("sh") | Some("toml")
                                        )
                                    })
                                    .collect();
                                paths.sort();
                                for p in paths {
                                    let selected =
                                        matches!(&app.scripts_page.view, Some(ScriptView::Custom(v, _)) if v == &p);
                                    if ui
                                        .selectable_label(selected, p.file_name().unwrap_or_default().to_string_lossy().to_string())
                                        .clicked()
                                    {
                                        let content = std::fs::read_to_string(&p).unwrap_or_default();
                                        app.scripts_page.view = Some(ScriptView::Custom(p, content));
                                    }
                                }
                            }
                        }
                    });
            },
        );

        // 中间可拖拽分隔条
        let handle = ui.allocate_rect(
            egui::Rect::from_min_size(ui.cursor().min, egui::vec2(gap, full_h)),
            egui::Sense::drag(),
        );
        if handle.hovered() || handle.dragged() {
            ui.ctx().set_cursor_icon(egui::CursorIcon::ResizeHorizontal);
        }
        let stroke = if handle.dragged() || handle.hovered() {
            ui.visuals().widgets.active.bg_stroke
        } else {
            ui.visuals().widgets.noninteractive.bg_stroke
        };
        ui.painter().vline(
            handle.rect.center().x,
            egui::Rangef::new(handle.rect.top(), handle.rect.bottom()),
            stroke,
        );
        if handle.dragged() {
            let next = (left_w + handle.drag_delta().x) / total_w.max(1.0);
            app.scripts_page.left_ratio = next.clamp(0.15, 0.55);
        }

        // 右列：内容查看器（占用剩余宽度；必须用纵向子布局，否则会横排挤到中间）
        let right_w = (total_w - left_w - gap).max(0.0);
        ui.allocate_ui_with_layout(
            egui::vec2(right_w, full_h),
            egui::Layout::top_down(egui::Align::Min),
            |ui| {
                if let Some(view) = app.scripts_page.view.clone() {
                    let (title, content) = match &view {
                        ScriptView::Embedded(n) => (n.file_name().to_string(), n.content().to_string()),
                        ScriptView::Custom(p, c) => (p.display().to_string(), c.clone()),
                    };
                    ui.label(egui::RichText::new(title.as_str()).strong());
                    ui.horizontal(|ui| {
                        if ui.button("导出…").clicked() {
                            let file = rfd::FileDialog::new()
                                .set_file_name(title.split('/').next_back().unwrap_or("script.sh"))
                                .save_file();
                            if let Some(p) = file {
                                if std::fs::write(&p, &content).is_ok() {
                                    app.toast(format!("已导出 {}", p.display()));
                                }
                            }
                        }
                        ui.checkbox(&mut app.scripts_page.show_line_numbers, "显示行号");
                        ui.label(format!("{} 行", content.lines().count()));
                    });
                    let syntax = if title.ends_with(".toml") {
                        Syntax::Toml
                    } else if title.ends_with(".sh") {
                        Syntax::Bash
                    } else {
                        Syntax::Plain
                    };
                    ui.label(
                        egui::RichText::new("只读高亮预览（可框选复制；原来的 TextEdit 修改也不会保存）")
                            .weak()
                            .small(),
                    );
                    let width = ui.available_width();
                    egui::ScrollArea::vertical()
                        .id_salt("script_view")
                        .auto_shrink([false, false])
                        .show(ui, |ui| {
                            if app.scripts_page.show_line_numbers {
                                highlight::code_view_numbered(ui, &content, syntax, width);
                            } else {
                                highlight::code_view(ui, &content, syntax, width);
                            }
                        });
                } else {
                    ui.vertical_centered(|ui| {
                        ui.add_space(40.0);
                        ui.label("← 选择脚本查看内容");
                    });
                }
            },
        );
    });
}
