//! 步骤声明 schema 与命令模板引擎。
//!
//! 设计目标：加一个新脚本 = 写一份 StepDef（内置）或一份 TOML（外置 scripts/ 目录），
//! 不需要动执行器代码。参数统一是字符串（BTreeMap），表单类型只决定 UI 呈现与拼装方式。

use crate::model::{DistroInfo, Family, Role};
use crate::scripts::ScriptName;

/// 经 stdin 喂给脚本的密钥行前缀：`__SECRET__<参数 key>=<值>`
pub const STDIN_SECRET_PREFIX: &str = "__SECRET__";

#[derive(Clone, Debug)]
pub enum ParamType {
    /// 单行文本；prefix = 有值时拼在值前（如 "-i"），required = 必填。
    /// via_stdin = Some(flag) 表示这是密钥：值不走命令行（远端 ps 与本机 trace.log 都
    /// 看得到命令行），命令行上只出现这个 flag，值由执行器经 stdin 喂给脚本
    Text { default: String, prefix: Option<String>, required: bool, via_stdin: Option<String> },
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
    /// 渲染联动：仅当同卡片另一参数的值等于给定值时才显示输入行。
    /// None = 恒显示。只影响 UI 呈现，保存与执行语义不变——隐藏参数的值仍在参数表里，
    /// 命中条件时（command_for / specialize）才被真正取用。
    /// 典型：mirror 的 custom_host 仅在 mirror=custom 时显示（选了编号镜像时
    /// 自定义框有值也不生效，藏着它才不会误导）。
    pub visible_if: Option<(String, String)>,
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
                via_stdin: None,
            },
            help: String::new(),
            visible_if: None,
        }
    }
    /// 渲染联动：声明「仅当参数 key 的值等于 value 时显示本参数」（见字段注释）
    pub fn visible_if(mut self, key: &str, value: &str) -> Self {
        self.visible_if = Some((key.into(), value.into()));
        self
    }
    /// 该参数在当前参数表下是否应显示（wizard 渲染循环据此跳过整行）
    pub fn is_visible(&self, params: &std::collections::BTreeMap<String, String>) -> bool {
        match &self.visible_if {
            None => true,
            Some((k, v)) => params.get(k).map(|x| x == v).unwrap_or(false),
        }
    }
    /// 把该参数标记为密钥：值经 stdin 传给脚本，命令行上只留 flag（见 ParamType::Text）
    pub fn via_stdin(mut self, flag: &str) -> Self {
        if let ParamType::Text { via_stdin, .. } = &mut self.ptype {
            *via_stdin = Some(flag.into());
        }
        self
    }
    /// 该参数是否经 stdin 传值
    pub fn is_stdin_secret(&self) -> bool {
        matches!(&self.ptype, ParamType::Text { via_stdin: Some(_), .. })
    }
    pub fn select(key: &str, label: &str, options: &[(&str, &str)], default_idx: usize) -> Self {
        let opts: Vec<(String, String)> =
            options.iter().map(|(v, l)| (v.to_string(), l.to_string())).collect();
        Self {
            key: key.into(),
            label: label.into(),
            ptype: ParamType::Select { options: opts },
            help: String::new(),
            visible_if: None,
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
            visible_if: None,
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
    /// 参数输入框的占位提示：help 第一句的短形态。
    /// help 是悬停说明（经常上百字），240px 宽的输入框只能放约 17 个汉字——
    /// 整段塞进 hint_text 会被剪得看不懂（登录密码/云镜像 URL/ISO 路径等全部如此）。
    /// 规则：截到第一个句读符（。；，（ 或换行），超 16 字再截断加 …；
    /// 完整 help 由渲染端挂悬停，占位只负责"这个框填什么"的最短提示。
    pub fn short_hint(&self) -> String {
        short_hint(&self.help)
    }
}

/// help → 输入框占位提示（见 ParamDef::short_hint 注释）
pub fn short_hint(help: &str) -> String {
    if help.is_empty() {
        return String::new();
    }
    let cut = help.find(['。', '；', '，', '（', '\n']).unwrap_or(help.len());
    let mut s = help[..cut].trim_end().to_string();
    const MAX: usize = 16;
    if s.chars().count() > MAX {
        s = s.chars().take(MAX - 1).collect::<String>() + "…";
    }
    s
}

/// 步骤卡说明的排版：把整段「句流」按句读拆成独立行，一段一事一行。
/// 此前 200+ 字的长说明（containerd-config 336 字、口令基线 231 字等 32 条）wrap 成
/// 一行到头的密段落，找不到要点边界。
/// * 作者写了显式 \n → 原样尊重（仅剥 **），不再自动拆
/// * 按 。；拆句、去行尾句读符；单句原样返回
/// * 顺带剥掉 **…** 字面星号：egui label 不渲染 markdown，星号只会碍眼
pub fn fmt_description(s: &str) -> String {
    let cleaned = s.replace("**", "");
    if cleaned.contains('\n') {
        return cleaned;
    }
    let mut lines: Vec<&str> = Vec::new();
    let mut rest = cleaned.as_str();
    while let Some(pos) = rest.find(['。', '；']) {
        let (head, tail) = rest.split_at(pos);
        let line = head.trim();
        if !line.is_empty() {
            lines.push(line);
        }
        rest = &tail[3..]; // 句读符「。」「；」都是 3 字节 UTF-8
    }
    let last = rest.trim();
    if !last.is_empty() {
        lines.push(last);
    }
    if lines.len() <= 1 {
        return cleaned;
    }
    lines.join("\n")
}

/// 特殊能力标签（由执行器/向导识别）
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct CapFlags {
    /// netplan try 确认接管（倒计时对话框）
    pub netplan_watch: bool,
    /// 改网络的步骤: 脚本带自动回滚，GUI 看到 ---NET-GUARD--- 标记后另开连接确认
    /// （见 netguard.rs）。确认或回滚之前，作业的收尾被挂起
    pub net_confirm: bool,
    /// 从输出抓取 `kubeadm join ...` 命令
    pub capture_join: bool,
    /// 从输出抓取 VM 随机密码（`login pass :` 行）
    pub capture_vm_pass: bool,
    /// 退出码不可靠，需要解析汇总行
    pub parse_summary: bool,
    /// 步骤成功后把机器连接地址改为 ip 参数值
    pub update_host_after: bool,
    /// 长作业（云镜像下载 / 创建 VM 等）：总超时至少 24h，不跟全局 1h 走
    pub long_job: bool,
}

impl std::ops::BitOr for CapFlags {
    type Output = CapFlags;
    fn bitor(self, rhs: CapFlags) -> CapFlags {
        CapFlags {
            netplan_watch: self.netplan_watch || rhs.netplan_watch,
            net_confirm: self.net_confirm || rhs.net_confirm,
            capture_join: self.capture_join || rhs.capture_join,
            capture_vm_pass: self.capture_vm_pass || rhs.capture_vm_pass,
            parse_summary: self.parse_summary || rhs.parse_summary,
            update_host_after: self.update_host_after || rhs.update_host_after,
            long_job: self.long_job || rhs.long_job,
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

/// 步骤分组（只影响向导呈现，不影响执行顺序/队列）
#[derive(Clone, Debug)]
pub struct StepGroupDef {
    pub id: String,
    pub title: String,
    pub order: u32,
    pub hint: String,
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
    /// 向导分组 id；空/未知 = custom（只影响呈现，不进执行链）
    pub group: String,
}

impl StepDef {
    /// 长作业的总超时下限（秒）：慢链路上 580MB 云镜像可能超过 1 小时
    pub const LONG_JOB_TIMEOUT_SECS: u64 = 24 * 3600;

    /// 该步骤实际使用的总超时：long_job 步骤取全局值与 24h 的较大者，其余照全局
    /// （下限 30s，与执行参数页的口径一致）
    pub fn exec_timeout(&self, global_secs: u64) -> std::time::Duration {
        let secs = if self.caps.long_job {
            global_secs.max(Self::LONG_JOB_TIMEOUT_SECS)
        } else {
            global_secs
        };
        std::time::Duration::from_secs(secs.max(30))
    }

    /// 需要上传的内嵌脚本集合
    pub fn embedded_scripts(&self) -> Vec<ScriptName> {
        self.script.as_ref().map(|s| s.all_embedded()).unwrap_or_default()
    }

    /// 步骤在这台机器上是否适用。
    /// 发行版适配下沉在脚本里（脚本按机器上真实存在的包管理器分派），这里只按家族
    /// 做粗筛；与发行版无关的步骤（静态 IP、KVM…）families 为空 = 任何 Linux 都适用。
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
        } else if !self.families.is_empty() {
            // 未探测发行版：先只允许与发行版无关的步骤
            return false;
        }
        true
    }
}

/// 用参数表拼出命令行（内层命令，不含 sudo 包装）。
/// 规则：
/// * Text 有值且带 prefix → "prefix value"；无 prefix → value；required 为空报错
/// * Text 标记为密钥（via_stdin）且有值 → 命令行上只放它的 flag，值走 stdin_secrets()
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
            ParamType::Text { prefix, required, via_stdin, .. } => {
                let v = raw.trim().to_string();
                if v.is_empty() {
                    if *required {
                        anyhow::bail!("参数「{}」必填", p.label);
                    }
                    String::new()
                } else if let Some(flag) = via_stdin {
                    flag.clone()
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

/// 需要经 stdin 喂给脚本的密钥参数：(参数 key, 值)，只含非空值，顺序与参数定义一致
pub fn stdin_secrets(
    def: &StepDef,
    params: &std::collections::BTreeMap<String, String>,
) -> Vec<(String, String)> {
    def.params
        .iter()
        .filter(|p| p.is_stdin_secret())
        .filter_map(|p| {
            let v = params.get(&p.key).map(|s| s.trim()).unwrap_or_default();
            (!v.is_empty()).then(|| (p.key.clone(), v.to_string()))
        })
        .collect()
}

/// 密钥在 stdin 上的一行：`__SECRET__<key>=<值>`。
/// 带前缀是为了让脚本能把它和 stdin 上的其他内容区分开——比如 sudo -S 的密码行：
/// sudo 凭据还在缓存期时它不会读走那一行，脚本若"读第一行当密码"就会把 sudo 密码
/// 当成 VM 密码。脚本只认这个前缀，其余行一律丢弃。
pub fn stdin_secret_line(key: &str, value: &str) -> String {
    format!("{STDIN_SECRET_PREFIX}{key}={value}\n")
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
            group: String::new(),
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

    // 占位提示 = help 第一句的短形态：240px 输入框只放得下约 17 个汉字，
    // 整段 help 塞 hint_text 会被剪得看不懂（登录密码/云镜像 URL 等 93 个框全部如此）
    #[test]
    fn short_hint_takes_first_clause_and_caps_length() {
        assert_eq!(short_hint(""), "");
        // 登录密码：第一句就是"填什么"的答案
        assert_eq!(
            short_hint("留空=自动生成。密码不经过命令行、也不写进日志；创建完成后在清单该 VM 的「记录凭据」里查看"),
            "留空=自动生成"
        );
        // 截在逗号：网段参数的第一小节是格式本身
        assert_eq!(
            short_hint("网关=网段+1，DHCP=网段+2 ~ 广播-1（可留空自定义起止）"),
            "网关=网段+1"
        );
        // 第一句超 16 字 → 截断加 …（不悬停时也认得出是省略）
        let long = short_hint("执行「列出可用 os-variant」后此参数变下拉框（候选=本机真实可用值）");
        assert!(long.chars().count() <= 16 && long.ends_with('…'), "got: {long}");
        // 无句读符的短 help 原样保留
        assert_eq!(short_hint("必填"), "必填");
    }

    // 步骤说明按句读分行：32 条 100+ 字的长说明（口令基线/containerd-config 等）
    // 此前 wrap 成一行到头的密段落，拆行后一段一事一行
    #[test]
    fn fmt_description_splits_sentence_flow_into_lines() {
        // 真实文案（sec-password）：3 句 → 3 行，行尾句读符去掉、事实原样保留
        let out = fmt_description(
            "口令基线：pwquality 复杂度 + login.defs 90/7/14 有效期 + faillock 连续 5 次\
             失败锁 10 分钟 + pam_pwhistory 口令历史（opasswd 预建 600）。PAM 走各家族正门：\
             deb 投递 pam-configs 片段后 pam-auth-update，RHEL 用 authselect \
             enable-feature with-faillock。存量用户的有效期要单独 chage，本步只改全局默认",
        );
        let lines: Vec<&str> = out.lines().collect();
        assert_eq!(lines.len(), 3, "three sentences -> three lines: {out:?}");
        assert!(lines[0].starts_with("口令基线"));
        assert!(lines[1].starts_with("PAM 走各家族正门"));
        assert!(lines[2].starts_with("存量用户的有效期"));
        assert!(!out.contains('。') && !out.contains('；'), "trailing punctuation stripped: {out:?}");

        // 作者显式 \n 原样尊重（不叠加自动拆分）
        assert_eq!(fmt_description("第一行\n第二句；还是这行"), "第一行\n第二句；还是这行");

        // 单句原样；空串原样
        assert_eq!(fmt_description("只有一句话"), "只有一句话");
        assert_eq!(fmt_description(""), "");

        // ** 字面星号剥掉（egui label 不渲染 markdown）；分号边界同样成行
        let out2 = fmt_description("只改 daemon.json；**不碰 containerd**。地址累加合并");
        let lines2: Vec<&str> = out2.lines().collect();
        assert_eq!(lines2.len(), 3, "semicolon splits too: {out2:?}");
        assert!(!out2.contains("**"), "literal markdown stars stripped: {out2:?}");
        assert!(lines2[1] == "不碰 containerd");
    }
}
