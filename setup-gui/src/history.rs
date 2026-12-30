//! 任务历史：SQLite 索引 + 日志归档（Proxmox task log 模式的桌面版）。
//!
//! 每个作业一行索引（何时/对哪台机器/哪个步骤/结果/耗时），日志全文落盘为
//! 独立文件，数据库只存路径。关掉 GUI 后仍可回放与按机器/步骤/状态检索。
//!
//! 状态契约（②）：脚本可在输出里打 `[STATUS] ok|changed|skipped|failed` 行，
//! GUI 解析后覆盖退出码推导的结果；未打标时按退出码兜底（0=ok，其余=failed）。
//! 打标让"重跑"变得安全：skipped/changed 都是成功语义，队列继续推进。

use crate::ssh::ExecOutcome;
use anyhow::Result;
use rusqlite::Connection;
use std::path::{Path, PathBuf};
use std::sync::Mutex;

// ---------- 状态常量（数据库与 UI 共用） ----------

pub const S_OK: &str = "ok";
pub const S_CHANGED: &str = "changed";
pub const S_SKIPPED: &str = "skipped";
pub const S_FAILED: &str = "failed";
pub const S_CANCELED: &str = "canceled";
pub const S_ERROR: &str = "error";

/// 退出码不可靠 + 自报状态的最终判定。
/// 规则：
/// * 取消优先（Ctrl+]、断开控制台）→ canceled
/// * 连接异常 → error；总超时/无输出看门狗 → failed
/// * 退出码非 0 → failed（脚本自报 skipped 的失败仍算失败，不打标不越权）
/// * 退出码 0：按 [STATUS] 标记 skipped/changed/failed；无标记 → ok
pub fn classify_outcome(outcome: Option<&ExecOutcome>, canceled: bool, out_text: &str) -> &'static str {
    if canceled {
        return S_CANCELED;
    }
    let Some(o) = outcome else { return S_ERROR };
    if o.timed_out || o.watchdog_fired {
        return S_FAILED;
    }
    if !o.ok() {
        return S_FAILED;
    }
    match parse_status_marker(out_text).as_deref() {
        Some("skipped") => S_SKIPPED,
        Some("changed") => S_CHANGED,
        Some("failed") => S_FAILED, // 退出码 0 但脚本自报失败
        _ => S_OK,
    }
}

/// 解析输出中的 `[STATUS] ok|changed|skipped|failed`（以最后一次出现为准）。
/// 允许行尾注释，如 `[STATUS] changed  已存在配置被覆盖`。
pub fn parse_status_marker(text: &str) -> Option<String> {
    let mut found: Option<String> = None;
    for line in text.lines() {
        let t = line.trim();
        let Some(rest) = t.strip_prefix("[STATUS]") else { continue };
        let v = rest.trim().to_ascii_lowercase();
        let v = v.split_whitespace().next().unwrap_or("");
        match v {
            "ok" | "changed" | "skipped" | "failed" => found = Some(v.to_string()),
            _ => {}
        }
    }
    found
}

// ---------- 存储 ----------

pub struct HistoryStore {
    /// 打开失败时为 None（历史功能静默降级，不影响主流程）
    conn: Mutex<Option<Connection>>,
    log_dir: PathBuf,
}

#[derive(Clone, Debug, Default)]
pub struct JobRow {
    pub id: i64,
    #[allow(dead_code)] // 查询列保留：未来按批次过滤/聚合用
    pub batch_id: i64,
    pub machine_id: String,
    pub machine_name: String,
    pub step_id: String,
    pub title: String,
    pub status: String,
    pub summary: String,
    pub started: i64, // unix secs
    pub duration_ms: i64,
    pub log_path: String,
}

#[derive(Clone, Debug, Default)]
pub struct HistoryFilter {
    /// None = 全部状态
    pub status: Option<&'static str>,
    /// 机器名/机器 id 子串
    pub machine_sub: String,
    /// 步骤 id/标题子串
    pub step_sub: String,
}

/// 入库行（不含 id）
#[derive(Clone, Debug, Default)]
pub struct NewJob {
    pub batch_id: i64,
    pub machine_id: String,
    pub machine_name: String,
    pub step_id: String,
    pub title: String,
    pub status: &'static str,
    pub summary: String,
    pub started: i64,
    pub duration_ms: i64,
    pub log_path: String,
}

const HEARTBEAT_PREFIX: &str = "[info] still running: ";
const HEARTBEAT_SUFFIX: &str = "s without output)";

/// 识别脚本侧心跳行（tools/script-src/log.sh 的 _log_hb_start 产物）：
/// `[info] still running: <标签> (<N>s without output)` → (标签, N)。非心跳行返回 None。
fn heartbeat_of(line: &str) -> Option<(String, u64)> {
    let rest = line.strip_prefix(HEARTBEAT_PREFIX)?;
    let close = rest.strip_suffix(HEARTBEAT_SUFFIX)?;
    let open = close.rfind('(')?;
    let num: u64 = close[open + 1..].parse().ok()?;
    Some((close[..open].trim_end().to_string(), num))
}

/// 归档折叠：连续同标签的心跳行折成一行摘要
/// `[info] still running: <标签> ×<条数>（累计静默 <总秒数>s）`——
/// 总秒数取最后一行心跳的累计值（心跳行内的秒数本身就是"距上次输出的累计静默"）。
/// 单条心跳保留原样（谈不上重复）；中间隔了其他输出则各自成组；实时面板不受影响
/// （那是喂看门狗的保命信号，必须逐条）。
pub fn collapse_heartbeats(text: &str) -> String {
    fn flush(out: &mut Vec<String>, label: &str, count: u64, last: u64, original: &str) {
        if count >= 2 {
            out.push(format!(
                "{HEARTBEAT_PREFIX}{label} ×{count}（累计静默 {last}s）"
            ));
        } else if count == 1 {
            out.push(original.to_string());
        }
    }
    let mut out: Vec<String> = Vec::new();
    let mut run_label = String::new();
    let mut run_count = 0u64;
    let mut run_last = 0u64;
    let mut run_line = String::new();
    for line in text.lines() {
        match heartbeat_of(line) {
            // 同标签连续心跳 → 并入当前组
            Some((label, n)) if run_count > 0 && label == run_label => {
                run_count += 1;
                run_last = n;
            }
            // 换标签的心跳 → 结束上一组，开新组
            Some((label, n)) => {
                flush(&mut out, &run_label, run_count, run_last, &run_line);
                run_label = label;
                run_count = 1;
                run_last = n;
                run_line = line.to_string();
            }
            // 普通输出行 → 结束上一组，原样保留
            None => {
                flush(&mut out, &run_label, run_count, run_last, &run_line);
                run_label.clear();
                run_count = 0;
                out.push(line.to_string());
            }
        }
    }
    flush(&mut out, &run_label, run_count, run_last, &run_line);
    let mut joined = out.join("\n");
    if text.ends_with('\n') && !joined.is_empty() {
        joined.push('\n');
    }
    joined
}

impl HistoryStore {
    /// 降级构造：打不开数据库时使用，全部操作静默为空（不影响主流程）
    pub fn degraded() -> Self {
        Self { conn: Mutex::new(None), log_dir: std::env::temp_dir().join("linux-setup-gui-joblogs") }
    }

    /// base_dir: %APPDATA%/linux-setup-gui/history（数据库与 joblogs/ 都在这下面）
    pub fn open(base_dir: &Path) -> Result<Self> {
        std::fs::create_dir_all(base_dir)?;
        let log_dir = base_dir.join("joblogs");
        std::fs::create_dir_all(&log_dir)?;
        let conn = Connection::open(base_dir.join("history.db"))?;
        conn.execute_batch(
            "CREATE TABLE IF NOT EXISTS jobs (
                id           INTEGER PRIMARY KEY AUTOINCREMENT,
                batch_id     INTEGER NOT NULL DEFAULT 0,
                machine_id   TEXT NOT NULL,
                machine_name TEXT NOT NULL DEFAULT '',
                step_id      TEXT NOT NULL DEFAULT '',
                title        TEXT NOT NULL DEFAULT '',
                status       TEXT NOT NULL,
                summary      TEXT NOT NULL DEFAULT '',
                started      INTEGER NOT NULL DEFAULT 0,
                duration_ms  INTEGER NOT NULL DEFAULT 0,
                log_path     TEXT NOT NULL DEFAULT ''
            );
            CREATE INDEX IF NOT EXISTS idx_jobs_started ON jobs(started DESC);
            CREATE INDEX IF NOT EXISTS idx_jobs_batch ON jobs(batch_id);
            CREATE TABLE IF NOT EXISTS adhoc_cmds (
                id      INTEGER PRIMARY KEY AUTOINCREMENT,
                cmd     TEXT NOT NULL,
                used_at INTEGER NOT NULL DEFAULT 0
            );
            CREATE INDEX IF NOT EXISTS idx_adhoc_used ON adhoc_cmds(used_at DESC);
            PRAGMA journal_mode=WAL;",
        )?;
        Ok(Self { conn: Mutex::new(Some(conn)), log_dir })
    }

    /// 日志全文归档为独立文件，返回相对文件名（空文本返回空串不落盘）。
    /// 文件名里的步骤 tag 可能含 `:`/`/`（preflight-lock:xxx 等），统一替换成 `_`。
    /// 归档前折叠连续心跳行（collapse_heartbeats）：实时面板逐条保留（保命信号），
    /// 历史里只留一行摘要，避免 664MB 下载类任务几十行重复心跳刷屏。
    pub fn archive_log(&self, batch_id: i64, job_id: u64, step_tag: &str, text: &str) -> Result<String> {
        if text.trim().is_empty() {
            return Ok(String::new());
        }
        let text = collapse_heartbeats(text);
        let safe: String = step_tag
            .chars()
            .map(|c| if c.is_ascii_alphanumeric() || c == '-' || c == '.' || c == '_' { c } else { '_' })
            .take(64)
            .collect();
        let name = format!("{batch_id}_{job_id}_{safe}.log");
        let path = self.log_dir.join(&name);
        std::fs::write(&path, text)?;
        Ok(name)
    }

    pub fn read_log(&self, file_name: &str) -> String {
        if file_name.is_empty() {
            return String::new();
        }
        // 只取文件名部分，防路径穿越
        let safe = Path::new(file_name).file_name().and_then(|s| s.to_str()).unwrap_or("");
        std::fs::read_to_string(self.log_dir.join(safe)).unwrap_or_else(|_| String::new())
    }

    pub fn insert(&self, row: &NewJob) -> Result<()> {
        let guard = self.conn.lock();
        let Some(conn) = guard.as_ref().map(|c| c.as_ref()).unwrap_or(None) else {
            return Ok(()); // 降级：无库可写
        };        conn.execute(
            "INSERT INTO jobs (batch_id, machine_id, machine_name, step_id, title, status, summary, started, duration_ms, log_path)
             VALUES (?1,?2,?3,?4,?5,?6,?7,?8,?9,?10)",
            rusqlite::params![
                row.batch_id,
                row.machine_id,
                row.machine_name,
                row.step_id,
                row.title,
                row.status,
                row.summary,
                row.started,
                row.duration_ms,
                row.log_path
            ],
        )?;
        Ok(())
    }

    // ---------- 命令台常用命令历史（adhoc_cmds 表；跨重启保留） ----------
    // 简单操作静默降级（与全店风格一致）：无库可写时不报错，历史丢了不影响主流程

    fn now_secs() -> i64 {
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map(|d| d.as_secs() as i64)
            .unwrap_or(0)
    }

    /// 记录一条命令：去重（同命令删旧记录）、置顶，保留最近 20 条
    pub fn adhoc_push(&self, cmd: &str) {
        let cmd = cmd.trim();
        if cmd.is_empty() {
            return;
        }
        let guard = self.conn.lock();
        let Some(conn) = guard.as_ref().map(|c| c.as_ref()).unwrap_or(None) else {
            return;
        };
        let now = Self::now_secs();
        let _ = conn.execute("DELETE FROM adhoc_cmds WHERE cmd = ?1", [cmd]);
        let _ = conn.execute(
            "INSERT INTO adhoc_cmds (cmd, used_at) VALUES (?1, ?2)",
            [cmd, &now.to_string()],
        );
        let _ = conn.execute(
            "DELETE FROM adhoc_cmds WHERE id NOT IN (
                SELECT id FROM adhoc_cmds ORDER BY used_at DESC, id DESC LIMIT 20
            )",
            [],
        );
    }

    /// 最近使用的命令（新→旧），limit 条
    pub fn adhoc_list(&self, limit: usize) -> Vec<String> {
        let guard = self.conn.lock();
        let Some(conn) = guard.as_ref().map(|c| c.as_ref()).unwrap_or(None) else {
            return Vec::new();
        };
        let mut stmt = match conn.prepare(
            "SELECT cmd FROM adhoc_cmds ORDER BY used_at DESC, id DESC LIMIT ?1",
        ) {
            Ok(s) => s,
            Err(_) => return Vec::new(),
        };
        let mut out = Vec::new();
        let rows = stmt.query([limit as i64]);
        if let Ok(mut rows) = rows {
            while let Ok(Some(row)) = rows.next() {
                if let Ok(cmd) = row.get::<_, String>(0) {
                    out.push(cmd);
                }
            }
        }
        out
    }

    pub fn adhoc_remove(&self, cmd: &str) {
        let guard = self.conn.lock();
        let Some(conn) = guard.as_ref().map(|c| c.as_ref()).unwrap_or(None) else {
            return;
        };
        let _ = conn.execute("DELETE FROM adhoc_cmds WHERE cmd = ?1", [cmd]);
    }

    pub fn adhoc_clear(&self) {
        let guard = self.conn.lock();
        let Some(conn) = guard.as_ref().map(|c| c.as_ref()).unwrap_or(None) else {
            return;
        };
        let _ = conn.execute("DELETE FROM adhoc_cmds", []);
    }

    pub fn query(&self, filter: &HistoryFilter, limit: i64) -> Result<Vec<JobRow>> {
        let guard = self.conn.lock();
        let Some(conn) = guard.as_ref().map(|c| c.as_ref()).unwrap_or(None) else {
            return Ok(Vec::new());
        };
        let mut sql = String::from(
            "SELECT id, batch_id, machine_id, machine_name, step_id, title, status, summary, started, duration_ms, log_path FROM jobs WHERE 1=1",
        );
        let mut params: Vec<Box<dyn rusqlite::ToSql>> = Vec::new();
        if let Some(st) = filter.status {
            sql.push_str(&format!(" AND status = ?{}", params.len() + 1));
            params.push(Box::new(st.to_string()));
        }
        if !filter.machine_sub.is_empty() {
            sql.push_str(&format!(
                " AND (machine_name LIKE ?{n} OR machine_id LIKE ?{n})",
                n = params.len() + 1
            ));
            params.push(Box::new(format!("%{}%", filter.machine_sub)));
        }
        if !filter.step_sub.is_empty() {
            sql.push_str(&format!(
                " AND (step_id LIKE ?{n} OR title LIKE ?{n})",
                n = params.len() + 1
            ));
            params.push(Box::new(format!("%{}%", filter.step_sub)));
        }
        sql.push_str(" ORDER BY id DESC LIMIT ");
        sql.push_str(&limit.clamp(1, 5000).to_string());

        let stmt_sql = sql.as_str();
        let mut stmt = conn.prepare(stmt_sql)?;
        let refs: Vec<&dyn rusqlite::ToSql> = params.iter().map(|p| p.as_ref()).collect();
        let mut rows = Vec::new();
        let mut q = stmt.query(refs.as_slice())?;
        while let Some(r) = q.next()? {
            rows.push(JobRow {
                id: r.get(0)?,
                batch_id: r.get(1)?,
                machine_id: r.get(2)?,
                machine_name: r.get(3)?,
                step_id: r.get(4)?,
                title: r.get(5)?,
                status: r.get(6)?,
                summary: r.get(7)?,
                started: r.get(8)?,
                duration_ms: r.get(9)?,
                log_path: r.get(10)?,
            });
        }
        Ok(rows)
    }

    /// 某批次里失败机器的"第一个失败步骤"（重跑从该步骤起）
    pub fn first_failed_of_batch(&self, batch_id: i64) -> Result<Vec<(String, String)>> {
        let guard = self.conn.lock();
        let Some(conn) = guard.as_ref().map(|c| c.as_ref()).unwrap_or(None) else {
            return Ok(Vec::new());
        };
        let mut stmt = conn.prepare(
            "SELECT machine_id, step_id FROM jobs
             WHERE batch_id = ?1 AND status = 'failed' ORDER BY id ASC",
        )?;
        let mut q = stmt.query(rusqlite::params![batch_id])?;
        let mut seen = std::collections::BTreeMap::new();
        while let Some(r) = q.next()? {
            let mid: String = r.get(0)?;
            let step: String = r.get(1)?;
            seen.entry(mid).or_insert(step); // ASC：第一处失败
        }
        Ok(seen.into_iter().collect())
    }

    /// 只保留最近 keep 行（启动时调用；日志文件不删，量小无害）
    pub fn prune(&self, keep: i64) {
        let guard = self.conn.lock();
        if let Some(conn) = guard.as_ref().map(|c| c.as_ref()).unwrap_or(None) {
            let _ = conn.execute(
                "DELETE FROM jobs WHERE id NOT IN (SELECT id FROM jobs ORDER BY id DESC LIMIT ?1)",
                rusqlite::params![keep.clamp(100, 100_000)],
            );
        }
    }

    /// 清空全部历史并删除日志归档目录内容
    pub fn clear(&self) -> Result<()> {
        let guard = self.conn.lock();
        if let Some(conn) = guard.as_ref().map(|c| c.as_ref()).unwrap_or(None) {
            conn.execute("DELETE FROM jobs", [])?;
        }
        for entry in std::fs::read_dir(&self.log_dir)?.flatten() {
            let _ = std::fs::remove_file(entry.path());
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::Duration;

    fn outcome(code: i32) -> ExecOutcome {
        ExecOutcome { exit_code: Some(code), timed_out: false, watchdog_fired: false }
    }

    #[test]
    fn marker_parsing() {
        assert_eq!(parse_status_marker("a\n[STATUS] changed\nb").as_deref(), Some("changed"));
        assert_eq!(parse_status_marker("[STATUS] skipped").as_deref(), Some("skipped"));
        assert_eq!(parse_status_marker("[STATUS] failed   because x").as_deref(), Some("failed"));
        // 最后一次出现为准
        assert_eq!(parse_status_marker("[STATUS] ok\n[STATUS] changed").as_deref(), Some("changed"));
        // 非法值忽略
        assert_eq!(parse_status_marker("[STATUS] whatever").is_none(), true);
        // 前缀匹配但不完整
        assert_eq!(parse_status_marker("xx [STATUS] ok").is_none(), true);
    }

    #[test]
    fn classification() {
        // 取消优先
        assert_eq!(classify_outcome(Some(&outcome(130)), true, ""), S_CANCELED);
        // 连接异常
        assert_eq!(classify_outcome(None, false, ""), S_ERROR);
        // 超时
        let mut t = outcome(0);
        t.timed_out = true;
        assert_eq!(classify_outcome(Some(&t), false, "[STATUS] ok"), S_FAILED);
        // 退出码非 0
        assert_eq!(classify_outcome(Some(&outcome(1)), false, "[STATUS] skipped"), S_FAILED);
        // 标记覆盖
        assert_eq!(classify_outcome(Some(&outcome(0)), false, "[STATUS] changed"), S_CHANGED);
        assert_eq!(classify_outcome(Some(&outcome(0)), false, "[STATUS] skipped"), S_SKIPPED);
        assert_eq!(classify_outcome(Some(&outcome(0)), false, "[STATUS] failed"), S_FAILED);
        // 无标记兜底
        assert_eq!(classify_outcome(Some(&outcome(0)), false, "plain output"), S_OK);
    }

    #[test]
    fn adhoc_history_roundtrip() {
        let base = std::env::temp_dir().join(format!("lsg-hist-adhoc-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&base);
        let store = HistoryStore::open(&base).unwrap();

        store.adhoc_push("df -h; uptime");
        store.adhoc_push("free -h");
        store.adhoc_push("df -h; uptime"); // 重复：去重置顶
        assert_eq!(
            store.adhoc_list(20),
            vec!["df -h; uptime", "free -h"],
            "去重 + 新的在前"
        );

        // 上限 20：推 25 条后只剩 20 条且最新在前
        for i in 0..25 {
            store.adhoc_push(&format!("cmd-{i}"));
        }
        let list = store.adhoc_list(20);
        assert_eq!(list.len(), 20);
        assert_eq!(list[0], "cmd-24");
        assert!(!list.contains(&"cmd-0".to_string()), "最旧的被滚动清理");

        // 单条删除 / 清空
        store.adhoc_remove("cmd-24");
        assert!(!store.adhoc_list(20).contains(&"cmd-24".to_string()));
        store.adhoc_clear();
        assert!(store.adhoc_list(20).is_empty());

        // 空白命令不入库
        store.adhoc_push("   ");
        assert!(store.adhoc_list(20).is_empty());
        let _ = std::fs::remove_dir_all(&base);
    }

    // 历史归档折叠连续心跳：同标签 N 行 → 一行摘要（条数 × 最后一条的累计秒数）；
    // 单条心跳与普通输出原样保留；无心跳文本不动；末尾换行保留
    #[test]
    fn collapse_heartbeats_groups_runs_by_label() {
        let text = "Get:1 foo\n\
            [info] still running: apt-get update (10s without output)\n\
            [info] still running: apt-get update (20s without output)\n\
            [info] still running: apt-get update (90s without output)\n\
            Get:2 bar\n\
            [info] still running: apt-get update (10s without output)\n\
            [info] still running: dnf upgrade kernel (30s without output)\n";
        let out = collapse_heartbeats(text);
        assert!(
            out.contains("still running: apt-get update ×3（累计静默 90s）"),
            "3-line run collapses to one summary: {out}"
        );
        assert!(!out.contains("(20s without output)"), "intermediate heartbeats folded away: {out}");
        assert!(out.contains("Get:1 foo") && out.contains("Get:2 bar"), "plain output untouched");
        let tail: Vec<&str> = out.lines().skip(2).collect();
        assert_eq!(
            tail,
            vec![
                "Get:2 bar",
                "[info] still running: apt-get update (10s without output)",
                "[info] still running: dnf upgrade kernel (30s without output)",
            ],
            "singleton heartbeats keep their original lines"
        );
        assert_eq!(collapse_heartbeats("a\nb\n"), "a\nb\n", "no heartbeats: unchanged");
        assert!(out.ends_with('\n'), "trailing newline preserved");
    }

    #[test]
    fn store_roundtrip() {
        let base = std::env::temp_dir().join(format!("lsg-hist-test-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&base);
        let store = HistoryStore::open(&base).unwrap();
        let archived = store
            .archive_log(1, 7, "preflight-lock:static-ip", "hello log\n")
            .unwrap();
        assert!(archived.contains("1_7_"));
        assert_eq!(store.read_log(&archived), "hello log\n");
        store
            .insert(&NewJob {
                batch_id: 1,
                machine_id: "m1".into(),
                machine_name: "node-a".into(),
                step_id: "mirror".into(),
                title: "换源".into(),
                status: S_FAILED,
                summary: "exit=2".into(),
                started: 1000,
                duration_ms: 5000,
                log_path: archived,
            })
            .unwrap();
        let rows = store.query(&HistoryFilter::default(), 100).unwrap();
        assert_eq!(rows.len(), 1);
        assert_eq!(rows[0].machine_name, "node-a");
        let f = HistoryFilter { status: Some(S_FAILED), ..Default::default() };
        assert_eq!(store.query(&f, 100).unwrap().len(), 1);
        let f2 = HistoryFilter { status: Some(S_OK), ..Default::default() };
        assert!(store.query(&f2, 100).unwrap().is_empty());
        let f3 = HistoryFilter { machine_sub: "node".into(), ..Default::default() };
        assert_eq!(store.query(&f3, 100).unwrap().len(), 1);
        let f4 = HistoryFilter { step_sub: "换源".into(), ..Default::default() };
        assert_eq!(store.query(&f4, 100).unwrap().len(), 1);

        let failed = store.first_failed_of_batch(1).unwrap();
        assert_eq!(failed, vec![("m1".into(), "mirror".into())]);
        assert!(store.first_failed_of_batch(2).unwrap().is_empty());

        store.clear().unwrap();
        assert!(store.query(&HistoryFilter::default(), 100).unwrap().is_empty());
        let _ = std::fs::remove_dir_all(&base);
    }

    #[test]
    fn duration_format_smoke() {
        // 确保与 util 的格式化在历史页使用口径一致（毫秒上限不会溢出展示）
        let _ = crate::util::fmt_duration_ms(890);
        let _ = crate::util::fmt_duration_ms(Duration::from_secs(125).as_millis() as i64);
    }
}
