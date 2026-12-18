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

/// 新建机器默认勾选：探测 + 换源。其余步骤按需在向导里勾，不再有“用途模板”。
pub fn apply_default_steps(machine: &mut Machine, reg: &[StepDef]) {
    machine.enabled_steps = [builtin::NATIVE_DETECT.to_string(), "mirror".to_string()]
        .into_iter()
        .collect();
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
