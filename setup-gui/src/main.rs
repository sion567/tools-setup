//! Linux 装机助手 —— Rust + egui 桌面应用
//!
//! 用法：
//!   linux-setup-gui           # 正常模式（SSH 连接真实机器）

#![cfg_attr(not(debug_assertions), windows_subsystem = "windows")]

mod adhoc_guard;
mod app;
mod config_io;
mod history;
mod inventory;
mod jobs;
mod model;
mod netguard;
mod scripts;
mod secrets;
mod selftest;
mod settings;
mod ssh;
mod steps;
mod ui;
mod util;

use std::sync::Arc;

/// russh（tracing 生态）日志全量写入指定文件，覆盖写入
fn init_trace_log_at(file_name: &str) {
    let base = crate::model::state_file_path()
        .parent()
        .map(|p| p.to_path_buf())
        .unwrap_or_else(std::env::temp_dir);
    let path = base.join(file_name);
    let Ok(file) = std::fs::File::create(&path) else {
        eprintln!("[warn] 追踪日志无法创建: {}", path.display());
        return;
    };
    let _ = tracing_subscriber::fmt()
        .with_writer(std::sync::Mutex::new(file))
        .with_max_level(tracing_subscriber::filter::LevelFilter::TRACE)
        .with_ansi(false)
        .try_init();
}

/// russh（tracing 生态）日志全量写入 state 目录 trace.log，覆盖写入
fn init_trace_log() {
    init_trace_log_at("trace.log");
}

/// 窗口/任务栏图标（exe 资源图标只覆盖资源管理器，标题栏需运行时设置）
fn window_icon() -> egui::IconData {
    let img = image::load_from_memory(include_bytes!("../assets/icon_64.png"))
        .expect("内置图标解码失败")
        .to_rgba8();
    egui::IconData {
        width: img.width(),
        height: img.height(),
        rgba: img.into_raw(),
    }
}

fn main() -> eframe::Result<()> {
    let args: Vec<String> = std::env::args().skip(1).collect();
    if args.first().map(|a| a.as_str()) == Some("--selftest") {
        std::process::exit(selftest::run(&args[1..]));
    }
    if args.first().map(|a| a.as_str()) == Some("--probejob") {
        init_trace_log_at("probejob-trace.log");
        std::process::exit(selftest::probe_job(&args[1..]));
    }
    if args.first().map(|a| a.as_str()) == Some("--cmddump") {
        std::process::exit(selftest::cmddump());
    }

    // russh 协议日志落盘：诊断"GUI 内 exec 无声"类问题（state 目录 trace.log）
    init_trace_log();

    let viewport = egui::ViewportBuilder::default()
        .with_inner_size([1380.0, 880.0])
        .with_min_inner_size([1080.0, 640.0])
        .with_icon(window_icon());

    // 渲染后端回退：Glow(OpenGL) → Wgpu(仅 DX12)。
    // 不尝试 Wgpu 全后端：RDP/无 GPU 会话里 Vulkan 探测可能直接崩溃；
    // DX12 经 WARP 软件适配器在远程桌面下始终可用。
    match try_run(glow_native(viewport.clone())) {
        Ok(()) => Ok(()),
        Err(e) => {
            eprintln!("Glow 渲染不可用（{e}），回退 Wgpu/仅DX12 …");
            try_run(wgpu_native(viewport, eframe::wgpu::Backends::DX12))
        }
    }
}

fn glow_native(viewport: egui::ViewportBuilder) -> eframe::NativeOptions {
    eframe::NativeOptions {
        viewport,
        renderer: eframe::Renderer::Glow,
        ..Default::default()
    }
}

fn wgpu_native(viewport: egui::ViewportBuilder, backends: eframe::wgpu::Backends) -> eframe::NativeOptions {
    let mut create = eframe::egui_wgpu::WgpuSetupCreateNew::without_display_handle();
    create.instance_descriptor.backends = backends;
    eframe::NativeOptions {
        viewport,
        renderer: eframe::Renderer::Wgpu,
        wgpu_options: eframe::egui_wgpu::WgpuConfiguration {
            wgpu_setup: eframe::egui_wgpu::WgpuSetup::CreateNew(create),
            ..Default::default()
        },
        ..Default::default()
    }
}

fn try_run(native: eframe::NativeOptions) -> eframe::Result<()> {
    eframe::run_native(
        "Linux 装机助手",
        native,
        Box::new(|cc| {
            // 本应用整套配色（日志文字/状态徽标/toast/终端）都是深色底设计。
            // egui 0.3x 默认 ThemePreference::System 跟随系统：Windows 浅色模式下
            // 面板底板变白，浅灰色的日志文字几乎不可见（"日志看不清"的根因），
            // 因此锁定深色主题，不跟随系统。
            cc.egui_ctx.set_theme(egui::ThemePreference::Dark);
            install_fonts(&cc.egui_ctx);
            Ok(Box::new(app::App::new(cc)))
        }),
    )
}

/// 加载中文字体：优先系统微软雅黑/苹方/Noto，失败则保留默认拉丁字体（界面回退英文可读）。
fn install_fonts(ctx: &egui::Context) {
    let mut defs = egui::FontDefinitions::default();

    // (字体名, 路径, ttc 集合索引)
    let candidates: &[(&str, &str, u32)] = &[
        ("cn", "C:\\Windows\\Fonts\\msyh.ttc", 0),
        ("cn", "C:\\Windows\\Fonts\\msyh.ttf", 0),
        ("cn", "C:\\Windows\\Fonts\\simhei.ttf", 0),
        ("cn", "/System/Library/Fonts/PingFang.ttc", 0),
        ("cn", "/usr/share/fonts/opentype/noto/NotoSansCJK-Regular.ttc", 0),
        ("cn", "/usr/share/fonts/truetype/wqy/wqy-microhei.ttc", 0),
        ("cn", "/usr/share/fonts/wqy-microhei/wqy-microhei.ttc", 0),
    ];
    let bold_candidates: &[(&str, &str, u32)] = &[
        ("cn-bold", "C:\\Windows\\Fonts\\msyhbd.ttc", 0),
        ("cn-bold", "/usr/share/fonts/opentype/noto/NotoSansCJK-Bold.ttc", 0),
    ];
    // 符号字体兜底：雅黑缺字形的中西文符号（✓ ▸ ⏹ ↻ 等）由它兜住，根治"方框"
    let symbol_candidates: &[(&str, &str, u32)] = &[
        ("sym", "C:\\Windows\\Fonts\\seguisym.ttf", 0),
        ("sym", "C:\\Windows\\Fonts\\segoeui.ttf", 0),
    ];

    let mut loaded_regular = false;
    for (name, path, index) in candidates {
        if let Ok(bytes) = std::fs::read(path) {
            let mut fd = egui::FontData::from_owned(bytes);
            fd.index = *index;
            defs.font_data.insert(name.to_string(), Arc::new(fd));
            loaded_regular = true;
            break;
        }
    }
    let mut loaded_bold = false;
    for (name, path, index) in bold_candidates {
        if let Ok(bytes) = std::fs::read(path) {
            let mut fd = egui::FontData::from_owned(bytes);
            fd.index = *index;
            defs.font_data.insert(name.to_string(), Arc::new(fd));
            loaded_bold = true;
            break;
        }
    }

    let mut loaded_sym = false;
    for (name, path, index) in symbol_candidates {
        if let Ok(bytes) = std::fs::read(path) {
            let mut fd = egui::FontData::from_owned(bytes);
            fd.index = *index;
            defs.font_data.insert(name.to_string(), Arc::new(fd));
            loaded_sym = true;
            break;
        }
    }

    if loaded_regular {
        // 中文字体放最前：拉丁字形也由它出（界面统一观感），默认字体兜底缺字；
        // 符号字体排在其后：雅黑缺字形（✓▸⏹↻ 等非 GBK 符号）由 Segoe UI Symbol 兜住
        let prop = defs.families.get_mut(&egui::FontFamily::Proportional).unwrap();
        prop.insert(0, "cn".to_string());
        if loaded_sym {
            prop.insert(1, "sym".to_string());
        }
        let mono = defs.families.get_mut(&egui::FontFamily::Monospace).unwrap();
        mono.push("cn".to_string()); // 日志里的中文走兜底
        if loaded_sym {
            mono.push("sym".to_string());
        }
        if loaded_bold {
            let bold = defs.families.entry(egui::FontFamily::Name("bold".into())).or_default();
            bold.push("cn-bold".to_string());
        }
    }
    ctx.set_fonts(defs);
}
