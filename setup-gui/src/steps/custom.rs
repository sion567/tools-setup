//! 外置自定义步骤：exe 旁 scripts/ 目录下的 `*.sh + 同名 *.toml`。
//!
//! TOML 格式示例：
//! ```toml
//! id = "my-step"
//! title = "我的步骤"
//! order = 35
//! families = ["deb"]          # 可选：deb / rhel
//! roles = []                  # 可选：control_plane / worker / standalone
//! script = "my-step.sh"       # 同目录下的脚本文件名
//! template = "bash {script} {mirror} {verbose}"
//! needs_root = true
//! pty = false
//! confirm_token = ""
//! danger = "normal"           # normal / warn / destructive
//! description = "说明"
//! group = "docker"            # 可选：basics/mirror/sysconf/docker/k8s/k8s-ops/kvm/custom；缺省/未知 → custom
//!
//! [[params]]
//! key = "mirror"
//! label = "镜像"
//! type = "select"             # text / select / checkbox
//! options = ["1=阿里", "2=清华"]
//! default = "1"
//! required = false
//! prefix = ""
//!
//! [[params]]
//! key = "verbose"
//! label = "详细输出"
//! type = "checkbox"
//! default = false
//! flag = "--verbose"
//! ```

use super::schema::{Danger, ParamDef, ParamType, ScriptSource, StepDef};
use anyhow::Result;
use std::path::PathBuf;

/// 自定义脚本目录（exe 同目录 scripts/，可被设置覆盖）
pub fn custom_dir(settings: &crate::settings::Settings) -> PathBuf {
    if let Some(p) = &settings.custom_scripts_dir {
        return PathBuf::from(p);
    }
    std::env::current_exe()
        .ok()
        .and_then(|p| p.parent().map(|d| d.to_path_buf()))
        .unwrap_or_else(|| PathBuf::from("."))
        .join("scripts")
}

#[derive(serde::Deserialize, Debug)]
#[serde(default)]
struct CustomStepToml {
    id: String,
    title: String,
    order: u32,
    families: Vec<String>,
    roles: Vec<String>,
    script: String,
    template: String,
    needs_root: bool,
    pty: bool,
    confirm_token: String,
    danger: String,
    description: String,
    /// 向导分组 id；缺省/未知 → custom（与其它字段不同，不因未知值报错）
    group: String,
    params: Vec<CustomParamToml>,
}

impl Default for CustomStepToml {
    fn default() -> Self {
        Self {
            id: String::new(),
            title: String::new(),
            order: 1000,
            families: vec![],
            roles: vec![],
            script: String::new(),
            template: String::new(),
            needs_root: true,
            pty: false,
            confirm_token: String::new(),
            danger: "normal".into(),
            description: String::new(),
            group: String::new(),
            params: vec![],
        }
    }
}

#[derive(serde::Deserialize, Debug)]
#[serde(default)]
struct CustomParamToml {
    key: String,
    label: String,
    #[serde(rename = "type")]
    ptype: String,
    options: Vec<String>,
    default: toml::Value,
    required: bool,
    prefix: String,
    flag: String,
    /// 非空时该参数是密钥: 值经 stdin 传给脚本（`__SECRET__<key>=<值>` 一行），
    /// 命令行上只放这个 flag。密码不该出现在命令行上（远端 ps 可见）
    via_stdin: String,
    help: String,
}

/// toml::Value -> 表单字符串
fn value_to_string(v: &toml::Value) -> String {
    match v {
        toml::Value::String(s) => s.clone(),
        toml::Value::Boolean(b) => b.to_string(),
        toml::Value::Integer(i) => i.to_string(),
        toml::Value::Float(f) => f.to_string(),
        _ => String::new(),
    }
}

impl Default for CustomParamToml {
    fn default() -> Self {
        Self {
            key: String::new(),
            label: String::new(),
            ptype: "text".into(),
            options: vec![],
            default: toml::Value::String(String::new()),
            required: false,
            prefix: String::new(),
            flag: String::new(),
            via_stdin: String::new(),
            help: String::new(),
        }
    }
}

fn parse_param(p: CustomParamToml) -> Result<ParamDef> {
    if p.key.is_empty() || p.label.is_empty() {
        anyhow::bail!("param 缺少 key/label: {p:?}");
    }
    let ptype = match p.ptype.as_str() {
        "text" => ParamType::Text {
            default: value_to_string(&p.default),
            prefix: if p.prefix.is_empty() { None } else { Some(p.prefix.clone()) },
            required: p.required,
            via_stdin: if p.via_stdin.is_empty() { None } else { Some(p.via_stdin.clone()) },
        },
        "select" => {
            let mut options = Vec::new();
            for o in &p.options {
                match o.split_once('=') {
                    Some((v, l)) => options.push((v.trim().to_string(), l.trim().to_string())),
                    None => options.push((o.trim().to_string(), o.trim().to_string())),
                }
            }
            // default 指定的值排到首位
            let default_str = value_to_string(&p.default);
            if !default_str.is_empty() {
                if let Some(pos) = options.iter().position(|(v, _)| *v == default_str) {
                    let chosen = options.remove(pos);
                    options.insert(0, chosen);
                }
            }
            ParamType::Select { options }
        }
        "checkbox" => ParamType::Checkbox { default: value_to_string(&p.default) == "true", flag: p.flag.clone() },
        other => anyhow::bail!("未知参数类型: {other}"),
    };
    Ok(ParamDef { key: p.key, label: p.label, ptype, help: p.help, visible_if: None })
}

fn parse_step(t: CustomStepToml) -> Result<StepDef> {
    if t.id.is_empty() || t.title.is_empty() || t.script.is_empty() || t.template.is_empty() {
        anyhow::bail!("自定义步骤缺少 id/title/script/template");
    }
    if !t.script.ends_with(".sh") || t.script.contains('/') || t.script.contains('\\') {
        anyhow::bail!("script 必须是同目录下的 .sh 文件名: {}", t.script);
    }
    let families = t
        .families
        .iter()
        .map(|f| match f.as_str() {
            "deb" => Ok(crate::model::Family::Deb),
            "rhel" => Ok(crate::model::Family::Rhel),
            other => anyhow::bail!("未知 family: {other}（可选 deb/rhel）"),
        })
        .collect::<Result<Vec<_>>>()?;
    let roles = t
        .roles
        .iter()
        .map(|r| match r.as_str() {
            "control_plane" => Ok(crate::model::Role::ControlPlane),
            "worker" => Ok(crate::model::Role::Worker),
            "standalone" => Ok(crate::model::Role::Standalone),
            other => anyhow::bail!("未知 role: {other}"),
        })
        .collect::<Result<Vec<_>>>()?;
    let danger = match t.danger.as_str() {
        "normal" => Danger::Normal,
        "warn" => Danger::Warn,
        "destructive" => Danger::Destructive,
        other => anyhow::bail!("未知 danger: {other}"),
    };
    // group 是唯一"未知值不报错"的字段：空串/未知组 id 一律映射到 custom，
    // 否则旧 TOML 或写错组名会让整个步骤消失（违反"永不丢步骤"）。
    let raw_group = t.group.trim();
    let group = if super::builtin::step_groups().iter().any(|g| g.id.as_str() == raw_group) {
        raw_group.to_string()
    } else {
        super::builtin::GROUP_CUSTOM.to_string()
    };
    let params = t.params.into_iter().map(parse_param).collect::<Result<Vec<_>>>()?;
    Ok(StepDef {
        group,
        id: t.id,
        title: t.title,
        order: t.order,
        families,
        roles,
        script: Some(ScriptSource::Custom(t.script)),
        template: t.template,
        params,
        needs_root: t.needs_root,
        pty: t.pty,
        confirm_token: if t.confirm_token.is_empty() { None } else { Some(t.confirm_token) },
        danger,
        caps: Default::default(),
        suggest_skip_if_direct: false,
        description: t.description,
        native: false,
    })
}

/// 加载目录下全部 *.toml 自定义步骤；同名 .sh 的存在性校验
pub fn load_custom_steps_from(dir: &PathBuf) -> Vec<StepDef> {
    let mut out = Vec::new();
    let Ok(entries) = std::fs::read_dir(dir) else {
        return out;
    };
    let mut tomls: Vec<PathBuf> = entries
        .flatten()
        .map(|e| e.path())
        .filter(|p| p.extension().map(|e| e == "toml").unwrap_or(false))
        .collect();
    tomls.sort();
    for path in tomls {
        let text = match std::fs::read_to_string(&path) {
            Ok(t) => t,
            Err(e) => {
                eprintln!("[warn] 读取 {} 失败: {e}", path.display());
                continue;
            }
        };
        match toml::from_str::<CustomStepToml>(&text)
            .map_err(anyhow::Error::from)
            .and_then(parse_step)
        {
            Ok(step) => {
                let script_path = path.with_file_name(
                    step.script.as_ref().map(|s| match s {
                        ScriptSource::Custom(n) => n.clone(),
                        _ => String::new(),
                    }).unwrap_or_default(),
                );
                if !script_path.exists() {
                    eprintln!(
                        "[warn] 自定义步骤 {} 的脚本不存在: {}",
                        step.id,
                        script_path.display()
                    );
                    continue;
                }
                out.push(step);
            }
            Err(e) => {
                eprintln!("[warn] 解析 {} 失败: {e}", path.display());
            }
        }
    }
    out
}

/// 自定义脚本文件内容（ScriptSource::Custom 用）
pub fn custom_script_content(
    settings: &crate::settings::Settings,
    file_name: &str,
) -> Option<Vec<u8>> {
    std::fs::read(custom_dir(settings).join(file_name)).ok()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parse_minimal_toml() {
        let text = r#"
id = "echo-hello"
title = "Echo 测试"
order = 35
script = "echo-hello.sh"
template = "bash {script} {name} {verbose}"
needs_root = false

[[params]]
key = "name"
label = "名字"
type = "text"
required = true

[[params]]
key = "verbose"
label = "详细"
type = "checkbox"
flag = "-v"
default = false

[[params]]
key = "mirror"
label = "镜像"
type = "select"
options = ["1=阿里", "2=清华"]
default = "2"
"#;
        let t: CustomStepToml = toml::from_str(text).unwrap();
        let step = parse_step(t).unwrap();
        assert_eq!(step.id, "echo-hello");
        assert_eq!(step.params.len(), 3);
        let select = &step.params[2];
        assert_eq!(select.default_value(), "2");
        // 命令构造
        let mut p = std::collections::BTreeMap::new();
        p.insert("name".to_string(), "world".to_string());
        p.insert("verbose".to_string(), "true".to_string());
        p.insert("mirror".to_string(), "1".to_string());
        let cmd = super::super::schema::build_command(&step, &p, None).unwrap();
        // 模板只有 {script} {name} {verbose}，mirror 参数无占位即被忽略
        assert_eq!(cmd, "bash \"$HOME/.config/linux-setup-gui/echo-hello.sh\" world -v");
    }

    #[test]
    fn reject_bad_script_path() {
        let t: CustomStepToml = toml::from_str(
            r#"
id = "x"
title = "x"
script = "../evil.sh"
template = "bash {script}"
"#,
        )
        .unwrap();
        assert!(parse_step(t).is_err());
    }

    #[test]
    fn toml_group_defaults_to_custom_and_accepts_known_group() {
        let base = r#"
id = "x"
title = "x"
script = "x.sh"
template = "bash {script}"
"#;
        // 缺 group → custom（旧 TOML 向后兼容）
        let t: CustomStepToml = toml::from_str(base).unwrap();
        assert_eq!(parse_step(t).unwrap().group, crate::steps::builtin::GROUP_CUSTOM);

        // 未知 group → custom，不报错（与其它字段的校验风格刻意不同）
        let t: CustomStepToml = toml::from_str(&format!("{base}\ngroup = \"typo\"\n")).unwrap();
        assert_eq!(parse_step(t).unwrap().group, crate::steps::builtin::GROUP_CUSTOM);

        // 已知 group → trim 后透传
        let t: CustomStepToml = toml::from_str(&format!("{base}\ngroup = \" docker \"\n")).unwrap();
        assert_eq!(parse_step(t).unwrap().group, "docker");
    }
}
