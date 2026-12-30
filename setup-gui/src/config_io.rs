//! 配置导出/导入：把勾选的机器打包成单个 JSON 文件，在另一台电脑上合并导入。
//!
//! 设计口径（ROADMAP 近期项 6，2026-12-30 定稿）：
//! * 密码/口令/凭据**不随包**——钥匙串条目绑定原电脑（DPAPI），包里只有标记；
//!   导入后对要操作的机器重新填一次密码即可，勾「记住」则进新机的钥匙串
//! * 任务历史**不随包**——作业流水属于本机，不属于配置
//! * 导出是「勾选带出」：勾机器，自动带上 jump_via 跳板机（传递闭包）与所属分组；
//!   cluster 归属不随包（另一台机器没有集群注册，悬空引用置 None = 未归属，幂等无害）
//! * 导入是「合并」：machine_id 已存在则跳过；同 IP:port 已被别的 id 占用也跳过
//!   （两台同 IP 会在连接池/凭据登记上打架）；不提供整体替换

use serde::{Deserialize, Serialize};
use std::collections::BTreeSet;

pub const FORMAT_VERSION: u32 = 1;

#[derive(Serialize, Deserialize, Clone, Debug)]
pub struct ConfigFile {
    pub format_version: u32,
    pub exported_at: String,
    pub app_version: String,
    pub groups: Vec<crate::model::Group>,
    pub machines: Vec<crate::model::Machine>,
    pub vm_creds: Vec<crate::model::VmCreatedCred>,
}

#[derive(Default, Clone, Debug)]
pub struct ImportReport {
    pub added_machines: Vec<String>,
    /// "name：原因"
    pub skipped_machines: Vec<String>,
    pub added_groups: Vec<String>,
    pub added_vm_creds: usize,
    /// 跳板机悬空置空之类的提示
    pub notes: Vec<String>,
}

impl ImportReport {
    pub fn summary(&self) -> String {
        let mut parts = Vec::new();
        if !self.added_machines.is_empty() {
            parts.push(format!("新增机器 {}（{}）", self.added_machines.len(), self.added_machines.join("、")));
        }
        if !self.skipped_machines.is_empty() {
            parts.push(format!("跳过 {}（{}）", self.skipped_machines.len(), self.skipped_machines.join("；")));
        }
        if !self.added_groups.is_empty() {
            parts.push(format!("新增分组 {}（{}）", self.added_groups.len(), self.added_groups.join("、")));
        }
        if self.added_vm_creds > 0 {
            parts.push(format!("VM 凭据记录 {}", self.added_vm_creds));
        }
        for n in &self.notes {
            parts.push(n.clone());
        }
        if parts.is_empty() {
            "包里没有需要导入的内容".into()
        } else {
            parts.join("；")
        }
    }
}

/// 勾选导出：selected = 机器 id 集合。
/// 自动补齐：jump_via 跳板机（传递闭包）、被带机器引用到的分组；
/// vm_creds 只带宿主在集合里的；cluster_id 一律置 None（见模块注释）。
pub fn build_export(state: &crate::model::AppState, selected: &BTreeSet<String>) -> ConfigFile {
    // 跳板机闭包：勾了的机器若经宿主机跳板，跳板机必须一起走，否则现场连不上
    let mut ids: Vec<String> = selected.iter().cloned().collect();
    let mut i = 0;
    while i < ids.len() {
        let cur = ids[i].clone();
        i += 1;
        if let Some(m) = state.machine(&cur) {
            if let Some(j) = &m.jump_via {
                if !ids.contains(j) && state.machine(j).is_some() {
                    ids.push(j.clone());
                }
            }
        }
    }
    // 密钥脱敏与落盘（model::strip_secrets）同一口径：内存里的 state 是带明文的，
    // 导出包要离开这台电脑，密码/口令/参数密钥一律清空，钥匙串标记重置
    // （新机上下次同步自然提示重新输入）。step_states/probe 保留——
    // “装到哪一步了”正是导出要搬的东西。
    let secret_params = crate::steps::stdin_secret_param_keys(&state.settings);
    let machines: Vec<crate::model::Machine> = state
        .machines
        .iter()
        .filter(|m| ids.contains(&m.id))
        .cloned()
        .map(|mut m| {
            m.cluster_id = None;
            m.password_in_keychain = false;
            m.passphrase_in_keychain = false;
            match &mut m.auth {
                crate::model::AuthMethod::Password { password } => password.clear(),
                crate::model::AuthMethod::KeyFile { passphrase, .. } => *passphrase = None,
            }
            for (step_id, key) in &secret_params {
                if let Some(p) = m.params.get_mut(step_id) {
                    p.remove(key);
                }
            }
            m
        })
        .collect();
    let group_ids: BTreeSet<String> =
        machines.iter().filter_map(|m| m.group_id.clone()).collect();
    let groups: Vec<crate::model::Group> = state
        .groups
        .iter()
        .filter(|g| group_ids.contains(&g.id))
        .cloned()
        .collect();
    let vm_creds: Vec<crate::model::VmCreatedCred> = state
        .vm_created_creds
        .iter()
        .filter(|c| ids.contains(&c.host_machine_id))
        .cloned()
        .collect();
    ConfigFile {
        format_version: FORMAT_VERSION,
        exported_at: crate::util::now_string(),
        app_version: env!("CARGO_PKG_VERSION").into(),
        groups,
        machines,
        vm_creds,
    }
}

/// 导出里比勾选多带出来的机器（跳板机闭包），UI 用它显示"自动带上了谁"。
pub fn extra_machines_for_hint(
    state: &crate::model::AppState,
    selected: &BTreeSet<String>,
) -> Vec<String> {
    let file = build_export(state, selected);
    let selected_ids: BTreeSet<&String> = selected.iter().collect();
    file.machines
        .iter()
        .filter(|m| !selected_ids.contains(&m.id))
        .map(|m| m.name.clone())
        .collect()
}

/// 合并导入：分组合并（按 id）、机器合并（按 id，同 IP:port 冲突跳过）、
/// VM 凭据合并（宿主 machine_id + VM 名定位，宿主不在当前清单的丢弃）。
/// 不改任何密码相关字段：包里的标记在导入机会在下次同步时自然失效并提示重新输入。
pub fn apply_import(state: &mut crate::model::AppState, file: &ConfigFile) -> ImportReport {
    let mut rep = ImportReport::default();
    if file.format_version != FORMAT_VERSION {
        rep.notes.push(format!(
            "包格式版本 {} 与本工具 {} 不同，已按最新口径尽力合并",
            file.format_version, FORMAT_VERSION
        ));
    }
    for g in &file.groups {
        if state.groups.iter().any(|x| x.id == g.id) {
            continue;
        }
        rep.added_groups.push(g.name.clone());
        state.groups.push(g.clone());
    }
    let mut imported_ids: Vec<String> = Vec::new();
    for m in &file.machines {
        if state.machines.iter().any(|x| x.id == m.id) {
            rep.skipped_machines.push(format!("「{}」清单里已有同 id 机器", m.name));
            continue;
        }
        if let Some(ex) = state.machines.iter().find(|x| x.host == m.host && x.port == m.port) {
            rep.skipped_machines.push(format!("「{}」IP 已被机器「{}」占用", m.name, ex.name));
            continue;
        }
        rep.added_machines.push(m.name.clone());
        imported_ids.push(m.id.clone());
        state.machines.push(m.clone());
    }
    // 全部机器就位后再解析跳板机引用：跳板可能在包里（顺序无关），也可能本机已有
    for id in &imported_ids {
        let dangling = {
            let m = state.machine(id).expect("just added");
            match &m.jump_via {
                Some(j) => state.machine(j).is_none(),
                None => false,
            }
        };
        if dangling {
            let name = state.machine(id).map(|m| m.name.clone()).unwrap_or_default();
            if let Some(m) = state.machine_mut(id) {
                m.jump_via = None;
            }
            rep.notes.push(format!("机器「{name}」的跳板机不在清单，已改为直连"));
        }
    }
    for c in &file.vm_creds {
        if !state.machines.iter().any(|x| x.id == c.host_machine_id) {
            continue; // 宿主没进来（手工裁剪的包）：凭据没有落点
        }
        if state.vm_created_creds.iter().any(|x| {
            x.host_machine_id == c.host_machine_id && x.vm_name == c.vm_name
        }) {
            continue;
        }
        state.vm_created_creds.push(c.clone());
        rep.added_vm_creds += 1;
    }
    rep
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::model::{AppState, AuthMethod, Group, Machine, VmCreatedCred};

    fn machine(id: &str, name: &str, host: &str, group: Option<&str>, jump: Option<&str>) -> Machine {
        let mut m = Machine::new(name, host);
        m.id = id.into();
        m.group_id = group.map(|s| s.into());
        m.jump_via = jump.map(|s| s.into());
        m
    }

    fn fixture() -> AppState {
        let mut st = AppState::default();
        st.groups = vec![
            Group { id: "g-office".into(), name: "公司内网".into() },
            Group { id: "g-cust".into(), name: "客户A".into() },
        ];
        // host 是跳板机（公司内网），cust-vm 经它跳板
        st.machines = vec![
            machine("m-jump", "跳板宿主", "10.0.0.1", Some("g-office"), None),
            machine("m-cust", "客户前端机", "192.168.50.10", Some("g-cust"), Some("m-jump")),
            machine("m-cloud", "云主机", "1.2.3.4", None, None),
        ];
        for m in &mut st.machines {
            m.cluster_id = Some("cluster-1".into());
            m.auth = AuthMethod::Password { password: "pw".into() };
            m.remember_password = true;
            m.password_in_keychain = true;
            // kvm-create 的登录密码是 via_stdin 密钥参数：参数框里的值也不许进包
            let mut p = std::collections::BTreeMap::new();
            p.insert("vmpass".to_string(), "S3cret!pass".to_string());
            p.insert("name".to_string(), "vm-x".to_string());
            m.params.insert("kvm-create".to_string(), p);
        }
        st.vm_created_creds = vec![
            VmCreatedCred {
                host_machine_id: "m-jump".into(),
                vm_name: "vm-a".into(),
                username: "ubuntu".into(),
                password: "vp".into(),
                password_in_keychain: true,
            },
            VmCreatedCred {
                host_machine_id: "m-cloud".into(),
                vm_name: "vm-b".into(),
                username: "root".into(),
                password: "vp2".into(),
                password_in_keychain: true,
            },
        ];
        st
    }

    fn sel(ids: &[&str]) -> BTreeSet<String> {
        ids.iter().map(|s| s.to_string()).collect()
    }

    // 勾一台经跳板的机器：跳板机与两个分组都自动带包；cluster 归属不随包；
    // VM 凭据只带宿主在集合里的；密码本体永不进包
    #[test]
    fn export_includes_jump_closure_groups_and_vm_creds() {
        let st = fixture();
        let file = build_export(&st, &sel(&["m-cust"]));
        assert_eq!(
            file.machines.iter().map(|m| m.id.as_str()).collect::<Vec<_>>(),
            vec!["m-jump", "m-cust"],
            "jump host pulled in transitively"
        );
        let gnames: Vec<&str> = file.groups.iter().map(|g| g.name.as_str()).collect();
        assert!(gnames.contains(&"公司内网") && gnames.contains(&"客户A"));
        for m in &file.machines {
            assert_eq!(m.cluster_id, None, "cluster membership does not travel");
            let j = serde_json::to_string(m).unwrap();
            assert!(!j.contains("\"pw\""), "password value must not be in the export: {j}");
            assert!(
                !j.contains("S3cret!pass"),
                "stdin-secret param value must not be in the export: {j}"
            );
            assert!(
                j.contains("\"name\":\"vm-x\""),
                "plain params still travel: {j}"
            );
            assert!(!m.password_in_keychain, "keychain markers reset in export");
        }
        assert_eq!(file.vm_creds.len(), 1, "only creds of exported hosts travel");
        assert_eq!(file.vm_creds[0].vm_name, "vm-a");
        assert_eq!(file.format_version, FORMAT_VERSION);
    }

    // 勾未分组机器：不带任何分组、不带 VM 凭据（宿主没勾）
    #[test]
    fn export_ungrouped_machine_is_self_contained() {
        let st = fixture();
        let file = build_export(&st, &sel(&["m-cloud"]));
        assert_eq!(file.machines.len(), 1);
        assert!(file.groups.is_empty());
        assert_eq!(file.vm_creds.len(), 1, "vm-b's host is selected");
    }

    // 合并导入：新机器进清单、分组补齐；同 id / 同 IP 冲突跳过并说明原因
    #[test]
    fn import_merges_and_skips_conflicts() {
        let mut st = fixture();
        let file = build_export(&st, &sel(&["m-cust"]));
        // 当前清单清到只剩一台与包冲突的机器：同 id 的 m-cust
        st.machines.retain(|m| m.id == "m-cust");
        st.groups.clear();
        st.vm_created_creds.clear();
        let rep = apply_import(&mut st, &file);
        assert_eq!(rep.added_machines, vec!["跳板宿主".to_string()]);
        assert_eq!(rep.skipped_machines.len(), 1, "m-cust skipped (same id)");
        assert_eq!(rep.added_groups, vec!["公司内网".to_string(), "客户A".to_string()]);
        assert_eq!(rep.added_vm_creds, 1);
        // 合并结果：m-cust 保留本机的，跳板机从包里进来
        assert_eq!(st.machines.len(), 2);
        assert!(st.machine("m-jump").is_some());
    }

    // 同 IP 不同 id 的机器跳过（两台同 IP 会在连接池上打架）；悬空跳板引用置直连
    #[test]
    fn import_skips_same_ip_and_strips_dangling_jump() {
        // 场景一：本机已有一台不同 id 但同 IP 的机器 → 包里那台跳过、跳板机照常进来
        let file = build_export(&fixture(), &sel(&["m-cust"]));
        let mut cur = fixture();
        cur.machines = vec![machine("m-other", "别的机器", "192.168.50.10", None, None)];
        cur.groups.clear();
        cur.vm_created_creds.clear();
        let rep = apply_import(&mut cur, &file);
        assert!(rep.added_machines.contains(&"跳板宿主".to_string()));
        assert!(
            rep.skipped_machines.iter().any(|s| s.contains("客户前端机")),
            "same IP machine skipped: {:?}",
            rep.skipped_machines
        );
        assert_eq!(cur.machines.len(), 2, "m-other kept + m-jump added");

        // 场景二：手工裁剪的包丢掉跳板机 → 导入时悬空引用置直连并提示
        let mut file2 = build_export(&fixture(), &sel(&["m-cust"]));
        file2.machines.retain(|m| m.id == "m-cust");
        let mut empty = AppState::default();
        let rep2 = apply_import(&mut empty, &file2);
        let m = empty.machine("m-cust").expect("imported");
        assert_eq!(m.jump_via, None, "dangling jump stripped to direct");
        assert!(rep2.notes.iter().any(|n| n.contains("跳板机")), "note explains: {:?}", rep2.notes);
    }

    // serde 往返：文件 → 结构 → 合并，字段无损
    #[test]
    fn file_json_roundtrip() {
        let st = fixture();
        let file = build_export(&st, &sel(&["m-cust"]));
        let json = serde_json::to_string(&file).unwrap();
        let back: ConfigFile = serde_json::from_str(&json).unwrap();
        let mut st2 = AppState::default();
        let rep = apply_import(&mut st2, &back);
        assert_eq!(rep.added_machines.len(), 2);
        assert_eq!(st2.machines.len(), 2);
        assert_eq!(st2.vm_created_creds.len(), 1);
    }
}
