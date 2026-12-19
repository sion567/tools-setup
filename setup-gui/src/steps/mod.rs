//! 步骤注册表：内置 + 外置自定义（TOML）。

pub mod builtin;
pub mod custom;
pub mod k8s_series;
pub mod schema;

use crate::model::Machine;
use crate::settings::Settings;

use schema::{ParamDef, StepDef};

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

/// 设置页「默认参数」→ 内置步骤参数键的覆盖。
/// 命中的键在参数表首次播种时替代 ParamDef 内置默认值；None / 空串 = 用内置默认。
/// 只映射语义明确的键：安装与组件更新跟随同一个大版本（kops-upgrade-* 默认
/// 「当前系列·补丁升级」，语义不同，不覆盖）；设置值原样透传——填了候选外的
/// 版本（如 1.39）向导下拉会原样显示，脚本侧 pkgs.k8s.io 再给出明确报错。
pub fn settings_param_default(step_id: &str, key: &str, s: &Settings) -> Option<String> {
    let non_empty = |raw: &str| {
        let t = raw.trim();
        (!t.is_empty()).then(|| t.to_string())
    };
    match (step_id, key) {
        ("k8s" | "k8s-update", "series") => non_empty(&s.k8s_series),
        ("init", "cidr") => non_empty(&s.pod_cidr),
        ("static-ip", "dns") => non_empty(&s.default_dns),
        _ => None,
    }
}

/// 单个参数的默认值解析：设置覆盖优先，回落 ParamDef 内置默认
fn seed_default(step_id: &str, p: &ParamDef, settings: &Settings) -> String {
    settings_param_default(step_id, &p.key, settings).unwrap_or_else(|| p.default_value())
}

/// 新建机器默认勾选：探测 + 换源。其余步骤按需在向导里勾，不再有“用途模板”。
pub fn apply_default_steps(machine: &mut Machine, reg: &[StepDef], settings: &Settings) {
    machine.enabled_steps = [builtin::NATIVE_DETECT.to_string(), "mirror".to_string()]
        .into_iter()
        .collect();
    for step in reg {
        if !machine.enabled_steps.contains(&step.id) {
            continue;
        }
        let entry = machine.params.entry(step.id.clone()).or_default();
        for p in &step.params {
            entry.entry(p.key.clone()).or_insert_with(|| seed_default(&step.id, p, settings));
        }
    }
}

/// 参数默认值填充（未启用过该步骤时首次启用调用）
pub fn ensure_params(machine: &mut Machine, step_id: &str, reg: &[StepDef], settings: &Settings) {
    if let Some(step) = find_step(reg, step_id) {
        let entry = machine.params.entry(step_id.to_string()).or_default();
        for p in &step.params {
            entry.entry(p.key.clone()).or_insert_with(|| seed_default(step_id, p, settings));
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn settings_defaults_map_to_step_params() {
        let mut s = Settings::default();
        s.k8s_series = "1.38".into();
        s.pod_cidr = "10.96.0.0/12".into();
        s.default_dns = "8.8.8.8".into();
        assert_eq!(settings_param_default("k8s", "series", &s).as_deref(), Some("1.38"));
        assert_eq!(settings_param_default("k8s-update", "series", &s).as_deref(), Some("1.38"));
        assert_eq!(settings_param_default("init", "cidr", &s).as_deref(), Some("10.96.0.0/12"));
        assert_eq!(settings_param_default("static-ip", "dns", &s).as_deref(), Some("8.8.8.8"));
        // 升级步骤默认「当前系列·补丁升级」，不跟随安装大版本
        assert!(settings_param_default("kops-upgrade-control", "series", &s).is_none());
        assert!(settings_param_default("kops-upgrade-node", "series", &s).is_none());
        // 无关步骤/键不误伤（自定义步骤天然不匹配）
        assert!(settings_param_default("kvm-create", "osvar", &s).is_none());
        assert!(settings_param_default("whatever", "whatever", &s).is_none());
    }

    #[test]
    fn seeding_prefers_settings_then_builtin_default() {
        let reg = builtin::builtin_steps();
        let step = reg.iter().find(|s| s.id == "k8s").expect("k8s step");
        let series_param = step.params.iter().find(|p| p.key == "series").unwrap();
        // 设置了 → 覆盖
        let mut s = Settings::default();
        s.k8s_series = "1.36".into();
        assert_eq!(seed_default("k8s", series_param, &s), "1.36");
        // 没设置 → 内置默认（最新 1.38）
        assert_eq!(seed_default("k8s", series_param, &Settings::default()), "1.38");
        // 设置为纯空白等价于没设置
        s.k8s_series = "  ".into();
        assert_eq!(seed_default("k8s", series_param, &s), "1.38");
    }
}
