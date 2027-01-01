//! 脚本嵌入与上传。
//!
//! 原则：不修改磁盘上的原始脚本。脚本通过 include_str! 打进 exe；
//! 运行时加工只替换头部常量块：setup-proxy.sh（代理）、
//! setup-registry-client.sh（镜像加速器）。NTP 服务器按机器保存在步骤参数里，
//! 不上传时全局覆盖 setup-time.sh。

use crate::settings::ProxyConfig;

pub const SETUP_DEB: &str =
    include_str!(concat!(env!("CARGO_MANIFEST_DIR"), "/../scripts/setup-deb.sh"));
pub const SETUP_RHEL: &str =
    include_str!(concat!(env!("CARGO_MANIFEST_DIR"), "/../scripts/setup-rhel.sh"));
pub const SETUP_IP: &str =
    include_str!(concat!(env!("CARGO_MANIFEST_DIR"), "/../scripts/setup-ip.sh"));
pub const SETUP_TIME: &str =
    include_str!(concat!(env!("CARGO_MANIFEST_DIR"), "/../scripts/setup-time.sh"));
pub const SETUP_PROXY: &str =
    include_str!(concat!(env!("CARGO_MANIFEST_DIR"), "/../scripts/setup-proxy.sh"));
pub const SETUP_SECURITY: &str =
    include_str!(concat!(env!("CARGO_MANIFEST_DIR"), "/../scripts/setup-security.sh"));
pub const KVM_SETUP: &str =
    include_str!(concat!(env!("CARGO_MANIFEST_DIR"), "/../scripts/kvm-setup.sh"));
pub const K8S_OPS: &str =
    include_str!(concat!(env!("CARGO_MANIFEST_DIR"), "/../scripts/k8s-ops.sh"));
pub const BK_EXPORT: &str = include_str!(concat!(
    env!("CARGO_MANIFEST_DIR"),
    "/../scripts/export-images.sh"
));
pub const BK_IMPORT: &str = include_str!(concat!(
    env!("CARGO_MANIFEST_DIR"),
    "/../scripts/import-images.sh"
));
pub const BK_GEN_IMAGES: &str = include_str!(concat!(
    env!("CARGO_MANIFEST_DIR"),
    "/../scripts/gen-images.sh"
));
pub const BK_CHECK_IMAGES: &str = include_str!(concat!(
    env!("CARGO_MANIFEST_DIR"),
    "/../scripts/check-images.sh"
));
pub const BK_SETUP_REGISTRY: &str = include_str!(concat!(
    env!("CARGO_MANIFEST_DIR"),
    "/../scripts/setup-registry.sh"
));
pub const BK_SETUP_REGISTRY_CLIENT: &str = include_str!(concat!(
    env!("CARGO_MANIFEST_DIR"),
    "/../scripts/setup-registry-client.sh"
));
pub const BK_PUSH_IMAGES: &str = include_str!(concat!(
    env!("CARGO_MANIFEST_DIR"),
    "/../scripts/push-images.sh"
));
pub const BK_SYNC_IMAGES: &str = include_str!(concat!(
    env!("CARGO_MANIFEST_DIR"),
    "/../scripts/sync-images.sh"
));

#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub enum ScriptName {
    SetupDeb,
    SetupRhel,
    SetupIp,
    SetupTime,
    SetupProxy,
    SetupSecurity,
    KvmSetup,
    K8sOps,
    BkExport,
    BkImport,
    BkGenImages,
    BkCheckImages,
    BkSetupRegistry,
    BkSetupRegistryClient,
    BkPushImages,
    BkSyncImages,
}

impl ScriptName {
    pub fn file_name(&self) -> &'static str {
        match self {
            ScriptName::SetupDeb => "setup-deb.sh",
            ScriptName::SetupRhel => "setup-rhel.sh",
            ScriptName::SetupIp => "setup-ip.sh",
            ScriptName::SetupTime => "setup-time.sh",
            ScriptName::SetupProxy => "setup-proxy.sh",
            ScriptName::SetupSecurity => "setup-security.sh",
            ScriptName::KvmSetup => "kvm-setup.sh",
            ScriptName::K8sOps => "k8s-ops.sh",
            ScriptName::BkExport => "export-images.sh",
            ScriptName::BkImport => "import-images.sh",
            ScriptName::BkGenImages => "gen-images.sh",
            ScriptName::BkCheckImages => "check-images.sh",
            ScriptName::BkSetupRegistry => "setup-registry.sh",
            ScriptName::BkSetupRegistryClient => "setup-registry-client.sh",
            ScriptName::BkPushImages => "push-images.sh",
            ScriptName::BkSyncImages => "sync-images.sh",
        }
    }

    pub fn content(&self) -> &'static str {
        match self {
            ScriptName::SetupDeb => SETUP_DEB,
            ScriptName::SetupRhel => SETUP_RHEL,
            ScriptName::SetupIp => SETUP_IP,
            ScriptName::SetupTime => SETUP_TIME,
            ScriptName::SetupProxy => SETUP_PROXY,
            ScriptName::SetupSecurity => SETUP_SECURITY,
            ScriptName::KvmSetup => KVM_SETUP,
            ScriptName::K8sOps => K8S_OPS,
            ScriptName::BkExport => BK_EXPORT,
            ScriptName::BkImport => BK_IMPORT,
            ScriptName::BkGenImages => BK_GEN_IMAGES,
            ScriptName::BkCheckImages => BK_CHECK_IMAGES,
            ScriptName::BkSetupRegistry => BK_SETUP_REGISTRY,
            ScriptName::BkSetupRegistryClient => BK_SETUP_REGISTRY_CLIENT,
            ScriptName::BkPushImages => BK_PUSH_IMAGES,
            ScriptName::BkSyncImages => BK_SYNC_IMAGES,
        }
    }


    /// 从脚本内容解析 VERSION="x" 行（kvm-setup.sh 的头注释较长，多扫几行）
    pub fn version_of(content: &str) -> String {
        for line in content.lines().take(100) {
            let t = line.trim();
            if let Some(rest) = t.strip_prefix("VERSION=") {
                let v = rest.trim_matches('"').trim_matches('\'');
                // 备份家族的历史版本值自带 v 前缀（VERSION="v1.5.0"）：统一剥掉，
                // 显示层只加一次 "v"，避免出现 "vv1.5.0"
                return v.strip_prefix('v').unwrap_or(v).to_string();
            }
        }
        "?".into()
    }
}

/// 远端脚本存放目录（登录用户家目录下，XDG 惯例，重启不丢）
pub const APP_DIR: &str = ".config/linux-setup-gui";

/// 命令里引用的脚本路径：双引号让远端 shell 展开 $HOME
pub fn remote_path(name: &str) -> String {
    format!("\"$HOME/{APP_DIR}/{name}\"")
}

/// 上传用的绝对路径（需先解析家目录）
pub fn abs_remote_path(home: &str, name: &str) -> String {
    format!("{home}/{APP_DIR}/{name}")
}

/// 各机器已解析的家目录缓存（machine_id -> home）
pub fn home_cache() -> &'static std::sync::Mutex<std::collections::HashMap<String, String>> {
    static HOMES: std::sync::OnceLock<std::sync::Mutex<std::collections::HashMap<String, String>>> =
        std::sync::OnceLock::new();
    HOMES.get_or_init(|| std::sync::Mutex::new(std::collections::HashMap::new()))
}

/// 经 backend 解析登录用户家目录（优先取缓存）
pub async fn resolve_home_cached(
    backend: &mut dyn crate::ssh::SshBackend,
    machine_id: &str,
) -> String {
    if let Some(h) = home_cache().lock().ok().and_then(|m| m.get(machine_id).cloned()) {
        return h;
    }
    let (tx, mut rx) = tokio::sync::mpsc::channel(8);
    let (_stx, srx) = tokio::sync::mpsc::channel(4);
    let req = crate::ssh::ExecRequest {
        command: "printf '%s' \"$HOME\"".into(),
        stdin_data: String::new(),
        pty: false,
        timeout: std::time::Duration::from_secs(10),
        no_output_watchdog: None,
        cancel: None,
    };
    let home = match backend.exec_stream(&req, tx, srx).await {
        Ok(_) => {
            let mut text = String::new();
            while let Ok(chunk) = rx.try_recv() {
                text.push_str(&chunk);
            }
            let h = text.trim().to_string();
            if h.starts_with('/') {
                h
            } else {
                "/root".to_string()
            }
        }
        Err(_) => "/root".to_string(),
    };
    if let Ok(mut m) = home_cache().lock() {
        m.insert(machine_id.to_string(), home.clone());
    }
    home
}

/// URL userinfo 段的安全编码：仅保留 unreserved 字符，其余 %XX。
/// （脚本注释特别说明 `!` 必须写成 `%21`）
pub fn percent_encode_userinfo(s: &str) -> String {
    let mut out = String::with_capacity(s.len());
    for b in s.bytes() {
        match b {
            b'A'..=b'Z' | b'a'..=b'z' | b'0'..=b'9' | b'-' | b'_' | b'.' | b'~' => {
                out.push(b as char)
            }
            _ => out.push_str(&format!("%{b:02X}")),
        }
    }
    out
}

/// 替换 setup-proxy.sh 头部的代理常量块（仅这几行，别的不动）。
fn set_const(content: &str, key: &str, value: impl AsRef<str>) -> String {
    let value_s = value.as_ref();
    // 行形如：PROXY_HOST="192.168.40.198"
    let needle_prefix = format!("{key}=\"");
    let mut replaced = false;
    let mut lines: Vec<String> = Vec::with_capacity(content.lines().count());
    for line in content.lines() {
        let trimmed = line.trim_start();
        if !replaced && trimmed.starts_with(&needle_prefix) {
            lines.push(format!("{key}=\"{value_s}\""));
            replaced = true;
        } else {
            lines.push(line.to_string());
        }
    }
    if !replaced {
        eprintln!("[warn] setup-proxy.sh 中未找到常量 {key}，未替换");
    }
    let mut out = lines.join("\n");
    if !content.ends_with('\n') {
        // 保持原文件末尾无换行的形态
    } else {
        out.push('\n');
    }
    out
}

/// 内网/集群地址代理豁免基线（与 setup-proxy.sh 的 NO_PROXY_LIST 内置值一致）。
/// GUI 注入设置页的 no_proxy 时必须与它合并：旧 state.json 里只有 localhost，
/// 直接覆盖会把 RFC1918 网段抹掉，containerd 就会把私服镜像请求送进外网代理
pub const BASE_NO_PROXY: &str =
    "localhost,127.0.0.1,::1,10.0.0.0/8,172.16.0.0/12,192.168.0.0/16,.svc,.cluster.local";

/// 基线 + 用户自定义 no_proxy 合并去重（保序，基线在前）
fn merged_no_proxy(user: &str) -> String {
    let mut out: Vec<String> = Vec::new();
    for part in format!("{BASE_NO_PROXY},{user}").split(',') {
        let p = part.trim();
        if !p.is_empty() && !out.iter().any(|x| x == p) {
            out.push(p.to_string());
        }
    }
    out.join(",")
}

/// 按全局设置生成可上传的 setup-proxy.sh 副本
pub fn render_proxy_script(proxy: &ProxyConfig) -> String {
    let c = SETUP_PROXY;
    let c = set_const(c, "PROXY_HOST", &proxy.host);
    let c = set_const(&c, "HTTP_PORT", &proxy.http_port.to_string());
    let c = set_const(&c, "SOCKS_PORT", &proxy.socks_port.to_string());
    let c = set_const(&c, "PROXY_USER", &proxy.user);
    let c = set_const(&c, "PROXY_PASS_ENC", &percent_encode_userinfo(&proxy.password_plain));
    set_const(&c, "NO_PROXY_LIST", merged_no_proxy(&proxy.no_proxy))
}

/// 按全局设置生成可上传的 setup-registry-client.sh 副本：
/// 「设置 → 镜像加速器」注入 ACCELERATOR_DEFAULT 常量（设置公共加速器步骤用它）
pub fn render_registry_client_script(accelerator: &str) -> String {
    set_const(BK_SETUP_REGISTRY_CLIENT, "ACCELERATOR_DEFAULT", accelerator)
}

/// 需要上传的脚本清单 -> (脚本文件名, 内容)；绝对路径在拿到家目录后由 jobs 层计算。
/// proxy / accelerator / retry 等设置值在此时注入对应脚本头部常量/环境变量默认值
pub fn prepare_uploads(
    names: &[ScriptName],
    settings: &crate::settings::Settings,
) -> Vec<(String, Vec<u8>)> {
    let mut out = Vec::new();
    for n in names {
        let content = match *n {
            ScriptName::SetupProxy => render_proxy_script(&settings.proxy),
            ScriptName::BkSetupRegistryClient => {
                render_registry_client_script(&settings.accelerator)
            }
            _ => n.content().to_string(),
        };
        let content = inject_retry_env(&content, settings);
        out.push((n.file_name().to_string(), content.into_bytes()));
    }
    out
}

/// 给带标准重试模块的脚本注入环境变量默认值（`: "${VAR:=default}"` 保留远端显式环境变量优先）。
/// 插在 shebang 之后；不带重试模块标记的脚本原样返回。
fn inject_retry_env(content: &str, s: &crate::settings::Settings) -> String {
    if !content.contains("# >>> RETRY-MODULE-BEGIN") {
        return content.to_string();
    }
    let max = s.retry_max.max(1);
    let mode = if s.retry_mode == "fixed" { "fixed" } else { "exp" };
    let interval = s.retry_interval_secs.max(1);
    let block = format!(
        "# retry defaults injected by GUI (remote env overrides)\n\
         : \"${{RETRY_MAX:={max}}}\"\n\
         : \"${{RETRY_MODE:={mode}}}\"\n\
         : \"${{RETRY_INTERVAL:={interval}}}\"\n"
    );
    if let Some((first, rest)) = content.split_once('\n')
        && first.starts_with("#!")
    {
        return format!("{first}\n{block}{rest}");
    }
    format!("{block}{content}")
}

/// 解析 os-release 文本 -> DistroInfo
pub fn parse_os_release(text: &str) -> crate::model::DistroInfo {
    use crate::model::{DistroInfo, Family};
    let mut info = DistroInfo::default();
    for line in text.lines() {
        if let Some((k, v)) = line.split_once('=') {
            let v = v.trim_matches('"').to_string();
            match k {
                "ID" => info.id = v,
                "VERSION_ID" => info.version = v,
                "VERSION_CODENAME" => info.codename = v,
                "PRETTY_NAME" => info.pretty = v,
                "ID_LIKE" => info.codename = info.codename.clone() + "|" + &v,
                _ => {}
            }
        }
    }
    info.family = match info.id.as_str() {
        "ubuntu" | "debian" | "linuxmint" | "pop" => Some(Family::Deb),
        // openEuler 25.09 起 os-release 没有 ID_LIKE，必须按显式 ID 认（与 setup-rhel.sh 同口径）
        "rocky" | "almalinux" | "rhel" | "centos" | "fedora" | "openEuler" => Some(Family::Rhel),
        _ => {
            // ID_LIKE 兜底
            let like = format!("{}|{}", info.codename, info.id);
            if like.contains("ubuntu") || like.contains("debian") {
                Some(Family::Deb)
            } else if like.contains("rhel")
                || like.contains("fedora")
                || like.contains("centos")
            {
                Some(Family::Rhel)
            } else {
                None
            }
        }
    };
    info
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn test_percent_encode() {
        assert_eq!(percent_encode_userinfo("Password123!"), "Password123%21");
        assert_eq!(percent_encode_userinfo("abc-_.~"), "abc-_.~");
        assert_eq!(percent_encode_userinfo("a@b#c"), "a%40b%23c");
    }

    #[test]
    fn test_inject_proxy() {
        let proxy = ProxyConfig {
            host: "10.0.0.9".into(),
            http_port: 3128,
            socks_port: 1081,
            user: "u1".into(),
            password_plain: "p!ss".into(),
            password_in_keychain: false,
            no_proxy: "localhost".into(),
        };
        let out = render_proxy_script(&proxy);
        assert!(out.contains("PROXY_HOST=\"10.0.0.9\""));
        assert!(out.contains("HTTP_PORT=\"3128\""));
        assert!(out.contains("SOCKS_PORT=\"1081\""));
        assert!(out.contains("PROXY_USER=\"u1\""));
        assert!(out.contains("PROXY_PASS_ENC=\"p%21ss\""));
        assert!(out.contains(&format!("NO_PROXY_LIST=\"{}\"", merged_no_proxy("localhost"))));
        assert!(out.contains("192.168.0.0/16"), "内网段不能被设置页的旧 no_proxy 抹掉");
        // 原始常量行不再出现（脚本头注释里的历史 IP 不管）
        assert!(!out.contains("PROXY_HOST=\"192.168.40.198\""));
        assert!(!out.contains("PROXY_USER=\"puser\""));
        // 脚本其余部分还在
        assert!(out.contains("do_apply"));
        // 原脚本常量未被改动
        assert!(SETUP_PROXY.contains("PROXY_HOST=\"192.168.40.198\""));
    }

    #[test]
    fn test_inject_proxy_keeps_rfc1918_no_proxy_with_stale_settings() {
        // 旧版 state.json 的 no_proxy 只有 localhost：apply 时仍要保留 RFC1918 与集群域名，
        // 否则 containerd 拉内网私服镜像会走外网代理返回 502
        let mut proxy = ProxyConfig::default();
        proxy.no_proxy = "localhost,127.0.0.1,::1".into();
        let out = render_proxy_script(&proxy);
        assert!(out.contains(&format!("NO_PROXY_LIST=\"{}\"", BASE_NO_PROXY)));

        proxy.no_proxy = String::new();
        let out = render_proxy_script(&proxy);
        assert!(out.contains(&format!("NO_PROXY_LIST=\"{}\"", BASE_NO_PROXY)));

        proxy.no_proxy = "localhost,192.168.40.9,.corp.local".into();
        let out = render_proxy_script(&proxy);
        assert!(out.contains("192.168.0.0/16,.svc,.cluster.local,192.168.40.9,.corp.local\""));
    }

    #[test]
    fn test_inject_retry_env_after_shebang() {
        let mut s = crate::settings::Settings::default();
        s.retry_max = 5;
        s.retry_mode = "fixed".into();
        s.retry_interval_secs = 4;
        let src = "#!/usr/bin/env bash\n# >>> RETRY-MODULE-BEGIN\n";
        let out = inject_retry_env(src, &s);
        assert!(out.starts_with("#!/usr/bin/env bash\n# retry defaults injected by GUI"));
        assert!(out.contains(": \"${RETRY_MAX:=5}\""));
        assert!(out.contains(": \"${RETRY_MODE:=fixed}\""));
        assert!(out.contains(": \"${RETRY_INTERVAL:=4}\""));
        // 不带重试模块标记的脚本不注入
        assert_eq!(
            inject_retry_env("#!/usr/bin/env bash\necho hi\n", &s),
            "#!/usr/bin/env bash\necho hi\n"
        );
        // 上传清单里带模块的脚本会带上注入块，且原始嵌入脚本保持不变
        let up = prepare_uploads(&[ScriptName::BkSyncImages], &s);
        let text = String::from_utf8(up[0].1.clone()).unwrap();
        assert!(text.contains(": \"${RETRY_MODE:=fixed}\""));
        assert!(!BK_SYNC_IMAGES.contains("retry defaults injected by GUI"));
    }

    #[test]
    fn test_parse_os_release() {
        let ubuntu = parse_os_release(
            "ID=ubuntu\nVERSION_ID=24.04\nVERSION_CODENAME=noble\nPRETTY_NAME=\"Ubuntu 24.04\"\n",
        );
        assert_eq!(ubuntu.family, Some(crate::model::Family::Deb));
        assert_eq!(ubuntu.codename, "noble");
        let rocky = parse_os_release(
            "ID=\"rocky\"\nVERSION_ID=\"9.4\"\nPRETTY_NAME=\"Rocky Linux 9.4\"\n",
        );
        assert_eq!(rocky.family, Some(crate::model::Family::Rhel));
        let mint = parse_os_release("ID=linuxmint\nID_LIKE=\"ubuntu debian\"\n");
        assert_eq!(mint.family, Some(crate::model::Family::Deb));
    }

    // 国产衍生版：ID 不在显式名单里、大小写不统一、ID_LIKE 的分隔符有空格也有逗号，
    // 全靠 ID_LIKE 兜底归入两大家族——换源/装 Docker 的步骤靠它选脚本
    // （KVM 等与发行版无关的步骤不挑家族）
    #[test]
    fn test_parse_os_release_derivatives() {
        let openeuler = parse_os_release(
            "NAME=\"openEuler\"\nID=\"openEuler\"\nID_LIKE=\"rhel fedora centos\"\nVERSION_ID=\"24.03\"\n",
        );
        assert_eq!(openeuler.family, Some(crate::model::Family::Rhel));
        assert_eq!(openeuler.id, "openEuler");
        // 25.09 起没有 ID_LIKE：靠显式 ID 认
        let openeuler_2509 = parse_os_release(
            "NAME=\"openEuler\"\nID=\"openEuler\"\nVERSION_ID=\"25.09\"\nPRETTY_NAME=\"openEuler 25.09\"\n",
        );
        assert_eq!(openeuler_2509.family, Some(crate::model::Family::Rhel));

        let kylin = parse_os_release("ID=\"kylin\"\nID_LIKE=\"rhel,fedora,centos\"\nVERSION_ID=\"V10\"\n");
        assert_eq!(kylin.family, Some(crate::model::Family::Rhel));

        // UOS 服务器版与桌面版同 ID、血统不同：判家族只能看 ID_LIKE
        let uos_server = parse_os_release("ID=uos\nID_LIKE=\"rhel fedora centos\"\n");
        assert_eq!(uos_server.family, Some(crate::model::Family::Rhel));
        let uos_desktop = parse_os_release("ID=uos\nID_LIKE=\"debian\"\n");
        assert_eq!(uos_desktop.family, Some(crate::model::Family::Deb));

        // 两大家族之外（openSUSE 等）→ None：只有与发行版无关的步骤适用
        let suse = parse_os_release("ID=\"opensuse-leap\"\nID_LIKE=\"suse opensuse\"\n");
        assert_eq!(suse.family, None);
    }

    #[test]
    fn test_versions() {
        assert_eq!(ScriptName::version_of(SETUP_DEB), "1.1");
        assert_eq!(ScriptName::version_of(SETUP_RHEL), "1.2");
        assert_eq!(ScriptName::version_of(SETUP_IP), "1.2");
        assert_eq!(ScriptName::version_of(SETUP_TIME), "1.0");
        assert_eq!(ScriptName::version_of(SETUP_SECURITY), "1.1");
        assert_eq!(ScriptName::version_of(KVM_SETUP), "1.20");
        // 备份家族的版本值历史风格带 v 前缀；version_of 统一剥掉（显示层只加一次 v）。
        // gen-images/check-images 此前只有 "# 版本: v2.1.1" 注释、没有 VERSION= 赋值，
        // 脚本中心显示成 "v?"——补上赋值行后回归此处
        assert_eq!(ScriptName::version_of(BK_GEN_IMAGES), "2.1.1");
        assert_eq!(ScriptName::version_of(BK_CHECK_IMAGES), "1.0.1");
        assert_eq!(ScriptName::version_of(BK_EXPORT), "1.5.0");
        // GUI 下发的"确认/回滚"命令要真的存在于 setup-ip.sh 里
        assert!(SETUP_IP.contains("net-confirm") && SETUP_IP.contains("net-rollback"));
        // 清单与 oslist 的机器可读块也是两边契约的一部分
        assert!(KVM_SETUP.contains("do_inventory") && KVM_SETUP.contains("OSIDS_BEGIN"));
        // port/ports 子命令与 ---PORTS--- 定界块：GUI 卡片与属性窗口表格的契约
        assert!(SETUP_SECURITY.contains("do_port") && SETUP_SECURITY.contains("---PORTS---"));
    }

    #[test]
    fn test_remote_paths() {
        assert_eq!(
            remote_path("setup-deb.sh"),
            "\"$HOME/.config/linux-setup-gui/setup-deb.sh\""
        );
        assert_eq!(
            abs_remote_path("/home/dev", "setup-deb.sh"),
            "/home/dev/.config/linux-setup-gui/setup-deb.sh"
        );
    }
}
