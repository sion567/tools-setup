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

// ---------- ANSI 富文本（透传脚本自带颜色）----------

/// 终端"无色文本"的默认前景色（One Dark 观感的亮灰白）。
/// 串行控制台与日志面板共用：未带 ANSI 色的输出统一用这个基色，
/// 保证两处观感一致（深色背景上对比充足）。
pub const TERM_FG: egui::Color32 = egui::Color32::from_rgb(220, 223, 228);

/// ANSI 前景色。Default 表示未指定，渲染时回退到调用方的语义色。
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum AnsiFg {
    Default,
    Index(u8),       // 256 色索引（0..=255；8..=15 为亮色，16+ 为立方/灰阶）
    Rgb(u8, u8, u8), // 38;2;r;g;b
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct AnsiSpan {
    pub text: String,
    pub fg: AnsiFg,
    pub bold: bool,
}

/// 把含 ANSI 转义的文本切成带前景色的片段。
/// 只解释 CSI 的 SGR（ESC [ ... m），其他 CSI/OSC 序列丢弃，控制符（\n \t 除外）过滤。
/// 支持 0 复位、1 粗体、21/22 取消粗体、30-37/90-97 前景、39 默认前景、
/// 38;5;n（256 色）、38;2;r;g;b（真彩）；背景色/光标类参数忽略。
pub fn ansi_spans(text: &str) -> Vec<AnsiSpan> {
    let mut out = Vec::new();
    let mut run = String::new();
    let mut fg = AnsiFg::Default;
    let mut bold = false;
    let push_run = |out: &mut Vec<AnsiSpan>, run: &mut String, fg: AnsiFg, bold: bool| {
        if !run.is_empty() {
            out.push(AnsiSpan { text: std::mem::take(run), fg, bold });
        }
    };

    let mut chars = text.chars().peekable();
    while let Some(ch) = chars.next() {
        if ch == '\x1b' {
            match chars.peek().copied() {
                Some('[') => {
                    chars.next();
                    let mut params = String::new();
                    let mut final_byte = 'm';
                    while let Some(c) = chars.next() {
                        if ('@'..='~').contains(&c) {
                            final_byte = c;
                            break;
                        }
                        params.push(c);
                    }
                    if final_byte == 'm' {
                        push_run(&mut out, &mut run, fg, bold);
                        apply_sgr(&params, &mut fg, &mut bold);
                    }
                    continue;
                }
                Some(']') => {
                    chars.next();
                    let mut prev = '\0';
                    for c in chars.by_ref() {
                        if c == '\x07' || (prev == '\x1b' && c == '\\') {
                            break;
                        }
                        prev = c;
                    }
                    continue;
                }
                _ => {
                    chars.next();
                    continue;
                }
            }
        }
        if ch == '\n' || ch == '\t' || !ch.is_control() {
            run.push(ch);
        }
    }
    push_run(&mut out, &mut run, fg, bold);
    out
}

fn apply_sgr(params: &str, fg: &mut AnsiFg, bold: &mut bool) {
    if params.trim().is_empty() {
        *fg = AnsiFg::Default; // ESC[m 等价于 ESC[0m
        *bold = false;
        return;
    }
    let nums: Vec<u16> = params
        .split([';', ':'])
        .filter(|s| !s.is_empty())
        .filter_map(|s| s.trim().parse().ok())
        .collect();
    let mut i = 0;
    while i < nums.len() {
        match nums[i] {
            0 => {
                *fg = AnsiFg::Default;
                *bold = false;
            }
            1 => *bold = true,
            21 | 22 => *bold = false,
            n @ 30..=37 => *fg = AnsiFg::Index((n - 30) as u8),
            n @ 90..=97 => *fg = AnsiFg::Index((n - 90 + 8) as u8),
            39 => *fg = AnsiFg::Default,
            38 => {
                if i + 2 < nums.len() && nums[i + 1] == 5 {
                    if nums[i + 2] <= 255 {
                        *fg = AnsiFg::Index(nums[i + 2] as u8);
                    }
                    i += 2;
                } else if i + 4 < nums.len() && nums[i + 1] == 2 {
                    *fg = AnsiFg::Rgb(
                        nums[i + 2] as u8,
                        nums[i + 3] as u8,
                        nums[i + 4] as u8,
                    );
                    i += 4;
                }
            }
            _ => {}
        }
        i += 1;
    }
}

fn ansi_index_color(idx: u8, bold: bool) -> egui::Color32 {
    const BASE: [(u8, u8, u8); 8] = [
        (110, 118, 130),
        (224, 108, 117),
        (152, 195, 121),
        (229, 192, 123),
        (97, 175, 239),
        (198, 120, 221),
        (86, 182, 194),
        (171, 178, 191),
    ];
    const BRIGHT: [(u8, u8, u8); 8] = [
        (154, 163, 174),
        (240, 113, 120),
        (174, 214, 166),
        (240, 205, 150),
        (130, 190, 250),
        (214, 148, 236),
        (120, 200, 210),
        (220, 223, 228),
    ];
    let (r, g, b) = match idx {
        0..=7 => {
            if bold {
                BRIGHT[idx as usize]
            } else {
                BASE[idx as usize]
            }
        }
        8..=15 => BRIGHT[(idx - 8) as usize],
        16..=231 => {
            let n = idx - 16;
            let level = |v: u8| -> u8 { if v == 0 { 0 } else { 55 + v * 40 } };
            (level(n / 36), level((n % 36) / 6), level(n % 6))
        }
        232..=255 => {
            let v = 8 + (idx - 232) * 10;
            (v, v, v)
        }
    };
    egui::Color32::from_rgb(r, g, b)
}

/// ANSI 富文本的统一渲染入口：把含 ANSI 的文本渲染成 LayoutJob。
/// 日志面板（逐行）与串行控制台（整段缓冲）共用这一个实现，
/// Default 前景片段使用 `default_color`（控制台/日志传 util::TERM_FG）。
/// 支持多行（\n 保留为换行）。注意 egui 0.38 的 LayoutJob::append 会把
/// 无间隔、同样式的相邻段自动合并，所以无须也无法自行按长度分段控制粒度。
pub fn ansi_layout_job(
    text: &str,
    wrap_width: f32,
    default_color: egui::Color32,
    font_size: f32,
) -> egui::text::LayoutJob {
    let mut job = egui::text::LayoutJob {
        wrap: egui::text::TextWrapping {
            max_width: wrap_width.max(200.0),
            ..Default::default()
        },
        ..Default::default()
    };
    for span in ansi_spans(text) {
        let color = match span.fg {
            AnsiFg::Default => default_color,
            AnsiFg::Index(i) => ansi_index_color(i, span.bold),
            AnsiFg::Rgb(r, g, b) => egui::Color32::from_rgb(r, g, b),
        };
        job.append(
            &span.text,
            0.0,
            egui::TextFormat {
                font_id: egui::FontId::monospace(font_size),
                color,
                ..Default::default()
            },
        );
    }
    job
}

pub fn now_string() -> String {
    // 本地时间展示串（state.json 里的 finished_at / checked_at / 备注时间戳）
    chrono::Local::now().format("%m-%d %H:%M:%S").to_string()
}

/// 本地时间展示串（HH:MM:SS，运维台动作角标/最近动作条用）
pub fn now_string_hms() -> String {
    chrono::Local::now().format("%H:%M:%S").to_string()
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

    #[test]
    fn ansi_spans_basic() {
        let spans = ansi_spans("\x1b[32mOK\x1b[0m plain");
        assert_eq!(spans.len(), 2);
        assert_eq!(spans[0].text, "OK");
        assert_eq!(spans[0].fg, AnsiFg::Index(2)); // 32 -> green -> index 2
        assert_eq!(spans[1].text, " plain");
        assert_eq!(spans[1].fg, AnsiFg::Default);
    }

    #[test]
    fn ansi_spans_bright_bold_reset() {
        let spans = ansi_spans("\x1b[1;31mBAD\x1b[0m\x1b[m!");
        assert_eq!(spans.len(), 2);
        assert_eq!(spans[0].fg, AnsiFg::Index(1));
        assert!(spans[0].bold);
        assert_eq!(spans[1].text, "!");
        assert_eq!(spans[1].fg, AnsiFg::Default);
        assert!(!spans[1].bold);
    }

    #[test]
    fn ansi_spans_256_and_true_color() {
        let spans = ansi_spans("\x1b[38;5;208ma\x1b[38;2;1;2;3mb");
        assert_eq!(spans[0].fg, AnsiFg::Index(208));
        assert_eq!(spans[1].fg, AnsiFg::Rgb(1, 2, 3));
    }

    #[test]
    fn ansi_spans_ignores_non_sgr_and_controls() {
        // CSI 非 m（光标移动）与 OSC 标题序列丢弃；控制符过滤、\t 保留
        let spans = ansi_spans("a\x1b[2Jb\x1b]0;title\x07c\td");
        assert_eq!(spans.len(), 1);
        assert_eq!(spans[0].text, "abc\td");
        assert_eq!(spans[0].fg, AnsiFg::Default);
    }

    #[test]
    fn ansi_index_color_range() {
        // 索引覆盖 16 色、6x6x6 立方、灰阶三段，均不越界
        for i in [0u8, 7, 8, 15, 16, 231, 232, 255] {
            let _ = ansi_index_color(i, false);
        }
    }

    #[test]
    fn ansi_layout_job_long_text() {
        // 控制台 64K 尾部缓冲场景：超长文本完整进入 job（egui 会把同样式段合并，
        // 所以这里只关心内容不丢、入口不 panic）
        let job = ansi_layout_job(&"x".repeat(9000), 400.0, TERM_FG, 14.0);
        assert_eq!(job.text.len(), 9000);
        assert!(job.wrap.max_width >= 400.0);
        // 短文本单段
        let job = ansi_layout_job("ok", 400.0, TERM_FG, 14.0);
        assert_eq!(job.sections.len(), 1);
    }

    #[test]
    fn ansi_layout_job_multiline_and_colors() {
        // 串行控制台整段缓冲场景：多行 + 带色行 + 末尾无换行
        let text = "plain\n\x1b[36mechoed\x1b[0m\nprompt> ";
        let job = ansi_layout_job(text, 400.0, TERM_FG, 14.0);
        assert_eq!(job.text, "plain\nechoed\nprompt> ");
        let colored = job
            .sections
            .iter()
            .find(|s| {
                let r = usize::from(s.byte_range.start)..usize::from(s.byte_range.end);
                &job.text[r] == "echoed"
            })
            .expect("echoed 段落缺失");
        assert_eq!(colored.format.color, ansi_index_color(6, false)); // 36 -> cyan
    }
}
