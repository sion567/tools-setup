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
//! 白名单按「段首命令」判断：命令先按 `;` `&&` `||` `|` 换行切段，每段剥掉
//! `sudo` / `env VAR=...` 前缀后取第一个词查表；表内的命令再做参数级复核
//! （`find -delete`、`sed -i`、`ip addr add` 这类“白名单命令的写用法”不算只读）。
//! 已知绕过面：awk/sed 的代码注入、quoted 字符串里的伪装词——兜底是高危清单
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
/// 防火墙清空、批量删除。命中即 Dangerous——这条通道是 root，宁可误拦。
const DANGEROUS: &[&str] = &[
    // 重启 / 断电
    "shutdown", "poweroff", "halt", "reboot", "init 0", "init 6",
    // 清盘 / 批量删文件
    "mkfs", "wipefs", "dd if=", "rm -rf", "rm -fr",
    // 集群与数据面
    "kubeadm reset", "etcdctl snapshot restore", "kubectl delete ns",
    "kubectl delete namespace", "kubectl delete --all",
    // 网络 / 防火墙
    "iptables -f", "iptables --flush", "nft flush", "ip addr flush",
    "ip link set", "ip link del",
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
    // 文本处理（awk 的 system( 复核）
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

/// 单段命令是否只读。`seg` 已剥掉 sudo/env 前缀。
fn is_readonly_seg(seg: &str) -> bool {
    let seg = seg.trim();
    if seg.is_empty() {
        return true; // 空段（连续分隔符）不算违规
    }
    let head = seg.split_whitespace().next().unwrap_or("");
    let head = head.trim_start_matches('(');
    // 重定向就是写：`cat > /etc/motd` 的段首仍是 cat，必须整段拦下
    // （引号里的 > 会被误拦归 Write——默认拦截宁可保守）
    if seg.contains('>') {
        return false;
    }
    if !READONLY_CMDS.contains(&head) {
        return false;
    }
    let lower = seg.to_lowercase();
    let rest = rest_after(seg, head);
    match head {
        // find 的 -delete/-exec 是写动作
        "find" => !lower.contains("-delete") && !lower.contains("-exec") && !lower.contains("-ok"),
        // sed 只放行 -n 打印（-i 是原地改写）
        "sed" => seg.contains("-n"),
        // awk 的 system() 能执行任意命令
        "awk" => !lower.contains("system("),
        // ip 只放行显示类子命令；按词看第二个词是不是写动词（" addr" 也含 " add"，
        // 用 contains 会把 ip -br addr 误杀，这里必须分词）
        "ip" => {
            let toks: Vec<&str> = rest.split_whitespace().collect();
            let Some(np) = toks.iter().position(|t| !t.starts_with('-')) else { return true };
            let noun = toks[np];
            if !["a", "addr", "address", "route", "link"].contains(&noun) {
                return false;
            }
            let verb = toks.get(np + 1).copied().unwrap_or("");
            if verb.is_empty() {
                return true; // "ip addr" / "ip route" 本身就是显示
            }
            match noun {
                "link" => verb == "show" || verb == "list",
                _ => !["add", "del", "delete", "replace", "change", "flush", "set", "unset"]
                    .contains(&verb),
            }
        }
        // systemctl / kubectl / 容器运行时：按子命令白名单
        "systemctl" => ["status", "is-active", "is-enabled", "is-failed", "list-units",
            "list-timers", "list-sockets", "show", "cat", "help"]
            .iter().any(|c| rest.starts_with(c)),
        "kubectl" => ["get", "describe", "logs", "top", "version", "cluster-info",
            "config view", "config current-context", "api-resources", "explain"]
            .iter().any(|c| rest.starts_with(c)),
        "crictl" => ["ps", "pods", "images", "info", "version", "stats", "inspect"]
            .iter().any(|c| rest.starts_with(c)),
        "docker" => ["ps", "images", "logs", "inspect", "stats", "version", "info", "top"]
            .iter().any(|c| rest.starts_with(c)),
        "ctr" => ["containers", "images", "version", "plugins", "info", "snapshots", "tasks"]
            .iter().any(|c| rest.starts_with(c)),
        "nerdctl" => ["ps", "images", "logs", "inspect", "version", "info"]
            .iter().any(|c| rest.starts_with(c)),
        "virsh" => ["list", "dominfo", "domstate", "domiflist", "domblklist", "snapshot-list",
            "domid", "domuuid", "pool-list", "net-list"]
            .iter().any(|c| rest.starts_with(c)),
        "rpm" => lower.contains("-q"),
        "dpkg" => ["-l", "-s", "-p", "--list", "--status", "--print-architecture"]
            .iter().any(|c| rest.starts_with(c)),
        // apt 系只有查询形态放行（apt-get -s 模拟、apt-cache、apt list --installed）
        "apt-cache" => true,
        "apt-get" => lower.contains("-s") || lower.contains("--simulate"),
        "apt" => lower.contains("list") && lower.contains("--installed"),
        "dnf" | "yum" => ["list", "info", "repoquery", "search", "check-update", "deplist",
            "provides"]
            .iter().any(|c| rest.starts_with(c)),
        // top 不带 -b 会进交互界面挂住 SSH 作业
        "top" => lower.contains("-b") || lower.contains("-n"),
        // command 只放行 -v
        "command" => rest.starts_with("-v"),
        // 其余白名单命令天然只读
        _ => true,
    }
}

/// 把命令切成段：`;` `&&` `||` `|` 与换行都是分隔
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
                } else {
                    cur.push(c);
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

/// 命令分级主入口
pub(crate) fn classify(cmd: &str) -> AdhocClass {
    let lower_all = cmd.to_lowercase();
    if DANGEROUS.iter().any(|p| lower_all.contains(p)) {
        return AdhocClass::Dangerous;
    }
    if segments(cmd).into_iter().all(|seg| is_readonly_seg(&strip_prefix(&seg))) {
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

    #[test]
    fn write_commands_are_not_whitelisted() {
        assert_eq!(c("cat > /etc/motd"), AdhocClass::Write);
        assert_eq!(c("touch /tmp/x"), AdhocClass::Write);
        assert_eq!(c("systemctl restart containerd"), AdhocClass::Write);
        assert_eq!(c("kubectl scale deploy x --replicas=2"), AdhocClass::Write);
        assert_eq!(c("kubectl delete pod x"), AdhocClass::Write);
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
    }

    #[test]
    fn dangerous_even_with_allow_write() {
        assert_eq!(c("reboot"), AdhocClass::Dangerous);
        assert_eq!(c("shutdown -h now"), AdhocClass::Dangerous);
        assert_eq!(c("kubeadm reset -f"), AdhocClass::Dangerous);
        assert_eq!(c("etcdctl snapshot restore --data-dir /x"), AdhocClass::Dangerous);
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
}
