//! russh 真实实现：密码/密钥认证、流式 exec（含 PTY 与 stdin 转发）、SFTP 上传。
//!
//! 主机指纹当前采取"接受"策略（内网工具）；后续可在 Handler 里加 known-hosts 校验。

use super::{ExecOutcome, ExecRequest, SshBackend};
use crate::model::{AuthMethod, Machine};
use anyhow::{anyhow, bail, Result};
use russh::client::{AuthResult, Handler};
use russh::keys::PrivateKeyWithHashAlg;
use russh::ChannelMsg;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Arc;
use std::time::Duration;
use tokio::sync::mpsc;

struct AcceptAll;
impl Handler for AcceptAll {
    type Error = russh::Error;
    async fn check_server_key(
        &mut self,
        _server_public_key: &russh::keys::PublicKeyOrCertificate,
    ) -> Result<bool, Self::Error> {
        Ok(true)
    }
}

pub struct RealSsh {
    handle: russh::client::Handle<AcceptAll>,
    broken: Arc<AtomicBool>,
    /// 多级跳板时的中间跳会话：必须持有——Handle 全部释放会让底层连接关闭、隧道断掉
    _hops: Vec<russh::client::Handle<AcceptAll>>,
}

impl RealSsh {
    /// 连接目标机器。jumps = 跳板链（外层在前，由 ConnPool::resolve_jump_chain 沿
    /// jump_via 解析，如 x1 → vm2 → 241 得到 [241, vm2]）：
    /// 先直连 jumps[0]，逐跳经上一跳的 direct-tcpip 连下一跳并认证（各跳用各自凭据，
    /// 等价 `ssh -J hop1,hop2 目标`），最后经最内层跳板钻到目标机端口完成握手。
    pub async fn connect(machine: &Machine, jumps: &[Machine]) -> Result<Self> {
        // 0.67 起 Config 带 #[non_exhaustive]，只能 default() 后逐字段覆盖
        let mut cfg = russh::client::Config::default();
        cfg.inactivity_timeout = Some(Duration::from_secs(1800));
        cfg.keepalive_interval = Some(Duration::from_secs(20));
        cfg.keepalive_max = 6;
        let config = Arc::new(cfg);

        let mut hops_alive: Vec<russh::client::Handle<AcceptAll>> = Vec::new();
        let mut handle = match jumps.last() {
            None => {
                let addr = (machine.host.as_str(), machine.port);
                russh::client::connect(config, addr, AcceptAll)
                    .await
                    .map_err(|e| anyhow!("SSH 连接 {}:{} 失败: {e}", machine.host, machine.port))?
            }
            Some(_) => {
                // 第一跳：直连并认证
                let mut cur = Self::connect_direct(&jumps[0], &config).await.map_err(|e| {
                    anyhow!("连接跳板机「{}」({}:{}) 失败: {e}", jumps[0].name, jumps[0].host, jumps[0].port)
                })?;
                // 中间跳：经上一跳钻到下一跳并完成该跳认证
                for node in &jumps[1..] {
                    let next = Self::tunnel_connect(&cur, node, &jumps[0].name, &config).await?;
                    let mut nh = next;
                    Self::authenticate(&mut nh, node).await?;
                    hops_alive.push(std::mem::replace(&mut cur, nh));
                }
                // 最后经最内层跳板钻到目标机（目标认证统一走函数尾部）
                let last_name = jumps.last().unwrap().name.clone();
                let h = Self::tunnel_connect(&cur, machine, &last_name, &config).await?;
                hops_alive.push(cur);
                h
            }
        };

        Self::authenticate(&mut handle, machine).await?;
        Ok(Self { handle, broken: Arc::new(AtomicBool::new(false)), _hops: hops_alive })
    }

    /// 经上一跳的 direct-tcpip 隧道，在隧道上完成到下一节点的 TCP+SSH 握手（返回未认证 Handle）
    async fn tunnel_connect(
        via: &russh::client::Handle<AcceptAll>,
        node: &Machine,
        via_name: &str,
        config: &Arc<russh::client::Config>,
    ) -> Result<russh::client::Handle<AcceptAll>> {
        let channel = via
            .channel_open_direct_tcpip(
                node.host.clone(),
                node.port as u32,
                "127.0.0.1".to_string(),
                0,
            )
            .await
            .map_err(|e| {
                anyhow!("经跳板机「{via_name}」打开 {}:{} 通道失败: {e}", node.host, node.port)
            })?;
        let stream = channel.into_stream();
        russh::client::connect_stream(config.clone(), stream, AcceptAll)
            .await
            .map_err(|e| {
                anyhow!("经跳板机「{via_name}」SSH 到 {}:{} 失败: {e}", node.host, node.port)
            })
    }

    /// 直连（无跳板）并完成认证，返回裸会话 Handle
    /// （不包成 Self：中间跳的 Handle 需要在 connect 里移动/保活，Self 带 Drop 搬不动）
    async fn connect_direct(
        machine: &Machine,
        config: &Arc<russh::client::Config>,
    ) -> Result<russh::client::Handle<AcceptAll>> {
        let addr = (machine.host.as_str(), machine.port);
        let mut handle = russh::client::connect(config.clone(), addr, AcceptAll)
            .await
            .map_err(|e| anyhow!("SSH 连接 {}:{} 失败: {e}", machine.host, machine.port))?;
        Self::authenticate(&mut handle, machine).await?;
        Ok(handle)
    }

    async fn authenticate(
        handle: &mut russh::client::Handle<AcceptAll>,
        machine: &Machine,
    ) -> Result<()> {
        let auth_ok = match &machine.auth {
            AuthMethod::Password { password } => {
                let res = handle
                    .authenticate_password(&machine.username, password)
                    .await
                    .map_err(|e| anyhow!("密码认证失败: {e}"))?;
                matches!(res, AuthResult::Success)
            }
            AuthMethod::KeyFile { path, passphrase } => {
                let key = russh::keys::load_secret_key(path, passphrase.as_deref())
                    .map_err(|e| anyhow!("读取私钥 {path} 失败: {e}"))?;
                let key = PrivateKeyWithHashAlg::new(Arc::new(key), None);
                let res = handle
                    .authenticate_publickey(&machine.username, key)
                    .await
                    .map_err(|e| anyhow!("公钥认证失败: {e}"))?;
                matches!(res, AuthResult::Success)
            }
        };
        if !auth_ok {
            bail!("认证失败: {}@{}", machine.username, machine.host);
        }
        Ok(())
    }

    /// 一个简单的探活命令
    async fn probe_alive(&mut self) -> bool {
        if self.broken.load(Ordering::Relaxed) {
            return false;
        }
        match self.handle.channel_open_session().await {
            Ok(ch) => {
                if ch.exec(false, "true").await.is_ok() {
                    let _ = ch.close().await;
                    true
                } else {
                    self.broken.store(true, Ordering::Relaxed);
                    false
                }
            }
            Err(_) => {
                self.broken.store(true, Ordering::Relaxed);
                false
            }
        }
    }
}

#[async_trait::async_trait]
impl SshBackend for RealSsh {
    async fn exec_stream(
        &mut self,
        req: &ExecRequest,
        tx: mpsc::Sender<String>,
        mut stdin_rx: mpsc::Receiver<String>,
    ) -> Result<ExecOutcome> {
        self.broken.store(false, Ordering::Relaxed);
        let mut channel = self
            .handle
            .channel_open_session()
            .await
            .map_err(|e| {
                self.broken.store(true, Ordering::Relaxed);
                anyhow!("打开会话通道失败: {e}")
            })?;

        if req.pty {
            channel
                .request_pty(true, "xterm", 200, 50, 0, 0, &[])
                .await
                .map_err(|e| anyhow!("申请 PTY 失败: {e}"))?;
        }

        channel
            .exec(true, req.command.as_bytes())
            .await
            .map_err(|e| anyhow!("exec 失败: {e}"))?;

        // 预喂 stdin（sudo 密码、确认词）
        if !req.stdin_data.is_empty() {
            channel.data(&req.stdin_data.as_bytes()[..]).await?;
        }

        let deadline = tokio::time::Instant::now() + req.timeout;
        let mut watchdog_deadline = req.no_output_watchdog.map(|d| tokio::time::Instant::now() + d);
        let mut exit_code: Option<i32> = None;
        let mut saw_close = false;

        let result = loop {
            if req
                .cancel
                .as_ref()
                .map(|c| c.load(std::sync::atomic::Ordering::Relaxed))
                .unwrap_or(false)
            {
                let _ = channel.close().await;
                break ExecOutcome { exit_code: Some(130), timed_out: false, watchdog_fired: false };
            }
            tokio::select! {
                msg = channel.wait() => {
                    match msg {
                        Some(ChannelMsg::Data { data }) => {
                            let text = String::from_utf8_lossy(&data).to_string();
                            if tx.send(text).await.is_err() {
                                // 接收端已关（作业取消）
                                let _ = channel.close().await;
                                break ExecOutcome { exit_code: exit_code.or(Some(130)), timed_out: false, watchdog_fired: false };
                            }
                            if watchdog_deadline.is_some() {
                                watchdog_deadline = req.no_output_watchdog.map(|d| tokio::time::Instant::now() + d);
                            }
                        }
                        Some(ChannelMsg::ExtendedData { data, .. }) => {
                            let text = String::from_utf8_lossy(&data).to_string();
                            if tx.send(text).await.is_err() {
                                let _ = channel.close().await;
                                break ExecOutcome { exit_code: exit_code.or(Some(130)), timed_out: false, watchdog_fired: false };
                            }
                            if watchdog_deadline.is_some() {
                                watchdog_deadline = req.no_output_watchdog.map(|d| tokio::time::Instant::now() + d);
                            }
                        }
                        Some(ChannelMsg::ExitStatus { exit_status }) => {
                            exit_code = Some(exit_status as i32);
                        }
                        Some(ChannelMsg::Eof) => {}
                        Some(ChannelMsg::Close) => {
                            saw_close = true;
                        }
                        Some(_) => {}
                        None => {
                            saw_close = true;
                        }
                    }
                    if saw_close {
                        break ExecOutcome { exit_code: exit_code.or(Some(-1)), timed_out: false, watchdog_fired: false };
                    }
                }
                item = stdin_rx.recv() => {
                    if let Some(s) = item {
                        channel.data(&s.as_bytes()[..]).await?;
                    }
                }
                // 取消标记轮询：远端无输出时 select 会长期停在通道等待/超时分支，
                // 没有这个短轮询，点"停止"要等到总超时才生效
                _ = tokio::time::sleep(Duration::from_millis(120)) => {
                    if req
                        .cancel
                        .as_ref()
                        .map(|c| c.load(std::sync::atomic::Ordering::Relaxed))
                        .unwrap_or(false)
                    {
                        let _ = channel.close().await;
                        break ExecOutcome { exit_code: Some(130), timed_out: false, watchdog_fired: false };
                    }
                }
                _ = tokio::time::sleep_until(deadline) => {
                    let _ = channel.close().await;
                    break ExecOutcome { exit_code: exit_code.or(None), timed_out: true, watchdog_fired: false };
                }
                _ = async {
                    if let Some(wd) = watchdog_deadline {
                        tokio::time::sleep_until(wd).await;
                    } else {
                        // 永不触发：长眠
                        tokio::time::sleep(Duration::from_secs(86400 * 365)).await;
                    }
                } => {
                    let _ = channel.close().await;
                    break ExecOutcome { exit_code: exit_code.or(None), timed_out: false, watchdog_fired: true };
                }
            }
        };
        Ok(result)
    }

    async fn upload_file(&mut self, remote_path: &str, content: &[u8]) -> Result<()> {
        // 先确保目录存在（exec mkdir 比 SFTP mkdir 更省事）
        let dir = std::path::Path::new(remote_path)
            .parent()
            .and_then(|p| p.to_str())
            .unwrap_or("/tmp")
            .to_string();
        let mut ch = self.handle.channel_open_session().await?;
        ch.exec(false, format!("mkdir -p {}", crate::util::shell_quote(&dir)).as_bytes())
            .await?;
        // 等 close
        while let Some(m) = ch.wait().await {
            if matches!(m, ChannelMsg::Close | ChannelMsg::Eof) {
                break;
            }
        }

        let channel = self.handle.channel_open_session().await?;
        channel.request_subsystem(true, "sftp").await?;
        let sftp = russh_sftp::client::SftpSession::new(channel.into_stream())
            .await
            .map_err(|e| anyhow!("SFTP 会话失败: {e}"))?;
        let mut file = sftp
            .create(remote_path)
            .await
            .map_err(|e| anyhow!("SFTP 打开 {remote_path} 失败: {e}"))?;
        use tokio::io::AsyncWriteExt;
        file.write_all(content).await?;
        file.flush().await?;
        file.shutdown().await?;
        Ok(())
    }

    async fn download_file(&mut self, remote_path: &str) -> Result<Vec<u8>> {
        let channel = self.handle.channel_open_session().await?;
        channel.request_subsystem(true, "sftp").await?;
        let sftp = russh_sftp::client::SftpSession::new(channel.into_stream())
            .await
            .map_err(|e| anyhow!("SFTP 会话失败: {e}"))?;
        let mut file = sftp
            .open(remote_path)
            .await
            .map_err(|e| anyhow!("SFTP 打开 {remote_path} 失败: {e}"))?;
        use tokio::io::AsyncReadExt;
        let mut buf = Vec::new();
        file.read_to_end(&mut buf).await?;
        Ok(buf)
    }

    async fn alive(&mut self) -> bool {
        // 有连接复用场景下避免每次探活的额外往返：只有 broken 标记时才重建
        if self.broken.load(Ordering::Relaxed) {
            return false;
        }
        // 定期用轻量 probe 验证（成本 ~1 RTT；连接复用收益仍远大于重建）
        self.probe_alive().await
    }
}

impl Drop for RealSsh {
    fn drop(&mut self) {
        // 断开是尽力而为；Handle 内部关闭
        self.broken.store(true, Ordering::Relaxed);
    }
}
