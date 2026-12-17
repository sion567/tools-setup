# 运维台集成补丁：ssh trait / real / mock / model / app / ui-mod
import io, re

def patch(path, pairs, allow_miss=False):
    s = io.open(path, encoding='utf-8').read()
    for a, b in pairs:
        n = s.count(a)
        if n == 0 and not allow_miss:
            raise SystemExit(f"MISS in {path}: {a[:80]!r}")
        print(f"{path} | {a.strip().splitlines()[0][:48]!r} -> {n}")
        s = s.replace(a, b)
    io.open(path, 'w', encoding='utf-8', newline='').write(s)

# ---------- ssh/mod.rs：trait 增加 download_file ----------
patch('ssh/mod.rs', [
    ('''    async fn upload_file(&mut self, remote_path: &str, content: &[u8]) -> Result<()>;
    async fn alive(&mut self) -> bool;''',
     '''    async fn upload_file(&mut self, remote_path: &str, content: &[u8]) -> Result<()>;
    /// 拉取远端文件内容（文件分发/采集）
    async fn download_file(&mut self, remote_path: &str) -> Result<Vec<u8>>;
    async fn alive(&mut self) -> bool;'''),
])

# ---------- real.rs：实现 download_file ----------
patch('ssh/real.rs', [
    ('''    async fn alive(&mut self) -> bool {''',
     '''    async fn download_file(&mut self, remote_path: &str) -> Result<Vec<u8>> {
        let channel = self.handle.channel_open_session().await?;
        channel.request_subsystem(true, "sftp").await?;
        let mut sftp = russh_sftp::client::SftpSession::new(channel.into_stream())
            .await
            .map_err(|e| anyhow!("SFTP 会话失败: {e}"))?;
        let mut file = sftp
            .open(remote_path)
            .await
            .map_err(|e| anyhow!("SFTP 打开 {remote_path} 失败: {e}"))?;
        use tokio::io::AsyncReadExt;
        let mut buf = Vec::new();
        file.read_to_end(&mut buf).await?;
        Ok(buf)
    }

    async fn alive(&mut self) -> bool {'''),
])

# ---------- mock.rs：download + 运维台假数据 ----------
patch('mock.rs', [
    ('''    async fn upload_file(&mut self, remote_path: &str, _content: &[u8]) -> Result<()> {
        self.uploaded.insert(remote_path.to_string());
        tokio::time::sleep(Duration::from_millis(30)).await;
        Ok(())
    }''',
     '''    async fn upload_file(&mut self, remote_path: &str, _content: &[u8]) -> Result<()> {
        self.uploaded.insert(remote_path.to_string());
        tokio::time::sleep(Duration::from_millis(30)).await;
        Ok(())
    }

    async fn download_file(&mut self, remote_path: &str) -> Result<Vec<u8>> {
        let body = format!(
            "# mock download from {}\\n# {}\\nserver:\\n  listen: 80\\n",
            remote_path,
            self.host
        );
        tokio::time::sleep(Duration::from_millis(40)).await;
        Ok(body.into_bytes())
    }'''),
    ('''        if cmd.contains("---VMINV---") {''',
     '''        if cmd.contains("---OPS:K8S-NODES---") {
            return r#"{"items":[
{"metadata":{"name":"master"},"status":{"conditions":[{"type":"Ready","status":"True"}],"nodeInfo":{"kubeletVersion":"v1.34.1"},"addresses":[{"type":"InternalIP","address":"192.168.122.10"}]}},
{"metadata":{"name":"worker1"},"status":{"conditions":[{"type":"Ready","status":"True"}],"nodeInfo":{"kubeletVersion":"v1.34.1"},"addresses":[{"type":"InternalIP","address":"192.168.122.11"}]}}
]}"#.into();
        }
        if cmd.contains("---OPS:K8S-PODS---") {
            return r#"{"items":[
{"metadata":{"namespace":"kube-system","name":"etcd-master"},"status":{"phase":"Running","containerStatuses":[{"ready":true,"restartCount":2},{"ready":true,"restartCount":0}]},"spec":{"nodeName":"master"}},
{"metadata":{"namespace":"kube-system","name":"kube-flannel-xxxxx"},"status":{"phase":"Running","containerStatuses":[{"ready":true,"restartCount":0}]},"spec":{"nodeName":"worker1"}},
{"metadata":{"namespace":"default","name":"web-7d8f9c-abcde"},"status":{"phase":"Running","containerStatuses":[{"ready":true,"restartCount":0}]},"spec":{"nodeName":"worker1"}},
{"metadata":{"namespace":"default","name":"web-7d8f9c-xyzab"},"status":{"phase":"Pending"},"spec":{"nodeName":"worker1"}}
]}"#.into();
        }
        if cmd.contains("---OPS:K8S-SVC---") {
            return r#"{"items":[
{"metadata":{"namespace":"default","name":"kubernetes"},"spec":{"type":"ClusterIP","clusterIP":"10.96.0.1","ports":[]}},
{"metadata":{"namespace":"default","name":"nginx"},"spec":{"type":"NodePort","clusterIP":"10.96.0.50","ports":[{"port":80,"nodePort":30080,"protocol":"TCP"}]}}
]}"#.into();
        }
        if cmd.contains("---OPS:K8S-DEPLOY---") {
            return r#"{"items":[
{"metadata":{"namespace":"default","name":"web"},"spec":{"replicas":2,"template":{"spec":{"containers":[{"image":"nginx:1.27"}]}}},"status":{"readyReplicas":2}},
{"metadata":{"namespace":"kube-system","name":"coredns"},"spec":{"replicas":2,"template":{"spec":{"containers":[{"image":"registry.aliyuncs.com/google_containers/coredns:v1.11"}]}}},"status":{"readyReplicas":2}}
]}"#.into();
        }
        if cmd.contains("---OPS:K8S-EVENTS---") {
            return r#"{"items":[
{"reason":"BackOff","involvedObject":{"name":"web-7d8f9c-xyzab"},"message":"Back-off pulling image","count":4,"lastTimestamp":"2026-12-16T11:20:00Z"},
{"reason":"Scheduled","involvedObject":{"name":"web-7d8f9c-abcde"},"message":"Successfully assigned default/web-7d8f9c-abcde to worker1","count":1,"lastTimestamp":"2026-12-16T11:18:00Z"}
]}"#.into();
        }
        if cmd.contains("---OPS:K8S-LOGS---") {
            return "---OPS:K8S-LOGS---\\n[2026-12-16 11:18:01] server started on :80\\n[2026-12-16 11:18:05] GET /healthz 200\\n[2026-12-16 11:19:12] GET / 200\\n（演示日志，共 200 行截取）".into();
        }
        if cmd.contains("---OPS:DOCKER-PS---") {
            return "---OPS:DOCKER-PS---\\nweb1|running|Up 2 hours (healthy)|nginx:1.27\\ndb1|running|Up 3 days|postgres:16\\nold-app|exited|Exited (0) 3 days ago|legacy-app:2".into();
        }
        if cmd.contains("---OPS:DOCKER-IMAGES---") {
            return "---OPS:DOCKER-IMAGES---\\nnginx:1.27|187MB|3 days ago\\npostgres:16|414MB|2 weeks ago\\nlegacy-app:2|88MB|6 months ago".into();
        }
        if cmd.contains("kubeadm certs check-expiration") {
            return "[check-expiration] Reading certificates from cluster\\n\\nCERTIFICATE                EXPIRES                  RESIDUAL TIME\\nadmin.conf                 Jan 15, 2027 08:00 UTC   364d\\napiserver.crt               Jan 15, 2027 08:00 UTC   364d\\n\\nCERTIFICATE      EXPIRES                   RESIDUAL TIME\\nrequest-header   Jan 15, 2027 08:00 UTC    <reserved>".into();
        }
        if cmd.contains("snapshot save") {
            return format!("Snapshot saved at /var/lib/etcd/snapshot-manual-20261216120000.db\\n[ok] etcd 快照已写入节点（{host} 演示）").into();
        }
        if cmd.contains("---VMINV---") {'''),
])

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
