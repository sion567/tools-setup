//! 步骤声明 schema 与命令模板引擎。
//!
//! 设计目标：加一个新脚本 = 写一份 StepDef（内置）或一份 TOML（外置 scripts/ 目录），
//! 不需要动执行器代码。参数统一是字符串（BTreeMap），表单类型只决定 UI 呈现与拼装方式。

use crate::model::{DistroInfo, Family, Role};
use crate::scripts::ScriptName;

#[derive(Clone, Debug)]
pub enum ParamType {
    /// 单行文本；prefix = 有值时拼在值前（如 "-i"），required = 必填
    Text { default: String, prefix: Option<String>, required: bool },
    /// 下拉；options = (值, 显示名)
    Select { options: Vec<(String, String)> },
    /// 勾选；flag = 勾选时向命令行注入的 flag（必须提供）
    Checkbox { default: bool, flag: String },
}

#[derive(Clone, Debug)]
pub struct ParamDef {
    pub key: String,
    pub label: String,
    pub ptype: ParamType,
    pub help: String,
}

impl ParamDef {
    pub fn text(key: &str, label: &str, default: &str, prefix: Option<&str>, required: bool) -> Self {
        Self {
            key: key.into(),
            label: label.into(),
            ptype: ParamType::Text {
                default: default.into(),
                prefix: prefix.map(|s| s.into()),
                required,
            },
            help: String::new(),
        }
    }
    pub fn select(key: &str, label: &str, options: &[(&str, &str)], default_idx: usize) -> Self {
        let opts: Vec<(String, String)> =
            options.iter().map(|(v, l)| (v.to_string(), l.to_string())).collect();
        Self {
            key: key.into(),
            label: label.into(),
            ptype: ParamType::Select { options: opts },
            help: String::new(),
        }
        .with_default_idx(default_idx)
    }
    fn with_default_idx(mut self, idx: usize) -> Self {
        if let ParamType::Select { options } = &mut self.ptype {
            if idx > 0 && idx < options.len() {
                let chosen = options.remove(idx);
                options.insert(0, chosen);
            }
        }
        self
    }
    pub fn checkbox(key: &str, label: &str, default: bool, flag: &str) -> Self {
        Self {
            key: key.into(),
            label: label.into(),
            ptype: ParamType::Checkbox { default, flag: flag.into() },
            help: String::new(),
        }
    }
    pub fn with_help(mut self, help: &str) -> Self {
        self.help = help.into();
        self
    }
    /// 该参数的默认值
    pub fn default_value(&self) -> String {
        match &self.ptype {
            ParamType::Text { default, .. } => default.clone(),
            ParamType::Select { options } => {
                options.first().map(|(v, _)| v.clone()).unwrap_or_default()
            }
            ParamType::Checkbox { default, .. } => {
                if *default { "true".into() } else { "false".into() }
            }
        }
    }
}

/// 特殊能力标签（由执行器/向导识别）
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct CapFlags {
    /// netplan try 确认接管（倒计时对话框）
    pub netplan_watch: bool,
    /// 从输出抓取 `kubeadm join ...` 命令
    pub capture_join: bool,
    /// 从输出抓取 VM 随机密码（`login pass :` 行）
    pub capture_vm_pass: bool,
    /// 退出码不可靠，需要解析汇总行
    pub parse_summary: bool,
    /// 步骤成功后把机器连接地址改为 ip 参数值
    pub update_host_after: bool,
}

impl std::ops::BitOr for CapFlags {
    type Output = CapFlags;
    fn bitor(self, rhs: CapFlags) -> CapFlags {
        CapFlags {
            netplan_watch: self.netplan_watch || rhs.netplan_watch,
            capture_join: self.capture_join || rhs.capture_join,
            capture_vm_pass: self.capture_vm_pass || rhs.capture_vm_pass,
            parse_summary: self.parse_summary || rhs.parse_summary,
            update_host_after: self.update_host_after || rhs.update_host_after,
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Danger {
    Normal,
    Warn,
    Destructive,
}

/// 脚本来源
#[derive(Clone, Debug)]
pub enum ScriptSource {
    /// 按发行版家族选择内嵌脚本
    EmbeddedPerFamily { deb: ScriptName, rhel: ScriptName },
    /// 指定内嵌脚本
    Embedded(ScriptName),
    /// 外置自定义脚本（exe 旁 scripts/ 目录里的文件名）
    Custom(String),
}

impl ScriptSource {
    pub fn file_name(&self, family: Option<Family>) -> String {
        match self {
            ScriptSource::EmbeddedPerFamily { deb, rhel } => match family {
                Some(Family::Rhel) => rhel.file_name().to_string(),
                _ => deb.file_name().to_string(),
            },
            ScriptSource::Embedded(n) => n.file_name().to_string(),
            ScriptSource::Custom(name) => name.clone(),
        }
    }
    pub fn all_embedded(&self) -> Vec<ScriptName> {
        match self {
            ScriptSource::EmbeddedPerFamily { deb, rhel } => vec![*deb, *rhel],
            ScriptSource::Embedded(n) => vec![*n],
            ScriptSource::Custom(_) => vec![],
        }
    }
}

/// 一个可执行步骤的完整声明
#[derive(Clone, Debug)]
pub struct StepDef {
    pub id: String,
    pub title: String,
    pub order: u32,
    /// 适用发行版家族；空 = 全部。注意：detect 等原生步骤为空。
    pub families: Vec<Family>,
    /// 适用角色；空 = 全部
    pub roles: Vec<Role>,
    /// 仅 Ubuntu（KVM 系列）
    pub ubuntu_only: bool,
    pub script: Option<ScriptSource>,
    /// 命令模板，占位符：{script} 与各参数 key；空串 = 原生步骤（特殊处理）
    pub template: String,
    pub params: Vec<ParamDef>,
    pub needs_root: bool,
    /// 是否申请 PTY（交互确认 / netplan try 场景）
    pub pty: bool,
    /// PTY 模式下预喂的确认词（如 reset），None 则不预喂
    pub confirm_token: Option<String>,
    pub danger: Danger,
    pub caps: CapFlags,
    /// 直连可达时建议跳过（代理类步骤）
    pub suggest_skip_if_direct: bool,
    pub description: String,
    /// 原生步骤标记（模板为空且 id 在 NATIVE 集合内）
    pub native: bool,
}

impl StepDef {
    /// 需要上传的内嵌脚本集合
    pub fn embedded_scripts(&self) -> Vec<ScriptName> {
        self.script.as_ref().map(|s| s.all_embedded()).unwrap_or_default()
    }

    /// 步骤在这台机器上是否适用
    pub fn applies_to(&self, distro: Option<&DistroInfo>, role: Role) -> bool {
        if !self.roles.is_empty() && !self.roles.contains(&role) {
            return false;
        }
        if let Some(d) = distro {
            if !self.families.is_empty() {
                match d.family {
                    Some(f) if self.families.contains(&f) => {}
                    _ => return false,
                }
            }
            if self.ubuntu_only && d.id != "ubuntu" {
                return false;
            }
        } else if !self.families.is_empty() || self.ubuntu_only {
            // 未探测发行版：先只允许与发行版无关的步骤
            return false;
        }
        true
    }
}

/// 用参数表拼出命令行（内层命令，不含 sudo 包装）。
/// 规则：
/// * Text 有值且带 prefix → "prefix value"；无 prefix → value；required 为空报错
/// * Checkbox 勾选 → flag；未勾选 → ""
/// * Select → 值本身
/// * 拼完后收缩多余空白
pub fn build_command(
    def: &StepDef,
    params: &std::collections::BTreeMap<String, String>,
    family: Option<crate::model::Family>,
) -> anyhow::Result<String> {
    if def.template.is_empty() {
        anyhow::bail!("步骤 {} 为原生步骤，请走专用执行路径", def.id);
    }
    let mut out = def.template.clone();
    out = out.replace(
        "{script}",
        &def.script
            .as_ref()
            .map(|s| crate::scripts::remote_path(&s.file_name(family)))
            .unwrap_or_default(),
    );
    for p in &def.params {
        let raw = params.get(&p.key).cloned().unwrap_or_default();
        let piece = match &p.ptype {
            ParamType::Text { prefix, required, .. } => {
                let v = raw.trim().to_string();
                if v.is_empty() {
                    if *required {
                        anyhow::bail!("参数「{}」必填", p.label);
                    }
                    String::new()
                } else {
                    match prefix {
                        Some(px) => format!("{px} {}", crate::util::shell_quote(&v)),
                        None => crate::util::shell_quote(&v),
                    }
                }
            }
            ParamType::Select { .. } => raw.trim().to_string(),
            ParamType::Checkbox { flag, .. } => {
                if raw == "true" { flag.clone() } else { String::new() }
            }
        };
        out = out.replace(&format!("{{{}}}", p.key), &piece);
    }
    // 兜底替换：模板里存在、但没有参数定义的占位符，用注入值原样替换。
    // 注入方（prepare_params 的 source、builtin::img_url_params 的 osvar）负责自带转义:
    // * source 是 "--cloud 'URL'" / "--iso '路径'" 这种多 token 复合值（已内部引好），
    //   整体再 quote 反而会变成一个带空格的单参数，被脚本判成 unknown option
    // * osvar 等简单值由注入方 shell_quote
    // 有参数定义的占位符已在上面处理过，这里替换不到也不会误伤
    for (k, v) in params {
        let ph = format!("{{{k}}}");
        if out.contains(&ph) {
            out = out.replace(&ph, v.trim());
        }
    }
    // 收缩空白（值内部空格已被 shell_quote 保护，这里只影响占位空缺处）
    let collapsed = out.split_whitespace().collect::<Vec<_>>().join(" ");
    Ok(collapsed)
}

/// sudo / root 包装：生成最终经 SSH 执行的完整命令。
/// use_sudo=true 表示"需要提权"：加 sudo 前缀（配套由调用方经 stdin 喂 sudo -S 密码）；
/// false = 原样执行（登录用户已是 root，或步骤无需提权）。
/// 注意：历史版本此参数语义是反的（is_root），导致所有非提权命令被错误套上 sudo
/// 且拿不到密码，sudo -S 静默等待 stdin → 表现为"无输出超时"。
pub fn wrap_final(inner: &str, use_sudo: bool, debug: bool) -> String {
    let mut cmd = String::new();
    if debug {
        cmd.push_str("DEBUG=1 ");
    }
    if use_sudo {
        // -S: stdin 喂密码；-p '': 不打印提示；-E: 保留环境（DEBUG 等）
        cmd.push_str(&format!("sudo -S -p '' -E {}", inner));
    } else {
        cmd.push_str(inner);
    }
    cmd
}

#[cfg(test)]
mod tests {
    use super::*;

    fn def(template: &str, params: Vec<ParamDef>) -> StepDef {
        StepDef {
            id: "t".into(),
            title: "t".into(),
            order: 0,
            families: vec![],
            roles: vec![],
            ubuntu_only: false,
            script: Some(ScriptSource::EmbeddedPerFamily {
                deb: ScriptName::SetupDeb,
                rhel: ScriptName::SetupRhel,
            }),
            template: template.into(),
            params,
            needs_root: true,
            pty: false,
            confirm_token: None,
            danger: Danger::Normal,
            caps: CapFlags::default(),
            suggest_skip_if_direct: false,
            description: String::new(),
            native: false,
        }
    }

    fn m(k: &str, v: &str) -> (String, String) {
        (k.into(), v.into())
    }

    #[test]
    fn build_basic() {
        let d = def(
            "bash {script} docker {mirror} {test}",
            vec![
                ParamDef::select("mirror", "镜像", &[("1", "阿里"), ("2", "清华")], 0),
                ParamDef::checkbox("test", "测试", false, "--test"),
            ],
        );
        let p: std::collections::BTreeMap<_, _> = [m("mirror", "2"), m("test", "true")].into();
        assert_eq!(
            build_command(&d, &p, None).unwrap(),
            "bash \"$HOME/.config/linux-setup-gui/setup-deb.sh\" docker 2 --test"
        );
        let p2: std::collections::BTreeMap<_, _> = [m("mirror", "1"), m("test", "false")].into();
        assert_eq!(
            build_command(&d, &p2, None).unwrap(),
            "bash \"$HOME/.config/linux-setup-gui/setup-deb.sh\" docker 1"
        );
    }

    #[test]
    fn build_text_prefix_and_required() {
        let d = def(
            "bash {script} {iface} {ip} {gw}",
            vec![
                ParamDef::text("iface", "网卡", "", Some("-i"), false),
                ParamDef::text("ip", "IP", "", None, true),
                ParamDef::text("gw", "网关", "", None, true),
            ],
        );
        let p: std::collections::BTreeMap<_, _> = [
            m("iface", "ens33"),
            m("ip", "192.168.1.10/24"),
            m("gw", "192.168.1.1"),
        ]
        .into();
        // getopts 要求 flag 在位置参数前，模板保证顺序
        assert_eq!(
            build_command(&d, &p, None).unwrap(),
            "bash \"$HOME/.config/linux-setup-gui/setup-deb.sh\" -i ens33 192.168.1.10/24 192.168.1.1"
        );
        let empty: std::collections::BTreeMap<_, _> = [].into();
        assert!(build_command(&d, &empty, None).is_err(), "必填参数缺失应报错");
    }

    #[test]
    fn build_fallback_placeholder_injection() {
        // 兜底替换：模板里有占位符但没有对应参数定义——
        // * 简单值（img-url 的 osvar）：注入方已 shell_quote，原样替换
        // * 复合值（kvm-create 的 source）：注入方拼好 "flag '值'" 多 token 串，
        //   必须原样替换（整体再 quote 会变成一个带空格的单参数，脚本判 unknown option）
        let d = def(
            "bash {script} img-url -o {osvar} {cloud_url}",
            vec![ParamDef::text("cloud_url", "URL", "", None, false)],
        );
        let p: std::collections::BTreeMap<_, _> =
            [m("osvar", "centos-stream9"), m("cloud_url", "")].into();
        assert_eq!(
            build_command(&d, &p, None).unwrap(),
            "bash \"$HOME/.config/linux-setup-gui/setup-deb.sh\" img-url -o centos-stream9"
        );

        let d2 = def("bash {script} create -n vm1 {source}", vec![]);
        let p2: std::collections::BTreeMap<_, _> =
            [m("source", "--cloud 'https://example.com/x.img'")].into();
        assert_eq!(
            build_command(&d2, &p2, None).unwrap(),
            "bash \"$HOME/.config/linux-setup-gui/setup-deb.sh\" create -n vm1 --cloud 'https://example.com/x.img'"
        );
    }

    #[test]
    fn build_empty_flags_collapse() {
        let d = def(
            "bash {script} init {a} {c} {swap} {fw}",
            vec![
                ParamDef::text("a", "advertise", "", Some("-a"), false),
                ParamDef::text("c", "cidr", "10.244.0.0/16", Some("-c"), false),
                ParamDef::checkbox("swap", "关swap", true, "--disable-swap"),
                ParamDef::checkbox("fw", "关防火墙", false, "--disable-firewall"),
            ],
        );
        let p: std::collections::BTreeMap<_, _> = [m("a", ""), m("c", "10.96.0.0/12"), m("swap", "true")].into();
        // a 为空、fw 未勾选，占位塌缩
        assert_eq!(
            build_command(&d, &p, None).unwrap(),
            "bash \"$HOME/.config/linux-setup-gui/setup-deb.sh\" init -c 10.96.0.0/12 --disable-swap"
        );
    }

    #[test]
    fn wrap_final_sudo() {
        // use_sudo=false：原样执行（已是 root 或无需提权）
        assert_eq!(
            wrap_final("bash x.sh docker 1", false, false),
            "bash x.sh docker 1"
        );
        // use_sudo=true：加 sudo 前缀（密码由调用方经 stdin 喂给 sudo -S）
        assert_eq!(
            wrap_final("bash x.sh docker 1", true, true),
            "DEBUG=1 sudo -S -p '' -E bash x.sh docker 1"
        );
    }
}
