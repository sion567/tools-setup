//! 步骤注册表：内置 + 外置自定义（TOML）。

pub mod builtin;
pub mod custom;
pub mod schema;

use crate::model::Machine;
use crate::settings::Settings;

use schema::StepDef;

/// 合并注册表（内置在前，自定义按 order 插入）。
/// 自定义步骤目录取设置页配置的 custom_scripts_dir（默认 exe 旁 scripts/）
pub fn registry(settings: &Settings) -> Vec<StepDef> {
    let mut v = builtin::builtin_steps();
    let custom = custom::load_custom_steps_from(&custom::custom_dir(settings));
    v.extend(custom);
    v.sort_by_key(|s| s.order);
    v
}

pub fn find_step<'a>(reg: &'a [StepDef], id: &str) -> Option<&'a StepDef> {
    reg.iter().find(|s| s.id == id)
}

/// 应用模板到机器：初始化默认勾选集合与参数默认值（保留已有值）
pub fn apply_template(machine: &mut Machine, reg: &[StepDef], template_id: &str) {
    machine.template_id = template_id.into();
    let tpl = builtin::templates()
        .into_iter()
        .find(|(id, _, _)| *id == template_id);
    let enabled: Vec<String> = match tpl {
        Some((_, _, steps)) => steps.into_iter().map(|s| s.to_string()).collect(),
        None => vec![builtin::NATIVE_DETECT.to_string()],
    };
    machine.enabled_steps = enabled.into_iter().collect();
    for step in reg {
        if !machine.enabled_steps.contains(&step.id) {
            continue;
        }
        let entry = machine.params.entry(step.id.clone()).or_default();
        for p in &step.params {
            entry.entry(p.key.clone()).or_insert_with(|| p.default_value());
        }
    }
}

/// 追加式应用预设：把预设步骤并集进勾选集合并补参数默认值；不清除已有勾选。
/// （覆盖式 apply_template 仅保留给新建机器用；已有机器切预设一律走这里）
pub fn apply_template_additive(machine: &mut Machine, reg: &[StepDef], template_id: &str) {
    machine.template_id = template_id.into();
    if let Some((_, _, steps)) = builtin::templates()
        .into_iter()
        .find(|(id, _, _)| *id == template_id)
    {
        for s in steps {
            machine.enabled_steps.insert(s.to_string());
        }
    }
    for step in reg {
        if !machine.enabled_steps.contains(&step.id) {
            continue;
        }
        let entry = machine.params.entry(step.id.clone()).or_default();
        for p in &step.params {
            entry.entry(p.key.clone()).or_insert_with(|| p.default_value());
        }
    }
}

/// 参数默认值填充（未启用过该步骤时首次启用调用）
pub fn ensure_params(machine: &mut Machine, step_id: &str, reg: &[StepDef]) {
    if let Some(step) = find_step(reg, step_id) {
        let entry = machine.params.entry(step_id.to_string()).or_default();
        for p in &step.params {
            entry.entry(p.key.clone()).or_insert_with(|| p.default_value());
        }
    }
}
