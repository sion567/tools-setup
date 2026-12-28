//! 通用只读代码高亮显示（等宽 + 深底 + 按 token 上色）。
//!
//! 背景：egui 的 `TextEdit::code_editor()` 只有等宽字体 + 可编辑，没有任何语法高亮。
//! 首配命令、步骤命令预览、脚本中心的代码查看器这类地方本来就不接收输入
//! （改了也丢弃），换成按 token 上色的 `Label` 渲染，选中/复制能力保留。
//!
//! `code_view` 是通用入口：调用方传 `Syntax` 决定高亮规则，目前支持
//! Bash / TOML / 纯文本。刻意不引入 syntect 这类完整语法库：目标只是"看得舒服"，
//! 零依赖、编译快，配色固定深底（借用 VS Code Dark+）保证明暗主题下都可读。

use egui::{Color32, CornerRadius, FontId, Frame, Label, Margin, TextFormat, TextStyle};
use egui::text::{LayoutJob, TextWrapping};

const BG: Color32 = Color32::from_rgb(0x1E, 0x1E, 0x1E);
const FG_DEFAULT: Color32 = Color32::from_rgb(0xD4, 0xD4, 0xD4);
const FG_COMMENT: Color32 = Color32::from_rgb(0x6A, 0x99, 0x55);
const FG_STRING: Color32 = Color32::from_rgb(0xCE, 0x91, 0x78);
const FG_VARIABLE: Color32 = Color32::from_rgb(0x9C, 0xDC, 0xFE);
const FG_KEYWORD: Color32 = Color32::from_rgb(0xC5, 0x86, 0xC0);
const FG_COMMAND: Color32 = Color32::from_rgb(0xDC, 0xDC, 0xAA);
const FG_NUMBER: Color32 = Color32::from_rgb(0xB5, 0xCE, 0xA8);
const FG_TABLE: Color32 = Color32::from_rgb(0x4E, 0xC9, 0xB0);
const FG_GUTTER: Color32 = Color32::from_rgb(0x6E, 0x6E, 0x6E);

/// 支持的高亮语法；新增语言只需加一个分支和对应扫描函数。
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Syntax {
    Bash,
    Toml,
    Plain,
}

/// 按目标宽度渲染一段 bash 代码预览（兼容旧调用）。
pub fn code_preview(ui: &mut egui::Ui, text: &str, width: f32) {
    code_view(ui, text, Syntax::Bash, width);
}

/// 通用代码显示：`syntax` 决定高亮规则，`width` 传 `ui.available_width()` 或固定值。
pub fn code_view(ui: &mut egui::Ui, text: &str, syntax: Syntax, width: f32) {
    code_view_inner(ui, text, syntax, width, false);
}

/// 与 `code_view` 相同，但每行前显示灰色行号（脚本中心用，便于对照日志行号）。
pub fn code_view_numbered(ui: &mut egui::Ui, text: &str, syntax: Syntax, width: f32) {
    code_view_inner(ui, text, syntax, width, true);
}

fn code_view_inner(
    ui: &mut egui::Ui,
    text: &str,
    syntax: Syntax,
    width: f32,
    numbered: bool,
) {
    let font = ui
        .style()
        .text_styles
        .get(&TextStyle::Monospace)
        .cloned()
        .unwrap_or_else(|| FontId::monospace(13.0));
    let job = layout_job_inner(text, syntax, font, width, numbered);
    Frame::new()
        .fill(BG)
        .inner_margin(Margin::symmetric(6, 4))
        .corner_radius(CornerRadius::same(3))
        .show(ui, |ui| {
            // 深底框占满目标宽度，观感对齐原来的 code_editor 文本框。
            // 必须扣除 Frame 自身左右内边距（6+6）：Frame 的边距加在内容 min width
            // 之外，直接 set_min_width(可用宽度) 会让内容比容器宽 12px，
            // 自适应窗口（首配生成器）下一帧随之变宽——逐帧膨胀直到撑满屏幕
            ui.set_min_width((width - 12.0).max(0.0));
            ui.add(Label::new(job));
        });
}

fn layout_job_inner(
    text: &str,
    syntax: Syntax,
    font: FontId,
    width: f32,
    numbered: bool,
) -> LayoutJob {
    match syntax {
        Syntax::Bash => highlight_bash(text, font, width, numbered),
        Syntax::Toml => highlight_toml(text, font, width, numbered),
        Syntax::Plain => {
            let mut job = LayoutJob::default();
            job.wrap = TextWrapping::wrap_at_width(width);
            let gutter = TextFormat::simple(font.clone(), FG_GUTTER);
            let fmt = TextFormat::simple(font, FG_DEFAULT);
            for (i, line) in text.split_inclusive('\n').enumerate() {
                if numbered {
                    append_gutter(&mut job, i + 1, &gutter);
                }
                job.append(line, 0.0, fmt.clone());
            }
            job
        }
    }
}

fn append_gutter(job: &mut LayoutJob, n: usize, f_gutter: &TextFormat) {
    job.append(&format!("{:>4} │ ", n), 0.0, f_gutter.clone());
}

fn highlight_bash(text: &str, font: FontId, wrap_width: f32, numbered: bool) -> LayoutJob {
    let mut job = LayoutJob::default();
    job.wrap = TextWrapping::wrap_at_width(wrap_width);
    let fmt = |c: Color32| TextFormat::simple(font.clone(), c);
    let f_def = fmt(FG_DEFAULT);
    let f_com = fmt(FG_COMMENT);
    let f_str = fmt(FG_STRING);
    let f_var = fmt(FG_VARIABLE);
    let f_kw = fmt(FG_KEYWORD);
    let f_cmd = fmt(FG_COMMAND);
    let f_gutter = fmt(FG_GUTTER);

    // heredoc：<<WORD 记下终止词，正文按行交给 scan_vars_only，终止行按关键字色
    let mut heredoc_end: Option<String> = None;
    // split_inclusive 保留行尾 \n：换行符随分段进 job，靠 break_on_newline 断行
    for (i, line) in text.split_inclusive('\n').enumerate() {
        if numbered {
            append_gutter(&mut job, i + 1, &f_gutter);
        }
        if let Some(end) = &heredoc_end {
            if line.trim() == end.as_str() {
                heredoc_end = None;
                job.append(line, 0.0, f_kw.clone());
            } else {
                scan_vars_only(line, &mut job, &f_def, &f_var);
            }
            continue;
        }
        heredoc_end = scan_line(line, &mut job, &f_def, &f_com, &f_str, &f_var, &f_kw, &f_cmd);
    }
    job
}

/// TOML：注释 / 表头 / 键 / 字符串 / 布尔 / 数字分段上色。
fn highlight_toml(text: &str, font: FontId, wrap_width: f32, numbered: bool) -> LayoutJob {
    let mut job = LayoutJob::default();
    job.wrap = TextWrapping::wrap_at_width(wrap_width);
    let fmt = |c: Color32| TextFormat::simple(font.clone(), c);
    let f_def = fmt(FG_DEFAULT);
    let f_com = fmt(FG_COMMENT);
    let f_key = fmt(FG_VARIABLE);
    let f_str = fmt(FG_STRING);
    let f_kw = fmt(FG_KEYWORD);
    let f_num = fmt(FG_NUMBER);
    let f_tbl = fmt(FG_TABLE);
    let f_gutter = fmt(FG_GUTTER);

    for (i, line) in text.split_inclusive('\n').enumerate() {
        if numbered {
            append_gutter(&mut job, i + 1, &f_gutter);
        }
        let trimmed = line.trim_start();
        if trimmed.starts_with('#') {
            job.append(line, 0.0, f_com.clone());
        } else if trimmed.starts_with('[') {
            job.append(line, 0.0, f_tbl.clone());
        } else {
            scan_toml_line(line, &mut job, &f_def, &f_com, &f_key, &f_str, &f_kw, &f_num);
        }
    }
    job
}

#[allow(clippy::too_many_arguments)]
fn scan_toml_line(
    line: &str,
    job: &mut LayoutJob,
    f_def: &TextFormat,
    f_com: &TextFormat,
    f_key: &TextFormat,
    f_str: &TextFormat,
    f_kw: &TextFormat,
    f_num: &TextFormat,
) {
    let chars: Vec<char> = line.chars().collect();
    let n = chars.len();
    let mut i = 0usize;
    // `=` 之前是键；之后是值（数组里的字符串也会正确按字符串色）
    let mut before_eq = true;

    while i < n {
        let c = chars[i];
        if c == '#' {
            let rest: String = chars[i..].iter().collect();
            job.append(&rest, 0.0, f_com.clone());
            break;
        }
        if c == '"' || c == '\'' {
            let q = c;
            let mut j = i + 1;
            while j < n {
                if q == '"' && chars[j] == '\\' && j + 1 < n {
                    j += 2;
                    continue;
                }
                if chars[j] == q {
                    break;
                }
                j += 1;
            }
            let stop = (j + 1).min(n);
            job.append(&chars[i..stop].iter().collect::<String>(), 0.0, f_str.clone());
            i = stop;
            continue;
        }
        if c == '=' {
            job.append("=", 0.0, f_def.clone());
            before_eq = false;
            i += 1;
            continue;
        }
        if is_word_char(c) {
            let start = i;
            while i < n && is_word_char(chars[i]) {
                i += 1;
            }
            let word: String = chars[start..i].iter().collect();
            let format = if before_eq {
                f_key.clone()
            } else if word == "true" || word == "false" {
                f_kw.clone()
            } else if word.replace('_', "").parse::<f64>().is_ok() {
                f_num.clone()
            } else {
                f_def.clone()
            };
            job.append(&word, 0.0, format);
            continue;
        }
        job.append(&c.to_string(), 0.0, f_def.clone());
        i += 1;
    }
}

fn is_word_char(c: char) -> bool {
    c.is_ascii_alphanumeric() || c == '_' || c == '-' || c == '.' || c == '/'
}

/// 普通行扫描：按 token 分段上色。返回该行末尾声明的 heredoc 终止词（若有）。
#[allow(clippy::too_many_arguments)]
fn scan_line(
    line: &str,
    job: &mut LayoutJob,
    f_def: &TextFormat,
    f_com: &TextFormat,
    f_str: &TextFormat,
    f_var: &TextFormat,
    f_kw: &TextFormat,
    f_cmd: &TextFormat,
) -> Option<String> {
    let chars: Vec<char> = line.chars().collect();
    let n = chars.len();
    let mut i = 0usize;
    // 命令位置：行首、`;`/`|`/`&&`/`(`/then/do 后的第一个词大概率是命令
    let mut cp = true;
    let mut for_var = false; // 紧随 for 的循环变量按变量色
    let mut heredoc: Option<String> = None;

    while i < n {
        let c = chars[i];
        if c == '#' {
            // 引号外的 #：注释到行尾（${var#...} 已在变量扫描里消化，不会走到这）
            let rest: String = chars[i..].iter().collect();
            job.append(&rest, 0.0, f_com.clone());
            break;
        }
        if c == '\\' && i + 1 < n {
            job.append(&chars[i..i + 2].iter().collect::<String>(), 0.0, f_def.clone());
            i += 2;
            continue;
        }
        if c == '\'' || c == '"' {
            let mut j = i + 1;
            while j < n {
                if c == '"' && chars[j] == '\\' && j + 1 < n {
                    j += 2; // 双引号内的 \" 转义
                    continue;
                }
                if chars[j] == c {
                    break;
                }
                j += 1;
            }
            let stop = (j + 1).min(n);
            job.append(&chars[i..stop].iter().collect::<String>(), 0.0, f_str.clone());
            i = stop;
            continue;
        }
        if c == '$' || c == '`' {
            i = scan_var(&chars, i, job, f_var);
            continue;
        }
        if c == '<' && i + 1 < n && chars[i + 1] == '<' {
            // heredoc 开始：<<[-]['"]WORD['"]，整段按关键字色，终止词记下来
            let mut j = i + 2;
            if j < n && chars[j] == '-' {
                j += 1;
            }
            let (word, stop) = if j < n && (chars[j] == '\'' || chars[j] == '"') {
                let q = chars[j];
                j += 1;
                let start = j;
                while j < n && chars[j] != q {
                    j += 1;
                }
                (chars[start..j.min(n)].iter().collect::<String>(), (j + 1).min(n))
            } else {
                let start = j;
                while j < n && (chars[j].is_ascii_alphanumeric() || chars[j] == '_') {
                    j += 1;
                }
                (chars[start..j].iter().collect::<String>(), j)
            };
            job.append(&chars[i..stop].iter().collect::<String>(), 0.0, f_kw.clone());
            if !word.is_empty() {
                heredoc = Some(word);
            }
            i = stop;
            continue;
        }
        if c == ';' || c == '|' || c == '&' || c == '(' {
            if (c == '&' || c == '|') && i + 1 < n && chars[i + 1] == c {
                job.append(&chars[i..i + 2].iter().collect::<String>(), 0.0, f_def.clone());
                i += 2;
            } else {
                job.append(&c.to_string(), 0.0, f_def.clone());
                i += 1;
            }
            cp = true; // 操作符后回到命令位置
            continue;
        }
        if c == ')' || c == '>' {
            job.append(&c.to_string(), 0.0, f_def.clone());
            i += 1;
            continue;
        }
        if is_word_char(c) {
            let start = i;
            while i < n && is_word_char(chars[i]) {
                i += 1;
            }
            let word: String = chars[start..i].iter().collect();
            // 命令位置的 VAR=xxx 赋值：词按变量色，后面仍是命令位置
            if cp && i < n && chars[i] == '=' && !matches!(chars.get(i + 1), Some('=')) {
                job.append(&word, 0.0, f_var.clone());
                continue;
            }
            if for_var {
                job.append(&word, 0.0, f_var.clone());
                for_var = false;
                cp = false;
                continue;
            }
            match word.as_str() {
                "if" | "then" | "elif" | "else" | "fi" | "for" | "while" | "until" | "in"
                | "do" | "done" | "case" | "esac" | "select" | "function" | "return" | "local" => {
                    job.append(&word, 0.0, f_kw.clone());
                    match word.as_str() {
                        "for" => {
                            for_var = true;
                            cp = false;
                        }
                        // then/do/else/fi/done/esac 之后通常是新命令
                        "then" | "do" | "else" | "fi" | "done" | "esac" => cp = true,
                        _ => cp = false, // if/while/until/in/case 后面是条件或列表
                    }
                }
                // 前缀词：本体按命令色，后面还是命令位置
                "sudo" | "exec" | "command" | "builtin" | "nohup" | "time" | "source" | "." => {
                    job.append(&word, 0.0, f_cmd.clone());
                }
                _ if cp => {
                    job.append(&word, 0.0, f_cmd.clone());
                    cp = false;
                }
                _ => {
                    job.append(&word, 0.0, f_def.clone());
                    cp = false;
                }
            }
            continue;
        }
        // 其余（空白、重定向、数字符号混合等）：默认色
        job.append(&c.to_string(), 0.0, f_def.clone());
        i += 1;
    }
    heredoc
}

/// heredoc 正文：整体默认色，只把 `$变量` 抠出来上色（无引号 heredoc 里变量会展开）。
fn scan_vars_only(line: &str, job: &mut LayoutJob, f_def: &TextFormat, f_var: &TextFormat) {
    let chars: Vec<char> = line.chars().collect();
    let n = chars.len();
    let mut i = 0usize;
    while i < n {
        if chars[i] == '$' {
            i = scan_var(&chars, i, job, f_var);
        } else {
            let start = i;
            while i < n && chars[i] != '$' {
                i += 1;
            }
            job.append(&chars[start..i].iter().collect::<String>(), 0.0, f_def.clone());
        }
    }
}

/// `$变量` / `${...}` / `$(...)` / 反引号：整体按变量色，返回新的扫描位置。
fn scan_var(chars: &[char], mut i: usize, job: &mut LayoutJob, f_var: &TextFormat) -> usize {
    let n = chars.len();
    let start = i;
    if chars[i] == '`' {
        i += 1;
        while i < n && chars[i] != '`' {
            i += 1;
        }
        i = (i + 1).min(n);
        job.append(&chars[start..i].iter().collect::<String>(), 0.0, f_var.clone());
        return i;
    }
    i += 1;
    if i < n && chars[i] == '{' {
        // ${...}：到配对 }（不处理嵌套，够用）
        i += 1;
        while i < n && chars[i] != '}' {
            i += 1;
        }
        i = (i + 1).min(n);
    } else if i < n && chars[i] == '(' {
        // $(...)：括号配对计数（里面可能有嵌套 $()）
        let mut depth = 0usize;
        while i < n {
            match chars[i] {
                '(' => depth += 1,
                ')' => {
                    depth -= 1;
                    if depth == 0 {
                        i += 1;
                        break;
                    }
                }
                _ => {}
            }
            i += 1;
        }
    } else {
        while i < n && (chars[i].is_ascii_alphanumeric() || chars[i] == '_') {
            i += 1;
        }
        // $? $! $@ $# $* $$ 等特殊参数
        if i < n && "?!@#*$".contains(chars[i]) {
            i += 1;
        }
    }
    job.append(&chars[start..i.min(n)].iter().collect::<String>(), 0.0, f_var.clone());
    i
}

#[cfg(test)]
mod tests {
    use super::*;

    /// 分段必须无损拼回原文：差一个字符都是扫描器漏推/重推了 token
    #[test]
    fn spans_round_trip() {
        let script = "# ---- U盘段 ----\nIFACE=\"enp2s0\"\nsudo tee /etc/netplan/x.yaml >/dev/null <<EOF\nnetwork:\n  addresses: [$IPADDR]\nEOF\nif command -v netplan >/dev/null 2>&1; then\n    for d in $(echo \"$DNS\" | tr ',' ' '); do\n        echo \"nameserver $d\" | sudo tee -a /etc/resolv.conf >/dev/null\n    done\nfi\nip -4 addr show \"$IFACE\" 2>/dev/null || ip -4 addr show\n";
        let font = FontId::monospace(13.0);
        let job = highlight_bash(script, font, 720.0, false);
        assert_eq!(job.text, script);
    }

    /// heredoc 终止词要能被终止行关掉：EOF 之后的行回到普通扫描（不再走正文模式）
    #[test]
    fn heredoc_terminates() {
        let script = "cat >/dev/null <<EOF\n$INSIDE\nEOF\necho done\n";
        let font = FontId::monospace(13.0);
        let job = highlight_bash(script, font, 720.0, false);
        assert_eq!(job.text, script);
        // "echo done" 行里 echo 应按命令色分段（正文模式只有 $变量 分段）：
        // 找到该行所在 section，验证其颜色是命令色
        let off = script.find("echo done").unwrap();
        let sec = job
            .sections
            .iter()
            .find(|s| s.byte_range.start.0 <= off && off < s.byte_range.end.0)
            .unwrap();
        assert_eq!(sec.format.color, FG_COMMAND);
    }

    /// TOML 分段同样必须无损拼回原文，且表头/键/值能被识别。
    #[test]
    fn toml_spans_round_trip() {
        let text = "# 说明\nid = \"my-step\"\norder = 35\nneeds_root = true\n[[params]]\nkey = \"verbose\"\n";
        let job = layout_job_inner(text, Syntax::Toml, FontId::monospace(13.0), 720.0, false);
        assert_eq!(job.text, text);
        let color_at = |needle: &str| {
            let off = text.find(needle).unwrap();
            job.sections
                .iter()
                .find(|s| s.byte_range.start.0 <= off && off < s.byte_range.end.0)
                .unwrap()
                .format
                .color
        };
        assert_eq!(color_at("[[params]]"), FG_TABLE);
        assert_eq!(color_at("id"), FG_VARIABLE);
        assert_eq!(color_at("\"my-step\""), FG_STRING);
        assert_eq!(color_at("true"), FG_KEYWORD);
        assert_eq!(color_at("35"), FG_NUMBER);
    }

    #[test]
    fn numbered_layout_job_adds_gutter_and_keeps_highlight() {
        let script = "cat >/dev/null <<EOF\n$INSIDE\nEOF\necho done\n";
        let job = layout_job_inner(script, Syntax::Bash, FontId::monospace(13.0), 720.0, true);
        assert!(job.text.starts_with("   1 │ cat >/dev/null <<EOF\n"));
        assert!(job.text.contains("   4 │ echo done\n"));
        let off = job.text.find("echo done").unwrap();
        let sec = job
            .sections
            .iter()
            .find(|s| s.byte_range.start.0 <= off && off < s.byte_range.end.0)
            .unwrap();
        assert_eq!(sec.format.color, FG_COMMAND);
    }
}
