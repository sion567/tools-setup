//! 通用小工具：shell 引用、ANSI 清洗、时间戳。

/// POSIX 单引号转义：`'` → `'\''`
pub fn shell_quote(s: &str) -> String {
    if s.is_empty() {
        return "''".to_string();
    }
    // 安全字符集（不含 shell 特殊字符）直接透传
    let safe = s
        .chars()
        .all(|c| c.is_ascii_alphanumeric() || "-_./:=@%+,".contains(c));
    if safe {
        return s.to_string();
    }
    format!("'{}'", s.replace('\'', "'\\''"))
}

/// 清洗 ANSI 转义序列（备份类脚本无条件带色，日志面板不渲染转义码）
pub fn strip_ansi(s: &str) -> String {
    let mut out = String::with_capacity(s.len());
    let mut chars = s.chars().peekable();
    while let Some(c) = chars.next() {
        if c == '\x1b' {
            // ESC [ ... 终止于 0x40-0x7E；也吞掉 OSC (ESC ]) 序列到 BEL/ST
            if let Some(&n) = chars.peek() {
                if n == '[' {
                    chars.next();
                    for c2 in chars.by_ref() {
                        if ('\x40'..='\x7e').contains(&c2) {
                            break;
                        }
                    }
                    continue;
                } else if n == ']' {
                    chars.next();
                    let mut prev = '\0';
                    for c2 in chars.by_ref() {
                        if c2 == '\x07' {
                            break;
                        }
                        if prev == '\x1b' && c2 == '\\' {
                            break;
                        }
                        prev = c2;
                    }
                    continue;
                }
            }
            // 其他 ESC 序列：吞掉下一个字符
            chars.next();
            continue;
        }
        out.push(c);
    }
    // 去掉残余控制符（保留换行/Tab）
    out.chars()
        .filter(|c| *c == '\n' || *c == '\t' || !c.is_control())
        .collect()
}

pub fn now_string() -> String {
    // 本地时间展示串（state.json 里的 finished_at / checked_at / 备注时间戳）
    chrono::Local::now().format("%m-%d %H:%M:%S").to_string()
}

/// Unix 秒（任务历史的 started_at 排序/展示用）
pub fn now_unix_secs() -> i64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_secs() as i64)
        .unwrap_or(0)
}

/// Unix 毫秒（批次 id 生成用，保证递增且不与作业 id 混淆）
pub fn now_unix_msecs() -> i64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_millis() as i64)
        .unwrap_or(0)
}

/// Unix 秒 -> 本地时间展示串
pub fn fmt_epoch(secs: i64) -> String {
    use chrono::TimeZone;
    if secs <= 0 {
        return "—".into();
    }
    chrono::Local
        .timestamp_opt(secs, 0)
        .single()
        .map(|t| t.format("%m-%d %H:%M:%S").to_string())
        .unwrap_or_else(|| "—".into())
}

/// 毫秒耗时 -> 紧凑展示（890ms / 12.3s / 5m04s / 1h02m）
pub fn fmt_duration_ms(ms: i64) -> String {
    if ms < 0 {
        return "—".into();
    }
    if ms < 1000 {
        return format!("{ms}ms");
    }
    let s = ms / 1000;
    if s < 60 {
        return format!("{s}s");
    }
    let m = s / 60;
    if m < 60 {
        return format!("{m}m{:02}s", s % 60);
    }
    format!("{}h{:02}m", m / 60, m % 60)
}

/// 行日志级别（按前缀着色）
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum LogLevel {
    Info,
    Ok,
    Warn,
    Error,
    Dim,
}

pub fn classify_line(line: &str) -> LogLevel {
    let t = line.trim_start();
    if t.contains("[ERROR]") || t.starts_with("[FAIL") || t.contains("aborted") {
        LogLevel::Error
    } else if t.contains("[ok]") || t.starts_with("[OK") || t.contains("成功") {
        LogLevel::Ok
    } else if t.contains("[warn]") || t.starts_with("WARNING:") || t.contains("[ERR]") {
        LogLevel::Warn
    } else if t.starts_with("[dry-run]") || t.starts_with("==") {
        LogLevel::Dim
    } else {
        LogLevel::Info
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn shell_quote_basic() {
        assert_eq!(shell_quote("abc-1.2/3"), "abc-1.2/3");
        assert_eq!(shell_quote(""), "''");
        assert_eq!(shell_quote("a b"), "'a b'");
        assert_eq!(shell_quote("it's"), "'it'\\''s'");
    }

    #[test]
    fn strip_ansi_colors() {
        assert_eq!(strip_ansi("\x1b[32mOK\x1b[0m"), "OK");
        assert_eq!(strip_ansi("\x1b[1;31m[ERR]\x1b[m x"), "[ERR] x");
        assert_eq!(strip_ansi("plain\nline\t2"), "plain\nline\t2");
    }

    #[test]
    fn classify() {
        assert_eq!(classify_line("[ok] done"), LogLevel::Ok);
        assert_eq!(classify_line("[ERROR] bad"), LogLevel::Error);
        assert_eq!(classify_line("[warn] careful"), LogLevel::Warn);
    }
}
