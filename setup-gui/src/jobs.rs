//! 作业系统：并行执行、日志事件流、取消、无输出看门狗。
//!
//! 全部入口都是同步方法（UI 线程直接调用），内部经 runtime handle 投递异步任务。

use crate::model::Machine;
use crate::ssh::{ConnPool, ExecOutcome, ExecRequest, SshBackend};
use anyhow::Result;
use std::collections::BTreeMap;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Duration;
use tokio::sync::mpsc;

#[derive(Debug)]
pub enum JobEvent {
    Log { #[allow(dead_code)] machine_id: String, job_id: u64, text: String },
    NetplanPrompt { #[allow(dead_code)] machine_id: String, job_id: u64 },
    Finished { machine_id: String, job_id: u64, title: String, result: Result<ExecOutcome> },
    /// images.txt 拉取结果（备份页编辑器）
    ImagesTxt { #[allow(dead_code)] machine_id: String, content: String },
    /// 文件采集结果（运维台）
    FilePulled { #[allow(dead_code)] machine_id: String, hint: String, data: Vec<u8> },
}

#[derive(Clone)]
pub struct JobHandle {
    #[allow(dead_code)] // 作业元数据，调试/展示用
    pub id: u64,
    pub machine_id: String,
    #[allow(dead_code)]
    pub machine_name: String,
    #[allow(dead_code)]
    pub title: String,
    #[allow(dead_code)]
    pub started_at: std::time::Instant,
    /// 墙钟启动时间（任务历史 started_at 用）
    pub started_unix: i64,
    pub cancel: Arc<AtomicBool>,
    /// 运行中写入（netplan try 应答等）
    pub stdin_tx: mpsc::Sender<String>,
}

pub struct JobManager {
    pub events_tx: std::sync::mpsc::Sender<JobEvent>,
    events_rx: std::sync::mpsc::Receiver<JobEvent>,
    handles: Mutex<BTreeMap<u64, JobHandle>>,
    next_id: AtomicU64,
    /// 并行上限。tokio Semaphore 只能增发 permit 不能回收，
    /// 调整上限时整体换新（在途作业持旧 permit 自然结束，过渡期短暂超标可接受）
    semaphore: std::sync::Mutex<Arc<Semaphore>>,
    rt: tokio::runtime::Handle,
}

use tokio::sync::Semaphore;

const NETPLAN_PROMPT_MARKERS: &[&str] = &[
    "Changes will revert in",
    "Press ENTER before the timeout",
    "Keep this configuration",
];

impl JobManager {
    pub fn new(max_parallel: usize, rt: tokio::runtime::Handle) -> Self {
        let (tx, rx) = std::sync::mpsc::channel();
        Self {
            events_tx: tx,
            events_rx: rx,
            handles: Mutex::new(BTreeMap::new()),
            next_id: AtomicU64::new(1),
            semaphore: std::sync::Mutex::new(Arc::new(Semaphore::new(max_parallel.max(1)))),
            rt,
        }
    }

    pub fn set_parallel(&self, n: usize) {
        if let Ok(mut sem) = self.semaphore.lock() {
            *sem = Arc::new(Semaphore::new(n.max(1)));
        }
    }

    pub fn next_id(&self) -> u64 {
        self.next_id.fetch_add(1, Ordering::Relaxed)
    }

    /// 取走当前全部事件（App 每帧同步调用）
    pub fn drain(&self) -> Vec<JobEvent> {
        let mut out = Vec::new();
        while let Ok(ev) = self.events_rx.try_recv() {
            out.push(ev);
        }
        out
    }

    pub fn cancel_all_for_machine(&self, machine_id: &str) {
        if let Ok(g) = self.handles.lock() {
            for h in g.values().filter(|j| j.machine_id == machine_id) {
                h.cancel.store(true, Ordering::Relaxed);
            }
        }
    }

    /// 取消所有机器上的全部运行中作业（顶栏全局停止入口）
    pub fn cancel_all(&self) {
        if let Ok(g) = self.handles.lock() {
            for h in g.values() {
                h.cancel.store(true, Ordering::Relaxed);
            }
        }
    }

    /// 取消单个作业（控制台断开等）
    pub fn cancel_job(&self, job_id: u64) {
        if let Ok(g) = self.handles.lock() {
            if let Some(h) = g.get(&job_id) {
                h.cancel.store(true, Ordering::Relaxed);
            }
        }
    }

    /// 作业是否带取消标记（须在 remove_handle 之前查询）
    pub fn was_canceled(&self, job_id: u64) -> bool {
        match self.handles.lock() {
            Ok(g) => match g.get(&job_id) {
                Some(h) => h.cancel.load(Ordering::Relaxed),
                None => false,
            },
            Err(_) => false,
        }
    }

    /// 作业墙钟启动时间（须在 remove_handle 之前查询）
    pub fn started_unix_of(&self, job_id: u64) -> Option<i64> {
        match self.handles.lock() {
            Ok(g) => g.get(&job_id).map(|h| h.started_unix),
            Err(_) => None,
        }
    }

    /// 向运行中的作业写 stdin（netplan try 应答等）；UI 线程同步调用
    pub fn send_stdin(&self, job_id: u64, data: &str) -> Result<()> {
        if let Ok(g) = self.handles.lock() {
            if let Some(h) = g.get(&job_id) {
                h.stdin_tx.try_send(data.to_string())?;
            }
        }
        Ok(())
    }

    pub fn remove_handle(&self, job_id: u64) {
        if let Ok(mut g) = self.handles.lock() {
            g.remove(&job_id);
        }
    }

    /// 在内部 runtime 上投递一个 future（UI 线程使用）
    pub fn spawn_future(&self, fut: impl std::future::Future<Output = ()> + Send + 'static) {
        self.rt.spawn(fut);
    }

    /// 启动一个作业（同步入口）：连接 -> 上传脚本 -> 执行 -> 事件流回
    #[allow(clippy::too_many_arguments)]
    pub fn spawn(
        &self,
        pool: Arc<ConnPool>,
        machine: Machine,
        title: String,
        mut req: ExecRequest,
        uploads: Vec<(String, Vec<u8>)>,
    ) -> u64 {
        let job_id = self.next_id();
        let cancel = Arc::new(AtomicBool::new(false));
        req.cancel = Some(cancel.clone());
        let (stdin_tx, stdin_rx) = mpsc::channel(8);
        let events_tx = self.events_tx.clone();
        let machine_id = machine.id.clone();
        let machine_name = machine.name.clone();

        if let Ok(mut g) = self.handles.lock() {
            g.insert(
                job_id,
                JobHandle {
                    id: job_id,
                    machine_id: machine_id.clone(),
                    machine_name: machine_name.clone(),
                    title: title.clone(),
                    started_at: std::time::Instant::now(),
                    started_unix: crate::util::now_unix_secs(),
                    cancel: cancel.clone(),
                    stdin_tx: stdin_tx.clone(),
                },
            );
        }

        let semaphore = self
            .semaphore
            .lock()
            .unwrap_or_else(|p| p.into_inner())
            .clone();
        let rt = self.rt.clone();

        rt.spawn(async move {
            // 排队等待必须有上限：并行槽位/共享连接锁被长作业占住时，若无限期等待，
            // 作业永远不产生 Finished → App.running 永不递减 → 机器树一直显示"运行中×N"。
            // 超时按 timed_out 收尾，保证事件闭环、计数回落。
            let _permit = match tokio::time::timeout(
                Duration::from_secs(ACQUIRE_TIMEOUT_SECS),
                semaphore.acquire_owned(),
            )
            .await
            {
                Ok(p) => p.ok(),
                Err(_) => {
                    let _ = events_tx.send(JobEvent::Log {
                        machine_id: machine_id.clone(),
                        job_id,
                        text: format!("[ERROR] 等待并行槽位超时（{ACQUIRE_TIMEOUT_SECS}s），作业未执行\n"),
                    });
                    let _ = events_tx.send(JobEvent::Finished {
                        machine_id, job_id, title,
                        result: Ok(ExecOutcome { exit_code: None, timed_out: true, watchdog_fired: false }),
                    });
                    return;
                }
            };
            let _ = events_tx.send(JobEvent::Log {
                machine_id: machine_id.clone(),
                job_id,
                text: format!("[开始] {title}\n"),
            });

            let result = match pool.get(&machine).await {
                Err(e) => {
                    let _ = events_tx.send(JobEvent::Log {
                        machine_id: machine_id.clone(),
                        job_id,
                        text: format!("[ERROR] 连接失败: {e}\n"),
                    });
                    Err(e.context("连接失败"))
                }
                Ok(conn) => {
                    match tokio::time::timeout(
                        Duration::from_secs(ACQUIRE_TIMEOUT_SECS),
                        conn.lock(),
                    )
                    .await
                    {
                        Ok(mut guard) => {
                            run_job(&mut **guard, &req, &uploads, &events_tx, job_id, &machine_id, stdin_rx).await
                        }
                        Err(_) => {
                            let _ = events_tx.send(JobEvent::Log {
                                machine_id: machine_id.clone(),
                                job_id,
                                text: format!("[ERROR] 等待机器连接超时（{ACQUIRE_TIMEOUT_SECS}s）：该机有长作业占用，本次未执行\n"),
                            });
                            Ok(ExecOutcome { exit_code: None, timed_out: true, watchdog_fired: false })
                        }
                    }
                }
            };

            let _ = events_tx.send(JobEvent::Finished { machine_id, job_id, title, result });
        });
        job_id
    }

    /// 旁路作业：自建独立连接执行，不占全局并行 permit、也不抢共享连接池的
    /// per-machine 互斥锁。专供高频只读采样（sysstat）——长作业（云镜像下载）
    /// 独占共享连接时，走普通 spawn 会永远排在同一把锁后面。
    /// 事件流（Log/Finished）与普通作业一致，handle_finished 无需区分来源。
    pub fn spawn_side(
        &self,
        pool: Arc<ConnPool>,
        machine: Machine,
        title: String,
        mut req: ExecRequest,
    ) -> u64 {
        let job_id = self.next_id();
        let cancel = Arc::new(AtomicBool::new(false));
        req.cancel = Some(cancel.clone());
        let (stdin_tx, stdin_rx) = mpsc::channel(8);
        let events_tx = self.events_tx.clone();
        let machine_id = machine.id.clone();
        let machine_name = machine.name.clone();

        if let Ok(mut g) = self.handles.lock() {
            g.insert(job_id, JobHandle {
                id: job_id,
                machine_id: machine_id.clone(),
                machine_name: machine_name.clone(),
                title: title.clone(),
                started_at: std::time::Instant::now(),
                started_unix: crate::util::now_unix_secs(),
                cancel: cancel.clone(),
                stdin_tx: stdin_tx.clone(),
            });
        }

        let rt = self.rt.clone();
        rt.spawn(async move {
            let _ = events_tx.send(JobEvent::Log {
                machine_id: machine_id.clone(),
                job_id,
                text: format!("[开始] {title}\n"),
            });

            // 连接建立必须自带超时：RealSsh::connect 无 connect-timeout，
            // 纯裸连在不通的网络上会挂好几分钟（本内网无 RST 的已知坑）。
            let result = match tokio::time::timeout(
                Duration::from_secs(SIDE_CONNECT_TIMEOUT_SECS),
                pool.open_side_channel(&machine),
            )
            .await
            {
                Err(_) => {
                    let _ = events_tx.send(JobEvent::Log {
                        machine_id: machine_id.clone(),
                        job_id,
                        text: format!("[ERROR] 旁路连接超时（{SIDE_CONNECT_TIMEOUT_SECS}s）\n"),
                    });
                    Err(anyhow::anyhow!("旁路连接超时"))
                }
                Ok(Err(e)) => {
                    let _ = events_tx.send(JobEvent::Log {
                        machine_id: machine_id.clone(),
                        job_id,
                        text: format!("[ERROR] 旁路连接失败: {e}\n"),
                    });
                    Err(e.context("旁路连接失败"))
                }
                Ok(Ok(mut backend)) => {
                    exec_stream_loop(
                        &mut *backend, &req, &events_tx, job_id, &machine_id, stdin_rx,
                    )
                    .await
                }
            };

            let _ = events_tx.send(JobEvent::Finished { machine_id, job_id, title, result });
        });
        job_id
    }
}

/// 旁路连接建立超时（秒）。采样是每 3 秒一次的高频只读操作，连接必须快速失败。
const SIDE_CONNECT_TIMEOUT_SECS: u64 = 8;

/// 普通作业排队等待上限（秒）：等并行槽位、等共享连接锁。
/// 不设上限会让作业在长作业后面无限排队，永远收不了尾、running 计数卡死。
const ACQUIRE_TIMEOUT_SECS: u64 = 30;

#[allow(clippy::too_many_arguments)]
async fn run_job(
    backend: &mut dyn SshBackend,
    req: &ExecRequest,
    uploads: &[(String, Vec<u8>)],
    events_tx: &std::sync::mpsc::Sender<JobEvent>,
    job_id: u64,
    machine_id: &str,
    stdin_rx: mpsc::Receiver<String>,
) -> Result<ExecOutcome> {
    // 解析登录用户家目录（~/.config/linux-setup-gui 存脚本），再改写上传路径
    let home = crate::scripts::resolve_home_cached(backend, machine_id).await;
    let uploads: Vec<(String, Vec<u8>)> = uploads
        .iter()
        .map(|(name, content)| (crate::scripts::abs_remote_path(&home, name), content.clone()))
        .collect();
    for (path, content) in uploads {
        if req.cancel.as_ref().map(|c| c.load(Ordering::Relaxed)).unwrap_or(false) {
            anyhow::bail!("已取消");
        }
        backend.upload_file(&path, &content).await?;
    }
    exec_stream_loop(backend, req, events_tx, job_id, machine_id, stdin_rx).await
}

/// 纯执行段：流式收输出 + 超时/看门狗判定。普通作业与旁路作业共用同一份逻辑，
/// 避免两条路径行为漂移。调用方负责连接与上传。
#[allow(clippy::too_many_arguments)]
async fn exec_stream_loop(
    backend: &mut dyn SshBackend,
    req: &ExecRequest,
    events_tx: &std::sync::mpsc::Sender<JobEvent>,
    job_id: u64,
    machine_id: &str,
    stdin_rx: mpsc::Receiver<String>,
) -> Result<ExecOutcome> {
    let (out_tx, mut out_rx) = mpsc::channel::<String>(64);
    let exec_fut = backend.exec_stream(req, out_tx, stdin_rx);
    tokio::pin!(exec_fut);

    let deadline = tokio::time::Instant::now() + req.timeout;
    let mut watchdog_deadline =
        req.no_output_watchdog.map(|d| tokio::time::Instant::now() + d);
    #[allow(unused_assignments)] // None 仅作初值，循环内必被覆盖或直接 break 返回
    let mut outcome: Option<ExecOutcome> = None;
    let mut saw_netplan_prompt = false;

    loop {
        tokio::select! {
            r = &mut exec_fut => {
                outcome = Some(r?);
                // 命令结束瞬间，最后一块输出可能还积压在 out_rx 里没被 select 取到
                // （hostname 这类单行快命令：Data 与 Close 几乎同时到达，
                //   select 若先选中本分支就 break，输出就丢了，日志只剩"开始/完成"）。
                // 退出前把残留块全部冲刷成日志事件。
                while let Ok(chunk) = out_rx.try_recv() {
                    if chunk.is_empty() {
                        continue;
                    }
                    if !saw_netplan_prompt
                        && NETPLAN_PROMPT_MARKERS.iter().any(|m| chunk.contains(m))
                    {
                        saw_netplan_prompt = true;
                        let _ = events_tx.send(JobEvent::NetplanPrompt {
                            machine_id: machine_id.to_string(),
                            job_id,
                        });
                    }
                    let _ = events_tx.send(JobEvent::Log {
                        machine_id: machine_id.to_string(),
                        job_id,
                        text: chunk,
                    });
                }
                break;
            }
            maybe_chunk = out_rx.recv() => {
                match maybe_chunk {
                    Some(chunk) => {
                        if !saw_netplan_prompt
                            && NETPLAN_PROMPT_MARKERS.iter().any(|m| chunk.contains(m))
                        {
                            saw_netplan_prompt = true;
                            let _ = events_tx.send(JobEvent::NetplanPrompt {
                                machine_id: machine_id.to_string(),
                                job_id,
                            });
                        }
                        if watchdog_deadline.is_some() {
                            watchdog_deadline =
                                req.no_output_watchdog.map(|d| tokio::time::Instant::now() + d);
                        }
                        let _ = events_tx.send(JobEvent::Log {
                            machine_id: machine_id.to_string(),
                            job_id,
                            text: chunk,
                        });
                    }
                    None => {
                        // 输出通道关闭但 exec future 还在：等它收敛
                        tokio::time::sleep(Duration::from_millis(50)).await;
                    }
                }
            }
            _ = tokio::time::sleep(Duration::from_millis(120)) => {
                if tokio::time::Instant::now() >= deadline {
                    if let Some(c) = &req.cancel { c.store(true, Ordering::Relaxed); }
                    outcome = Some(ExecOutcome { exit_code: None, timed_out: true, watchdog_fired: false });
                    break;
                }
                if let Some(wd) = watchdog_deadline {
                    if tokio::time::Instant::now() >= wd {
                        if let Some(c) = &req.cancel { c.store(true, Ordering::Relaxed); }
                        outcome = Some(ExecOutcome { exit_code: None, timed_out: false, watchdog_fired: true });
                        break;
                    }
                }
            }
        }
    }
    Ok(outcome
        .unwrap_or(ExecOutcome { exit_code: None, timed_out: true, watchdog_fired: false }))
}
