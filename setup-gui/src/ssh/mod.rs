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
/// machines 索引由 App 同步（跳板机解析用）：连接时沿 jump_via 解析整条跳板链，
/// 逐跳 direct-tcpip 钻隧道（支持多级，如 241 → vm2 → x1）。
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

    /// 沿 jump_via 上溯整条跳板链（外层在前）：x1.jump_via=vm2、vm2.jump_via=241 → [241, vm2]。
    /// 环检测（经跳板回到自己/链上重复）+ 深度上限 8（防御配置失误）。
    /// 每一跳用自己的凭据认证（与 ssh -J 各跳用各自账号一致）。
    fn resolve_jump_chain(&self, machine: &Machine) -> Result<Vec<Machine>> {
        let mut chain: Vec<Machine> = Vec::new();
        let mut cur = machine.clone();
        loop {
            let Some(jid) = cur.jump_via.clone() else { break };
            if chain.len() >= 8 {
                anyhow::bail!("机器「{}」的跳板链超过 8 层，疑似配置成环", machine.name);
            }
            let next = self
                .machines
                .lock()
                .ok()
                .and_then(|m| m.get(&jid).cloned())
                .ok_or_else(|| {
                    anyhow::anyhow!(
                        "机器「{}」的跳板机不存在（id={jid}），请检查机器列表",
                        machine.name
                    )
                })?;
            if next.id == machine.id || chain.iter().any(|m| m.id == next.id) {
                anyhow::bail!(
                    "机器「{}」的跳板链成环（经「{}」回到了已走过的机器）",
                    machine.name,
                    next.name
                );
            }
            chain.push(next.clone());
            cur = next;
        }
        chain.reverse();
        Ok(chain)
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
        let jumps = self.resolve_jump_chain(machine)?;
        let fresh: SharedBackend =
            Arc::new(Mutex::new(open_backend(machine, &jumps).await?));
        map.insert(machine.id.clone(), fresh.clone());
        Ok(fresh)
    }

    /// 全新独立连接（旁路诊断/自愈），不进入池。
    /// 当前卡死自愈通过作业级重建连接实现；此 API 供后续主动诊断使用。
    #[allow(dead_code)]
    pub async fn open_side_channel(&self, machine: &Machine) -> Result<Box<dyn SshBackend>> {
        let jumps = self.resolve_jump_chain(machine)?;
        open_backend(machine, &jumps).await
    }

    pub async fn drop_machine(&self, id: &str) {
        self.conns.lock().await.remove(id);
    }
}

pub async fn open_backend(machine: &Machine, jumps: &[Machine]) -> Result<Box<dyn SshBackend>> {
    Ok(Box::new(real::RealSsh::connect(machine, jumps).await?))
}


#[cfg(test)]
mod tests {
    use super::*;

    fn m(id: &str, jump: Option<&str>) -> Machine {
        let mut m = Machine::new(id, "127.0.0.1");
        m.id = id.to_string();
        m.jump_via = jump.map(|s| s.to_string());
        m
    }

    #[test]
    fn jump_chain_resolves_outermost_first() {
        // x1 → vm2 → 241：链解析结果必须外层在前（连接顺序 = 先连 241 再钻 vm2）
        let pool = ConnPool::new();
        pool.sync_machines(&[m("x1", Some("vm2")), m("vm2", Some("241")), m("241", None)]);
        let x1 = m("x1", Some("vm2"));
        let chain = pool.resolve_jump_chain(&x1).unwrap();
        assert_eq!(
            chain.iter().map(|mm| mm.id.as_str()).collect::<Vec<_>>(),
            vec!["241", "vm2"]
        );
        // 无跳板 → 空链
        assert!(pool.resolve_jump_chain(&m("241", None)).unwrap().is_empty());
    }

    #[test]
    fn jump_chain_detects_cycles_and_missing() {
        let pool = ConnPool::new();
        // 环：a → b → a
        pool.sync_machines(&[m("a", Some("b")), m("b", Some("a"))]);
        assert!(pool.resolve_jump_chain(&m("a", Some("b"))).is_err());
        // 跳板机不存在（被删了但引用还在）
        pool.sync_machines(&[m("x", Some("ghost"))]);
        assert!(pool.resolve_jump_chain(&m("x", Some("ghost"))).is_err());
    }
}
