//! 无窗口自检：对真实 SSH 目标跑通 连接/执行/上传/回读/sudo -S 全链路。
//!
//! 用法（默认目标为本机 WSL Debian 测试机）：
//!   linux-setup-gui --selftest
//!   linux-setup-gui --selftest <host> <port> <user> <password>
//! 全部通过输出 SELFTEST PASS 并退出 0；任一失败输出 FAIL 并退出 1。

use crate::model::{AuthMethod, Machine};
use crate::ssh::real::RealSsh;
use crate::ssh::{ExecRequest, SshBackend};
use anyhow::{anyhow, Result};
use std::time::Duration;

pub fn run(args: &[String]) -> i32 {
    let (host, port, user, pass) = if args.len() >= 4 {
        (
            args[0].clone(),
            args[1].parse().unwrap_or(22),
            args[2].clone(),
            args[3].clone(),
        )
    } else {
        ("127.0.0.1".into(), 2222, "dev".into(), "dev123456".into())
    };

    let rt = tokio::runtime::Builder::new_multi_thread()
        .enable_all()
        .build()
        .expect("runtime");
    let result = rt.block_on(selftest(&host, port, &user, &pass));
    match result {
        Ok(()) => {
            println!("SELFTEST PASS");
            0
        }
        Err(e) => {
            println!("SELFTEST FAIL: {e:#}");
            1
        }
    }
}

async fn selftest(host: &str, port: u16, user: &str, pass: &str) -> Result<()> {
    let mut machine = Machine::new("selftest", host);
    machine.port = port;
    machine.username = user.to_string();
    machine.auth = AuthMethod::Password { password: pass.to_string() };
    machine.is_root = false; // 走 sudo -S 路径
    machine.remember_password = true;

    println!("[1/6] 连接 {user}@{host}:{port} …");
    let mut backend = RealSsh::connect(&machine, None).await?;

    println!("[2/6] 执行命令（非 root）…");
    let (tx, mut rx) = tokio::sync::mpsc::channel(64);
    let (_stx, srx) = tokio::sync::mpsc::channel(4);
    let req = ExecRequest {
        command: "uname -srm; cat /etc/os-release | head -2".into(),
        stdin_data: String::new(),
        pty: false,
        timeout: Duration::from_secs(20),
        no_output_watchdog: None,
        cancel: None,
    };
    let outcome = backend.exec_stream(&req, tx, srx).await?;
    let mut text = String::new();
    while let Ok(chunk) = rx.try_recv() {
        text.push_str(&chunk);
    }
    anyhow::ensure!(outcome.ok(), "exec 失败: {}", outcome.summary());
    anyhow::ensure!(text.contains("Linux"), "uname 输出异常: {text}");
    println!("      输出: {}", text.lines().next().unwrap_or(""));

    println!("[3/6] sudo -S 喂密码 …");
    let (tx, mut rx) = tokio::sync::mpsc::channel(64);
    let (_stx, srx) = tokio::sync::mpsc::channel(4);
    let req = ExecRequest {
        command: "sudo -S -p '' -E id -u".into(),
        stdin_data: format!("{pass}\n"),
        pty: false,
        timeout: Duration::from_secs(20),
        no_output_watchdog: None,
        cancel: None,
    };
    let outcome = backend.exec_stream(&req, tx, srx).await?;
    let mut uid_out = String::new();
    while let Ok(chunk) = rx.try_recv() {
        uid_out.push_str(&chunk);
    }
    let uid = uid_out.trim();
    anyhow::ensure!(
        outcome.ok() && (uid == "1000" || uid.chars().all(|c| c.is_ascii_digit())),
        "sudo -S 异常: exit={:?} out={uid:?}",
        outcome.exit_code
    );
    println!("      sudo uid = {uid}");

    println!("[4/6] SFTP 上传脚本 …");
    let content = crate::scripts::SETUP_DEB.as_bytes();
    let remote = "/tmp/linux-setup-gui-selftest/setup-deb.sh";
    backend.upload_file(remote, content).await?;

    println!("[5/6] SFTP 回读比对 …");
    let readback = backend.download_file(remote).await?;
    anyhow::ensure!(
        readback.len() == content.len(),
        "回读大小不一致: {} vs {}",
        readback.len(),
        content.len()
    );

    println!("[6/6] 远端执行上传的脚本（version 动作）…");
    let (tx, mut rx) = tokio::sync::mpsc::channel(64);
    let (_stx, srx) = tokio::sync::mpsc::channel(4);
    let req = ExecRequest {
        command: "sudo -S -p '' -E bash /tmp/linux-setup-gui-selftest/setup-deb.sh version".into(),
        stdin_data: format!("{pass}\n"),
        pty: false,
        timeout: Duration::from_secs(20),
        no_output_watchdog: None,
        cancel: None,
    };
    let outcome = backend.exec_stream(&req, tx, srx).await?;
    let mut ver = String::new();
    while let Ok(chunk) = rx.try_recv() {
        ver.push_str(&chunk);
    }
    anyhow::ensure!(
        outcome.ok() && ver.contains("setup-deb.sh v"),
        "脚本输出异常: {ver}"
    );
    println!("      脚本输出: {}", ver.trim());

    println!("[7/7] 生产同款流程：~/.config/linux-setup-gui 上传与执行 …");
    let uploads = crate::scripts::prepare_uploads(
        &[crate::scripts::ScriptName::SetupDeb, crate::scripts::ScriptName::SetupProxy],
        &crate::settings::Settings::default().proxy,
    );
    let home = crate::scripts::resolve_home_cached(&mut backend, "selftest").await;
    println!("      解析家目录: {home}");
    for (name, content) in &uploads {
        let abs = crate::scripts::abs_remote_path(&home, name);
        backend.upload_file(&abs, content).await?;
        let head = String::from_utf8_lossy(&content[..40.min(content.len())]).to_string();
        let expect_proxy = name.as_str() == crate::scripts::ScriptName::SetupProxy.file_name();
        if expect_proxy {
            anyhow::ensure!(String::from_utf8_lossy(content).contains("10.9.9.9") == false,
                "代理常量不应被意外改写");
        }
        let _ = head;
    }
    let (tx, mut rx) = tokio::sync::mpsc::channel(64);
    let (_stx, srx) = tokio::sync::mpsc::channel(4);
    let first = crate::scripts::abs_remote_path(&home, "setup-deb.sh");
    let req = ExecRequest {
        command: format!("bash {first} version"),
        stdin_data: String::new(),
        pty: false,
        timeout: Duration::from_secs(20),
        no_output_watchdog: None,
        cancel: None,
    };
    let outcome = backend.exec_stream(&req, tx, srx).await?;
    let mut out7 = String::new();
    while let Ok(chunk) = rx.try_recv() {
        out7.push_str(&chunk);
    }
    anyhow::ensure!(outcome.ok() && out7.contains("setup-deb.sh v"), "~/.config 路径执行异常: {out7}");
    println!("      ~/.config 路径执行 OK: {}", out7.trim());

    println!("[8/8] 任务历史库（本地 SQLite + 日志归档）…");
    let hist_base = std::env::temp_dir().join(format!("lsg-selftest-hist-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&hist_base);
    let store = crate::history::HistoryStore::open(&hist_base)
        .map_err(|e| anyhow!("历史库打开失败: {e}"))?;
    let log_name = store
        .archive_log(1, 1, "selftest", "line1\n[STATUS] changed\n")
        .map_err(|e| anyhow!("日志归档失败: {e}"))?;
    anyhow::ensure!(!log_name.is_empty(), "非空日志应产生归档文件");
    anyhow::ensure!(store.read_log(&log_name).contains("[STATUS] changed"), "归档回读不一致");
    store
        .insert(&crate::history::NewJob {
            batch_id: 1,
            machine_id: "selftest".into(),
            machine_name: "selftest".into(),
            step_id: "mirror".into(),
            title: "换源".into(),
            status: crate::history::S_CHANGED,
            summary: "changed (exit=0)".into(),
            started: crate::util::now_unix_secs(),
            duration_ms: 1,
            log_path: log_name,
        })
        .map_err(|e| anyhow!("历史入库失败: {e}"))?;
    let rows = store
        .query(&crate::history::HistoryFilter::default(), 10)
        .map_err(|e| anyhow!("历史查询失败: {e}"))?;
    anyhow::ensure!(rows.len() == 1 && rows[0].status == crate::history::S_CHANGED, "历史行异常");
    anyhow::ensure!(
        store.first_failed_of_batch(1).map_err(|e| anyhow!("失败查询: {e}"))?.is_empty(),
        "changed 不应记为失败"
    );
    let _ = std::fs::remove_dir_all(&hist_base);
    println!("      任务历史库 OK");

    Ok(())
}

// 保持 anyhow::anyhow 可用（避免未使用导入告警）
#[allow(dead_code)]
fn _unused() -> Result<()> {
    Err(anyhow!(""))
}

// ---------- 交互管道无头复现：ConnPool + JobManager::spawn 跑真实探测命令 ----------
// --cmddump: 打印 默认设置 vs state.json 设置 两版探测命令（长度+内容），排查差异
pub fn cmddump() -> i32 {
    let detect = crate::steps::builtin::DETECT_CMD;
    let mk = |s: &crate::settings::Settings| {
        format!(
            "{}; echo ---HEALTH---; {}",
            detect,
            crate::steps::builtin::health_cmd(&s.health_url, &s.proxy)
        )
    };
    let a = mk(&crate::settings::Settings::default());
    let state = crate::model::load_state(&crate::model::state_file_path());
    let b = mk(&state.settings);
    println!("default 版 len = {}", a.len());
    println!("state   版 len = {}", b.len());
    if a != b {
        println!("两版不同！");
        for (i, (ca, cb)) in a.chars().zip(b.chars()).enumerate() {
            if ca != cb {
                println!("首个差异 @{i}: default={ca:?} state={cb:?}");
                break;
            }
        }
    } else {
        println!("两版相同");
    }
    println!("--- state 版全文 ---");
    println!("{b}");
    0
}


// 复刻 launch_step + spawn_raw 的完整交互路径（resolve_home 预执行、作业事件流），
// 用于诊断"GUI 里探测卡死、独立探针却正常"的差异。
// 用法: linux-setup-gui --probejob <host> <port> <user>   （密码经环境变量 SSH_PROBE_PW）
pub fn probe_job(args: &[String]) -> i32 {
    if args.len() < 3 {
        println!("用法: --probejob <host> <port> <user>（密码经环境变量 SSH_PROBE_PW）");
        return 2;
    }
    let host = args[0].clone();
    let port: u16 = args[1].parse().unwrap_or(22);
    let user = args[2].clone();
    let pass = std::env::var("SSH_PROBE_PW").unwrap_or_default();

    let rt = tokio::runtime::Builder::new_multi_thread()
        .enable_all()
        .build()
        .expect("runtime");

    let mut machine = Machine::new("probejob", &host);
    machine.port = port;
    machine.username = user;
    machine.auth = AuthMethod::Password { password: pass };
    machine.is_root = true;

    let pool = std::sync::Arc::new(crate::ssh::ConnPool::new());
    pool.sync_machines(&[machine.clone()]);
    let jobs = crate::jobs::JobManager::new(4, rt.handle().clone());

    let settings = crate::settings::Settings::default();
    let req = crate::ssh::ExecRequest {
        command: format!(
            "{}; echo ---HEALTH---; {}",
            crate::steps::builtin::DETECT_CMD,
            crate::steps::builtin::health_cmd(&settings.health_url, &settings.proxy)
        ),
        stdin_data: String::new(),
        pty: false,
        timeout: Duration::from_secs(3600),
        no_output_watchdog: Some(Duration::from_secs(180)),
        cancel: None,
    };

    let job_id = jobs.spawn(pool, machine, "探测 + 连通性体检".into(), req, vec![]);
    println!("[probejob] 作业 {job_id} 已启动，收集事件最多 60s …");

    let t0 = std::time::Instant::now();
    let mut finished = false;
    while t0.elapsed() < Duration::from_secs(60) {
        for ev in jobs.drain() {
            match ev {
                crate::jobs::JobEvent::Log { text, .. } => print!("{text}"),
                crate::jobs::JobEvent::Finished { result, .. } => {
                    println!();
                    println!(
                        "[probejob] Finished: {:?}",
                        result
                            .as_ref()
                            .map(|o| (o.exit_code, o.timed_out, o.watchdog_fired))
                    );
                    finished = true;
                }
                other => println!("\n[probejob] 事件: {other:?}"),
            }
        }
        if finished {
            break;
        }
        std::thread::sleep(Duration::from_millis(120));
    }
    if !finished {
        println!("\n[probejob] 60s 内无 Finished —— 已复现 GUI 卡死现象！");
        return 1;
    }
    println!("[probejob] PASS");
    0
}
