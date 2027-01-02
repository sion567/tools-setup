//! 应用主体：状态、事件泵、步骤调度、连跑队列。

use crate::history::{HistoryStore, NewJob};
use crate::jobs::{JobEvent, JobManager};
use crate::model::{AppState, AuthMethod, Machine, Role, StepState, StepStatus};
use crate::netguard::{Action, NetAction};
use crate::settings::Settings;
use crate::ssh::{ConnPool, ExecRequest};
use crate::steps::schema::{ScriptSource, StepDef, StepGroupDef};
use crate::steps::{builtin, custom, registry};
use crate::util::{classify_line, LogLevel};
use crate::{model, ui};
use std::collections::{BTreeMap, HashMap, VecDeque};
use std::path::PathBuf;
use std::sync::Arc;
use std::time::{Duration, Instant};

/// 一次批量执行（向导连跑 / 分组批量 / 巡检 / 失败重跑）的上下文。
/// 记录每台机器的完整步骤序列，供「只重跑失败机器（从失败步骤起）」使用。
#[derive(Clone, Debug)]
pub(crate) struct BatchCtx {
    pub id: i64,
    pub kind: String,
    /// machine_id -> 该机器的完整步骤序列
    pub steps_by_machine: BTreeMap<String, Vec<String>>,
}

// ---------- 日志缓冲 ----------

const LOG_CAP_BYTES: usize = 2 * 1024 * 1024;
const JOB_OUT_CAP: usize = 1024 * 1024;

/// 一行日志：`raw` 保留原始 ANSI（渲染端着色），`clean` 为清洗后文本（分类/导出/统计）。
#[derive(Clone, Debug)]
pub(crate) struct LogLine {
    pub level: LogLevel,
    pub raw: String,
    pub clean: String,
}

#[derive(Default)]
pub(crate) struct LogBuffer {
    pub lines: VecDeque<LogLine>,
    pub bytes: usize,
}

impl LogBuffer {
    pub fn push(&mut self, text: &str) {
        for line in text.split_inclusive('\n') {
            let clean = crate::util::strip_ansi(line);
            self.bytes += clean.len();
            self.lines.push_back(LogLine {
                level: classify_line(&clean),
                raw: line.to_string(),
                clean,
            });
        }
        while self.bytes > LOG_CAP_BYTES {
            if let Some(l) = self.lines.pop_front() {
                self.bytes -= l.clean.len();
            } else {
                break;
            }
        }
    }
}

/// 串行控制台的连续终端缓冲：零碎到达的 TCP 块拼成同一行（只在真 \n 处换行），
/// `\r` 覆写当前行、`\x08` 退格；ANSI 转义序列原样保留（渲染端解释颜色）；超限按行裁剪
#[derive(Default)]
pub(crate) struct TermBuf {
    pub data: String,
    cap: usize,
    /// 上个字符是 '\r'：待定是 CRLF（换行、保留内容）还是行覆盖（删掉当前行）。
    /// 必须跨 push 保存——\r 和 \n 可能落在不同的 TCP 块里。
    pending_cr: bool,
}

impl TermBuf {
    pub fn with_cap(cap: usize) -> Self {
        Self { data: String::new(), cap, pending_cr: false }
    }

    /// 截掉当前行内容（保留此前的历史行与最后的 \n），供 CR 行覆盖语义使用。
    fn cut_current_line(&mut self) {
        if let Some(pos) = self.data.rfind('\n') {
            self.data.truncate(pos + 1);
        } else {
            self.data.clear();
        }
    }

    pub fn push(&mut self, text: &str) {
        let mut chars = text.chars().peekable();
        while let Some(ch) = chars.next() {
            match ch {
                '\x1b' => {
                    // ESC：整段转义序列原样保留，交给渲染端（terminal_job）解释颜色。
                    self.data.push('\x1b');
                    match chars.peek().copied() {
                        Some('[') => {
                            // CSI：吞到终止字节 @-~（含）
                            self.data.push(chars.next().unwrap());
                            for c in chars.by_ref() {
                                self.data.push(c);
                                if ('@'..='~').contains(&c) {
                                    break;
                                }
                            }
                        }
                        Some(']') => {
                            // OSC：吞到 BEL 或 ST(ESC \)
                            self.data.push(chars.next().unwrap());
                            let mut prev = '\0';
                            for c in chars.by_ref() {
                                self.data.push(c);
                                if c == '\x07' || (prev == '\x1b' && c == '\\') {
                                    break;
                                }
                                prev = c;
                            }
                        }
                        _ => {} // 其他 ESC 序列：ESC 已保留，由渲染端兜底忽略
                    }
                }
                '\r' => {
                    // CR 本身只把光标移回行首，不删内容。是换行还是覆盖，等下个字符再定。
                    // 旧实现在这里直接 truncate 整行，导致 shell 回显的 "host\r\n" 被删光。
                    self.pending_cr = true;
                }
                '\n' => {
                    // CR 紧跟 LF = 标准换行：保留当前行内容再换行。
                    // 裸 LF 也按换行处理。
                    self.pending_cr = false;
                    self.data.push('\n');
                }
                '\x08' => {
                    // 退格：删当前行最后一个字符
                    if self.pending_cr {
                        self.cut_current_line();
                        self.pending_cr = false;
                    }
                    if !self.data.ends_with('\n') && !self.data.is_empty() {
                        self.data.pop();
                    }
                }
                c if c.is_control() => {} // 其余控制字符丢弃
                c => {
                    // CR 后跟可见字符 = 行覆盖语义（进度条刷新等）：先删当前行。
                    if self.pending_cr {
                        self.cut_current_line();
                        self.pending_cr = false;
                    }
                    self.data.push(c);
                }
            }
        }
        // 超限：从行首裁剪
        let cap = if self.cap == 0 { 512 * 1024 } else { self.cap };
        if self.data.len() > cap {
            if let Some(pos) = self.data[self.data.len() - cap..].find('\n') {
                let cut = self.data.len() - cap + pos + 1;
                self.data.drain(..cut);
            }
        }
    }
}

// ---------- Tab ----------

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub(crate) enum Tab {
    Wizard,
    Batch,
    Kvm,
    K8sMgmt,
    Ops,
    Backup,
    History,
    ScriptCenter,
    SettingsPage,
}

// ---------- 对话框 ----------

pub(crate) struct MachineEdit {
    pub id: Option<String>, // None = 新建
    pub name: String,
    pub host: String,
    pub port: String,
    pub username: String,
    pub auth_kind: u8, // 0=密码 1=私钥
    pub password: String,
    pub key_path: String,
    pub key_passphrase: String,
    pub is_root: bool,
    pub role: Role,
    pub group_idx: i32, // -1 = 无组
    pub cluster_idx: i32, // -1 = 未入集群
    pub jump_via: String, // 空 = 直连；否则为跳板机 machine_id
    pub remember_password: bool,
    pub notes: String,
}

impl MachineEdit {
    pub fn new() -> Self {
        Self {
            id: None,
            name: String::new(),
            host: String::new(),
            port: "22".into(),
            username: "root".into(),
            auth_kind: 0,
            password: String::new(),
            key_path: String::new(),
            key_passphrase: String::new(),
            is_root: true,
            role: Role::Standalone,
            group_idx: -1,
            cluster_idx: -1,
            jump_via: String::new(),
            remember_password: false,
            notes: String::new(),
        }
    }

    pub fn from_machine(
        m: &Machine,
        groups: &[crate::model::Group],
        clusters: &[crate::model::Cluster],
    ) -> Self {
        let (auth_kind, password, key_path, key_passphrase) = match &m.auth {
            AuthMethod::Password { password } => {
                (0u8, password.clone(), String::new(), String::new())
            }
            AuthMethod::KeyFile { path, passphrase } => (
                1u8,
                String::new(),
                path.clone(),
                passphrase.clone().unwrap_or_default(),
            ),
        };
        Self {
            id: Some(m.id.clone()),
            name: m.name.clone(),
            host: m.host.clone(),
            port: m.port.to_string(),
            username: m.username.clone(),
            auth_kind,
            password,
            key_path,
            key_passphrase,
            is_root: m.is_root,
            role: m.role,
            group_idx: m
                .group_id
                .as_ref()
                .and_then(|g| groups.iter().position(|x| &x.id == g).map(|i| i as i32))
                .unwrap_or(-1),
            cluster_idx: m
                .cluster_id
                .as_ref()
                .and_then(|c| clusters.iter().position(|x| &x.id == c).map(|i| i as i32))
                .unwrap_or(-1),
            jump_via: m.jump_via.clone().unwrap_or_default(),
            remember_password: m.remember_password,
            notes: m.notes.clone(),
        }
    }
}

pub(crate) enum ConfirmAction {
    /// 运维台任意命令（带确认的写操作）；tag 用于完成后的分发（默认 "ops-act"）
    RunRawCmd { machine_id: String, title: String, command: String, tag: String },
    /// 整机重启：分发时重新检查在途作业，避免非模态确认框期间启动的作业被打断
    Reboot { machine_id: String },
    DeleteMachine(String),
    /// 清理 netplan 残留后继续执行 pending_step
    CleanThenRun,
    /// 仅清理残留锁
    CleanLockOnly(String),
    /// 通用：确认后执行步骤
    RunStep { machine_id: String, step_id: String },
    /// 清理指定宿主机上已不存在的 VM 机器登记（早期删除 VM 遗留）
    CleanupStaleVmMachines(String),
}

/// S3 二次口令确认档位（2027-01-02 拍板：轻量二次口令）：高危动作的确认框要求再输入
/// 一遍凭据，防「已解锁会话里顺手点掉确认框」。MachinePassword 复核该机器记住的
/// 登录口令；机器没存口令（如密钥登录）时退化为「输入任意 ≥6 字符」（只作人工在场确认）。
/// 注意：这是**同一会话、同一密钥**的二次确认，不是独立通道的带外确认（review P3 措辞）。
pub(crate) enum ConfirmGate {
    MachinePassword(String),
}

pub(crate) struct ConfirmDialog {
    pub title: String,
    pub body: String,
    pub yes_label: String,
    pub action: ConfirmAction,
    /// 二次口令门（None = 普通确认框，直接可点）
    pub gate: Option<ConfirmGate>,
    /// 二次口令输入框内容（跨帧保留）
    pub gate_input: String,
}

#[derive(Clone)]
pub(crate) struct NetplanDialog {
    pub machine_id: String,
    pub job_id: u64,
    pub started: Instant,
    pub seconds: u64,
}

/// 一个作业收尾时拿到的全部上下文。正常情况直接交给 finish_job；
/// 改网络的步骤先挂起（netguard::NetGuard::held），确认或回滚后改写结果再回放
#[derive(Clone, Debug)]
pub(crate) struct FinishCtx {
    pub machine_id: String,
    pub job_id: u64,
    pub title: String,
    pub result: Option<crate::ssh::ExecOutcome>,
    /// 原始输出（只用于解析）
    pub out_text: String,
    /// 脱敏后的完整输出（归档任务历史）
    pub clean_out: String,
    pub results: std::collections::BTreeMap<String, String>,
    pub tail: String,
    pub canceled: bool,
    pub started: i64,
    pub step_tag: Option<String>,
    pub batch_id: i64,
}

/// 首配命令生成器（无 DHCP 的隔离内网，物理控制台粘贴用）
pub(crate) struct FirstConfig {
    pub iface: String,
    pub ip: String,
    pub gw: String,
    pub dns: String,
}

// ---------- App ----------

pub(crate) struct App {
    pub state: AppState,
    pub state_path: PathBuf,
    pub pool: Arc<ConnPool>,
    pub jobs: Arc<JobManager>,
    pub registry: Vec<StepDef>,
    /// 向导分组表（只影响呈现；由 builtin::step_groups() 生成一次）
    pub step_groups: Vec<StepGroupDef>,
    /// 任务历史（SQLite + 日志归档；打开失败时内部降级为空库）
    pub history: HistoryStore,

    pub logs: BTreeMap<String, LogBuffer>,
    /// job_id -> (machine_id, step_tag)
    pub job_steps: HashMap<u64, (String, String)>,
    /// job_id -> 累积输出（解析用；原始文本，密钥行未脱敏——所以它只用于解析，
    /// 进日志面板和任务历史的永远是 job_filters 产出的脱敏文本）
    pub job_out: HashMap<u64, String>,
    /// job_id -> 输出脱敏过滤器（密钥行打码、结果块不进日志）
    pub job_filters: HashMap<u64, crate::util::SecretFilter>,
    /// job_id -> 批次 id（记录进历史；0 = 不属于任何批次）
    job_batch: HashMap<u64, i64>,
    /// job_id -> 作业标记 LSG_JOB（超时/看门狗/取消收场时按标记定向清理远端残留）
    job_tags: HashMap<u64, String>,
    /// machine_id -> 运行中作业数
    pub running: BTreeMap<String, usize>,

    pub selected: Option<String>,
    pub tab: Tab,
    /// 侧栏机器列表的搜索过滤串（名称/IP/用户/备注，实时过滤）
    pub machine_filter: String,
    dirty: bool,
    last_save: Instant,
    /// 启动后延迟重发一次 SetTheme：Windows 原生标题栏首次可能仍按浅色绘制
    /// （白底 + 白色最小化/最大化按钮），切走再回来才变黑。一次性刷新非客户区。
    title_theme_fix_at: Option<Instant>,

    pub toasts: Vec<(Instant, String)>,
    pub machine_edit: Option<MachineEdit>,
    pub confirm: Option<ConfirmDialog>,
    pub netplan: Option<NetplanDialog>,
    pub first_cfg: Option<FirstConfig>,
    /// 配置导出勾选对话框（台账菜单「导出配置」打开）
    pub config_export: Option<crate::ui::config_transfer::ExportDlg>,
    /// 预检通过（清理后）待执行的步骤
    pub pending_step: Option<(String, String)>,

    pub wizard: ui::wizard::WizardState,
    /// 「K8s 管理」页（按组=集群编排）：运行时状态，重启清空
    pub k8sm: ui::k8s_mgmt::K8sMgmtState,
    pub ops: ui::ops::OpsState,
    /// 定时巡检
    pub patrol_last_run: Instant,
    pub patrol_pending: usize,
    pub batch: ui::batch::BatchState,
    pub kvm: ui::kvm::KvmState,
    pub backup: ui::backup::BackupState,
    pub scripts_page: ui::scriptcenter::ScriptsPageState,
    pub history_page: ui::history::HistoryPage,
    pub settings_draft: Settings,
    pub settings_dirty: bool,
    /// 进行中的批次上下文（begin_batch .. end_batch 之间有效）
    pub batch_ctx: Option<BatchCtx>,
    /// 最近一次完成的批次（历史页「只重跑失败机器」用）
    pub last_batch: Option<BatchCtx>,
    /// 每台机器自己的连跑队列（批量页多台机器并行时互不干扰）
    pub run_queue: BTreeMap<String, VecDeque<String>>,
    /// machine_id -> true = 失败即停（默认）；false = 失败继续
    queue_nofail: BTreeMap<String, bool>,
    pub continue_on_fail: bool,
    /// 连跑队列全部完成后自动补一次「探测 + 连通性体检」（刷新徽标/现状）
    pub auto_detect_after_queue: bool,
    pub log_view_machine: Option<String>,
    /// KVM 操作完成后待刷新虚拟机清单（等该机器作业清零后触发）
    pub kvm_refresh_after: bool,
    /// 改网络的步骤的"确认或回滚"（machine_id -> 被守护的原作业）。见 netguard.rs
    pub net_guards: BTreeMap<String, crate::netguard::NetGuard>,
    /// 被兜底代收过尾的作业: 真实收尾迟到时不再处理（否则历史/运行计数会记两遍）
    net_guard_force_done: std::collections::HashSet<u64>,
    /// 日志面板的本帧矩形（toast 锚在其上沿，避免遮挡）
    pub log_panel_rect: Option<egui::Rect>,
    /// 右侧属性窗口是否展开（折叠后保留一条窄边，可再次展开）
    pub props_expanded: bool,
    /// 端口面盘点缓存（sec-ports 卡的结果，machine_id -> 结果）；易变数据只进内存，不落盘
    pub port_audit: std::collections::HashMap<String, crate::steps::builtin::PortAudit>,
    /// K8s 版本窗口探测：进行中标记 / 结果通道 / 设置页提示文案（见 probe_k8s_series）
    pub k8s_probing: bool,
    k8s_probe_rx: Option<std::sync::mpsc::Receiver<Result<crate::steps::k8s_series::ProbeResult, String>>>,
    pub k8s_probe_msg: Option<String>,
}

impl App {
    /// 设置页「探测 pkgs.k8s.io 最新窗口」：后台线程探测，结果经通道回 UI（ui() 顶部回收）。
    /// 探测走设置页已保存的代理（settings_draft 未保存的改动不参与）。
    pub fn probe_k8s_series(&mut self, ctx: egui::Context) {
    if self.k8s_probing {
        return;
    }
    self.k8s_probing = true;
    self.k8s_probe_msg = None;
    let proxy = self.state.settings.proxy.clone();
    let seed = crate::steps::k8s_series::seed_top(&crate::steps::k8s_series::BUILTIN_SERIES);
    let (tx, rx) = std::sync::mpsc::channel();
    self.k8s_probe_rx = Some(rx);
    std::thread::spawn(move || {
        let result = crate::steps::k8s_series::probe_window_live(seed, Some(&proxy));
        let _ = tx.send(result);
        ctx.request_repaint();
    });
}

/// 回收探测结果：成功写缓存（随 mark_dirty 落盘），失败只提示、沿用现有清单
fn poll_k8s_probe(&mut self) {
    let Some(rx) = self.k8s_probe_rx.take() else { return };
    match rx.try_recv() {
        Ok(Ok(result)) => {
            // 复位要放在收到结果的分支——正常路径下通道还没断开，
            // 不复位的话 spinner 永挂、按钮被 probing 标记挡住无法再次探测
            self.k8s_probing = false;
            let shown = if result.patches.iter().any(|p| !p.is_empty()) {
                result.patches.join(" / ")
            } else {
                result.series.join(" / ")
            };
            self.k8s_probe_msg =
                Some(format!("探测成功：{shown}（向导下拉已跟随，随 state.json 落盘）"));
            self.state.k8s_series_cache = Some(crate::model::K8sSeriesCache {
                series: result.series,
                patches: result.patches,
                checked_at: chrono::Utc::now().timestamp(),
            });
            self.mark_dirty();
        }
        Ok(Err(e)) => {
            self.k8s_probing = false;
            self.k8s_probe_msg = Some(format!("探测失败：{e}（沿用现有清单）"));
        }
        Err(std::sync::mpsc::TryRecvError::Empty) => self.k8s_probe_rx = Some(rx),
        Err(std::sync::mpsc::TryRecvError::Disconnected) => self.k8s_probing = false,
    }
}
}

impl eframe::App for App {
    fn ui(&mut self, root: &mut egui::Ui, _frame: &mut eframe::Frame) {
        self.drain_jobs();
        self.net_guard_tick();
        self.poll_k8s_probe();

        // Windows 上 egui 首帧的 SetTheme 可能赶在标题栏非客户区稳定之前，
        // 导致标题栏仍是浅色（最小化/最大化按钮白底白字）。延迟再发一次，
        // egui-winit 会顺带刷新标题栏；只做一次，避免反复闪烁。
        if let Some(at) = self.title_theme_fix_at {
            if Instant::now() >= at {
                root.ctx().send_viewport_cmd(egui::ViewportCommand::SetTheme(
                    egui::SystemTheme::Dark,
                ));
                self.title_theme_fix_at = None;
            } else {
                root.ctx().request_repaint_after(at - Instant::now());
            }
        }

        if self.dirty && self.last_save.elapsed() > Duration::from_secs(3) {
            self.save_now();
        }
        self.toasts.retain(|(t, _)| t.elapsed() < Duration::from_secs(7));

        // 面板先于中央面板注册（egui 标准顺序）：
        // 状态栏占最底边、日志面板在其上方，右侧属性窗口展示机器硬件/系统属性，
        // 中央面板吃剩余空间
        // （日志面板按页隐藏，先清掉上帧矩形，toast 退回屏幕右下角锚点）
        self.log_panel_rect = None;
        self.draw_top_bar(root);
        self.draw_side_panel(root);
        self.draw_props_panel(root);
        self.draw_status_bar(root);
        self.draw_logs_panel(root);
        self.draw_central(root);
        let ctx = root.ctx().clone();
        self.draw_dialogs(&ctx);
        self.draw_toasts(&ctx);

        // 定时巡检
        if self.state.patrol.enabled {
            let interval =
                Duration::from_secs(self.state.patrol.interval_min.max(1) as u64 * 60);
            if self.patrol_last_run.elapsed() >= interval {
                self.run_patrol_once();
            }
        }

        let active = self.running.values().sum::<usize>() > 0
            || self.state.patrol.enabled
            || self.kvm.console.is_some();
        ctx.request_repaint_after(if active {
            Duration::from_millis(150)
        } else {
            Duration::from_millis(600)
        });
    }

    fn on_exit(&mut self, _gl: Option<&eframe::glow::Context>) {
        self.save_now();
    }
}

impl App {
    pub fn new(_cc: &eframe::CreationContext<'_>) -> Self {
        let rt = tokio::runtime::Builder::new_multi_thread()
            .enable_all()
            .build()
            .expect("tokio runtime");
        let rt_handle = rt.handle().clone();
        std::mem::forget(rt); // 进程生命周期内存活

        let state_path = model::state_file_path();
        let mut state = model::load_state(&state_path);
        // 上次退出时仍在运行的作业已随进程消失，残留的"运行中"状态永远等不到收尾，
        // 启动时统一标记为中断，避免徽标无限转圈
        for m in &mut state.machines {
            // 迁移：kvm-create 登录用户旧静态默认 "ubuntu" → 清空。
            // 现在空值 = 渲染时自动带入宿主机登录账号（用户改过的值不受影响）
            if let Some(p) = m.params.get_mut("kvm-create") {
                if p.get("vmuser").map(|v| v.as_str()) == Some("ubuntu") {
                    p.insert("vmuser".into(), String::new());
                }
            }
            for st in m.step_states.values_mut() {
                if st.status == crate::model::StepStatus::Running {
                    st.status = crate::model::StepStatus::Canceled;
                    st.exit_code = None;
                    st.summary = "应用重启，作业中断".into();
                    st.finished_at = crate::util::now_string();
                }
            }
        }
        let max_parallel = state.settings.max_parallel.max(1);
        let registry = registry(&state.settings);

        // 任务历史库：与 state.json 同目录下的 history/ 子目录
        let hist_base = state_path
            .parent()
            .unwrap_or(std::path::Path::new("."))
            .join("history");
        let history = match HistoryStore::open(&hist_base) {
            Ok(h) => {
                h.prune(5000);
                h
            }
            Err(e) => {
                eprintln!("[warn] 任务历史库打开失败({e})，历史功能降级为空库");
                HistoryStore::degraded()
            }
        };

        let mut app = Self {
            state,
            state_path,
            pool: Arc::new(ConnPool::new()),
            jobs: Arc::new(JobManager::new(max_parallel, rt_handle)),
            registry,
            step_groups: builtin::step_groups(),
            history,
            logs: Default::default(),
            job_steps: Default::default(),
            job_out: Default::default(),
            job_filters: Default::default(),
            job_batch: Default::default(),
            job_tags: Default::default(),
            running: Default::default(),
            selected: None,
            tab: Tab::Wizard,
            machine_filter: String::new(),
            dirty: false,
            last_save: Instant::now(),
            title_theme_fix_at: Some(Instant::now() + Duration::from_millis(400)),
            toasts: vec![],
            machine_edit: None,
            confirm: None,
            netplan: None,
            first_cfg: None,
            config_export: None,
            pending_step: None,
            wizard: Default::default(),
            k8sm: Default::default(),
            ops: Default::default(),
            patrol_last_run: Instant::now(),
            patrol_pending: 0,
            batch: Default::default(),
            kvm: Default::default(),
            backup: Default::default(),
            scripts_page: Default::default(),
            history_page: Default::default(),
            settings_draft: Settings::default(),
            settings_dirty: false,
            k8s_probing: false,
            k8s_probe_rx: None,
            k8s_probe_msg: None,
            batch_ctx: None,
            last_batch: None,
            run_queue: Default::default(),
            queue_nofail: Default::default(),
            continue_on_fail: false,
            auto_detect_after_queue: false,
            log_view_machine: None,
            kvm_refresh_after: false,
            net_guards: Default::default(),
            net_guard_force_done: Default::default(),
            log_panel_rect: None,
            props_expanded: true,
            port_audit: Default::default(),
        };
        app.settings_draft = app.state.settings.clone();
        app.pool.sync_machines(&app.state.machines);
        app.selected = app.state.machines.first().map(|m| m.id.clone());
        app
    }


    /// 立即对所有机器跑一轮探测/体检
    pub(crate) fn run_patrol_once(&mut self) {
        self.patrol_last_run = Instant::now();
        let ids: Vec<String> = self.state.machines.iter().map(|m| m.id.clone()).collect();
        if ids.is_empty() {
            return;
        }
        self.patrol_pending += ids.len();
        let total = ids.len();
        self.begin_batch("patrol");
        for id in ids {
            self.launch_step(&id, builtin::NATIVE_DETECT);
        }
        self.end_batch();
        self.toast(format!("定时巡检开始（{total} 台）"));
    }

    // ---------- 批次上下文（任务历史归属 + 失败重跑） ----------

    pub(crate) fn begin_batch(&mut self, kind: &str) {
        self.batch_ctx = Some(BatchCtx {
            id: crate::util::now_unix_msecs(),
            kind: kind.to_string(),
            steps_by_machine: Default::default(),
        });
    }

    pub(crate) fn end_batch(&mut self) {
        if let Some(b) = self.batch_ctx.take() {
            // 只在确实排了机器时记为"最近批次"，避免空批次覆盖可重跑的记录
            if !b.steps_by_machine.is_empty() {
                self.last_batch = Some(b);
            }
        }
    }

    /// 最近批次里失败的机器重新排队（从各自第一个失败步骤起跑到队尾）
    pub(crate) fn rerun_last_batch_failed(&mut self) {
        let Some(b) = self.last_batch.clone() else {
            self.toast("还没有可重跑的批次");
            return;
        };
        let failed = self.history.first_failed_of_batch(b.id).unwrap_or_default();
        if failed.is_empty() {
            self.toast("最近批次没有失败记录");
            return;
        }
        self.begin_batch("rerun");
        let mut n = 0;
        for (mid, first_failed) in failed {
            if let Some(steps) = b.steps_by_machine.get(&mid) {
                let idx = steps.iter().position(|s| *s == first_failed).unwrap_or(0);
                let rest: Vec<String> = steps[idx..].to_vec();
                if !rest.is_empty() {
                    self.start_run_queue_flagged(&mid, rest, true);
                    n += 1;
                }
            }
        }
        self.end_batch();
        if n == 0 {
            self.toast("失败机器已不在机器列表中，无法重跑");
        } else {
            self.toast(format!("已为 {n} 台机器重新排队（从失败步骤起）"));
        }
    }

    pub(crate) fn toast(&mut self, msg: impl Into<String>) {
        self.toasts.push((Instant::now(), msg.into()));
        if self.toasts.len() > 8 {
            self.toasts.remove(0);
        }
    }

    pub(crate) fn push_log(&mut self, machine_id: &str, text: &str) {
        self.logs.entry(machine_id.to_string()).or_default().push(text);
    }

    pub(crate) fn mark_dirty(&mut self) {
        self.dirty = true;
        // 同步跳板解析索引（轻量：机器数量级）
        self.pool.sync_machines(&self.state.machines);
    }

    pub(crate) fn save_now(&mut self) {
        // 先把内存里的 state 与系统钥匙串对齐（要记住的密码移入钥匙串，标记留在内存里），
        // 再把自己的副本交去落盘——副本上已进钥匙串的密码会被抹掉
        model::sync_keychain(&mut self.state, crate::secrets::store());
        if model::save_state(&self.state_path, self.state.clone()).is_ok() {
            self.dirty = false;
        }
        self.last_save = Instant::now();
    }

    // ---------- 作业调度 ----------

    /// 原始作业：登记 step_tag + 批次归属 + 运行计数
    pub(crate) fn spawn_raw(
        &mut self,
        machine: Machine,
        title: String,
        step_tag: String,
        req: ExecRequest,
        uploads: Vec<(String, Vec<u8>)>,
    ) -> u64 {
        let machine_id = machine.id.clone();
        // 诊断：把实际下发的命令写进 trace.log。单引号里的值一律打码——用户填的密码、
        // join token、带账号的代理 URL 都在单引号里，trace.log 不该留它们的副本；
        // 留在外面的模板骨架足以排查"参数拼错/缺值"
        tracing::info!(
            target: "app::spawn_raw",
            "machine={} is_root={} auth_pw={} cmd_len={} stdin_len={} pty={} step={} cmd={}",
            machine.name,
            machine.is_root,
            machine.login_password().map(|p| !p.is_empty()).unwrap_or(false),
            req.command.len(),
            req.stdin_data.len(),
            req.pty,
            &step_tag,
            crate::util::redact_command(&req.command)
        );
        // 只记代理的地址与端口：password_plain 不进日志
        let proxy = &self.state.settings.proxy;
        tracing::info!(
            target: "app::spawn_raw",
            "settings: health_url={:?} proxy={}:{}:{} (auth={})",
            self.state.settings.health_url,
            proxy.host,
            proxy.http_port,
            proxy.socks_port,
            if proxy.password_plain.is_empty() { "none" } else { "yes" }
        );
        let batch_id = self.batch_ctx.as_ref().map(|b| b.id).unwrap_or(0);
        // 运维台动作（ops-* 作业，指标采样除外）：登记"执行中"，
        // 收尾在 handle_finished 落定为按钮旁的 ✓/✗（系统速查/Docker/K8s/维护页共用）
        if step_tag.starts_with("ops-") && step_tag != "ops-sysstat" {
            crate::ui::ops::record_action_start(self, &machine_id, &title);
        }
        let job_id =
            self.jobs
                .spawn(self.pool.clone(), machine, title, req, uploads);
        self.job_steps.insert(job_id, (machine_id.clone(), step_tag));
        self.job_batch.insert(job_id, batch_id);
        *self.running.entry(machine_id).or_insert(0) += 1;
        job_id
    }

    /// 旁路采样作业：走独立 SSH 连接，不占共享连接锁与全局并行 permit。
    /// 与普通 spawn_raw 一样登记 step_tag/batch/运行计数，handle_finished 完全复用。
    pub(crate) fn spawn_side_raw(
        &mut self,
        machine: Machine,
        title: String,
        step_tag: String,
        req: ExecRequest,
    ) -> u64 {
        let machine_id = machine.id.clone();
        let batch_id = self.batch_ctx.as_ref().map(|b| b.id).unwrap_or(0);
        let job_id = self.jobs.spawn_side(self.pool.clone(), machine, title, req);
        self.job_steps.insert(job_id, (machine_id.clone(), step_tag));
        self.job_batch.insert(job_id, batch_id);
        *self.running.entry(machine_id).or_insert(0) += 1;
        job_id
    }

    /// 执行一个步骤（唯一入口；netplan 类操作自动前置预检）
    pub(crate) fn launch_step(&mut self, machine_id: &str, step_id: &str) {
        let Some(step) = self.registry.iter().find(|s| s.id == step_id).cloned() else {
            return;
        };
        let Some(m) = self.state.machine(machine_id).cloned() else {
            return;
        };

        // 密码认证但密码为空（未勾"记住密码"时重启即丢）：直接提示，不发起必然失败的连接
        if matches!(&m.auth, crate::model::AuthMethod::Password { password } if password.is_empty())
        {
            self.toast(format!(
                "机器「{}」没有保存密码：未勾选「记住密码」时重启后密码不保留，请编辑机器重新输入",
                m.name
            ));
            return;
        }

        // ---- netplan 类操作：先跑残留锁预检 ----
        if step.caps.netplan_watch {
            let pre = "echo '[preflight] netplan lock check'; (pgrep -af 'netplan try' || true); test -f /run/netplan/netplan-try.ready && echo LOCKED || echo CLEAN".to_string();
            let req = ExecRequest {
                command: pre,
                stdin_data: String::new(),
                pty: false,
                timeout: Duration::from_secs(20),
                no_output_watchdog: None,
                cancel: None,
            };
            self.spawn_raw(
                m,
                format!("预检：{} 的 netplan 残留", step.title),
                format!("preflight-lock:{step_id}"),
                req,
                vec![],
            );
            return;
        }

        // 执行前补种默认参数：老机器存储的可能是更新前的静态默认（如 init 在 RHEL 系
        // 上未自动预勾 firewalld/SELinux），补一次保证按当前探测结果取值
        let settings = self.state.settings.clone();
        if let Some(mm) = self.state.machine_mut(machine_id) {
            crate::steps::ensure_params(mm, step_id, &self.registry, &settings);
        }
        // k8s-hosts：entries 留空时按集群成员推导（与卡片预填同一逻辑）；推导不出
        // 就别发必死的空参命令（hosts-add 会 "no entries given" exit 1），直接提示前置条件
        if step.id == "k8s-hosts" {
            if let Err(e) =
                crate::ui::k8s_mgmt::fill_cluster_hosts_entries(&mut self.state, machine_id)
            {
                self.toast(e);
                return;
            }
        }
        let mut params = self
            .state
            .machine(machine_id)
            .and_then(|x| x.params.get(step_id).cloned())
            .unwrap_or_default();
        if step.id == "kvm-img-url" {
            // 预览按钮永远跟随「创建虚拟机」卡片的 os-variant——预览的就是创建时用的
            let cv = m.params.get("kvm-create").and_then(|p| p.get("osvar")).cloned();
            params = builtin::img_url_params(&params, cv.as_deref());
        }
        let inner = if step.id == builtin::NATIVE_DETECT {
            format!(
                "{}; echo ---HEALTH---; {}",
                builtin::DETECT_CMD,
                builtin::health_cmd(&self.state.settings.health_url, &self.state.settings.proxy)
            )
        } else if step.id == builtin::NATIVE_REGISTRY_FACTS {
            builtin::REGISTRY_FACTS_CMD.to_string()
        } else if step.id == builtin::NATIVE_JOIN_WORKER {
            match m.cluster_id.as_ref().and_then(|c| self.state.join_commands.get(c).cloned()) {
                Some(jc) => {
                    // join_worker_cmd：bash -c + shell_quote 整体提权 + 20s 心跳喂狗——
                    // kubeadm 的 kubelet-check 阶段最长静默 4m，裸跑会被无输出看门狗
                    // （默认 180s）误判卡死、掐断 channel 杀掉 join。no_proxy 豁免在
                    // 包装内部（worker 会话的旧 no_proxy 可能缺内网 CIDR，kubeadm 连
                    // master 6443 会被推进外网代理导致挂死/失败）
                    builtin::join_worker_cmd(crate::ui::ops::OPS_NO_PROXY, &jc)
                }
                None => {
                    self.toast("所属集群还没有 join 命令：先在「K8s 管理」页控制面执行「生成 join 命令」");
                    return;
                }
            }
        } else {
            match builtin::command_for(&step, &params, m.distro.as_ref()) {
                Ok(c) => c,
                Err(e) => {
                    self.toast(format!("命令构造失败: {e}"));
                    return;
                }
            }
        };

        // 防坏记录：勾了「root 直登」但登录用户不是 root（旧版默认勾选遗留），
        // 按 sudo -S 执行并提示，避免需要提权的命令被裸跑后脚本 need_root 失败
        let root_login = m.root_login();
        if m.is_root && !root_login {
            self.toast(format!(
                "注意：机器「{}」勾选了「root 直登」但登录用户是「{}」，本次按 sudo 执行；请编辑机器修正勾选",
                m.name, m.username
            ));
        }
        let use_sudo = step.needs_root && !root_login;
        if use_sudo && m.login_password().map(|p| p.is_empty()).unwrap_or(true) {
            self.toast("注意：非 root 登录但没有可用的 sudo 密码（sudo -S 需要密码）");
        }
        let final_cmd = crate::steps::schema::wrap_final(&inner, use_sudo, false);
        // 作业标记：env 置于 sudo 之前，sudo -E 保留环境穿透整条进程链
        // （bash 脚本 → apt-get/dpkg/方法子进程全都带着 LSG_JOB）。
        // 超时/看门狗/取消收场时按标记定向清理远端残留——channel.close 只关
        // SSH 通道，SIGHUP 是尽力而为，实测 apt-get 能存活 86 分钟持 dpkg 锁
        let job_tag = format!("lsgjob-{}-{}", step.id, crate::util::now_unix_ms());
        let final_cmd = crate::util::with_job_marker(&final_cmd, &job_tag);

        let mut stdin_data = String::new();
        if use_sudo {
            if let Some(pw) = m.login_password() {
                if !pw.is_empty() {
                    stdin_data.push_str(pw);
                    stdin_data.push('\n');
                }
            }
        }
        if let Some(tok) = step.confirm_token.as_deref() {
            stdin_data.push_str(tok);
            stdin_data.push('\n');
        }
        // 密钥参数经 stdin 喂给脚本（值不在命令行上）。排在 sudo 密码与确认词之后：
        // 脚本只认 "__SECRET__key=值" 前缀的行，前面的行读出来就丢，
        // 所以 sudo 凭据在缓存期、没读走第一行时也不会把 sudo 密码误当成密钥
        for (k, v) in crate::steps::schema::stdin_secrets(&step, &params) {
            stdin_data.push_str(&crate::steps::schema::stdin_secret_line(&k, &v));
        }

        // 上传清单
        let mut uploads: Vec<(String, Vec<u8>)> = vec![];
        if let Some(src) = &step.script {
            match src {
                ScriptSource::Custom(f) => match custom::custom_script_content(&self.state.settings, f) {
                    Some(c) => uploads.push((f.clone(), c)),
                    None => {
                        self.toast(format!("自定义脚本缺失: {f}（脚本中心里检查目录）"));
                        return;
                    }
                },
                _ => {
                    uploads = crate::scripts::prepare_uploads(
                        &step.embedded_scripts(),
                        &self.state.settings,
                    );
                }
            }
        }

        let req = ExecRequest {
            command: final_cmd.clone(),
            stdin_data,
            pty: step.pty,
            timeout: step.exec_timeout(self.state.settings.exec_timeout_secs),
            no_output_watchdog: if step.caps.netplan_watch || step.caps.net_confirm {
                None
            } else {
                Some(Duration::from_secs(
                    self.state.settings.no_output_watchdog_secs.max(30),
                ))
            },
            cancel: None,
        };

        // 标记运行中
        if let Some(mm) = self.state.machine_mut(machine_id) {
            mm.step_states.insert(
                step_id.to_string(),
                StepState { status: StepStatus::Running, ..Default::default() },
            );
        }
        self.mark_dirty();
        // 日志视图自动跟随：切到目标机器页签，输出落哪里就看到哪里
        self.log_view_machine = Some(machine_id.to_string());
        let title = step.title.clone();
        let job_id = self.spawn_raw(m, title, step_id.to_string(), req, uploads);
        self.job_tags.insert(job_id, job_tag);
    }

    /// 清理 netplan 残留（可附带"完成后执行"链）
    pub(crate) fn run_netplan_clean(&mut self, machine_id: &str, then_step: Option<&str>) {
        let Some(m) = self.state.machine(machine_id).cloned() else {
            return;
        };
        let inner = "pkill -f 'netplan try' || true; sleep 1; rm -f /run/netplan/netplan-try.ready; netplan apply; echo ---VERIFY---; ip -br addr".to_string();
        let use_sudo = !m.root_login();
        let cmd = crate::steps::schema::wrap_final(&inner, use_sudo, false);
        let mut stdin_data = String::new();
        if use_sudo {
            if let Some(pw) = m.login_password() {
                if !pw.is_empty() {
                    stdin_data.push_str(pw);
                    stdin_data.push('\n');
                }
            }
        }
        let req = ExecRequest {
            command: cmd,
            stdin_data,
            pty: false,
            timeout: Duration::from_secs(120),
            no_output_watchdog: None,
            cancel: None,
        };
        let tag = match then_step {
            Some(s) => format!("netplan-clean:{s}"),
            None => "netplan-clean".to_string(),
        };
        self.spawn_raw(m, "清理 netplan try 残留".into(), tag, req, vec![]);
    }

    /// 连跑：把勾选步骤按 order 排进该机器的队列并启动第一个
    /// （失败即停策略跟随全局「失败继续」开关）
    pub(crate) fn start_run_queue(&mut self, machine_id: &str, step_ids: Vec<String>) {
        let fail_stop = !self.continue_on_fail;
        self.start_run_queue_flagged(machine_id, step_ids, fail_stop);
    }

    /// 指定失败即停策略的连跑入口（快照→销毁链固定失败即停）
    pub(crate) fn start_run_queue_flagged(
        &mut self,
        machine_id: &str,
        step_ids: Vec<String>,
        fail_stop: bool,
    ) {
        // 入队前预检参数：必填项缺失的步骤（如「设置私服接入」未填私服地址）
        // 不能等到队列轮到它时才失败——那样前面的步骤跑完、队列被静默截断，
        // 后面勾选的步骤（如「设置公共加速器」）也不会执行。
        if let Some(m) = self.state.machine(machine_id).cloned() {
            let settings = self.state.settings.clone();
            for sid in &step_ids {
                let Some(step) = self.registry.iter().find(|s| s.id == *sid).cloned() else {
                    continue;
                };
                if step.native {
                    continue;
                }
                let mut probe = m.clone();
                crate::steps::ensure_params(&mut probe, &step.id, &self.registry, &settings);
                // k8s-hosts 的 entries 留空时按集群成员推导；推导不出与 command_for
                // 参数不完整同语义，在入队前拦下（不等队列轮到它才在远端 exit 1）
                if step.id == "k8s-hosts" {
                    let entries_empty = probe
                        .params
                        .get("k8s-hosts")
                        .and_then(|p| p.get("entries"))
                        .map(|v| v.trim().is_empty())
                        .unwrap_or(true);
                    if entries_empty {
                        match crate::ui::k8s_mgmt::derive_cluster_hosts_entries(&self.state, &m) {
                            Ok(entries) => {
                                probe.params
                                    .entry("k8s-hosts".to_string())
                                    .or_default()
                                    .insert("entries".to_string(), entries);
                            }
                            Err(e) => {
                                let msg = format!(
                                    "连跑未开始：步骤「{}」{}；请补全参数或取消勾选后再试",
                                    step.title, e
                                );
                                self.toast(msg.clone());
                                self.push_log(machine_id, &format!("[ERROR] {msg}\n"));
                                return;
                            }
                        }
                    }
                }
                let params = probe.params.get(&step.id).cloned().unwrap_or_default();
                if let Err(e) = builtin::command_for(&step, &params, m.distro.as_ref()) {
                    let msg = format!(
                        "连跑未开始：步骤「{}」参数不完整（{}）；请补全参数或取消勾选后再试",
                        step.title, e
                    );
                    self.toast(msg.clone());
                    self.push_log(machine_id, &format!("[ERROR] {msg}\n"));
                    return;
                }
            }
        }
        // 无显式批次时自动归入 single 批次（调用方可用 begin/end_batch 显式包裹）
        if self.batch_ctx.is_none() {
            self.begin_batch("single");
        }
        if let Some(b) = self.batch_ctx.as_mut() {
            b.steps_by_machine.insert(machine_id.to_string(), step_ids.clone());
        }
        let q: VecDeque<String> = step_ids.into_iter().collect();
        let first = q.front().cloned();
        self.run_queue.insert(machine_id.to_string(), q);
        self.queue_nofail.insert(machine_id.to_string(), fail_stop);
        if let Some(sid) = first {
            self.launch_step(machine_id, &sid);
        }
    }

    /// 队首步骤完成后推进该机器的队列。仅当完成的正是队首步骤时推进，
    /// 手动执行的其他作业不影响队列节奏
    fn advance_run_queue(&mut self, machine_id: &str, step_tag: &str, success: bool) {
        let fail_stop = self.queue_nofail.get(machine_id).copied().unwrap_or(true);
        let Some(q) = self.run_queue.get_mut(machine_id) else { return };
        let Some(front) = q.front().cloned() else {
            self.run_queue.remove(machine_id);
            self.queue_nofail.remove(machine_id);
            self.finish_batch_if_idle();
            return;
        };
        if front != step_tag {
            return;
        }
        q.pop_front();
        if !success && fail_stop {
            self.run_queue.remove(machine_id);
            self.queue_nofail.remove(machine_id);
            if self.continue_on_fail {
                // 全局开关是"失败继续"但仍中断：只可能是显式 fail_stop 的链（快照→销毁）
                self.toast("链式执行中断（前置步骤失败，后续步骤不执行）");
            } else {
                self.toast("连跑中断（失败即停，可勾选「失败继续」）");
            }
            self.finish_batch_if_idle();
            return;
        }
        match q.front().cloned() {
            Some(next) => self.launch_step(machine_id, &next),
            None => {
                self.run_queue.remove(machine_id);
                self.queue_nofail.remove(machine_id);
                self.finish_batch_if_idle();
                // 整条队列跑完（非中途失败）后按需自动补一次探测
                if self.auto_detect_after_queue {
                    self.launch_step(machine_id, builtin::NATIVE_DETECT);
                }
            }
        }
    }

    /// UI 手动清空队列时同步移除失败即停标志
    pub(crate) fn queue_nofail_remove(&mut self, machine_id: &str) {
        self.queue_nofail.remove(machine_id);
    }

    /// 所有队列清空后，把自动开启的批次收尾为"最近批次"（重跑入口用）。
    /// 注意：显式 begin/end 的调用方（批量页等）自己控制生命周期。
    pub(crate) fn finish_batch_if_idle(&mut self) {
        if self.run_queue.is_empty() && self.batch_ctx.is_some() {
            self.end_batch();
        }
    }

    // ---------- 事件泵 ----------

    fn drain_jobs(&mut self) {
        for ev in self.jobs.drain() {
            match ev {
                JobEvent::Log { machine_id, job_id, text } => {
                    // 串行控制台会话：流量单独走控制台窗口，不进机器日志/输出累积
                    let is_console = self.kvm.console.as_ref().map(|c| c.job_id) == Some(job_id);
                    if is_console {
                        // 自动登录：探测串口输出里的 login:/Password: 提示符。
                        // 先在 console 上算好要发的内容（借出其可变借用），再 send_stdin，
                        // 否则会与 self 的借用冲突。
                        let to_send = self.kvm.console.as_mut().and_then(|c| {
                            c.term.push(&text);
                            let sends = c.feed_login_probe(&text);
                            if sends.is_empty() { None } else { Some(sends) }
                        });
                        if let Some(lines) = to_send {
                            for line in lines {
                                let _ = self.jobs.send_stdin(job_id, &line);
                            }
                        }
                        continue;
                    }
                    if let Some(e) = self.job_out.get_mut(&job_id) {
                        if e.len() < JOB_OUT_CAP {
                            e.push_str(&text);
                        }
                    } else {
                        self.job_out.insert(job_id, text.clone());
                    }
                    // 改网络的步骤: 脚本登记回滚后打的标记（看到即知有一次待确认的变更）
                    if self.job_needs_net_guard(job_id) {
                        let line = self
                            .job_out
                            .get(&job_id)
                            .and_then(|o| o.lines().find(|l| l.contains(crate::netguard::MARK)))
                            .map(str::to_string);
                        if let Some(line) = line {
                            self.on_net_guard_marker(&machine_id, job_id, &line);
                        }
                    }
                    // Pod 日志（ops-pod-logs）在弹窗里展示，不再进底部日志面板——
                    // 同一份内容弹窗 + 面板各打一遍是重复；其余作业照常脱敏后进面板
                    let popup_log =
                        self.job_steps.get(&job_id).map(|(_, t)| t.as_str()) == Some("ops-pod-logs");
                    if !popup_log {
                        let f = self.job_filters.entry(job_id).or_default();
                        f.feed(&text);
                        let shown = f.take_new();
                        if !shown.is_empty() {
                            self.push_log(&machine_id, &shown);
                        }
                    }
                }
                JobEvent::NetplanPrompt { machine_id, job_id } => {
                    if self.netplan.as_ref().map(|d| d.job_id) != Some(job_id) {
                        self.netplan = Some(NetplanDialog {
                            machine_id,
                            job_id,
                            started: Instant::now(),
                            seconds: 60,
                        });
                    }
                }
                JobEvent::Finished { machine_id, job_id, title, result } => {
                    self.collect_and_finish(machine_id, job_id, title, result);
                }
                JobEvent::ImagesTxt { machine_id: _, content } => {
                    self.backup.editor_text = content;
                    self.backup.editor_fetching = false;
                }
                JobEvent::FilePulled { machine_id: _, hint, data } => {
                    self.ops.files_pulled = Some((hint, data));
                    self.toast("文件已拉取，选择保存位置…");
                }
            }
        }
    }

    /// out_text: 原始输出（只用于解析）；clean_out: 脱敏后的完整输出（归档任务历史）；
    /// results: 结果块里解析出的键值；tail: 作业结束时才冲刷出来的最后半行（脱敏后）
    #[allow(clippy::too_many_arguments)]
    fn handle_finished(
        &mut self,
        machine_id: String,
        job_id: u64,
        title: String,
        result: anyhow::Result<crate::ssh::ExecOutcome>,
        out_text: String,
        clean_out: String,
        results: std::collections::BTreeMap<String, String>,
        tail: String,
    ) {
        // 取消标记与启动时间须在 remove_handle 之前读取
        let canceled = self.jobs.was_canceled(job_id);
        let started = self
            .jobs
            .started_unix_of(job_id)
            .unwrap_or_else(crate::util::now_unix_secs);
        self.jobs.remove_handle(job_id);
        if let Some(c) = self.running.get_mut(&machine_id) {
            *c = c.saturating_sub(1);
        }
        if self.netplan.as_ref().map(|d| d.job_id) == Some(job_id) {
            self.netplan = None;
        }
        // 超时/看门狗/取消/连接异常收场：远端进程可能没死透（收场动作只是 channel.close，
        // SIGHUP 是尽力而为——实测 apt-get 存活 86 分钟持 dpkg 锁）。带作业标记的命令
        // 另发一条独立连接的定向清理（扫 /proc/*/environ，TERM→KILL），残留必然释放
        let job_tag = self.job_tags.remove(&job_id);
        let suspect = match &result {
            Ok(o) => o.timed_out || o.watchdog_fired || o.exit_code == Some(130),
            Err(_) => !canceled,
        };
        if suspect && let Some(tag) = job_tag {
            if let Some(m) = self.state.machine(&machine_id).cloned() {
                let use_sudo = !m.root_login();
                let cmd = crate::steps::schema::wrap_final(
                    &crate::util::kill_leftovers_inner(&tag),
                    use_sudo,
                    false,
                );
                let mut stdin_data = String::new();
                if use_sudo {
                    if let Some(pw) = m.login_password() {
                        if !pw.is_empty() {
                            stdin_data.push_str(pw);
                            stdin_data.push('\n');
                        }
                    }
                }
                let req = ExecRequest {
                    command: cmd,
                    stdin_data,
                    pty: false,
                    timeout: Duration::from_secs(120),
                    no_output_watchdog: None,
                    cancel: None,
                };
                self.spawn_side_raw(
                    m,
                    "清理残留进程（按作业标记）".into(),
                    format!("lsg-kill:{tag}"),
                    req,
                );
            }
        }
        let step_tag = self.job_steps.remove(&job_id).map(|(_, t)| t);
        let batch_id = self.job_batch.remove(&job_id).unwrap_or(0);
        self.finish_job(FinishCtx {
            machine_id,
            job_id,
            title,
            result: result.ok(),
            out_text,
            clean_out,
            results,
            tail,
            canceled,
            started,
            step_tag,
            batch_id,
        });
    }

    /// 作业收尾的正体。拆出来是为了改网络的步骤（CapFlags::net_confirm）: 原作业的收尾
    /// 先被挂起（见 hold_for_net_guard），等另一条连接确认或回滚之后，改写结果再调一次
    /// 本函数回放——历史、徽标、队列推进走的还是这一条路，不另开分支
    fn finish_job(&mut self, f: FinishCtx) {
        if let Some(tag) = f.step_tag.as_deref() {
            if let Some(step_id) = tag.strip_prefix("net-confirm:") {
                self.on_net_guard_job(&f.machine_id, step_id, NetAction::Confirm, &f);
                return;
            }
            if let Some(step_id) = tag.strip_prefix("net-rollback:") {
                self.on_net_guard_job(&f.machine_id, step_id, NetAction::Rollback, &f);
                return;
            }
            if self
                .net_guards
                .get(&f.machine_id)
                .is_some_and(|g| g.job_id == f.job_id)
            {
                self.hold_for_net_guard(f);
                return;
            }
        }
        let FinishCtx {
            machine_id,
            job_id,
            title,
            result: outcome,
            out_text,
            clean_out,
            results,
            tail,
            canceled,
            started,
            step_tag,
            batch_id,
        } = f;
        let exit_ok = outcome.as_ref().map(|o| o.ok()).unwrap_or(false);

        // ---- 连接层状态（侧栏状态点红/绿的依据）----
        // 连接失败（outcome None，非用户取消）→ 记 conn_fail_at，状态点变红——
        // health 只反映上次成功探测的出网情况，连接失败不会经过它，以前点永远绿着；
        // 拿到执行结果（哪怕命令本身失败退出）说明 SSH 通路是好的 → 清除标记恢复绿色
        let mut conn_changed = false;
        if let Some(m) = self.state.machine_mut(&machine_id) {
            if outcome.is_some() {
                conn_changed = m.conn_fail_at.take().is_some();
            } else if !canceled {
                conn_changed = true;
                m.conn_fail_at = Some(crate::util::now_string());
            }
        }
        if conn_changed {
            self.mark_dirty();
        }

        let msg = match &outcome {
            None => format!("[完成] {title}: 执行异常（连接中断？）\n"),
            Some(o) if o.timed_out => format!("[完成] {title}: 总超时（日志可见进度）\n"),
            Some(o) if o.watchdog_fired => {
                // 提示按步骤区分：join 正常都有 [hb] 心跳喂狗，仍无输出超时说明 SSH
                // 层面真挂了；而 kubeadm 自身失败几乎都是 worker 本地 kubelet 起不来，
                // netplan 残留提示对它没有意义
                let hint = if step_tag.as_deref() == Some(builtin::NATIVE_JOIN_WORKER) {
                    "worker 上查 kubelet：journalctl -u kubelet -n 50（常见：containerd/CRI、cgroup driver、SELinux）"
                } else {
                    "可试「维护操作」清理 netplan 残留"
                };
                format!("[完成] {title}: 无输出超时（疑似卡住；{hint}）\n")
            }
            Some(o) => format!("[完成] {title}: {}\n", o.summary()),
        };
        if !tail.is_empty() {
            self.push_log(&machine_id, &tail);
        }
        self.push_log(&machine_id, &msg);

        let Some(step_tag) = step_tag else { return };
        let mid = machine_id;

        // 宿主机活性探测 / 系统指标采样是页面自动刷新用的后台检查：
        // 不归档、不入历史、失败不弹错（每几秒一次，入了历史就是刷屏）
        let is_host_probe = step_tag == "kvm-host-probe";
        let is_sysstat = step_tag == "ops-sysstat";
        let is_background = is_host_probe || is_sysstat;

        // ---- 可疑连接淘汰 ----
        // 无输出超时/总超时/被取消/异常收场的连接不可信（实测会出现在同一条连接上
        // 后续 exec 永久无输出的情况），直接从池中淘汰；下次执行自动重建（重连 < 1s）。
        // 串行控制台会话例外：淘汰会掐断交互会话。
        let suspect = match &outcome {
            None => true,
            Some(o) => o.timed_out || o.watchdog_fired || o.exit_code == Some(130),
        };
        // sysstat 走独立旁路连接：它超时/取消不代表共享连接坏了，更不能把长作业
        // （云镜像下载）正在用的池连接淘汰掉——否则会把创建中的 VM 作业连累断线。
        if suspect && !step_tag.starts_with("kvm-console") && !is_sysstat {
            let pool = self.pool.clone();
            let mid2 = mid.clone();
            self.jobs.spawn_future(async move { pool.drop_machine(&mid2).await });
        }

        // ---- 状态判定 ----
        let mut status = crate::history::classify_outcome(outcome.as_ref(), canceled, &out_text);
        // 退出码不可靠的步骤（备份系列）：退出 0 但汇总行有失败 → 判失败。
        // 必须在历史入库前完成，保证历史/徽标/队列三者口径一致
        if status == crate::history::S_OK {
            if let Some(step) = self.registry.iter().find(|s| s.id == step_tag) {
                if step.caps.parse_summary {
                    if let Some(n) = parse_fail_count(&out_text) {
                        if n > 0 {
                            status = crate::history::S_FAILED;
                        }
                    }
                }
            }
        }
        let duration_ms =
            (crate::util::now_unix_secs().saturating_sub(started)).saturating_mul(1000);
        let machine_name = self
            .state
            .machine(&mid)
            .map(|m| m.name.clone())
            .unwrap_or_else(|| mid.clone());
        let is_console = step_tag.starts_with("kvm-console");
        // 任务历史只归档脱敏后的输出：密码这类值不落盘
        let archive_text = if is_console || is_background {
            String::new()
        } else {
            format!("{clean_out}{tail}{msg}")
        };
        let log_name = if is_background {
            String::new()
        } else {
            self.history
                .archive_log(batch_id, job_id, &step_tag, &archive_text)
                .unwrap_or_default()
        };
        let base_summary = match &outcome {
            None => "执行异常".to_string(),
            Some(o) => o.summary(),
        };
        // KVM 步骤按目标 VM 标注摘要：否则"优雅关机VM 成功"不知道关的是哪台
        let base_summary = if step_tag.starts_with("kvm-") {
            let obj = self
                .state
                .machine(&mid)
                .and_then(|m| m.params.get(&step_tag))
                .and_then(|p| p.get("name"))
                .cloned()
                .unwrap_or_default();
            if obj.is_empty() {
                base_summary
            } else {
                format!("{base_summary}（目标 {obj}）")
            }
        } else {
            base_summary
        };
        let hist_summary = if is_console {
            "串行控制台会话".to_string()
        } else {
            match status {
                crate::history::S_CHANGED => format!("changed ({base_summary})"),
                crate::history::S_SKIPPED => "skipped".to_string(),
                _ => base_summary.clone(),
            }
        };
        let _ = if is_background {
            None
        } else {
            Some(self.history.insert(&NewJob {
                batch_id,
                machine_id: mid.clone(),
                machine_name,
                step_id: step_tag.clone(),
                title: title.clone(),
                status,
                summary: hist_summary,
                started,
                duration_ms,
                log_path: log_name,
            }))
        };
        // 失败即时提醒（巡检等静默批次除外，那些已有专门提示）
        if status == crate::history::S_FAILED
            && !is_console
            && !is_background
            && self.patrol_pending == 0
        {
            let name = self.state.machine(&mid).map(|m| m.name.clone()).unwrap_or_default();
            self.toast(format!("失败：{name} · {title}"));
        }

        // ---- 特殊 tag：串行控制台 ----
        if is_console {
            if self.kvm.console.as_ref().map(|c| c.job_id) == Some(job_id) {
                self.kvm.console = None;
            }
            // 非用户取消的自发退出（远端 virsh 自己挂了）：把报错带出来。窗口已经
            // 自动关闭，少了这条提示用户只会看到"开了一下自己没了"，不知道为什么
            // （典型：virsh console 报串口被上一个会话占用——重开竞态，命令侧已带重试）
            if !canceled {
                if let Some(reason) = console_error_reason(&out_text) {
                    self.toast(format!("串行控制台连接失败：{reason}"));
                    return;
                }
            }
            self.toast("串行控制台已断开");
            return;
        }

        // ---- 特殊 tag：实时监控的系统指标采样（入图表历史，静默） ----
        if step_tag == "ops-sysstat" {
            // 按 id 精确清理：被"停止监控"取消的旧作业迟到收尾时，不该清掉
            // 用户立刻重启后的新一轮在途状态
            self.ops.sysstat.finish(job_id);
            if matches!(
                status,
                crate::history::S_OK | crate::history::S_CHANGED | crate::history::S_SKIPPED
            ) {
                if let Some(s) = crate::ui::ops::parse_sysstat(&out_text) {
                    let hist = self.ops.sysstat.hist.entry(mid.clone()).or_default();
                    crate::ui::ops::SysSample::push(hist, s, 150);
                    self.ops.sysstat.last_err.clear();
                }
            } else if !canceled {
                // 用户主动停止监控导致的取消（exit 130）不是故障，不报错
                self.ops.sysstat.last_err = "采集失败：机器连不上或输出异常".into();
            }
            return;
        }

        // ---- 特殊 tag：运维台动作收尾——落定按钮旁的 ✓/✗（sysstat 高频采样除外） ----
        if step_tag.starts_with("ops-") && step_tag != "ops-sysstat" {
            let ok = matches!(
                status,
                crate::history::S_OK | crate::history::S_CHANGED | crate::history::S_SKIPPED
            );
            crate::ui::ops::record_action_end(self, &mid, &title, ok);
        }

        // ---- 特殊 tag：运维台作业 ----
        if step_tag.starts_with("ops-") {
            crate::ui::ops::handle_ops_finished(self, &step_tag, &mid, &out_text, exit_ok);
            return;
        }

        // ---- 特殊 tag：netplan 预检链 ----
        if let Some(orig) = step_tag.strip_prefix("preflight-lock:") {
            if !exit_ok {
                self.toast("netplan 预检执行失败，已跳过本次操作");
                return;
            }
            if out_text.contains("LOCKED") {
                self.pending_step = Some((mid.clone(), orig.to_string()));
                self.confirm = Some(ConfirmDialog {
                    title: "检测到 netplan try 残留".into(),
                    body: "存在残留的 netplan try 进程/锁（/run/netplan/netplan-try.ready），\n会挡住本次网络操作（正是之前 unbridge 卡死的原因）。\n\n将执行清理三步：pkill netplan try → 删除 ready 锁 → netplan apply，然后继续执行原操作？"
                        .into(),
                    yes_label: "清理并继续".into(),
                    action: ConfirmAction::CleanThenRun,
                    gate: None,
                    gate_input: String::new(),
                });
            } else {
                self.launch_step(&mid, orig);
            }
            return;
        }
        if let Some(orig) = step_tag.strip_prefix("netplan-clean:") {
            let ok = exit_ok && out_text.contains("---VERIFY---");
            if ok {
                self.toast("netplan 残留已清理（详见日志）");
                let orig = orig.to_string();
                self.launch_step(&mid, &orig);
            } else {
                self.toast("清理未完成，请查看日志（可能需要物理控制台处理）");
            }
            return;
        }
        if step_tag == "netplan-clean" {
            if exit_ok {
                self.toast("netplan 残留已清理（详见日志）");
            } else {
                self.toast("清理未完成，请查看日志");
            }
            return;
        }

        // ---- 特殊 tag：KVM 虚拟机清单 ----
        if step_tag == "kvm-inventory" {
            self.kvm.inventory_loading = false;
            // 命令没跑成 / 输出被截断都不是"没有 VM"：缓存一概不动。
            // 把失败说成空清单，下一条提示就成了"VM 凭空消失"
            if let Err(why) = crate::ui::kvm::inventory_complete(&out_text) {
                self.toast(format!("{why}，保留上次数据；详见日志"));
                self.push_log(&mid, &format!("[warn] {why}，保留上次数据\n"));
                return;
            }
            // 网桥列表与 virsh 清单相互独立（sysfs 直读），清单为空也要保存：
            // 创建虚拟机的网络下拉据此判断 br0 是否已创建
            let bridges = crate::ui::kvm::parse_bridges(&out_text);
            self.kvm.bridges.insert(mid.clone(), bridges);
            let vms = crate::ui::kvm::parse_inventory(&out_text);
            // 防抖：virsh 出错时脚本打 warn 且清单为空，此时不覆盖缓存（否则 VM 凭空消失）。
            // 没有 warn 的空清单是「宿主机确实 0 台 VM」，可以正常覆盖并同步状态栏
            if vms.is_empty() && crate::ui::kvm::inventory_empty_due_to_error(&out_text) {
                let kept = self.kvm.inventory.get(&mid).map(|v| v.len()).unwrap_or(0);
                let why = if out_text.contains("'virsh list' failed") {
                    "virsh 查询失败，libvirt 可能没在运行"
                } else {
                    "virsh 不可用"
                };
                self.toast(format!("清单为空（{why}），保留上次数据 {kept} 台；稍后再刷新"));
                self.push_log(&mid, &format!("[warn] 清单为空（{why}），保留上次数据（{kept} 台）\n"));
                return;
            }
            let n = vms.len();
            let stale_names: Vec<String> = {
                let ids = crate::ui::kvm::stale_vm_machine_ids(&self.state.machines, &mid, &vms);
                self.state
                    .machines
                    .iter()
                    .filter(|m| ids.iter().any(|id| id == &m.id))
                    .map(|m| m.name.clone())
                    .collect()
            };
            self.kvm.inventory.insert(mid.clone(), vms);
            self.kvm.inventory_at.insert(mid.clone(), crate::util::now_unix_secs());
            // 清单刷新（含删除/创建 VM 后的自动刷新）同步探测现状里的 VM 数，
            // 否则状态栏/属性窗口/资产台账要等重跑探测才跟着变
            if let Some(p) = self.state.machine_mut(&mid).and_then(|m| m.probe.as_mut()) {
                p.vm_count = Some(n as u32);
            }
            self.mark_dirty();
            let storage = crate::ui::kvm::parse_storage(&out_text);
            if !storage.is_empty() {
                self.kvm.storage.insert(mid.clone(), storage);
            }
            self.toast(if stale_names.is_empty() {
                format!("虚拟机清单已更新（{n} 台）")
            } else {
                format!(
                    "虚拟机清单已更新（{n} 台）；发现 {} 台已不存在的 VM 登记（{}），可在清单上方「清理失效登记」移除",
                    stale_names.len(),
                    stale_names.join("、")
                )
            });
            self.push_log(&mid, &format!("[ok] 虚拟机清单：{n} 台\n"));
            return;
        }

        // ---- 特殊 tag：KVM 页宿主机活性探测 ----
        if step_tag == "kvm-host-probe" {
            self.kvm.host_probing.remove(&mid);
            let ok = matches!(
                status,
                crate::history::S_OK | crate::history::S_CHANGED | crate::history::S_SKIPPED
            );
            if ok {
                self.kvm.probe_failed.remove(&mid);
                self.apply_host_probe(&mid, &out_text);
            } else {
                let why = match &outcome {
                    None => "SSH 连接中断".to_string(),
                    Some(o) if o.timed_out => "SSH 超时".to_string(),
                    Some(o) => format!("SSH 失败（{}）", o.summary()),
                };
                self.kvm.probe_failed.insert(mid.clone(), why.clone());
                self.push_log(
                    &mid,
                    &format!("[warn] 宿主机检测失败：{why}，已临时移出下拉（下轮自动复测）\n"),
                );
            }
            return;
        }

        // 仅注册表中的真实步骤继续走徽标/钩子/队列逻辑
        if !self.registry.iter().any(|s| s.id == step_tag) {
            return;
        }

        // 状态契约：ok/changed/skipped 都算成功（parse_summary 复核已提前完成）
        let success = matches!(
            status,
            crate::history::S_OK | crate::history::S_CHANGED | crate::history::S_SKIPPED
        );

        // join 预检常见失败：① worker 漏跑「节点准备」；② 上次 join 被超时/强杀截断，
        // 残留 kubelet.conf / bootstrap-kubelet.conf / ca.crt。都在日志里给出下一步动作
        if !success && step_tag == builtin::NATIVE_JOIN_WORKER {
            if out_text.contains("ip_forward") {
                self.push_log(
                    &mid,
                    "[warn] ip_forward is not 1 on this worker: run the worker's \"节点准备 (hostname/swap/内核)\" step first (sets overlay/br_netfilter, ip_forward=1 and CNI binaries), then retry join\n",
                );
                self.toast("worker 缺少节点准备：先跑「节点准备 (hostname/swap/内核)」再重试 join");
            }
            if out_text.contains("already exists") {
                self.push_log(
                    &mid,
                    "[warn] leftover kubeadm join state (kubelet.conf / bootstrap-kubelet.conf / ca.crt): run 'kubeadm reset -f' on this worker before retrying join\n",
                );
                self.toast("join 有残留：先执行 kubeadm reset -f 再重新加入集群");
            }
        }

        if success {
            match step_tag.as_str() {
                builtin::NATIVE_DETECT => {
                    let quiet = self.patrol_pending > 0;
                    if quiet {
                        self.patrol_pending -= 1;
                    }
                    self.apply_detect_result_quiet(&mid, &out_text, quiet);
                }
                builtin::NATIVE_REGISTRY_FACTS => self.apply_registry_facts(&mid, &out_text),
                // 部署卡跑完同样回填：脚本在「沿用现网」和「新装成功」时都输出 REGFACT 行
                // （现网镜像/端口/目录/上游），解析后覆盖保存——不用先跑探测卡输入框也是现网值
                "bk-registry-host" => self.apply_registry_facts(&mid, &out_text),
                "static-ip" => self.apply_host_update(&mid),
                "join-cp" => self.apply_join_capture(&mid, &out_text),
                "kvm-create" => self.apply_vm_pass(&mid, &out_text, &results),
                // VM 删除成功：联动清理机器树里登记过的 Machine（及其 K8s 集群归属）
                "kvm-destroy" => self.apply_vm_destroyed(&mid),
                // 集群生命周期状态联动：init 开始新集群 → 旧进度作废；
                // reset 清空本机数据 → 初始化/加入/升级进度作废（成员表徽章同步）
                "init" => {
                    if let Some(m) = self.state.machine_mut(&mid) {
                        crate::ui::k8s_mgmt::clear_progress_before_init(m);
                    }
                    self.mark_dirty();
                }
                "reset" => self.apply_reset_result(&mid),
                builtin::NATIVE_JOIN_WORKER => {
                    if let Some(m) = self.state.machine_mut(&mid) {
                        m.step_states.remove("reset");
                    }
                    self.mark_dirty();
                }
                // sec-ports：端口面盘点入库——属性窗口「端口面」段的数据源；
                // 截断（缺收尾 ---END---）时保留上次数据，语义同 kvm-inventory
                "sec-ports" => match crate::steps::builtin::parse_ports(&out_text) {
                    Some(entries) => {
                        let n = entries.len();
                        self.port_audit.insert(
                            mid.clone(),
                            crate::steps::builtin::PortAudit {
                                at: crate::util::now_string(),
                                entries,
                            },
                        );
                        self.toast(format!("端口面盘点完成（{n} 条），已更新属性窗口"));
                    }
                    None => {
                        self.toast("端口面输出不完整（可能被截断），保留上次数据；详见日志");
                        self.push_log(
                            &mid,
                            "[warn] ---PORTS--- 块不完整（缺收尾 ---END---），保留上次盘点\n",
                        );
                    }
                },
                // os-variant 列表按宿主机解析保存：创建虚拟机的 osvar 参数据此变下拉。
                // 候选随 state.json 落盘，重启后仍有效，不必每次先重跑 oslist
                "kvm-oslist" => {
                    let ids = crate::ui::kvm::parse_os_variants(&out_text);
                    if ids.is_empty() {
                        self.toast("os-variant 解析为空（未保存）：检查 osinfo-query / virt-install 是否可用");
                    } else {
                        let n = ids.len();
                        let host = self
                            .state
                            .machine(&mid)
                            .map(|m| m.name.clone())
                            .unwrap_or_else(|| mid.clone());
                        crate::ui::kvm::save_os_variants(self, &mid, ids);
                        self.toast(format!(
                            "os-variant 已保存（{n} 个，宿主机 {host}，重启后仍有效）：\
                            创建虚拟机的 os-variant 下拉候选来自这台机器"
                        ));
                    }
                }
                _ => {}
            }
        }
        // KVM 基础组件装/卸完成后（无论成败）自动重探测：刷新 probe.kvm_installed/libvirtd/vm_count，
        // KVM 管理页宿主机下拉（is_kvm_host）随之放行/收回这台机。
        // 失败的安装也可能留下半套组件（qemu 在、libvirtd 没起来），不重探测下拉就会拿过期数据误判
        if matches!(step_tag.as_str(), "kvm-install" | "kvm-uninstall") {
            self.launch_step(&mid, builtin::NATIVE_DETECT);
        }
        // 换源完成后自动重探测：镜像判定（mirror_kind/provider）写进探测现状条与
        // 向导提示，不重探测的话换完源向导仍显示换源前的"官方源·建议执行"
        if step_tag == "mirror" {
            self.launch_step(&mid, builtin::NATIVE_DETECT);
        }

        if !success && step_tag == builtin::NATIVE_DETECT && self.patrol_pending > 0 {
            self.patrol_pending -= 1;
            self.push_log(&mid, "[ERROR] 巡检：探测/体检失败\n");
            let name = self
                .state
                .machine(&mid)
                .map(|m| m.name.clone())
                .unwrap_or_default();
            self.toast(format!("巡检异常：机器 {name} 探测失败（看日志）"));
        }

        if let Some(m) = self.state.machine_mut(&mid) {
            let summary = match status {
                crate::history::S_CHANGED => format!("changed ({base_summary})"),
                crate::history::S_SKIPPED => "skipped".to_string(),
                _ => base_summary.clone(),
            };
            let st = match status {
                crate::history::S_OK => StepStatus::Ok,
                crate::history::S_CHANGED => StepStatus::Changed,
                crate::history::S_SKIPPED => StepStatus::Skipped,
                crate::history::S_CANCELED => StepStatus::Canceled,
                _ => StepStatus::Failed,
            };
            m.step_states.insert(
                step_tag.clone(),
                StepState {
                    status: st,
                    finished_at: crate::util::now_string(),
                    exit_code: outcome.as_ref().and_then(|o| o.exit_code),
                    summary,
                },
            );
        }
        self.mark_dirty();
        // KVM 生命周期操作成功后待刷新清单（等该机器作业清零再触发）。
        // 只读查询（oslist/check/list/img-url 等）不改 VM 状态，不能连带刷清单：
        // 「刷新候选」重跑 oslist 时若跟着拉 inventory，空机器会误报「清单为空」，
        // 把人误导到 libvirtd 上（实际只是没有 VM / 本就没跑过 inventory）。
        if kvm_step_needs_inv_refresh(&step_tag)
            && matches!(status, crate::history::S_OK | crate::history::S_CHANGED)
        {
            self.kvm_refresh_after = true;
        }
        self.advance_run_queue(&mid, &step_tag, success);
    }

    /// KVM 页宿主机活性探测：对候选机下发一遍探测命令（与「探测」步骤同内容）。
    /// 结果静默应用（apply_host_probe），不进任务历史、失败不弹窗——
    /// 它是页面自动刷新机制，不是用户动作。下拉的"上架/下架"全靠它保持真实。
    pub(crate) fn launch_host_probe(&mut self, machine_id: &str) {
        let Some(m) = self.state.machine(machine_id).cloned() else { return };
        let inner = format!(
            "{}; echo ---HEALTH---; {}",
            builtin::DETECT_CMD,
            builtin::health_cmd(&self.state.settings.health_url, &self.state.settings.proxy)
        );
        let req = ExecRequest {
            command: crate::steps::schema::wrap_final(&inner, false, false),
            stdin_data: String::new(),
            pty: false,
            timeout: Duration::from_secs(self.state.settings.exec_timeout_secs.max(30)),
            no_output_watchdog: Some(Duration::from_secs(
                self.state.settings.no_output_watchdog_secs.max(30),
            )),
            cancel: None,
        };
        self.spawn_raw(m, "宿主机检测".into(), "kvm-host-probe".into(), req, vec![]);
    }

    /// 作业结束: 取出累积的输出并交去收尾。原作业的收尾迟迟不来时代收尾也走这里
    fn collect_and_finish(
        &mut self,
        machine_id: String,
        job_id: u64,
        title: String,
        result: anyhow::Result<crate::ssh::ExecOutcome>,
    ) {
        // 兜底代收过尾的原作业（那条会话冻住了），真实收尾迟到时簿记早已做完: 丢弃
        if self.net_guard_force_done.remove(&job_id) {
            return;
        }
        let out = self.job_out.remove(&job_id).unwrap_or_default();
        // 作业收尾：冲刷过滤器里残留的半行。clean 是脱敏后的完整输出
        // （任务历史只归档它），results 是结果块里解析出的键值
        let mut tail = String::new();
        let mut clean = String::new();
        let mut results = std::collections::BTreeMap::new();
        if let Some(mut f) = self.job_filters.remove(&job_id) {
            f.finish();
            tail = f.take_new();
            results = std::mem::take(&mut f.results);
            clean = f.clean().to_string();
        }
        self.handle_finished(machine_id, job_id, title, result, out, clean, results, tail);
    }

    // ---------- 改网络的步骤: 确认或回滚（状态机在 netguard.rs，这里只执行它的动作） ----------

    /// 这个作业是带兜底的改网络步骤，且标记还没到
    fn job_needs_net_guard(&self, job_id: u64) -> bool {
        if self.net_guards.values().any(|g| g.job_id == job_id) {
            return false;
        }
        self.job_steps
            .get(&job_id)
            .and_then(|(_, tag)| self.registry.iter().find(|s| s.id == *tag))
            .is_some_and(|s| s.caps.net_confirm)
    }

    /// 脚本登记回滚后打的标记到了: 开始守护这个作业
    fn on_net_guard_marker(&mut self, mid: &str, job_id: u64, line: &str) {
        let Some((target, seconds)) = crate::netguard::parse_marker(line) else { return };
        let Some(step) = self
            .job_steps
            .get(&job_id)
            .and_then(|(_, tag)| self.registry.iter().find(|s| s.id == *tag))
            .cloned()
        else {
            return;
        };
        let Some(m) = self.state.machine(mid).cloned() else { return };
        let old_host = m.host.clone();
        // 地址会变的步骤（静态 IP）: 先按新地址登记——确认的连接要往新地址打；回滚时再还原
        if step.caps.update_host_after && target != m.host {
            if let Some(mm) = self.state.machine_mut(mid) {
                mm.host = target.clone();
            }
            self.mark_dirty();
        }
        // 原作业的收尾可能永远不来（会话冻住）: 现在把它收尾要用的信息记下来
        let meta = crate::netguard::OrigMeta {
            title: step.title.clone(),
            started: self
                .jobs
                .started_unix_of(job_id)
                .unwrap_or_else(crate::util::now_unix_secs),
            batch_id: self.job_batch.get(&job_id).copied().unwrap_or(0),
        };
        self.net_guards.insert(
            mid.to_string(),
            crate::netguard::NetGuard::on_marker(
                job_id,
                &step.id,
                &step.title,
                &target,
                seconds,
                &old_host,
                meta,
                Instant::now(),
            ),
        );
        self.push_log(
            mid,
            &format!("[info] 这次网络变更带自动回滚：{seconds} 秒内未确认就还原；正在用新连接确认…\n"),
        );
        self.toast(format!(
            "{}：网络变更已下发，正在确认（{seconds} 秒内未确认自动回滚）",
            m.name
        ));
    }

    /// 原作业结束了、兜底还没有结论: 把收尾挂起，等确认或回滚后回放
    fn hold_for_net_guard(&mut self, f: FinishCtx) {
        let mid = f.machine_id.clone();
        let Some(mut g) = self.net_guards.remove(&mid) else {
            return self.finish_job(f);
        };
        let acts = g.original_finished(f, Instant::now());
        self.run_guard_actions(&mid, &mut g, acts);
        self.net_guards.insert(mid, g);
    }

    /// 确认 / 回滚作业结束了
    fn on_net_guard_job(&mut self, mid: &str, step_id: &str, action: NetAction, f: &FinishCtx) {
        let Some(mut g) = self.net_guards.remove(mid) else { return };
        if g.step_id != step_id && g.confirm_job != Some(f.job_id) {
            self.net_guards.insert(mid.to_string(), g);
            return;
        }
        let acts =
            g.guard_job_finished(action, f.job_id, f.result.as_ref(), &f.out_text, Instant::now());
        self.run_guard_actions(mid, &mut g, acts);
        self.net_guards.insert(mid.to_string(), g);
    }

    fn run_guard_actions(&mut self, mid: &str, g: &mut crate::netguard::NetGuard, acts: Vec<Action>) {
        for a in acts {
            match a {
                Action::DropPool => self.drop_pool(mid),
                Action::CancelOriginal => {
                    g.mark_self_canceled(Instant::now());
                    self.jobs.cancel_job(g.job_id);
                }
                Action::ForceFinish => {
                    // 只由 net_guard_tick 产出并在那里处理（要把守护项先从表里拿出来）
                }
                Action::Spawn(kind) => {
                    let id = self.launch_net_guard_job(mid, &g.step_id, kind);
                    g.confirm_job = Some(id);
                }
                Action::Log(t) => self.push_log(mid, &t),
                Action::Toast(t) => self.toast(t),
            }
        }
    }

    /// 每帧推进兜底: 发车、收场、回放
    fn net_guard_tick(&mut self) {
        if self.net_guards.is_empty() {
            return;
        }
        let now = Instant::now();
        let ids: Vec<String> = self.net_guards.keys().cloned().collect();
        for mid in ids {
            let Some(mut g) = self.net_guards.remove(&mid) else { continue };
            let mut force = false;
            if !g.is_resolved() {
                for a in g.tick(now) {
                    if a == Action::ForceFinish {
                        force = true;
                    } else {
                        self.run_guard_actions(&mid, &mut g, vec![a]);
                    }
                }
            }
            if g.is_resolved() {
                let f = g.held.take().expect("is_resolved implies held");
                self.replay_net_guard(&mid, g, f);
            } else if force && g.held.is_none() {
                self.finish_original_forcibly(&mid, g);
            } else {
                self.net_guards.insert(mid, g);
            }
        }
    }

    fn drop_pool(&self, mid: &str) {
        let pool = self.pool.clone();
        let mid = mid.to_string();
        self.jobs_rt_spawn(async move { pool.drop_machine(&mid).await });
    }

    /// 确认 / 回滚作业: 上传 setup-ip.sh 并执行它的 net-confirm / net-rollback。
    /// 与普通步骤同一套上传与 sudo 机制；连接走连接池（DropPool 之后就是全新的连接）
    fn launch_net_guard_job(&mut self, mid: &str, step_id: &str, kind: NetAction) -> u64 {
        let Some(m) = self.state.machine(mid).cloned() else { return 0 };
        let (sub, title, tag) = match kind {
            NetAction::Confirm => ("net-confirm", "确认网络变更（保持新配置）", format!("net-confirm:{step_id}")),
            NetAction::Rollback => ("net-rollback", "回滚网络变更", format!("net-rollback:{step_id}")),
        };
        let inner = format!("bash {} {sub}", crate::scripts::remote_path("setup-ip.sh"));
        let cmd = crate::steps::schema::wrap_final(&inner, !m.root_login(), false);
        let mut stdin_data = String::new();
        if !m.root_login() {
            if let Some(pw) = m.login_password() {
                if !pw.is_empty() {
                    stdin_data.push_str(pw);
                    stdin_data.push('\n');
                }
            }
        }
        let req = ExecRequest {
            command: cmd,
            stdin_data,
            pty: false,
            // 连不上新地址时连接阶段就要吃掉不少时间；超时按失败处理，稍后重试
            timeout: Duration::from_secs(25),
            no_output_watchdog: None,
            cancel: None,
        };
        let uploads = crate::scripts::prepare_uploads(
            &[crate::scripts::ScriptName::SetupIp],
            &self.state.settings,
        );
        self.spawn_raw(m, title.to_string(), tag, req, uploads)
    }

    /// 结论有了: 按结论改写原作业的结果并回放它的收尾（历史、徽标、队列推进都在那一边）
    fn replay_net_guard(&mut self, mid: &str, g: crate::netguard::NetGuard, mut f: FinishCtx) {
        let confirmed = g.result.unwrap_or(false);
        if let Some(j) = g.confirm_job {
            self.jobs.cancel_job(j);
        }
        if !confirmed {
            // 回滚了: 地址还原成变更前的
            if let Some(m) = self.state.machine_mut(mid) {
                if m.host != g.old_host {
                    m.host = g.old_host.clone();
                    self.mark_dirty();
                }
            }
            self.drop_pool(mid);
        }
        let note = g.resolution_note();
        f.out_text.push_str(&note);
        f.clean_out.push_str(&note);
        f.result = Some(crate::ssh::ExecOutcome {
            exit_code: Some(if confirmed { 0 } else { 1 }),
            timed_out: false,
            watchdog_fired: false,
        });
        f.canceled = false;
        self.push_log(mid, &note);
        self.finish_job(f);
        // 回滚之后新地址一直连不上: 状态点要红，提醒人去看（旧地址大概率是通的）
        if !confirmed && g.conn_failed {
            if let Some(m) = self.state.machine_mut(mid) {
                m.conn_fail_at = Some(crate::util::now_string());
            }
            self.mark_dirty();
        }
    }

    /// 原作业的收尾迟迟不来（取消之后会话还冻着）: 用登记时记下的信息代它收尾。
    /// handle_finished 从来没跑过，簿记（运行计数/作业表/过滤器）在这里手工补齐；
    /// 之后真收尾若迟到，net_guard_force_done 里留了记号，collect_and_finish 会把它丢掉
    fn finish_original_forcibly(&mut self, mid: &str, g: crate::netguard::NetGuard) {
        let job_id = g.job_id;
        self.jobs.cancel_job(job_id);
        self.jobs.remove_handle(job_id);
        if let Some(c) = self.running.get_mut(mid) {
            *c = c.saturating_sub(1);
        }
        if self.netplan.as_ref().map(|d| d.job_id) == Some(job_id) {
            self.netplan = None;
        }
        self.job_steps.remove(&job_id);
        self.job_batch.remove(&job_id);
        self.job_filters.remove(&job_id);
        self.job_out.remove(&job_id);
        self.net_guard_force_done.insert(job_id);
        self.push_log(
            mid,
            "[warn] 原作业一直没有收尾（会话已冻住）：按确认结果代为收尾\n",
        );
        let f = FinishCtx {
            machine_id: mid.to_string(),
            job_id,
            title: g.meta.title.clone(),
            result: None,
            out_text: String::new(),
            clean_out: String::new(),
            results: Default::default(),
            tail: String::new(),
            canceled: true,
            started: g.meta.started,
            step_tag: Some(g.step_id.clone()),
            batch_id: g.meta.batch_id,
        };
        self.replay_net_guard(mid, g, f)
    }

    /// 宿主机探测结果的静默应用：只更新 distro/health/probe。
    /// 不弹 toast、不做参数预填/代理建议（那些是显式「探测」步骤的交互行为）；
    /// 健康不通在这里也不算异常——宿主机判定只看 qemu/libvirtd。
    fn apply_host_probe(&mut self, machine_id: &str, out: &str) {
        let arch = out
            .split("---ARCH---")
            .nth(1)
            .and_then(|s| s.split("---ROUTE---").next())
            .map(str::trim)
            .unwrap_or("")
            .to_string();
        let os_part = out.split("---ARCH---").next().unwrap_or("");
        let mut info = crate::scripts::parse_os_release(os_part);
        info.arch = arch;
        if info.pretty.is_empty() {
            info.pretty = format!("{} {}", info.id, info.version);
        }
        let health = out
            .split("---HEALTH---")
            .nth(1)
            .map(crate::steps::builtin::parse_health)
            .unwrap_or_default();
        let probe = crate::steps::builtin::parse_probe(out);
        if let Some(m) = self.state.machine_mut(machine_id) {
            m.distro = Some(info);
            m.health = Some(health);
            m.probe = Some(probe);
        }
        self.mark_dirty();
    }

    fn apply_detect_result_quiet(
        &mut self,
        machine_id: &str,
        out: &str,
        quiet: bool,
    ) {
        if !quiet {
            return self.apply_detect_result(machine_id, out);
        }
        let arch = out
            .split("---ARCH---")
            .nth(1)
            .and_then(|s| s.split("---ROUTE---").next())
            .map(str::trim)
            .unwrap_or("")
            .to_string();
        let os_part = out.split("---ARCH---").next().unwrap_or("");
        let mut info = crate::scripts::parse_os_release(os_part);
        info.arch = arch;
        if info.pretty.is_empty() {
            info.pretty = format!("{} {}", info.id, info.version);
        }
        let health = out
            .split("---HEALTH---")
            .nth(1)
            .map(crate::steps::builtin::parse_health)
            .unwrap_or_default();
        let probe = crate::steps::builtin::parse_probe(out);
        let (dok, pok) = (health.direct_ok, health.proxy_ok);
        if let Some(m) = self.state.machine_mut(machine_id) {
            m.distro = Some(info);
            m.health = Some(health);
            m.probe = Some(probe);
        }
        self.mark_dirty();
        if !dok && !pok {
            let name = self
                .state
                .machine(machine_id)
                .map(|m| m.name.clone())
                .unwrap_or_default();
            self.toast(format!("巡检异常：{name} 直连与代理均不通"));
        } else {
            self.push_log(
                machine_id,
                &format!(
                    "[ok] 巡检通过：直连:{} 代理:{}\n",
                    if dok { "√" } else { "×" },
                    if pok { "√" } else { "×" }
                ),
            );
        }
    }

    fn apply_detect_result(&mut self, machine_id: &str, out: &str) {
        let arch = out
            .split("---ARCH---")
            .nth(1)
            .and_then(|s| s.split("---ROUTE---").next())
            .map(str::trim)
            .unwrap_or("")
            .to_string();
        let os_part = out.split("---ARCH---").next().unwrap_or("");
        let mut info = crate::scripts::parse_os_release(os_part);
        info.arch = arch;
        if info.pretty.is_empty() {
            info.pretty = format!("{} {}", info.id, info.version);
        }
        let health = out
            .split("---HEALTH---")
            .nth(1)
            .map(crate::steps::builtin::parse_health)
            .unwrap_or_default();
        let probe = crate::steps::builtin::parse_probe(out);

        let reg = self.registry.clone();
        let settings = self.state.settings.clone();
        let mut summary = String::new();
        if let Some(m) = self.state.machine_mut(machine_id) {
            m.distro = Some(info.clone());
            m.health = Some(health.clone());
            m.probe = Some(probe.clone());
            if let Some(need) = health.proxy_needed() {
                if need {
                    m.enabled_steps.insert("proxy".into());
                } else {
                    m.enabled_steps.remove("proxy");
                }
            }
            for sid in m.enabled_steps.clone() {
                crate::steps::ensure_params(m, &sid, &reg, &settings);
            }
            // 现状预填：静态 IP 参数为空时，用探测到的网卡/IP/网关补默认值
            if let Some(entry) = m.params.get_mut("static-ip") {
                let mut fill = |key: &str, val: &str| {
                    if let Some(v) = entry.get(key) {
                        if v.trim().is_empty() && !val.is_empty() {
                            entry.insert(key.to_string(), val.to_string());
                        }
                    }
                };
                fill("iface", &probe.primary_iface);
                fill("ip", &probe.primary_ip);
                fill("gateway", &probe.primary_gateway);
            }
            let container_part = {
                let cs = probe.container_summary();
                if cs.is_empty() {
                    "容器: 未使用".to_string()
                } else {
                    cs
                }
            };
            summary = format!(
                "{} · {}；直连:{} 代理:{}；{}；{}",
                info.pretty,
                info.arch,
                if health.direct_ok { "√" } else { "×" },
                if health.proxy_ok { "√" } else { "×" },
                probe.mirror_summary(),
                container_part
            );
        }
        self.mark_dirty();
        self.toast(format!("探测完成: {summary}"));
    }

    fn apply_host_update(&mut self, machine_id: &str) {
        let new_ip = self
            .state
            .machine(machine_id)
            .and_then(|m| m.params.get("static-ip").and_then(|p| p.get("ip")).cloned())
            .map(|v| v.split('/').next().unwrap_or("").trim().to_string())
            .filter(|s| !s.is_empty());
        let Some(ip) = new_ip else { return };
        let changed = self
            .state
            .machine(machine_id)
            .map(|m| m.host != ip)
            .unwrap_or(false);
        if changed {
            if let Some(m) = self.state.machine_mut(machine_id) {
                m.host = ip.clone();
            }
            self.mark_dirty();
            let mid = machine_id.to_string();
            let pool = self.pool.clone();
            self.jobs_rt_spawn(async move { pool.drop_machine(&mid).await });
            self.toast(format!("静态 IP 已生效：机器地址更新为 {ip}，连接池已重置"));
        }
    }

    /// 现网 registry 探测成功收尾：REGFACT 行 → 覆盖保存到「部署 registry 私服」卡参数。
    /// machine.params 是卡片渲染与 ensure_params 执行取值的同一份数据（wizard 双向绑定），
    /// 这里覆盖即渲染/执行/连跑队列三处同步；absent 的实例不碰对应输入框（保持默认值）
    fn apply_registry_facts(&mut self, machine_id: &str, out: &str) {
        let facts = builtin::parse_registry_facts(out);
        if facts.is_empty() {
            self.toast("未解析到 REGFACT 输出（远端 docker 不可用？）");
            return;
        }
        let mut params = self
            .state
            .machine(machine_id)
            .and_then(|m| m.params.get("bk-registry-host").cloned())
            .unwrap_or_default();
        let mut summary: Vec<String> = Vec::new();
        for f in &facts {
            match f.role.as_str() {
                "host" if f.state != "absent" => {
                    params.insert("image".into(), f.image.clone());
                    params.insert("port".into(), f.port.clone());
                    params.insert("data_dir".into(), f.dir.clone());
                    summary.push(format!("私服 {} 端口{} 目录{}", f.image, f.port, f.dir));
                }
                "cache" if f.state != "absent" => {
                    params.insert("cache_port".into(), f.port.clone());
                    params.insert("cache_data_dir".into(), f.dir.clone());
                    if !f.upstream.is_empty() {
                        params.insert("upstream".into(), f.upstream.clone());
                    }
                    params.insert("cache_enabled".into(), "true".into());
                    summary.push(format!("缓存 端口{} 目录{}", f.port, f.dir));
                }
                _ => {}
            }
        }
        if summary.is_empty() {
            self.toast("本机没有已部署的 registry 实例：部署卡输入框保持默认值，直接部署即可");
            return;
        }
        if let Some(m) = self.state.machine_mut(machine_id) {
            m.params.insert("bk-registry-host".into(), params);
        }
        self.mark_dirty();
        self.toast(format!("已按现网覆盖保存部署参数：{}", summary.join("；")));
        self.push_log(machine_id, &format!("[ok] registry facts: {}\n", summary.join("；")));
    }

    fn apply_join_capture(&mut self, machine_id: &str, out: &str) {
        let Some(jc) = builtin::parse_join_command(out) else {
            self.toast("未在输出中找到 kubeadm join 命令");
            return;
        };
        let cid = self.state.machine(machine_id).and_then(|m| m.cluster_id.clone());
        match cid {
            Some(c) => {
                self.state.join_commands.insert(c, jc.clone());
                self.mark_dirty();
                self.toast("已捕获 join 命令并存入所属集群（K8s 管理页可一键下发 worker）");
                self.push_log(machine_id, &format!("[ok] join 命令: {jc}\n"));
            }
            None => {
                self.toast("机器未加入集群，join 命令无法保存（在「K8s 管理」页把它加进集群）");
            }
        }
    }

    /// reset 成功收尾：该机的初始化/加入/升级进度状态作废（成员表徽章回到
    /// 未执行/已重置）；控制面被 reset 时缓存的 join 命令一并清除（token 已失效）
    fn apply_reset_result(&mut self, machine_id: &str) {
        let cp_cluster = crate::ui::k8s_mgmt::apply_reset_progress(&mut self.state, machine_id);
        if let Some(cid) = cp_cluster
            && self.state.join_commands.remove(&cid).is_some()
        {
            self.toast("控制面已重置：缓存的 join 命令已清除，重新 init 后请重新生成");
        }
        self.mark_dirty();
    }

    /// kvm-destroy 成功收尾：把清单里这台 VM 在宿主机上登记过的 Machine（机器树
    /// 子节点 + K8s 集群成员）一起移除，KVM/K8s 两页与机器树同步联动
    fn apply_vm_destroyed(&mut self, host_machine_id: &str) {
        let vm_name = self
            .state
            .machine(host_machine_id)
            .and_then(|m| m.params.get("kvm-destroy"))
            .and_then(|p| p.get("name"))
            .cloned()
            .unwrap_or_default();
        let removed =
            crate::ui::kvm::cleanup_after_vm_destroy(self, host_machine_id, &vm_name);
        if !removed.is_empty() {
            self.toast(format!(
                "VM「{vm_name}」已删除，并同步移除登记机器：{}（K8s 成员已联动）",
                removed.join("、")
            ));
            self.push_log(
                host_machine_id,
                &format!("[ok] 已联动移除登记机器：{}\n", removed.join("、")),
            );
        }
    }

    /// kvm-create 完成后记录 VM 登录凭据（清单「记录凭据」的默认值来源）。
    /// 优先级：脚本输出里的结果块（vm_name / vm_user / vm_pass）> 旧版的 `login user/pass :` 行
    /// > 步骤参数里用户填的值。密码只进 vm_created_creds——不写宿主机备注，日志里的
    /// 密码行也已打码，避免密码随 state.json / 任务历史 / 日志导出扩散。
    fn apply_vm_pass(
        &mut self,
        machine_id: &str,
        out: &str,
        results: &std::collections::BTreeMap<String, String>,
    ) {
        let (param_name, param_user, param_pass) = self
            .state
            .machine(machine_id)
            .map(|m| {
                let p = m.params.get("kvm-create");
                (
                    p.and_then(|p| p.get("name")).cloned().unwrap_or_default(),
                    p.and_then(|p| p.get("vmuser")).cloned().unwrap_or_default(),
                    p.and_then(|p| p.get("vmpass")).cloned().unwrap_or_default(),
                )
            })
            .unwrap_or_default();
        let res = |k: &str| results.get(k).cloned().filter(|v| !v.trim().is_empty());
        let filled = |v: &str| (!v.trim().is_empty()).then(|| v.to_string());

        // 创建时的真实凭据：脚本实际注入的值优先，其次步骤参数
        let vm_name = res("vm_name").or_else(|| filled(&param_name)).unwrap_or_default();
        let user = res("vm_user")
            .or_else(|| builtin::parse_vm_login_user(out))
            .or_else(|| filled(&param_user))
            .unwrap_or_default();
        let pass = res("vm_pass")
            .or_else(|| builtin::parse_vm_password(out))
            .or_else(|| filled(&param_pass))
            .unwrap_or_default();
        if !vm_name.is_empty() && !user.is_empty() && !pass.is_empty() {
            self.state
                .vm_created_creds
                .retain(|c| !(c.host_machine_id == machine_id && c.vm_name == vm_name));
            self.state.vm_created_creds.push(crate::model::VmCreatedCred {
                host_machine_id: machine_id.to_string(),
                vm_name: vm_name.clone(),
                username: user.clone(),
                password: pass,
                password_in_keychain: false,
            });
            self.toast(format!(
                "VM 创建完成，已记录登录凭据（用户 {user}）——密码在清单该 VM 的「记录凭据」里查看"
            ));
        }
        self.mark_dirty();
    }

    fn jobs_rt_spawn(&self, fut: impl std::future::Future<Output = ()> + Send + 'static) {
        self.jobs.spawn_future(fut);
    }

    // ---------- 顶层绘制（实现在 ui/ 模块） ----------

    fn draw_top_bar(&mut self, root: &mut egui::Ui) {
        ui::draw_top_bar(self, root);
    }
    fn draw_side_panel(&mut self, root: &mut egui::Ui) {
        ui::machines::side_panel(self, root);
    }
    fn draw_props_panel(&mut self, root: &mut egui::Ui) {
        ui::props_panel(self, root);
    }
    fn draw_central(&mut self, root: &mut egui::Ui) {
        ui::draw_central(self, root);
    }
    fn draw_status_bar(&mut self, root: &mut egui::Ui) {
        ui::draw_status_bar(self, root);
    }
    fn draw_logs_panel(&mut self, root: &mut egui::Ui) {
        ui::logs::bottom_panel(self, root);
    }
    fn draw_dialogs(&mut self, ctx: &egui::Context) {
        ui::draw_dialogs(self, ctx);
    }
    fn draw_toasts(&mut self, ctx: &egui::Context) {
        ui::draw_toasts(self, ctx);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    // 控制台自发退出（窗口自动关闭）时的失败原因提取：取最后一条含 error 的行
    #[test]
    fn console_error_reason_picks_last_error_line() {
        let out = "Connected to domain 'r1'\r\n\
                   Escape character is ^]\r\n\
                   error: operation failed: Active console session exists for domain r1\r\n";
        let r = console_error_reason(out).expect("要能取到报错行");
        assert!(r.contains("Active console session exists"), "取到串口占用报错: {r}");

        // 多条 error 行取最后一条（最接近退出时刻的）
        let multi = "error: first\nerror: last one\n";
        assert_eq!(console_error_reason(multi).as_deref(), Some("error: last one"));

        // 正常断开没有 error 行 → None（走「已断开」提示）
        assert_eq!(console_error_reason("Connected to domain 'r1'\n"), None);
        assert_eq!(console_error_reason(""), None);
    }

    #[test]
    fn termbuf_crlf_keeps_echoed_line() {
        // 回归：shell 回显 "host" 后跟 \r\n，不能把 host 这行删掉
        let mut t = TermBuf::with_cap(0);
        t.push("root@vm:~# ");
        t.push("host");
        t.push("\r\n");
        assert_eq!(t.data, "root@vm:~# host\n");
    }

    #[test]
    fn termbuf_crlf_split_across_chunks() {
        // \r 和 \n 落在不同 TCP 块里也要正确换行
        let mut t = TermBuf::with_cap(0);
        t.push("host\r");
        t.push("\n");
        t.push("next\r\n");
        assert_eq!(t.data, "host\nnext\n");
    }

    #[test]
    fn termbuf_cr_overwrite_current_line() {
        // CR 后跟普通字符才是行覆盖（进度条刷新）
        let mut t = TermBuf::with_cap(0);
        t.push("progress: 10%");
        t.push("\rprogress: 20%");
        assert_eq!(t.data, "progress: 20%");
    }

    #[test]
    fn termbuf_cr_at_end_pending() {
        // CR 落在块末尾：留到下个块判断，不提前删除
        let mut t = TermBuf::with_cap(0);
        t.push("prompt\r");
        assert_eq!(t.data, "prompt");
        t.push("X");
        assert_eq!(t.data, "X");
    }

    #[test]
    fn kvm_read_only_steps_do_not_refresh_inventory() {
        // 只读查询不改 VM 状态，跑完不该连带刷清单（「刷新候选」重跑 oslist 尤其明显）
        for s in [
            "kvm-oslist",
            "kvm-check",
            "kvm-list",
            "kvm-img-url",
            "kvm-snapshot-list",
            "kvm-osdb-update",
            "kvm-host-probe",
        ] {
            assert!(!kvm_step_needs_inv_refresh(s), "{s} 不应触发清单刷新");
        }
        // 真正改 VM 状态的步骤仍要刷新
        for s in [
            "kvm-create",
            "kvm-start",
            "kvm-stop",
            "kvm-destroy",
            "kvm-clone",
            "kvm-install",
            "kvm-uninstall",
            "kvm-bridge",
            "kvm-natrange",
            "kvm-snapshot",
            "kvm-snapshot-restore",
            "kvm-snapshot-delete",
        ] {
            assert!(kvm_step_needs_inv_refresh(s), "{s} 应触发清单刷新");
        }
        assert!(!kvm_step_needs_inv_refresh("mirror"));
    }
}

/// KVM 步骤跑完后是否需要自动刷新虚拟机清单。
/// 只读查询不改 VM 状态，排除掉：否则 KVM 页「刷新候选」重跑 oslist 会连带拉
/// inventory，在空机器上报「清单为空（virsh 无输出）」，看着像 libvirtd 挂了。
pub(crate) fn kvm_step_needs_inv_refresh(step_tag: &str) -> bool {
    const READ_ONLY: &[&str] = &[
        "kvm-host-probe", // 宿主机活性探测：每轮都刷会把空机器刷出告警
        "kvm-check",      // 硬件就绪检查
        "kvm-oslist",     // 列出 os-variant（「刷新候选」走的就是它）
        "kvm-osdb-update", // 更新 osinfo-db
        "kvm-list",       // 人读 VM 列表
        "kvm-img-url",    // 预览镜像 URL
        "kvm-snapshot-list", // 列出快照
    ];
    step_tag.starts_with("kvm-") && !READ_ONLY.contains(&step_tag)
}

/// 从串行控制台输出里提取最后的报错行（virsh/sudo 的 error 行），没有则 None。
/// 控制台窗口在作业结束时会自动关闭，这条提示是用户唯一的失败原因来源。
fn console_error_reason(out_text: &str) -> Option<String> {
    let line = out_text
        .lines()
        .rev()
        .map(str::trim)
        .find(|l| !l.is_empty() && l.to_ascii_lowercase().contains("error"))?;
    Some(line.chars().take(160).collect())
}

/// 解析备份脚本汇总行里的 "失败: N"（兼容 "失败:12" 与 "失败: 12" 两种排版）
pub(crate) fn parse_fail_count(text: &str) -> Option<u32> {
    for line in text.lines() {
        let toks: Vec<&str> = line.split_whitespace().collect();
        for (i, t) in toks.iter().enumerate() {
            if *t == "失败:" {
                if let Some(next) = toks.get(i + 1) {
                    if let Ok(n) = next.parse::<u32>() {
                        if n > 0 {
                            return Some(n);
                        }
                    }
                }
            } else if let Some(r) = t.strip_prefix("失败:") {
                if let Ok(n) = r.parse::<u32>() {
                    if n > 0 {
                        return Some(n);
                    }
                }
            }
        }
    }
    None
}
