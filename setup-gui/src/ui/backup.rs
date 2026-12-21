//! 镜像备份页：源机导出 + 汇总机导入，images.txt 在线编辑。

use crate::app::App;
#[allow(unused_imports)]
use crate::ssh::SshBackend as _;

use crate::ui::machine_combo::machine_combo;

#[derive(Default)]
pub struct BackupState {
    /// 本页当前机器 = 全局 app.selected 的镜像（机器树与下拉框联动，见 render）
    pub machine_sel: String,
    pub editing_images: bool,
    pub editor_text: String,
    pub editor_workdir: String,
    pub editor_fetching: bool,
}

pub(crate) fn render(app: &mut App, ui: &mut egui::Ui) {
    ui.horizontal(|ui| {
        ui.label("目标机器：");
        // 与左侧机器树联动：共用全局选择 app.selected（单一选择源，双向同步）——
        // 树里点了机器，本页下拉跟着切；本页切换，树的选中高亮与日志页签也跟随
        let mut sel = app
            .selected
            .clone()
            .or_else(|| app.state.machines.first().map(|m| m.id.clone()))
            .unwrap_or_default();
        machine_combo(ui, "backup_machine", &app.state.machines, &mut sel);
        if !sel.is_empty() {
            if app.selected.as_deref() != Some(sel.as_str()) {
                app.selected = Some(sel.clone());
            }
            app.backup.machine_sel = sel;
        }
        ui.label(egui::RichText::new(
            "源机：gen/check/export；汇总机：部署私服 + import；各机器：client 接入 / push 直推",
        ).weak());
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
    // 底部留 8px：滚动区顶到边界会盖住日志面板拖动条的命中区（同 K8s 管理页）
    egui::Frame::new()
        .outer_margin(egui::Margin { bottom: 8, ..Default::default() })
        .show(ui, |ui| {
            egui::ScrollArea::vertical().auto_shrink([false, false]).show(ui, |ui| {
                for step in &registry {
                    if !step.id.starts_with("bk-") {
                        continue;
                    }
                    crate::ui::wizard::step_card(app, ui, &app.backup.machine_sel.clone(), step);
                    ui.add_space(4.0);
                }
            });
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
