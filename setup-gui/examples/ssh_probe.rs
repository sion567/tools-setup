//! 临时诊断工具：用与 GUI 相同的 russh 复现 SSH 连接问题，逐阶段打点。
//!
//! 模式一（单命令）: cargo run --example ssh_probe -- exec <host> <port> <user> [cmd]
//! 模式二（复刻 GUI 执行序列）: cargo run --example ssh_probe -- gui <host> <port> <user>
//!   依次执行 resolve_home 预检 → 完整探测命令 → 同一连接再跑一次（模拟连接池复用）
//! 密码从环境变量 SSH_PROBE_PW 读取（避免进命令行与日志）。

use anyhow::{anyhow, Result};
use russh::client::{AuthResult, Handler};
use std::time::{Duration, Instant};

struct AcceptAll;
impl Handler for AcceptAll {
    type Error = russh::Error;
    async fn check_server_key(
        &mut self,
        _k: &russh::keys::PublicKeyOrCertificate,
    ) -> Result<bool, Self::Error> {
        Ok(true)
    }
}

fn log(t0: &Instant, msg: impl std::fmt::Display) {
    println!("[{:>6.1}s] {msg}", t0.elapsed().as_secs_f32());
}

/// GUI 探测步骤的实际命令（DETECT_CMD + health_cmd，设置取自 state.json 默认值）
const GUI_DETECT: &str = concat!(
    "cat /etc/os-release 2>/dev/null; echo ---ARCH---; uname -m; ",
    "echo ---ROUTE---; ip -4 route get 1.1.1.1 2>/dev/null | head -1",
    "; echo ---HEALTH---; ",
    "echo ---DIRECT---; curl -sI --connect-timeout 5 --max-time 8 'https://mirrors.aliyun.com' 2>&1 | head -1; ",
    "echo ---PROXYTCP---; timeout 3 bash -c 'exec 3<>/dev/tcp/192.168.40.198/8888' 2>/dev/null && echo OPEN || echo CLOSED; ",
    "echo ---PROXY---; curl -sI --connect-timeout 5 --max-time 8 -x 'http://puser:Password123%21@192.168.40.198:8888' 'https://mirrors.aliyun.com' 2>&1 | head -1; ",
    "echo ---END---"
);

/// 在给定连接上跑一条命令，打点输出与事件
async fn run_exec(
    t0: &Instant,
    h: &mut russh::client::Handle<AcceptAll>,
    label: &str,
    cmd: &str,
    max_wait: u64,
) -> Result<usize> {
    let mut ch = h
        .channel_open_session()
        .await
        .map_err(|e| anyhow!("{label}: 打开通道失败: {e}"))?;
    ch.exec(true, cmd.as_bytes())
        .await
        .map_err(|e| anyhow!("{label}: exec 失败: {e}"))?;
    // sudo -S 场景：经 stdin 喂密码（环境变量 SSH_PROBE_STDIN）
    if let Ok(sin) = std::env::var("SSH_PROBE_STDIN") {
        if !sin.is_empty() {
            ch.data(format!("{sin}\n").as_bytes()).await?;
            log(t0, "已喂 stdin（sudo -S 密码）");
        }
    }
    log(t0, format!("{label}: exec 已发出（最长等 {max_wait}s）"));

    let deadline = tokio::time::Instant::now() + Duration::from_secs(max_wait);
    let mut got = 0usize;
    loop {
        tokio::select! {
            msg = ch.wait() => match msg {
                Some(russh::ChannelMsg::Data { data }) => {
                    got += data.len();
                    print!("{}", String::from_utf8_lossy(&data));
                }
                Some(russh::ChannelMsg::ExtendedData { data, .. }) => {
                    got += data.len();
                    eprint!("{}", String::from_utf8_lossy(&data));
                }
                Some(russh::ChannelMsg::ExitStatus { exit_status }) => {
                    println!();
                    log(t0, format!("{label}: 退出码 {exit_status}"));
                }
                Some(russh::ChannelMsg::Eof) => log(t0, format!("{label}: EOF")),
                Some(russh::ChannelMsg::Close) | None => {
                    log(t0, format!("{label}: 通道关闭（收到 {got} 字节）"));
                    break;
                }
                Some(other) => log(t0, format!("{label}: 其他事件 {other:?}")),
            },
            _ = tokio::time::sleep_until(deadline) => {
                println!();
                log(t0, format!("{label}: 等待超时（收到 {got} 字节）★复现"));
                let _ = ch.close().await;
                break;
            }
        }
    }
    Ok(got)
}

#[tokio::main]
async fn main() -> Result<()> {
    let mut args = std::env::args().skip(1);
    let mode = args.next().unwrap_or_else(|| "exec".into());
    let host = args.next().ok_or_else(|| anyhow!("缺少 host"))?;
    let port: u16 = args.next().unwrap_or_else(|| "22".into()).parse()?;
    let user = args.next().ok_or_else(|| anyhow!("缺少 user"))?;
    let pw = std::env::var("SSH_PROBE_PW").unwrap_or_default();
    let t0 = Instant::now();

    // 与 GUI real.rs 完全一致的超时配置（0.67 起 Config 带 #[non_exhaustive]）
    let mut cfg = russh::client::Config::default();
    cfg.inactivity_timeout = Some(Duration::from_secs(1800));
    cfg.keepalive_interval = Some(Duration::from_secs(20));
    cfg.keepalive_max = 6;
    let config = std::sync::Arc::new(cfg);
    log(&t0, format!("连接 {host}:{port}（模式 {mode}）…"));
    let mut h = russh::client::connect(config, (host.as_str(), port), AcceptAll)
        .await
        .map_err(|e| anyhow!("连接/握手失败: {e}"))?;
    log(&t0, "握手完成");

    let res = h
        .authenticate_password(&user, &pw)
        .await
        .map_err(|e| anyhow!("认证过程异常: {e}"))?;
    log(&t0, format!("认证结果: {res:?}"));
    anyhow::ensure!(matches!(res, AuthResult::Success), "认证被拒");

    match mode.as_str() {
        "gui" => {
            // 1) resolve_home 预执行（GUI 每次 run_job 前都会跑）
            run_exec(&t0, &mut h, "home预检", "printf '%s' \"$HOME\"", 10).await?;
            // 2) 完整探测命令
            let g1 = run_exec(&t0, &mut h, "探测1", GUI_DETECT, 45).await?;
            // 3) 同一连接再跑一次（模拟连接池复用）
            let g2 = run_exec(&t0, &mut h, "探测2(复用)", GUI_DETECT, 45).await?;
            if g1 == 0 || g2 == 0 {
                anyhow::bail!("至少一段零输出 —— 已在本机复现 GUI 现象");
            }
            log(&t0, "两段执行都有输出，未复现");
        }
        _ => {
            let cmd = args.next().unwrap_or_else(|| "uname -a".into());
            run_exec(&t0, &mut h, "exec", &cmd, 15).await?;
        }
    }
    let _ = h.disconnect(russh::Disconnect::ByApplication, "done", "en").await;
    Ok(())
}
