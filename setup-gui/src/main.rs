//! Linux 装机助手 —— Rust + egui 桌面应用
//!
//! 用法：
//!   linux-setup-gui           # 正常模式（SSH 连接真实机器）

#![cfg_attr(not(debug_assertions), windows_subsystem = "windows")]

mod app;
mod history;
mod jobs;
mod model;
mod scripts;
mod selftest;
mod settings;
mod ssh;
mod steps;
mod ui;
mod util;

use std::sync::Arc;

fn main() -> eframe::Result<()> {
    let args: Vec<String> = std::env::args().skip(1).collect();
    if args.first().map(|a| a.as_str()) == Some("--selftest") {
        std::process::exit(selftest::run(&args[1..]));
    }

    let viewport = egui::ViewportBuilder::default()
        .with_inner_size([1380.0, 880.0])
        .with_min_inner_size([1080.0, 640.0]);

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

    if loaded_regular {
        // 中文字体放最前：拉丁字形也由它出（界面统一观感），默认字体兜底缺字
        let prop = defs.families.get_mut(&egui::FontFamily::Proportional).unwrap();
        prop.insert(0, "cn".to_string());
        let mono = defs.families.get_mut(&egui::FontFamily::Monospace).unwrap();
        mono.push("cn".to_string()); // 日志里的中文走兜底
        if loaded_bold {
            let bold = defs.families.entry(egui::FontFamily::Name("bold".into())).or_default();
            bold.push("cn-bold".to_string());
        }
    }
    ctx.set_fonts(defs);
}
