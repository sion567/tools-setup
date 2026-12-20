# 机器选择树形下拉组件 — 短设计

日期：2026-12-19

## 意图 / why
KVM 宿主机上克隆出的虚拟机常叫同一个名字（`vm1`）。运维台的控制面机器下拉只显示机器名，多个 `vm1` 分不清属于哪台宿主机。左侧机器栏已经能显示「宿主机 ▸ vm1 / vm2」，把同一层级做成可复用组件，凡是选机器的下拉都能用。

## 目标
- 抽一个公共的树形机器选择下拉组件；选中后显示完整路径，如 `宿主机 / vm1`。
- 运维台现有的 7 个机器下拉（命令台、K8s 运维、Docker、集群维护、系统速查、图表、文件拉取）全部换成该组件。
- 层级直接复用现有 `jump_via`（与侧栏一致），不新增数据字段、不改 state.json。

## 非目标
- 不改机器编辑页、SSH 跳板链行为，不自动补/修 `jump_via`。
- 不改装机向导、批量页等本身就按「组」组织的机器选择逻辑。

## 约束
- egui 0.38；`ComboBox::show_ui` 的 popup 是普通 `Ui`，可放 `CollapsingHeader` + `selectable_value`（侧栏 `setup-gui/src/ui/machines.rs:132` 已有同款写法）。
- 只有跳板机也在当前机器列表里才算子机，避免过滤时子机变孤儿（侧栏 `nested_child_ids` 的规则）。
- 跳板链递归深度上限 8，防止配置成环时死循环。
- 现有 7 处调用都传全量 `app.state.machines`，没有过滤后的子集，替换时无需处理特殊列表。

## 方案（已选 A：公共组件）
新增 `setup-gui/src/ui/machine_combo.rs`，导出 `pub(crate) fn machine_combo(ui, id_salt, machines: &[Machine], sel: &mut String)`；删掉 `setup-gui/src/ui/ops.rs:825` 的私有扁平版本，7 处调用改为传 `&app.state.machines`，不再各自拼 `machine_names`。在 `ui/mod.rs` 注册 `mod machine_combo`。

组件内部：
- 纯函数 `machine_paths(machines) -> BTreeMap<String, String>` 先算每台机器到根的路径（按名字排序、父机不在列表则视为顶层、深度上限 8、防环）；供 `selected_text` 和 UI 渲染共用，也便于单测。
- 顶层：无有效父机的机器；`jump_via` 指向列表内机器的作为子机，不顶层平铺。
- 有子机的顶层机器画 `CollapsingHeader`（`default_open(true)`，展开状态由 egui 自己记），组内递归渲染子机；叶子用 `selectable_value(sel, id, name)` 选中。
- 没有子机的顶层机器直接作为可选行，不套折叠头——避免出现只能展开却不能选中的标题。
- `selected_text`：从 `machine_paths` 取选中机器路径，显示 `宿主机 / … / vm1`；找不到 id 时显示「选择机器…」。
- 不直接复用侧栏渲染函数：那些函数带状态徽标、操作按钮和全局选中态，与下拉选项语义不同；只复用建树规则与视觉写法。

## 取舍
- 只替换两处控制面下拉：改动小但以后每个新下拉都要再改一遍；用户要求做成组件，放弃。
- B 扁平缩进下拉：少一次点击，但不折叠；用户已选 A。
- C 只改显示名：不是树，还会污染机器编辑页的名字；放弃。

## 验证
- 给 `machine_paths` 写单测：父子关系、父机不在列表的孤儿、跳板链、成环的深度上限。
- `cargo check --manifest-path setup-gui/Cargo.toml`，`cargo test --manifest-path setup-gui/Cargo.toml`。
