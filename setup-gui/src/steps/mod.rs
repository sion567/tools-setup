//! 步骤注册表：内置 + 外置自定义（TOML）。

pub mod builtin;
pub mod custom;
pub mod k8s_series;
pub mod schema;

use crate::model::Machine;
use crate::settings::Settings;

use schema::{ParamDef, StepDef, StepGroupDef};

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

/// 全注册表里标记为密钥（via_stdin）的 (step_id, param_key) 列表。
/// 两处脱敏共用：state.json 落盘（model::strip_secrets）与配置导出（config_io::build_export）。
pub fn stdin_secret_param_keys(settings: &Settings) -> Vec<(String, String)> {
    registry(settings)
        .iter()
        .flat_map(|s| {
            s.params
                .iter()
                .filter(|p| p.is_stdin_secret())
                .map(move |p| (s.id.clone(), p.key.clone()))
        })
        .collect()
}

/// 按组收集步骤 id：组按 `StepGroupDef.order` 排，组内步骤按全局 `order` 排。
/// 过滤（families/roles/bk-*/非基础 kvm-*）由调用方传入谓词，注册表不做机器相关判断。
/// 返回 owned String 而非引用，避免渲染阶段与 `step_card(&mut App, …)` 的借用冲突。
/// 未知 group（TOML 写错、空串）归入 custom——永不丢步骤。
pub fn grouped_step_ids(
    reg: &[StepDef],
    groups: &[StepGroupDef],
    pred: impl Fn(&StepDef) -> bool,
) -> Vec<(String, Vec<String>)> {
    let mut sorted: Vec<&StepGroupDef> = groups.iter().collect();
    sorted.sort_by_key(|g| g.order);
    let mut out: Vec<(String, Vec<String>)> =
        sorted.iter().map(|g| (g.id.clone(), Vec::new())).collect();
    // 兜底组必须存在：若调用方传了不含 custom 的组表，补一个到最后，
    // 否则未知 group 的步骤会被静默丢弃。
    let fallback = match out.iter().position(|(id, _)| id.as_str() == builtin::GROUP_CUSTOM) {
        Some(i) => i,
        None => {
            out.push((builtin::GROUP_CUSTOM.to_string(), Vec::new()));
            out.len() - 1
        }
    };
    for step in reg.iter().filter(|s| pred(s)) {
        let idx = out.iter().position(|(id, _)| id == &step.group).unwrap_or(fallback);
        out[idx].1.push(step.id.clone());
    }
    out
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
        ("time-sync", "servers") => non_empty(&s.ntp_servers),
        _ => None,
    }
}

/// 单个参数的默认值解析：设置覆盖优先，回落 ParamDef 内置默认
fn seed_default(step_id: &str, p: &ParamDef, settings: &Settings) -> String {
    settings_param_default(step_id, &p.key, settings).unwrap_or_else(|| p.default_value())
}

/// 动态参数默认值：只依赖 Machine，供 ensure_params（连跑/预览/单步执行）与
/// step_card 渲染共用。此前只有卡片渲染时带入，一键连跑不展开卡片就会漏掉，
/// 导致 init / node-prep 没传 --hostname、节点名落成 localhost。
pub fn dynamic_param_default(machine: &Machine, step_id: &str, key: &str) -> Option<String> {
    dynamic_param_default_from_name(&machine.name, step_id, key)
}

fn dynamic_param_default_from_name(
    machine_name: &str,
    step_id: &str,
    key: &str,
) -> Option<String> {
    match (step_id, key) {
        // k8s Node 名（=主机名）默认取机器名：合法 DNS 名才预填（中文/空格名不猜）
        ("k8s-node-prep", "hostname") | ("init", "hostname") => {
            let n = machine_name.trim().to_lowercase();
            is_valid_node_name(&n).then_some(n)
        }
        _ => None,
    }
}

/// 与脚本 set_hostname 同规则的轻量校验：小写 DNS 名（字母/数字/点/连字符），
/// 首尾字母数字、≤63 字符。仅用于预填判断，最终以脚本侧校验为准
pub fn is_valid_node_name(n: &str) -> bool {
    !n.is_empty()
        && n.len() <= 63
        && n.chars().next().is_some_and(|c| c.is_ascii_lowercase() || c.is_ascii_digit())
        && n.chars().last().is_some_and(|c| c.is_ascii_lowercase() || c.is_ascii_digit())
        && n.chars().all(|c| c.is_ascii_lowercase() || c.is_ascii_digit() || c == '-' || c == '.')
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
/// 家族级自动预勾表：(步骤 id, 参数 key, 家族)——该家族上"必须勾选"的选项。
/// `ensure_params` 首次播种/迁移时自动置 true；一次性标记（family_precheck_done）
/// 保证之后用户手动取消的选择不被回改。
/// 两侧对称：deb/apt 系目前没有必须勾的对应项（firewalld/SELinux 为 RHEL 特有概念，
/// Ubuntu 用 ufw/AppArmor 且 setup-deb.sh 的 init 不接受这两个旗标；swap 全家族必须、
/// 静态默认即勾）。以后有新项在此加一行即可，向导/批量/K8s管理/执行入口全局生效。
const FAMILY_PRECHECK: &[(&str, &str, crate::model::Family)] = &[
    ("init", "disable_firewall", crate::model::Family::Rhel),
    ("init", "selinux_permissive", crate::model::Family::Rhel),
];

pub fn ensure_params(machine: &mut Machine, step_id: &str, reg: &[StepDef], settings: &Settings) {
    if let Some(step) = find_step(reg, step_id) {
        let machine_name = machine.name.clone();
        let entry = machine.params.entry(step_id.to_string()).or_default();
        for p in &step.params {
            let dynamic = dynamic_param_default_from_name(&machine_name, step_id, &p.key);
            let missing = match entry.get(&p.key) {
                // 存量空值 + 有动态默认 → 视同未播种，补种（与卡片渲染层的空值兜底
                // 对齐：渲染层 wizard.rs 对空参数早就会显示动态默认，执行层若仍取
                // 存量空串，就会出现「卡片有值、命令没带 --hostname」的两层不一致
                // ——f2 实测：老机器存着旧版播种的空串，join 后节点名落成 localhost）。
                // 动态默认只在机器名是合法 DNS 名时存在，补种安全；中文/空格机器名
                // 没有动态默认，存量空值保持「留空不改名」。非空存量一律不覆盖
                // （用户手填的值优先）。
                Some(cur) => cur.trim().is_empty() && dynamic.is_some(),
                None => true,
            };
            if missing {
                entry.insert(
                    p.key.clone(),
                    dynamic.unwrap_or_else(|| seed_default(step_id, p, settings)),
                );
            }
        }
        // 家族级自动预勾（见 FAMILY_PRECHECK）：迁移一次性，用户事后取消不被回改。
        // 无 contains_key 过滤——静态播种刚把默认值填进来了，靠标记守卫即可
        let family = machine.distro.as_ref().and_then(|d| d.family);
        let precheck: Vec<&str> = FAMILY_PRECHECK
            .iter()
            .filter(|(sid, _key, f)| *sid == step_id && Some(*f) == family)
            .map(|(_, key, _)| *key)
            .collect();
        if !precheck.is_empty() && !entry.contains_key("family_precheck_done") {
            for key in precheck {
                entry.insert(key.to_string(), "true".to_string());
            }
            entry.insert("family_precheck_done".to_string(), "1".to_string());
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
        s.ntp_servers = "192.168.40.198".into();
        assert_eq!(settings_param_default("k8s", "series", &s).as_deref(), Some("1.38"));
        assert_eq!(settings_param_default("k8s-update", "series", &s).as_deref(), Some("1.38"));
        assert_eq!(settings_param_default("init", "cidr", &s).as_deref(), Some("10.96.0.0/12"));
        assert_eq!(settings_param_default("static-ip", "dns", &s).as_deref(), Some("8.8.8.8"));
        assert_eq!(
            settings_param_default("time-sync", "servers", &s).as_deref(),
            Some("192.168.40.198")
        );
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

    #[test]
    fn ensure_params_seeds_dynamic_hostname_for_batch() {
        let reg = builtin::builtin_steps();
        let settings = Settings::default();
        // 连跑不展开步骤卡片时也要填主机名，否则节点名落成 localhost
        let mut m = Machine::new("K8S-Master", "192.168.122.79");
        ensure_params(&mut m, "init", &reg, &settings);
        ensure_params(&mut m, "k8s-node-prep", &reg, &settings);
        assert_eq!(m.params["init"]["hostname"], "k8s-master");
        assert_eq!(m.params["k8s-node-prep"]["hostname"], "k8s-master");
        let init = builtin::command_for(
            find_step(&reg, "init").unwrap(), &m.params["init"], None,
        ).unwrap();
        assert!(init.contains("--hostname k8s-master"), "{init}");

        // 中文/空格机器名不猜，留空由用户手填；存量空值没有动态默认可补，保持留空
        let mut bad = Machine::new("主节点 1", "192.168.122.80");
        ensure_params(&mut bad, "k8s-node-prep", &reg, &settings);
        assert_eq!(bad.params["k8s-node-prep"]["hostname"], "");
        ensure_params(&mut bad, "k8s-node-prep", &reg, &settings);
        assert_eq!(bad.params["k8s-node-prep"]["hostname"], "");

        // 存量空值 + 机器名可作 Node 名 → 执行层补种动态默认（与卡片渲染层的
        // 空值兜底对齐；此前只补缺键，老机器存的旧版空串不刷新，f2 实测节点名
        // 落成 localhost——卡片显示 f2、命令却没带 --hostname）
        m.params.get_mut("init").unwrap().insert("hostname".into(), String::new());
        ensure_params(&mut m, "init", &reg, &settings);
        assert_eq!(
            m.params["init"]["hostname"], "k8s-master",
            "存量空串应被动态默认补种（渲染层早已如此显示）"
        );

        // 用户手填的非空值不被覆盖
        m.params.get_mut("init").unwrap().insert("hostname".into(), "worker-a".into());
        ensure_params(&mut m, "init", &reg, &settings);
        assert_eq!(m.params["init"]["hostname"], "worker-a");
    }

    #[test]
    fn init_rhel_family_auto_prechecks_firewall_and_selinux() {
        use crate::model::{DistroInfo, Family};
        let distro = |family: Family| DistroInfo {
            family: Some(family),
            id: "test".into(),
            version: "1".into(),
            codename: String::new(),
            arch: "x86_64".into(),
            pretty: String::new(),
        };
        let reg = builtin::builtin_steps();

        // RHEL 系（Fedora 实景：firewalld/SELinux 默认拦 init）→ 两项自动预勾
        let mut fedora = Machine::new("cp1", "10.0.0.1");
        fedora.distro = Some(distro(Family::Rhel));
        ensure_params(&mut fedora, "init", &reg, &Settings::default());
        let p = &fedora.params["init"];
        assert_eq!(p["disable_firewall"], "true", "RHEL 系自动勾关闭 firewalld");
        assert_eq!(p["selinux_permissive"], "true", "RHEL 系自动勾 SELinux permissive");
        assert!(p.contains_key("family_precheck_done"), "迁移标记防回改");

        // 迁移一次性：用户事后取消不被回改
        fedora.params.get_mut("init").unwrap().insert("disable_firewall".into(), "false".into());
        ensure_params(&mut fedora, "init", &reg, &Settings::default());
        assert_eq!(fedora.params["init"]["disable_firewall"], "false");

        // deb 系（Ubuntu 实景）→ 维持静态默认不勾，凭 label 文案自判
        let mut ubuntu = Machine::new("cp2", "10.0.0.2");
        ubuntu.distro = Some(distro(Family::Deb));
        ensure_params(&mut ubuntu, "init", &reg, &Settings::default());
        assert_eq!(ubuntu.params["init"]["disable_firewall"], "false");
        assert_eq!(ubuntu.params["init"]["selinux_permissive"], "false");

        // 未探测过的机器 → 不预勾（init 卡此时也不可见，applies_to 会隐藏）
        let mut unprobed = Machine::new("cp3", "10.0.0.3");
        ensure_params(&mut unprobed, "init", &reg, &Settings::default());
        assert_eq!(unprobed.params["init"]["disable_firewall"], "false");
    }

    #[test]
    fn step_groups_metadata() {
        let groups = builtin::step_groups();
        assert_eq!(groups.len(), 9);
        // chip 顺序必须严格递增，custom 兜底排最后
        let orders: Vec<u32> = groups.iter().map(|g| g.order).collect();
        assert!(orders.windows(2).all(|w| w[0] < w[1]));
        assert_eq!(groups.last().unwrap().id, builtin::GROUP_CUSTOM);
        for g in &groups {
            assert!(!g.title.is_empty(), "组 {} 缺标题", g.id);
        }
        // 组提示必须与页面归属一致：集群编排指路「K8s 管理」页，且不引用未实现的「主机名」
        let k8s = groups.iter().find(|g| g.id == builtin::GROUP_K8S).unwrap();
        assert!(k8s.hint.contains("K8s 管理"));
        assert!(!k8s.hint.contains("主机名"));
    }

    #[test]
    fn builtin_group_snapshot() {
        let reg = builtin::builtin_steps();
        assert_eq!(reg.len(), 96, "内置步骤数变化，请同步更新分组快照"); // 82 + 安全基线 11 张（setup-security.sh）+ kvm-resize - 1（汇总机私服+缓存合卡）+ 1（现网私服探测预填卡）+ 2（kvm-isolate/kvm-forensics 此前定义了但漏进 registry）
        let expected = |id: &str| -> &'static str {
            match id {
                "detect" | "static-ip" | "proxy" => builtin::GROUP_BASICS,
                "mirror" | "sys-update" | "kernel-update" => builtin::GROUP_MIRROR,
                "time-sync" => builtin::GROUP_SYSCONF,
                "docker" | "docker-update" | "proxy-docker" | "registry-private"
                | "registry-accelerator" => builtin::GROUP_DOCKER,
                "k8s" | "containerd-install" | "proxy-containerd" | "containerd-config"
                | "k8s-registry-private" | "k8s-registry-accelerator" | "k8s-node-prep"
                | "k8s-hosts" | "init-precheck" | "init" | "cni" | "join-cp" | "join-worker" | "reset"
                | "repo-switch" | "k8s-update" => builtin::GROUP_K8S,
                "kops-status" | "kops-etcd-backup" | "kops-etcd-restore"
                | "kops-certs-check" | "kops-certs-renew" | "kops-upgrade-precheck"
                | "kops-upgrade-plan" | "kops-upgrade-control" | "kops-drain" | "kops-uncordon"
                | "kops-upgrade-node" | "kops-pods" | "kops-describe"
                | "kops-logs" | "kops-delete" | "kops-workload-on" | "kops-workload-off"
                => builtin::GROUP_K8S_OPS,
                "kvm-check" | "kvm-oslist" | "kvm-osdb-update" | "kvm-install" => builtin::GROUP_KVM,
                "sec-password" | "sec-ssh" | "sec-keys" | "sec-breakglass" | "sec-firewall"
                | "sec-port" | "sec-auditd" | "sec-logship" | "sec-ports" | "sec-audit"
                | "sec-sweep" => builtin::GROUP_SECURITY,
                _ if id.starts_with("kvm-") || id.starts_with("bk-") => builtin::GROUP_CUSTOM,
                _ => panic!("步骤 {} 未纳入分组快照", id),
            }
        };
        for s in &reg {
            assert_eq!(s.group, expected(&s.id), "步骤 {} 分组错误", s.id);
        }
    }

    #[test]
    fn k8s_mgmt_steps_all_exist_in_registry() {
        let reg = builtin::builtin_steps();
        for id in builtin::K8S_MGMT_STEPS {
            assert!(
                reg.iter().any(|s| s.id == id),
                "K8S_MGMT_STEPS 里的 {id} 在内置注册表中不存在（id 写错或步骤被删）"
            );
        }
        // 反向：注册表里被判为集群级的步骤数 = 清单长度，防止清单漏收
        let mgmt = reg.iter().filter(|s| builtin::is_k8s_mgmt_step(&s.id)).count();
        assert_eq!(mgmt, builtin::K8S_MGMT_STEPS.len());
    }

    #[test]
    fn grouped_step_ids_order_and_unknown_group() {
        let reg = builtin::builtin_steps();
        let groups = builtin::step_groups();
        let grouped = grouped_step_ids(&reg, &groups, |_| true);

        // 组顺序 = step_groups() 的 order
        let group_order: Vec<&str> = grouped.iter().map(|(g, _)| g.as_str()).collect();
        assert_eq!(
            group_order,
            vec!["basics", "mirror", "sysconf", "docker", "k8s", "k8s-ops", "kvm", "security", "custom"]
        );

        // 组表输入顺序被打乱时仍按 order 输出
        let shuffled: Vec<StepGroupDef> = groups.iter().rev().cloned().collect();
        let shuffled_ids = grouped_step_ids(&reg, &shuffled, |_| true);
        let shuffled_order: Vec<&str> = shuffled_ids.iter().map(|(g, _)| g.as_str()).collect();
        assert_eq!(shuffled_order, group_order);

        // 组内步骤顺序 = 全局 order
        for (_, ids) in &grouped {
            let orders: Vec<u32> = ids
                .iter()
                .map(|id| find_step(&reg, id).expect("步骤存在").order)
                .collect();
            assert!(orders.windows(2).all(|w| w[0] <= w[1]), "组内顺序必须按全局 order");
        }

        // 未知 group 落入 custom，步骤不丢
        let mut with_unknown = reg.clone();
        let mut unknown = reg[0].clone();
        unknown.id = "from-typo".into();
        unknown.group = "no-such-group".into();
        with_unknown.push(unknown);
        let grouped = grouped_step_ids(&with_unknown, &groups, |_| true);
        let custom_ids = &grouped
            .iter()
            .find(|(g, _)| g.as_str() == builtin::GROUP_CUSTOM)
            .unwrap()
            .1;
        assert!(custom_ids.iter().any(|id| id.as_str() == "from-typo"));
    }

    #[test]
    fn grouped_step_ids_honors_predicate() {
        let reg = builtin::builtin_steps();
        let groups = builtin::step_groups();
        let grouped = grouped_step_ids(&reg, &groups, |s| s.id.starts_with("kops-"));
        let k8s_ops = &grouped
            .iter()
            .find(|(g, _)| g.as_str() == builtin::GROUP_K8S_OPS)
            .unwrap()
            .1;
        assert_eq!(k8s_ops.len(), 17);
        assert!(grouped.iter().all(|(g, ids)| g.as_str() == builtin::GROUP_K8S_OPS || ids.is_empty()));
    }
}
