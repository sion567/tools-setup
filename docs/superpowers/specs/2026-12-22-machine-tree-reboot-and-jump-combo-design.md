# 机器树重启按钮 + 编辑框跳板机树形下拉 — 短设计

日期：2026-12-22

## 意图 / why
两处 GUI 易用性改动：
1. 机器树每行只能「编辑/删除」，重启整机要绕到运维台手敲命令。直接在机器行加「重启」。
2. 编辑机器的「跳板机」字段现在是平铺下拉（名字 + IP），机器多了分不清谁挂谁；其他所有选机器的下拉都已换成树形组件，这里应保持一致。

## 目标
- 机器树每行（顶层机器行）加「重启」按钮：弹确认框 → 后台延迟 reboot 整机，作业显示成功、不弹假失败。
- 编辑框「跳板机」由平铺 ComboBox 换成 `machine_combo` 树形下拉，保留「直连」单选，按 jump_via 层级缩进。
- 两者都不新增数据字段、不改 state.json、不改 SSH 跳板链行为。

## 非目标
- 不做重启后自动重连探测 / 状态灯自动更新（用户明确选 A，C 列为不做）。
- 不改运维台现有的 K8s/Docker/registry 重启按钮。
- 不自动补/修 `jump_via`；跳板链成环仍由 SSH 连接层检测报错。

## 约束
- 运行时输出英文、代码注释中文（项目约定）。
- `wrap_final` 是 `sudo {inner}` 直跑单命令，inner 里带 `;` 会被拆成两截 —— 用 `run_ops_cmd`（它内部 `bash -c` + `shell_quote` 整体提权），不手拼多段命令。
- `run_ops_cmd` 已内置：非 root 登录走 `sudo -S`、空密码守卫、OPS_NO_PROXY 豁免。
- 整机 reboot 会掐断 SSH；因此走「后台延迟」下发，命令秒回、SSH 正常结束。
- `machine_combo` 是 `pub(crate)`，签名 `machine_combo(ui, id_salt, machines: &[Machine], sel: &mut String)`，内部按 jump_via 建森林（成环/深链提根，上限 8），已在 `ui/mod.rs` 注册。

## 方案（已选）

### 改动 1：机器树重启按钮
- 位置：`setup-gui/src/ui/machines.rs` 的 `machine_row`，在「编辑」按钮前/后加 `ui.small_button("重启")`。
- 点击：弹 `ConfirmDialog`，title「重启机器 X」，body 说明「将下发 reboot，机器会短暂离线、所有 SSH 连接中断，稍后需重测恢复」，yes_label「重启」，action 用现有 `ConfirmAction::RunRawCmd { machine_id, title, command, tag }`（无需新增枚举变体）。
- command：`nohup sh -c 'sleep 2; reboot' >/dev/null 2>&1 & echo "[ok] reboot scheduled"`。经 `run_ops_cmd` 的 `bash -c` 整体提权（reboot 需要 root），后台 2 秒后执行，命令立即回显成功；stdout 被 `>/dev/null` 吞掉，只留一行 echo 供日志。
  - 注意：此处 `>/dev/null 2>&1` 是给后台 reboot 子进程用的，不是长耗时命令；回显的 echo 让 GUI 有输出、不会触发 180s 看门狗。
- tag：`ops-reboot`；`handle_ops_finished` 无需特判（走 `_ => {}`，成功由通用作业收尾提示），不弹假失败。
- 保护：若该机器有在运行作业（`app.running[mid] > 0`），按钮点击时 toast「该机器有作业在跑，等结束再重启」并 return，避免重启打断在途作业。

### 改动 2：编辑框跳板机树形下拉
- 位置：`setup-gui/src/ui/mod.rs` 编辑对话框「跳板机」行（约 889-926）。
- 保留 `ui.radio_value(&mut e.jump_via, String::new(), "直连")`。
- 把平铺 ComboBox 换成 `crate::ui::machine_combo::machine_combo(ui, "jump_via_combo", &others, &mut e.jump_via)`，其中 `others` = `app.state.machines` 过滤掉 `Some(&m.id) != e.id.as_ref()`（排除自身，避免选自己成环）。
- 保留下方说明文字，补一句「按层级缩进显示，选上级机器作跳板」。
- 选中后 `selected_text` 自动显示完整路径（复用组件的 `machine_label`）。

## 取舍
- 重启下发方式：A 后台延迟（已选）—— 命令秒回、日志成功、改动小；代价是无法从命令确认机器真重启，靠提示 + 用户后续重测。
- B 前台 reboot + 特殊收尾：断连形态多（reset/timeout/255）、180s 看门狗误报、改动大 —— 放弃。
- C A + 自动重连探测：额外功能，用户未要求 —— 放弃。
- 跳板机：树形（已选）—— 与其他下拉一致、能看清层级；平铺仅显示路径文字不是真树、放弃。

## 验证
- `cargo check` + `cargo test`（setup-gui）。
- 手工路径：机器树某行点「重启」→ 确认框 → 日志出现 `[ok] reboot scheduled` 且作业成功、无失败 toast；编辑某机器 → 跳板机下拉按层级缩进、显示完整路径、无自身可选。
- 由于本机 Windows 构建图标需 rc.exe，测试/构建时设 `RC_PATH` 指向 Windows Kits 的 `rc.exe`。
