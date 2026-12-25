//! 全局设置（持久化在 state.json 内）。

use serde::{Deserialize, Serialize};

/// 代理服务器参数 —— 对应 setup-proxy.sh 头部的常量块（上传前注入替换）
#[derive(Serialize, Deserialize, Clone, Debug)]
pub struct ProxyConfig {
    pub host: String,
    pub http_port: u16,
    pub socks_port: u16,
    pub user: String,
    /// 明文密码（注入时按需 URL 编码）。
    /// 勾了存入钥匙串后 state.json 里这一项是空的，启动时从系统钥匙串取回
    pub password_plain: String,
    /// 密码已存入系统钥匙串（旧 state.json 没有这个字段 → false）
    #[serde(default)]
    pub password_in_keychain: bool,
    pub no_proxy: String,
}

impl Default for ProxyConfig {
    fn default() -> Self {
        // 与 setup-proxy.sh 的 NO_PROXY_LIST 内置基线一致：必须豁免 RFC1918 与集群域名，
        // 否则 containerd 会把内网私服拉镜像请求送进外网代理（502，Pod 卡 Pulling）
        Self {
            host: "192.168.40.198".into(),
            http_port: 8888,
            socks_port: 1080,
            user: "puser".into(),
            password_plain: "Password123!".into(),
            password_in_keychain: false,
            no_proxy: crate::scripts::BASE_NO_PROXY.into(),
        }
    }
}

impl ProxyConfig {
    /// `http://user:pass@host:port`（密码 URL 编码）
    pub fn http_url(&self) -> String {
        format!(
            "http://{}:{}@{}:{}",
            self.user,
            crate::scripts::percent_encode_userinfo(&self.password_plain),
            self.host,
            self.http_port
        )
    }
}

#[derive(Serialize, Deserialize, Clone, Debug)]
#[serde(default)]
pub struct Settings {
    pub proxy: ProxyConfig,
    pub k8s_series: String,
    pub pod_cidr: String,
    /// 默认 DNS（逗号分隔）
    pub default_dns: String,
    /// 默认 NTP 服务器（逗号分隔）：只作为「时间同步 (chrony)」步骤参数的默认值
    /// 按机器保存，每台机器可在卡片里单独覆盖，不随上传改写所有机器
    pub ntp_servers: String,
    pub health_url: String,
    pub exec_timeout_secs: u64,
    pub no_output_watchdog_secs: u64,
    pub max_parallel: usize,
    /// 公共镜像加速器（逗号/空格分隔可多个，按序回退）。
    /// 上传 setup-registry-client.sh 时注入其 ACCELERATOR_DEFAULT 常量，
    /// 「设置公共加速器」步骤用它配 docker/containerd 的 docker.io mirror
    pub accelerator: String,
    /// 自定义脚本目录（默认 exe 同目录下 scripts/）
    pub custom_scripts_dir: Option<String>,
    /// 标准重试模块环境变量默认值（上传带重试模块的脚本时注入；远端显式同名变量优先）
    pub retry_max: u32,
    pub retry_mode: String,
    pub retry_interval_secs: u32,
}

impl Default for Settings {
    fn default() -> Self {
        Self {
            proxy: ProxyConfig::default(),
            k8s_series: String::new(),
            pod_cidr: "10.244.0.0/16".into(),
            default_dns: "223.5.5.5,114.114.114.114".into(),
            ntp_servers: "ntp.aliyun.com,ntp.tencent.com".into(),
            health_url: "https://mirrors.aliyun.com".into(),
            exec_timeout_secs: 3600,
            no_output_watchdog_secs: 180,
            max_parallel: 8,
            accelerator: "https://docker.1ms.run".into(),
            custom_scripts_dir: None,
            retry_max: 3,
            retry_mode: "exp".into(),
            retry_interval_secs: 2,
        }
    }
}
