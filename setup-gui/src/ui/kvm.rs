//! KVM 管理页（任意发行版的 KVM 宿主机）。
//!
//! 除脚本封装的动作外，本页内置「虚拟机清单」：跑宿主机上的 kvm-setup.sh inventory
//! （脚本随作业上传），按 ---VMINV--- / ---STORAGE--- / ---BRIDGES--- 切段解析出
//! 名称|状态|IP|MAC|磁盘，外加宿主存储余量一行、网桥列表（创建虚拟机的网络下拉据此
//! 置灰未创建的桥）；行按钮下发启动/重启/关机/控制台/快照/克隆/删除（删除走红色确认、
//! 始终直接删；要快照请在「永久删除 VM」卡片勾选）。串行控制台 = virsh console
//! 经既有 PTY 作业系统（任务历史/取消白送）。

use crate::app::App;
use std::collections::BTreeMap;

#[derive(Default)]
pub struct KvmState {
    pub machine_sel: String,
    /// machine_id -> 虚拟机清单
    pub inventory: BTreeMap<String, Vec<VmInfo>>,
    /// machine_id -> 清单最近一次拉取时间（unix 秒；侧栏树懒刷新用）
    pub inventory_at: BTreeMap<String, i64>,
    /// machine_id -> 宿主镜像目录存储行（df -h）
    pub storage: BTreeMap<String, String>,
    /// machine_id -> 探测到的网桥名（清单刷新时顺带 sysfs 探测；创建虚拟机的
    /// 网络下拉据此判断 br0 是否已创建）。无此条目 = 未探测过，下拉回退静态选项
    pub bridges: BTreeMap<String, Vec<String>>,
    pub inventory_loading: bool,
    /// 侧栏机器树里展开的宿主机（machine_id）
    pub tree_expanded: std::collections::BTreeSet<String>,
    /// 串行控制台会话（同一时间一个）
    pub console: Option<ConsoleSession>,
    /// 克隆对话框（machine_id, 源 VM, 目标名草稿）
    pub clone_dlg: Option<CloneDialog>,
    /// 给 VM 记录登录凭据并登记为装机目标
    pub cred_dlg: Option<CredDialog>,
    /// 宿主机活性探测在途的 machine_id（「重测」触发，防止叠加下发）
    pub host_probing: std::collections::BTreeSet<String>,
    /// machine_id -> 最近一轮探测失败原因（SSH 不可达等）；下拉据此临时移出该机
    pub probe_failed: BTreeMap<String, String>,
}

/// “记录凭据”对话框：为命令行创建的 VM 登记账号密码，按 IP 建/复用装机目标 Machine
#[derive(Clone, Debug)]
pub struct CredDialog {
    pub host_machine_id: String,
    pub vm_name: String,
    /// VM 的 IP（可能带 /24 掩码，保存时取纯 IP）
    pub vm_ip: String,
    pub username: String,
    pub password: String,
    pub is_root: bool,
    /// 密码框是否显示明文。必须随对话框持久化：egui 每帧重绘，
    /// 只放局部变量会被下一帧重置为 false，导致「显示」勾了没反应。
    pub show_pass: bool,
}

/// 取纯 IP（去掉 CIDR 掩码），用于 SSH 连接与按 IP 去重
pub(crate) fn plain_ip(ip: &str) -> &str {
    ip.split('/').next().unwrap_or(ip).trim()
}

#[derive(Clone, Debug)]
pub struct VmInfo {
    pub name: String,
    pub state: String,
    pub ip: String,
    pub mac: String,
    /// 磁盘占用（libvirt 报告的各块硬盘文件大小之和，如 2.4G；N/A = 没找到磁盘文件）
    pub disk: String,
}

/// 串行控制台会话（virsh console 经 PTY）
pub struct ConsoleSession {
    #[allow(dead_code)] // 会话归属（控制台关闭时按机器推送提示等后续功能用）
    pub machine_id: String,
    pub machine_name: String,
    pub vm: String,
    pub job_id: u64,
    /// 连续终端缓冲（保留 ANSI，渲染端解释颜色）
    pub term: crate::app::TermBuf,
    pub input: String,
    /// 登录密码输入掩码（串口登录输密码时打开，避免明文留在输入框）
    pub pwd_mode: bool,
    /// 本地回显：把发送的内容显示在终端区（VM 侧串口常不回显，尤其 login 阶段）
    pub local_echo: bool,
    /// 自动登录状态机（用已存 VM 凭据在 login:/Password: 提示符处自动输入）
    pub auto_login: AutoLoginStage,
    pub cred_user: String,
    pub cred_pass: String,
    /// 跨 TCP 块拼接的提示符检测缓冲
    pub login_tail: String,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum AutoLoginStage {
    Off,
    WaitUser,
    WaitPass,
    Done,
}

impl ConsoleSession {
    /// 检测新到达的串口文本里的登录提示符，返回需要自动发送的 stdin 行，并推进状态。
    /// 只在 WaitUser/WaitPass 阶段生效；密码通过 send_stdin 直发，不经过 UI 回显，故不会显示明文。
    pub(crate) fn feed_login_probe(&mut self, text: &str) -> Vec<String> {
        if !matches!(self.auto_login, AutoLoginStage::WaitUser | AutoLoginStage::WaitPass) {
            return Vec::new();
        }
        let clean = crate::util::strip_ansi(text);
        self.login_tail.push_str(&clean);
        // 限长，防无限增长（提示符短，保留尾部即可）
        if self.login_tail.len() > 512 {
            let mut cut = self.login_tail.len() - 256;
            while cut < self.login_tail.len() && !self.login_tail.is_char_boundary(cut) {
                cut += 1;
            }
            self.login_tail = self.login_tail[cut..].to_string();
        }
        let lower = self.login_tail.to_ascii_lowercase();
        let mut out = Vec::new();
        match self.auto_login {
            AutoLoginStage::WaitUser if lower.contains("login:") => {
                out.push(format!("{}\n", self.cred_user));
                self.auto_login = AutoLoginStage::WaitPass;
                self.login_tail.clear();
            }
            AutoLoginStage::WaitPass if lower.contains("password:") => {
                out.push(format!("{}\n", self.cred_pass));
                self.auto_login = AutoLoginStage::Done;
                self.login_tail.clear();
            }
            _ => {}
        }
        out
    }

    /// 点「自动登录」时调用：写入凭据、先探测已显示的提示符（点按钮时 login: 可能
    /// 已经在屏幕尾部），返回 (要立即发送的行, 是否需要回车唤醒)。
    /// 需要唤醒的原因：连上一台早已开机的 VM 时串口屏幕是空的，getty 要收到回车
    /// 才会重印 login: 提示符——人接上串口也会先敲一下回车，这里替用户敲。
    pub(crate) fn start_auto_login(&mut self, user: String, pass: String, tail: &str) -> (Vec<String>, bool) {
        self.cred_user = user;
        self.cred_pass = pass;
        self.auto_login = AutoLoginStage::WaitUser;
        self.login_tail.clear();
        let lines = self.feed_login_probe(tail);
        // 没立即推进（还在等 login:）→ 需要发一个回车把提示符叫出来
        let nudge = self.auto_login == AutoLoginStage::WaitUser;
        (lines, nudge)
    }
}

/// 从创建记录里取该 VM 当时用的账号密码（宿主机 machine_id + VM 名）。
/// 已按 IP 登记过的 Machine 优先级更高，沿用用户后来手工改过的凭据。
pub(crate) fn find_created_cred(
    state: &crate::model::AppState,
    host_machine_id: &str,
    vm_name: &str,
) -> Option<(String, String)> {
    state
        .vm_created_creds
        .iter()
        .find(|c| c.host_machine_id == host_machine_id && c.vm_name == vm_name)
        .map(|c| (c.username.clone(), c.password.clone()))
        .filter(|(_, pass)| !pass.is_empty())
}

/// 从宿主机 + VM 名找到已存的 VM 登录凭据（按 VM 纯 IP 匹配 Machine）
fn find_vm_cred(
    state: &crate::model::AppState,
    inventory: &BTreeMap<String, Vec<VmInfo>>,
    host_machine_id: &str,
    vm_name: &str,
) -> Option<(String, String)> {
    let ip = inventory
        .get(host_machine_id)?
        .iter()
        .find(|v| v.name == vm_name)
        .map(|v| plain_ip(&v.ip).to_string())?;
    let m = state
        .machines
        .iter()
        .find(|m| plain_ip(&m.host) == ip)?;
    let pass = m.login_password()?.to_string();
    if pass.is_empty() {
        return None;
    }
    Some((m.username.clone(), pass))
}

/// 「自动登录」的凭据解析：已登记装机目标（IP 匹配 Machine，用户可能改过密码）优先，
/// 创建时记录的凭据（vm_created_creds）兜底——VM 还没拿到 IP / 没登记时也能用
/// （比如刚建好的 cloud VM）。与「记录凭据」对话框的预填同口径。
fn login_cred_for_vm(
    state: &crate::model::AppState,
    inventory: &BTreeMap<String, Vec<VmInfo>>,
    host_machine_id: &str,
    vm_name: &str,
) -> Option<(String, String)> {
    find_vm_cred(state, inventory, host_machine_id, vm_name)
        .or_else(|| find_created_cred(state, host_machine_id, vm_name))
}

pub struct CloneDialog {
    pub machine_id: String,
    pub vm: String,
    pub dst: String,
}

/// 清单输出里的段标记，与 kvm-setup.sh 的 inventory 子命令对应（改动需两边同步）
pub const INV_BEGIN: &str = "---VMINV---";
pub const BRIDGES_BEGIN: &str = "---BRIDGES---";
/// oslist 末尾的短 ID 块（每行一个 os-variant）
pub const OSIDS_BEGIN: &str = "---OSIDS---";
/// 收尾标记：清单与 oslist 都以它结束
pub const SECTIONS_END: &str = "---END---";

/// 清单刷新跑的命令：宿主机上的 kvm-setup.sh inventory。
/// 清单逻辑放在脚本里——能用桩做单元测试（scripts/__tests__/kvm-setup.bats），
/// 没有 GUI 时在 SSH 里也能手敲；GUI 只负责切段解析。脚本随作业上传，与普通步骤同一机制
pub fn inventory_command() -> String {
    format!(
        "bash {} inventory",
        crate::scripts::remote_path("kvm-setup.sh")
    )
}

/// 清单输出是否完整：开头的清单段标记与收尾标记都要在。
/// 缺开头 = 命令根本没跑成（脚本上传/执行失败）；缺收尾 = 输出被截断（SSH 半路断开）。
/// 两种情况都不是"没有 VM"，调用方不能拿它覆盖缓存
pub fn inventory_complete(out: &str) -> Result<(), &'static str> {
    if !out.contains(INV_BEGIN) {
        return Err("清单命令没有返回结果（脚本上传或执行失败）");
    }
    if !out.contains(SECTIONS_END) {
        return Err("清单输出不完整（连接中断？）");
    }
    Ok(())
}

/// 清单为空是不是 virsh 自身故障导致的（vs 宿主机上确实 0 台 VM）。
/// do_inventory 在 virsh 缺失或 `virsh list` 失败时，会在 ---VMINV--- 之前打一行 [warn]；
/// 只有没有这类 warn 的空清单才代表「真没 VM」，可以覆盖缓存并同步 probe.vm_count
pub fn inventory_empty_due_to_error(out: &str) -> bool {
    out.contains("[warn] virsh not found") || out.contains("'virsh list' failed")
}

/// 每台 VM 一行 `名称|状态|IP|MAC|磁盘`，取 ---VMINV--- 与下一段标记之间的内容
pub fn parse_inventory(out: &str) -> Vec<VmInfo> {
    let body = out.split("---VMINV---").nth(1).unwrap_or("");
    let body = body.split("---STORAGE---").next().unwrap_or(body);
    let mut vms = Vec::new();
    for line in body.lines() {
        let t = line.trim();
        if t.is_empty() || t.contains("未识别") {
            continue;
        }
        let parts: Vec<&str> = t.split('|').collect();
        if parts.len() >= 2 && !parts[0].is_empty() {
            vms.push(VmInfo {
                name: parts[0].trim().to_string(),
                state: parts.get(1).map(|s| s.trim().to_string()).unwrap_or_default(),
                ip: parts.get(2).map(|s| s.trim().to_string()).unwrap_or_default(),
                mac: parts.get(3).map(|s| s.trim().to_string()).unwrap_or_default(),
                disk: parts.get(4).map(|s| s.trim().to_string()).unwrap_or_default(),
            });
        }
    }
    vms
}

/// 解析 ---STORAGE--- 后的 df 行（宿主镜像目录余量）
pub fn parse_storage(out: &str) -> String {
    let body = out.split("---STORAGE---").nth(1).unwrap_or("");
    body.lines()
        .map(str::trim)
        // 遇到下一个段标记（---BRIDGES---）即止：df 无输出时不至于把后续段内容当存储行
        .take_while(|l| !l.starts_with("---"))
        .find(|l| !l.is_empty())
        .unwrap_or("")
        .to_string()
}

/// 从 ---BRIDGES--- 段提取宿主机网桥名（创建虚拟机的网络下拉据此判断 br0 是否已创建）。
/// 返回空只表示"段内没有网桥"；"段缺失"（命令失败）由调用方用
/// 输出里是否含 ---BRIDGES--- 标记区分，二者语义不同：前者可置灰桥接项，后者保持静态选项。
/// 遇到下一个段标记（含收尾的 ---END---）即止
pub fn parse_bridges(out: &str) -> Vec<String> {
    let body = out.split(BRIDGES_BEGIN).nth(1).unwrap_or("");
    body.lines()
        .map(str::trim)
        .take_while(|l| !l.starts_with("---"))
        .filter(|l| !l.is_empty())
        .map(|l| l.to_string())
        .collect()
}

/// 像一个 os-variant 短 ID: 小写字母/数字开头，只含小写字母、数字与 . - _，不超过 32 字符
fn is_osvar_id(token: &str) -> bool {
    !token.is_empty()
        && token.len() <= 32
        && token.chars().next().is_some_and(|c| c.is_ascii_lowercase() || c.is_ascii_digit())
        && token
            .chars()
            .all(|c| c.is_ascii_lowercase() || c.is_ascii_digit() || c == '.' || c == '-' || c == '_')
}

/// 从 oslist 输出提取 os-variant 短 ID，供创建虚拟机的下拉候选。
/// 优先读脚本在末尾给的 ---OSIDS--- 块（kvm-setup.sh v1.17 起每行一个短 ID）；
/// 块缺失时（旧脚本、同名自定义脚本）退回按行猜，兼容三种输出：
/// * osinfo-query os 表格：`ubuntu24.04 | Ubuntu 24.04 LTS | 24.04`
/// * virt-install --osinfo list（4.x）：`ubuntu24.04, ubuntunoble`（id + 逗号分隔的别名）
/// * virt-install --os-variant list（2.x 旧版）：`ubuntu20.04 : Ubuntu 20.04`
///
/// 横幅/提示行（== 开头、(none matched)、Full list: 等）不含合法短 ID
/// （小写字母/数字 + .-_ 组合），按这个特征天然过滤，无需逐行枚举。
/// token 尾部的 `,`/`:` 顺手清掉：v1.17 的脚本对 4.x 别名格式会拖出 `ubuntu25.10,`
/// 这样的行，别让一个标点把整族系统挡在候选外
pub fn parse_os_variants(out: &str) -> Vec<String> {
    let mut ids: Vec<String> = Vec::new();
    let push = |ids: &mut Vec<String>, token: String| {
        if !ids.iter().any(|i| *i == token) {
            ids.push(token);
        }
    };
    if let Some(body) = out.split(OSIDS_BEGIN).nth(1) {
        let body = body.split(SECTIONS_END).next().unwrap_or(body);
        for line in body.lines() {
            let token = line.trim().trim_end_matches([',', ':']);
            if is_osvar_id(token) {
                push(&mut ids, token.to_string());
            }
        }
        return ids;
    }
    for line in out.lines() {
        // osinfo-query 表格取 | 前第一列；其余格式取行首 token
        let first = line.trim().split('|').next().unwrap_or("");
        let token = first.split_whitespace().next().unwrap_or("");
        let token = token.trim_end_matches([',', ':']);
        if is_osvar_id(token) {
            push(&mut ids, token.to_string());
        }
    }
    ids
}

/// 步骤参数的动态下拉候选（None = 没有候选，回退手输文本框）。
/// 返回 (值, 显示标签)：
/// * kvm-create 的 osvar：候选来自该宿主机「列出可用 os-variant」的解析结果
///   （kvm-oslist 完成时保存进 state.json，跨重启有效）
/// * kvm-bridge 的 iface：探测到的网卡（排除 lo），标签带 IP；探测过才给
pub(crate) fn param_dynamic_options(
    app: &App,
    machine_id: &str,
    step_id: &str,
    key: &str,
) -> Option<Vec<(String, String)>> {
    match (step_id, key) {
        ("kvm-create", "osvar") => app
            .state
            .kvm_os_variants
            .get(machine_id)
            .cloned()
            .filter(|v| !v.is_empty())
            .map(|v| v.into_iter().map(|x| (x.clone(), x)).collect()),
        ("kvm-bridge", "iface") => {
            let p = app.state.machine(machine_id)?.probe.as_ref()?;
            if p.nics.is_empty() {
                return None;
            }
            // 桥接回环没有意义：排除 lo；同一网卡多 IP 时去重，标签带首个 IP
            let mut opts: Vec<(String, String)> = Vec::new();
            for n in &p.nics {
                if n.iface == "lo" || opts.iter().any(|(v, _)| *v == n.iface) {
                    continue;
                }
                let label = if n.ipv4.is_empty() {
                    n.iface.clone()
                } else {
                    format!("{}（{}）", n.iface, n.ipv4)
                };
                opts.push((n.iface.clone(), label));
            }
            if opts.is_empty() { None } else { Some(opts) }
        }
        _ => None,
    }
}

/// 步骤 Select 参数的动态选项（值, 标签, 是否可选）。None = 未探测过，回退静态选项。
/// * kvm-create 的 net：点「刷新」清单后按本机网桥探测结果调整——
///   br0 不存在时桥接项置灰并在标签注明原因。选了也会被脚本拒绝
///   （kvm-setup.sh: bridge does not exist），与其让用户撞报错不如直接标出来
pub(crate) fn param_dynamic_select_options(
    app: &App,
    machine_id: &str,
    step_id: &str,
    key: &str,
    current: &str,
) -> Option<Vec<(String, String, bool)>> {
    match (step_id, key) {
        ("kvm-create", "net") => {
            let bridges = app.kvm.bridges.get(machine_id)?;
            let br0_ok = bridges.iter().any(|b| b == "br0");
            let bridge_label = if br0_ok {
                "桥接 br0".to_string()
            } else {
                "桥接 br0（未创建，需先执行「桥接网卡 → br0」）".to_string()
            };
            Some(vec![
                ("--bridge br0".to_string(), bridge_label, br0_ok),
                ("--nat".to_string(), "NAT".to_string(), true),
            ])
        }
        // K8s 大版本：设置页探测过的窗口缓存优先（无缓存 → None 回退静态内置清单）。
        // 语义见 steps/k8s_series.rs：安装与组件更新跟随同一窗口
        ("k8s" | "k8s-update", "series") => {
            let cache = app.state.k8s_series_cache.as_ref()?;
            let mut opts: Vec<(String, String, bool)> =
                crate::steps::k8s_series::window_options(&cache.series, &cache.patches)
                    .into_iter()
                    .map(|(v, l)| (v, l, true))
                    .collect();
            push_stale_series_option(&mut opts, current);
            Some(opts)
        }
        // 升级步骤保留「当前系列·补丁升级」首位；探测缓存只刷新后面的候选
        ("kops-upgrade-control" | "kops-upgrade-node", "series") => {
            let cache = app.state.k8s_series_cache.as_ref()?;
            let mut opts: Vec<(String, String, bool)> =
                vec![("".to_string(), "当前系列·补丁升级".to_string(), true)];
            opts.extend(
                crate::steps::k8s_series::window_options(&cache.series, &cache.patches)
                    .into_iter()
                    .map(|(v, l)| (v, l, true)),
            );
            push_stale_series_option(&mut opts, current);
            Some(opts)
        }
        _ => None,
    }
}

/// 旧默认值滑出维护窗口时显式保留一项并标注（如 1.36（已滑出维护窗口）），
/// 而不是悄悄从候选里消失——选它的装机脚本会得到 pkgs.k8s.io 的明确报错
fn push_stale_series_option(opts: &mut Vec<(String, String, bool)>, current: &str) {
    if !current.trim().is_empty() && !opts.iter().any(|(v, _, _)| v == current) {
        opts.insert(
            0,
            (current.to_string(), format!("{current}（已滑出维护窗口）"), true),
        );
    }
}

/// 参数的动态默认值：仅在参数为空（未手动设置）时由 step_card 带入。
/// * kvm-create 的 vmuser：默认同宿主机登录账号（VM 账号习惯与宿主机一致）
/// * kvm-bridge 的 iface：默认探测到的默认路由网卡
/// （kvm-img-url 的 osvar 不在这里：执行/预览时由 builtin::img_url_params 强制
///   注入「创建虚拟机」卡片的当前值，比渲染期预填更可靠——预览的就是创建时用的）
pub(crate) fn param_dynamic_default(
    app: &App,
    machine_id: &str,
    step_id: &str,
    key: &str,
) -> Option<String> {
    match (step_id, key) {
        ("kvm-create", "vmuser") => app
            .state
            .machine(machine_id)
            .map(|m| m.username.trim().to_string()),
        ("kvm-bridge", "iface") => app
            .state
            .machine(machine_id)?
            .probe
            .as_ref()
            .map(|p| p.primary_iface.trim().to_string())
            .filter(|s| !s.is_empty()),
        // k8s Node 名（=主机名）默认取机器名：与 ensure_params 共用同一逻辑
        ("k8s-node-prep", "hostname") | ("init", "hostname") => app
            .state
            .machine(machine_id)
            .and_then(|m| crate::steps::dynamic_param_default(m, step_id, key)),
        // 集群 hosts 解析：按所属集群成员自动预填 "<IP> <Node 名>" 行
        ("k8s-hosts", "entries") => app
            .state
            .machine(machine_id)
            .and_then(|m| {
                let entries = crate::ui::k8s_mgmt::cluster_hosts_entries(
                    &app.state,
                    m.cluster_id.as_deref(),
                );
                (!entries.is_empty()).then_some(entries)
            }),
        _ => None,
    }
}

/// 保存某宿主机的 os-variant 候选（kvm-oslist 作业收尾时调用）。
/// 存进 AppState 随 state.json 落盘：重启后下拉候选仍在，不必每次先重跑 oslist
pub(crate) fn save_os_variants(app: &mut App, machine_id: &str, ids: Vec<String>) {
    app.state
        .kvm_os_variants
        .insert(machine_id.to_string(), ids);
    app.state
        .kvm_os_variants_at
        .insert(machine_id.to_string(), crate::util::now_unix_secs());
    app.mark_dirty();
}

/// 下发 kvm-oslist 步骤刷新该宿主机的 os-variant 候选（osvar 下拉旁的「刷新候选」用）。
/// 重复点击有运行中作业挡着，不会叠加下发
pub(crate) fn refresh_oslist(app: &mut App, machine_id: &str) {
    if app.running.get(machine_id).copied().unwrap_or(0) > 0 {
        app.toast("该机器有作业在跑，等它结束再刷新候选");
        return;
    }
    app.launch_step(machine_id, "kvm-oslist");
}

/// 候选的下拉 hover 里标注来源与时间（无候选时返回 None）
pub(crate) fn os_variants_saved_at(app: &App, machine_id: &str) -> Option<String> {
    let at = *app.state.kvm_os_variants_at.get(machine_id)?;
    Some(format!("候选保存于 {}", crate::util::fmt_epoch(at)))
}

/// 下发清单刷新作业：上传 kvm-setup.sh 并执行 inventory（与普通步骤同一套上传机制）
pub fn refresh_inventory(app: &mut App, machine_id: &str) {
    let Some(m) = app.state.machine(machine_id).cloned() else { return };
    let use_sudo = !m.root_login();
    let cmd = crate::steps::schema::wrap_final(&inventory_command(), use_sudo, false);
    let mut stdin_data = String::new();
    if use_sudo {
        if let Some(pw) = m.login_password() {
            if !pw.is_empty() {
                stdin_data.push_str(pw);
                stdin_data.push('\n');
            }
        }
    }
    let req = crate::ssh::ExecRequest {
        command: cmd,
        stdin_data,
        pty: false,
        timeout: std::time::Duration::from_secs(60),
        no_output_watchdog: None,
        cancel: None,
    };
    let uploads = crate::scripts::prepare_uploads(
        &[crate::scripts::ScriptName::KvmSetup],
        &app.state.settings,
    );
    app.kvm.inventory_loading = true;
    app.spawn_raw(m, "刷新虚拟机清单".into(), "kvm-inventory".into(), req, uploads);
}

/// 打开某 VM 的串行控制台（virsh console，PTY 交互；Ctrl+] 或「断开」退出）
/// 串行控制台的远端命令。两个已知的重开失败场景都源于"上一个会话的 virsh 还占着串口"：
/// * 刚断开就重开：宿主机侧 virsh 要过一两秒才真正退出，报
///   "Active console session exists" 退出 1——控制台窗口闪一下就自己没了；
/// * 更糟的：GUI 断开只是关 SSH 通道，远端 virsh 偶尔不会被干净杀掉，僵尸会话
///   一直占着串口，重试也永远连不上。
/// 所以 virsh console 带 --force（强制接管、踢掉已存在的会话；GUI 本就限制同时只有
/// 一个控制台，旧会话必是僵尸，踢掉是安全的），退出码 1 时隔 1s 再重试最多 3 次；
/// 干净退出（Ctrl+] 的 0）与被杀（130）不重试。
/// 结构必须是整体 bash -c 提权（run_ops_cmd 模式）：wrap_final 生成的 `sudo {inner}`
/// 是直跑单命令，inner 里带分号/循环会把命令拆段裸跑（AGENTS.md「GUI 远端执行语义」）。
pub(crate) fn console_remote_cmd(vm: &str, use_sudo: bool) -> String {
    let script = format!(
        "rc=0; n=0; while [ $n -lt 3 ]; do virsh console --force {vm}; rc=$?; \
         [ $rc -ne 1 ] && break; n=$((n+1)); sleep 1; done; exit $rc",
        vm = crate::util::shell_quote(vm)
    );
    let body = format!("bash -c {}", crate::util::shell_quote(&script));
    if use_sudo {
        format!("sudo -S -p '' -E {body}")
    } else {
        body
    }
}

pub(crate) fn open_console(app: &mut App, machine_id: &str, vm: &str) {
    if app.kvm.console.is_some() {
        app.toast("已有控制台会话，请先断开它");
        return;
    }
    let Some(m) = app.state.machine(machine_id).cloned() else { return };
    let machine_name = m.name.clone();
    let use_sudo = !m.root_login();
    let cmd = console_remote_cmd(vm, use_sudo);
    let mut stdin_data = String::new();
    if use_sudo {
        if let Some(pw) = m.login_password() {
            if !pw.is_empty() {
                stdin_data.push_str(pw);
                stdin_data.push('\n');
            }
        }
    }
    let req = crate::ssh::ExecRequest {
        command: cmd,
        stdin_data,
        pty: true,
        // 控制台是长会话：24h 总超时、不看门狗（空闲不动手）
        timeout: std::time::Duration::from_secs(24 * 3600),
        no_output_watchdog: None,
        cancel: None,
    };
    let title = format!("串行控制台 {vm}");
    let job_id = app.spawn_raw(
        m,
        title,
        format!("kvm-console:{vm}"),
        req,
        vec![],
    );
    app.kvm.console = Some(ConsoleSession {
        machine_id: machine_id.to_string(),
        machine_name,
        vm: vm.to_string(),
        job_id,
        term: crate::app::TermBuf::with_cap(512 * 1024),
        input: String::new(),
        pwd_mode: false,
        // 默认关闭：VM 侧 shell 会回显命令，开启本地回显会导致命令显示两遍。
        // 仅当某个 VM 的串口确实不回显输入时，用户在控制台窗口手动勾选。
        local_echo: false,
        auto_login: AutoLoginStage::Off,
        cred_user: String::new(),
        cred_pass: String::new(),
        login_tail: String::new(),
    });
    app.toast(format!("控制台已连接 {vm}（Ctrl+] 或断开按钮退出）"));
}

/// 给某步骤的参数表写入一个值
pub(crate) fn set_step_param(app: &mut App, machine_id: &str, step_id: &str, key: &str, value: &str) {
    if let Some(m) = app.state.machine_mut(machine_id) {
        m.params
            .entry(step_id.to_string())
            .or_default()
            .insert(key.to_string(), value.to_string());
    }
    app.mark_dirty();
}

/// KVM 宿主机候选：探测到 qemu 已装 + libvirt 可用。与发行版无关——
/// KVM 页的全部功能（清单/生命周期/控制台）都走 virsh，virsh 不挑发行版；
/// apt 系与 dnf/yum 系的宿主机现在都能装（适配在 kvm-setup.sh 里做）。
/// 只看 qemu 二进制还不够——包管理器半路失败/服务没起来的机器 qemu 也在，
/// 选中后 virsh 查不到任何东西，会被误判成"宿主机上的 VM 清单丢失"。
/// 所以判定标准就是"libvirt 活着"：单体 libvirtd 或模块化 virtqemud.socket
/// 任一 active（探测命令已归一成一个状态）。
/// 安装入口在装机向导（kvm-install 完成——无论成败——GUI 都会自动重探测刷新本判定）。
pub(crate) fn is_kvm_host(m: &crate::model::Machine) -> bool {
    let Some(p) = m.probe.as_ref() else { return false };
    p.kvm_installed && p.libvirtd == "active"
}

/// KVM 管理页「连跑勾选步骤」白名单：只收宿主机级、非破坏性、不改网络的步骤。
/// 单台 VM 操作（start/reboot/stop/snapshot/clone/destroy/autostart）参数里只有一个 VM 名，
/// 改网络的 bridge/natrange/unbridge 有瞬断与回滚确认，卸载/销毁不可恢复——
/// 这些必须单步执行，不能进自动队列。
const KVM_BATCH_STEPS: [&str; 3] = ["kvm-img-url", "kvm-create", "kvm-list"];

pub(crate) fn kvm_step_batchable(step_id: &str) -> bool {
    KVM_BATCH_STEPS.contains(&step_id)
}

/// 不可连跑的原因（可连跑返回 None），用于置灰复选框的悬停提示
pub(crate) fn kvm_batch_disabled_reason(step_id: &str) -> Option<&'static str> {
    if kvm_step_batchable(step_id) {
        return None;
    }
    Some(match step_id {
        "kvm-destroy" | "kvm-uninstall" => "破坏性操作：必须单步执行并在卡片上确认，不能连跑",
        "kvm-bridge" | "kvm-natrange" | "kvm-unbridge" => {
            "改网络/有瞬断风险：必须单步执行并确认，不能连跑"
        }
        _ => "针对单台 VM 的步骤（参数只有一个 VM 名称）：请在虚拟机清单行操作或单步执行，不能连跑",
    })
}

/// 当前宿主机已勾选且允许连跑的步骤，按注册表顺序（=步骤 order）排列
pub(crate) fn kvm_selected_batch_steps(
    registry: &[crate::steps::schema::StepDef],
    m: &crate::model::Machine,
) -> Vec<String> {
    registry
        .iter()
        .filter(|s| {
            s.id.starts_with("kvm-")
                && !crate::steps::builtin::is_kvm_basic_step(&s.id)
                && kvm_step_batchable(&s.id)
                && m.enabled_steps.contains(&s.id)
        })
        .map(|s| s.id.clone())
        .collect()
}

/// KVM 管理页步骤分组：按用途组织非基础 kvm-* 步骤（顺序即展示顺序；
/// 组内保持注册表 order；不在清单里的未来步骤兜底进「其他」）
const KVM_STEP_GROUPS: [(&str, &str, &[&str]); 6] = [
    (
        "网络配置",
        "桥接网卡 / 修改 NAT 网段（改网络有瞬断风险，需单步执行并确认）",
        &["kvm-bridge", "kvm-natrange"],
    ),
    (
        "创建虚拟机",
        "预览云镜像 URL → 创建虚拟机 → 刷新虚拟机列表；这三步支持勾选连跑",
        &["kvm-img-url", "kvm-create", "kvm-list"],
    ),
    (
        "单台 VM 操作",
        "启动/重启/关机/自启/调规格/克隆/删除（参数里的 VM 名称从上方清单行操作或在此单步执行）",
        &["kvm-start", "kvm-reboot", "kvm-stop", "kvm-resize", "kvm-autostart", "kvm-clone", "kvm-destroy"],
    ),
    (
        "快照管理",
        "创建 / 列出 / 恢复 / 删除 VM 快照",
        &["kvm-snapshot", "kvm-snapshot-list", "kvm-snapshot-restore", "kvm-snapshot-delete"],
    ),
    (
        "维护",
        "撤销桥接 / 卸载 KVM（破坏性与改网络操作，需单步确认）",
        &["kvm-unbridge", "kvm-uninstall"],
    ),
    ("其他", "未归类的 KVM 步骤", &[]),
];

/// 按分组整理 KVM 非基础步骤（空组跳过，未知步骤兜底进「其他」）
fn kvm_grouped_steps(
    registry: &[crate::steps::schema::StepDef],
) -> Vec<(&'static str, &'static str, Vec<&crate::steps::schema::StepDef>)> {
    let mut out = Vec::new();
    for (gtitle, ghint, gids) in KVM_STEP_GROUPS.iter() {
        let is_fallback = *gtitle == "其他";
        let steps: Vec<&crate::steps::schema::StepDef> = registry
            .iter()
            .filter(|s| {
                s.id.starts_with("kvm-")
                    && !crate::steps::builtin::is_kvm_basic_step(&s.id)
                    && if is_fallback {
                        !KVM_STEP_GROUPS
                            .iter()
                            .filter(|(t, _, _)| *t != "其他")
                            .any(|(_, _, ids)| ids.contains(&s.id.as_str()))
                    } else {
                        gids.contains(&s.id.as_str())
                    }
            })
            .collect();
        if !steps.is_empty() {
            out.push((*gtitle, *ghint, steps));
        }
    }
    out
}

/// 机器树/状态栏选中机器变化时同步 KVM 宿主机下拉：只同步当前能用的宿主机，
/// 非宿主机不抢占 machine_sel（下拉里会以置灰项展示它）。
pub(crate) fn sync_host_from_selected(app: &mut App) {
    let Some(id) = app.selected.clone() else { return };
    let usable = app
        .state
        .machine(&id)
        .is_some_and(|m| is_kvm_host(m) && !app.kvm.probe_failed.contains_key(&id));
    if usable {
        app.kvm.machine_sel = id;
    }
}

/// 宿主机下拉的树形行：按 jump_via 缩进，合格宿主机可选，其余置灰并说明原因。
fn render_host_tree(
    ui: &mut egui::Ui,
    parent_id: Option<&str>,
    depth: usize,
    machines: &[crate::model::Machine],
    parents: &BTreeMap<String, Option<String>>,
    status: &BTreeMap<String, (bool, String)>,
    sel: &mut String,
    on_pick: &mut dyn FnMut(&str),
) {
    if depth > 8 {
        return;
    }
    let mut children: Vec<&crate::model::Machine> = machines
        .iter()
        .filter(|m| parents.get(&m.id).and_then(|p| p.as_deref()) == parent_id)
        .collect();
    children.sort_by(|a, b| a.name.to_ascii_lowercase().cmp(&b.name.to_ascii_lowercase()));
    for m in children {
        let (enabled, reason) = status.get(&m.id).cloned().unwrap_or((false, String::new()));
        let label = if enabled {
            m.name.clone()
        } else {
            format!("{}（{}）", m.name, reason)
        };
        ui.horizontal(|ui| {
            ui.add_space(14.0 * (depth - 1) as f32);
            let response = if enabled {
                ui.selectable_value(sel, m.id.clone(), label)
            } else {
                ui.add_enabled(false, egui::Button::selectable(false, label))
                    .on_hover_text(reason.clone())
            };
            if enabled && response.clicked() {
                on_pick(&m.id);
            }
        });
        render_host_tree(
            ui,
            Some(&m.id),
            depth + 1,
            machines,
            parents,
            status,
            sel,
            on_pick,
        );
    }
}

/// "未列入"的原因——只点名与 KVM 有关的机器:
///  * 曾是宿主机、但最近一轮探测连不上的（已移出下拉，要让人看到它为什么没了）
///  * 装了 qemu 但 libvirt 没起来的（apt/dnf 半路失败、服务未启动的典型残留）
/// 完全没装 KVM 的机器不列：去掉 Ubuntu 过滤之后它们是绝大多数，列出来会把这一行刷满。
pub(crate) fn kvm_not_ready_reason(
    probe_failed: &BTreeMap<String, String>,
    m: &crate::model::Machine,
) -> Option<String> {
    if let Some(reason) = probe_failed.get(&m.id) {
        return if is_kvm_host(m) { Some(reason.clone()) } else { None };
    }
    let p = m.probe.as_ref()?;
    if !p.kvm_installed || p.libvirtd == "active" {
        return None;
    }
    Some(if p.libvirtd.is_empty() {
        "libvirtd 未运行".to_string()
    } else {
        format!("libvirtd {}", p.libvirtd)
    })
}

/// 下拉的活性保障：「重测」按钮手动触发，对候选机静默探测一轮。
/// 探测成功 → probe 刷新（"装好了但快照过期"的自动上架）；
/// 探测失败 → 记入 probe_failed（连不上的自动下架，未列入行给原因）。
/// 不做进页面自动触发：避免和清单首刷叠加、保持行为可预期。
pub(crate) fn start_host_probe(app: &mut App) {
    if !app.kvm.host_probing.is_empty() {
        return; // 上一轮还在跑
    }
    app.kvm.probe_failed.clear();
    // 候选 = 全部机器：任何 Linux 都可能是宿主机（不再按发行版预筛）
    let ids: Vec<String> = app.state.machines.iter().map(|m| m.id.clone()).collect();
    if ids.is_empty() {
        return;
    }
    for id in ids {
        app.kvm.host_probing.insert(id.clone());
        app.launch_host_probe(&id);
    }
}

pub(crate) fn render(app: &mut App, ui: &mut egui::Ui) {
    // 未列入提示：只点名与 KVM 有关的机器（口径见 kvm_not_ready_reason）——
    // "vm2 装了怎么不出现"（libvirtd 没起来）和"91 连不上怎么没了"（探测失败已移出）在这里一目了然
    let not_ready: Vec<String> = app
        .state
        .machines
        .iter()
        .filter_map(|m| {
            kvm_not_ready_reason(&app.kvm.probe_failed, m).map(|why| format!("{}（{why}）", m.name))
        })
        .collect();

    let mut retest = false;
    crate::ui::wizard::fieldset(ui, |ui| {
        ui.horizontal_wrapped(|ui| {
            ui.label(egui::RichText::new("宿主机").strong().size(15.0));
            ui.label(
                egui::RichText::new("qemu 已装 + libvirtd active 的机器才可操作；左侧机器树选中会自动联动")
                    .weak()
                    .small(),
            );
        });
        ui.separator();
    // 机器选择：列出全部机器，但只有达标（qemu 已装 + libvirt 可用、且本轮探测未失败）
    // 的宿主机可选；其余置灰并说明原因，便于和左侧机器树双向联动时看到"为什么选不了"。
    ui.horizontal(|ui| {
        ui.label("宿主机：");
        let choices: Vec<(String, String, bool, String)> = app
            .state
            .machines
            .iter()
            .map(|m| {
                let enabled = is_kvm_host(m) && !app.kvm.probe_failed.contains_key(&m.id);
                let reason = if enabled {
                    String::new()
                } else {
                    kvm_not_ready_reason(&app.kvm.probe_failed, m)
                        .unwrap_or_else(|| "未探测到 KVM（先执行「安装 KVM」）".into())
                };
                (m.id.clone(), m.name.clone(), enabled, reason)
            })
            .collect();
        // 当前值失效（探测后掉出候选，如原选中的 91 变不可达）时自动改选第一台可用宿主机
        if !choices
            .iter()
            .any(|(id, _, enabled, _)| *enabled && *id == app.kvm.machine_sel)
        {
            app.kvm.machine_sel = choices
                .iter()
                .find(|(_, _, enabled, _)| *enabled)
                .map(|(id, _, _, _)| id.clone())
                .unwrap_or_default();
        }
        // 显示完整层级路径（如 241 / vm1），避免两台机器都叫 vm1 时分不清
        let selected_name =
            crate::ui::machine_combo::machine_label(&app.state.machines, &app.kvm.machine_sel);
        let status: BTreeMap<String, (bool, String)> = choices
            .iter()
            .map(|(id, _, enabled, reason)| (id.clone(), (*enabled, reason.clone())))
            .collect();
        let parents = crate::ui::machine_combo::machine_parents(&app.state.machines);
        egui::ComboBox::from_id_salt("kvm_machine")
            .selected_text(selected_name)
            .show_ui(ui, |ui| {
                ui.set_min_width(260.0);
                egui::ScrollArea::vertical().max_height(320.0).show(ui, |ui| {
                    let mut picked = None;
                    render_host_tree(
                        ui,
                        None,
                        1,
                        &app.state.machines,
                        &parents,
                        &status,
                        &mut app.kvm.machine_sel,
                        &mut |id| picked = Some(id.to_string()),
                    );
                    if let Some(id) = picked {
                        app.selected = Some(id.clone());
                        app.log_view_machine = Some(id);
                    }
                });
            });
        if let Some(sel) = app.selected.clone() {
            if let Some((_, name, enabled, reason)) = choices.iter().find(|(id, _, _, _)| *id == sel)
            {
                if !enabled {
                    ui.horizontal(|ui| {
                        ui.label(
                            egui::RichText::new(format!(
                                "机器树选中：{name}（{reason}，已置灰）"
                            ))
                            .weak()
                            .small(),
                        );
                        if ui
                            .small_button("从列表移除")
                            .on_hover_text("把这台机器从机器列表移除（不影响远程主机/虚拟机本身）")
                            .clicked()
                        {
                            app.confirm = Some(crate::app::ConfirmDialog {
                                title: format!("移除机器 {name}"),
                                body: format!("将从列表移除 {name}（不影响远程机器本身）。"),
                                yes_label: "移除".into(),
                                action: crate::app::ConfirmAction::DeleteMachine(sel.clone()),
                                gate: None,
                                gate_input: String::new(),
                            });
                        }
                    });
                }
            }
        }
        if !choices.iter().any(|(_, _, enabled, _)| *enabled) {
            ui.label(
                egui::RichText::new(
                    "（暂无可用宿主机：在「装机向导」执行「安装 KVM」后会自动重探测并上架）",
                )
                .weak()
                .small(),
            );
        }
        if !app.kvm.host_probing.is_empty() {
            ui.spinner()
                .on_hover_text("宿主机候选检测中：成功自动上架，连不上的自动移出");
        }
        if ui
            .small_button("重测")
            .on_hover_text("手动对候选机静默探测一轮，刷新下拉与不可达标记（连不上的移出、恢复的回来）")
            .clicked()
        {
            retest = true;
        }
        ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
            ui.weak("需要快照的删除请在「单台 VM 操作 → 永久删除 VM」卡片勾选");
        });
    });
    if retest {
        start_host_probe(app);
    }
    if !not_ready.is_empty() {
        ui.label(
            egui::RichText::new(format!("未列入：{}", not_ready.join("  ")))
                .weak()
                .small(),
        )
        .on_hover_text(
            "成为宿主机的条件：qemu 已装 + libvirt 可用（不挑发行版；下拉只收 virsh 可用的机器）。\n\
             这里只点名「装了 KVM 但没就绪」和「曾是宿主机但连不上」的机器，没装 KVM 的不列。\n\
             手动装过 KVM 的：选中该机 → 装机向导 → 点「重新执行探测」；\n\
             点本页「重测」手动检测一轮——连不上的移出下拉，恢复的自动回来"
        );
    }
    });

    let machine_sel = app.kvm.machine_sel.clone();

    // KVM 操作完成后自动刷新清单（等该机器作业清零）
    if app.kvm_refresh_after {
        let busy = app.running.get(&machine_sel).copied().unwrap_or(0) > 0
            || app.kvm.inventory_loading;
        if !busy {
            app.kvm_refresh_after = false;
            refresh_inventory(app, &machine_sel);
        }
    }

    // ---- 虚拟机清单 ----
    inventory_section(app, ui, &machine_sel);

    let registry = app.registry.clone();
    let host_machine = app.state.machine(&machine_sel).cloned();

    // ---- 连跑勾选步骤（仅宿主机级、非破坏性白名单步骤）----
    let batch_steps = host_machine
        .as_ref()
        .map(|m| kvm_selected_batch_steps(&registry, m))
        .unwrap_or_default();
    let batch_names: Vec<String> = batch_steps
        .iter()
        .filter_map(|sid| crate::steps::find_step(&registry, sid).map(|s| s.title.clone()))
        .collect();

    // KVM 非基础步骤按用途分组（顺序即界面展示顺序；组内保持注册表 order）；
    // 不在清单里的未来 kvm-* 步骤兜底进「其他」，避免升级后凭空消失
    // 底部留 8px：滚动区顶到边界会盖住日志面板拖动条的命中区（同 K8s 管理页）
    egui::Frame::new()
        .outer_margin(egui::Margin { bottom: 8, ..Default::default() })
        .show(ui, |ui| {
            egui::ScrollArea::vertical().auto_shrink([false, false]).show(ui, |ui| {
                ui.label(
                    egui::RichText::new("以下动作都经作业系统执行（任务历史/日志归档/取消可用）；\
            快照与克隆的详细参数展开卡片可见").weak().small(),
                );
                ui.add_space(2.0);
                for (gtitle, ghint, steps) in kvm_grouped_steps(&registry) {
                    let ids_in_group: Vec<String> = steps.iter().map(|s| s.id.clone()).collect();
                    crate::ui::wizard::fieldset(ui, |ui| {
                        ui.horizontal_wrapped(|ui| {
                            ui.label(egui::RichText::new(gtitle).strong().size(15.0));
                            if let Some(m) = host_machine.as_ref() {
                                let (done, total, badge, color) =
                                    crate::ui::wizard::group_summary(m, &ids_in_group);
                                ui.label(
                                    egui::RichText::new(format!("{done}/{total} 完成"))
                                        .color(color)
                                        .strong(),
                                );
                                ui.label(
                                    egui::RichText::new(format!("（{badge}）")).color(color),
                                );
                            }
                        });
                        ui.label(egui::RichText::new(ghint).weak().small());
                        ui.separator();

                        // 连跑工具栏跟随「创建虚拟机」组（白名单步骤都在这里）
                        if gtitle == "创建虚拟机" {
                            ui.horizontal_wrapped(|ui| {
                                ui.label(egui::RichText::new("连跑：").strong());
                                ui.checkbox(&mut app.continue_on_fail, "失败继续");
                                let hover = if batch_steps.is_empty() {
                                    "先在下方步骤卡片左侧勾选可连跑的步骤（仅 预览云镜像 URL / 创建虚拟机 / 虚拟机列表 支持连跑；\
                                     单台 VM 操作、改网络与销毁/卸载类步骤必须单步执行）"
                                        .to_string()
                                } else {
                                    format!(
                                        "按顺序连跑：{}（失败策略跟随「失败继续」；白名单已排除破坏性/改网络/单台 VM 步骤）",
                                        batch_names.join(" → ")
                                    )
                                };
                                if ui
                                    .add_enabled(
                                        !batch_steps.is_empty(),
                                        egui::Button::new(format!(
                                            "连跑勾选步骤（{}）",
                                            batch_steps.len()
                                        )),
                                    )
                                    .on_hover_text(hover)
                                    .clicked()
                                {
                                    app.start_run_queue(&machine_sel, batch_steps.clone());
                                }
                                let queued =
                                    app.run_queue.get(&machine_sel).map(|q| q.len()).unwrap_or(0);
                                if queued > 0 {
                                    ui.label(format!("队列 {queued} 步…"));
                                    if ui.small_button("× 清空队列").clicked() {
                                        app.run_queue.remove(&machine_sel);
                                        app.queue_nofail_remove(&machine_sel);
                                        app.finish_batch_if_idle();
                                    }
                                }
                                let running =
                                    app.running.get(&machine_sel).copied().unwrap_or(0);
                                if running > 0
                                    && ui.small_button(format!("停止全部作业({running})")).clicked()
                                {
                                    app.jobs.cancel_all_for_machine(&machine_sel);
                                }
                            });
                            if !batch_names.is_empty() {
                                ui.label(
                                    egui::RichText::new(format!(
                                        "已勾连跑顺序：{}",
                                        batch_names.join(" → ")
                                    ))
                                    .weak()
                                    .small(),
                                );
                            }
                            ui.label(
                                egui::RichText::new(
                                    "复选框=选入连跑队列；仅 预览云镜像 URL / 创建虚拟机 / 虚拟机列表 可连跑，\
                                     其余步骤（单台 VM 操作、改网络、销毁/卸载）需单步执行",
                                )
                                .weak()
                                .small(),
                            );
                            ui.separator();
                        }

                        for step in steps {
                            let reason = kvm_batch_disabled_reason(&step.id);
                            crate::ui::wizard::step_card_batched(
                                app,
                                ui,
                                &machine_sel,
                                step,
                                reason.is_none(),
                                reason.unwrap_or(""),
                            );
                            ui.add_space(4.0);
                        }
                    });
                }
            });
        });
}

fn inventory_section(app: &mut App, ui: &mut egui::Ui, machine_sel: &str) {
    let cached_vms = app.kvm.inventory.get(machine_sel).cloned();
    // 失效登记：jump_via 指向本宿主机、但当前清单里找不到对应 VM 的机器
    let stale_names: Vec<String> = cached_vms
        .as_ref()
        .map(|vms| {
            let ids = stale_vm_machine_ids(&app.state.machines, machine_sel, vms);
            app.state
                .machines
                .iter()
                .filter(|m| ids.iter().any(|id| id == &m.id))
                .map(|m| m.name.clone())
                .collect()
        })
        .unwrap_or_default();
    crate::ui::wizard::fieldset(ui, |ui| {
    ui.horizontal_wrapped(|ui| {
        ui.label(egui::RichText::new("虚拟机清单").strong().size(15.0));
        if app.kvm.inventory_loading {
            ui.spinner();
        }
        if ui.button("刷新").on_hover_text("virsh list + domstate + domifaddr + 磁盘大小 + df + 网桥列表").clicked() {
            refresh_inventory(app, machine_sel);
        }
        if !stale_names.is_empty()
            && ui
                .button(format!("清理失效登记（{}）", stale_names.len()))
                .on_hover_text(format!(
                    "以下机器以本宿主机为跳板，但当前 VM 清单里找不到同名/IP 的虚拟机（多半是之前删除 VM 时遗留的）：\n{}",
                    stale_names.join("、")
                ))
                .clicked()
        {
            app.confirm = Some(crate::app::ConfirmDialog {
                title: "清理失效的 VM 机器登记".into(),
                body: format!(
                    "以下机器登记的 VM 在本宿主机当前清单里已不存在：\n{}\n\n仅从本工具机器列表移除（连同 K8s 成员归属与创建凭据），不影响宿主机及上面的虚拟机。",
                    stale_names.join("、")
                ),
                yes_label: "移除登记".into(),
                action: crate::app::ConfirmAction::CleanupStaleVmMachines(
                    machine_sel.to_string(),
                ),
                gate: None,
                gate_input: String::new(),
            });
        }
        ui.label(egui::RichText::new("NAT 网段（默认 192.168.122.x）只能从宿主机访问，可用「修改 NAT 网段」步骤调整；桥接 VM 的 IP 可直接进内网").weak());
    });
    if let Some(st) = app.kvm.storage.get(machine_sel) {
        if !st.is_empty() {
            ui.label(
                egui::RichText::new(format!("镜像目录：{st}"))
                    .weak()
                    .small()
                    .monospace(),
            );
        }
    }

    let Some(vms) = cached_vms else {
        ui.label(egui::RichText::new("（未加载，点「刷新」获取；virsh 不可用时先在装机向导执行「安装 KVM」）").weak());
        return;
    };
    if vms.is_empty() {
        ui.label(egui::RichText::new("（没有虚拟机，或 virsh 不可用）").weak());
        return;
    }

    egui::ScrollArea::vertical()
        .id_salt("vm_inventory")
        .max_height(240.0)
        .show(ui, |ui| {
            egui::Grid::new(("vm_inv", machine_sel))
                .num_columns(6)
                .spacing([12.0, 3.0])
                .show(ui, |ui| {
                    ui.label(egui::RichText::new("名称").weak());
                    ui.label(egui::RichText::new("状态").weak());
                    ui.label(egui::RichText::new("IP").weak());
                    ui.label(egui::RichText::new("MAC").weak());
                    ui.label(egui::RichText::new("磁盘").weak());
                    ui.label(egui::RichText::new("操作").weak());
                    ui.end_row();

                    for vm in &vms {
                        ui.label(vm.name.as_str());
                        let running = vm.state == "running";
                        let (tag, color) = if running {
                            ("running", egui::Color32::from_rgb(70, 180, 100))
                        } else {
                            (vm.state.as_str(), egui::Color32::GRAY)
                        };
                        ui.label(egui::RichText::new(tag).color(color));
                        if vm.ip.is_empty() {
                            ui.label(egui::RichText::new("—").weak());
                        } else {
                            ui.horizontal(|ui| {
                                ui.label(vm.ip.as_str());
                                if ui.small_button("复制").on_hover_text("复制 IP").clicked() {
                                    ui.ctx().copy_text(vm.ip.clone());
                                    app.toast(format!("已复制 {}", vm.ip));
                                }
                                // NAT 段 VM 外部不可直达：生成 ProxyJump 跳板命令
                                if ui
                                    .small_button("跳板-J")
                                    .on_hover_text("复制经宿主机跳板的 SSH 命令（NAT 段 VM 用）：两段用户名优先取机器凭证——宿主机取登录用户，VM 按 IP 反查已登记机器；查不到时留 <vm用户> 占位。不需要 root")
                                    .clicked()
                                {
                                    let ip0 = vm.ip.split('/').next().unwrap_or(&vm.ip);
                                    let cmd = jump_ssh_command(app, machine_sel, ip0);
                                    ui.ctx().copy_text(cmd.clone());
                                    if cmd.contains("<vm用户>") {
                                        app.toast("已复制跳板 SSH 命令（VM 未登记，把 <vm用户> 换成 VM 里的用户名）");
                                    } else {
                                        app.toast("已复制跳板 SSH 命令（用户名与端口均取自机器凭证）");
                                    }
                                }
                            });
                        }
                        ui.label(egui::RichText::new(vm.mac.as_str()).weak());
                        ui.label(egui::RichText::new(vm.disk.as_str()).weak());
                                        ui.horizontal(|ui| {
                                            let mid = machine_sel.to_string();
                                            if !vm.ip.is_empty()
                                                && ui.small_button("记录凭据").on_hover_text(
                                                    "登记或查看该 VM 的 SSH 账号密码（已登记或创建时记录的凭据会自动回填）",
                                                ).clicked()
                                            {
                                                // 回填优先级：按 IP 已登记 Machine > 创建时记录的凭据 > 空。
                                                let ip0 = plain_ip(&vm.ip);
                                                let saved = app.state.machines.iter().find(|m| plain_ip(&m.host) == ip0);
                                                let (uc, pc, rc) = match saved {
                                                    Some(m) => (
                                                        m.username.clone(),
                                                        m.login_password().unwrap_or("").to_string(),
                                                        m.is_root,
                                                    ),
                                                    None => match find_created_cred(&app.state, &mid, &vm.name) {
                                                        Some((u, p)) => (u.clone(), p, u.trim() == "root"),
                                                        None => ("ubuntu".into(), String::new(), false),
                                                    },
                                                };
                                                app.kvm.cred_dlg = Some(CredDialog {
                                                    host_machine_id: mid.clone(),
                                                    vm_name: vm.name.clone(),
                                                    vm_ip: vm.ip.clone(),
                                                    username: uc,
                                                    password: pc,
                                                    is_root: rc,
                                                    show_pass: false,
                                                });
                                            }
                                            if running {
                                                if ui.small_button("控制台").on_hover_text("virsh console 串行控制台（Ctrl+] 退出）").clicked() {
                                                    open_console(app, &mid, &vm.name);
                                                }
                                if ui
                                    .small_button("重启")
                                    .on_hover_text("宿主机侧 virsh reboot（向运行中的 VM 发 ACPI 重启，无需 VM 的 SSH 凭据）")
                                    .clicked()
                                {
                                    set_step_param(app, &mid, "kvm-reboot", "name", &vm.name);
                                    app.launch_step(&mid, "kvm-reboot");
                                }
                                if ui.small_button("关机").clicked() {
                                    set_step_param(app, &mid, "kvm-stop", "name", &vm.name);
                                    app.launch_step(&mid, "kvm-stop");
                                }
                            } else if ui.small_button("启动").clicked() {
                                set_step_param(app, &mid, "kvm-start", "name", &vm.name);
                                app.launch_step(&mid, "kvm-start");
                            }
                            if ui
                                .small_button("快照")
                                .on_hover_text("打一个内部快照（tag 自动按时间生成）")
                                .clicked()
                            {
                                set_step_param(app, &mid, "kvm-snapshot", "name", &vm.name);
                                set_step_param(app, &mid, "kvm-snapshot", "tag", "");
                                app.launch_step(&mid, "kvm-snapshot");
                            }
                            if ui
                                .small_button("隔离")
                                .on_hover_text("事件响应：先打 pre-isolate 快照，再断业务网\
                                    （保留 NAT default 管理网）；管理网在桥接上时用卡片改 keep=br0")
                                .clicked()
                            {
                                set_step_param(app, &mid, "kvm-isolate", "name", &vm.name);
                                set_step_param(app, &mid, "kvm-isolate", "keep", "default");
                                app.confirm = Some(crate::app::ConfirmDialog {
                                    title: format!("隔离虚拟机 {}", vm.name),
                                    body: format!(
                                        "将给「{}」打 pre-isolate 快照，然后卸掉所有源不是 default（NAT）的网卡：\
                                         业务网断开、管理网保留。\n执行：kvm-setup.sh isolate {} -y",
                                        vm.name, vm.name
                                    ),
                                    yes_label: "确认隔离".into(),
                                    gate: Some(crate::app::ConfirmGate::MachinePassword(mid.clone())),
                                    gate_input: String::new(),
                                    action: crate::app::ConfirmAction::RunStep {
                                        machine_id: mid.clone(),
                                        step_id: "kvm-isolate".into(),
                                    },
                                });
                            }
                            if ui
                                .small_button("取证")
                                .on_hover_text("只读取证包（tar.gz 0600，落在 VM 磁盘目录）：宿主机 virsh 现场 + \
                                    guest 进程/连接/cron/timers/authorized_keys/最近改动；\
                                    需宿主机到 VM 的 SSH key（目标默认 root@VM-IP，可在卡片改）")
                                .clicked()
                            {
                                let target = format!("root@{}", plain_ip(&vm.ip));
                                set_step_param(app, &mid, "kvm-forensics", "name", &vm.name);
                                set_step_param(app, &mid, "kvm-forensics", "target", &target);
                                app.launch_step(&mid, "kvm-forensics");
                            }
                            if !running && ui
                                .small_button("克隆")
                                .on_hover_text("从该 VM 全量克隆出新 VM（关机状态才能克隆）")
                                .clicked()
                            {
                                app.kvm.clone_dlg = Some(CloneDialog {
                                    machine_id: mid.clone(),
                                    vm: vm.name.clone(),
                                    dst: format!("{}-clone", vm.name),
                                });
                            }
                            if ui
                                .small_button("销毁")
                                .on_hover_text("永久删除 VM 定义 + 磁盘（不可恢复；不是从列表移除）。\
                                    需要删除前打快照请在「永久删除 VM」卡片勾选后单步执行")
                                .clicked()
                            {
                                // 清单销毁始终直接删：显式抹掉卡片上可能勾着的快照参数
                                set_step_param(app, &mid, "kvm-destroy", "name", &vm.name);
                                set_step_param(app, &mid, "kvm-destroy", "snap", "false");
                                app.confirm = Some(crate::app::ConfirmDialog {
                                    title: format!("销毁虚拟机 {}", vm.name),
                                    body: format!(
                                        "将删除 VM「{}」的定义和磁盘镜像（irreversible）。\n执行：kvm-setup.sh destroy {} -y",
                                        vm.name, vm.name
                                    ),
                                    yes_label: "确认删除".into(),
                                    gate: Some(crate::app::ConfirmGate::MachinePassword(mid.clone())),
                                    gate_input: String::new(),
                                    action: crate::app::ConfirmAction::RunStep {
                                        machine_id: mid.clone(),
                                        step_id: "kvm-destroy".into(),
                                    },
                                });
                            }
                        });
                        ui.end_row();
                    }
                });
        });
    ui.add_space(2.0);
    });
}

// ---------- 控制台窗口 ----------

pub(crate) fn console_window(app: &mut App, ctx: &egui::Context) {
    let Some(c) = app.kvm.console.as_ref() else { return };
    let job_id = c.job_id;
    let vm = c.vm.clone();
    let mname = c.machine_name.clone();
    let host_mid = c.machine_id.clone();
    let auto_stage = c.auto_login;
    let mut input = c.input.clone();
    let mut pwd_mode = c.pwd_mode;
    let mut local_echo = c.local_echo;
    let mut auto_click = false;
    // 只渲染尾部（性能）；从行边界截断避免半行
    let mut term_text = if c.term.data.len() > 64 * 1024 {
        let tail = &c.term.data[c.term.data.len() - 64 * 1024..];
        let cut = tail.find('\n').map(|p| p + 1).unwrap_or(0);
        &tail[cut..]
    } else {
        c.term.data.as_str()
    };
    // 去掉末尾 \r 残留，避免布局抖动
    term_text = term_text.trim_end_matches(['\r', '\n']);

    let mut open = true;
    let mut send = false;
    let mut send_ctrl = false;
    let mut disconnect = false;
    egui::Window::new(format!("串行控制台 {vm} @ {mname}"))
        .open(&mut open)
        .default_width(780.0)
        .default_height(440.0)
        .show(ctx, |ui| {
            ui.label(
                egui::RichText::new("virsh console 串行口（grub/kernel 输出需要 VM 配置了 console=ttyS0）")
                    .weak()
                    .small(),
            );
            ui.separator();
            let term_bg = egui::Color32::from_rgb(22, 24, 29);
            egui::Frame::new()
                .fill(term_bg)
                .corner_radius(4.0)
                .inner_margin(egui::Margin::symmetric(8, 6))
                .show(ui, |ui| {
                    let wrap_width = ui.available_width() - 4.0;
                    // 与日志面板共用同一 ANSI 渲染入口（util::ansi_layout_job）
                    let job = crate::util::ansi_layout_job(
                        term_text,
                        wrap_width,
                        crate::util::TERM_FG,
                        crate::ui::logs::LOG_FONT_SIZE,
                    );
                    egui::ScrollArea::vertical()
                        .auto_shrink([false, false])
                        .stick_to_bottom(true)
                        .max_height(320.0)
                        .show(ui, |ui| {
                            ui.set_min_height(300.0);
                            ui.add(egui::Label::new(job).wrap_mode(egui::TextWrapMode::Wrap));
                        });
                });
            ui.separator();
            ui.horizontal(|ui| {
                let mut edit = egui::TextEdit::singleline(&mut input)
                    .font(egui::FontId::monospace(14.0))
                    .desired_width(520.0)
                    .hint_text("输入回车发送到串行口…");
                if pwd_mode {
                    edit = edit.password(true);
                }
                let resp = ui.add(edit);
                if resp.lost_focus() && ui.input(|i| i.key_pressed(egui::Key::Enter)) {
                    send = true;
                }
                if ui.button("发送").clicked() {
                    send = true;
                }
                if ui
                    .toggle_value(&mut pwd_mode, "密码模式")
                    .on_hover_text("登录/输密码时打开：输入框掩码显示、关闭本地回显（串口本身不会回显密码）")
                    .changed()
                {
                    if pwd_mode {
                        input.clear();
                    }
                }
                ui.checkbox(&mut local_echo, "本地回显")
                    .on_hover_text("默认关闭：VM 侧 shell 通常会回显命令，打开会导致命令显示两遍；只有串口/登录阶段不回显输入时才勾选（密码模式始终不回显）");
                let auto_label = match auto_stage {
                    AutoLoginStage::Off => "自动登录",
                    AutoLoginStage::WaitUser | AutoLoginStage::WaitPass => "取消自动登录",
                    AutoLoginStage::Done => "重新自动登录",
                };
                if ui
                    .button(auto_label)
                    .on_hover_text("用该 VM 已登记或创建时记录的账号密码，在 login:/Password: 提示符处自动输入")
                    .clicked()
                {
                    auto_click = true;
                }
                if auto_stage != AutoLoginStage::Off {
                    let tip = match auto_stage {
                        AutoLoginStage::WaitUser => "等待 login: 提示…（开启时已自动发过回车唤醒）",
                        AutoLoginStage::WaitPass => "已输用户名，等待 Password: …",
                        AutoLoginStage::Done => "已自动提交登录凭据",
                        AutoLoginStage::Off => "",
                    };
                    ui.label(egui::RichText::new(tip).weak().small());
                }
                if ui.button("发送 Ctrl+]").on_hover_text("virsh console 的标准退出键").clicked() {
                    send_ctrl = true;
                }
                if ui.button("断开").clicked() {
                    disconnect = true;
                }
            });
        });

    if send && !input.is_empty() {
        let _ = app.jobs.send_stdin(job_id, &format!("{input}\n"));
        // VM 侧串口/login 阶段常不回显输入（Password: 更是按设计关闭回显），
        // 这里把发出的命令以青色回显到终端，避免"看不到自己发了什么"。
        if local_echo && !pwd_mode {
            if let Some(c) = app.kvm.console.as_mut() {
                c.term.push(&format!("\x1b[36m{input}\x1b[0m\n"));
            }
        }
        input.clear();
    }
    if auto_click {
        match auto_stage {
            AutoLoginStage::Off | AutoLoginStage::Done => {
                if let Some((u, p)) = login_cred_for_vm(&app.state, &app.kvm.inventory, &host_mid, &vm) {
                    // 用尾部文本探测一次：点按钮时 login: 可能已经显示出来了，别错过。
                    let tail: String = app
                        .kvm
                        .console
                        .as_ref()
                        .map(|c| c.term.data.chars().rev().take(64).collect::<Vec<_>>())
                        .unwrap_or_default()
                        .into_iter()
                        .rev()
                        .collect();
                    let (lines, nudge) = app
                        .kvm
                        .console
                        .as_mut()
                        .map(|c| c.start_auto_login(u, p, &tail))
                        .unwrap_or_default();
                    for line in lines {
                        let _ = app.jobs.send_stdin(job_id, &line);
                    }
                    if nudge {
                        // 串口安静（VM 早已开机，getty 不主动重印提示符）：发个回车
                        // 把 login: 叫出来，否则自动登录会一直卡在「等待 login: 提示…」
                        let _ = app.jobs.send_stdin(job_id, "\r");
                    }
                    app.toast("自动登录已开启：检测到 login:/Password: 时自动输入（密码不会显示在终端）");
                } else {
                    app.toast("没找到该 VM 的凭据：先在 KVM 管理页该 VM 行点「记录凭据」填账号密码");
                }
            }
            AutoLoginStage::WaitUser | AutoLoginStage::WaitPass => {
                if let Some(c) = app.kvm.console.as_mut() {
                    c.auto_login = AutoLoginStage::Off;
                    c.login_tail.clear();
                }
                app.toast("已取消自动登录");
            }
        }
    }
    // 持久化输入状态（含本地回显开关），仅在变化时写回
    let changed = app
        .kvm
        .console
        .as_ref()
        .map(|c| c.input != input || c.pwd_mode != pwd_mode || c.local_echo != local_echo)
        .unwrap_or(false);
    if changed {
        if let Some(c) = app.kvm.console.as_mut() {
            c.input = input;
            c.pwd_mode = pwd_mode;
            c.local_echo = local_echo;
        }
    }
    if send_ctrl {
        let _ = app.jobs.send_stdin(job_id, "\x1d");
        app.toast("已发送 Ctrl+]，等 virsh 退出…");
    }
    if disconnect || !open {
        app.jobs.cancel_job(job_id);
        if app.kvm.console.as_ref().map(|c| c.job_id) == Some(job_id) {
            app.kvm.console = None;
        }
    }
}

// ---------- 克隆对话框 ----------

pub(crate) fn clone_dialog(app: &mut App, ctx: &egui::Context) {
    let Some(dlg) = app.kvm.clone_dlg.take() else { return };
    let mut open = true;
    let mut go = false;
    let mut cancel = false;
    let vm = dlg.vm.clone();
    let mid = dlg.machine_id.clone();
    let mut dst = dlg.dst.clone();
    egui::Window::new(format!("克隆 VM {vm}"))
        .open(&mut open)
        .resizable(false)
        .collapsible(false)
        .show(ctx, |ui| {
            ui.label(format!(
                "将全量复制 {vm} 的磁盘为新 VM（virt-clone，源 VM 需处于关机状态）。\
                目标 VM 网卡 MAC 会自动重新生成。"
            ));
            ui.label(
                egui::RichText::new(
                    "注意：克隆出的 VM 与源机的 /etc/machine-id 相同，同一 NAT 网段可能分到相同 IP；\
                     首次登录后执行一次 `sudo truncate -s 0 /etc/machine-id && sudo reboot` 可修复。",
                )
                .weak()
                .small(),
            );
            egui::Grid::new("clone_grid").num_columns(2).show(ui, |ui| {
                ui.label("新 VM 名称");
                ui.add(
                    egui::TextEdit::singleline(&mut dst)
                        .desired_width(220.0)
                        .hint_text("如 vm1-clone"),
                );
                ui.end_row();
            });
            ui.separator();
            ui.horizontal(|ui| {
                if ui.button(egui::RichText::new("开始克隆").strong()).clicked() {
                    go = true;
                }
                if ui.button("取消").clicked() {
                    cancel = true;
                }
            });
        });
    if cancel {
        open = false;
    }
    if go && !dst.trim().is_empty() {
        let dst = dst.trim().to_string();
        set_step_param(app, &mid, "kvm-clone", "src", &vm);
        set_step_param(app, &mid, "kvm-clone", "dst", &dst);
        // 对话框本身就是确认，直接走 launch_step
        app.launch_step(&mid, "kvm-clone");
        return;
    }
    if open {
        app.kvm.clone_dlg = Some(CloneDialog { machine_id: mid, vm, dst });
    }
}

// ---------- 记录凭据对话框 ----------

pub(crate) fn cred_dialog(app: &mut App, ctx: &egui::Context) {
    let Some(dlg) = app.kvm.cred_dlg.take() else { return };
    let mut open = true;
    let mut save = false;
    let mut cancel = false;
    let ip0 = plain_ip(&dlg.vm_ip).to_string();
    let mut username = dlg.username.clone();
    let mut password = dlg.password.clone();
    let mut is_root = dlg.is_root;
    let mut show_pass = dlg.show_pass;

    // 该 IP 是否已有装机目标：有则“更新凭据”，否则“新建并加入”
    let existing = app
        .state
        .machines
        .iter()
        .find(|m| plain_ip(&m.host) == ip0)
        .map(|m| m.name.clone());

    egui::Window::new(format!("记录凭据：{}", dlg.vm_name))
        .open(&mut open)
        .resizable(false)
        .collapsible(false)
        .show(ctx, |ui| {
            ui.label(format!(
                "为虚拟机 {}（{}）登记 SSH 登录信息，加入装机列表后可对它探测/换源/装 Docker/K8s。",
                dlg.vm_name, ip0
            ));
            let host_name = app
                .state
                .machine(&dlg.host_machine_id)
                .map(|m| m.name.clone())
                .unwrap_or_default();
            ui.label(
                egui::RichText::new(format!(
                    "将自动经宿主机「{host_name}」跳板连接（NAT 段 VM 不可直达，等价 ssh -J {host_name}）。"
                ))
                .color(egui::Color32::from_rgb(120, 190, 250)),
            );
            if let Some(name) = &existing {
                ui.label(
                    egui::RichText::new(format!(
                        "已有机「{name}」使用该 IP，其账号密码已回填到下方（密码以圆点显示）；可直接修改后保存，不会重复新建。"
                    ))
                    .color(egui::Color32::from_rgb(120, 190, 250)),
                );
            }
            egui::Grid::new("cred_grid").num_columns(2).spacing([10.0, 6.0]).show(ui, |ui| {
                ui.label("登录用户");
                ui.horizontal(|ui| {
                    let user_resp = ui.add(egui::TextEdit::singleline(&mut username).desired_width(150.0));
                    // 与机器编辑对话框一致：用户名不是 root 时不允许「root 直登」
                    if user_resp.changed() {
                        is_root = username.trim() == "root";
                    }
                    ui.checkbox(&mut is_root, "root 直登（免 sudo）");
                });
                ui.end_row();
                ui.label("密码");
                ui.horizontal(|ui| {
                    ui.add(
                        egui::TextEdit::singleline(&mut password)
                            .password(!show_pass)
                            .desired_width(180.0),
                    );
                    ui.checkbox(&mut show_pass, "显示");
                });
                ui.end_row();
            });
            ui.label(
                egui::RichText::new(
                    "提示：本工具创建的 VM 已自动回填创建时用的账号密码，核对后保存即可；\
                     命令行 create 没传 -u 时用户是执行 sudo 的账号（SUDO_USER），不一定是 ubuntu。",
                )
                .weak()
                .small(),
            );
            ui.separator();
            ui.horizontal(|ui| {
                let can_save = !username.trim().is_empty() && !password.is_empty();
                if ui.button(egui::RichText::new("保存并装机").strong()).clicked() && can_save {
                    save = true;
                }
                if ui.button("取消").clicked() {
                    cancel = true;
                }
            });
        });

    if cancel {
        open = false;
    }
    if save {
        let host_mid = dlg.host_machine_id.clone();
        let vm_name = dlg.vm_name.clone();
        let target_id = upsert_vm_machine(
            app,
            &host_mid,
            &vm_name,
            &ip0,
            username.trim(),
            &password,
            is_root,
        );
        app.selected = Some(target_id.clone());
        app.log_view_machine = Some(target_id);
        app.tab = crate::app::Tab::Wizard;
        open = false;
    }
    if open {
        app.kvm.cred_dlg = Some(CredDialog {
            host_machine_id: dlg.host_machine_id,
            vm_name: dlg.vm_name,
            vm_ip: dlg.vm_ip,
            username,
            password,
            is_root,
            show_pass,
        });
    }
}

/// 生成 `ssh -J` 跳板命令（链式）：宿主机自身也可能在链上（vm2 的跳板是 241）——
/// 沿 jump_via 上溯整条链并反转为外层在前，-J 后逗号分隔（OpenSSH 7.8+ 支持多跳）。
/// 各跳用户名取自各自机器凭证（为空则省略 user@，交给本地 ssh 默认）；
/// VM 段按 IP 反查已登记机器的用户与端口，未登记时保留 `<vm用户>` 占位
/// （不臆造默认用户，由使用者自行替换）。root 并非必需：ssh -J 各跳用各自账号。
pub(crate) fn jump_ssh_command(app: &App, host_machine_id: &str, vm_ip: &str) -> String {
    let Some(host) = app.state.machine(host_machine_id) else {
        return String::new();
    };
    let mut hops: Vec<String> = Vec::new();
    let mut cur = Some(host.clone());
    let mut guard = 0;
    while let Some(m) = cur {
        guard += 1;
        if guard > 8 {
            break; // 与连接层 resolve_jump_chain 同样的深度上限
        }
        let mut spec = String::new();
        if !m.username.trim().is_empty() {
            spec.push_str(&m.username);
            spec.push('@');
        }
        spec.push_str(m.host.trim());
        if m.port != 22 {
            spec.push_str(&format!(":{}", m.port));
        }
        hops.push(spec);
        cur = m
            .jump_via
            .as_ref()
            .and_then(|jid| app.state.machines.iter().find(|x| x.id == *jid))
            .cloned();
    }
    hops.reverse();
    let vm_m = app
        .state
        .machines
        .iter()
        .find(|m| plain_ip(&m.host) == vm_ip);
    let (vm_user, vm_port) = match vm_m {
        Some(m) => (m.username.trim().to_string(), m.port),
        None => ("<vm用户>".to_string(), 22),
    };
    let mut cmd = format!("ssh -J {} {vm_user}@{vm_ip}", hops.join(","));
    if vm_port != 22 {
        cmd.push_str(&format!(" -p {vm_port}"));
    }
    cmd
}

/// 按纯 IP 建/复用装机目标 Machine：命中则更新凭据，否则新建。返回 machine_id。
pub(crate) fn upsert_vm_machine(
    app: &mut App,
    host_machine_id: &str,
    vm_name: &str,
    ip: &str,
    username: &str,
    password: &str,
    is_root: bool,
) -> String {
    let host_name = app
        .state
        .machine(host_machine_id)
        .map(|m| m.name.clone())
        .unwrap_or_else(|| "宿主机".into());
    let existing = app
        .state
        .machines
        .iter_mut()
        .find(|m| plain_ip(&m.host) == ip)
        .map(|m| {
            m.username = username.to_string();
            m.auth = crate::model::AuthMethod::Password {
                password: password.to_string(),
            };
            // 兜底：登录用户不是 root 时强制按普通用户（走 sudo）
            m.is_root = is_root && username.trim() == "root";
            m.remember_password = true;
            // 旧记录（直连 NAT 探测失败）补上跳板：VM 只从宿主机可达
            if m.jump_via.is_none() {
                m.jump_via = Some(host_machine_id.to_string());
            }
            (m.id.clone(), m.name.clone())
        });
    if let Some((id, name)) = existing {
        app.mark_dirty();
        app.toast(format!("已更新 {name}（{ip}）的凭据并切到向导"));
        return id;
    }
    let mut m = crate::model::Machine::new(vm_name, ip);
    m.username = username.to_string();
    m.auth = crate::model::AuthMethod::Password {
        password: password.to_string(),
    };
    // 兜底：登录用户不是 root 时强制按普通用户（走 sudo）
    m.is_root = is_root && username.trim() == "root";
    m.remember_password = true;
    // NAT 段 VM 从 GUI 所在机器不可直达，经宿主机跳板（等价 ssh -J）
    m.jump_via = Some(host_machine_id.to_string());
    m.notes = format!(
        "{} 上的虚拟机 {}（{} 记录凭据加入装机）",
        host_name,
        vm_name,
        crate::util::now_string()
    );
    let id = m.id.clone();
    app.state.machines.push(m);
    app.mark_dirty();
    app.toast(format!("已把 {vm_name}（{ip}）加入机器列表并切到向导"));
    id
}

/// 找出与宿主机上某台 VM 关联的已登记 Machine：jump_via 指向该宿主机，且
/// 名字与 VM 名一致、或 IP 与清单里的 VM IP 一致（改名/换 IP 都能认出来）。
pub(crate) fn linked_vm_machine_ids(
    machines: &[crate::model::Machine],
    host_machine_id: &str,
    vm_name: &str,
    vm_ip: &str,
) -> Vec<String> {
    machines
        .iter()
        .filter(|m| {
            m.jump_via.as_deref() == Some(host_machine_id)
                && ((!vm_ip.is_empty() && plain_ip(&m.host) == vm_ip) || m.name == vm_name)
        })
        .map(|m| m.id.clone())
        .collect()
}

/// 数据层联动清理：VM 被销毁后移除对应 Machine（连同 cluster_id，K8s 管理成员表
/// 随之消失）和创建时记录的凭据；返回被移除的机器名。
pub(crate) fn unlink_destroyed_vm(
    state: &mut crate::model::AppState,
    host_machine_id: &str,
    vm_name: &str,
    vm_ip: &str,
) -> Vec<String> {
    let ids = linked_vm_machine_ids(&state.machines, host_machine_id, vm_name, vm_ip);
    let mut removed = Vec::new();
    if !ids.is_empty() {
        state.machines.retain(|m| {
            let drop_m = ids.iter().any(|id| id == &m.id);
            if drop_m {
                removed.push(m.name.clone());
            }
            !drop_m
        });
    }
    state
        .vm_created_creds
        .retain(|c| !(c.host_machine_id == host_machine_id && c.vm_name == vm_name));
    removed
}

/// kvm-destroy 成功后清理与这台 VM 的全部联动：机器树/K8s 成员（数据层见
/// unlink_destroyed_vm）、选中与日志/队列会话、清单缓存里该行、控制台窗口。
/// 返回被移除的机器名。
pub(crate) fn cleanup_after_vm_destroy(
    app: &mut App,
    host_machine_id: &str,
    vm_name: &str,
) -> Vec<String> {
    let vm_name = vm_name.trim();
    if vm_name.is_empty() {
        return Vec::new();
    }
    let vm_ip = app
        .kvm
        .inventory
        .get(host_machine_id)
        .and_then(|vms| vms.iter().find(|v| v.name == vm_name))
        .map(|v| plain_ip(&v.ip).to_string())
        .unwrap_or_default();
    let removed_ids =
        linked_vm_machine_ids(&app.state.machines, host_machine_id, vm_name, &vm_ip);
    let creds_before = app.state.vm_created_creds.len();
    let removed = unlink_destroyed_vm(&mut app.state, host_machine_id, vm_name, &vm_ip);
    let mut changed = !removed.is_empty() || app.state.vm_created_creds.len() != creds_before;

    for id in &removed_ids {
        app.run_queue.remove(id);
        app.logs.remove(id);
        app.running.remove(id);
        app.kvm.tree_expanded.remove(id);
        // 连接池里的会话也丢掉，避免留下指向已删机器的旧连接
        let pool = app.pool.clone();
        let id2 = id.clone();
        app.jobs.spawn_future(async move { pool.drop_machine(&id2).await });
    }
    if app
        .selected
        .as_deref()
        .is_some_and(|s| removed_ids.iter().any(|id| id == s))
    {
        // 选中的 VM 机器被移除：切回宿主机本身，界面不至于停在空目标上
        app.selected = Some(host_machine_id.to_string());
        app.log_view_machine = Some(host_machine_id.to_string());
        changed = true;
    }
    if app
        .kvm
        .console
        .as_ref()
        .is_some_and(|c| c.machine_id == host_machine_id && c.vm == vm_name)
    {
        app.kvm.console = None;
        changed = true;
    }
    if let Some(vms) = app.kvm.inventory.get_mut(host_machine_id) {
        let before = vms.len();
        vms.retain(|v| v.name != vm_name);
        if vms.len() != before {
            changed = true;
        }
    }
    if changed {
        app.mark_dirty();
    }
    removed
}

/// 在宿主机当前 VM 清单里已找不到对应虚拟机的子机器：jump_via 指向该宿主机，
/// 但名字与 IP 都不匹配清单里的任何一台 VM（多半是早期删除 VM 时遗留的登记）。
/// 被清理机器的下级子机（以它为跳板）也一并视为失效，迭代到不再新增。
pub(crate) fn stale_vm_machine_ids(
    machines: &[crate::model::Machine],
    host_machine_id: &str,
    vms: &[VmInfo],
) -> Vec<String> {
    let mut stale: Vec<String> = machines
        .iter()
        .filter(|m| {
            m.id != host_machine_id
                && m.jump_via.as_deref() == Some(host_machine_id)
                && !vms.iter().any(|v| {
                    v.name == m.name
                        || (!plain_ip(&v.ip).is_empty()
                            && plain_ip(&v.ip) == plain_ip(&m.host))
                })
        })
        .map(|m| m.id.clone())
        .collect();
    loop {
        let before = stale.len();
        for m in machines {
            if !stale.contains(&m.id)
                && m
                    .jump_via
                    .as_deref()
                    .is_some_and(|p| stale.iter().any(|id| id == p))
            {
                stale.push(m.id.clone());
            }
        }
        if stale.len() == before {
            break;
        }
    }
    stale
}

/// 数据层：按 machine id 移除登记机器（连同创建凭据记录），返回被移除的机器名。
pub(crate) fn remove_vm_machines(
    state: &mut crate::model::AppState,
    host_machine_id: &str,
    ids: &[String],
) -> Vec<String> {
    if ids.is_empty() {
        return Vec::new();
    }
    let mut names = Vec::new();
    state.machines.retain(|m| {
        let drop_m = ids.iter().any(|id| id == &m.id);
        if drop_m {
            names.push(m.name.clone());
        }
        !drop_m
    });
    state.vm_created_creds.retain(|c| {
        !(c.host_machine_id == host_machine_id && names.iter().any(|n| n == &c.vm_name))
    });
    names
}

/// 移除机器后的界面状态清理：队列/日志/运行计数/机器树展开/连接池/选中项。
fn clear_removed_machine_ui(
    app: &mut App,
    host_machine_id: &str,
    ids: &[String],
    changed: &mut bool,
) {
    for id in ids {
        app.run_queue.remove(id);
        app.logs.remove(id);
        app.running.remove(id);
        app.kvm.tree_expanded.remove(id);
        let pool = app.pool.clone();
        let id2 = id.clone();
        app.jobs.spawn_future(async move { pool.drop_machine(&id2).await });
    }
    if app
        .selected
        .as_deref()
        .is_some_and(|s| ids.iter().any(|id| id == s))
    {
        app.selected = Some(host_machine_id.to_string());
        app.log_view_machine = Some(host_machine_id.to_string());
        *changed = true;
    } else if app
        .log_view_machine
        .as_deref()
        .is_some_and(|s| ids.iter().any(|id| id == s))
    {
        app.log_view_machine = app.selected.clone();
        *changed = true;
    }
}

/// 清理宿主机清单里已不存在的 VM 登记（早期删除 VM 后遗留在机器树/下拉里的
/// vm1 等）：数据层 + 选中/日志/连接池 + 控制台窗口。返回被移除的机器名。
pub(crate) fn cleanup_stale_vm_machines(app: &mut App, host_machine_id: &str) -> Vec<String> {
    let Some(vms) = app.kvm.inventory.get(host_machine_id).cloned() else {
        return Vec::new();
    };
    let ids = stale_vm_machine_ids(&app.state.machines, host_machine_id, &vms);
    if ids.is_empty() {
        return Vec::new();
    }
    let names_before: Vec<String> = app
        .state
        .machines
        .iter()
        .filter(|m| ids.iter().any(|id| id == &m.id))
        .map(|m| m.name.clone())
        .collect();
    let removed = remove_vm_machines(&mut app.state, host_machine_id, &ids);
    let mut changed = !removed.is_empty();
    clear_removed_machine_ui(app, host_machine_id, &ids, &mut changed);
    if app.kvm.console.as_ref().is_some_and(|c| {
        c.machine_id == host_machine_id && names_before.iter().any(|n| n == &c.vm)
    }) {
        app.kvm.console = None;
        changed = true;
    }
    if changed {
        app.mark_dirty();
    }
    removed
}

#[cfg(test)]
mod tests {
    use super::*;

    fn session_with_stage(stage: AutoLoginStage) -> ConsoleSession {
        ConsoleSession {
            machine_id: "h".into(),
            machine_name: "host".into(),
            vm: "vm1".into(),
            job_id: 1,
            term: crate::app::TermBuf::with_cap(0),
            input: String::new(),
            pwd_mode: false,
            local_echo: false,
            auto_login: stage,
            cred_user: "tester".into(),
            cred_pass: "Vm123456".into(),
            login_tail: String::new(),
        }
    }

    // 控制台远端命令：--force 接管僵尸串口会话 + 退出码 1 时重试（干净退出/被杀不重试）；
    // 整体 bash -c 提权（不能是 wrap_final 的直跑单命令——循环里有分号）
    #[test]
    fn console_remote_cmd_retries_on_busy_serial() {
        let cmd = console_remote_cmd("r1", true);
        assert!(cmd.contains("while [ $n -lt 3 ]"), "最多重试 3 次: {cmd}");
        assert!(cmd.contains("virsh console --force r1"), "强制接管旧会话: {cmd}");
        assert!(cmd.contains("exit $rc"), "透传真实退出码: {cmd}");
        assert!(cmd.starts_with("sudo -S -p '' -E bash -c "), "非 root 经 sudo 提权: {cmd}");
        // 循环体整体在 bash -c 的单引号里，外层拆不开
        let inner = cmd.strip_prefix("sudo -S -p '' -E ").unwrap();
        assert!(inner.starts_with("bash -c '"), "必须是整体 bash -c: {cmd}");

        // root 直登：不要 sudo 层
        let plain = console_remote_cmd("r1", false);
        assert!(plain.starts_with("bash -c '"), "root 直登无 sudo: {plain}");
        assert!(!plain.contains("sudo"), "root 直登无 sudo: {plain}");

        // 带空格的 VM 名：内层引号经转义后依然整体包在 bash -c 里
        let quoted = console_remote_cmd("vm 1", true);
        assert!(quoted.contains("'vm 1'"), "特殊字符 VM 名要引号包裹: {quoted}");
    }

    // 点「自动登录」：提示符已在屏幕尾部 → 立即推进、不发唤醒回车；
    // 串口安静（屏幕上没有 login:）→ 返回需要回车唤醒的标记
    #[test]
    fn start_auto_login_nudges_when_no_login_prompt_yet() {
        let mut s = session_with_stage(AutoLoginStage::Off);
        let (lines, nudge) = s.start_auto_login("tester".into(), "Vm123456".into(), "kernel boot output\r\n");
        assert!(lines.is_empty(), "没有 login: 提示就没有可立即发送的行");
        assert!(nudge, "串口安静时要发回车唤醒 getty");
        assert_eq!(s.auto_login, AutoLoginStage::WaitUser);

        // login: 已显示 → 立即发用户名、进入等密码阶段，不需要唤醒
        let mut s2 = session_with_stage(AutoLoginStage::Off);
        let (lines2, nudge2) = s2.start_auto_login("tester".into(), "Vm123456".into(), "r1 login: ");
        assert_eq!(lines2, vec!["tester\n"]);
        assert!(!nudge2);
        assert_eq!(s2.auto_login, AutoLoginStage::WaitPass);
    }

    // 自动登录凭据解析：VM 没 IP/没登记时兜底用创建时记录的凭据（kvm-create 自动记录）；
    // 已登记的装机目标优先（用户可能后来改过密码）
    #[test]
    fn login_cred_falls_back_to_created_creds() {
        use crate::model::{AppState, AuthMethod, Machine, VmCreatedCred};
        let mut st = AppState::default();
        let mut host = Machine::new("host", "192.168.40.241");
        host.id = "h".into();
        st.machines = vec![host];
        st.vm_created_creds.push(VmCreatedCred {
            host_machine_id: "h".into(),
            vm_name: "r1".into(),
            username: "ubuntu".into(),
            password: "Vm123456".into(),
            password_in_keychain: false,
        });

        // VM 还没拿到 IP（清单里没有）→ 匹配不到登记机器，兜底到创建凭据
        let empty_inv: BTreeMap<String, Vec<VmInfo>> = BTreeMap::new();
        assert_eq!(
            login_cred_for_vm(&st, &empty_inv, "h", "r1"),
            Some(("ubuntu".into(), "Vm123456".into()))
        );

        // 有 IP 且已登记 → 优先用登记机器的当前凭据，不用创建时的旧值
        let mut inv: BTreeMap<String, Vec<VmInfo>> = BTreeMap::new();
        inv.insert(
            "h".into(),
            vec![VmInfo {
                name: "r1".into(),
                state: "running".into(),
                ip: "192.168.122.50/24".into(),
                mac: String::new(),
                disk: String::new(),
            }],
        );
        let mut m = Machine::new("r1", "192.168.122.50");
        m.username = "dev".into();
        m.auth = AuthMethod::Password { password: "NewPass".into() };
        st.machines.push(m);
        assert_eq!(
            login_cred_for_vm(&st, &inv, "h", "r1"),
            Some(("dev".into(), "NewPass".into()))
        );
    }

    #[test]
    fn auto_login_flow() {
        let mut s = session_with_stage(AutoLoginStage::WaitUser);
        // login: 提示 → 发用户名；grep 的输出带 ANSI 色也要能识别
        let got = s.feed_login_probe("vm1 login: ");
        assert_eq!(got, vec!["tester\n"]);
        assert_eq!(s.auto_login, AutoLoginStage::WaitPass);
        // Password: 提示 → 发密码
        let got = s.feed_login_probe("Password: ");
        assert_eq!(got, vec!["Vm123456\n"]);
        assert_eq!(s.auto_login, AutoLoginStage::Done);
        // Done 之后不再自动发送
        assert!(s.feed_login_probe("login: ").is_empty());
    }

    #[test]
    fn auto_login_prompt_split_across_chunks() {
        let mut s = session_with_stage(AutoLoginStage::WaitUser);
        assert!(s.feed_login_probe("vm1 log").is_empty());
        assert_eq!(s.feed_login_probe("in: "), vec!["tester\n"]);
    }

    #[test]
    fn auto_login_off_sends_nothing() {
        let mut s = session_with_stage(AutoLoginStage::Off);
        assert!(s.feed_login_probe("login: Password: ").is_empty());
    }

    #[test]
    fn plain_ip_strips_cidr() {
        assert_eq!(plain_ip("192.168.122.117/24"), "192.168.122.117");
        assert_eq!(plain_ip("10.0.0.5"), "10.0.0.5");
        assert_eq!(plain_ip(" 172.16.0.9/16 "), "172.16.0.9");
    }

    #[test]
    fn parse_inventory_basic() {
        let out = "other output
---VMINV---
vm1|running|192.168.122.117/24|52:54:00:8d:b1:06|2.4G
vm4|shut off|||N/A
---STORAGE---
/dev/sda3 98G 12G 81G 13% /var/lib/libvirt/images
";
        let vms = parse_inventory(out);
        assert_eq!(vms.len(), 2);
        assert_eq!(vms[0].name, "vm1");
        assert_eq!(vms[0].state, "running");
        assert_eq!(vms[0].ip, "192.168.122.117/24");
        assert_eq!(vms[0].mac, "52:54:00:8d:b1:06");
        assert_eq!(vms[0].disk, "2.4G");
        assert_eq!(vms[1].state, "shut off");
        assert!(vms[1].ip.is_empty());
        assert_eq!(vms[1].disk, "N/A");
        assert_eq!(parse_storage(out), "/dev/sda3 98G 12G 81G 13% /var/lib/libvirt/images");
    }

    #[test]
    fn parse_inventory_old_format() {
        // 兼容旧版四列输出（无磁盘列）
        let out = "---VMINV---\nvm1|running|192.168.122.5/24|52:54:00:aa:bb:cc\n";
        let vms = parse_inventory(out);
        assert_eq!(vms.len(), 1);
        assert_eq!(vms[0].disk, "");
        assert_eq!(parse_storage(out), "");
    }

    #[test]
    fn parse_inventory_empty() {
        assert!(parse_inventory("---VMINV---\n").is_empty());
        assert!(parse_inventory("virsh: command not found").is_empty());
    }

    #[test]
    fn inventory_command_runs_the_script_subcommand() {
        // 清单逻辑在脚本里，GUI 只跑子命令；密码不在命令行上（sudo -S 从 stdin 读）
        assert_eq!(
            inventory_command(),
            "bash \"$HOME/.config/linux-setup-gui/kvm-setup.sh\" inventory"
        );
        assert_eq!(
            crate::steps::schema::wrap_final(&inventory_command(), true, false),
            "sudo -S -p '' -E bash \"$HOME/.config/linux-setup-gui/kvm-setup.sh\" inventory"
        );
        // 内嵌的脚本确实带这个子命令（exe 与脚本一起发布，两边不能各走各的）
        let body = crate::scripts::KVM_SETUP;
        let start = body.find("do_inventory() {").expect("do_inventory defined");
        let body = &body[start..];
        assert!(body.contains("INV_BEGIN") && body.contains("SECTIONS_END"));
        assert!(crate::scripts::KVM_SETUP.contains("inventory) do_inventory"));
    }

    #[test]
    fn inventory_complete_rejects_failed_and_truncated_output() {
        let good = "---VMINV---\n---STORAGE---\n---BRIDGES---\n---END---\n";
        assert!(inventory_complete(good).is_ok());
        // 命令没跑成（脚本缺失、远端 bash 报错）：没有清单段标记
        assert!(inventory_complete("bash: kvm-setup.sh: No such file or directory").is_err());
        assert!(inventory_complete("").is_err());
        // 输出被截断（SSH 半路断开）：有开头、没收尾
        assert!(inventory_complete("---VMINV---\nvm1|running|||\n---STORAGE---\n").is_err());
    }

    #[test]
    fn inventory_empty_error_is_distinguished_from_zero_vms() {
        let clean = "---VMINV---\n---STORAGE---\n---BRIDGES---\n---END---\n";
        assert!(inventory_complete(clean).is_ok());
        assert!(!inventory_empty_due_to_error(clean), "真 0 台 VM 可以覆盖缓存");
        // 脚本在 virsh 缺失/失败时打的 warn 行：空清单不可信，保留上次数据
        assert!(inventory_empty_due_to_error(
            "[warn] virsh not found - no KVM stack on this host\n---VMINV---\n---END---\n"
        ));
        assert!(inventory_empty_due_to_error(
            "[warn] 'virsh list' failed (exit 1, libvirt: inactive) - list left empty\n---VMINV---\n---END---\n"
        ));
    }

    #[test]
    fn parse_bridges_stop_at_end_marker() {
        let out = "---VMINV---\n---BRIDGES---\nbr0\nvirbr0\n---END---\n";
        assert_eq!(parse_bridges(out), vec!["br0", "virbr0"]);
        // 旧版内联命令的输出没有收尾标记，照样能解析
        assert_eq!(parse_bridges("---BRIDGES---\nbr0\n"), vec!["br0"]);
        // 收尾标记绝不能被当成一个叫 "---END---" 的网桥
        assert!(!parse_bridges(out).iter().any(|b| b.starts_with("---")));
    }

    #[test]
    fn parse_os_variants_prefers_machine_block() {
        // 新脚本: 末尾 ---OSIDS--- 块里就是全部候选（每行一个），横幅行不可能混进来
        let out = "== OS variants (-o) known to this host, common families ==\n\
                   ubuntu24.04 | Ubuntu 24.04 LTS | 24.04\n\
                   \n\
                   Example: sudo bash kvm-setup.sh create -n vm1 --cloud -o ubuntu24.04\n\
                   ---OSIDS---\nalmalinux9\nubuntu24.04\nubuntu24.04\n---END---\n";
        assert_eq!(parse_os_variants(out), vec!["almalinux9", "ubuntu24.04"]);
        // 块在但是空的: 就是"没有候选"，不再回头去上面的横幅里猜
        let empty = "ubuntu24.04 | Ubuntu 24.04 LTS\n---OSIDS---\n---END---\n";
        assert!(parse_os_variants(empty).is_empty());
        // 块在、收尾标记丢了（输出截断）: 已经到的行照常可用
        assert_eq!(
            parse_os_variants("---OSIDS---\nwin11\nfedora44\n"),
            vec!["win11", "fedora44"]
        );
    }

    #[test]
    fn parse_os_variants_keeps_new_ubuntu_ids() {
        let out = "---OSIDS---\nrocky-unknown\nubuntu-lts-latest\nubuntu25.10\nubuntu25.04\nubuntu24.10\nubuntu24.04\n---END---\n";
        assert_eq!(
            parse_os_variants(out),
            vec![
                "rocky-unknown",
                "ubuntu-lts-latest",
                "ubuntu25.10",
                "ubuntu25.04",
                "ubuntu24.10",
                "ubuntu24.04"
            ]
        );
    }

    #[test]
    fn parse_os_variants_tolerates_trailing_commas() {
        // 真机踩过的坑（91-log.txt）：没装 osinfo-tools 的宿主机走 virt-install 4.x，
        // --osinfo list 每行是 "id, 别名"；v1.17 脚本只取行首字段，带别名的 ID
        // 全拖着尾逗号——almalinux 没别名幸存，ubuntu 整族被 GUI 校验挡掉。
        // v1.18 脚本会拆干净，但 GUI 端也要兜底清洗旧脚本/自定义脚本的输出
        let out = "---OSIDS---\nalmalinux10\nubuntu-lts-latest,\nubuntu25.10,\nubuntu25.04,\n---END---\n";
        assert_eq!(
            parse_os_variants(out),
            vec!["almalinux10", "ubuntu-lts-latest", "ubuntu25.10", "ubuntu25.04"]
        );
        // 块缺失时的旧脚本回退路径：同样从 "id, 别名" 行取回主 ID
        let legacy = "ubuntu24.04, ubuntunoble\nalmalinux9 | AlmaLinux 9 | 9\n";
        assert_eq!(parse_os_variants(legacy), vec!["ubuntu24.04", "almalinux9"]);
    }

    #[test]
    fn parse_os_variants_three_formats_and_banners() {
        // osinfo-query 表格 + 横幅行（应全部过滤）
        let out = "== OS variants (-o) known to this host, common families ==\n\
                   (full power: any OS can be installed)\n\
                   ubuntu24.04 | Ubuntu 24.04 LTS | 24.04\n\
                   debian12    | Debian 12       | 12\n\
                   win11       | Microsoft Windows 11 | 11\n\
                   \n\
                   Full list: osinfo-query os\n\
                   Example: sudo bash kvm-setup.sh create -n vm1 -o ubuntu24.04\n";
        assert_eq!(parse_os_variants(out), vec!["ubuntu24.04", "debian12", "win11"]);
        // virt-install --osinfo list（4.x）：一行一个 id
        assert_eq!(
            parse_os_variants("ubuntu24.04\nubuntu22.04\nfedora40\n"),
            vec!["ubuntu24.04", "ubuntu22.04", "fedora40"]
        );
        // 旧版 --os-variant list：`id : 名称`
        assert_eq!(
            parse_os_variants("ubuntu20.04 : Ubuntu 20.04\nwin10 : Microsoft Windows 10\n"),
            vec!["ubuntu20.04", "win10"]
        );
        // 全是横幅/提示 → 空
        assert!(parse_os_variants("(none matched)\nFull list: osinfo-query os\n").is_empty());
    }

    #[test]
    fn parse_bridges_and_full_inventory_output() {
        // 完整清单输出（VM+存储+网桥三段）互不串扰
        let out = "---VMINV---\nvm1|running|52:54:00:aa:bb|52:54:00:aa:bb|2.0G\n\
                   ---STORAGE---\n/dev/sda3 98G 12G 81G 13% /var/lib/libvirt/images\n\
                   ---BRIDGES---\nbr0\nvirbr0\n";
        assert_eq!(parse_inventory(out).len(), 1);
        assert_eq!(
            parse_storage(out),
            "/dev/sda3 98G 12G 81G 13% /var/lib/libvirt/images"
        );
        assert_eq!(parse_bridges(out), vec!["br0", "virbr0"]);
    }

    #[test]
    fn parse_bridges_absent_marker_and_empty_section() {
        // 段缺失（旧格式/命令失败）→ 空；调用方用标记存在与否区分"未探测"与"无网桥"
        assert!(parse_bridges("virsh: command not found").is_empty());
        assert!(parse_bridges("---VMINV---\n---STORAGE---\n/dev/x 1\n").is_empty());
        // 段在但没有网桥（未做桥接、默认 NAT 网络也未启动）→ 空表
        assert!(parse_bridges("---VMINV---\n---BRIDGES---\n").is_empty());
    }

    #[test]
    fn parse_storage_does_not_leak_bridges_section() {
        // df 无输出（镜像目录不存在）时不能把 ---BRIDGES--- 段的内容当存储行
        let out = "---VMINV---\n---STORAGE---\n---BRIDGES---\nbr0\n";
        assert_eq!(parse_storage(out), "");
    }

    fn machine_for_host_filter(distro_id: &str, probe: Option<crate::model::ProbeReport>) -> crate::model::Machine {
        let mut m = crate::model::Machine::new("t", "127.0.0.1");
        m.distro = Some(crate::model::DistroInfo {
            id: distro_id.into(),
            ..Default::default()
        });
        m.probe = probe;
        m
    }

    fn probed(kvm_installed: bool, libvirtd: &str) -> Option<crate::model::ProbeReport> {
        Some(crate::model::ProbeReport {
            kvm_installed,
            libvirtd: libvirtd.into(),
            ..Default::default()
        })
    }

    #[test]
    fn kvm_host_filter_needs_qemu_and_libvirt_on_any_distro() {
        // 任何发行版（含国产衍生版、os-release 缺失的空 id）：已装 KVM + libvirt 可用 → 宿主机候选
        for id in ["ubuntu", "debian", "rocky", "fedora", "openEuler", "Kylin", ""] {
            assert!(is_kvm_host(&machine_for_host_filter(id, probed(true, "active"))), "distro {id:?}");
        }
        // qemu 在但 libvirt 没起来（包管理器半路失败/服务未启动的典型残留）→ 不刷出来
        assert!(!is_kvm_host(&machine_for_host_filter("rocky", probed(true, "inactive"))));
        // libvirt 状态未知（systemctl 无输出）→ 不刷出来
        assert!(!is_kvm_host(&machine_for_host_filter("ubuntu", probed(true, ""))));
        // 没装 KVM（如 NAT 段的普通 VM）→ 不刷出来，哪怕 libvirt 碰巧在跑
        assert!(!is_kvm_host(&machine_for_host_filter("ubuntu", probed(false, "active"))));
        // 未探测 → 不刷出来
        assert!(!is_kvm_host(&machine_for_host_filter("ubuntu", None)));
    }

    #[test]
    fn unlink_destroyed_vm_removes_linked_machine_and_cluster_membership() {
        use crate::model::{AppState, Machine, Role};
        let mut st = AppState::default();
        let mut host = Machine::new("host", "192.168.40.241");
        host.id = "h".into();
        let mut vm1 = Machine::new("vm1", "192.168.122.10");
        vm1.id = "vm1".into();
        vm1.jump_via = Some("h".into());
        vm1.role = Role::Worker;
        vm1.cluster_id = Some("c1".into());
        let mut vm2 = Machine::new("vm2", "192.168.122.11");
        vm2.id = "vm2".into();
        vm2.jump_via = Some("h".into());
        vm2.cluster_id = Some("c1".into());
        // 同名但挂在别的宿主机下：不能误删
        let mut other = Machine::new("vm1", "10.0.0.9");
        other.id = "other".into();
        other.jump_via = Some("h2".into());
        st.machines = vec![host, vm1, vm2, other];
        st.vm_created_creds.push(crate::model::VmCreatedCred {
            host_machine_id: "h".into(),
            vm_name: "vm1".into(),
            ..Default::default()
        });
        st.vm_created_creds.push(crate::model::VmCreatedCred {
            host_machine_id: "h".into(),
            vm_name: "vm2".into(),
            ..Default::default()
        });
        assert_eq!(
            linked_vm_machine_ids(&st.machines, "h", "vm1", "192.168.122.10"),
            vec!["vm1"]
        );
        let removed = unlink_destroyed_vm(&mut st, "h", "vm1", "192.168.122.10");
        assert_eq!(removed, vec!["vm1"]);
        assert!(st.machine("vm1").is_none(), "registered VM machine removed");
        assert!(st.machine("vm2").is_some(), "sibling VM stays");
        assert!(st.machine("other").is_some(), "same-name machine on another host stays");
        assert_eq!(st.vm_created_creds.len(), 1, "only this VM's created cred removed");
        assert_eq!(st.vm_created_creds[0].vm_name, "vm2");
    }

    // 早期删除 VM 时遗留的 vm1 等登记：清单刷新后应被识别为失效并可清理；
    // 还在清单里的 VM（按名字或 IP 匹配）与其他宿主机的子机不能误删
    #[test]
    fn stale_vm_machine_ids_finds_orphans_and_cleans_nested() {
        use crate::model::{AppState, Machine};
        let mut st = AppState::default();
        let mut host = Machine::new("host", "192.168.40.241");
        host.id = "h".into();
        let mut vm1 = Machine::new("vm1", "192.168.122.10");
        vm1.id = "vm1".into();
        vm1.jump_via = Some("h".into());
        let mut renamed = Machine::new("mybox", "192.168.122.12");
        renamed.id = "renamed".into();
        renamed.jump_via = Some("h".into());
        let mut vm2 = Machine::new("vm2", "192.168.122.11");
        vm2.id = "vm2".into();
        vm2.jump_via = Some("h".into());
        vm2.cluster_id = Some("c1".into());
        let mut nested = Machine::new("x1", "192.168.122.20");
        nested.id = "x1".into();
        nested.jump_via = Some("vm2".into());
        let mut other = Machine::new("vm9", "10.0.0.9");
        other.id = "other".into();
        other.jump_via = Some("h2".into());
        st.machines = vec![host, vm1, renamed, vm2, nested, other];

        let vms = vec![
            VmInfo {
                name: "vm1".into(),
                state: "running".into(),
                ip: "192.168.122.10/24".into(),
                mac: String::new(),
                disk: String::new(),
            },
            VmInfo {
                name: "vm3".into(),
                state: "shut off".into(),
                ip: "192.168.122.12/24".into(),
                mac: String::new(),
                disk: String::new(),
            },
        ];
        let ids = stale_vm_machine_ids(&st.machines, "h", &vms);
        assert!(ids.contains(&"vm2".to_string()), "deleted VM machine is stale");
        assert!(ids.contains(&"x1".to_string()), "child of stale machine is stale");
        assert!(!ids.contains(&"vm1".to_string()), "live VM machine kept by name");
        assert!(!ids.contains(&"renamed".to_string()), "live VM machine kept by IP");
        assert!(!ids.contains(&"other".to_string()), "other host's child kept");

        let removed = remove_vm_machines(&mut st, "h", &ids);
        assert!(removed.contains(&"vm2".to_string()) && removed.contains(&"x1".to_string()));
        assert!(st.machine("vm1").is_some());
        assert!(st.machine("renamed").is_some());
        assert!(st.machine("other").is_some());
        assert!(st.machine("vm2").is_none());
        assert!(st.machine("x1").is_none());
    }

    // "未列入"只点名与 KVM 有关的机器：去掉发行版过滤后，普通机器不能再进这一行
    #[test]
    fn kvm_batch_whitelist_excludes_dangerous_and_per_vm_steps() {
        use super::{kvm_batch_disabled_reason, kvm_selected_batch_steps, kvm_step_batchable};
        use crate::steps::builtin;

        for sid in ["kvm-img-url", "kvm-create", "kvm-list"] {
            assert!(kvm_step_batchable(sid), "{sid} should be batchable");
        }
        for sid in [
            "kvm-destroy",
            "kvm-uninstall",
            "kvm-bridge",
            "kvm-natrange",
            "kvm-unbridge",
            "kvm-start",
            "kvm-stop",
            "kvm-snapshot",
            "kvm-clone",
        ] {
            assert!(!kvm_step_batchable(sid), "{sid} must not be batchable");
            assert!(kvm_batch_disabled_reason(sid).is_some(), "{sid} needs a reason");
        }
        let reg = builtin::builtin_steps();
        let mut m = crate::model::Machine::new("h", "10.0.0.1");
        for sid in [
            "kvm-img-url",
            "kvm-create",
            "kvm-list",
            "kvm-destroy",
            "kvm-bridge",
            "kvm-start",
        ] {
            m.enabled_steps.insert(sid.into());
        }
        assert_eq!(
            kvm_selected_batch_steps(&reg, &m),
            vec!["kvm-img-url", "kvm-create", "kvm-list"],
            "registry order, whitelist only"
        );
    }

    #[test]
    fn not_ready_lists_only_kvm_related_machines() {
        use std::collections::BTreeMap;

        let failed = BTreeMap::from([
            ("h1".to_string(), "SSH 连接超时".to_string()),
            ("pc".to_string(), "SSH 连接超时".to_string()),
        ]);

        // 装了 qemu 但 libvirtd 没起来 → 点名，带状态
        let mut m = machine_for_host_filter("rocky", probed(true, "inactive"));
        m.id = "h2".into();
        assert_eq!(kvm_not_ready_reason(&failed, &m).as_deref(), Some("libvirtd inactive"));

        // 状态未知也点名，措辞是"未运行"
        m.probe = probed(true, "");
        assert_eq!(kvm_not_ready_reason(&failed, &m).as_deref(), Some("libvirtd 未运行"));

        // 曾是宿主机、最近一轮探测连不上 → 点名，带原因
        let mut m = machine_for_host_filter("ubuntu", probed(true, "active"));
        m.id = "h1".into();
        assert_eq!(kvm_not_ready_reason(&failed, &m).as_deref(), Some("SSH 连接超时"));

        // 宿主机且探测正常 → 不列
        m.id = "ok".into();
        assert_eq!(kvm_not_ready_reason(&failed, &m), None);

        // 没装 KVM 的机器 → 不列，哪怕 libvirt 没起来
        assert_eq!(kvm_not_ready_reason(&failed, &machine_for_host_filter("ubuntu", probed(false, "inactive"))), None);

        // 没装 KVM 的机器连不上 → 与 KVM 无关，不列
        let mut m = machine_for_host_filter("ubuntu", probed(false, ""));
        m.id = "pc".into();
        assert_eq!(kvm_not_ready_reason(&failed, &m), None);

        // 从未探测过的 → 不列
        assert_eq!(kvm_not_ready_reason(&failed, &machine_for_host_filter("ubuntu", None)), None);
    }

    #[test]
    fn kvm_step_groups_cover_all_non_basic_steps_once() {
        use super::{kvm_grouped_steps, kvm_step_batchable};
        use crate::steps::builtin;
        let reg = builtin::builtin_steps();
        let groups = kvm_grouped_steps(&reg);
        let mut seen = std::collections::BTreeSet::new();
        for (_, _, steps) in &groups {
            for s in steps {
                assert!(seen.insert(s.id.clone()), "{} appears in multiple groups", s.id);
                assert!(!builtin::is_kvm_basic_step(&s.id), "{} is a wizard step", s.id);
            }
        }
        for s in &reg {
            if s.id.starts_with("kvm-") && !builtin::is_kvm_basic_step(&s.id) {
                assert!(seen.contains(&s.id), "{} missing from KVM step groups", s.id);
            }
        }
        let create_group = groups.iter().find(|(t, _, _)| *t == "创建虚拟机").unwrap();
        assert!(create_group.2.iter().any(|s| s.id == "kvm-create"));
        for s in &create_group.2 {
            assert!(kvm_step_batchable(&s.id), "创建虚拟机 group only has batchable steps");
        }
    }
}
