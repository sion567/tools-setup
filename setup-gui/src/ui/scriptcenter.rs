//! 脚本中心：内嵌脚本清单 + 自定义脚本目录管理。

use crate::app::App;
use crate::scripts::ScriptName;
use crate::ui::highlight::{self, Syntax};
use std::path::PathBuf;

#[derive(Default)]
pub struct ScriptsPageState {
    pub view: Option<ScriptView>,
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

    ui.columns(2, |cols| {
        // 左列：清单
        let left = &mut cols[0];
        left.label(egui::RichText::new("内嵌脚本").strong());
        egui::ScrollArea::vertical()
            .id_salt("script_list")
            .max_height(520.0)
            .show(left, |ui| {
                for name in [
                    ScriptName::SetupDeb,
                    ScriptName::SetupRhel,
                    ScriptName::SetupIp,
                    ScriptName::SetupTime,
                    ScriptName::SetupProxy,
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

        // 右列：内容查看器
        let right = &mut cols[1];
        let Some(view) = app.scripts_page.view.clone() else {
            right.vertical_centered(|right| {
                right.add_space(40.0);
                right.label("← 选择脚本查看内容");
            });
            return;
        };
        let (title, content) = match &view {
            ScriptView::Embedded(n) => (n.file_name().to_string(), n.content().to_string()),
            ScriptView::Custom(p, c) => (p.display().to_string(), c.clone()),
        };
        right.label(egui::RichText::new(title.as_str()).strong());
        right.horizontal(|right| {
            if right.button("导出…").clicked() {
                let file = rfd::FileDialog::new()
                    .set_file_name(title.split('/').next_back().unwrap_or("script.sh"))
                    .save_file();
                if let Some(p) = file {
                    if std::fs::write(&p, &content).is_ok() {
                        app.toast(format!("已导出 {}", p.display()));
                    }
                }
            }
            right.label(format!("{} 行", content.lines().count()));
        });
        let syntax = if title.ends_with(".toml") {
            Syntax::Toml
        } else if title.ends_with(".sh") {
            Syntax::Bash
        } else {
            Syntax::Plain
        };
        right.label(
            egui::RichText::new("只读高亮预览（可框选复制；原来的 TextEdit 修改也不会保存）")
                .weak()
                .small(),
        );
        let width = right.available_width();
        egui::ScrollArea::vertical()
            .id_salt("script_view")
            .auto_shrink([false, false])
            .show(right, |right| {
                highlight::code_view(right, &content, syntax, width);
            });
    });
}
