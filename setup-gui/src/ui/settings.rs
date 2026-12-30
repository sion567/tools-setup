//! 设置页：代理参数（注入 setup-proxy.sh）、默认值、执行参数。

use crate::app::App;

pub(crate) fn render(app: &mut App, ui: &mut egui::Ui) {
    let mut do_probe = false;
    egui::ScrollArea::vertical().auto_shrink([false, false]).show(ui, |ui| {
        let mut dirty = false;
        let s = &mut app.settings_draft;

        ui.heading("代理服务器（注入 setup-proxy.sh 头部常量）");
        ui.label(egui::RichText::new("脚本里代理参数是硬编码常量；GUI 在上传前自动替换为这里的值。").weak());
        egui::Grid::new("proxy_grid").num_columns(2).spacing([10.0, 5.0]).show(ui, |ui| {
            ui.label("主机");
            field(ui, &mut dirty, &mut s.proxy.host);
            ui.end_row();
            ui.label("HTTP 端口");
            num_u16(ui, &mut dirty, &mut s.proxy.http_port);
            ui.end_row();
            ui.label("SOCKS 端口");
            num_u16(ui, &mut dirty, &mut s.proxy.socks_port);
            ui.end_row();
            ui.label("用户");
            field(ui, &mut dirty, &mut s.proxy.user);
            ui.end_row();
            ui.label("密码");
            let mut pw = s.proxy.password_plain.clone();
            if ui.add(egui::TextEdit::singleline(&mut pw).password(true).desired_width(220.0)).changed() {
                s.proxy.password_plain = pw;
                dirty = true;
            }
            ui.end_row();
            ui.label("no_proxy");
            field(ui, &mut dirty, &mut s.proxy.no_proxy)
                .on_hover_text("写具体主机名/IP，不要用 CIDR（大多数工具不认）");
            ui.end_row();
        });
        ui.separator();

        ui.heading("默认参数");
        egui::Grid::new("defaults_grid").num_columns(2).spacing([10.0, 5.0]).show(ui, |ui| {
            ui.label("K8s 大版本");
            // 探测到窗口后这里是补丁号下拉；窗口外版本仍可在 popup 内手填
            let builtin: Vec<String> = crate::steps::k8s_series::BUILTIN_SERIES
                .iter()
                .map(|s| s.to_string())
                .collect();
            let empty: Vec<String> = Vec::new();
            let (series, patches) = match &app.state.k8s_series_cache {
                Some(c) if !c.series.is_empty() => (&c.series, &c.patches),
                _ => (&builtin, &empty),
            };
            let opts = crate::steps::k8s_series::window_options(series, patches);
            let sel = if s.k8s_series.trim().is_empty() {
                "跟随默认（最新）".to_string()
            } else {
                opts.iter()
                    .find(|(v, _)| *v == s.k8s_series)
                    .map(|(_, l)| l.clone())
                    .unwrap_or_else(|| s.k8s_series.clone())
            };
            egui::ComboBox::from_id_salt("settings_k8s_series")
                .selected_text(sel)
                .width(220.0)
                .show_ui(ui, |ui| {
                    if ui
                        .selectable_value(&mut s.k8s_series, String::new(), "跟随默认（最新）")
                        .changed()
                    {
                        dirty = true;
                    }
                    for (v, l) in &opts {
                        if ui.selectable_value(&mut s.k8s_series, v.clone(), l).changed() {
                            dirty = true;
                        }
                    }
                    ui.separator();
                    ui.label(egui::RichText::new("自定义（窗口外版本）：").weak());
                    field(ui, &mut dirty, &mut s.k8s_series);
                });
            ui.end_row();
            // 版本窗口：探测结果缓存在 state.json，向导/运维台的 series 下拉动态跟随；
            // 探测只向上找更新的系列（steps/k8s_series.rs），失败保守沿用现有清单
            ui.label("版本窗口");
            ui.horizontal(|ui| {
                if app.k8s_probing {
                    ui.spinner();
                    ui.label("探测中…");
                } else if ui.button("探测 pkgs.k8s.io 最新窗口").clicked() {
                    do_probe = true;
                }
                match &app.state.k8s_series_cache {
                    Some(c) => {
                        let when = chrono::DateTime::from_timestamp(c.checked_at, 0)
                            .map(|d| {
                                d.with_timezone(&chrono::Local).format("%Y-%m-%d %H:%M").to_string()
                            })
                            .unwrap_or_default();
                        let shown = if c.patches.iter().any(|p| !p.is_empty()) {
                            c.patches.join(" / ")
                        } else {
                            c.series.join(" / ")
                        };
                        ui.label(egui::RichText::new(format!("缓存：{shown}（{when}）")).weak());
                    }
                    None => {
                        ui.label(egui::RichText::new("未探测过：下拉用编译时内置清单").weak());
                    }
                };
            });
            ui.end_row();
            if let Some(msg) = &app.k8s_probe_msg {
                ui.label("");
                ui.label(egui::RichText::new(msg).weak());
                ui.end_row();
            }
            ui.label("Pod CIDR");
            field(ui, &mut dirty, &mut s.pod_cidr);
            ui.end_row();
            ui.label("默认 DNS");
            field(ui, &mut dirty, &mut s.default_dns);
            ui.end_row();
            ui.label("默认 NTP 服务器");
            field_w(ui, &mut dirty, &mut s.ntp_servers, 320.0)
                .on_hover_text("逗号分隔；仅作为时间同步步骤参数的默认值（按机器保存、可在卡片里单独覆盖）；内网可填如 192.168.40.198");
            ui.end_row();
            ui.label("体检 URL");
            field(ui, &mut dirty, &mut s.health_url);
            ui.end_row();
        });
        ui.separator();

        ui.heading("镜像加速器（注入 setup-registry-client.sh 头部常量）");
        ui.label(
            egui::RichText::new(
                "Docker / K8s 两处「设置公共加速器」步骤地址留空时用它配各自的 docker.io mirror；\
                 卡片里填了地址则以卡片为准。逗号或空格分隔可配多个，按列出顺序回退（重复执行整份替换）。\
                 GUI 在上传脚本前注入。哪个项目组用哪个，点对应步骤即可。",
            )
            .weak(),
        );
        egui::Grid::new("accel_grid").num_columns(2).spacing([10.0, 5.0]).show(ui, |ui| {
            ui.label("加速器地址");
            // 加速器常填多个 URL，比默认 220px 的单行输入宽一倍以上
            field_w(ui, &mut dirty, &mut s.accelerator, 480.0)
                .on_hover_text("如 https://docker.1ms.run 或多个：https://a.example https://b.example");
            ui.end_row();
        });
        ui.separator();

        ui.heading("执行参数");
        egui::Grid::new("exec_grid").num_columns(2).spacing([10.0, 5.0]).show(ui, |ui| {
            ui.label("总超时（秒）");
            num_field(ui, &mut dirty, &mut s.exec_timeout_secs, 1_000_000.0);
            ui.end_row();
            ui.label("无输出看门狗（秒）");
            num_field(ui, &mut dirty, &mut s.no_output_watchdog_secs, 100_000.0)
                .on_hover_text("超过该时长没有任何输出则中止作业；netplan 类操作不受此限制");
            ui.end_row();
            ui.label("并行作业上限");
            num_field(ui, &mut dirty, &mut s.max_parallel, 64.0);
            ui.end_row();
            ui.label("自定义脚本目录");
            let mut d = s.custom_scripts_dir.clone().unwrap_or_default();
            if ui.add(egui::TextEdit::singleline(&mut d).desired_width(300.0)).changed() {
                s.custom_scripts_dir = if d.is_empty() { None } else { Some(d) };
                dirty = true;
            }
            ui.end_row();
        });
        ui.separator();

        ui.heading("标准重试（注入脚本环境变量 RETRY_MAX / RETRY_MODE / RETRY_INTERVAL）");
        ui.label(
            egui::RichText::new(
                "镜像拉取/同步等带标准重试模块的脚本在上传前注入这些默认值；\
                 远端命令显式设置的 RETRY_* 环境变量优先于这里。",
            )
            .weak(),
        );
        egui::Grid::new("retry_grid").num_columns(2).spacing([10.0, 5.0]).show(ui, |ui| {
            ui.label("最大尝试次数（含首次）");
            num_field(ui, &mut dirty, &mut s.retry_max, 20.0)
                .on_hover_text("RETRY_MAX；1 = 不重试");
            ui.end_row();
            ui.label("重试模式");
            let mode_label = if s.retry_mode == "fixed" {
                "等时重试（每次固定间隔）"
            } else {
                "指数退避（2s → 4s → 8s…）"
            };
            egui::ComboBox::from_id_salt("settings_retry_mode")
                .selected_text(mode_label)
                .width(220.0)
                .show_ui(ui, |ui| {
                    if ui
                        .selectable_value(&mut s.retry_mode, "exp".to_string(), "指数退避（exp）")
                        .changed()
                    {
                        dirty = true;
                    }
                    if ui
                        .selectable_value(&mut s.retry_mode, "fixed".to_string(), "等时重试（fixed）")
                        .changed()
                    {
                        dirty = true;
                    }
                });
            ui.end_row();
            ui.label("基准间隔（秒）");
            num_field(ui, &mut dirty, &mut s.retry_interval_secs, 600.0)
                .on_hover_text("RETRY_INTERVAL；指数退避下按 基准、2×基准、4×基准… 递增；等时重试固定为该间隔");
            ui.end_row();
        });
        ui.separator();

        ui.heading("存储");
        ui.label(format!("状态文件: {}", app.state_path.display()));
        ui.label(egui::RichText::new(if crate::secrets::store().available() {
            "密码不写入 state.json：勾选「记住密码/口令」的机器密码、私钥口令、VM 登录凭据与代理密码\
             都保存在系统钥匙串里（Windows 凭据管理器），启动时取回。"
        } else {
            "系统钥匙串不可用：state.json 为明文 JSON，密码仅在勾选「记住密码/口令」时写入。"
        }).weak());
        ui.separator();

        let dirty_now = dirty;
        let draft = app.settings_draft.clone();
        ui.horizontal(|ui| {
            if ui.button(egui::RichText::new("保存设置").strong()).clicked() {
                let maxp = draft.max_parallel.max(1);
                app.state.settings = draft.clone();
                app.jobs.set_parallel(maxp);
                app.mark_dirty();
                app.settings_dirty = false;
                app.toast("设置已保存（并行上限即时生效）");
            }
            if ui.button("还原未保存修改").clicked() {
                app.settings_draft = app.state.settings.clone();
                app.settings_dirty = false;
                app.toast("已还原");
            }
            if dirty_now {
                ui.label(egui::RichText::new("有未保存修改").color(egui::Color32::from_rgb(240, 190, 90)));
            }
        });
    });
    if do_probe {
        app.probe_k8s_series(ui.ctx().clone());
    }
}

fn field<'a>(ui: &'a mut egui::Ui, dirty: &mut bool, value: &'a mut String) -> egui::Response {
    field_w(ui, dirty, value, 220.0)
}

/// 同 field，宽度可调（加速器等长内容输入用）
fn field_w<'a>(
    ui: &'a mut egui::Ui,
    dirty: &mut bool,
    value: &'a mut String,
    width: f32,
) -> egui::Response {
    let resp = ui.add(egui::TextEdit::singleline(value).desired_width(width));
    if resp.changed() {
        *dirty = true;
    }
    resp
}

fn num_field<N: egui::emath::Numeric>(
    ui: &mut egui::Ui,
    dirty: &mut bool,
    value: &mut N,
    max: f64,
) -> egui::Response {
    let resp = ui.add(egui::DragValue::new(value).range(1.0..=max).speed(0.5));
    if resp.changed() {
        *dirty = true;
    }
    resp
}

fn num_u16(ui: &mut egui::Ui, dirty: &mut bool, value: &mut u16) -> egui::Response {
    let mut v = *value as u32;
    let resp = ui.add(egui::DragValue::new(&mut v).range(1..=65535).speed(0.5));
    if resp.changed() {
        *value = v as u16;
        *dirty = true;
    }
    resp
}
