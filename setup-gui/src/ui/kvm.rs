//! KVM 管理页（Ubuntu 宿主机）。
//!
//! 除脚本封装的动作外，本页内置「虚拟机清单」：
//! 组合 virsh list --all --name / domstate / domifaddr / 磁盘文件大小 拉取
//! 名称|状态|IP|MAC|磁盘，外加宿主存储余量一行、网桥列表一段（创建虚拟机的
//! 网络下拉据此置灰未创建的桥）；行按钮下发
//! 启动/关机/控制台/快照/克隆/删除（删除可选先打快照，仍走红色确认）。
//! 串行控制台 = virsh console 经既有 PTY 作业系统（任务历史/取消白送）。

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
    /// 删除 VM 前先自动打快照
    pub snap_before_destroy: bool,
    /// 宿主机活性探测在途的 machine_id（「重测」触发，防止叠加下发）
    pub host_probing: std::collections::BTreeSet<String>,
    /// machine_id -> 最近一轮探测失败原因（SSH 不可达等）；下拉据此临时移出该机
    pub probe_failed: BTreeMap<String, String>,
    /// machine_id -> os-variant 候选（kvm-oslist 输出的解析结果；
    /// 创建虚拟机的 os-variant 参数据此变下拉。运行时缓存，重启后重跑 oslist 即刷新）
    pub os_variants: BTreeMap<String, Vec<String>>,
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
    /// 磁盘文件占用（ls -lh 的可读大小；N/A = 没找到约定路径的 qcow2）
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
}

/// 从创建记录里取该 VM 当时用的账号密码（宿主机 machine_id + VM 名）。
/// 已按 IP 登记过的 Machine 优先级更高，沿用用户后来手工改过的凭据。
fn find_created_cred(app: &App, host_machine_id: &str, vm_name: &str) -> Option<(String, String)> {
    app.state
        .vm_created_creds
        .iter()
        .find(|c| c.host_machine_id == host_machine_id && c.vm_name == vm_name)
        .map(|c| (c.username.clone(), c.password.clone()))
        .filter(|(_, pass)| !pass.is_empty())
}

/// 从宿主机 + VM 名找到已存的 VM 登录凭据（按 VM 纯 IP 匹配 Machine）
fn find_vm_cred(app: &App, host_machine_id: &str, vm_name: &str) -> Option<(String, String)> {
    let ip = app
        .kvm
        .inventory
        .get(host_machine_id)?
        .iter()
        .find(|v| v.name == vm_name)
        .map(|v| plain_ip(&v.ip).to_string())?;
    let m = app
        .state
        .machines
        .iter()
        .find(|m| plain_ip(&m.host) == ip)?;
    let pass = m.login_password()?.to_string();
    if pass.is_empty() {
        return None;
    }
    Some((m.username.clone(), pass))
}

pub struct CloneDialog {
    pub machine_id: String,
    pub vm: String,
    pub dst: String,
}

/// 清单组合命令：每台 VM 一行 `名称|状态|IP|MAC|磁盘`，末尾 ---STORAGE--- 存储行、
/// ---BRIDGES--- 网桥行（创建虚拟机的网络下拉据此判断 br0 是否已创建）。
/// 网桥用 sysfs 直读（/sys/class/net/*/bridge 存在即网桥），不依赖 virsh，
/// libvirtd 抖动时也拿得到
pub const VM_INVENTORY_CMD: &str = r#"echo '---VMINV---'; for vm in $(virsh list --all --name 2>/dev/null | grep -v '^$'); do state=$(virsh domstate "$vm" 2>/dev/null); line=$(virsh domifaddr "$vm" 2>/dev/null | awk '/ipv4/ {print $2, $4; exit}'); mac=$(echo $line | awk '{print $1}'); ip=$(echo $line | awk '{print $2}'); disk=$(ls -lh /var/lib/libvirt/images/$vm.qcow2 2>/dev/null | awk '{print $5}'); echo "$vm|$state|$ip|$mac|${disk:-N/A}"; done; echo '---STORAGE---'; df -h /var/lib/libvirt/images 2>/dev/null | tail -1; echo '---BRIDGES---'; for d in $(ls /sys/class/net 2>/dev/null); do [ -d "/sys/class/net/$d/bridge" ] && echo "$d"; done; true"#;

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
/// 返回空只表示"段内没有网桥"；"段缺失"（旧格式/命令失败）由调用方用
/// 输出里是否含 ---BRIDGES--- 标记区分，二者语义不同：前者可置灰桥接项，后者保持静态选项
pub fn parse_bridges(out: &str) -> Vec<String> {
    let body = out.split("---BRIDGES---").nth(1).unwrap_or("");
    body.lines()
        .map(str::trim)
        .filter(|l| !l.is_empty())
        .map(|l| l.to_string())
        .collect()
}

/// 从 oslist 输出提取 os-variant 短 ID，供创建虚拟机的下拉候选。
/// 兼容三种输出（kvm-setup.sh oslist 的三个分支）：
/// * osinfo-query os 表格：`ubuntu24.04 | Ubuntu 24.04 LTS | 24.04`
/// * virt-install --osinfo list（4.x）：一行一个 id
/// * virt-install --os-variant list（2.x 旧版）：`ubuntu20.04 : Ubuntu 20.04`
/// 横幅/提示行（== 开头、(none matched)、Full list: 等）不含合法短 ID
/// （小写字母/数字 + .-_ 组合），按这个特征天然过滤，无需逐行枚举。
pub fn parse_os_variants(out: &str) -> Vec<String> {
    let mut ids: Vec<String> = Vec::new();
    for line in out.lines() {
        // osinfo-query 表格取 | 前第一列；其余格式取行首 token
        let first = line.trim().split('|').next().unwrap_or("");
        let token = first.split_whitespace().next().unwrap_or("");
        let token = token.trim_end_matches(':');
        let ok = !token.is_empty()
            && token.len() <= 32
            && token.chars().next().is_some_and(|c| c.is_ascii_lowercase() || c.is_ascii_digit())
            && token.chars().all(|c| {
                c.is_ascii_lowercase() || c.is_ascii_digit() || c == '.' || c == '-' || c == '_'
            });
        if ok && !ids.iter().any(|i| i == token) {
            ids.push(token.to_string());
        }
    }
    ids
}

/// 步骤参数的动态下拉候选（None = 没有候选，回退手输文本框）。
/// 返回 (值, 显示标签)：
/// * kvm-create 的 osvar：候选来自该宿主机「列出可用 os-variant」的解析结果
/// * kvm-bridge 的 iface：探测到的网卡（排除 lo），标签带 IP；探测过才给
pub(crate) fn param_dynamic_options(
    app: &App,
    machine_id: &str,
    step_id: &str,
    key: &str,
) -> Option<Vec<(String, String)>> {
    match (step_id, key) {
        ("kvm-create", "osvar") => app
            .kvm
            .os_variants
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
        _ => None,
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
        _ => None,
    }
}

/// 下发清单刷新作业
pub fn refresh_inventory(app: &mut App, machine_id: &str) {
    let Some(m) = app.state.machine(machine_id).cloned() else { return };
    let use_sudo = !m.root_login();
    let cmd = crate::steps::schema::wrap_final(VM_INVENTORY_CMD, use_sudo, false);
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
    app.kvm.inventory_loading = true;
    app.spawn_raw(m, "刷新虚拟机清单".into(), "kvm-inventory".into(), req, vec![]);
}

/// 打开某 VM 的串行控制台（virsh console，PTY 交互；Ctrl+] 或「断开」退出）
pub(crate) fn open_console(app: &mut App, machine_id: &str, vm: &str) {
    if app.kvm.console.is_some() {
        app.toast("已有控制台会话，请先断开它");
        return;
    }
    let Some(m) = app.state.machine(machine_id).cloned() else { return };
    let machine_name = m.name.clone();
    let use_sudo = !m.root_login();
    let inner = format!("virsh console {}", crate::util::shell_quote(vm));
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

/// KVM 宿主机候选：Ubuntu 且探测到 qemu 已装 + libvirtd 运行中。
/// 只装了 Ubuntu、没装 KVM 的机器（例如 NAT 段的普通 VM）不应出现在宿主机下拉里；
/// 只看 qemu 二进制还不够——apt 半路失败/服务没起来的机器 qemu 也在，
/// 选中后 virsh 查不到任何东西，会被误判成"宿主机上的 VM 清单丢失"。
/// KVM 页的全部功能（清单/生命周期/控制台）都走 virsh↔libvirtd，
/// 所以判定标准就是"libvirtd 活着"。
/// 安装入口在装机向导（kvm-install 完成——无论成败——GUI 都会自动重探测刷新本判定）。
pub(crate) fn is_kvm_host(m: &crate::model::Machine) -> bool {
    let ubuntu = m.distro.as_ref().map(|d| d.id == "ubuntu").unwrap_or(false);
    let Some(p) = m.probe.as_ref() else { return false };
    ubuntu && p.kvm_installed && p.libvirtd == "active"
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
    let ids: Vec<String> = app
        .state
        .machines
        .iter()
        // 候选 = Ubuntu 或未探测（已知非 Ubuntu 的永远当不了宿主机，不浪费连接）
        .filter(|m| m.distro.as_ref().map_or(true, |d| d.id == "ubuntu"))
        .map(|m| m.id.clone())
        .collect();
    if ids.is_empty() {
        return;
    }
    for id in ids {
        app.kvm.host_probing.insert(id.clone());
        app.launch_host_probe(&id);
    }
}

pub(crate) fn render(app: &mut App, ui: &mut egui::Ui) {
    // 未列入提示：Ubuntu 但未达标，或最近一轮探测失败的机器，带原因——
    // "vm2 装了怎么不出现"（快照过期）和"91 连不上怎么还在"（已移出）在这里一目了然
    let not_ready: Vec<String> = app
        .state
        .machines
        .iter()
        .filter(|m| m.distro.as_ref().map(|d| d.id == "ubuntu").unwrap_or(false))
        .filter(|m| !is_kvm_host(m) || app.kvm.probe_failed.contains_key(&m.id))
        .map(|m| {
            if let Some(reason) = app.kvm.probe_failed.get(&m.id) {
                return format!("{}（{reason}）", m.name);
            }
            let why = match m.probe.as_ref() {
                None => "未探测".to_string(),
                Some(p) if !p.kvm_installed => "未装 KVM".to_string(),
                Some(p) => format!(
                    "libvirtd {}",
                    if p.libvirtd.is_empty() { "未运行" } else { p.libvirtd.as_str() }
                ),
            };
            format!("{}（{}）", m.name, why)
        })
        .collect();

    let mut retest = false;
    // 机器选择：仅列 达标（Ubuntu + qemu + libvirtd 运行中）且本轮探测未失败的宿主机
    ui.horizontal(|ui| {
        ui.label("宿主机：");
        let ubuntu: Vec<_> = app
            .state
            .machines
            .iter()
            .filter(|m| is_kvm_host(m) && !app.kvm.probe_failed.contains_key(&m.id))
            .map(|m| (m.id.clone(), m.name.clone()))
            .collect();
        // 选中失效（探测后掉出下拉，如原选中的 91 变不可达）时自动改选第一台
        if !ubuntu.iter().any(|(id, _)| *id == app.kvm.machine_sel) {
            app.kvm.machine_sel = ubuntu.first().map(|(id, _)| id.clone()).unwrap_or_default();
        }
        if ubuntu.is_empty() {
            if !app.kvm.host_probing.is_empty() {
                ui.spinner();
                ui.label(egui::RichText::new("候选机检测中…").weak());
            } else {
                ui.label(
                    egui::RichText::new(
                        "（没有可用的 Ubuntu 宿主机——在「装机向导」执行「安装 KVM」后会自动重探测，达标即出现在这里）",
                    ).weak(),
                );
            }
            return;
        }
        egui::ComboBox::from_id_salt("kvm_machine")
            .selected_text(
                ubuntu
                    .iter()
                    .find(|(id, _)| *id == app.kvm.machine_sel)
                    .map(|(_, n)| n.as_str())
                    .unwrap_or("选择…"),
            )
            .show_ui(ui, |ui| {
                for (id, name) in &ubuntu {
                    ui.selectable_value(&mut app.kvm.machine_sel, id.clone(), name);
                }
            });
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
            ui.checkbox(&mut app.kvm.snap_before_destroy, "删除 VM 前先打快照");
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
            "成为宿主机的条件：Ubuntu + qemu 已装 + libvirtd 运行中（下拉只收 virsh 可用的机器）。\n\
             手动装过 KVM 的：选中该机 → 装机向导 → 点「重新执行探测」；\n\
             点本页「重测」手动检测一轮——连不上的移出下拉，恢复的自动回来"
        );
    }
    ui.separator();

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
    ui.separator();

    let registry = app.registry.clone();
    egui::ScrollArea::vertical().auto_shrink([false, false]).show(ui, |ui| {
        ui.label(
            egui::RichText::new("以下动作都经作业系统执行（任务历史/日志归档/取消可用）；\
            快照与克隆的详细参数展开卡片可见").weak().small(),
        );
        ui.add_space(2.0);
        for step in &registry {
            if !step.id.starts_with("kvm-") {
                continue;
            }
            // 基础四步（硬件检查/os-variant/osinfo 库/安装 KVM）已移入装机向导：
            // 没装 KVM 的机器在 KVM 页根本选不进下拉，装 KVM 的入口必须在向导
            if crate::steps::builtin::is_kvm_basic_step(&step.id) {
                continue;
            }
            crate::ui::wizard::step_card(app, ui, &machine_sel.clone(), step);
            ui.add_space(4.0);
        }
    });
}

fn inventory_section(app: &mut App, ui: &mut egui::Ui, machine_sel: &str) {
    ui.horizontal(|ui| {
        ui.heading("虚拟机清单");
        if app.kvm.inventory_loading {
            ui.spinner();
        }
        if ui.button("刷新").on_hover_text("virsh list + domstate + domifaddr + 磁盘大小 + df + 网桥列表").clicked() {
            refresh_inventory(app, machine_sel);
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

    let Some(vms) = app.kvm.inventory.get(machine_sel).cloned() else {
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
                                                    None => match find_created_cred(app, &mid, &vm.name) {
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
                                .small_button("删除")
                                .on_hover_text("永久删除 VM + 磁盘（不可恢复）")
                                .clicked()
                            {
                                set_step_param(app, &mid, "kvm-destroy", "name", &vm.name);
                                if app.kvm.snap_before_destroy {
                                    let tag = format!(
                                        "snap-{}",
                                        chrono::Local::now().format("%Y%m%d-%H%M%S")
                                    );
                                    app.confirm = Some(crate::app::ConfirmDialog {
                                        title: format!("删除虚拟机 {}（先打快照）", vm.name),
                                        body: format!(
                                            "将先打快照「{tag}」，成功后删除 VM「{}」的定义和磁盘（irreversible）。\n\
                                             快照失败则不会动原 VM。\n执行：kvm-setup.sh snapshot {} {tag} && kvm-setup.sh destroy {} -y",
                                            vm.name, vm.name, vm.name
                                        ),
                                        yes_label: "打快照并删除".into(),
                                        action: crate::app::ConfirmAction::SnapshotThenDestroy {
                                            machine_id: mid.clone(),
                                            vm: vm.name.clone(),
                                            tag,
                                        },
                                    });
                                } else {
                                    app.confirm = Some(crate::app::ConfirmDialog {
                                        title: format!("删除虚拟机 {}", vm.name),
                                        body: format!(
                                            "将删除 VM「{}」的定义和磁盘镜像（irreversible）。\n执行：kvm-setup.sh destroy {} -y",
                                            vm.name, vm.name
                                        ),
                                        yes_label: "确认删除".into(),
                                        action: crate::app::ConfirmAction::RunStep {
                                            machine_id: mid.clone(),
                                            step_id: "kvm-destroy".into(),
                                        },
                                    });
                                }
                            }
                        });
                        ui.end_row();
                    }
                });
        });
    ui.add_space(2.0);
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
                    .on_hover_text("用该 VM「记录凭据」里存的账号密码，在 login:/Password: 提示符处自动输入")
                    .clicked()
                {
                    auto_click = true;
                }
                if auto_stage != AutoLoginStage::Off {
                    let tip = match auto_stage {
                        AutoLoginStage::WaitUser => "等待 login: 提示…",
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
                if let Some((u, p)) = find_vm_cred(app, &host_mid, &vm) {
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
                    let immediate = app.kvm.console.as_mut().map(|c| {
                        c.cred_user = u;
                        c.cred_pass = p;
                        c.auto_login = AutoLoginStage::WaitUser;
                        c.login_tail.clear();
                        c.feed_login_probe(&tail) // 点按钮时 login: 已显示则立即推进
                    });
                    if let Some(lines) = immediate {
                        for line in lines {
                            let _ = app.jobs.send_stdin(job_id, &line);
                        }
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
    fn inventory_cmd_ends_successfully_without_bridges() {
        // 无网桥时最后一条 [ -d ... ] && echo 返回 1；末尾必须吞掉，否则清单明明
        // 解析成功，作业却被判失败（exit=1）。
        assert!(VM_INVENTORY_CMD.trim_end().ends_with("; true"));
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

    fn machine_for_host_filter(ubuntu: bool, probe: Option<crate::model::ProbeReport>) -> crate::model::Machine {
        let mut m = crate::model::Machine::new("t", "127.0.0.1");
        if ubuntu {
            m.distro = Some(crate::model::DistroInfo {
                id: "ubuntu".into(),
                ..Default::default()
            });
        }
        m.probe = probe;
        m
    }

    #[test]
    fn kvm_host_filter_requires_ubuntu_and_working_libvirtd() {
        use crate::model::ProbeReport;

        // Ubuntu + 已装 KVM + libvirtd 运行中 → 宿主机候选
        assert!(is_kvm_host(&machine_for_host_filter(
            true,
            Some(ProbeReport { kvm_installed: true, libvirtd: "active".into(), ..Default::default() }),
        )));
        // qemu 在但 libvirtd 没起来（apt 半路失败/服务未启动的典型残留）→ 不刷出来
        assert!(!is_kvm_host(&machine_for_host_filter(
            true,
            Some(ProbeReport { kvm_installed: true, libvirtd: "inactive".into(), ..Default::default() }),
        )));
        // libvirtd 状态未知（systemctl 无输出）→ 不刷出来
        assert!(!is_kvm_host(&machine_for_host_filter(
            true,
            Some(ProbeReport { kvm_installed: true, ..Default::default() }),
        )));
        // Ubuntu + 没装 KVM（如 vm2 这种 NAT VM）→ 不刷出来
        assert!(!is_kvm_host(&machine_for_host_filter(
            true,
            Some(ProbeReport { kvm_installed: false, libvirtd: "inactive".into(), ..Default::default() }),
        )));
        // Ubuntu + 未探测 → 不刷出来
        assert!(!is_kvm_host(&machine_for_host_filter(true, None)));
        // 非 Ubuntu + 装了 KVM → 保持原范围，不刷出来
        assert!(!is_kvm_host(&machine_for_host_filter(
            false,
            Some(ProbeReport { kvm_installed: true, libvirtd: "active".into(), ..Default::default() }),
        )));
    }
}
