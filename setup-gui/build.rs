fn main() {
    // Windows：把 assets/app.ico 嵌入 exe 资源（资源管理器/任务栏/窗口标题栏图标）
    if std::env::var("CARGO_CFG_TARGET_OS").as_deref() == Ok("windows") {
        let mut res = winresource::WindowsResource::new();
        res.set_icon("assets/app.ico");
        res.compile().expect("嵌入应用图标失败（assets/app.ico）");
    }
}
