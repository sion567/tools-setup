import io
def patch(path, pairs, allow_miss=False):
    s = io.open(path, encoding='utf-8').read()
    for a, b in pairs:
        n = s.count(a)
        if n == 0 and not allow_miss:
            raise SystemExit(f"MISS in {path}: {a[:80]!r}")
        print(f"{path} | {a.strip().splitlines()[0][:48]!r} -> {n}")
        s = s.replace(a, b)
    io.open(path, 'w', encoding='utf-8', newline='').write(s)

# ---------- model.rs：PatrolConfig ----------
patch('model.rs', [
    ('''#[derive(Serialize, Deserialize, Clone, Debug, Default)]
#[serde(default)]
pub struct AppState {''',
     '''/// 定时巡检配置
#[derive(Serialize, Deserialize, Clone, Debug)]
#[serde(default)]
pub struct PatrolConfig {
    pub enabled: bool,
    pub interval_min: u32,
}

impl Default for PatrolConfig {
    fn default() -> Self {
        Self { enabled: false, interval_min: 30 }
    }
}

#[derive(Serialize, Deserialize, Clone, Debug, Default)]
#[serde(default)]
pub struct AppState {'''),
    ('''    /// 组 -> 控制面抓到的 join 命令
    pub join_commands: BTreeMap<String, String>,''',
     '''    /// 组 -> 控制面抓到的 join 命令
    pub join_commands: BTreeMap<String, String>,
    /// 定时巡检
    pub patrol: PatrolConfig,'''),
])

# ---------- app.rs：Tab/OpsState/枚举/巡检 ----------
patch('app.rs', [
    ('''pub(crate) enum Tab {
    Wizard,
    Batch,
    Kvm,
    Backup,
    ScriptCenter,
    SettingsPage,
}''',
     '''pub(crate) enum Tab {
    Wizard,
    Batch,
    Kvm,
    Ops,
    Backup,
    ScriptCenter,
    SettingsPage,
}'''),
    ('''pub(crate) enum ConfirmAction {''',
     '''pub(crate) enum ConfirmAction {
    /// 运维台任意命令（带确认的写操作）
    RunRawCmd { machine_id: String, title: String, command: String },'''),
    ('''    pub wizard: ui::wizard::WizardState,''',
     '''    pub wizard: ui::wizard::WizardState,
    pub ops: ui::ops::OpsState,
    /// 定时巡检
    pub patrol_last_run: Instant,
    pub patrol_pending: usize,'''),
    ('''            wizard: Default::default(),
            batch: Default::default(),''',
     '''            wizard: Default::default(),
            ops: Default::default(),
            patrol_last_run: Instant::now(),
            patrol_pending: 0,
            batch: Default::default(),'''),
])

# handle_finished 的 ops- 分支 + 巡检计数 + RunRawCmd 处理在别的补丁里（见 patch_ops2.py）
print("PATCH SET 1 DONE")
