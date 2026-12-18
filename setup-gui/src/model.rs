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
    /// KVM：qemu 已安装
    pub kvm_installed: bool,
    /// KVM：/dev/kvm 存在（虚拟化模块已加载）
    pub kvm_dev: bool,
    /// libvirtd 状态：active / inactive / unknown
    pub libvirtd: String,
    /// 已定义的虚拟机数（virsh list --all）；None = 未能查询（无权限/未装 libvirt）
    pub vm_count: Option<u32>,
    pub checked_at: String,
}

impl ProbeReport {
    pub fn mirror_is_domestic(&self) -> bool {
        self.mirror_kind == "domestic"
    }

    /// 摘要："源: 官方(未换)" / "源: 已国内(阿里云)" / "源: <域名>"
    pub fn mirror_summary(&self) -> String {
        match self.mirror_kind.as_str() {
            "domestic" => format!("源: 已国内({})", self.mirror_provider),
            "official" => "源: 官方(未换)".into(),
            _ => {
                if let Some(h) = self.mirror_hosts.first() {
                    format!("源: {h}")
                } else {
                    "源: 未识别".into()
                }
            }
        }
    }

    /// 摘要："Docker: 未安装" / "Docker 27.5.1 · 加速器: 已配/未配"
    pub fn docker_summary(&self) -> String {
        if self.docker_version.is_empty() {
            return "Docker: 未安装".into();
        }
        let ver = self
            .docker_version
            .trim_start_matches("Docker version ")
            .split(',')
            .next()
            .unwrap_or("")
            .trim()
            .to_string();
        let acc = if self.docker_mirrors.is_empty() {
            "加速器: 未配"
        } else {
            "加速器: 已配"
        };
        if ver.is_empty() {
            format!("Docker: {}", self.docker_version)
        } else {
            format!("Docker {ver} · {acc}")
        }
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
/// 与 Machine.auth 一样明文存 state.json（旧字段缺失时 serde 自动补空）。
#[derive(Serialize, Deserialize, Clone, Debug, Default)]
#[serde(default)]
pub struct VmCreatedCred {
    pub host_machine_id: String,
    pub vm_name: String,
    pub username: String,
    pub password: String,
}

#[derive(Serialize, Deserialize, Clone, Debug, Default)]
#[serde(default)]
pub struct AppState {
    pub version: u32,
    pub machines: Vec<Machine>,
    pub groups: Vec<Group>,
    pub settings: crate::settings::Settings,
    /// 组 -> 控制面抓到的 join 命令
    pub join_commands: BTreeMap<String, String>,
    /// kvm-create 时的账号密码（宿主机 machine_id + VM 名 -> 凭据）
    pub vm_created_creds: Vec<VmCreatedCred>,
    /// 定时巡检
    pub patrol: PatrolConfig,
}

impl AppState {
    pub fn machine(&self, id: &str) -> Option<&Machine> {
        self.machines.iter().find(|m| m.id == id)
    }
    pub fn machine_mut(&mut self, id: &str) -> Option<&mut Machine> {
        self.machines.iter_mut().find(|m| m.id == id)
    }
}

/// 落盘前剔除未授权保存的密码
fn sanitize(state: &mut AppState) {
    for m in &mut state.machines {
        if !m.remember_password {
            if let AuthMethod::Password { password } = &mut m.auth {
                password.clear();
            }
            if let AuthMethod::KeyFile { passphrase, .. } = &mut m.auth {
                *passphrase = None;
            }
        }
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
    match std::fs::read_to_string(path) {
        Ok(text) => serde_json::from_str(&text).unwrap_or_else(|e| {
            eprintln!("[warn] state.json 解析失败({e})，使用全新状态");
            AppState::default()
        }),
        Err(_) => AppState::default(),
    }
}

pub fn save_state(path: &Path, mut state: AppState) -> std::io::Result<()> {
    sanitize(&mut state);
    let tmp = path.with_extension("json.tmp");
    std::fs::create_dir_all(path.parent().unwrap_or(Path::new(".")))?;
    std::fs::write(&tmp, serde_json::to_string_pretty(&state).unwrap_or_default())?;
    std::fs::rename(&tmp, path)
}
