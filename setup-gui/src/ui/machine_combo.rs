//! 机器选择下拉的树形组件：层级来自 Machine.jump_via，与左侧机器栏一致。

use std::collections::{BTreeMap, HashSet};

use crate::model::Machine;

const SEP: &str = " / ";
const MAX_DEPTH: usize = 8;
const PLACEHOLDER: &str = "选择机器…";

fn machine_paths(machines: &[Machine]) -> BTreeMap<String, String> {
    let by_id: BTreeMap<&str, &Machine> =
        machines.iter().map(|m| (m.id.as_str(), m)).collect();
    let mut ordered: Vec<&Machine> = machines.iter().collect();
    ordered.sort_by(|a, b| a.name.to_ascii_lowercase().cmp(&b.name.to_ascii_lowercase()));

    let mut out = BTreeMap::new();
    for m in ordered {
        let mut chain: Vec<&Machine> = vec![m];
        let mut seen: HashSet<&str> = HashSet::new();
        seen.insert(m.id.as_str());
        while chain.len() < MAX_DEPTH {
            let Some(parent_id) = chain.last().and_then(|x| x.jump_via.as_deref()) else {
                break;
            };
            if !seen.insert(parent_id) {
                // 成环：把本机器当根，避免无限上溯
                chain.truncate(1);
                break;
            }
            match by_id.get(parent_id) {
                Some(parent) => chain.push(parent),
                None => {
                    seen.remove(parent_id);
                    break;
                }
            }
        }
        chain.reverse();
        out.insert(
            m.id.clone(),
            chain.iter().map(|x| x.name.as_str()).collect::<Vec<_>>().join(SEP),
        );
    }
    out
}

fn machine_label(machines: &[Machine], sel: &str) -> String {
    if sel.is_empty() {
        return PLACEHOLDER.into();
    }
    machine_paths(machines)
        .get(sel)
        .cloned()
        .unwrap_or_else(|| PLACEHOLDER.into())
}

#[cfg(test)]
mod tests {
    use crate::model::Machine;

    use super::{machine_label, machine_paths};

    #[test]
    fn paths_nest_vm_under_host() {
        let h = Machine::new("H", "10.0.0.1");
        let mut vm = Machine::new("vm1", "10.0.0.2");
        vm.jump_via = Some(h.id.clone());
        let p = machine_paths(&[h.clone(), vm.clone()]);
        assert_eq!(p[&h.id], "H");
        assert_eq!(p[&vm.id], "H / vm1");
    }

    #[test]
    fn same_name_under_two_hosts_is_distinguished() {
        let h1 = Machine::new("H1", "10.0.0.1");
        let h2 = Machine::new("H2", "10.0.0.2");
        let (mut v1, mut v2) =
            (Machine::new("vm1", "10.0.1.1"), Machine::new("vm1", "10.0.2.1"));
        v1.jump_via = Some(h1.id.clone());
        v2.jump_via = Some(h2.id.clone());
        let p = machine_paths(&[h1, h2, v1.clone(), v2.clone()]);
        assert_eq!(p[&v1.id], "H1 / vm1");
        assert_eq!(p[&v2.id], "H2 / vm1");
    }

    #[test]
    fn orphan_parent_not_in_list_stays_top_level() {
        let mut vm = Machine::new("vm1", "10.0.0.2");
        vm.jump_via = Some("deleted-host".into());
        assert_eq!(machine_paths(&[vm.clone()])[&vm.id], "vm1");
    }

    #[test]
    fn chain_uses_full_path() {
        let h = Machine::new("H", "10.0.0.1");
        let mut mid = Machine::new("vm2", "10.0.0.2");
        mid.jump_via = Some(h.id.clone());
        let mut leaf = Machine::new("x1", "10.0.0.3");
        leaf.jump_via = Some(mid.id.clone());
        assert_eq!(machine_paths(&[h, mid, leaf.clone()])[&leaf.id], "H / vm2 / x1");
    }

    #[test]
    fn cycle_members_become_roots() {
        let (mut a, mut b) = (Machine::new("A", "1"), Machine::new("B", "2"));
        a.jump_via = Some(b.id.clone());
        b.jump_via = Some(a.id.clone());
        let p = machine_paths(&[a.clone(), b.clone()]);
        assert_eq!(p[&a.id], "A");
        assert_eq!(p[&b.id], "B");
    }

    #[test]
    fn deep_chain_capped_at_eight_segments() {
        let ms: Vec<Machine> = (0..10).map(|i| Machine::new(&format!("m{i}"), "1")).collect();
        let mut ms = ms;
        for i in 1..10 {
            ms[i].jump_via = Some(ms[i - 1].id.clone());
        }
        let p = machine_paths(&ms);
        let last = &p[&ms[9].id];
        assert_eq!(last.split(" / ").count(), 8);
        assert!(last.starts_with("m2 / "));
    }

    #[test]
    fn label_falls_back_for_unknown_id() {
        assert_eq!(machine_label(&[], ""), "选择机器…");
        assert_eq!(machine_label(&[], "missing"), "选择机器…");
    }
}
