//! 镜像备份页：源机导出 + 汇总机导入，images.txt 在线编辑。

use crate::app::App;
#[allow(unused_imports)]
use crate::ssh::SshBackend as _;

#[derive(Default)]
pub struct BackupState {
    pub machine_sel: String,
    pub editing_images: bool,
    pub editor_text: String,
    pub editor_workdir: String,
    pub editor_fetching: bool,
}

pub(crate) fn render(app: &mut App, ui: &mut egui::Ui) {
    ui.horizontal(|ui| {
        ui.label("目标机器：");
        if app.backup.machine_sel.is_empty() {
            app.backup.machine_sel = app
                .state
                .machines
                .first()
                .map(|m| m.id.clone())
                .unwrap_or_default();
        }
        let names: Vec<(String, String)> = app
            .state
            .machines
            .iter()
            .map(|m| (m.id.clone(), m.name.clone()))
            .collect();
        egui::ComboBox::from_id_salt("backup_machine")
            .selected_text(
                names
                    .iter()
                    .find(|(id, _)| *id == app.backup.machine_sel)
                    .map(|(_, n)| n.as_str())
                    .unwrap_or("选择…"),
            )
            .show_ui(ui, |ui| {
                for (id, name) in &names {
                    ui.selectable_value(&mut app.backup.machine_sel, id.clone(), name);
                }
            });
        ui.label(egui::RichText::new("源机：gen/check/export；汇总机：import 四种模式").weak());
        if ui.small_button("images.txt 编辑").clicked() {
            fetch_images_txt(app);
        }
    });
    ui.separator();

    // images.txt 编辑器
    if app.backup.editing_images {
        ui.group(|ui| {
            ui.horizontal(|ui| {
                ui.label(egui::RichText::new("images.txt（一行一个 镜像:标签；# 注释行不会被导出）").strong());
                ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                    if ui.button("保存并上传").clicked() {
                        save_images_txt(app, ui.ctx());
                    }
                    if ui.button("关闭").clicked() {
                        app.backup.editing_images = false;
                    }
                });
            });
            if app.backup.editor_fetching {
                ui.horizontal(|ui| {
                    ui.spinner();
                    ui.label("正在拉取…");
                });
            }
            let mut text = app.backup.editor_text.clone();
            ui.add(
                egui::TextEdit::multiline(&mut text)
                    .code_editor()
                    .desired_rows(14),
            );
            app.backup.editor_text = text;
            ui.label(
                egui::RichText::new(
                    "注意保持 LF 换行（GUI 编辑器自动 LF）；工作目录见下方各步骤的参数",
                )
                .weak(),
            );
        });
        ui.separator();
    }

    let registry = app.registry.clone();
    egui::ScrollArea::vertical().auto_shrink([false, false]).show(ui, |ui| {
        for step in &registry {
            if !step.id.starts_with("bk-") {
                continue;
            }
            crate::ui::wizard::step_card(app, ui, &app.backup.machine_sel.clone(), step);
            ui.add_space(4.0);
        }
    });
}

fn fetch_images_txt(app: &mut App) {
    let workdir = app
        .state
        .machine(&app.backup.machine_sel)
        .and_then(|m| m.params.get("bk-gen").and_then(|p| p.get("workdir").cloned()))
        .unwrap_or_else(|| "/root/docker-backup".into());
    let m = app.state.machine(&app.backup.machine_sel).cloned();
    let Some(m) = m else { return };
    let cmd = format!("cat {}/images.txt 2>/dev/null || echo '# (文件不存在，保存时会创建)'", workdir);
    app.backup.editing_images = true;
    app.backup.editor_workdir = workdir.clone();
    app.backup.editor_fetching = true;

    let jobs = app.jobs.clone();
    let pool = app.pool.clone();
    let events = jobs.events_tx.clone();
    let mid = m.id.clone();
    let req = crate::ssh::ExecRequest {
        command: crate::steps::schema::wrap_final(&cmd, !m.root_login(), false),
        stdin_data: if !m.root_login() {
            m.login_password().map(|p| format!("{p}\n")).unwrap_or_default()
        } else {
            String::new()
        },
        pty: false,
        timeout: std::time::Duration::from_secs(30),
        no_output_watchdog: None,
        cancel: None,
    };
    app.jobs.spawn_future(async move {
        let result = async {
            let conn = pool.get(&m).await?;
            let mut g = conn.lock().await;
            let (tx, mut rx) = tokio::sync::mpsc::channel(64);
            let (_stdin_tx, stdin_rx) = tokio::sync::mpsc::channel(4);
            let out = g.exec_stream(&req, tx, stdin_rx).await?;
            let mut text = String::new();
            while let Ok(chunk) = rx.try_recv() {
                text.push_str(&chunk);
            }
            let _ = out;
            Ok::<String, anyhow::Error>(text)
        }
        .await;
        let _ = events.send(crate::jobs::JobEvent::Log {
            machine_id: mid.clone(),
            job_id: 0,
            text: format!("[拉取] images.txt {}\n", if result.is_ok() { "完成" } else { "失败" }),
        });
        // 结果通过 Log 事件带回面板（由 App 侧订阅同一日志）；直接把内容塞事件文本
        if let Ok(text) = result {
            let _ = events.send(crate::jobs::JobEvent::ImagesTxt { machine_id: mid, content: text });
        }
        let _ = jobs;
    });
}

fn save_images_txt(app: &mut App, ctx: &egui::Context) {
    let ctx = ctx.clone();
    let content = app.backup.editor_text.clone();
    let workdir = app.backup.editor_workdir.clone();
    let m = app.state.machine(&app.backup.machine_sel).cloned();
    let Some(m) = m else { return };
    let jobs = app.jobs.clone();
    let pool = app.pool.clone();
    let events = jobs.events_tx.clone();
    let mid = m.id.clone();
    let sudo = !m.root_login();
    let pw = if sudo { m.login_password().map(|p| p.to_string()).unwrap_or_default() } else { String::new() };
    app.jobs.spawn_future(async move {
        let inner = format!(
            "mkdir -p '{workdir}' && cat > '{workdir}/images.txt' <<'IMAGES_EOF'\n{content}IMAGES_EOF\necho [ok] images.txt 已写入 ({workdir})"
        );
        let cmd = crate::steps::schema::wrap_final(&inner, sudo, false);
        let req = crate::ssh::ExecRequest {
            command: cmd,
            stdin_data: pw,
            pty: false,
            timeout: std::time::Duration::from_secs(30),
            no_output_watchdog: None,
            cancel: None,
        };
        let ok = async {
            let conn = pool.get(&m).await?;
            let mut g = conn.lock().await;
            let (tx, _rx) = tokio::sync::mpsc::channel(64);
            let (_stx, srx) = tokio::sync::mpsc::channel(4);
            let out = g.exec_stream(&req, tx, srx).await?;
            Ok::<bool, anyhow::Error>(out.ok())
        }
        .await;
        let _ = events.send(crate::jobs::JobEvent::Log {
            machine_id: mid.clone(),
            job_id: 0,
            text: format!(
                "[上传] images.txt {}\n",
                if ok.as_ref().copied().unwrap_or(false) { "成功" } else { "失败（看日志面板）" }
            ),
        });
        if let Ok(true) = ok {
            // 输出也送到日志面板
            let _ = events.send(crate::jobs::JobEvent::Log {
                machine_id: mid,
                job_id: 0,
                text: format!("[ok] images.txt 已保存到 {workdir}\n"),
            });
        }
        let _ = jobs;
        ctx.request_repaint();
    });
}
