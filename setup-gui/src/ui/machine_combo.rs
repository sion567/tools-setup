//! 机器选择下拉的树形组件：层级来自 Machine.jump_via，与左侧机器栏一致。

use std::collections::{BTreeMap, BTreeSet, HashSet};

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

pub(crate) fn machine_label(machines: &[Machine], sel: &str) -> String {
    if sel.is_empty() {
        return PLACEHOLDER.into();
    }
    machine_paths(machines)
        .get(sel)
        .cloned()
        .unwrap_or_else(|| PLACEHOLDER.into())
}

/// 按 id 建森林：父机不在列表、成环、链触顶的机器都作为根，保证每台机器都可见可选。
pub(crate) fn machine_parents(machines: &[Machine]) -> BTreeMap<String, Option<String>> {
    let ids: HashSet<&str> = machines.iter().map(|m| m.id.as_str()).collect();
    let by_id: BTreeMap<&str, &Machine> =
        machines.iter().map(|m| (m.id.as_str(), m)).collect();
    let mut out = BTreeMap::new();
    for m in machines {
        let mut cur = m;
        let mut seen: HashSet<&str> = HashSet::new();
        seen.insert(m.id.as_str());
        let mut depth = 1;
        let mut cycle = false;
        let mut exceeded = false;
        loop {
            let Some(pid) = cur.jump_via.as_deref() else { break };
            if !seen.insert(pid) {
                cycle = true;
                break;
            }
            let Some(parent) = by_id.get(pid) else { break };
            if depth >= MAX_DEPTH {
                exceeded = true;
                break;
            }
            cur = parent;
            depth += 1;
        }
        let parent = if cycle || exceeded || cur.id == m.id {
            None
        } else {
            m.jump_via.clone().filter(|id| ids.contains(id.as_str()))
        };
        out.insert(m.id.clone(), parent);
    }
    out
}

fn render_children(
    ui: &mut egui::Ui,
    parent_id: Option<&str>,
    depth: usize,
    machines: &[Machine],
    parents: &BTreeMap<String, Option<String>>,
    sel: &mut String,
) {
    if depth > MAX_DEPTH {
        return;
    }
    let mut children: Vec<&Machine> = machines
        .iter()
        .filter(|m| parents.get(m.id.as_str()).and_then(|p| p.as_deref()) == parent_id)
        .collect();
    children.sort_by(|a, b| a.name.to_ascii_lowercase().cmp(&b.name.to_ascii_lowercase()));
    for m in children {
        let has_children = machines
            .iter()
            .any(|x| parents.get(x.id.as_str()).and_then(|p| p.as_deref()) == Some(m.id.as_str()));
        if has_children {
            egui::CollapsingHeader::new(m.name.as_str()).default_open(true).show(ui, |ui| {
                // 宿主机本身也要能选：折叠头只管展开，真正的选择放在组内第一行
                ui.selectable_value(sel, m.id.clone(), format!("{}（本机）", m.name));
                render_children(ui, Some(&m.id), depth + 1, machines, parents, sel);
            });
        } else {
            ui.selectable_value(sel, m.id.clone(), m.name.as_str());
        }
    }
}

/// 机器勾选树（多选弹窗共用）：层级 = jump_via（深链/成环机器自动提根），
/// 行 = 复选框 + 机器名，`suffix` 由调用方定制行尾说明（如 IP·角色、已属集群）。
pub(crate) fn pick_tree(
    ui: &mut egui::Ui,
    parent: Option<&str>,
    depth: usize,
    machines: &[Machine],
    parents: &BTreeMap<String, Option<String>>,
    sel: &mut BTreeSet<String>,
    suffix: &dyn Fn(&Machine) -> String,
) {
    if depth > 8 {
        return;
    }
    let mut children: Vec<&Machine> = machines
        .iter()
        .filter(|m| parents.get(&m.id).and_then(|p| p.as_deref()) == parent)
        .collect();
    children.sort_by(|a, b| a.name.to_lowercase().cmp(&b.name.to_lowercase()));
    for m in children {
        let mut on = sel.contains(&m.id);
        ui.horizontal(|ui| {
            ui.add_space(14.0 * (depth - 1) as f32);
            if ui
                .checkbox(&mut on, format!("{} {}", m.name, suffix(m)))
                .changed()
            {
                if on {
                    sel.insert(m.id.clone());
                } else {
                    sel.remove(&m.id);
                }
            }
        });
        pick_tree(ui, Some(&m.id), depth + 1, machines, parents, sel, suffix);
    }
}

pub(crate) fn machine_combo(
    ui: &mut egui::Ui,
    id_salt: &str,
    machines: &[Machine],
    sel: &mut String,
) {
    let parents = machine_parents(machines);
    egui::ComboBox::from_id_salt(id_salt)
        .selected_text(machine_label(machines, sel))
        .show_ui(ui, |ui| {
            egui::ScrollArea::vertical().max_height(320.0).show(ui, |ui| {
                render_children(ui, None, 1, machines, &parents, sel);
            });
        });
}

#[cfg(test)]
mod tests {
    use crate::model::Machine;

    use super::{machine_label, machine_parents, machine_paths};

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
    fn deep_chain_nodes_stay_selectable() {
        let ms: Vec<Machine> = (0..10).map(|i| Machine::new(&format!("m{i}"), "1")).collect();
        let mut ms = ms;
        for i in 1..10 {
            ms[i].jump_via = Some(ms[i - 1].id.clone());
        }
        let parents = machine_parents(&ms);
        assert_eq!(parents.len(), ms.len());
        assert_eq!(parents[&ms[9].id], None);
        assert_eq!(parents[&ms[7].id], Some(ms[6].id.clone()));
    }

    #[test]
    fn label_falls_back_for_unknown_id() {
        assert_eq!(machine_label(&[], ""), "选择机器…");
        assert_eq!(machine_label(&[], "missing"), "选择机器…");
    }
}
