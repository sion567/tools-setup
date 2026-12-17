//! SSH 抽象层：SshBackend trait + 连接池（real.rs = russh 真实实现）。

pub mod real;

use crate::model::Machine;
use anyhow::Result;
use std::collections::HashMap;
use std::sync::atomic::AtomicBool;
use std::sync::Arc;
use std::time::Duration;
use tokio::sync::{mpsc, Mutex};

#[derive(Debug, Clone)]
pub struct ExecRequest {
    /// 最终完整命令（已含 sudo 包装）
    pub command: String,
    /// 预喂 stdin（sudo 密码、确认词）
    pub stdin_data: String,
    pub pty: bool,
    pub timeout: Duration,
    /// 无输出看门狗；None = 不启用
    pub no_output_watchdog: Option<Duration>,
    pub cancel: Option<Arc<AtomicBool>>,
}

#[derive(Debug, Clone)]
pub struct ExecOutcome {
    pub exit_code: Option<i32>,
    pub timed_out: bool,
    pub watchdog_fired: bool,
}

impl ExecOutcome {
    pub fn ok(&self) -> bool {
        matches!(self.exit_code, Some(0))
    }
    pub fn summary(&self) -> String {
        if self.timed_out {
            "超时".into()
        } else if self.watchdog_fired {
            "无输出超时".into()
        } else {
            format!("exit={:?}", self.exit_code.unwrap_or(-1))
        }
    }
}

#[async_trait::async_trait]
pub trait SshBackend: Send {
    /// 流式执行：输出块推 tx；运行中可经 stdin_rx 写入（netplan try 应答等）
    async fn exec_stream(
        &mut self,
        req: &ExecRequest,
        tx: mpsc::Sender<String>,
        mut stdin_rx: mpsc::Receiver<String>,
    ) -> Result<ExecOutcome>;
    async fn upload_file(&mut self, remote_path: &str, content: &[u8]) -> Result<()>;
    /// 拉取远端文件内容（文件分发/采集）
    async fn download_file(&mut self, remote_path: &str) -> Result<Vec<u8>>;
    async fn alive(&mut self) -> bool;
}

type SharedBackend = Arc<Mutex<Box<dyn SshBackend>>>;

/// 每机器一条长连接；side channel 用于卡死旁路诊断。
/// machines 索引由 App 同步（跳板机解析用），连接时按 jump_via 自动走 direct-tcpip。
pub struct ConnPool {
    conns: Mutex<HashMap<String, SharedBackend>>,
    machines: std::sync::Mutex<HashMap<String, Machine>>,
}

impl ConnPool {
    pub fn new() -> Self {
        Self {
            conns: Mutex::new(HashMap::new()),
            machines: std::sync::Mutex::new(HashMap::new()),
        }
    }

    /// App 在机器列表变化时同步索引
    pub fn sync_machines(&self, machines: &[Machine]) {
        if let Ok(mut map) = self.machines.lock() {
            *map = machines.iter().map(|m| (m.id.clone(), m.clone())).collect();
        }
    }

    fn resolve_jump(&self, machine: &Machine) -> Result<Option<Machine>> {
        match &machine.jump_via {
            None => Ok(None),
            Some(jid) => match self.machines.lock().ok().and_then(|m| m.get(jid).cloned()) {
                Some(jm) => Ok(Some(jm)),
                None => anyhow::bail!("找不到跳板机（id={jid}），请检查机器列表"),
            },
        }
    }

    pub async fn get(&self, machine: &Machine) -> Result<SharedBackend> {
        let mut map = self.conns.lock().await;
        if let Some(c) = map.get(&machine.id) {
            let mut guard = c.lock().await;
            if guard.alive().await {
                drop(guard);
                return Ok(c.clone());
            }
        }
        let jump = self.resolve_jump(machine)?;
        let fresh: SharedBackend =
            Arc::new(Mutex::new(open_backend(machine, jump.as_ref()).await?));
        map.insert(machine.id.clone(), fresh.clone());
        Ok(fresh)
    }

    /// 全新独立连接（旁路诊断/自愈），不进入池。
    /// 当前卡死自愈通过作业级重建连接实现；此 API 供后续主动诊断使用。
    #[allow(dead_code)]
    pub async fn open_side_channel(&self, machine: &Machine) -> Result<Box<dyn SshBackend>> {
        let jump = self.resolve_jump(machine)?;
        open_backend(machine, jump.as_ref()).await
    }

    pub async fn drop_machine(&self, id: &str) {
        self.conns.lock().await.remove(id);
    }
}

pub async fn open_backend(machine: &Machine, jump: Option<&Machine>) -> Result<Box<dyn SshBackend>> {
    Ok(Box::new(real::RealSsh::connect(machine, jump).await?))
}

