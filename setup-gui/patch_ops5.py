# 补丁五：app.rs 丢失的运维台集成 + FilePulled arm
import io

def patch(path, pairs):
    s = io.open(path, encoding='utf-8').read()
    for a, b in pairs:
        n = s.count(a)
        print(f"{path} | {a.strip().splitlines()[0][:48]!r} -> {n}")
        if n == 0:
            raise SystemExit(f"MISS in {path}: {a[:80]!r}")
        s = s.replace(a, b)
    io.open(path, 'w', encoding='utf-8', newline='').write(s)

patch('app.rs', [
    # 1. ops- 前缀统一入口
    ('''        let Some((mid, step_tag)) = step_ctx else { return };

        // ---- 特殊 tag：netplan 预检链 ----''',
     '''        let Some((mid, step_tag)) = step_ctx else { return };

        // ---- 特殊 tag：运维台作业 ----
        if step_tag.starts_with("ops-") {
            crate::ui::ops::handle_ops_finished(self, &step_tag, &mid, &out_text, exit_ok);
            return;
        }

        // ---- 特殊 tag：netplan 预检链 ----'''),
    # 2. detect 成功路径的巡检静音
    ('''        if success {
            match step_tag.as_str() {
                builtin::NATIVE_DETECT => self.apply_detect_result(&mid, &out_text),''',
     '''        if success {
            match step_tag.as_str() {
                builtin::NATIVE_DETECT => {
                    let quiet = self.patrol_pending > 0;
                    if quiet {
                        self.patrol_pending -= 1;
                    }
                    self.apply_detect_result_quiet(&mid, &out_text, quiet);
                }'''),
    # 3. FilePulled arm
    ('''                JobEvent::ImagesTxt { machine_id, content } => {
                    self.backup.editor_text = content;
                    self.backup.editor_fetching = false;''',
     '''                JobEvent::ImagesTxt { machine_id, content } => {
                    self.backup.editor_text = content;
                    self.backup.editor_fetching = false;
                }
                JobEvent::FilePulled { machine_id: _, hint, data } => {
                    self.ops.files_pulled = Some((hint, data));
                    self.toast("文件已拉取，选择保存位置…");
                }'''),
    # 4. 巡检计时
    ('''        let active = self.running.values().sum::<usize>() > 0;
        ctx.request_repaint_after(if active {''',
     '''        // 定时巡检
        if self.state.patrol.enabled {
            let interval =
                Duration::from_secs(self.state.patrol.interval_min.max(1) as u64 * 60);
            if self.patrol_last_run.elapsed() >= interval {
                self.run_patrol_once();
            }
        }

        let active = self.running.values().sum::<usize>() > 0
            || self.state.patrol.enabled;
        ctx.request_repaint_after(if active {'''),
    # 5. run_patrol_once + 静音版探测
    ('''    pub(crate) fn toast(&mut self, msg: impl Into<String>) {''',
     '''    /// 立即对所有机器跑一轮探测/体检
    pub(crate) fn run_patrol_once(&mut self) {
        self.patrol_last_run = Instant::now();
        let ids: Vec<String> = self.state.machines.iter().map(|m| m.id.clone()).collect();
        if ids.is_empty() {
            return;
        }
        self.patrol_pending += ids.len();
        for id in ids {
            self.launch_step(&id, builtin::NATIVE_DETECT);
        }
        self.toast(format!("定时巡检开始（{} 台）", ids.len()));
    }

    pub(crate) fn toast(&mut self, msg: impl Into<String>) {'''),
    # 6. apply_detect_result 静音包装
    ('''    fn apply_detect_result(&mut self, machine_id: &str, out: &str) {''',
     '''    fn apply_detect_result_quiet(
        &mut self,
        machine_id: &str,
        out: &str,
        quiet: bool,
    ) {
        if !quiet {
            return self.apply_detect_result(machine_id, out);
        }
        let arch = out
            .split("---ARCH---")
            .nth(1)
            .and_then(|s| s.split("---ROUTE---").next())
            .map(str::trim)
            .unwrap_or("")
            .to_string();
        let os_part = out.split("---ARCH---").next().unwrap_or("");
        let mut info = crate::scripts::parse_os_release(os_part);
        info.arch = arch;
        if info.pretty.is_empty() {
            info.pretty = format!("{} {}", info.id, info.version);
        }
        let health = out
            .split("---HEALTH---")
            .nth(1)
            .map(crate::steps::builtin::parse_health)
            .unwrap_or_default();
        let (dok, pok) = (health.direct_ok, health.proxy_ok);
        if let Some(m) = self.state.machine_mut(machine_id) {
            m.distro = Some(info);
            m.health = Some(health);
        }
        self.mark_dirty();
        if !dok && !pok {
            let name = self
                .state
                .machine(machine_id)
                .map(|m| m.name.clone())
                .unwrap_or_default();
            self.toast(format!("巡检异常：{name} 直连与代理均不通"));
        } else {
            self.push_log(
                machine_id,
                &format!(
                    "[ok] 巡检通过：直连:{} 代理:{}\\n",
                    if dok { "✓" } else { "✗" },
                    if pok { "✓" } else { "✗" }
                ),
            );
        }
    }

    fn apply_detect_result(&mut self, machine_id: &str, out: &str) {'''),
])

print("PATCH 5 DONE")
