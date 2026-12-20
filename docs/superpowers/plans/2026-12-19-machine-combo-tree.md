# Machine Combo Tree Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** 把运维台的机器选择下拉改成可复用组件，按宿主机 → 虚拟机层级展示，选中后显示完整路径。

**Architecture:** 新增 `ui/machine_combo.rs`：纯函数先算每台机器到根的路径（复用 `jump_via`，与侧栏同规则），UI 函数用 `egui::ComboBox` + `CollapsingHeader` 渲染树；运维台 7 处调用改为传 `&app.state.machines`。

**Tech Stack:** Rust / egui 0.38；测试为模块内 `#[cfg(test)]`（项目现有约定）。

**Spec:** `docs/superpowers/specs/2026-12-19-control-plane-tree-combo-design.md`

## Global Constraints
- egui = "0.38"，不升级依赖。
- 路径分隔符固定为 `" / "`，选中框占位文案固定为 `"选择机器…"`。
- 跳板链递归上限 8；只有父机也在传入列表里才算子机。
- 不修改 `state.json` 结构，不新增 `Machine` 字段，不改 SSH/侧栏行为。
- 组件接口固定为 `machine_combo(ui: &mut egui::Ui, id_salt: &str, machines: &[Machine], sel: &mut String)`。

## Review Focus
- 同名 `vm1` 挂在不同宿主机：路径必须能区分（Task 1 测 `paths_nest_vm_under_host` + 两宿主机同名用例）。
- 父机不在列表（过滤/删除）：子机退化为顶层且仍可见（Task 1 测 `orphan_parent_not_in_list_stays_top_level`）。
- 跳板链成环：不死循环，环上机器作为顶层可见（Task 1 测 `cycle_members_become_roots`）。
- 链深超过 8：截断且路径不超过 8 段（Task 1 测 `deep_chain_capped_at_eight_segments`）。
- `sel` 为空或指向已删机器：选中框显示占位文案而不是 panic（Task 1 测 `label_falls_back_for_unknown_id`）。

---

### Task 1: 路径纯函数与单测

**Files:**
- Create: `setup-gui/src/ui/machine_combo.rs`
- Modify: `setup-gui/src/ui/mod.rs`（注册 `pub(crate) mod machine_combo;`）

**Interfaces:**
- Consumes: `crate::model::Machine`（`id: String`、`name: String`、`jump_via: Option<String>`），`Machine::new(&str, &str)`。
- Produces: `fn machine_paths(machines: &[Machine]) -> BTreeMap<String, String>`（machine id → `根 / … / 名`）；`fn machine_label(machines: &[Machine], sel: &str) -> String`（找不到 id 返回 `"选择机器…"`）。两者供 Task 2 使用。

- [ ] **Step 1: 写失败的单测**

在 `machine_combo.rs` 内写 `#[cfg(test)] mod tests`，覆盖 Review Focus 六条：

```rust
use crate::model::Machine;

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
    let (mut v1, mut v2) = (Machine::new("vm1", "10.0.1.1"), Machine::new("vm1", "10.0.2.1"));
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
    for i in 1..10 { ms[i].jump_via = Some(ms[i - 1].id.clone()); }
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
```

- [ ] **Step 2: 运行测试，确认因函数未定义而失败**

Run: `cargo test --manifest-path setup-gui/Cargo.toml machine_combo -- --nocapture`
Expected: 编译失败，`cannot find function machine_paths in this scope`。

- [ ] **Step 3: 实现两个纯函数**

在 `machine_combo.rs` 实现签名；`machine_paths` 的规则：名字升序处理；沿 `jump_via` 上溯，父机不存在则停；遇到链中已出现的 id（成环）则本机器直接以自身名字为根路径；链长（含自身）到 8 停止；路径用 `" / "` 连接。`machine_label` 查不到 id 或 `sel` 为空返回 `"选择机器…"`，否则返回 `machine_paths` 中该 id 的值。

在 `setup-gui/src/ui/mod.rs:3-13` 的模块列表加入 `pub(crate) mod machine_combo;`（用 `pub(crate)` 便于后续其他页复用）。

- [ ] **Step 4: 运行测试，确认全绿**

Run: `cargo test --manifest-path setup-gui/Cargo.toml machine_combo -- --nocapture`
Expected: 7 个用例全部 PASS。

- [ ] **Step 5: Commit**

```bash
git add setup-gui/src/ui/machine_combo.rs setup-gui/src/ui/mod.rs
git commit -m "feat: add machine path helpers for tree combo"
```

### Task 2: ComboBox 树形渲染组件

**Files:**
- Modify: `setup-gui/src/ui/machine_combo.rs`

**Interfaces:**
- Consumes: Task 1 的 `machine_paths`、`machine_label`；`crate::model::Machine`。
- Produces: `pub(crate) fn machine_combo(ui: &mut egui::Ui, id_salt: &str, machines: &[Machine], sel: &mut String)`。

- [ ] **Step 1: 实现组件函数**

在 `machine_combo.rs` 写入固定签名 `pub(crate) fn machine_combo(ui: &mut egui::Ui, id_salt: &str, machines: &[Machine], sel: &mut String)`。用 `egui::ComboBox::from_id_salt(id_salt)` + `.selected_text(machine_label(machines, sel))`；`show_ui` 内按 `machine_paths` 得到的路径分组：路径无 `" / "` 的是顶层，按路径前缀递归嵌套，用 `egui::CollapsingHeader::new(...).default_open(true)` 作分组头，标题取父路径最后一段；叶子项显示自身名字（路径最后一段）并调用 `ui.selectable_value(sel, id.clone(), name)`，分组头本身不可选中。嵌套深度上限 8，同侧栏写法（`setup-gui/src/ui/machines.rs:132`）。

- [ ] **Step 2: 编译与测试**

Run: `cargo check --manifest-path setup-gui/Cargo.toml && cargo test --manifest-path setup-gui/Cargo.toml`
Expected: 无编译错误，全部测试通过。

- [ ] **Step 3: Commit**

```bash
git add setup-gui/src/ui/machine_combo.rs
git commit -m "feat: render machine selection combo as tree"
```

### Task 3: 运维台 7 处调用切换

**Files:**
- Modify: `setup-gui/src/ui/ops.rs`（删除私有 `machine_combo`，见当前 `ops.rs:825`；替换 7 处调用）

**Interfaces:**
- Consumes: `crate::ui::machine_combo::machine_combo`（Task 2）。
- Produces: 运维台所有机器下拉统一显示树形路径；无对外新接口。

- [ ] **Step 1: 切到公共组件**

删掉 `ops.rs` 中私有的 `machine_combo`（当前 `ops.rs:825-839`），在文件头部 import 公共组件；把以下 7 个函数里的 `machine_combo(ui, "<salt>", &machine_names, …)` 改为传 `&app.state.machines`，并删掉各函数里随之无用的 `machine_names` 局部变量：`render_adhoc`、`render_k8s`、`render_docker`、`render_maint`、`render_syspeek`、`render_charts`、`render_files`。各处的 `id_salt` 和 `sel` 参数保持不变。

- [ ] **Step 2: 确认没有遗留旧调用**

Run: `git grep -n "machine_names\|fn machine_combo" -- setup-gui/src/ui/ops.rs`
Expected: 无输出（或只剩与本组件无关的 `machine_names` 用法；若有则逐条确认不是本组件遗留）。

- [ ] **Step 3: 编译、测试**

Run: `cargo check --manifest-path setup-gui/Cargo.toml && cargo test --manifest-path setup-gui/Cargo.toml`
Expected: 无编译错误（尤其不能有 `unused variable: machine_names` 警告），全部测试通过。

- [ ] **Step 4: Commit**

```bash
git add setup-gui/src/ui/ops.rs
git commit -m "feat: use tree machine combo across ops panels"
```
