//! 数据模型与持久化（state.json）。

use serde::{Deserialize, Serialize};
use std::collections::{BTreeMap, BTreeSet};
use std::path::Path;

pub type MachineId = String;

#[derive(Serialize, Deserialize, Clone, Debug, PartialEq)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum AuthMethod {
    Password { password: String },
    KeyFile { path: String, passphrase: Option<String> },
}

#[derive(Serialize, Deserialize, Clone, Copy, Debug, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum Role {
    ControlPlane,
    Worker,
    Standalone,
}

impl Role {
    pub fn label(&self) -> &'static str {
        match self {
            Role::ControlPlane => "控制面",
            Role::Worker => "Worker",
            Role::Standalone => "独立机器",
        }
    }
}

#[derive(Serialize, Deserialize, Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord)]
#[serde(rename_all = "snake_case")]
pub enum Family {
    Deb,
    Rhel,
}

impl Family {
    #[allow(dead_code)]
    pub fn label(&self) -> &'static str {
        match self {
            Family::Deb => "apt 系 (Debian/Ubuntu)",
            Family::Rhel => "yum/dnf 系 (Rocky/Alma)",
        }
    }
}

#[derive(Serialize, Deserialize, Clone, Debug, Default, PartialEq)]
pub struct DistroInfo {
    pub family: Option<Family>,
    pub id: String,
    pub version: String,
    pub codename: String,
    pub arch: String,
    pub pretty: String,
}

#[derive(Serialize, Deserialize, Clone, Debug, Default, PartialEq)]
#[serde(default)]
pub struct HealthReport {
    /// 真直连可达（已绕过机器自身的代理环境变量测得）
    pub direct_ok: bool,
    pub proxy_ok: bool,
    /// 机器自身配置了代理（环境变量 / apt 配置 / /etc/environment）
    pub has_proxy_env: bool,
    /// dockerd 的代理 drop-in 已写入（/etc/systemd/system/docker.service.d/proxy.conf）；
    /// Docker 组「容器代理配置」卡「无需执行」徽章的判定依据
    pub docker_proxy_dropin: bool,
    /// containerd 的代理 drop-in 已写入（/etc/systemd/system/containerd.service.d/proxy.conf）；
    /// K8s 组「容器代理配置」卡「无需执行」徽章的判定依据
    pub containerd_proxy_dropin: bool,
    pub detail: String,
    pub checked_at: String,
}

/// 单网卡 IPv4 信息（探测采集）
#[derive(Serialize, Deserialize, Clone, Debug, Default, PartialEq)]
pub struct NicInfo {
    pub iface: String,
    pub ipv4: String,
    pub state: String,
}

/// 单块物理磁盘（探测采集：lsblk TYPE=disk）
#[derive(Serialize, Deserialize, Clone, Debug, Default, PartialEq)]
pub struct DiskInfo {
    /// 设备名（如 sda、nvme0n1）
    pub name: String,
    /// 容量（lsblk 的人类可读值，如 100G、1.8T）
    pub size: String,
    /// 型号（可能为空：部分虚拟盘没有 MODEL）
    pub model: String,
}

/// 探测现状报告：硬件/系统属性 + 网卡/IP、软件源、Docker（探测步骤采集，随机器持久化）。
/// 硬件属性（CPU/内存/磁盘/主机名/内核）基本固定不变，缓存后右侧属性窗口直接展示。
/// #[serde(default)]：旧 state.json 里的 probe 缺新字段时按默认值补齐
#[derive(Serialize, Deserialize, Clone, Debug, Default, PartialEq)]
#[serde(default)]
pub struct ProbeReport {
    /// 主机名（uname -n）
    pub hostname: String,
    /// 内核版本（uname -r）
    pub kernel: String,
    /// CPU 型号（/proc/cpuinfo 的 model name，如 "Intel(R) Core(TM) i7-10700 CPU @ 2.90GHz"）
    pub cpu_model: String,
    /// 逻辑核数（nproc）
    pub cpu_cores: u32,
    /// 内存总量（字节，来自 /proc/meminfo MemTotal）
    pub mem_total_bytes: u64,
    /// 物理磁盘列表
    pub disks: Vec<DiskInfo>,
    /// 有 IPv4 地址的网卡列表
    pub nics: Vec<NicInfo>,
    /// 默认路由网卡 / 网关 / 本机源 IP（来自 `ip route get 1.1.1.1`）
    pub primary_iface: String,
    pub primary_gateway: String,
    pub primary_ip: String,
    /// 源判断：domestic（已国内）/ official（官方未换）/ unknown
    pub mirror_kind: String,
    /// 国内源供应商名（如 阿里云 / 清华 TUNA）；非国内为空
    pub mirror_provider: String,
    /// 采集到的源 URL 域名（前几个）
    pub mirror_hosts: Vec<String>,
    /// Docker 客户端版本串（如 "Docker version 27.5.1"）；空 = 未安装/不可用
    pub docker_version: String,
    /// /etc/docker/daemon.json 的 registry-mirrors
    pub docker_mirrors: Vec<String>,
    /// containerd 版本串首行（如 "containerd github.com/containerd/containerd v2.2.1 ..."）；
    /// 空 = 未安装/不可用。K8s 节点的 CRI 运行时，与 docker 可能只装其一或共存
    pub containerd_version: String,
    /// KVM：qemu 已安装
    pub kvm_installed: bool,
    /// KVM：/dev/kvm 存在（虚拟化模块已加载）
    pub kvm_dev: bool,
    /// libvirtd 状态：active / inactive / unknown
    pub libvirtd: String,
    /// 已定义的虚拟机数（virsh list --all）；None = 未能查询（无权限/未装 libvirt）
    pub vm_count: Option<u32>,
    /// 时区（timedatectl，如 Asia/Shanghai）；空 = 未采集
    pub timezone: String,
    /// NTP 已同步（NTPSynchronized=yes）
    pub ntp_synced: bool,
    /// chronyc tracking 摘要（如 "Stratum=3 Leap=Normal"）；空 = chrony 未装/不可用
    pub ntp_detail: String,
    pub checked_at: String,
}

impl ProbeReport {
    pub fn mirror_is_domestic(&self) -> bool {
        self.mirror_kind == "domestic"
    }

    /// containerd 版本是否 ≥ min_major.min_minor（kubeadm 需要 CRI v1，门槛 1.7）。
    /// 版本串形如 "containerd github.com/containerd/containerd v2.2.1 <hash>"，取第 3 段；
    /// 未装/格式不符返回 false（此时「安装 containerd」卡不应标「已安装」）
    pub fn containerd_version_at_least(&self, min_major: u32, min_minor: u32) -> bool {
        let ver = self
            .containerd_version
            .split_whitespace()
            .nth(2)
            .unwrap_or("")
            .trim_start_matches('v');
        let mut seg = ver.split('.');
        let (Some(major), Some(minor)) = (seg.next(), seg.next()) else {
            return false;
        };
        match (major.parse::<u32>(), minor.parse::<u32>()) {
            (Ok(ma), Ok(mi)) => ma > min_major || (ma == min_major && mi >= min_minor),
            _ => false,
        }
    }

    /// 摘要："源: 官方" / "源: 已国内(阿里云)" / "源: <域名>"
    pub fn mirror_summary(&self) -> String {
        match self.mirror_kind.as_str() {
            "domestic" => format!("源: 已国内({})", self.mirror_provider),
            "official" => "源: 官方".into(),
            _ => {
                if let Some(h) = self.mirror_hosts.first() {
                    format!("源: {h}")
                } else {
                    "源: 未识别".into()
                }
            }
        }
    }

    /// 摘要："时间: Asia/Shanghai · 已同步" / "时间: 未同步" / "时间: 未采集"
    pub fn time_summary(&self) -> String {
        if self.timezone.is_empty() && self.ntp_detail.is_empty() && !self.ntp_synced {
            return "时间: 未采集".into();
        }
        let tz = if self.timezone.is_empty() {
            String::new()
        } else {
            format!("{} · ", self.timezone)
        };
        format!("时间: {tz}{}", if self.ntp_synced { "已同步" } else { "未同步" })
    }

    /// 状态栏时间摘要：仅已同步时显示，未同步/未采集返回空串（整项隐藏）。
    /// 详情窗口与台账仍展示完整的 time_summary()，不丢失未同步信息
    pub fn status_bar_time_summary(&self) -> String {
        if self.ntp_synced {
            self.time_summary()
        } else {
            String::new()
        }
    }

    /// 状态栏 KVM 摘要：未装 qemu 返回空串（整项隐藏），已装才显示 libvirtd 与 VM 数
    pub fn status_bar_kvm_summary(&self) -> String {
        if !self.kvm_installed {
            return String::new();
        }
        let mut out = "KVM 已装".to_string();
        if !self.libvirtd.is_empty() && self.libvirtd != "active" {
            out.push_str(&format!(" · libvirtd {}", self.libvirtd));
        }
        if let Some(n) = self.vm_count {
            out.push_str(&format!(" · {n} 台 VM"));
        }
        out
    }

    /// 摘要："容器: docker 27.5.1 + containerd 2.2.1 · 加速器: 已配" /
    /// "容器: containerd 2.2.1" / "容器: docker 27.5.1"。
    /// 两者都未装返回空串——状态栏整项隐藏，详情/台账显示"未使用"。
    /// 加速器只在已配时展示（未配的细节放悬停提示，不上状态栏）
    pub fn container_summary(&self) -> String {
        let mut parts: Vec<String> = Vec::new();
        if !self.docker_version.is_empty() {
            let ver = self
                .docker_version
                .trim_start_matches("Docker version ")
                .split(',')
                .next()
                .unwrap_or("")
                .trim();
            if ver.is_empty() {
                parts.push("docker".into());
            } else {
                parts.push(format!("docker {ver}"));
            }
        }
        if !self.containerd_version.is_empty() {
            // containerd --version 首行形如
            // "containerd github.com/containerd/containerd v2.2.1 <hash>"，取第 3 段
            let ver = self
                .containerd_version
                .split_whitespace()
                .nth(2)
                .unwrap_or("")
                .trim_start_matches('v');
            if ver.is_empty() {
                parts.push("containerd".into());
            } else {
                parts.push(format!("containerd {ver}"));
            }
        }
        if parts.is_empty() {
            return String::new();
        }
        let mut out = format!("容器: {}", parts.join(" + "));
        if !self.docker_version.is_empty() && !self.docker_mirrors.is_empty() {
            out.push_str(" · 加速器: 已配");
        }
        out
    }

    /// 主网卡摘要："enp2s0 192.168.40.241/24"（默认路由网卡优先）
    pub fn primary_nic_summary(&self) -> String {
        if self.primary_iface.is_empty() {
            return String::new();
        }
        let ip = self
            .nics
            .iter()
            .find(|n| n.iface == self.primary_iface)
            .map(|n| n.ipv4.clone())
            .unwrap_or_else(|| self.primary_ip.clone());
        format!("{} {}", self.primary_iface, ip)
    }

    /// 内存总量的人类可读（GiB，1 位小数）；未采集返回空
    pub fn mem_total_display(&self) -> String {
        if self.mem_total_bytes == 0 {
            return String::new();
        }
        format!("{:.1} GiB", self.mem_total_bytes as f64 / (1024.0 * 1024.0 * 1024.0))
    }

    /// CPU 摘要："Intel(R) ... i7-10700 · 16 核"；未采集返回空
    pub fn cpu_summary(&self) -> String {
        if self.cpu_model.is_empty() && self.cpu_cores == 0 {
            return String::new();
        }
        if self.cpu_cores == 0 {
            return self.cpu_model.clone();
        }
        format!("{} · {} 核", self.cpu_model, self.cpu_cores)
    }
}

impl HealthReport {
    /// 探测结论 → 代理步骤默认勾选建议
    pub fn proxy_needed(&self) -> Option<bool> {
        if self.direct_ok {
            Some(false) // 直连可达：代理建议跳过
        } else if self.proxy_ok {
            // 代理能出网：机器没配置过代理 → 建议执行；
            // 已配置且可用 → 无需重复执行（重复只会重写相同配置）
            Some(!self.has_proxy_env)
        } else {
            None // 都不通：由用户判断
        }
    }
}

#[derive(Serialize, Deserialize, Clone, Copy, Debug, PartialEq, Eq, Default)]
#[serde(rename_all = "snake_case")]
pub enum StepStatus {
    #[default]
    Pending,
    Running,
    Ok,
    /// 执行成功且脚本自报有变更（[STATUS] changed）
    Changed,
    Skipped,
    Failed,
    /// 用户主动取消（控制台断开、停止全部作业等）
    Canceled,
}

#[derive(Serialize, Deserialize, Clone, Debug, Default)]
pub struct StepState {
    pub status: StepStatus,
    pub finished_at: String,
    pub exit_code: Option<i32>,
    pub summary: String,
}

#[derive(Serialize, Deserialize, Clone, Debug)]
pub struct Machine {
    pub id: MachineId,
    pub name: String,
    pub host: String,
    pub port: u16,
    pub username: String,
    pub auth: AuthMethod,
    /// 登录用户即 root（免 sudo）
    pub is_root: bool,
    pub group_id: Option<String>,
    /// 所属 K8s 集群（Cluster.id）；None = 未入集群。与分组（项目维度）平行的
    /// 技术维度：一台机器可以既属于某项目组、又是某集群成员。
    /// 旧 state.json 无此字段 → None
    #[serde(default)]
    pub cluster_id: Option<String>,
    pub role: Role,
    pub distro: Option<DistroInfo>,
    pub health: Option<HealthReport>,
    /// 探测现状报告（网卡/源/Docker）；旧 state.json 无此字段 → None
    #[serde(default)]
    pub probe: Option<ProbeReport>,
    /// 最近一次 SSH 连接失败的时间（连接层错误：关机/网络不通等）。
    /// health 只反映上次成功探测的出网情况，连接失败不会更新它——
    /// 侧栏状态点靠本字段变红；之后任何一次连通成功（拿到执行结果）即清除。
    /// 旧 state.json 无此字段 → None
    #[serde(default)]
    pub conn_fail_at: Option<String>,
    /// step_id -> 状态
    pub step_states: BTreeMap<String, StepState>,
    /// 参与连跑的步骤集合
    pub enabled_steps: BTreeSet<String>,
    /// step_id -> (param key -> value)
    pub params: BTreeMap<String, BTreeMap<String, String>>,
    /// 跳板机 machine_id（NAT VM 等不可直达场景）；None = 直连
    pub jump_via: Option<String>,
    /// 记住密码（默认不落盘）
    pub remember_password: bool,
    /// 密码已存入系统钥匙串：state.json 里不留明文，启动时取回内存。
    /// 旧 state.json 没有这个字段 → false（密码仍是明文，下次保存时自动迁入钥匙串）
    #[serde(default)]
    pub password_in_keychain: bool,
    /// 私钥口令已存入系统钥匙串（与 password_in_keychain 同口径，键 keyfile:<id>）。
    /// 旧 state.json 没有这个字段 → false（口令仍按明文处理，下次保存时自动迁入钥匙串）
    #[serde(default)]
    pub passphrase_in_keychain: bool,
    pub notes: String,
    pub created_at: String,
}

impl Machine {
    pub fn new(name: &str, host: &str) -> Self {
        Self {
            id: uuid::Uuid::new_v4().to_string(),
            name: name.into(),
            host: host.into(),
            port: 22,
            username: "root".into(),
            auth: AuthMethod::Password { password: String::new() },
            is_root: true,
            group_id: None,
            cluster_id: None,
            role: Role::Standalone,
            distro: None,
            health: None,
            probe: None,
            conn_fail_at: None,
            step_states: Default::default(),
            enabled_steps: Default::default(),
            params: Default::default(),
            jump_via: None,
            remember_password: false,
            password_in_keychain: false,
            passphrase_in_keychain: false,
            notes: String::new(),
            created_at: crate::util::now_string(),
        }
    }

    pub fn login_password(&self) -> Option<&str> {
        match &self.auth {
            AuthMethod::Password { password } => Some(password),
            _ => None,
        }
    }

    /// 实际等价 root 登录（登录用户确实是 root 且勾了「root 直登」）。
    /// 历史上新增机器默认勾选「root 直登」，改了用户名却没取消勾选会留下
    /// is_root=true + username=zdsoft 的坏记录：所有需要提权的命令被错误地
    /// 裸跑，脚本里 need_root 直接失败。统一以本方法判定是否免 sudo。
    pub fn root_login(&self) -> bool {
        self.is_root && self.username.trim() == "root"
    }

    pub fn display(&self) -> String {
        format!("{} ({}@{}:{})", self.name, self.username, self.host, self.port)
    }
}

#[derive(Serialize, Deserialize, Clone, Debug)]
pub struct Group {
    pub id: String,
    pub name: String,
}

/// K8s 集群：与分组平行的技术维度（分组=项目/资产，集群=一套 K8s）。
/// 成员记在 Machine.cluster_id（一台机器至多属一个集群），join 命令按集群 id
/// 缓存在 AppState.join_commands。旧 state.json 无 clusters → 空表。
#[derive(Serialize, Deserialize, Clone, Debug)]
pub struct Cluster {
    pub id: String,
    pub name: String,
}

/// 定时巡检配置
#[derive(Serialize, Deserialize, Clone, Debug)]
#[serde(default)]
pub struct PatrolConfig {
    pub enabled: bool,
    pub interval_min: u32,
}

impl Default for PatrolConfig {
    fn default() -> Self {
        Self { enabled: false, interval_min: 30 }
    }
}

/// kvm-create 完成时记下的 VM 登录凭据；用于清单“记录凭据”默认值回填。
/// 密码落在系统钥匙串里（`password_in_keychain`），state.json 不留明文；
/// 钥匙串不可用时才退回明文，与 Machine.auth 的口径一致。
#[derive(Serialize, Deserialize, Clone, Debug, Default)]
#[serde(default)]
pub struct VmCreatedCred {
    pub host_machine_id: String,
    pub vm_name: String,
    pub username: String,
    pub password: String,
    pub password_in_keychain: bool,
}

/// K8s 大版本窗口缓存（设置页手动探测 pkgs.k8s.io 的结果）。
/// None = 无缓存，向导下拉用编译时兜底清单（steps/k8s_series.rs）。
#[derive(Serialize, Deserialize, Clone, Debug, Default)]
#[serde(default)]
pub struct K8sSeriesCache {
    /// 升序三个 minor，如 ["1.36","1.37","1.38"]
    pub series: Vec<String>,
    /// 与 series 等长的最新补丁号（"1.37.4"）；拿不到的位为空串
    pub patches: Vec<String>,
    /// 上次探测的 Unix 时间戳（秒）
    pub checked_at: i64,
}

#[derive(Serialize, Deserialize, Clone, Debug, Default)]
#[serde(default)]
pub struct AppState {
    pub version: u32,
    pub machines: Vec<Machine>,
    pub groups: Vec<Group>,
    /// K8s 集群列表（见 Cluster；旧 state.json 无此字段 → 空）
    pub clusters: Vec<Cluster>,
    pub settings: crate::settings::Settings,
    /// 集群 id -> 控制面抓到的 join 命令
    pub join_commands: BTreeMap<String, String>,
    /// kvm-create 时的账号密码（宿主机 machine_id + VM 名 -> 凭据）
    pub vm_created_creds: Vec<VmCreatedCred>,
    /// 定时巡检
    pub patrol: PatrolConfig,
    /// K8s 版本窗口缓存（探测是手动的，不做启动自动联网）
    pub k8s_series_cache: Option<K8sSeriesCache>,
    /// machine_id -> kvm-oslist 解析出的 os-variant 候选（「创建虚拟机」os-variant
    /// 下拉的候选）。落盘随 state.json：重启后候选仍在，不必每次先重跑 oslist
    /// （oslist 要上传脚本并查询 osinfo-db，纯粹是重复劳动）
    pub kvm_os_variants: BTreeMap<String, Vec<String>>,
    /// machine_id -> 候选最近一次 oslist 的 Unix 秒；下拉旁的提示用它标注新旧
    pub kvm_os_variants_at: BTreeMap<String, i64>,
}

impl AppState {
    pub fn machine(&self, id: &str) -> Option<&Machine> {
        self.machines.iter().find(|m| m.id == id)
    }
    pub fn machine_mut(&mut self, id: &str) -> Option<&mut Machine> {
        self.machines.iter_mut().find(|m| m.id == id)
    }
}

/// 把内存里的 state 与系统钥匙串对齐（启动时和每次落盘前各做一次）。四类密钥口径一致：
/// 机器登录密码、私钥口令、VM 登录凭据、代理密码。
/// * 要记住的密码写进钥匙串，并把 `*_in_keychain` 标记留在内存里——
///   标记必须在内存里，用户取消「记住密码」时才知道该去删哪条；
/// * 标记为真而内存里没有密码的（刚启动、或钥匙串曾不可用），从钥匙串取回；
///   条目确实不在了才把标记落回 false，并给出警告；
/// * 不再记住的机器，删掉钥匙串里的旧条目；
/// * 钥匙串不可用时什么都不做：标记原样保留，密码以明文落盘（见 strip_secrets），
///   等钥匙串恢复后下次启动仍能取回。
pub(crate) fn sync_keychain(state: &mut AppState, store: &crate::secrets::Store) {
    if !store.available() {
        return;
    }
    let mut keep = std::collections::HashSet::new();
    for m in &mut state.machines {
        let key = crate::secrets::machine_key(&m.id);
        let keyfile = crate::secrets::keyfile_key(&m.id);
        if !m.remember_password {
            // 取消记住：密码与私钥口令两类条目都删，标记归零
            if m.password_in_keychain {
                store.delete(&key);
                m.password_in_keychain = false;
            }
            if m.passphrase_in_keychain {
                store.delete(&keyfile);
                m.passphrase_in_keychain = false;
            }
            continue;
        }
        match &mut m.auth {
            AuthMethod::Password { password } => {
                if !password.is_empty() {
                    // 写失败时标记落回 false：新密码以明文落盘，绝不清掉一份没存进去的密码
                    m.password_in_keychain = store.set(&key, password);
                } else if m.password_in_keychain {
                    match store.get(&key) {
                        Some(pw) => *password = pw,
                        None => {
                            m.password_in_keychain = false;
                            tracing::warn!("机器「{}」的密码在系统钥匙串里找不到，需要重新输入", m.name);
                        }
                    }
                }
            }
            AuthMethod::KeyFile { passphrase, .. } => {
                // 切到私钥后，密码条目不再是这台机器的现役密钥：标记归零，旧条目由 prune 收拾
                m.password_in_keychain = false;
                match passphrase {
                    Some(pw) if !pw.is_empty() => {
                        m.passphrase_in_keychain = store.set(&keyfile, pw.as_str());
                    }
                    _ if m.passphrase_in_keychain => match store.get(&keyfile) {
                        Some(pw) => *passphrase = Some(pw),
                        None => {
                            m.passphrase_in_keychain = false;
                            tracing::warn!("机器「{}」的私钥口令在系统钥匙串里找不到，需要重新输入", m.name);
                        }
                    },
                    _ => {}
                }
            }
        }
        keep.insert(key);
        keep.insert(keyfile);
    }
    for c in &mut state.vm_created_creds {
        let key = crate::secrets::vm_key(&c.host_machine_id, &c.vm_name);
        if !c.password.is_empty() {
            c.password_in_keychain = store.set(&key, &c.password);
        } else if c.password_in_keychain {
            match store.get(&key) {
                Some(pw) => c.password = pw,
                None => {
                    tracing::warn!("VM「{}」的登录密码在系统钥匙串里找不到", c.vm_name);
                    c.password_in_keychain = false;
                }
            }
        }
        keep.insert(key);
    }
    let proxy = &mut state.settings.proxy;
    if !proxy.password_plain.is_empty() {
        proxy.password_in_keychain = store.set(crate::secrets::PROXY_KEY, &proxy.password_plain);
    } else if proxy.password_in_keychain {
        match store.get(crate::secrets::PROXY_KEY) {
            Some(pw) => proxy.password_plain = pw,
            None => {
                tracing::warn!("代理密码在系统钥匙串里找不到，请到设置里重新填写");
                proxy.password_in_keychain = false;
            }
        }
    }
    keep.insert(crate::secrets::PROXY_KEY.to_string());
    // 本次会话写过、现在没人引用的条目（机器被删、VM 凭据被替换）顺手清掉
    store.prune(&keep);
}

/// 落盘前作用在副本上：没勾「记住密码」的机器，密码一律剔除；已存进钥匙串的密码清空，
/// JSON 里只留标记。钥匙串不可用时已记住的密码保持明文，与旧版行为一致。
fn strip_secrets(state: &mut AppState, store: &crate::secrets::Store) {
    let keychain = store.available();
    for m in &mut state.machines {
        if !m.remember_password {
            if let AuthMethod::Password { password } = &mut m.auth {
                password.clear();
            }
            if let AuthMethod::KeyFile { passphrase, .. } = &mut m.auth {
                *passphrase = None;
            }
            continue;
        }
        if keychain && m.password_in_keychain {
            if let AuthMethod::Password { password } = &mut m.auth {
                password.clear();
            }
        }
        if keychain && m.passphrase_in_keychain {
            if let AuthMethod::KeyFile { passphrase, .. } = &mut m.auth {
                *passphrase = None;
            }
        }
    }
    // 参数框里的密钥参数（is_stdin_secret，目前是 kvm-create 的登录密码）没有钥匙串回读通道，
    // 一律不落盘：直接从副本里剔除，重启后参数框为空 = 走「留空自动生成」的设计路径。
    // 创建成功的凭据已由 capture_vm_pass 自动记入 vm_created_creds（钥匙串），「记录凭据」取用不受影响。
    // 注意要在下面 `!keychain` 早退之前：这不是"加密存放"，是"参数不落盘"，与钥匙串可用性无关。
    let reg = crate::steps::registry(&state.settings);
    let secret_params: Vec<(&str, &str)> = reg
        .iter()
        .flat_map(|s| {
            s.params
                .iter()
                .filter(|p| p.is_stdin_secret())
                .map(move |p| (s.id.as_str(), p.key.as_str()))
        })
        .collect();
    if !secret_params.is_empty() {
        for m in &mut state.machines {
            for (step_id, key) in &secret_params {
                if let Some(p) = m.params.get_mut(*step_id) {
                    p.remove(*key);
                }
            }
        }
    }
    if !keychain {
        return;
    }
    for c in &mut state.vm_created_creds {
        if c.password_in_keychain {
            c.password.clear();
        }
    }
    let proxy = &mut state.settings.proxy;
    if proxy.password_in_keychain {
        proxy.password_plain.clear();
    }
}

pub fn state_file_path() -> std::path::PathBuf {
    let base = dirs::config_dir()
        .unwrap_or_else(|| std::path::PathBuf::from("."))
        .join("linux-setup-gui");
    std::fs::create_dir_all(&base).ok();
    base.join("state.json")
}

pub fn load_state(path: &Path) -> AppState {
    let mut state = match std::fs::read_to_string(path) {
        Ok(text) => serde_json::from_str(&text).unwrap_or_else(|e| {
            eprintln!("[warn] state.json 解析失败({e})，使用全新状态");
            AppState::default()
        }),
        Err(_) => AppState::default(),
    };
    // 旧版的明文 state.json 在这里就能用；密码会在下次保存时迁入钥匙串
    sync_keychain(&mut state, crate::secrets::store());
    // 旧 state.json 里可能还留着单台 VM 步骤的徽章，加载时一并清掉（重启即净）
    strip_session_only_step_states(&mut state);
    state
}

/// 剔除单台 VM 步骤（创建/生命周期/快照/只读查询）的结果徽章：VM 可随意创建销毁，
/// 常驻「成功」徽章只会误导——这些徽章只活在本次会话，重启即清（见
/// builtin::is_session_only_step 的划界说明）。宿主机级步骤的徽章不受影响。
fn strip_session_only_step_states(state: &mut AppState) {
    for m in &mut state.machines {
        m.step_states
            .retain(|step_id, _| !crate::steps::builtin::is_session_only_step(step_id));
    }
}

/// 落盘。调用方先用 sync_keychain 把内存里的 state 与钥匙串对齐，再把自己的副本交进来；
/// 这里只负责把不该落盘的密码与瞬态徽章从副本上抹掉。
pub fn save_state(path: &Path, mut state: AppState) -> std::io::Result<()> {
    strip_secrets(&mut state, crate::secrets::store());
    strip_session_only_step_states(&mut state);
    let tmp = path.with_extension("json.tmp");
    std::fs::create_dir_all(path.parent().unwrap_or(Path::new(".")))?;
    std::fs::write(&tmp, serde_json::to_string_pretty(&state).unwrap_or_default())?;
    std::fs::rename(&tmp, path)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn machine(id: &str, pw: &str, remember: bool) -> Machine {
        let mut m = Machine::new("t", "127.0.0.1");
        m.id = id.into();
        m.auth = AuthMethod::Password { password: pw.into() };
        m.remember_password = remember;
        m
    }

    fn sample_state() -> AppState {
        let mut st = AppState::default();
        st.machines = vec![machine("m1", "pw-one", true), machine("m2", "pw-two", false)];
        st.vm_created_creds.push(VmCreatedCred {
            host_machine_id: "m1".into(),
            vm_name: "vm1".into(),
            username: "dev".into(),
            password: "vm-pass".into(),
            password_in_keychain: false,
        });
        st.settings.proxy.password_plain = "proxy-pass".into();
        st
    }

    /// 模拟 App 的保存流程：先与钥匙串对齐（作用在内存里的 state 上），再落盘副本
    fn save_json(st: &mut AppState, store: &crate::secrets::Store) -> String {
        sync_keychain(st, store);
        let mut copy = st.clone();
        strip_secrets(&mut copy, store);
        strip_session_only_step_states(&mut copy);
        serde_json::to_string(&copy).unwrap()
    }

    /// 模拟启动：读盘 + 与钥匙串对齐
    fn load_json(json: &str, store: &crate::secrets::Store) -> AppState {
        let mut st: AppState = serde_json::from_str(json).unwrap();
        sync_keychain(&mut st, store);
        strip_session_only_step_states(&mut st);
        st
    }

    // 单台 VM 步骤的徽章只留本会话：不落盘（重启即清），内存里本次会话照常可见；
    // 宿主机级步骤（如 install）的徽章仍持久化
    #[test]
    fn session_only_step_states_do_not_persist() {
        let store = crate::secrets::Store::open_memory();
        let mut st = sample_state();
        {
            let m = &mut st.machines[0];
            for id in ["kvm-destroy", "kvm-snapshot", "kvm-list"] {
                m.step_states
                    .insert(id.into(), StepState { status: StepStatus::Ok, ..Default::default() });
            }
            m.step_states
                .insert("install".into(), StepState { status: StepStatus::Ok, ..Default::default() });
        }

        // 落盘副本里没有 VM 步骤徽章；内存里本次会话仍看得到（跑完即有反馈）
        let json = save_json(&mut st, &store);
        assert!(
            !json.contains("\"kvm-destroy\""),
            "session-only badge must not be in state.json: {json}"
        );
        assert_eq!(
            st.machines[0].step_states.get("kvm-destroy").map(|s| s.status),
            Some(StepStatus::Ok),
            "in-session badge stays in memory"
        );

        // 重新加载（≈重启）：VM 步骤徽章消失，宿主机级徽章保留
        let reloaded = load_json(&json, &store);
        assert!(
            !reloaded.machines[0].step_states.contains_key("kvm-destroy"),
            "restart clears the volatile badge"
        );
        assert!(
            !reloaded.machines[0].step_states.contains_key("kvm-snapshot")
                && !reloaded.machines[0].step_states.contains_key("kvm-list")
        );
        assert_eq!(
            reloaded.machines[0].step_states.get("install").map(|s| s.status),
            Some(StepStatus::Ok),
            "host-level badge still persists"
        );
    }

    // 第四类：参数框里的密钥参数（is_stdin_secret，如 kvm-create 的登录密码）不落盘。
    // 它没有钥匙串回读通道，直接从落盘副本剔除——重启后参数框为空 = 留空自动生成；
    // 创建成功的凭据走 vm_created_creds（钥匙串），「记录凭据」取用不受影响。
    #[test]
    fn stdin_secret_params_do_not_persist() {
        let store = crate::secrets::Store::open_memory();
        let mut st = sample_state();
        {
            let m = &mut st.machines[0];
            let mut p = BTreeMap::new();
            p.insert("vmpass".to_string(), "S3cret!pass".to_string());
            p.insert("name".to_string(), "vm-a".to_string());
            m.params.insert("kvm-create".to_string(), p);
        }

        // 落盘副本里没有 vmpass；同卡片非密钥参数（name）原样保留
        let json = save_json(&mut st, &store);
        assert!(
            !json.contains("S3cret!pass"),
            "stdin-secret param value must not reach state.json: {json}"
        );
        assert!(json.contains("\"name\":\"vm-a\""), "plain params persist untouched");

        // 落盘只动副本：内存里本会话仍保留刚填的值
        assert_eq!(
            st.machines[0].params["kvm-create"].get("vmpass").map(String::as_str),
            Some("S3cret!pass"),
            "in-memory value is kept; only the disk copy is stripped"
        );

        // 重新加载（≈重启）：vmpass 消失（留空 = 自动生成），普通参数还在
        let reloaded = load_json(&json, &store);
        let p = &reloaded.machines[0].params["kvm-create"];
        assert!(!p.contains_key("vmpass"), "restart leaves the secret param empty");
        assert_eq!(p.get("name").map(String::as_str), Some("vm-a"));
    }

    // 私钥口令与机器密码同口径：勾「记住」的进钥匙串（state.json 只留路径与标记，重启取回），
    // 没记住的一律不落盘；切换认证方式后旧密码标记归零，路径本身不是秘密、照常持久化。
    #[test]
    fn keyfile_passphrase_moves_to_keychain_and_come_back() {
        let store = crate::secrets::Store::open_memory();
        let mut st = sample_state();
        st.machines[0].password_in_keychain = true; // 之前用密码认证时存过
        st.machines[0].auth = AuthMethod::KeyFile {
            path: "C:/keys/id_ed25519".into(),
            passphrase: Some("key-pw".into()),
        };
        st.machines[1].auth =
            AuthMethod::KeyFile { path: "/keys/id_rsa".into(), passphrase: Some("kp-two".into()) };

        let json = save_json(&mut st, &store);
        assert!(
            !json.contains("key-pw"),
            "remembered passphrase must not reach state.json: {json}"
        );
        assert!(
            !json.contains("kp-two"),
            "un-remembered passphrase must not reach state.json"
        );
        assert!(json.contains("C:/keys/id_ed25519"), "key path is not a secret and persists");
        assert!(st.machines[0].passphrase_in_keychain, "marker stays in memory");
        assert!(
            !st.machines[0].password_in_keychain,
            "stale password marker resets when switching to keyfile"
        );

        // 重启回读：记住的口令从钥匙串回来；没记住的口令消失，路径都在
        let reloaded = load_json(&json, &store);
        match (&reloaded.machines[0].auth, &reloaded.machines[1].auth) {
            (
                AuthMethod::KeyFile { path: p0, passphrase: pp0 },
                AuthMethod::KeyFile { passphrase: pp1, .. },
            ) => {
                assert_eq!(p0.as_str(), "C:/keys/id_ed25519");
                assert_eq!(pp0.as_deref(), Some("key-pw"));
                assert_eq!(pp1.as_ref(), None, "un-remembered passphrase stays empty after restart");
            }
            _ => panic!("auth kind must stay KeyFile"),
        }
    }

    // 三类密钥（机器密码 / VM 凭据 / 代理密码）落盘后都不以明文出现，重新加载后回到内存
    #[test]
    fn secrets_move_to_keychain_and_come_back() {
        let store = crate::secrets::Store::open_memory();
        let mut st = sample_state();

        let json = save_json(&mut st, &store);
        assert!(!json.contains("pw-one"), "remembered password must not be in state.json: {json}");
        assert!(!json.contains("pw-two"), "not-remembered password must not be in state.json");
        assert!(!json.contains("vm-pass"), "VM password must not be in state.json");
        assert!(!json.contains("proxy-pass"), "proxy password must not be in state.json");
        assert!(st.machines[0].password_in_keychain, "the marker stays in memory");
        assert_eq!(st.machines[0].login_password(), Some("pw-one"), "memory keeps the password");

        let reloaded = load_json(&json, &store);
        assert_eq!(reloaded.machines[0].login_password(), Some("pw-one"));
        assert_eq!(reloaded.vm_created_creds[0].password, "vm-pass");
        assert_eq!(reloaded.settings.proxy.password_plain, "proxy-pass");
        // 没勾「记住密码」的机器：密码不落盘，取回后也仍是空
        assert_eq!(reloaded.machines[1].login_password(), Some(""));
        assert!(!reloaded.machines[1].password_in_keychain);
    }

    // 旧版 state.json（无 clusters / Machine.cluster_id 字段）加载不炸，取默认值
    #[test]
    fn pre_cluster_state_json_loads_with_defaults() {
        // 手写一份集群字段出现之前的 state.json 形状（含一台机器的完整字段）
        let old = serde_json::json!({
            "version": 3,
            "machines": [{
                "id": "m1",
                "name": "master",
                "host": "10.0.0.1",
                "port": 22,
                "username": "root",
                "auth": {"kind": "password", "password": "pw"},
                "is_root": true,
                "group_id": null,
                "role": "control_plane",
                "distro": null,
                "health": null,
                "step_states": {},
                "enabled_steps": [],
                "params": {},
                "jump_via": null,
                "remember_password": true,
                "notes": "",
                "created_at": "2026-01-01 00:00:00"
            }],
            "groups": [],
            "settings": {},
            "join_commands": {"old-group-id": "kubeadm join 10.0.0.1:6443 --token xx"},
            "vm_created_creds": [],
            "patrol": {"enabled": false, "interval_min": 30}
        }).to_string();
        let st: AppState = serde_json::from_str(&old).unwrap();
        assert!(st.clusters.is_empty(), "无 clusters 字段 → 空表");
        assert_eq!(st.machines[0].cluster_id, None, "无 cluster_id 字段 → None");
        // 存回再读，roundtrip 不丢
        let json = serde_json::to_string(&st).unwrap();
        let again: AppState = serde_json::from_str(&json).unwrap();
        assert_eq!(again.machines[0].id, "m1");
    }

    // os-variant 候选随 state.json 落盘：重启（重新 load）后下拉候选仍在；
    // 旧文件没有这两个字段也能按空表加载
    #[test]
    fn kvm_os_variants_survive_roundtrip() {
        let mut st = AppState::default();
        st.kvm_os_variants
            .insert("host1".into(), vec!["ubuntu24.04".into(), "fedora44".into()]);
        st.kvm_os_variants_at.insert("host1".into(), 1_766_000_000);

        let json = serde_json::to_string(&st).unwrap();
        let reloaded: AppState = serde_json::from_str(&json).unwrap();
        assert_eq!(
            reloaded.kvm_os_variants.get("host1").map(|v| v.as_slice()),
            Some(&["ubuntu24.04".to_string(), "fedora44".to_string()][..])
        );
        assert_eq!(reloaded.kvm_os_variants_at.get("host1"), Some(&1_766_000_000));

        // 旧 state.json 没有 kvm_os_variants 字段 → 空 map，不报错
        let legacy = r#"{"version":3,"machines":[],"groups":[]}"#;
        let old: AppState = serde_json::from_str(legacy).unwrap();
        assert!(old.kvm_os_variants.is_empty());
        assert!(old.kvm_os_variants_at.is_empty());
    }

    // 取消「记住密码」：明文剔除，钥匙串里的旧条目一并清掉
    #[test]
    fn unremembering_removes_the_keychain_entry() {
        let store = crate::secrets::Store::open_memory();
        let mut st = sample_state();
        save_json(&mut st, &store);
        let key = crate::secrets::machine_key("m1");
        assert_eq!(store.get(&key).as_deref(), Some("pw-one"));

        st.machines[0].remember_password = false;
        let json = save_json(&mut st, &store);
        assert!(!json.contains("pw-one"));
        assert_eq!(store.get(&key), None, "the stale credential is deleted from the keychain");
    }

    // 机器被删、VM 凭据被替换：本次会话写过的孤儿条目要清掉，仍在引用的保留
    #[test]
    fn prune_removes_orphans_written_this_session() {
        let store = crate::secrets::Store::open_memory();
        let mut st = sample_state();
        save_json(&mut st, &store);
        st.machines.retain(|m| m.id != "m1");
        st.vm_created_creds.clear();
        save_json(&mut st, &store);
        assert_eq!(store.get(&crate::secrets::machine_key("m1")), None);
        assert_eq!(store.get(&crate::secrets::vm_key("m1", "vm1")), None);
        assert_eq!(
            store.get(crate::secrets::PROXY_KEY).as_deref(),
            Some("proxy-pass"),
            "still-referenced entries stay"
        );
    }

    // 换了密码：钥匙串与内存同步更新，磁盘上仍无明文
    #[test]
    fn changed_password_is_rewritten_in_keychain() {
        let store = crate::secrets::Store::open_memory();
        let mut st = sample_state();
        save_json(&mut st, &store);
        st.machines[0].auth = AuthMethod::Password { password: "pw-new".into() };
        let json = save_json(&mut st, &store);
        assert!(!json.contains("pw-new"));
        assert_eq!(load_json(&json, &store).machines[0].login_password(), Some("pw-new"));
    }

    // 钥匙串不可用：行为与旧版一致——记住的密码明文落盘，没记住的剔除，标记不动
    #[test]
    fn unavailable_keychain_falls_back_to_plaintext() {
        let store = crate::secrets::Store::open_unavailable();
        let mut st = sample_state();
        st.machines[0].password_in_keychain = true; // 之前存过
        st.machines[0].auth = AuthMethod::Password { password: String::new() };
        let json = save_json(&mut st, &store);
        assert!(st.machines[0].password_in_keychain, "marker kept for when the keychain returns");
        assert!(!json.contains("pw-two"), "not-remembered passwords are still stripped");
        assert!(
            json.contains("vm-pass") && json.contains("proxy-pass"),
            "other secrets stay plaintext, exactly as before"
        );
        let reloaded: AppState = serde_json::from_str(&json).unwrap();
        assert!(reloaded.machines[0].password_in_keychain);
    }

    // 旧版 state.json（明文、无标记）直接可用，首次保存即迁入钥匙串
    #[test]
    fn legacy_plaintext_state_migrates_on_first_save() {
        let mut legacy = sample_state();
        legacy.machines.truncate(1);
        legacy.vm_created_creds.clear();
        // 抹掉新字段，模拟旧版 JSON
        let legacy_json = serde_json::to_string(&legacy)
            .unwrap()
            .replace("\"password_in_keychain\":false", "\"_legacy\":0");
        assert!(!legacy_json.contains("password_in_keychain"));

        let store = crate::secrets::Store::open_memory();
        let mut st: AppState = serde_json::from_str(&legacy_json).unwrap();
        assert_eq!(st.machines[0].login_password(), Some("pw-one"));
        assert!(!st.machines[0].password_in_keychain);

        let json = save_json(&mut st, &store);
        assert!(!json.contains("pw-one"), "migrated out of state.json on first save");
        assert_eq!(load_json(&json, &store).machines[0].login_password(), Some("pw-one"));
    }

    // 换了密码但钥匙串写不进去：新密码以明文落盘、标记落回 false，绝不清掉一份没存进去的密码
    #[test]
    fn failed_keychain_write_keeps_the_new_password_in_plaintext() {
        struct Failing;
        impl crate::secrets::Backend for Failing {
            fn set(&self, _: &str, _: &str) -> Result<(), String> {
                Err("simulated failure".into())
            }
            fn get(&self, _: &str) -> Result<Option<String>, String> {
                Ok(None)
            }
            fn delete(&self, _: &str) -> Result<(), String> {
                Ok(())
            }
        }
        let store = crate::secrets::Store::from_backend(std::sync::Arc::new(Failing));
        let mut st = AppState::default();
        st.machines = vec![machine("m1", "new-pass", true)];
        st.machines[0].password_in_keychain = true; // 之前存过旧密码
        let json = save_json(&mut st, &store);
        assert!(json.contains("new-pass"), "a password that could not be stored must not be wiped: {json}");
        assert!(!st.machines[0].password_in_keychain, "marker drops so the plaintext is used");
    }

    // 标记为真、钥匙串里却没有这条（被人工删了）：标记落回 false，内存里保持空密码
    #[test]
    fn missing_keychain_entry_clears_the_marker() {
        let store = crate::secrets::Store::open_memory();
        let mut st = sample_state();
        let json = save_json(&mut st, &store);
        store.delete(&crate::secrets::machine_key("m1"));
        let reloaded = load_json(&json, &store);
        assert!(!reloaded.machines[0].password_in_keychain);
        assert_eq!(reloaded.machines[0].login_password(), Some(""));
        assert_eq!(reloaded.vm_created_creds[0].password, "vm-pass", "other entries are unaffected");
    }

    // 状态栏摘要：官方源不再带「(未换)」；时间未同步、KVM 未装时整项隐藏
    #[test]
    fn probe_status_bar_summaries_hide_negative_items() {
        let mut p = ProbeReport {
            mirror_kind: "official".into(),
            timezone: "Asia/Shanghai".into(),
            ntp_synced: false,
            ..Default::default()
        };
        assert_eq!(p.mirror_summary(), "源: 官方");
        assert_eq!(p.status_bar_time_summary(), "");
        assert_eq!(p.time_summary(), "时间: Asia/Shanghai · 未同步", "详情仍显示未同步");
        assert_eq!(p.status_bar_kvm_summary(), "");

        p.ntp_synced = true;
        assert_eq!(p.status_bar_time_summary(), "时间: Asia/Shanghai · 已同步");

        p.kvm_installed = true;
        p.libvirtd = "active".into();
        p.vm_count = Some(2);
        assert_eq!(p.status_bar_kvm_summary(), "KVM 已装 · 2 台 VM");
        p.libvirtd = "inactive".into();
        p.vm_count = Some(0);
        assert_eq!(p.status_bar_kvm_summary(), "KVM 已装 · libvirtd inactive · 0 台 VM");

        p.mirror_kind = "domestic".into();
        p.mirror_provider = "阿里云".into();
        assert_eq!(p.mirror_summary(), "源: 已国内(阿里云)");
    }
}
