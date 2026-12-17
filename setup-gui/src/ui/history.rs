//! 任务历史页：检索已落盘的作业记录、回放归档日志、失败重跑。
//!
//! 数据来自 history.db（每次作业结束入库一次），本页每帧实时查询，
//! SQLite 本地查询在数百行量级下开销可忽略。

use crate::app::App;
use crate::history::{HistoryFilter, JobRow};
use egui::Color32;

#[derive(Default)]
pub struct HistoryPage {
    /// 0=全部 1=成功 2=已变更 3=已跳过 4=失败 5=已取消 6=异常
    pub status_sel: usize,
    pub machine_sub: String,
    pub step_sub: String,
    /// 日志回放窗口当前显示的行（file_name 去重避免重复读盘）
    pub view_log: Option<(String, String, String)>, // (file_name, title_line, text)
    pub confirm_clear: bool,
}

const STATUS_TABS: [&str; 7] = ["全部", "成功", "已变更", "已跳过", "失败", "已取消", "异常"];
const STATUS_VALUES: [Option<&'static str>; 7] = [
    None,
    Some(crate::history::S_OK),
    Some(crate::history::S_CHANGED),
    Some(crate::history::S_SKIPPED),
    Some(crate::history::S_FAILED),
    Some(crate::history::S_CANCELED),
    Some(crate::history::S_ERROR),
];

pub(crate) fn status_color(status: &str) -> Color32 {
    match status {
        crate::history::S_OK => Color32::from_rgb(70, 180, 100),
        crate::history::S_CHANGED => Color32::from_rgb(60, 180, 190),
        crate::history::S_SKIPPED => Color32::from_rgb(150, 150, 160),
        crate::history::S_FAILED => Color32::from_rgb(230, 90, 90),
        crate::history::S_CANCELED => Color32::from_rgb(220, 160, 70),
        crate::history::S_ERROR => Color32::from_rgb(240, 120, 200),
        _ => Color32::GRAY,
    }
}

pub(crate) fn status_label(status: &str) -> &'static str {
    match status {
        crate::history::S_OK => "成功",
        crate::history::S_CHANGED => "已变更",
        crate::history::S_SKIPPED => "已跳过",
        crate::history::S_FAILED => "失败",
        crate::history::S_CANCELED => "已取消",
        crate::history::S_ERROR => "异常",
        _ => "未知",
    }
}

pub(crate) fn render(app: &mut App, ui: &mut egui::Ui) {
    // ---- 最近批次横幅（失败重跑入口） ----
    if let Some(b) = app.last_batch.clone() {
        let failed = app.history.first_failed_of_batch(b.id).unwrap_or_default();
        ui.horizontal(|ui| {
            ui.label(
                egui::RichText::new(format!(
                    "最近批次 #{}（{}，{} 台机器）",
                    b.id % 1_000_000_000,
                    b.kind,
                    b.steps_by_machine.len()
                ))
                .weak(),
            );
            if !failed.is_empty() {
                ui.label(
                    egui::RichText::new(format!(" 失败 {} 台 ", failed.len()))
                        .color(Color32::WHITE)
                        .background_color(Color32::from_rgb(200, 70, 70)),
                );
                if ui
                    .button(format!("↻ 只重跑失败机器（从失败步骤起）({})", failed.len()))
                    .clicked()
                {
                    app.rerun_last_batch_failed();
                }
            } else {
                ui.label(egui::RichText::new("该批次全部成功").weak());
            }
        });
        ui.separator();
    }

    // ---- 过滤器 ----
    let mut filter_changed = false;
    ui.horizontal(|ui| {
        ui.label("状态：");
        for (i, label) in STATUS_TABS.iter().enumerate() {
            if ui
                .selectable_label(app.history_page.status_sel == i, *label)
                .clicked()
            {
                app.history_page.status_sel = i;
                filter_changed = true;
            }
            if i < STATUS_TABS.len() - 1 && i != 0 {
                ui.label("·");
            }
        }
    });
    ui.horizontal(|ui| {
        ui.label("机器：");
        if ui
            .add(
                egui::TextEdit::singleline(&mut app.history_page.machine_sub)
                    .desired_width(160.0)
                    .hint_text("名称子串"),
            )
            .changed()
        {
            filter_changed = true;
        }
        ui.label("步骤：");
        if ui
            .add(
                egui::TextEdit::singleline(&mut app.history_page.step_sub)
                    .desired_width(160.0)
                    .hint_text("id 或标题子串"),
            )
            .changed()
        {
            filter_changed = true;
        }
        ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
            if ui.small_button("清空历史").clicked() {
                app.history_page.confirm_clear = true;
            }
        });
    });
    ui.separator();
    let _ = filter_changed; // 每帧重查，无需缓存失效逻辑

    // ---- 查询（每帧实时查，本地 SQLite 数百行开销可忽略） ----
    let f = HistoryFilter {
        status: STATUS_VALUES[app.history_page.status_sel],
        machine_sub: app.history_page.machine_sub.clone(),
        step_sub: app.history_page.step_sub.clone(),
    };
    let rows = app.history.query(&f, 300).unwrap_or_default();
    if rows.is_empty() {
        ui.vertical_centered(|ui| {
            ui.add_space(30.0);
            ui.label("（还没有记录；执行任意步骤后这里会出现带日志归档的历史）");
        });
        return;
    }
    ui.label(
        egui::RichText::new(format!("最近 {} 条（新→旧）", rows.len())).weak().small(),
    );

    let machine_names: std::collections::BTreeMap<String, String> = app
        .state
        .machines
        .iter()
        .map(|m| (m.id.clone(), m.name.clone()))
        .collect();

    egui::ScrollArea::vertical().auto_shrink([false, false]).show(ui, |ui| {
        egui::Grid::new("history_grid")
            .num_columns(7)
            .spacing([10.0, 3.0])
            .show(ui, |ui| {
                ui.label(egui::RichText::new("时间").weak());
                ui.label(egui::RichText::new("机器").weak());
                ui.label(egui::RichText::new("步骤").weak());
                ui.label(egui::RichText::new("状态").weak());
                ui.label(egui::RichText::new("耗时").weak());
                ui.label(egui::RichText::new("摘要").weak());
                ui.label(egui::RichText::new("操作").weak());
                ui.end_row();

                for row in &rows {
                    ui.label(egui::RichText::new(crate::util::fmt_epoch(row.started)).small());
                    let mname = machine_names
                        .get(&row.machine_id)
                        .cloned()
                        .unwrap_or_else(|| row.machine_name.clone());
                    ui.label(mname.as_str());
                    ui.label(format!("{}", step_display(row)));
                    ui.label(
                        egui::RichText::new(status_label(&row.status))
                            .color(status_color(&row.status)),
                    );
                    ui.label(
                        egui::RichText::new(crate::util::fmt_duration_ms(row.duration_ms))
                            .small(),
                    );
                    ui.label(egui::RichText::new(row.summary.as_str()).weak().small());
                    ui.horizontal(|ui| {
                        let rid = row.id;
                        let has_log = !row.log_path.is_empty();
                        if ui
                            .add_enabled(has_log, egui::Button::new("日志"))
                            .clicked()
                        {
                            let text = app.history.read_log(&row.log_path);
                            app.history_page.view_log =
                                Some((row.log_path.clone(), row.title.clone(), text));
                        }
                        // 只对真实步骤提供重跑（特殊 tag/运维命令跳过）
                        let rerunnable = app.registry.iter().any(|s| s.id == row.step_id)
                            && app.state.machine(&row.machine_id).is_some();
                        if ui
                            .add_enabled(rerunnable, egui::Button::new("重跑"))
                            .on_disabled_hover_text("仅支持重新执行注册表中的步骤")
                            .clicked()
                        {
                            let (mid, sid) = (row.machine_id.clone(), row.step_id.clone());
                            crate::ui::wizard::request_run(app, &mid, &sid);
                        }
                        let _ = rid;
                    });
                    ui.end_row();
                }
            });
    });

    clear_confirm_dialog(app, ui.ctx());
}

fn step_display(row: &JobRow) -> String {
    if row.step_id == row.title {
        row.step_id.clone()
    } else if row.title.is_empty() {
        row.step_id.clone()
    } else {
        format!("{}（{}）", row.title, row.step_id)
    }
}

fn clear_confirm_dialog(app: &mut App, ctx: &egui::Context) {
    if !app.history_page.confirm_clear {
        return;
    }
    let mut open = true;
    let mut yes = false;
    egui::Window::new("清空任务历史")
        .open(&mut open)
        .resizable(false)
        .collapsible(false)
        .show(ctx, |ui| {
            ui.label("将删除全部历史记录和归档日志文件，不可恢复。继续？");
            ui.horizontal(|ui| {
                if ui.button(egui::RichText::new("清空").color(Color32::from_rgb(230, 90, 90))).clicked() {
                    yes = true;
                }
                if ui.button("取消").clicked() {
                    app.history_page.confirm_clear = false;
                }
            });
        });
    if yes {
        match app.history.clear() {
            Ok(()) => app.toast("任务历史已清空"),
            Err(e) => app.toast(format!("清空失败: {e}")),
        }
        app.history_page.confirm_clear = false;
    } else if !open {
        app.history_page.confirm_clear = false;
    }
}

/// 日志回放窗口（draw_dialogs 每帧调用；窗口关闭即清空状态）
pub(crate) fn log_window(app: &mut App, ctx: &egui::Context) {
    let Some((file, title, mut text)) = app.history_page.view_log.take() else { return };
    let mut open = true;
    egui::Window::new(format!("日志回放：{title}"))
        .open(&mut open)
        .default_width(860.0)
        .default_height(520.0)
        .show(ctx, |ui| {
            ui.horizontal(|ui| {
                ui.label(egui::RichText::new(format!("归档文件: {file}")).weak().small());
                if ui.small_button("另存为…").clicked() {
                    let p = rfd::FileDialog::new()
                        .set_file_name(file.replace('/', "_"))
                        .save_file();
                    if let Some(p) = p {
                        if std::fs::write(&p, text.as_bytes()).is_ok() {
                            app.toast(format!("已导出到 {}", p.display()));
                        } else {
                            app.toast("导出失败");
                        }
                    }
                }
                if ui.small_button("复制全部").clicked() {
                    ctx.copy_text(text.clone());
                    app.toast("已复制日志全文");
                }
            });
            ui.separator();
            egui::ScrollArea::vertical().auto_shrink([false, false]).show(ui, |ui| {
                if text.is_empty() {
                    ui.label(egui::RichText::new("（该记录没有归档日志）").weak());
                } else {
                    ui.add(
                        egui::TextEdit::multiline(&mut text)
                            .code_editor()
                            .desired_rows(24)
                            .desired_width(820.0),
                    );
                }
            });
        });
    if open {
        app.history_page.view_log = Some((file, title, text));
    }
}
