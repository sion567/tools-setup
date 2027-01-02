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

/// 高危命令特征（整串小写后扫描）：重启/断电、清盘、集群销毁、
/// 防火墙清空、批量删除、断管理面、存储销毁。命中即 Dangerous——这条通道是 root，宁可误拦。
const DANGEROUS: &[&str] = &[
    // 重启 / 断电
    "shutdown", "poweroff", "halt", "reboot", "init 0", "init 6",
    // 清盘 / 批量删文件
    "mkfs", "wipefs", "dd if=", "rm -rf", "rm -fr", "blkdiscard", "shred", "parted",
    "lvremove", "userdel",
    // 集群与数据面
    "kubeadm reset", "etcdctl snapshot restore", "etcdctl del", "etcdutl snapshot restore",
    "kubectl delete", "kubectl drain", "virsh undefine",
    // 网络 / 防火墙 / 管理面
    "iptables -f", "iptables --flush", "iptables -p input", "iptables -p forward",
    "iptables -p output", "nft flush", "nft delete", "ip addr flush", "ip link set",
    "ip link del", "ip route del", "ifdown", "nmcli networking off", "nmcli networking disable",
    "nmcli radio",
    // 服务/主机级操作（断管理面动作）
    "systemctl stop", "systemctl disable", "systemctl mask", "systemctl rescue",
    "systemctl emergency", "systemctl halt", "systemctl poweroff",
];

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
fn has_file_redirect(seg: &str) -> bool {
    let b: Vec<char> = seg.chars().collect();
    let mut i = 0;
    while i < b.len() {
        if b[i] == '>' {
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
        // awk 的 system() 能执行任意命令
        "awk" => !lower.contains("system("),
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

/// 把命令切成段：`;` `&&` `||` `|` `&` 与换行都是分隔（`>&`、`&>` 属重定向，不切）
fn segments(cmd: &str) -> Vec<String> {
    let mut out = Vec::new();
    let mut cur = String::new();
    let mut chars = cmd.chars().peekable();
    while let Some(c) = chars.next() {
        match c {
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

/// 剥掉一段开头的 `sudo` / `env VAR=...` 前缀，返回主干
fn strip_prefix(seg: &str) -> String {
    let mut s = seg.trim().to_string();
    loop {
        let lower = s.to_lowercase();
        if let Some(rest) = lower.strip_prefix("sudo") {
            if rest.starts_with(' ') || rest.is_empty() {
                s = s["sudo".len()..].trim_start().to_string();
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
        return s;
    }
}

/// 高危判定：整串特征扫描 + 旗标换序形态（rm 递归、dd of=）按段分词判定
fn is_dangerous(cmd: &str) -> bool {
    let lower_all = cmd.to_lowercase();
    if DANGEROUS.iter().any(|p| lower_all.contains(p)) {
        return true;
    }
    for seg in segments(cmd) {
        let seg = strip_prefix(&seg);
        let toks: Vec<&str> = seg.split_whitespace().collect();
        if toks.is_empty() {
            continue;
        }
        let head = toks[0].trim_start_matches('(').to_lowercase();
        if head == "rm" {
            // rm 带递归旗标（-r/-R/--recursive，可合并在短旗标簇里如 -vrf）即高危
            if toks[1..].iter().any(|t| {
                let l = t.to_lowercase();
                l == "--recursive"
                    || (l.starts_with('-') && !l.starts_with("--") && l[1..].contains('r'))
            }) {
                return true;
            }
        }
        if head == "dd" && toks[1..].iter().any(|t| t.starts_with("of=")) {
            return true;
        }
    }
    false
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
