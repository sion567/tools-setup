//! S3（2027-01-01 台账）：命令台默认只读白名单 + 高危命令强制串行。
//!
//! 背景：命令台是对纳管机器的 root SSH 可信通道，任何粘贴进来的命令都会以
//! root 跑。分级规则：
//! * [`classify`] 把命令分成 只读（白名单）/ 写 / 高危 三档；
//! * 白名单内（纯只读）→ 直接跑；
//! * 白名单外（写）→ 默认拦下，用户勾选「允许写命令」后放行；
//! * 高危（重启、清盘、kubeadm reset、批量删资源……）→ 单机执行前弹确认框，
//!   **批量（并行多台）一律拒绝**——高危动作强制串行，不允许一键同时下发。
//!
//! 白名单按「段首命令」判断：命令先按 `;` `&&` `||` `|` `&` 换行切段，每段剥掉
//! `sudo` / `env VAR=...` 前缀后取第一个词查表；表内的命令再做参数级复核
//! （`find -delete`、`sed -i`、`ip addr add` 这类“白名单命令的写用法”不算只读）。
//! 命令替换（`$(...)`、反引号、`<(...)`、`>(...)`）按递归段单独分级，不允许
//! 「外壳只读、里面写」蒙混过关（review P1：`echo $(touch /tmp/x)` 曾判只读）。
//! 输出重定向按目标判定：`2>/dev/null`、`2>&1`、`>/dev/null` 不算写，落到别的
//! 文件（含 `>>`）一律算写。
//! 已知绕过面：awk 的代码注入、quoted 字符串里的伪装词——兜底是高危清单
//! 整串扫描 + 写命令默认拦 + root 通道本身要守住（S8）。

/// 命令分级结果
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum AdhocClass {
    /// 每一段都在只读白名单内，直接执行
    ReadOnly,
    /// 有写动作但不在高危清单：默认拦下，勾选「允许写命令」后放行
    Write,
    /// 高危：批量一律拒绝；单机也要确认框
    Dangerous,
}

/// 高危命令特征（按段锚定匹配：`段首命令 [后续词…]`，单条词匹配段首或词级兜底，不扫参数里的字面）
/// 重启/断电、清盘、集群销毁、防火墙清空、批量删除、断管理面、存储销毁。命中即 Dangerous——root 通道，宁可误拦。
/// 多条词按顺序匹配段内词（允许选项插在中间：`systemctl --no-pager reboot`）。
const DANGEROUS: &[&str] = &[
    // 重启 / 断电 / 系统目标切换
    "shutdown", "poweroff", "halt", "reboot", "kexec", "init 0", "init 6",
    "systemctl reboot", "systemctl poweroff", "systemctl halt", "systemctl kexec",
    "systemctl suspend", "systemctl rescue", "systemctl emergency", "systemctl isolate",
    "systemctl stop", "systemctl disable", "systemctl mask",
    // 清盘 / 批量删文件 / 存储销毁
    "mkfs", "wipefs", "blkdiscard", "shred", "parted", "lvremove", "userdel",
    // 集群与数据面
    "kubeadm reset", "etcdctl snapshot restore", "etcdctl del", "etcdutl snapshot restore",
    "kubectl delete", "kubectl drain",
    "virsh undefine", "virsh destroy", "virsh shutdown", "virsh reboot", "virsh snapshot-delete",
    // 网络 / 防火墙 / 管理面
    "iptables -f", "iptables --flush", "iptables -p input", "iptables -p forward",
    "iptables -p output", "nft flush", "nft delete", "ip addr flush", "ip link set",
    "ip link del", "ip route del", "ip route flush", "ip route replace", "ifdown",
    "nmcli networking off", "nmcli networking disable", "nmcli radio",
    "nmcli con down", "nmcli con disconnect", "nmcli dev disconnect", "nmcli device disconnect",
];

/// 归一化段首命令：去引号/括号/反斜杠、小写、取 basename（`/bin/rm`、`"rm"`、`r\m` 都认成 rm）。
/// 选项词（以 `-` 开头）不取 basename：`--kubeconfig=/k/config` 取了 basename 会变成 `config`，
/// 多词高危模式就把它当「非选项的多余词」而放弃匹配（`kubectl --kubeconfig=/k delete ns` 漏成 Write）
fn normalize_head(tok: &str) -> String {
    let t = tok
        .replace('\\', "")
        .trim_matches(|c| matches!(c, '(' | ')' | '"' | '\''))
        .to_lowercase();
    if t.starts_with('-') {
        return t;
    }
    match t.rsplit('/').next() {
        Some(last) if !last.is_empty() => last.to_string(),
        _ => t,
    }
}

/// 单词高危项（词级兜底匹配集）：段内任意词命中即高危——`sudo -u root reboot`、
/// `time reboot`、`xargs reboot`、`"sudo" reboot`、`r\eboot` 这类前缀/转义写法都覆盖；
/// 纯只读命令的参数位置由 EXEMPT_READONLY 豁免。
const DANGEROUS_WORDS: &[&str] = &[
    "reboot", "shutdown", "poweroff", "halt", "kexec", "wipefs", "blkdiscard",
    "shred", "parted", "lvremove", "userdel", "mkfs",
];

/// 参数位置不会执行命令的纯文本/查看/查询命令：`grep reboot`、`echo shutdown`、
/// `sed 's/reboot//'`、`kubectl get pods -n shutdown`、`rpm -q parted` 不判高危
/// （它们的写动作由只读复核/多词高危模式单独把关）
const EXEMPT_READONLY: &[&str] = &[
    "grep", "egrep", "fgrep", "rg", "echo", "printf", "sed", "awk", "gawk", "mawk",
    "cat", "tac", "head", "tail", "less", "more", "wc", "sort", "uniq", "cut", "tr",
    "rev", "fold", "od", "hexdump", "strings", "ls", "stat", "file", "readlink",
    "realpath", "basename", "dirname", "journalctl", "dmesg", "df", "du", "free",
    "ps", "uptime", "uname", "id", "whoami", "locale", "printenv", "nproc", "lscpu",
    "lsblk", "blkid", "arch", "which", "type", "find", "tree",
    // 查询/子命令复核类（危险子命令由 DANGEROUS 多词模式把关：kubectl delete、systemctl stop…）
    "systemctl", "kubectl", "crictl", "ctr", "docker", "nerdctl", "virsh",
    "dnf", "yum", "rpm", "dpkg", "apt-cache", "apt-get", "apt", "top",
];

/// 归一化词是否命中单词高危项（mkfs 前缀族一并命中：mkfs.ext4）
fn word_is_dangerous(w: &str) -> bool {
    DANGEROUS_WORDS
        .iter()
        .any(|d| w == *d || (*d == "mkfs" && w.starts_with("mkfs")))
}

/// 带值的长选项（多词模式匹配时跳过其取值：`kubectl --namespace default delete`）
const LONG_VALUE_OPTS: &[&str] = &[
    "--namespace", "--unit", "--host", "--user", "--group", "--context", "--kubeconfig",
    "--server", "--output", "--selector", "--field-selector", "--config", "--connect",
    "--type", "--state", "--property", "--machine", "--root", "--signal", "--kill-whom",
    "--lines", "--address", "--snapshotter", "--timeout", "--repo", "--enablerepo",
    "--disablerepo", "--setopt", "--releasever", "--installroot", "--exclude", "--color",
    "--prompt", "--close-from", "--chdir", "--chroot", "--command-timeout", "--option",
    "--debuglevel", "--forcearch",
];

/// 多词模式匹配（选项可插在模式词之间，选项的取值跳过）：模式首词已命中段首，
/// 其余模式词按顺序匹配，只跳过选项 token（短选项可能带值吞下一个词，
/// 带值长选项见 LONG_VALUE_OPTS）——`systemctl --no-pager stop`、`ip -n ns route del`；
/// 非选项的多余词不跳过，避免 `systemctl status reboot` 误判
fn mode_matches(words: &[String], pw: &[&str]) -> bool {
    if words.first().map(|s| s.as_str()) != Some(pw[0]) {
        return false;
    }
    let mut i = 1;
    let mut j = 1;
    while i < pw.len() {
        if j >= words.len() {
            return false;
        }
        let w = &words[j];
        if w == pw[i] {
            i += 1;
            j += 1;
            continue;
        }
        if w.starts_with('-') {
            let takes_value = (!w.starts_with("--") && w.len() == 2)
                || (w.starts_with("--") && !w.contains('=') && LONG_VALUE_OPTS.contains(&w.as_str()));
            j += 1;
            if takes_value && j < words.len() && !words[j].starts_with('-') && words[j] != pw[i] {
                j += 1;
            }
            continue;
        }
        return false;
    }
    true
}

/// awk 脚本里是否调用 system（允许 `system (` 这样带空格的写法）
fn awk_has_system(lower: &str) -> bool {
    let b: Vec<char> = lower.chars().collect();
    let mut i = 0;
    while i + 6 <= b.len() {
        if b[i] == 's'
            && b[i + 1] == 'y'
            && b[i + 2] == 's'
            && b[i + 3] == 't'
            && b[i + 4] == 'e'
            && b[i + 5] == 'm'
        {
            let before_ok = i == 0 || !(b[i - 1].is_ascii_alphanumeric() || b[i - 1] == '_');
            if before_ok {
                let mut j = i + 6;
                while j < b.len() && b[j].is_whitespace() {
                    j += 1;
                }
                if j < b.len() && b[j] == '(' {
                    return true;
                }
            }
        }
        i += 1;
    }
    false
}

/// 只读白名单（段首命令）。写动作都不在里面——不在表里就归 Write。
const READONLY_CMDS: &[&str] = &[
    // 文件查看
    "cat", "ls", "head", "tail", "grep", "egrep", "fgrep", "wc", "file", "stat", "readlink",
    "realpath", "basename", "dirname", "tree", "less", "more", "find",
    // 目录/磁盘体积
    "df", "du", "free", "lsblk", "mount", "findmnt", "lsof", "lsattr",
    // 系统/进程
    "uptime", "uname", "hostname", "hostnamectl", "date", "id", "who", "w", "last", "ps", "top",
    "pgrep", "pidof", "lscpu", "lsmod", "dmesg", "env", "printenv", "vmstat", "mpstat",
    "sensors", "arch",
    // 网络（只读子命令在 is_readonly_seg 里二次确认）
    "ss", "ping", "dig", "nslookup", "host", "resolvectl", "ip",
    // 服务 / 日志
    "systemctl", "journalctl",
    // 容器 / K8s 只读（子命令复核）
    "kubectl", "crictl", "ctr", "docker", "virsh", "nerdctl",
    // 包查询（子命令复核）
    "rpm", "dpkg", "apt-cache", "apt-get", "apt", "dnf", "yum",
    // 文本处理（awk 的 system( 复核、sed 选项与脚本复核）
    "awk", "sed",
    // 其他无副作用
    "echo", "printf", "seq", "true", "which", "sort", "uniq", "cut", "tr", "diff", "comm",
    "md5sum", "sha256sum", "sleep", "timedatectl",
    // command 只放行 -v（其余用法等于任意执行）
    "command",
];

/// 段内剥掉命令词后的剩余部分（小写）
fn rest_after(seg: &str, head: &str) -> String {
    seg.trim().strip_prefix(head).unwrap_or("").trim_start().to_lowercase()
}

/// 取到首次出现的非选项词（跳过已知带值选项的取值）。返回 None 表示只有选项。
fn positional_words<'a>(toks: &[&'a str], value_opts: &[&str]) -> Vec<&'a str> {
    let mut out = Vec::new();
    let mut i = 0;
    while i < toks.len() {
        let t = toks[i];
        if t == "--" {
            out.extend_from_slice(&toks[i + 1..]);
            break;
        }
        if t.starts_with('-') && t.len() > 1 {
            if value_opts.contains(&t) {
                i += 2;
                continue;
            }
            i += 1;
            continue;
        }
        out.push(t);
        i += 1;
    }
    out
}

/// 段内是否存在「落到文件」的输出重定向。`2>/dev/null`、`2>&1`、`>/dev/null`
/// 属于丢弃/合并流，不算写；`>`/`>>` 指向别的目标（或 `>&file`）算写。
/// 引号里的 `>` 不算重定向（`awk '$3 > 10'`、`grep '=>' f` 不该被误拦）。
fn has_file_redirect(seg: &str) -> bool {
    let b: Vec<char> = seg.chars().collect();
    let mut i = 0;
    let mut in_s = false;
    let mut in_d = false;
    while i < b.len() {
        let c = b[i];
        if in_s {
            if c == '\'' {
                in_s = false;
            }
            i += 1;
            continue;
        }
        if in_d {
            if c == '"' {
                in_d = false;
            }
            i += 1;
            continue;
        }
        if c == '\'' {
            in_s = true;
            i += 1;
            continue;
        }
        if c == '"' {
            in_d = true;
            i += 1;
            continue;
        }
        if c == '>' {
            if i + 1 < b.len() && b[i + 1] == '>' {
                return true; // >> 追加到文件
            }
            if i + 1 < b.len() && b[i + 1] == '&' {
                // >&N / >&- 复制描述符：无害；>& file 视为写
                let mut j = i + 2;
                if j < b.len() && (b[j] == '-' || b[j].is_ascii_digit()) {
                    while j < b.len() && b[j].is_ascii_digit() {
                        j += 1;
                    }
                    i = j;
                    continue;
                }
                return true;
            }
            let mut j = i + 1;
            while j < b.len() && (b[j] == ' ' || b[j] == '\t') {
                j += 1;
            }
            let mut k = j;
            while k < b.len() && !b[k].is_whitespace() && !matches!(b[k], ';' | '|' | '&' | ')') {
                k += 1;
            }
            let target: String = b[j..k].iter().collect();
            let t = target.trim_matches('"').trim_matches('\'').to_string();
            if t != "/dev/null" {
                return true;
            }
            i = k;
            continue;
        }
        i += 1;
    }
    false
}

/// 扫描命令替换：返回（把替换体换成占位符后的外层正文，各替换体命令）。
/// 括号不配对/反引号不闭合 -> None（调用方按不可判只读处理）。
fn scan_substitutions(cmd: &str) -> Option<(String, Vec<String>)> {
    let b: Vec<char> = cmd.chars().collect();
    let mut cleaned = String::new();
    let mut subs: Vec<String> = Vec::new();
    let mut i = 0;
    while i < b.len() {
        if b[i] == '$'
            && i + 2 < b.len()
            && b[i + 1] == '('
            && b[i + 2] == '('
        {
            // 算术展开 $(( expr ))：不是命令，只有内部嵌套的 $(...) 需要递归检查
            let (inner, next) = take_balanced(&b, i + 3)?;
            if next >= b.len() || b[next] != ')' {
                return None;
            }
            if inner.contains("$(") || inner.contains('`') {
                let (_, nested) = scan_substitutions(&inner)?;
                subs.extend(nested);
            }
            cleaned.push_str(" SUBST ");
            i = next + 1;
            continue;
        }
        if b[i] == '$' && i + 1 < b.len() && b[i + 1] == '(' {
            let (inner, next) = take_balanced(&b, i + 2)?;
            subs.push(inner);
            cleaned.push_str(" SUBST ");
            i = next;
            continue;
        }
        if b[i] == '`' {
            let j = (i + 1..b.len()).find(|&j| b[j] == '`')?;
            subs.push(b[i + 1..j].iter().collect());
            cleaned.push_str(" SUBST ");
            i = j + 1;
            continue;
        }
        if (b[i] == '<' || b[i] == '>') && i + 1 < b.len() && b[i + 1] == '(' {
            let (inner, next) = take_balanced(&b, i + 2)?;
            subs.push(inner);
            if b[i] == '<' {
                cleaned.push_str(" SUBST ");
            } else {
                // >(cmd) 进程替换本身是写管道
                cleaned.push_str(" > ");
            }
            i = next;
            continue;
        }
        cleaned.push(b[i]);
        i += 1;
    }
    Some((cleaned, subs))
}

/// 从 start（`(` 之后）起括号配对，返回（内部文本，配对 `)` 之后的下标）
fn take_balanced(b: &[char], start: usize) -> Option<(String, usize)> {
    let mut depth = 1usize;
    let mut i = start;
    while i < b.len() {
        match b[i] {
            '(' => depth += 1,
            ')' => {
                depth -= 1;
                if depth == 0 {
                    return Some((b[start..i].iter().collect(), i + 1));
                }
            }
            _ => {}
        }
        i += 1;
    }
    None
}

/// 剥引号的空白分词（sed 的脚本参数常带引号与空格，split_whitespace 会把脚本切碎）
fn shlex_words(s: &str) -> Vec<String> {
    let mut out = Vec::new();
    let mut cur = String::new();
    let mut in_s = false;
    let mut in_d = false;
    let mut started = false;
    for c in s.chars() {
        match c {
            '\'' if !in_d => {
                in_s = !in_s;
                started = true;
            }
            '"' if !in_s => {
                in_d = !in_d;
                started = true;
            }
            c if c.is_whitespace() && !in_s && !in_d => {
                if started || !cur.is_empty() {
                    out.push(std::mem::take(&mut cur));
                    started = false;
                }
            }
            _ => {
                cur.push(c);
                started = true;
            }
        }
    }
    if started || !cur.is_empty() {
        out.push(cur);
    }
    out
}

/// sed 选项与脚本复核：只放行不含 -i/-f 与 e/w/W 命令/标志的打印用法
fn sed_readonly(toks: &[&str]) -> bool {
    let mut scripts: Vec<String> = Vec::new();
    let mut saw_e = false;
    let mut positional_seen = false;
    let mut i = 0;
    while i < toks.len() {
        let t = toks[i];
        if t == "--" {
            if !saw_e && !positional_seen {
                if let Some(s) = toks.get(i + 1) {
                    scripts.push((*s).to_string());
                }
            }
            break;
        }
        if t.starts_with("--") {
            match t {
                "--quiet" | "--regexp-extended" | "--posix" | "--separate" | "--unbuffered"
                | "--null-data" | "--sandbox" | "--debug" | "--line-length" => {}
                "--expression" => {
                    saw_e = true;
                    if let Some(s) = toks.get(i + 1) {
                        scripts.push((*s).to_string());
                    }
                    i += 2;
                    continue;
                }
                _ => return false, // --in-place / --file 等
            }
            i += 1;
            continue;
        }
        if t.starts_with('-') && t.len() > 1 {
            let chars: Vec<char> = t[1..].chars().collect();
            for (k, &c) in chars.iter().enumerate() {
                match c {
                    'n' | 'E' | 'r' | 's' | 'u' | 'z' => {}
                    'i' | 'f' => return false, // 原地改写 / 脚本文件（内容不可预判）
                    'e' => {
                        saw_e = true;
                        let attached: String = chars[k + 1..].iter().collect();
                        if !attached.is_empty() {
                            scripts.push(attached);
                            break;
                        }
                        if let Some(s) = toks.get(i + 1) {
                            scripts.push((*s).to_string());
                        }
                        i += 1;
                        break;
                    }
                    _ => return false,
                }
            }
            i += 1;
            continue;
        }
        if !saw_e && !positional_seen {
            positional_seen = true;
            scripts.push(t.to_string());
        }
        i += 1;
    }
    scripts.iter().all(|s| !sed_script_dangerous(s))
}

/// sed 脚本里是否含 e（执行命令）/ w·W（写文件）命令或 s///e·w 标志
fn sed_script_dangerous(script: &str) -> bool {
    for part in script.split(|c| matches!(c, ';' | '{' | '}' | '\n')) {
        let p = part.trim();
        if p.is_empty() {
            continue;
        }
        let c: Vec<char> = p.chars().collect();
        let mut i = 0;
        // 跳过地址前缀：数字、$、!、,、空格、~、+ 与 /regex/
        loop {
            while i < c.len()
                && (c[i].is_ascii_digit() || matches!(c[i], ',' | '$' | '!' | ' ' | '~' | '+' | '\t'))
            {
                i += 1;
            }
            if i < c.len() && c[i] == '/' {
                i += 1;
                while i < c.len() {
                    if c[i] == '\\' {
                        i += 2;
                        continue;
                    }
                    if c[i] == '/' {
                        i += 1;
                        break;
                    }
                    i += 1;
                }
                continue;
            }
            // GNU sed 的自定义分隔符地址 \cREc（如 \_root_e）——解析器必须吃掉它
            if i + 1 < c.len() && c[i] == '\\' {
                let delim = c[i + 1];
                i += 2;
                while i < c.len() {
                    if c[i] == '\\' {
                        i += 2;
                        continue;
                    }
                    if c[i] == delim {
                        i += 1;
                        break;
                    }
                    i += 1;
                }
                continue;
            }
            break;
        }
        if i >= c.len() {
            continue;
        }
        match c[i] {
            'e' | 'w' | 'W' => return true,
            's' => {
                let delim = *c.get(i + 1).unwrap_or(&'/');
                let mut count = 0;
                let mut j = i + 2;
                while j < c.len() {
                    if c[j] == '\\' {
                        j += 2;
                        continue;
                    }
                    if c[j] == delim {
                        count += 1;
                        if count == 2 {
                            j += 1;
                            return c[j..].iter().any(|&ch| ch == 'e' || ch == 'w');
                        }
                    }
                    j += 1;
                }
            }
            _ => {}
        }
    }
    false
}

/// `date` 只放行查看用法：`-s`/`--set`、非 `+fmt` 位置参数（date 0101..）都算写
fn date_readonly(toks: &[&str]) -> bool {
    let mut i = 0;
    while i < toks.len() {
        let t = toks[i];
        if t == "-s" || t == "--set" || t.starts_with("--set=") {
            return false;
        }
        if t.starts_with("--") {
            if t == "--date" {
                i += 2; // --date <str> 解析显示，吃掉取值
                continue;
            }
            i += 1;
            continue;
        }
        if t.starts_with('-') && t.len() > 1 {
            let chars: Vec<char> = t[1..].chars().collect();
            if chars.contains(&'s') {
                return false;
            }
            if chars.contains(&'d') {
                // -d <str> / --date=<str> 是解析显示，吃掉取值
                i += 2;
                continue;
            }
            i += 1;
            continue;
        }
        if !t.starts_with('+') {
            return false; // 位置参数是设置时间
        }
        i += 1;
    }
    true
}

/// `hostname` 只放行查看类旗标；任何位置参数（设置主机名）都算写
fn hostname_readonly(toks: &[&str]) -> bool {
    for t in toks {
        if t.starts_with("--") {
            if ![
                "--fqdn", "--short", "--domain", "--ip-address", "--all-ip-addresses", "--alias",
                "--nis", "--yp", "--long", "--version", "--help",
            ]
            .contains(t)
            {
                return false;
            }
            continue;
        }
        if t.starts_with('-') && t.len() > 1 {
            if !t[1..].chars().all(|c| matches!(c, 'f' | 's' | 'd' | 'i' | 'I' | 'y' | 'a' | 'A' | 'V' | 'h'))
            {
                return false;
            }
            continue;
        }
        return false;
    }
    true
}

/// 单段命令是否只读。`seg` 已剥掉 sudo/env 前缀、替换体已换成占位符。
fn is_readonly_seg(seg: &str) -> bool {
    let seg = seg.trim();
    if seg.is_empty() {
        return true; // 空段（连续分隔符）不算违规
    }
    if has_file_redirect(seg) {
        return false;
    }
    let head_raw = seg.split_whitespace().next().unwrap_or("");
    let head = head_raw.trim_start_matches('(').trim_end_matches(')');
    if head.is_empty() || !READONLY_CMDS.contains(&head) {
        return false;
    }
    let rest = rest_after(seg, head_raw);
    // 保留原始大小写的剩余部分（awk 的 -F 字段分隔符与 -f 程序文件必须区分大小写）
    let rest_raw = seg.trim().strip_prefix(head_raw).unwrap_or("").trim_start();
    let toks: Vec<&str> = rest.split_whitespace().collect();
    let lower = rest.clone();
    match head {
        // find 的 -delete/-exec/-ok 是写/执行；-fprint/-fprint0/-fprintf/-fls 写文件
        "find" => {
            !lower.contains("-delete")
                && !lower.contains("-exec")
                && !lower.contains("-ok")
                && !lower.contains("-fprint")
                && !lower.contains("-fls")
        }
        "sed" => {
            let w = shlex_words(&rest);
            let refs: Vec<&str> = w.iter().map(|s| s.as_str()).collect();
            sed_readonly(&refs)
        }
        // awk 的 system() 能执行任意命令（允许 system ( 空格形态）；-f 程序文件内容不可预判
        "awk" => {
            let raw_toks: Vec<&str> = rest_raw.split_whitespace().collect();
            let prog_file = raw_toks.iter().any(|t| {
                let t = t.trim_matches(|c| c == '"' || c == '\'');
                t == "--file"
                    || t.starts_with("--file=")
                    || (t.starts_with('-') && !t.starts_with("--") && t[1..].contains('f'))
            });
            !prog_file && !awk_has_system(&lower)
        }
        // ip 只放行显示类子命令；按词看名词+动词（" addr" 也含 " add"，必须分词）
        "ip" => {
            let words = positional_words(&toks, &[]);
            let Some(noun) = words.first().copied() else { return true };
            if !["a", "addr", "address", "route", "link"].contains(&noun) {
                return false;
            }
            let verb = words.get(1).copied().unwrap_or("");
            if verb.is_empty() {
                return true; // "ip addr" / "ip route" 本身就是显示
            }
            match noun {
                "link" => verb == "show" || verb == "list",
                _ => !["add", "del", "delete", "replace", "change", "flush", "set", "unset"]
                    .contains(&verb),
            }
        }
        // systemctl：跳过全局选项取动词；只有选项（如 --failed）是列失败单元，只读
        "systemctl" => {
            let words = positional_words(
                &toks,
                &[
                    "-t", "--type", "--state", "-p", "--property", "-n", "--lines", "-o",
                    "--output", "-H", "--host", "-M", "--machine", "--root", "--signal",
                    "--kill-whom",
                ],
            );
            match words.first().copied() {
                None => true,
                Some(v) => [
                    "status", "is-active", "is-enabled", "is-failed", "is-system-running",
                    "list-units", "list-unit-files", "list-timers", "list-sockets", "list-jobs",
                    "list-dependencies", "show", "cat", "help", "get-default",
                    "show-environment",
                ]
                .contains(&v),
            }
        }
        "kubectl" => {
            let words = positional_words(
                &toks,
                &[
                    "-n", "--namespace", "--context", "--kubeconfig", "-s", "--server", "--token",
                    "--user", "--cluster", "--as", "--as-group", "--request-timeout", "--v",
                    "-o", "--output",
                ],
            );
            match words.first().copied() {
                Some("config") => {
                    words.get(1).copied().map_or(false, |s| {
                        ["view", "current-context", "get-contexts", "get-clusters", "get-users"]
                            .contains(&s)
                    })
                }
                Some(v) => [
                    "get", "describe", "logs", "top", "version", "cluster-info", "api-resources",
                    "api-versions", "explain", "diff", "auth",
                ]
                .contains(&v),
                None => false,
            }
        }
        "crictl" => {
            let words = positional_words(
                &toks,
                &["-r", "--runtime-endpoint", "-i", "--image-endpoint", "-c", "--config", "--timeout"],
            );
            words.first().copied().map_or(false, |v| {
                ["ps", "pods", "images", "inspect", "info", "version", "stats", "logs", "imagefsinfo"]
                    .contains(&v)
            })
        }
        "docker" => {
            let words = positional_words(
                &toks,
                &["-H", "--host", "--context", "-c", "--config", "-l", "--log-level", "--tlscacert",
                    "--tlscert", "--tlskey"],
            );
            match words.first().copied() {
                Some("image") | Some("container") | Some("network") | Some("volume") => {
                    words.get(1).copied().map_or(false, |s| {
                        ["ls", "list", "inspect", "history", "df"].contains(&s)
                    })
                }
                Some(v) => [
                    "ps", "images", "logs", "inspect", "stats", "version", "info", "top", "port",
                    "diff", "history", "events", "search",
                ]
                .contains(&v),
                None => false,
            }
        }
        "ctr" => {
            let words = positional_words(
                &toks,
                &["-n", "--namespace", "-a", "--address", "--snapshotter", "--timeout",
                    "--connect-address", "--hosts-dir"],
            );
            match words.first().copied() {
                Some("version") | Some("info") => true,
                Some("plugins") | Some("containers") | Some("images") | Some("snapshots")
                | Some("tasks") => words
                    .get(1)
                    .copied()
                    .map_or(false, |a| a == "ls" || a == "list"),
                _ => false,
            }
        }
        "nerdctl" => {
            let words = positional_words(
                &toks,
                &["-n", "--namespace", "-H", "--host", "--address", "--snapshotter"],
            );
            match words.first().copied() {
                Some("image") | Some("container") => words
                    .get(1)
                    .copied()
                    .map_or(false, |s| ["ls", "list", "inspect"].contains(&s)),
                Some(v) => ["ps", "images", "logs", "inspect", "version", "info"].contains(&v),
                None => false,
            }
        }
        "virsh" => {
            let words = positional_words(&toks, &["-c", "--connect", "-d", "--debug", "-l", "--logfile"]);
            words.first().copied().map_or(false, |v| {
                [
                    "list", "dominfo", "domstate", "domiflist", "domblklist", "snapshot-list",
                    "domid", "domuuid", "pool-list", "net-list", "net-info", "domifaddr",
                    "nodeinfo", "version", "capabilities", "freecell", "help",
                ]
                .contains(&v)
            })
        }
        // rpm 只放行查询形态（-q 开头的短旗标簇 / --query），--eval 等一律拒
        "rpm" => {
            let has_query = toks.iter().any(|t| {
                (t.starts_with("-q") && !t.starts_with("--")) || *t == "--query" || *t == "--querytags"
            });
            let deny_long = toks.iter().any(|t| {
                t.starts_with("--")
                    && ![
                        "--query", "--queryformat", "--qf", "--info", "--list", "--state",
                        "--version", "--help", "--whatprovides", "--whatrequires", "--requires",
                        "--provides", "--changelog", "--configfiles", "--docfiles",
                        "--filesbypkg", "--last", "--dump", "--scripts", "--triggers",
                        "--conflicts", "--obsoletes", "--recommends", "--suggests", "--enhances",
                        "--supplements", "--xml", "--nosignature", "--qf",
                    ]
                    .contains(t)
                    && !t.starts_with("--queryformat")
                    && !t.starts_with("--qf")
            });
            let deny_short = toks.iter().any(|t| {
                t.starts_with('-')
                    && !t.starts_with("--")
                    && !t.starts_with("-q")
                    && *t != "-a"
                    && *t != "-i"
                    && *t != "-l"
                    && *t != "-p"
                    && *t != "-f"
                    && *t != "-v"
            });
            has_query && !deny_long && !deny_short
        }
        "dpkg" => {
            let Some(first) = toks.first().copied() else { return false };
            [
                "-l", "--list", "-s", "--status", "-p", "--print-architecture", "-L",
                "--listfiles", "-S", "--search", "--get-selections", "--version", "-C",
            ]
            .contains(&first)
        }
        // apt 系只有查询形态放行；必须按词判 -s（"openssh-server" 里的 -s 不算）
        "apt-cache" => {
            let words = positional_words(&toks, &["-o", "--option", "-c", "--config-file"]);
            words.first().copied().map_or(false, |v| {
                ["policy", "show", "search", "depends", "rdepends", "madison", "pkgnames", "showpkg",
                    "unmet"]
                    .contains(&v)
            })
        }
        "apt-get" => toks
            .iter()
            .any(|t| matches!(*t, "-s" | "--simulate" | "--just-print" | "--dry-run" | "--recon" | "--no-act")),
        "apt" => {
            let words = positional_words(&toks, &["-o", "--option", "-c", "--config-file"]);
            words.first().copied().map_or(false, |v| {
                ["list", "show", "search", "policy", "depends", "rdepends"].contains(&v)
            })
        }
        "dnf" | "yum" => {
            let words = positional_words(
                &toks,
                &["-c", "--config", "--installroot", "--releasever", "-x", "--exclude",
                    "--enablerepo", "--disablerepo", "--repo", "--setopt", "--forcearch", "--color",
                    "-d", "--debuglevel"],
            );
            words.first().copied().map_or(false, |v| {
                ["list", "info", "repoquery", "search", "check-update", "deplist", "provides",
                    "repolist"]
                    .contains(&v)
            })
        }
        // top 不带 -b 会进交互界面挂住 SSH 作业
        "top" => lower.contains("-b") || lower.contains("-n"),
        // command 只放行 -v
        "command" => toks.first().copied() == Some("-v"),
        "mount" => {
            if toks.iter().any(|t| {
                *t == "-a"
                    || *t == "--all"
                    || (t.starts_with('-') && !t.starts_with("--") && t[1..].contains('a'))
            }) {
                return false; // -a 挂载 fstab 全部条目
            }
            if toks.iter().any(|t| *t == "-o" || *t == "--options" || t.starts_with("-o") || t.starts_with("--options")) {
                return false; // -o remount,rw 之类是改挂载参数
            }
            let words = positional_words(&toks, &["-t", "--types"]);
            words.is_empty()
        }
        "hostname" => hostname_readonly(&toks),
        "hostnamectl" => {
            let words = positional_words(&toks, &["-H", "--host", "-M", "--machine"]);
            words.is_empty() || words == ["status"]
        }
        "date" => date_readonly(&toks),
        "timedatectl" => {
            let words = positional_words(&toks, &["-H", "--host", "-M", "--machine", "-p", "--property"]);
            words.first().map_or(true, |v| {
                ["status", "show", "list-timezones", "timesync-status", "show-timesync"]
                    .contains(&v)
            })
        }
        "resolvectl" => {
            let words = positional_words(&toks, &["--interface", "-i"]);
            match words.first().copied() {
                None => true, // 默认 status
                Some("status") | Some("statistics") => true,
                Some("query") => words.len() <= 2, // query <name>
                Some("dns") | Some("domain") | Some("default-route") => words.len() <= 2, // <iface> 查看
                _ => false,
            }
        }
        "journalctl" => {
            const MUTATING: &[&str] = &[
                "--vacuum", "--rotate", "--flush", "--sync", "--relinquish", "--setup-keys",
                "--update-catalog", "--purge",
            ];
            !MUTATING.iter().any(|m| lower.contains(m))
        }
        "dmesg" => {
            for t in &toks {
                if *t == "--clear" || *t == "--read-clear" || *t == "--console-level" {
                    return false;
                }
                if t.starts_with('-') && !t.starts_with("--") && t[1..].chars().any(|c| matches!(c, 'C' | 'c' | 'n')) {
                    return false; // -C/-c 清空环缓冲，-n 改控制台级别
                }
            }
            true
        }
        // 其余白名单命令天然只读
        _ => true,
    }
}

/// 把命令切成段：`;` `&&` `||` `|` `&` 与换行都是分隔（`>&`、`&>` 属重定向，不切；
/// 引号里的分隔符不算分隔符，避免把 `grep 'a;b'`、`awk '$3 > 10'` 切碎误杀）
fn segments(cmd: &str) -> Vec<String> {
    let mut out = Vec::new();
    let mut cur = String::new();
    let mut chars = cmd.chars().peekable();
    let mut in_s = false;
    let mut in_d = false;
    while let Some(c) = chars.next() {
        if in_s {
            cur.push(c);
            if c == '\'' {
                in_s = false;
            }
            continue;
        }
        if in_d {
            cur.push(c);
            if c == '"' {
                in_d = false;
            }
            continue;
        }
        match c {
            '\'' => {
                in_s = true;
                cur.push(c);
            }
            '"' => {
                in_d = true;
                cur.push(c);
            }
            '\n' | ';' | '|' => out.push(std::mem::take(&mut cur)),
            '&' => {
                if chars.peek() == Some(&'&') {
                    chars.next();
                    out.push(std::mem::take(&mut cur));
                } else if cur.ends_with('>') || chars.peek() == Some(&'>') {
                    // 2>&1 / &>file：重定向的一部分，不切段
                    cur.push(c);
                } else {
                    // 单个 & 是后台分隔符：后面的命令必须独立分级
                    out.push(std::mem::take(&mut cur));
                }
            }
            _ => cur.push(c),
        }
    }
    out.push(cur);
    out
}

/// 跳过命令自身的带值/无值选项词（sudo 的 `-u root`、`--user root` 这类），返回剩余主干
fn skip_leading_options(s: &str, value_short: &str, value_long: &[&str]) -> String {
    let mut s = s.trim_start().to_string();
    loop {
        let tok_end = s.find(char::is_whitespace).unwrap_or(s.len());
        let tok = &s[..tok_end];
        if tok.is_empty() || !tok.starts_with('-') || tok == "-" {
            return s;
        }
        if tok == "--" {
            return s[tok_end..].trim_start().to_string();
        }
        let mut skip_next = false;
        if tok.starts_with("--") {
            if !tok.contains('=') && value_long.contains(&tok) {
                skip_next = true;
            }
        } else if tok.len() == 2 {
            let c = tok.chars().nth(1).unwrap_or('-');
            if value_short.contains(c) {
                skip_next = true;
            }
        }
        s = s[tok_end..].trim_start().to_string();
        if skip_next {
            let next_end = s.find(char::is_whitespace).unwrap_or(s.len());
            s = s[next_end..].trim_start().to_string();
        }
    }
}

/// 剥掉一段开头的 `sudo`（含其选项）/ `env VAR=...` / 前置赋值，返回主干
fn strip_prefix(seg: &str) -> String {
    let mut s = seg.trim().to_string();
    loop {
        let lower = s.to_lowercase();
        if let Some(rest) = lower.strip_prefix("sudo") {
            if rest.starts_with(' ') || rest.is_empty() {
                let after = s["sudo".len()..].trim_start().to_string();
                s = skip_leading_options(
                    &after,
                    "ughpCTUrt",
                    &[
                        "--user", "--group", "--host", "--prompt", "--close-from",
                        "--chdir", "--chroot", "--command-timeout",
                    ],
                );
                continue;
            }
        }
        if lower.starts_with("env ") {
            // env VAR=v [VAR2=v2] cmd —— 跳过所有赋值词
            let mut rest = s[4..].trim_start().to_string();
            while let Some(eq) = rest.find('=') {
                let key_ok = rest[..eq].chars().all(|c| c.is_ascii_alphanumeric() || c == '_')
                    && rest[..eq].chars().next().map(|c| !c.is_ascii_digit()).unwrap_or(false);
                if !key_ok {
                    break;
                }
                let skip = rest.find(char::is_whitespace).unwrap_or(rest.len());
                rest = rest[skip..].trim_start().to_string();
                if rest.is_empty() {
                    break;
                }
            }
            s = rest;
            continue;
        }
        // 前置环境变量赋值：X=1 cat ... / LC_ALL=C dpkg -l（不是命令，剥掉后按真命令分级）
        let tok_end = s.find(char::is_whitespace).unwrap_or(s.len());
        let tok = &s[..tok_end];
        if let Some(eq) = tok.find('=') {
            let name = &tok[..eq];
            let name_ok = !name.is_empty()
                && name.chars().next().map(|c| c.is_ascii_alphabetic() || c == '_').unwrap_or(false)
                && name.chars().all(|c| c.is_ascii_alphanumeric() || c == '_');
            if name_ok {
                s = s[tok_end..].trim_start().to_string();
                if s.is_empty() {
                    return s;
                }
                continue;
            }
        }
        return s;
    }
}

/// 高危判定：三层——
/// ① 段首锚定：单词模式比段首、多词模式比「段首 + 跳过选项后的词序列」（不漏 `systemctl --no-pager stop`）；
/// ② 词级兜底：段内任意归一化词命中单词高危项即高危（覆盖 `sudo -u root reboot`、`time reboot`、
///    `xargs reboot`、`"sudo" reboot`、`r\eboot`，不用枚举前缀命令），纯只读文本命令的参数位置豁免
///    （`grep reboot`、`echo reboot`、`sed 's/reboot//'` 不误判）；
/// ③ 递归检查命令替换体（`echo $(reboot)` 也要判高危）。
fn is_dangerous(cmd: &str) -> bool {
    let Some((cleaned, subs)) = scan_substitutions(cmd) else {
        return false;
    };
    for seg in segments(&cleaned) {
        let seg = strip_prefix(&seg);
        let toks = shlex_words(&seg);
        if toks.is_empty() {
            continue;
        }
        let head = normalize_head(&toks[0]);
        let lower_toks: Vec<String> = toks
            .iter()
            .enumerate()
            .map(|(i, t)| if i == 0 { head.clone() } else { t.to_lowercase() })
            .collect();
        // 归一化词（去引号/反斜杠/basename）：r\eboot、/sbin/reboot 都认成 reboot
        let words: Vec<String> = toks.iter().map(|t| normalize_head(t)).collect();
        for p in DANGEROUS {
            let pw: Vec<&str> = p.split(' ').collect();
            if pw.len() == 1 {
                let w = pw[0];
                if head == w || (w == "mkfs" && head.starts_with("mkfs")) {
                    return true;
                }
            } else if head == pw[0] && mode_matches(&words, &pw) {
                return true;
            }
        }
        // 内嵌 shell：`bash -c "sudo -u root reboot"` 引号内容整体成一个词，取 -c 后的参数递归分级
        if matches!(head.as_str(), "bash" | "sh" | "dash" | "zsh" | "ksh" | "ash" | "busybox") {
            if let Some(pos) = lower_toks.iter().position(|t| {
                t == "-c"
                    || (t.starts_with('-') && !t.starts_with("--") && t.len() > 1 && t[1..].contains('c'))
            }) {
                if let Some(arg) = toks.get(pos + 1) {
                    if is_dangerous(arg) {
                        return true;
                    }
                }
            }
        }
        // 词级兜底（仅非豁免段）：rm 递归 / dd if=·of= 按段内任意位置判定
        // （xargs rm -rf、command/exec rm -rf、dd 换序），单词高危项同理；
        // 只读文本/查询命令的参数位置豁免（grep reboot、rpm -q parted、kubectl get pods -n shutdown）
        if !EXEMPT_READONLY.contains(&head.as_str()) {
            for (i, w) in words.iter().enumerate() {
                if w == "rm"
                    && lower_toks[i + 1..].iter().any(|t| {
                        t == "--recursive"
                            || (t.starts_with('-') && !t.starts_with("--") && t[1..].contains('r'))
                    })
                {
                    return true;
                }
                if w == "dd"
                    && lower_toks[i + 1..]
                        .iter()
                        .any(|t| t.starts_with("of=") || t.starts_with("if="))
                {
                    return true;
                }
            }
            if words.iter().any(|w| word_is_dangerous(w)) {
                return true;
            }
        }
    }
    subs.iter().any(|s| is_dangerous(s))
}

/// 整条命令（含替换体）是否全部只读
fn all_readonly(cmd: &str, depth: usize) -> bool {
    if depth > 4 || is_dangerous(cmd) {
        return false;
    }
    let Some((cleaned, subs)) = scan_substitutions(cmd) else {
        return false; // 替换体不闭合：不可判只读
    };
    for seg in segments(&cleaned) {
        if !is_readonly_seg(&strip_prefix(&seg)) {
            return false;
        }
    }
    subs.iter().all(|s| all_readonly(s, depth + 1))
}

/// 命令分级主入口
pub(crate) fn classify(cmd: &str) -> AdhocClass {
    if is_dangerous(cmd) {
        return AdhocClass::Dangerous;
    }
    if all_readonly(cmd, 0) {
        AdhocClass::ReadOnly
    } else {
        AdhocClass::Write
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn c(s: &str) -> AdhocClass {
        classify(s)
    }

    #[test]
    fn readonly_whitelist_passes() {
        assert_eq!(c("df -h; echo; free -h; echo; uptime"), AdhocClass::ReadOnly);
        assert_eq!(c("top -bn1 | head -20"), AdhocClass::ReadOnly);
        assert_eq!(c("ss -tlnp"), AdhocClass::ReadOnly);
        assert_eq!(c("journalctl -p err -n 50 --no-pager"), AdhocClass::ReadOnly);
        assert_eq!(c("kubectl get nodes"), AdhocClass::ReadOnly);
        assert_eq!(c("kubectl get pods -A | grep -v Running"), AdhocClass::ReadOnly);
        assert_eq!(c("docker ps --format '{{.Names}}'"), AdhocClass::ReadOnly);
        assert_eq!(c("crictl ps -a"), AdhocClass::ReadOnly);
        assert_eq!(c("virsh list --all"), AdhocClass::ReadOnly);
        assert_eq!(c("du -h --max-depth=2 / | sort -rh | head -10"), AdhocClass::ReadOnly);
        assert_eq!(c("ip -br addr"), AdhocClass::ReadOnly);
        assert_eq!(c("ip route show"), AdhocClass::ReadOnly);
        assert_eq!(c("find /var/log -name '*.log' -mtime -7"), AdhocClass::ReadOnly);
        assert_eq!(c("sed -n '1,10p' /etc/os-release"), AdhocClass::ReadOnly);
        assert_eq!(c("sudo cat /etc/shadow | wc -l"), AdhocClass::ReadOnly);
        assert_eq!(c("systemctl status kubelet"), AdhocClass::ReadOnly);
        assert_eq!(c("systemctl is-active containerd"), AdhocClass::ReadOnly);
        assert_eq!(c("dnf list installed | wc -l"), AdhocClass::ReadOnly);
        assert_eq!(c("apt-cache policy kubeadm"), AdhocClass::ReadOnly);
        assert_eq!(c("apt-get -s upgrade | head -5"), AdhocClass::ReadOnly);
        assert_eq!(c("command -v kubeadm"), AdhocClass::ReadOnly);
        // || 与 && 每段独立分级
        assert_eq!(c("kubectl get nodes || echo down"), AdhocClass::ReadOnly);
    }

    // review P1 #3：常用诊断 11 条预置必须全部判只读（否则默认模式拦一半，开关名存实亡）
    #[test]
    fn diag_presets_are_readonly() {
        let diag = [
            "df -h; echo; free -h; echo; uptime",
            "top -bn1 | head -20",
            "du -sh /var/log/* 2>/dev/null | sort -rh | head -10",
            "journalctl -p err -n 50 --no-pager",
            "ss -tlnp",
            "ss -s; echo; ss -H -tan 2>/dev/null | awk '{print $1}' | sort | uniq -c | sort -rn",
            "systemctl --failed",
            "dmesg -T | tail -30",
            "du -h --max-depth=2 / 2>/dev/null | sort -rh | head -20",
            "df -i",
            "ls -l /proc/[0-9]*/fd 2>/dev/null | grep -F '(deleted)' | head -20",
            // ctr 的 -n 排在子命令之前也要识别
            "ctr -n k8s.io images ls",
        ];
        for cmd in diag {
            assert_eq!(c(cmd), AdhocClass::ReadOnly, "should be readonly: {cmd}");
        }
    }

    // review P1 #2：命令替换 / 反引号 / 进程替换 / 单个 & 都不能绕过只读白名单
    #[test]
    fn substitutions_and_background_are_not_bypass() {
        assert_eq!(c("echo $(touch /tmp/x)"), AdhocClass::Write);
        assert_eq!(c("echo `touch /tmp/x`"), AdhocClass::Write);
        assert_eq!(c("cat <(touch /tmp/x)"), AdhocClass::Write);
        assert_eq!(c("df -h & touch /tmp/x"), AdhocClass::Write);
        assert_eq!(c("sleep 1 & touch /tmp/x"), AdhocClass::Write);
        assert_eq!(c("echo $(df -h)"), AdhocClass::ReadOnly);
        assert_eq!(c("df -h & df -i"), AdhocClass::ReadOnly);
    }

    // review P1 #2：apt-get 的 -s 必须按词判定；sed 选项/脚本复核
    #[test]
    fn apt_and_sed_token_level_checks() {
        assert_eq!(c("apt-get remove -y openssh-server"), AdhocClass::Write);
        assert_eq!(c("apt-get install -y python3-setuptools"), AdhocClass::Write);
        assert_eq!(c("apt-get -s install nginx"), AdhocClass::ReadOnly);
        assert_eq!(c("sed -ni 's/a/b/' /etc/hosts"), AdhocClass::Write);
        assert_eq!(c("sed -n 'e touch /tmp/x'"), AdhocClass::Write);
        assert_eq!(c("sed -n 's/a/b/e' /etc/hosts"), AdhocClass::Write);
        assert_eq!(c("sed -n 's/a/b/w /tmp/out' /etc/hosts"), AdhocClass::Write);
        assert_eq!(c("sed -n '1,10p' /etc/os-release"), AdhocClass::ReadOnly);
        assert_eq!(c("sed -n '/error/p' /var/log/syslog"), AdhocClass::ReadOnly);
    }

    // review P1 #2：没做子命令复核的白名单命令
    #[test]
    fn whitelisted_commands_with_write_forms() {
        assert_eq!(c("mount -o remount,rw /"), AdhocClass::Write);
        assert_eq!(c("mount /dev/sdb1 /mnt"), AdhocClass::Write);
        assert_eq!(c("mount"), AdhocClass::ReadOnly);
        assert_eq!(c("mount -t ext4"), AdhocClass::ReadOnly);
        assert_eq!(c("hostnamectl set-hostname x"), AdhocClass::Write);
        assert_eq!(c("hostnamectl status"), AdhocClass::ReadOnly);
        assert_eq!(c("hostname x"), AdhocClass::Write);
        assert_eq!(c("hostname -f"), AdhocClass::ReadOnly);
        assert_eq!(c("timedatectl set-ntp false"), AdhocClass::Write);
        assert_eq!(c("timedatectl"), AdhocClass::ReadOnly);
        assert_eq!(c("date -s '2027-01-01'"), AdhocClass::Write);
        assert_eq!(c("date +%Y%m%d"), AdhocClass::ReadOnly);
        assert_eq!(c("resolvectl dns eth0 1.1.1.1"), AdhocClass::Write);
        assert_eq!(c("resolvectl dns eth0"), AdhocClass::ReadOnly);
        assert_eq!(c("journalctl --vacuum-time=1s"), AdhocClass::Write);
        assert_eq!(c("journalctl --rotate"), AdhocClass::Write);
        assert_eq!(c("dmesg -C"), AdhocClass::Write);
        assert_eq!(c("dmesg -T"), AdhocClass::ReadOnly);
        assert_eq!(c("find /tmp -name x -fprint0 /tmp/out"), AdhocClass::Write);
        assert_eq!(c("find /tmp -name x -fls /tmp/out"), AdhocClass::Write);
        assert_eq!(c("rpm --eval '%{_arch}'"), AdhocClass::Write);
        assert_eq!(c("rpm -qa"), AdhocClass::ReadOnly);
        assert_eq!(c("rpm -qip pkg"), AdhocClass::ReadOnly);
        assert_eq!(c("rpm -q --queryformat='%{name}-%{version}\\n' bash"), AdhocClass::ReadOnly);
    }

    #[test]
    fn write_commands_are_not_whitelisted() {
        assert_eq!(c("cat > /etc/motd"), AdhocClass::Write);
        assert_eq!(c("echo x >> /etc/fstab"), AdhocClass::Write);
        assert_eq!(c("touch /tmp/x"), AdhocClass::Write);
        assert_eq!(c("systemctl restart containerd"), AdhocClass::Write);
        assert_eq!(c("kubectl scale deploy x --replicas=2"), AdhocClass::Write);
        assert_eq!(c("apt-get install -y htop"), AdhocClass::Write);
        assert_eq!(c("find /tmp -name core -delete"), AdhocClass::Write);
        assert_eq!(c("sed -i 's/a/b/' /etc/hosts"), AdhocClass::Write);
        assert_eq!(c("ip addr add 10.0.0.1/24 dev eth0"), AdhocClass::Write);
        assert_eq!(c("df -h; touch /tmp/x"), AdhocClass::Write);
        assert_eq!(c("cat list | xargs rm"), AdhocClass::Write); // xargs 不在白名单
        assert_eq!(c("awk 'BEGIN{system(\"touch /tmp/x\")}'"), AdhocClass::Write);
        assert_eq!(c("top"), AdhocClass::Write); // 交互式会挂住 SSH 作业
        // 剥 env 前缀后照常分级
        assert_eq!(c("env NO_PROXY=1 kubectl get nodes"), AdhocClass::ReadOnly);
        assert_eq!(c("env EDITOR=vim crontab -e"), AdhocClass::Write);
        // 丢弃/合流重定向不算写
        assert_eq!(c("kubectl get nodes 2>&1"), AdhocClass::ReadOnly);
        assert_eq!(c("ss -tlnp >/dev/null"), AdhocClass::ReadOnly);
        assert_eq!(c("ss -tlnp 2>/tmp/err"), AdhocClass::Write);
    }

    #[test]
    fn dangerous_even_with_allow_write() {
        assert_eq!(c("reboot"), AdhocClass::Dangerous);
        assert_eq!(c("shutdown -h now"), AdhocClass::Dangerous);
        assert_eq!(c("kubeadm reset -f"), AdhocClass::Dangerous);
        assert_eq!(c("etcdctl snapshot restore --data-dir /x"), AdhocClass::Dangerous);
        assert_eq!(c("etcdutl snapshot restore /x"), AdhocClass::Dangerous);
        assert_eq!(c("rm -rf /"), AdhocClass::Dangerous);
        assert_eq!(c("dd if=/dev/zero of=/dev/sda"), AdhocClass::Dangerous);
        assert_eq!(c("iptables -F"), AdhocClass::Dangerous);
        assert_eq!(c("ip link set eth0 down"), AdhocClass::Dangerous);
        assert_eq!(c("kubectl delete ns demo"), AdhocClass::Dangerous);
        assert_eq!(c("kubectl delete --all pods"), AdhocClass::Dangerous);
        assert_eq!(c("df -h; rm -rf /tmp/x"), AdhocClass::Dangerous);
        // 高危判定优先于白名单：整串扫到就拦
        assert_eq!(c("cat /etc/hosts && reboot"), AdhocClass::Dangerous);
    }

    // 复核二轮 P2：awk system 空格 / awk -f / sed \c 地址 / mount -a
    #[test]
    fn residual_bypass_forms_are_write() {
        assert_eq!(c("awk 'BEGIN{system (\"touch /tmp/x\")}'"), AdhocClass::Write);
        assert_eq!(c("awk 'BEGIN{foo=1; system (x)}'"), AdhocClass::Write);
        assert_eq!(c("awk -f /tmp/prog.awk"), AdhocClass::Write);
        assert_eq!(c("awk -F: '{print $1}' /etc/passwd"), AdhocClass::ReadOnly);
        assert_eq!(c("sed -n '\\_root_e id' /etc/passwd"), AdhocClass::Write);
        assert_eq!(c("mount -a"), AdhocClass::Write);
        assert_eq!(c("mount --all"), AdhocClass::Write);
    }

    // 复核二轮 P3：高危清单的路径/引号写法 + 新漏项
    #[test]
    fn dangerous_path_quoted_and_more_forms() {
        assert_eq!(c("/bin/rm -r /tmp/x"), AdhocClass::Dangerous);
        assert_eq!(c("\"rm\" -r /tmp/x"), AdhocClass::Dangerous);
        assert_eq!(c("/bin/dd of=/dev/sdb"), AdhocClass::Dangerous);
        assert_eq!(c("virsh destroy vm1"), AdhocClass::Dangerous);
        assert_eq!(c("virsh snapshot-delete vm1 snap"), AdhocClass::Dangerous);
        assert_eq!(c("systemctl suspend"), AdhocClass::Dangerous);
        assert_eq!(c("systemctl isolate rescue.target"), AdhocClass::Dangerous);
        assert_eq!(c("kexec -e"), AdhocClass::Dangerous);
        assert_eq!(c("nmcli con down eth0"), AdhocClass::Dangerous);
        assert_eq!(c("nmcli dev disconnect eth0"), AdhocClass::Dangerous);
        assert_eq!(c("ip route flush cache"), AdhocClass::Dangerous);
        assert_eq!(c("ip route replace default via 10.0.0.1"), AdhocClass::Dangerous);
        assert_eq!(c("X=1 reboot"), AdhocClass::Dangerous);
        assert_eq!(c("echo $(reboot)"), AdhocClass::Dangerous);
    }

    // 复核三轮 P1：前缀命令/选项插在危险命令前不降级（sudo -u root reboot / time reboot / xargs reboot）
    #[test]
    fn high_risk_with_prefixes_and_options_stays_dangerous() {
        for cmd in [
            "sudo -u root reboot",
            "systemctl --no-pager reboot",
            "systemctl -H root@h reboot",
            "\"sudo\" reboot",
            "r\\eboot",
            "command reboot",
            "exec reboot",
            "time reboot",
            "nohup reboot",
            "echo hi | xargs reboot",
            "systemctl --no-pager stop sshd",
            "ip -n ns route del default",
            "kubectl --namespace default delete pod web",
            "sudo -u root shutdown -h now",
        ] {
            assert_eq!(c(cmd), AdhocClass::Dangerous, "应判高危: {cmd}");
        }
        // 只读命令参数位置仍豁免（不能被词级兜底误伤）
        assert_eq!(c("sudo -u root grep reboot /var/log/syslog"), AdhocClass::ReadOnly);
        assert_eq!(c("journalctl -u reboot --no-pager"), AdhocClass::ReadOnly);
        assert_eq!(c("sed 's/reboot //' /tmp/boot.conf"), AdhocClass::ReadOnly);
        assert_eq!(c("echo reboot"), AdhocClass::ReadOnly);
    }

    // 复核四轮 P2：非单词高危（rm -r / dd of=）同样按词级兜底，前缀/引号/嵌套 shell 不降级
    #[test]
    fn non_word_high_risk_with_prefixes_stays_dangerous() {
        for cmd in [
            "echo hi | xargs rm -rf",
            "command rm -rf /tmp/x",
            "exec rm -rf /tmp/x",
            "\"sudo\" rm -rf /tmp/x",
            "echo hi | xargs dd of=/dev/sdb",
            "command dd if=/dev/zero of=/dev/sdb",
            "bash -c \"sudo -u root reboot\"",
            "sh -c 'rm -rf /tmp/x'",
        ] {
            assert_eq!(c(cmd), AdhocClass::Dangerous, "应判高危: {cmd}");
        }
    }

    // 复核五轮 P2：`--opt=/path` 形式的选项值里带 /，归一化取 basename 后不再是「选项」，
    // 多词模式遇到它就放弃——kubectl/systemctl 整段豁免了词级兜底，多词模式是唯一防线。
    // `--kubeconfig=/path` 是 kubectl 的常见写法，不能因为和 `--kubeconfig /path` 写法不同就降级
    #[test]
    fn long_option_with_path_value_keeps_multi_word_pattern() {
        for cmd in [
            "kubectl --kubeconfig=/k/config delete ns x",
            "kubectl --server=https://x delete ns x",
            "kubectl --context=/ctx/prod delete pods --all",
            "systemctl --root=/mnt stop nginx",
            "systemctl --host=root@h reboot",
            "virsh --connect=qemu:///system destroy vm1",
            "sudo --chdir=/tmp reboot",
        ] {
            assert_eq!(c(cmd), AdhocClass::Dangerous, "应判高危: {cmd}");
        }
        // 写法分开的对照（本来就该是 Dangerous，锁住不退化）
        for cmd in [
            "kubectl --kubeconfig /k/config delete ns x",
            "systemctl --root /mnt stop nginx",
        ] {
            assert_eq!(c(cmd), AdhocClass::Dangerous, "应判高危: {cmd}");
        }
        // 只读子命令不受影响：选项值里的路径不是子命令
        for cmd in [
            "kubectl --kubeconfig=/k/config get nodes",
            "kubectl --kubeconfig=/k/config get pods -n shutdown",
            "systemctl --root=/mnt status nginx",
        ] {
            assert_eq!(c(cmd), AdhocClass::ReadOnly, "应为只读: {cmd}");
        }
    }

    // 复核四轮 P3：词级兜底不误伤日常查询（查询/子命令复核类命令整段豁免）
    #[test]
    fn query_commands_not_misjudged_dangerous() {
        for cmd in [
            "kubectl get pods -n shutdown",
            "kubectl get deploy reboot",
            "virsh dominfo shutdown",
            "dnf info parted",
            "rpm -q parted",
            "dpkg -l parted",
            "apt-cache policy parted",
            "which shutdown",
            "type reboot",
            "find / -name 'reboot*'",
            "ls /usr/sbin/mkfs*",
            "systemctl status reboot",
        ] {
            assert!(c(cmd) != AdhocClass::Dangerous, "不应判高危: {cmd}");
        }
        // 带子命令复核的只读查询仍是 ReadOnly
        for cmd in [
            "kubectl get pods -n shutdown",
            "virsh dominfo shutdown",
            "dnf info parted",
            "rpm -q parted",
            "dpkg -l parted",
            "apt-cache policy parted",
            "find / -name 'reboot*'",
            "ls /usr/sbin/mkfs*",
            "systemctl status reboot",
        ] {
            assert_eq!(c(cmd), AdhocClass::ReadOnly, "应为只读: {cmd}");
        }
    }

    // 复核五轮：`--opt=/path` 选项词保留整词不取 basename——不拆出假高危词，也不破坏多词模式匹配
    #[test]
    fn option_with_equals_path_is_not_basenamed() {
        // 选项里的 /path 不取 basename：--root=/sbin/reboot 不会变成词 "reboot" 被词级兜底误判
        assert_ne!(c("systemd-analyze cat-config --root=/sbin/reboot"), AdhocClass::Dangerous);
        assert_ne!(c("vim --dir=/sbin/reboot"), AdhocClass::Dangerous);
        // 带 = 的选项不吞后续词，子命令靠后仍命中多词高危模式
        assert_eq!(c("ip --netns=/var/run/netns/x route del default"), AdhocClass::Dangerous);
    }

    // 复核二轮 P3：守卫误拦（前置赋值 / 算术展开 / 引号里的 > 与 reboot/shutdown）
    #[test]
    fn false_positive_forms_are_readonly() {
        assert_eq!(c("X=1 cat /etc/os-release"), AdhocClass::ReadOnly);
        assert_eq!(c("LC_ALL=C dpkg -l | head"), AdhocClass::ReadOnly);
        assert_eq!(c("echo $((1+1))"), AdhocClass::ReadOnly);
        assert_eq!(c("ps aux | awk '$3 > 10'"), AdhocClass::ReadOnly);
        assert_eq!(c("grep '=>' Makefile"), AdhocClass::ReadOnly);
        assert_eq!(c("grep reboot /var/log/syslog"), AdhocClass::ReadOnly);
        assert_eq!(c("grep 'shutdown' /var/log/messages"), AdhocClass::ReadOnly);
        assert_eq!(c("echo reboot"), AdhocClass::ReadOnly);
        assert_eq!(c("grep 'rm -rf' /var/log/syslog"), AdhocClass::ReadOnly);
    }

    // review P2 #5：旗标换序、etcdutl、virsh undefine、集群级/断管理面/存储类漏项
    #[test]
    fn dangerous_list_covers_review_gaps() {
        // 旗标换序
        assert_eq!(c("rm -vrf /tmp/x"), AdhocClass::Dangerous);
        assert_eq!(c("rm -f -r /tmp/x"), AdhocClass::Dangerous);
        assert_eq!(c("dd of=/dev/sdb if=/dev/zero"), AdhocClass::Dangerous);
        assert_eq!(c("virsh undefine vm1 --remove-all-storage"), AdhocClass::Dangerous);
        // 集群级
        assert_eq!(c("etcdctl del --prefix /registry"), AdhocClass::Dangerous);
        assert_eq!(c("kubectl delete deployments --all"), AdhocClass::Dangerous);
        assert_eq!(c("kubectl delete -f app.yaml"), AdhocClass::Dangerous);
        assert_eq!(c("kubectl drain node1 --force"), AdhocClass::Dangerous);
        assert_eq!(c("kubectl delete pod x"), AdhocClass::Dangerous);
        // 断管理面
        assert_eq!(c("systemctl stop sshd"), AdhocClass::Dangerous);
        assert_eq!(c("systemctl disable --now sshd"), AdhocClass::Dangerous);
        assert_eq!(c("systemctl rescue"), AdhocClass::Dangerous);
        assert_eq!(c("nmcli networking off"), AdhocClass::Dangerous);
        assert_eq!(c("ip route del default"), AdhocClass::Dangerous);
        assert_eq!(c("ifdown eth0"), AdhocClass::Dangerous);
        assert_eq!(c("iptables -P INPUT DROP"), AdhocClass::Dangerous);
        assert_eq!(c("nft delete table inet filter"), AdhocClass::Dangerous);
        // 存储
        assert_eq!(c("blkdiscard /dev/sdb"), AdhocClass::Dangerous);
        assert_eq!(c("shred -u /etc/passwd"), AdhocClass::Dangerous);
        assert_eq!(c("parted /dev/sdb rm 1"), AdhocClass::Dangerous);
        assert_eq!(c("lvremove -f vg/lv"), AdhocClass::Dangerous);
        assert_eq!(c("userdel -r ghost"), AdhocClass::Dangerous);
    }
}
