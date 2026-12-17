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
pub struct HealthReport {
    pub direct_ok: bool,
    pub proxy_ok: bool,
    pub detail: String,
    pub checked_at: String,
}

impl HealthReport {
    /// 探测结论 → 代理步骤默认勾选建议
    pub fn proxy_needed(&self) -> Option<bool> {
        if self.direct_ok {
            Some(false) // 直连可达：代理建议跳过
        } else if self.proxy_ok {
            Some(true) // 只有代理能出网：建议执行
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
    pub template_id: String,
    pub distro: Option<DistroInfo>,
    pub health: Option<HealthReport>,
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
            template_id: "basic".into(),
            distro: None,
            health: None,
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

#[derive(Serialize, Deserialize, Clone, Debug, Default)]
#[serde(default)]
pub struct AppState {
    pub version: u32,
    pub machines: Vec<Machine>,
    pub groups: Vec<Group>,
    pub settings: crate::settings::Settings,
    /// 组 -> 控制面抓到的 join 命令
    pub join_commands: BTreeMap<String, String>,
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
