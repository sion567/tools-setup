use std::env;
use std::path::{Path, PathBuf};
use std::process::Command;

fn find_bash() -> Option<PathBuf> {
    if let Ok(p) = env::var("GIT_BASH") {
        let path = PathBuf::from(p);
        if path.is_file() {
            return Some(path);
        }
    }
    if Command::new("bash").arg("--version").output().is_ok() {
        return Some(PathBuf::from("bash"));
    }
    let mut roots = Vec::new();
    if let Ok(pf) = env::var("ProgramFiles") {
        roots.push(pf);
    }
    if let Ok(pf) = env::var("ProgramFiles(x86)") {
        roots.push(pf);
    }
    roots.push(r"C:\Program Files".to_string());
    for root in roots {
        for rel in [r"Git\bin\bash.exe", r"Git\usr\bin\bash.exe"] {
            let path = Path::new(&root).join(rel);
            if path.is_file() {
                return Some(path);
            }
        }
    }
    None
}

fn main() {
    let manifest = PathBuf::from(env::var("CARGO_MANIFEST_DIR").expect("CARGO_MANIFEST_DIR"));
    // 让 icons 等相对路径与从 setup-gui/ 目录构建时行为一致
    env::set_current_dir(&manifest).expect("cannot chdir to CARGO_MANIFEST_DIR");
    let tools = manifest.parent().expect("manifest parent").join("tools");
    let gen_script = tools.join("gen-setup.sh");

    println!("cargo:rerun-if-changed={}", gen_script.display());
    println!(
        "cargo:rerun-if-changed={}",
        tools.join("script-src").display()
    );
    // 盯着生成物：有人手改产物时，build.rs 会重新生成并覆盖，保证内嵌内容来自源片段
    let scripts = tools.parent().expect("tools parent").join("scripts");
    for name in ["setup-deb.sh", "setup-rhel.sh", "kvm-setup.sh"] {
        println!("cargo:rerun-if-changed={}", scripts.join(name).display());
    }
    println!("cargo:rerun-if-changed={}", manifest.join("src").display());
    println!(
        "cargo:rerun-if-changed={}",
        manifest.join("assets/app.ico").display()
    );
    println!(
        "cargo:rerun-if-changed={}",
        manifest.join("Cargo.toml").display()
    );

    // 编译前先按源片段重新生成 scripts/ 下的三份自包含脚本，保证内嵌内容永远最新。
    // 只想快速编 GUI、跳过生成时可设 SKIP_GEN_SETUP=1。
    if env::var("SKIP_GEN_SETUP").as_deref() != Ok("1") {
        let bash = find_bash().expect(
            "cannot find bash for tools/gen-setup.sh; install Git for Windows or set GIT_BASH",
        );
        let status = Command::new(&bash)
            .arg(&gen_script)
            .status()
            .expect("failed to start bash for tools/gen-setup.sh");
        assert!(
            status.success(),
            "tools/gen-setup.sh failed with status {status}"
        );
    }

    // Windows：把 assets/app.ico 嵌入 exe 资源（资源管理器/任务栏/窗口标题栏图标）
    if env::var("CARGO_CFG_TARGET_OS").as_deref() == Ok("windows") {
        let mut res = winresource::WindowsResource::new();
        res.set_icon("assets/app.ico");
        res.compile().expect("嵌入应用图标失败（assets/app.ico）");
    }
}
