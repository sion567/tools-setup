//! 改网络的"确认或回滚"——GUI 侧状态机。
//!
//! 脚本（setup-ip.sh / kvm-setup.sh）在动网络之前登记一个 N 秒后自动还原的定时器，
//! 并打一行 `---NET-GUARD--- target=<地址> iface=<网卡> seconds=<N>`。改 IP / 桥接会让
//! 当前 SSH 会话断掉，所以确认不能指望原会话。GUI 看到标记后:
//!   1. 把原作业的收尾挂起（不判成败、不推进队列）
//!   2. 另开一条连接执行 `<脚本> net-confirm`（"按回车确认"的等价物），失败就重试
//!   3. 确认成功 → 原作业按成功回放；到点没确认成 / 脚本明确失败 → 执行 net-rollback
//!      或等宿主机的定时器，原作业按失败回放，机器地址还原成变更前的
//! 本模块只管状态机（不碰 App，可单测）；执行动作的是 app.rs 里的 net_guard_* 一组。

use std::time::{Duration, Instant};

use crate::app::FinishCtx;
use crate::ssh::ExecOutcome;

/// 脚本登记回滚后打的标记
pub const MARK: &str = "---NET-GUARD---";
/// 看到标记后等多久再开始确认: 给变更本体留出落地时间
/// （落地之前宿主机上的 net-confirm 会答 not-ready，早去也是白跑）
const SETTLE: Duration = Duration::from_secs(3);
/// 确认成功后等原作业自己收尾多久——它的等待循环看到确认标记就会退出；
/// 超时说明那条会话已经冻住，取消它
const DRAIN: Duration = Duration::from_secs(5);
/// 一次确认作业超过这个时长还没回来，就当它卡死了，丢下重发
const ATTEMPT_STUCK: Duration = Duration::from_secs(60);
const RETRY_DELAY: Duration = Duration::from_secs(3);
/// 宿主机的定时器到点之后再留的宽限: 过了还没确认上，按已回滚收场
const GRACE: Duration = Duration::from_secs(15);

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum NetAction {
    Confirm,
    Rollback,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum GuardPhase {
    /// 已看到标记，等变更本体落地
    Settle,
    /// 正在用（另一条）连接确认
    Confirming,
    /// 已确认，等原作业收尾
    Draining,
    /// 正在回滚（脚本明确失败，或用户点了回滚）
    RollingBack,
}

/// 状态机要求 App 做的事
#[derive(Debug, PartialEq, Eq)]
pub(crate) enum Action {
    /// 丢掉这台机器的池连接，下一次连接用全新的（地址变了 / 旧连接已死）
    DropPool,
    /// 取消原作业（GUI 自己取消的，收尾时不按"用户取消"处理）
    CancelOriginal,
    /// 原作业取消后迟迟不收尾（会话冻住）: 用登记时记下的元数据代它收尾
    ForceFinish,
    /// 下发一次确认 / 回滚作业（App 记下它的 job_id）
    Spawn(NetAction),
    Log(String),
    Toast(String),
}

/// 原作业的登记信息: 它的收尾迟迟不来时（会话冻住），状态机靠这些代它收尾
#[derive(Clone, Debug)]
pub(crate) struct OrigMeta {
    pub title: String,
    pub started: i64,
    pub batch_id: i64,
}

/// 解析标记行: (变更后用来连这台机器的地址, 回滚窗口秒数)
pub(crate) fn parse_marker(line: &str) -> Option<(String, u64)> {
    if !line.contains(MARK) {
        return None;
    }
    let field = |key: &str| {
        let prefix = format!("{key}=");
        line.split_whitespace()
            .find_map(|t| t.strip_prefix(&prefix))
            .map(str::to_string)
    };
    let target = field("target")?;
    let seconds = field("seconds")
        .and_then(|s| s.parse::<u64>().ok())
        .unwrap_or(180);
    Some((target, seconds))
}

#[derive(Clone, Debug)]
pub(crate) struct NetGuard {
    /// 被守护的原作业
    pub job_id: u64,
    pub step_id: String,
    pub step_title: String,
    /// 变更之后用来连这台机器的地址
    pub target: String,
    /// 变更之前的地址（回滚时还原）
    pub old_host: String,
    pub seconds: u64,
    pub started: Instant,
    pub phase: GuardPhase,
    pub attempts: u32,
    pub next_attempt: Instant,
    attempt_started: Option<Instant>,
    /// 在途的确认 / 回滚作业
    pub confirm_job: Option<u64>,
    /// Some(true) = 确认保留; Some(false) = 已回滚; None = 还没有结论
    pub result: Option<bool>,
    /// 被挂起的原作业收尾，等结论出来后回放
    pub held: Option<FinishCtx>,
    pub last_error: String,
    /// 原作业的登记信息（代它收尾时用）
    pub meta: OrigMeta,
    /// 原作业是 GUI 自己取消的（区别于用户点取消）
    self_canceled: bool,
    /// 新地址一直连不上（回滚后状态点要标红）
    pub conn_failed: bool,
    drain_until: Instant,
    /// 原作业被取消的时刻: 过了 FORCE_AFTER 还不收尾就代它收尾
    canceled_at: Option<Instant>,
}

/// 原作业被取消后多久还不收尾，就认为那条会话冻住了，代它收尾
const FORCE_AFTER: Duration = Duration::from_secs(15);

impl NetGuard {
    pub fn on_marker(
        job_id: u64,
        step_id: &str,
        step_title: &str,
        target: &str,
        seconds: u64,
        old_host: &str,
        meta: OrigMeta,
        now: Instant,
    ) -> Self {
        Self {
            job_id,
            step_id: step_id.to_string(),
            step_title: step_title.to_string(),
            target: target.to_string(),
            old_host: old_host.to_string(),
            seconds,
            started: now,
            phase: GuardPhase::Settle,
            attempts: 0,
            next_attempt: now + SETTLE,
            attempt_started: None,
            confirm_job: None,
            result: None,
            held: None,
            last_error: String::new(),
            meta,
            self_canceled: false,
            conn_failed: false,
            drain_until: now,
            canceled_at: None,
        }
    }

    /// 结论有了、原作业也收尾了: 可以回放了
    pub fn is_resolved(&self) -> bool {
        self.result.is_some() && self.held.is_some()
    }

    /// App 取消了原作业（不是用户取消的）
    pub fn mark_self_canceled(&mut self, now: Instant) {
        self.self_canceled = true;
        self.canceled_at = Some(now);
    }

    fn set_result(&mut self, confirmed: bool, now: Instant) -> Vec<Action> {
        self.result = Some(confirmed);
        self.drain_until = now + DRAIN;
        let acts = if confirmed {
            self.phase = GuardPhase::Draining;
            vec![
                Action::Log(format!("[ok] 网络变更已确认：{target} 可达，自动回滚已取消\n", target = self.target)),
                Action::Toast(format!("网络变更已确认（{}）", self.target)),
            ]
        } else {
            let why = if self.conn_failed {
                format!("新地址 {} 连不上，宿主机会自动回滚到变更前的配置", self.target)
            } else if self.last_error.is_empty() {
                "到点仍未确认".to_string()
            } else {
                self.last_error.clone()
            };
            self.last_error = why.clone();
            vec![
                Action::Log(format!("[ERROR] 网络变更未确认（{why}）：已回滚到变更前的配置\n")),
                Action::Toast("网络变更已回滚".to_string()),
            ]
        };
        acts
    }

    /// 原作业结束了
    pub fn original_finished(&mut self, f: FinishCtx, now: Instant) -> Vec<Action> {
        let mut acts = Vec::new();
        let outcome = f.result.as_ref();
        // 会话断了（改 IP / 桥接的常态）: 执行异常、超时，或以 130 收场
        let lost = outcome
            .map(|o| o.timed_out || o.watchdog_fired || o.exit_code == Some(130))
            .unwrap_or(true);
        let user_cancelled = f.canceled && !self.self_canceled;
        let exit = outcome.and_then(|o| o.exit_code);
        self.held = Some(f);
        if self.result.is_some() {
            return acts; // 结论先到了（另一条连接已经确认 / 回滚），等回放
        }
        if exit == Some(0) && !lost && !user_cancelled {
            // 脚本自己正常结束: 兜底模式下只有确认过了才走得到这（有人在终端按了回车）
            acts.extend(self.set_result(true, now));
        } else if user_cancelled || (!lost && exit != Some(0)) {
            // 用户取消了作业，或者脚本在会话还活着时失败: 变更没成（或不想让它成），立即回滚
            self.last_error = if user_cancelled {
                "作业被取消".into()
            } else {
                format!("脚本退出 {}", exit.map(|c| c.to_string()).unwrap_or_else(|| "?".into()))
            };
            self.phase = GuardPhase::RollingBack;
            self.next_attempt = now;
            acts.push(Action::Log(format!("[warn] 网络变更没有完成（{}）：正在回滚\n", self.last_error)));
            acts.push(Action::DropPool);
        } else {
            self.phase = GuardPhase::Confirming;
            self.next_attempt = self.next_attempt.min(now + Duration::from_secs(1));
            acts.push(Action::DropPool);
        }
        acts
    }

    fn retry_later(&mut self, why: impl Into<String>, now: Instant) {
        self.last_error = why.into();
        self.next_attempt = now + RETRY_DELAY;
    }

    /// 新地址连不上: 旧连接多半已经死了（会话冻住），原作业等不出结果，取消它
    fn note_unreachable(&mut self, now: Instant, acts: &mut Vec<Action>) {
        self.conn_failed = true;
        self.last_error = format!("{} 连不上", self.target);
        self.next_attempt = now + RETRY_DELAY;
        if self.held.is_none() {
            acts.push(Action::CancelOriginal);
        }
        acts.push(Action::DropPool);
    }

    /// 确认 / 回滚作业结束了
    pub fn guard_job_finished(
        &mut self,
        action: NetAction,
        job_id: u64,
        outcome: Option<&ExecOutcome>,
        out: &str,
        now: Instant,
    ) -> Vec<Action> {
        if self.confirm_job != Some(job_id) {
            return Vec::new(); // 迟到的旧作业
        }
        self.confirm_job = None;
        let mut acts = Vec::new();
        let exit = outcome.and_then(|o| o.exit_code);
        // 连接层失败（执行异常或总超时）: 连不上新地址，或者池里那条连接已经死了
        let unreachable = outcome.map(|o| o.timed_out).unwrap_or(true);
        let has = |t: &str| out.contains(t);
        match action {
            NetAction::Rollback => {
                if has("guard=rolled-back") || has("guard=none") {
                    acts.extend(self.set_result(false, now));
                } else if unreachable {
                    self.note_unreachable(now, &mut acts);
                } else {
                    self.retry_later(format!("回滚命令没有成功（exit {exit:?}）"), now);
                }
            }
            NetAction::Confirm => {
                if has("guard=confirmed") {
                    if self.phase == GuardPhase::RollingBack {
                        // 用户点了回滚之后确认才回来: 自动回滚已被这次确认取消，下一轮显式回滚
                        self.last_error = "已取消自动回滚，改为立即回滚".into();
                        self.next_attempt = now;
                    } else {
                        acts.extend(self.set_result(true, now));
                    }
                } else if has("guard=rolled-back") {
                    acts.extend(self.set_result(false, now));
                } else if has("guard=none") {
                    // 宿主机上没有待执行的回滚（已确认过，或重启过）: 没有什么会还原它了
                    acts.push(Action::Log("[warn] 宿主机上没有待执行的回滚，按保留新配置处理\n".into()));
                    acts.extend(self.set_result(true, now));
                } else if has("guard=not-ready") {
                    self.retry_later("变更还在进行", now);
                } else if unreachable {
                    self.note_unreachable(now, &mut acts);
                } else {
                    self.retry_later(format!("确认命令失败（exit {exit:?}）"), now);
                }
            }
        }
        acts
    }

    /// 每帧调用: 该发车就发车，该收场就收场
    pub fn tick(&mut self, now: Instant) -> Vec<Action> {
        let mut acts = Vec::new();
        if self.result.is_some() {
            // 有结论了。原作业还没收尾（那条会话多半已冻住）: 先给它一点时间自己退出，
            // 再取消它；取消了还不收尾，就代它收尾
            if self.held.is_none() {
                match self.canceled_at {
                    None if now >= self.drain_until => {
                        self.drain_until = now + FORCE_AFTER;
                        acts.push(Action::Log(
                            "[warn] 原作业没有自行结束（那条会话可能已冻住）：取消它\n".into(),
                        ));
                        acts.push(Action::CancelOriginal);
                        acts.push(Action::DropPool);
                    }
                    Some(t) if now >= t + FORCE_AFTER => acts.push(Action::ForceFinish),
                    _ => {}
                }
            }
            return acts;
        }
        match self.phase {
            GuardPhase::Settle => {
                if now < self.next_attempt {
                    return acts;
                }
                self.phase = GuardPhase::Confirming;
                self.tick_attempt(now, &mut acts);
            }
            GuardPhase::Confirming | GuardPhase::RollingBack => self.tick_attempt(now, &mut acts),
            GuardPhase::Draining => {}
        }
        acts
    }

    fn tick_attempt(&mut self, now: Instant, acts: &mut Vec<Action>) {
        if self.confirm_job.is_some() {
            let started = self.attempt_started.unwrap_or(now);
            if now < started + ATTEMPT_STUCK {
                return; // 在途，等它
            }
            self.confirm_job = None; // 卡住了: 丢下它重发
        }
        let deadline = self.started + Duration::from_secs(self.seconds) + GRACE;
        if now >= deadline {
            // 宿主机的定时器早已到点；这里只是收场
            acts.extend(self.set_result(false, now));
            return;
        }
        if now < self.next_attempt {
            return;
        }
        self.attempts += 1;
        self.attempt_started = Some(now);
        // 原作业已结束: 每次尝试都用全新连接，不再信池里那条
        if self.held.is_some() {
            acts.push(Action::DropPool);
        }
        let action = if self.phase == GuardPhase::RollingBack {
            NetAction::Rollback
        } else {
            NetAction::Confirm
        };
        acts.push(Action::Spawn(action));
    }

    /// 用户点了「立即回滚」
    pub fn request_rollback(&mut self, now: Instant) {
        if self.result.is_some() {
            return;
        }
        self.phase = GuardPhase::RollingBack;
        self.next_attempt = now;
    }

    /// 用户点了「重试」
    pub fn retry_now(&mut self, now: Instant) {
        self.next_attempt = now;
    }

    /// 距宿主机上的自动回滚还有几秒
    pub fn left(&self, now: Instant) -> u64 {
        self.seconds
            .saturating_sub(now.duration_since(self.started).as_secs())
    }

    /// 对话框上的状态说明
    pub fn status(&self, now: Instant) -> String {
        let left = self.left(now);
        match self.phase {
            GuardPhase::Settle => {
                format!("变更已下发，等宿主机完成（{left} 秒内未确认自动回滚）")
            }
            GuardPhase::Confirming => format!(
                "正在用新连接确认 {}（第 {} 次；{left} 秒内未确认自动回滚）",
                self.target, self.attempts
            ),
            GuardPhase::Draining => "已确认保留新配置，等原作业结束…".to_string(),
            GuardPhase::RollingBack => format!(
                "正在回滚到变更前的配置（第 {} 次）",
                self.attempts
            ),
        }
    }

    /// 回放给原作业的收尾说明（进日志与任务历史）
    pub fn resolution_note(&self) -> String {
        match self.result {
            Some(true) => format!(
                "[ok] 网络变更已确认（{target} 可达，自动回滚已取消）\n[STATUS] ok\n",
                target = self.target
            ),
            Some(false) => format!(
                "[ERROR] 网络变更未确认（{}）：已回滚到变更前的配置（{}）\n[STATUS] failed\n",
                self.last_error, self.old_host
            ),
            None => String::new(),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn outcome(exit: i32) -> Option<ExecOutcome> {
        Some(ExecOutcome { exit_code: Some(exit), timed_out: false, watchdog_fired: false })
    }

    fn finish(job_id: u64, result: Option<ExecOutcome>, canceled: bool) -> FinishCtx {
        FinishCtx {
            machine_id: "m1".into(),
            job_id,
            title: "静态 IP".into(),
            result,
            out_text: String::new(),
            clean_out: String::new(),
            results: Default::default(),
            tail: String::new(),
            canceled,
            started: 0,
            step_tag: Some("static-ip".into()),
            batch_id: 0,
        }
    }

    fn guard(now: Instant) -> NetGuard {
        NetGuard::on_marker(
            7,
            "static-ip",
            "静态 IP",
            "192.168.1.100",
            180,
            "192.168.1.50",
            OrigMeta { title: "静态 IP".into(), started: 0, batch_id: 0 },
            now,
        )
    }

    #[test]
    fn marker_carries_target_and_window() {
        let (target, secs) =
            parse_marker("---NET-GUARD--- target=192.168.1.100 iface=ens18 seconds=180").unwrap();
        assert_eq!(target, "192.168.1.100");
        assert_eq!(secs, 180);
        // 标记可能和别的输出挤在同一块里
        assert!(parse_marker("[info] rollback armed\n---NET-GUARD--- target=10.0.0.9 iface=br0 seconds=300").is_some());
        assert!(parse_marker("---RESULT-BEGIN--- vm_pass=x").is_none(), "other markers are not it");
        assert!(parse_marker("---NET-GUARD--- iface=ens18").is_none(), "no target: not usable");
    }

    // 会话断了（改 IP 的常态）: 不判失败，转入"另开连接确认"
    #[test]
    fn lost_session_goes_confirming() {
        let now = Instant::now();
        let mut g = guard(now);
        let acts = g.original_finished(finish(7, None, false), now + Duration::from_secs(2));
        assert_eq!(g.phase, GuardPhase::Confirming);
        assert!(g.result.is_none(), "a lost session is neither success nor failure yet");
        assert!(g.held.is_some(), "the original finish is held for replay");
        assert_eq!(acts, vec![Action::DropPool]);
        assert!(!g.is_resolved());

        // 以 130 收场：兜底自己取消的（先 mark_self_canceled）不算用户取消，转入确认；
        // 用户在 UI 上取消的（self_canceled=false）才是"不要这次变更"
        let mut g = guard(now);
        g.mark_self_canceled(now);
        g.original_finished(finish(7, outcome(130), true), now);
        assert_eq!(g.phase, GuardPhase::Confirming);
    }

    // 脚本在会话还活着的时候失败: 不能当成成功，立即回滚
    #[test]
    fn script_failure_while_connected_rolls_back() {
        let now = Instant::now();
        let mut g = guard(now);
        let acts = g.original_finished(finish(7, outcome(1), false), now + Duration::from_secs(1));
        assert_eq!(g.phase, GuardPhase::RollingBack);
        assert_eq!(acts.first(), Some(&Action::Log("[warn] 网络变更没有完成（脚本退出 1）：正在回滚\n".into())));
        let acts = g.tick(now + Duration::from_secs(2));
        // 原作业已收尾（held 已存）: 每次尝试前先丢掉旧连接
        assert_eq!(acts, vec![Action::DropPool, Action::Spawn(NetAction::Rollback)]);
        assert_eq!(g.attempts, 1);
    }

    // 用户主动取消作业: 视为"不要这次变更"，回滚
    #[test]
    fn user_cancel_rolls_back() {
        let now = Instant::now();
        let mut g = guard(now);
        g.original_finished(finish(7, outcome(130), true), now);
        assert_eq!(g.phase, GuardPhase::RollingBack);
        assert!(g.last_error.contains("取消"));
    }

    // 脚本自己正常结束（有人在终端按了回车确认）: 直接算确认
    #[test]
    fn clean_exit_is_a_confirmation() {
        let now = Instant::now();
        let mut g = guard(now);
        let acts = g.original_finished(finish(7, outcome(0), false), now);
        assert_eq!(g.result, Some(true));
        assert!(g.is_resolved());
        assert!(acts.iter().any(|a| matches!(a, Action::Toast(_))));
    }

    // 确认作业的各种回答
    #[test]
    fn confirm_job_answers() {
        let now = Instant::now();
        // 变更还没落地: 过一会儿再来
        let mut g = guard(now);
        g.confirm_job = Some(99);
        let acts = g.guard_job_finished(
            NetAction::Confirm,
            99,
            outcome(3).as_ref(),
            "guard=not-ready\n[info] the change is still being applied",
            now,
        );
        assert!(acts.is_empty());
        assert_eq!(g.result, None);
        assert_eq!(g.last_error, "变更还在进行");
        assert!(g.next_attempt > now, "retries later, not immediately");
        assert_eq!(g.confirm_job, None, "the attempt is no longer in flight");

        // 落地了: 确认
        g.confirm_job = Some(100);
        let acts = g.guard_job_finished(
            NetAction::Confirm,
            100,
            outcome(0).as_ref(),
            "guard=confirmed\n[ok] network change confirmed",
            now,
        );
        assert_eq!(g.result, Some(true));
        assert_eq!(g.phase, GuardPhase::Draining);
        assert!(acts.iter().any(|a| matches!(a, Action::Log(t) if t.contains("自动回滚已取消"))));

        // 迟到的旧作业（被丢下的那次）不许改写结论
        let mut g = guard(now);
        g.confirm_job = Some(100);
        let acts = g.guard_job_finished(NetAction::Confirm, 99, outcome(0).as_ref(), "guard=confirmed", now);
        assert!(acts.is_empty());
        assert_eq!(g.result, None);

        // 已经回滚了: 明确失败
        let mut g = guard(now);
        g.confirm_job = Some(101);
        g.guard_job_finished(NetAction::Confirm, 101, outcome(1).as_ref(), "guard=rolled-back", now);
        assert_eq!(g.result, Some(false));

        // 宿主机上没有待执行的回滚（重启过等）: 没有什么会还原它，按保留处理
        let mut g = guard(now);
        g.confirm_job = Some(102);
        g.guard_job_finished(NetAction::Confirm, 102, outcome(0).as_ref(), "guard=none", now);
        assert_eq!(g.result, Some(true));

        // 连接层失败、原作业还在跑: 旧连接已死，取消它，下次用新连接
        let mut g = guard(now);
        g.phase = GuardPhase::Confirming;
        g.confirm_job = Some(103);
        let acts = g.guard_job_finished(NetAction::Confirm, 103, None, "", now);
        assert_eq!(acts, vec![Action::CancelOriginal, Action::DropPool]);
        assert!(g.conn_failed);
        assert_eq!(g.result, None);
    }

    // 节奏: 先等变更落地，再开始确认；在途的不重发；到点收场
    #[test]
    fn tick_paces_the_attempts() {
        let now = Instant::now();
        let mut g = guard(now);
        assert_eq!(g.tick(now + Duration::from_secs(1)), vec![], "settle first: nothing is sent");
        let acts = g.tick(now + Duration::from_secs(4));
        assert_eq!(acts, vec![Action::Spawn(NetAction::Confirm)], "after the settle time");
        assert_eq!(g.attempts, 1);

        // 在途（还没记 job_id 之前也算，attempts 已计）
        g.confirm_job = Some(50);
        assert_eq!(g.tick(now + Duration::from_secs(10)), vec![], "an attempt is in flight: wait");

        // 卡了太久: 丢下它重发
        let acts = g.tick(now + Duration::from_secs(70));
        assert_eq!(acts, vec![Action::Spawn(NetAction::Confirm)]);
        assert_eq!(g.confirm_job, None);

        // 到点: 按已回滚收场，不再发车
        let acts = g.tick(now + Duration::from_secs(200));
        assert_eq!(g.result, Some(false));
        assert!(acts.iter().any(|a| matches!(a, Action::Log(t) if t.contains("未确认"))));
    }

    // 原作业已结束后的每次尝试都先丢掉池连接: 地址变了，池里那条要么连的旧地址要么已死
    #[test]
    fn attempts_after_the_original_finished_use_a_fresh_connection() {
        let now = Instant::now();
        let mut g = guard(now);
        g.original_finished(finish(7, None, false), now);
        let acts = g.tick(now + Duration::from_secs(4));
        assert_eq!(acts, vec![Action::DropPool, Action::Spawn(NetAction::Confirm)]);
    }

    // 确认成功后原作业不自己结束（会话冻住）: 先给时间，再取消，再不收尾就代它收尾
    #[test]
    fn draining_cancels_a_frozen_original_then_forces_the_finish() {
        let now = Instant::now();
        let mut g = guard(now);
        g.phase = GuardPhase::Confirming;
        g.confirm_job = Some(60);
        g.guard_job_finished(NetAction::Confirm, 60, outcome(0).as_ref(), "guard=confirmed", now);
        assert_eq!(g.phase, GuardPhase::Draining);
        assert!(g.held.is_none(), "the original job is still running");
        assert_eq!(g.tick(now + Duration::from_secs(2)), vec![], "give it time to exit on its own");

        let acts = g.tick(now + Duration::from_secs(6));
        assert_eq!(acts.len(), 3, "log, cancel, drop: {acts:?}");
        assert_eq!(acts[1], Action::CancelOriginal);
        assert_eq!(acts[2], Action::DropPool);
        g.mark_self_canceled(now + Duration::from_secs(6));

        assert_eq!(g.tick(now + Duration::from_secs(12)), vec![], "cancelled: give it time to wrap up");
        assert_eq!(g.tick(now + Duration::from_secs(22)), vec![Action::ForceFinish], "still no finish: do it for it");
        // 原作业的收尾自己来了: 不再需要代收尾
        g.original_finished(finish(7, outcome(130), true), now + Duration::from_secs(23));
        assert!(g.held.is_some());
        assert!(g.is_resolved());
        assert_eq!(g.tick(now + Duration::from_secs(30)), vec![]);
    }

    // 用户先点了回滚、确认才回来: 不能算确认成功，接着显式回滚
    #[test]
    fn late_confirmation_does_not_override_a_rollback_request() {
        let now = Instant::now();
        let mut g = guard(now);
        g.confirm_job = Some(70);
        g.request_rollback(now);
        assert_eq!(g.phase, GuardPhase::RollingBack);
        g.guard_job_finished(NetAction::Confirm, 70, outcome(0).as_ref(), "guard=confirmed", now);
        assert_eq!(g.result, None, "the user asked for a rollback: keep going");
        let acts = g.tick(now + Duration::from_millis(1));
        assert_eq!(acts, vec![Action::Spawn(NetAction::Rollback)]);
    }

    #[test]
    fn resolution_notes_carry_a_status_line() {
        let now = Instant::now();
        let mut g = guard(now);
        assert_eq!(g.resolution_note(), "");
        g.set_result(true, now);
        assert!(g.resolution_note().contains("[STATUS] ok"));
        let mut g = guard(now);
        g.set_result(false, now);
        let note = g.resolution_note();
        assert!(note.contains("[STATUS] failed"));
        assert!(note.contains("192.168.1.50"), "names the address to fall back to");
    }
}
