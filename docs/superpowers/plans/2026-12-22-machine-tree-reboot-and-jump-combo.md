# 机器树重启按钮 + 跳板机树形下拉 Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** 机器树每行加「重启」整机按钮（后台延迟 reboot、不弹假失败）；编辑框「跳板机」由平铺下拉换成按 jump_via 分层的树形下拉。

**Architecture:** 两处都是 GUI 展示层改动，不动 SSH/脚本/state.json。重启复用现有 `ConfirmAction::RunRawCmd` + `run_ops_cmd` 命令通道，命令用 `nohup sh -c 'sleep 2; reboot'` 后台化使 SSH 秒回。跳板机复用现有 `ui::machine_combo::machine_combo` 组件，传入排除自身后的 machines 切片。

**Tech Stack:** Rust / egui 0.38

**Spec:** `docs/superpowers/specs/2026-12-22-machine-tree-reboot-and-jump-combo-design.md`

## Global Constraints
- 运行时输出英文、代码注释中文。
- 重启命令必须后台化 + 秒回 + 有 echo 输出（避免 180s 看门狗、避免 SSH 断连被判失败）。
- 不新增数据字段、不改 state.json、不改 SSH 跳板链行为、不做自动重连探测。
- Windows 构建需 `RC_PATH` 指向 Windows Kits 的 `rc.exe`；脚本生成物由 build.rs 自动处理，可设 `SKIP_GEN_SETUP=1` 跳过。

## Review Focus
- 非 root 登录 + 空密码机器点重启：`run_ops_cmd` 已有守卫，不应发起必然失败的命令 —— 由 task 1 复用通道保证，不单独测试。
- 有在途作业的机器点重启：必须拒绝，不能打断作业 —— task 1 加 running 守卫（UI 逻辑，靠 review 确认）。
- 编辑机器时跳板机列表含自身：必须排除，否则可选自己成环 —— task 2 的过滤 + 复用组件已有的成环提根测试。
- 重启命令的 `;` 被 `wrap_final` 拆成两半：必须走 `run_ops_cmd` 的 `bash -c` 整体提权 —— task 1 用 RunRawCmd 通道保证。

---

### Task 1: 重启命令辅助函数与测试

**Files:**
- Modify: `setup-gui/src/ui/machines.rs`（新增 `reboot_command()` 或其所在模块，+ `#[cfg(test)]` 测试）

**Interfaces:**
- Produces: `pub(crate) fn reboot_command() -> String`，返回后台延迟重启的 shell 命令字符串；task 2 的确认框用它填 `command`。

- [ ] **Step 1: 写失败测试**

在 `setup-gui/src/ui/machines.rs` 的 `mod tests` 加：

```rust
#[test]
fn reboot_command_is_backgrounded_and_delayed() {
    let c = reboot_command();
    assert!(c.contains("nohup"), "必须 nohup 脱离 SSH 会话: {c}");
    assert!(c.contains("sleep 2"), "必须延迟让命令先回显: {c}");
    assert!(c.contains("reboot"), "必须真的重启: {c}");
    assert!(c.contains(">/dev/null 2>&1 &"), "必须后台化且不吞掉回显: {c}");
    assert!(c.contains("echo"), "必须有回显供日志/看门狗: {c}");
}
```

- [ ] **Step 2: 跑测试确认失败**

Run: `cd setup-gui && RC_PATH="/c/Program Files (x86)/Windows Kits/10/bin/10.0.26100.0/x64/rc.exe" SKIP_GEN_SETUP=1 cargo test reboot_command_is_backgrounded_and_delayed`
Expected: 编译失败，`reboot_command` 未定义。

- [ ] **Step 3: 实现 `reboot_command()`**

在 `setup-gui/src/ui/machines.rs`（`mod tests` 之前）加：

```rust
/// 整机重启命令：后台延迟 2 秒执行 reboot，命令本身秒回、SSH 正常结束。
/// 经 run_ops_cmd 的 `bash -c` 整体提权（reboot 需要 root），stdout 只留回显。
pub(crate) fn reboot_command() -> String {
    "nohup sh -c 'sleep 2; reboot' >/dev/null 2>&1 & echo \"[ok] reboot scheduled\"".into()
}
```

- [ ] **Step 4: 跑测试确认通过**

Run: 同 Step 2。
Expected: PASS。

- [ ] **Step 5: Commit**

```bash
git add setup-gui/src/ui/machines.rs
git commit -m "feat(gui): add backgrounded reboot command helper"
```

### Task 2: 机器树每行「重启」按钮

**Files:**
- Modify: `setup-gui/src/ui/machines.rs:308-322`（`machine_row` 的按钮区）

**Interfaces:**
- Consumes: `reboot_command()`（task 1）、`ConfirmAction::RunRawCmd { machine_id, title, command, tag }`（`app.rs:274`）、`app.running: BTreeMap<String, usize>`（`app.rs:355`）。

- [ ] **Step 1: 加按钮与确认框**

在 `machine_row` 的「编辑」按钮之前插入：

```rust
let running = *app.running.get(&m.id).unwrap_or(&0); // 复用函数顶部已有的 running 变量，若已存在则直接用
if ui.small_button("重启").on_hover_text("远程重启整机（后台延迟执行，机器会短暂离线）").clicked() {
    if running > 0 {
        app.toast("该机器有作业在跑，等结束再重启");
    } else {
        app.confirm = Some(crate::app::ConfirmDialog {
            title: format!("重启机器 {}", m.name),
            body: format!(
                "将下发 reboot 重启「{}」，机器会短暂离线、所有 SSH 连接中断。\n\
                 重启后需重测恢复连通。确认继续？",
                m.name
            ),
            yes_label: "重启".into(),
            action: crate::app::ConfirmAction::RunRawCmd {
                machine_id: m.id.clone(),
                title: format!("重启 {}", m.name),
                command: reboot_command(),
                tag: "ops-reboot".into(),
            },
        });
    }
}
```

注意：`machine_row` 顶部已有 `let running = app.running.get(&m.id).copied().unwrap_or(0);`（约 228 行），直接复用，不要重复声明。

- [ ] **Step 2: 编译检查**

Run: `cd setup-gui && RC_PATH="..." SKIP_GEN_SETUP=1 cargo check`
Expected: 编译通过，无借用冲突错误。

- [ ] **Step 3: 全量测试**

Run: `cd setup-gui && RC_PATH="..." SKIP_GEN_SETUP=1 cargo test`
Expected: 全部通过。

- [ ] **Step 4: Commit**

```bash
git add setup-gui/src/ui/machines.rs
git commit -m "feat(gui): add reboot button to machine tree rows"
```

### Task 3: 编辑框「跳板机」换成树形下拉

**Files:**
- Modify: `setup-gui/src/ui/mod.rs:889-926`（编辑对话框「跳板机」行）

**Interfaces:**
- Consumes: `crate::ui::machine_combo::machine_combo(ui, id_salt, machines: &[Machine], sel: &mut String)`（`ui/machine_combo.rs:165`，已在 `ui/mod.rs:12` 注册为 `pub(crate) mod`）。

- [ ] **Step 1: 替换平铺 ComboBox 为树形组件**

把 `setup-gui/src/ui/mod.rs` 编辑对话框「跳板机」行里 893-914 行的平铺 ComboBox（`others` 的构造 + `egui::ComboBox::from_id_salt("jump_via_combo")` + 遍历 `selectable_value`）替换为：

```rust
ui.radio_value(&mut e.jump_via, String::new(), "直连");
let machines = app.state.machines.clone();
let others: Vec<_> = machines
    .iter()
    .filter(|m| Some(&m.id) != e.id.as_ref())
    .cloned()
    .collect();
crate::ui::machine_combo::machine_combo(ui, "jump_via_combo", &others, &mut e.jump_via);
```

保留「直连」radio 与下方的说明 `ui.label`（把说明文字补一句「按层级缩进显示，选上级机器作跳板」）。

- [ ] **Step 2: 编译检查**

Run: `cd setup-gui && RC_PATH="..." SKIP_GEN_SETUP=1 cargo check`
Expected: 编译通过。

- [ ] **Step 3: 全量测试（含 machine_combo 已有树形单测）**

Run: `cd setup-gui && RC_PATH="..." SKIP_GEN_SETUP=1 cargo test`
Expected: 全部通过，含 `ui::machine_combo::tests::*`。

- [ ] **Step 4: 重建 release exe**

Run: `cd setup-gui && RC_PATH="..." cargo build --release`
Expected: `target/release/linux-setup-gui.exe` 生成（改动内嵌脚本无关，但 GUI 代码变了需重建）。

- [ ] **Step 5: Commit**

```bash
git add setup-gui/src/ui/mod.rs
git commit -m "feat(gui): use tree combo for jump host in machine edit"
```
