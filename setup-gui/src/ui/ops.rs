//! 运维台：Ad-hoc 命令、K8s 面板、Docker 面板、集群维护、文件分发、定时巡检。
//!
//! 数据拉取统一模式：组合命令带 `---OPS:<WHAT>---` 标记，k8s 用 `-o json`（serde 解析），
//! docker 用 `--format` 竖线分隔；解析结果缓存在 OpsState，按机器隔离。

use crate::app::App;
use crate::ui::machine_combo::{machine_combo, machine_label};
use serde_json::Value;
use std::collections::{BTreeMap, BTreeSet};
use std::time::Duration;

/// 节点管理命令的代理豁免清单（内网/集群地址直连）：
/// SSH 会话的 no_proxy 是连接建立时注入的旧值（可能缺 CIDR 豁免），
/// 不豁免会把 kubectl/kubeadm 等内网请求推进外网代理（挂死或被劫持）。
pub(crate) const OPS_NO_PROXY: &str =
    "localhost,127.0.0.1,::1,10.0.0.0/8,172.16.0.0/12,192.168.0.0/16,.svc,.cluster.local";

// ---------- 子页 ----------
#[derive(Clone, Copy, PartialEq, Eq)]
pub enum OpsSub {
    Adhoc,
    K8s,
    Docker,
    Ports,
    Registry,
    Maint,
    Files,
    Patrol,
    Syspeek,
    SysSvc,
    Charts,
    VmCache,
}

// ---------- K8s 数据 ----------
#[derive(Clone, Debug)]
pub struct NodeRow {
    pub name: String,
    pub ready: bool,
    pub version: String,
    pub ip: String,
}

#[derive(Clone, Debug)]
pub struct PodRow {
    pub ns: String,
    pub name: String,
    pub status: String,
    pub ready: String,
    pub restarts: u32,
    pub node: String,
}

#[derive(Clone, Debug)]
pub struct SvcRow {
    pub ns: String,
    pub name: String,
    pub typ: String,
    pub cluster_ip: String,
    pub ports: String,
}

#[derive(Clone, Debug)]
pub struct DeployRow {
    pub ns: String,
    pub name: String,
    pub ready: String,
    pub desired: i64,
    pub images: String,
}

#[derive(Clone, Debug)]
pub struct EventRow {
    pub reason: String,
    pub object: String,
    pub message: String,
    pub count: String,
    pub last: String,
}

#[derive(Clone, Default)]
pub struct K8sData {
    pub nodes: Vec<NodeRow>,
    pub pods: Vec<PodRow>,
    pub svcs: Vec<SvcRow>,
    pub deploys: Vec<DeployRow>,
    pub events: Vec<EventRow>,
}

// ---------- 服务 / 进程数据 ----------
/// 一行 systemd 服务：运行态来自 `systemctl list-units`，自启态来自 `systemctl list-unit-files`（join）。
/// 只有 unit-files 里有的服务（已安装未加载）load/active/sub 为 "-"；
/// load=not-found 表示 unit 文件在磁盘上不存在（被卸载/改名/启用软链残留——依赖引用残留）。
/// （取名 UnitRow：SvcRow 已被 K8s Service 行占用）
#[derive(Clone, Debug)]
pub struct UnitRow {
    pub unit: String,
    pub load: String,
    pub active: String,
    pub sub: String,
    pub enabled: String,
    pub desc: String,
}

/// 一行进程（ps top 200；只显示 comm 进程名，不带完整命令行——cmdline 里有代理 URL 等
/// 敏感参数，列表场景不展示，要看走命令台 `ps -fp <pid>` 或 /proc/<pid>/cmdline）
#[derive(Clone, Debug)]
pub struct PsRow {
    pub pid: String,
    pub ppid: String,
    pub user: String,
    pub cpu: String,
    pub mem: String,
    pub rss: String,
    pub stat: String,
    pub etime: String,
    pub comm: String,
}

// ---------- Docker 数据 ----------
#[derive(Clone, Debug)]
pub struct CtrRow {
    pub name: String,
    pub state: String,
    pub status: String,
    pub image: String,
    /// compose 项目名（容器上的 com.docker.compose.project 标签；空 = 非 compose 容器）
    pub project: String,
}

#[derive(Clone, Debug)]
pub struct ImgRow {
    pub repo: String,
    pub size: String,
    pub created: String,
}

/// compose 项目一行（COMPOSE_LS_CMD 的 `proj|` 行；由容器标签聚合，v1/v2 项目都认）
#[derive(Clone, Debug)]
pub struct ComposeProj {
    pub name: String,
    pub running: u32,
    pub total: u32,
    /// 逗号分隔的容器名（展示时截断）
    pub containers: String,
    /// com.docker.compose.project.working_dir 标签（up 用；手工裸 docker run 的"伪项目"没有）
    pub workdir: String,
    /// com.docker.compose.project.config_files 标签（up 用）
    pub config_files: String,
}

#[derive(Clone, Default)]
pub struct DockerData {
    pub containers: Vec<CtrRow>,
    pub images: Vec<ImgRow>,
    pub compose: Vec<ComposeProj>,
    /// COMPOSENO 行（docker compose 插件不可用提示）；空 = 无警告
    pub compose_warn: String,
}

// ---------- 私服数据 ----------
#[derive(Clone, Debug)]
pub struct RegCtr {
    pub name: String,
    pub image: String,
    pub status: String,
    pub ports: String,
}

#[derive(Clone, Debug)]
pub struct RegDu {
    pub dir: String,
    pub size: String,
}

#[derive(Clone, Debug)]
pub struct RegRepo {
    pub name: String,
    /// 空格分隔的 tag 列表
    pub tags: String,
}

#[derive(Clone, Debug, Default)]
pub struct RegistryData {
    pub containers: Vec<RegCtr>,
    pub dus: Vec<RegDu>,
    pub repos: Vec<RegRepo>,
    /// host 实例 :5000 无响应时的提示
    pub down: Option<String>,
    /// cache 实例 :5001 是否在跑
    pub cache_up: bool,
}

// ---------- 虚拟机缓存 ----------
#[derive(Clone, Debug)]
pub struct VmCacheRow {
    pub name: String,
    pub os: String,
    pub version: String,
    pub arch: String,
    pub format: String,
    pub mtime: String,
    pub size: String,
    pub bytes: String,
    pub vsize: String,
    pub epoch: String,
    pub path: String,
    /// ok | mismatch | no-checksum | unsupported | partial | -（旧版脚本无此列）
    pub verify: String,
    /// yes | no | -（<cache>.CHECKSUM.asc 是否存在）
    pub sig: String,
}

// ---------- 状态 ----------
#[derive(Default)]
pub struct OpsState {
    pub sub: Option<OpsSub>, // None = 首次进入，默认 Adhoc
    pub adhoc_sel: String,
    pub adhoc_batch: BTreeSet<String>,
    /// 批量选择树形弹窗开关
    pub adhoc_pick_open: bool,
    pub adhoc_cmd: String,
    pub adhoc_sudo: bool,
    pub adhoc_timeout_secs: u64,
    /// S3 命令台守卫：false = 只读白名单（默认，白名单外一律拦下）；
    /// true = 允许写命令（白名单外放行；高危仍拦，批量高危始终拒绝）
    pub adhoc_allow_write: bool,
    /// 系统速查页选中的机器
    pub syspeek_sel: String,
    /// 集群维护：etcd 快照恢复命令文本（可编辑持久化——用户可先替换
    /// <etcd-pod>/<TS> 占位符再复制，编辑内容跨帧保留）
    pub maint_rec_text: String,
    /// 日志速查：指定服务名（journalctl -u）
    pub syspeek_unit: String,
    /// 运维台动作执行状态（key = "machine_id|动作标题"）：页面按钮旁的
    /// ✓/✗/⟳ 徽标的数据源。运行时状态，重启清空（完整记录看任务历史）
    pub action_runs: BTreeMap<String, ActionRun>,
    /// 实时监控图表（任务管理器性能页风格）的状态与每机历史
    pub sysstat: SysStat,
    pub k8s_sel: String,
    /// K8s 运维页选中的集群 id（空 = 自动挑第一个含控制面的集群）。
    /// 有集群定义时按集群选执行机（= 集群里第一台控制面），不再直接选机器
    pub k8s_cluster: String,
    pub k8s_data: BTreeMap<String, K8sData>,
    pub k8s_loading: BTreeSet<String>, // "mid:what"
    /// 当前展开的资源区块（nodes/pods/svc/deploy/events）：按钮按下显示、再按收起
    pub k8s_shown: BTreeSet<String>,
    /// Pods 区的节点过滤（空 = 全部节点）
    pub k8s_pod_node: String,
    pub k8s_scale_draft: BTreeMap<String, i64>, // "ns/name" -> 目标副本
    pub k8s_logs_view: Option<(String, String)>, // (标题, 内容)
    pub docker_sel: String,
    pub docker_data: BTreeMap<String, DockerData>,
    pub docker_loading: BTreeSet<String>,
    pub registry_sel: String,
    pub registry_data: BTreeMap<String, RegistryData>,
    /// "mid:status"（状态拉取中）
    pub registry_loading: BTreeSet<String>,
    pub files_push_local: String,
    pub files_push_remote: String,
    pub files_pull_remote: String,
    pub files_pull_machine: String,
    /// 分发目标清单（批量）。UI 用通用机器下拉框逐台加入（显示"宿主机 / 机器名"
    /// 路径，重名机器如两台宿主机下的 vm1 靠路径区分）
    pub files_targets: BTreeSet<String>,
    /// 下拉框当前选中项（= 最近加入的一台，作操作反馈；不直接参与分发）
    pub files_sel: String,
    pub files_pulled: Option<(String, Vec<u8>)>, // (默认文件名, 内容) → UI 线程弹保存框
    /// 虚拟机缓存维护：选中的宿主机（机器树下拉框）
    pub vm_cache_sel: String,
    /// machine_id -> 缓存清单（刷新后覆盖）
    pub vm_cache_data: BTreeMap<String, Vec<VmCacheRow>>,
    /// "mid:list" 拉取中
    pub vm_cache_loading: BTreeSet<String>,
    /// 端口维护：选中的机器（盘点数据不在这里——共用 app.port_audit，与向导 sec-ports 卡/属性窗口一份缓存）
    pub ports_sel: String,
    /// "mid:pull" 盘点拉取中（放行/撤销动作的反馈走 action_runs 徽标，不占这里）
    pub ports_loading: BTreeSet<String>,
    /// 放行/撤销表单草稿（跨帧保留）
    pub ports_action_add: bool,
    pub ports_port: String,
    pub ports_proto: String,
    pub ports_cidr: String,
    pub ports_any: bool,
    /// 服务 / 进程子页：当前小标签（true=服务 false=进程）
    pub sys_svc_tab: bool,
    /// 服务 / 进程子页：选中的机器
    pub sys_sel: String,
    /// "{mid}:svc" / "{mid}:ps" 拉取中
    pub sys_loading: BTreeSet<String>,
    /// machine_id -> 服务清单（列表一次拉全；详情按需单独拉）
    pub svc_data: BTreeMap<String, Vec<UnitRow>>,
    /// 服务名过滤（大小写不敏感子串）
    pub svc_filter: String,
    /// "mid:unit" 展开态（三角按钮）
    pub svc_shown: BTreeSet<String>,
    /// "mid:unit" -> systemctl status 文本（按需拉取后缓存）
    pub svc_detail: BTreeMap<String, String>,
    /// machine_id -> 进程清单（top 200）
    pub ps_data: BTreeMap<String, Vec<PsRow>>,
    /// 进程排序字段（"%cpu" | "%mem"，改排序即重拉）
    pub ps_sort: String,
    /// 进程名/用户过滤（大小写不敏感子串）
    pub ps_filter: String,
}

// ---------- 命令 ----------

pub const K8S_CMDS: &[(&str, &str)] = &[
    ("nodes", "kubectl get nodes -o json"),
    ("pods", "kubectl get pods -A -o json"),
    ("svc", "kubectl get svc -A -o json"),
    ("deploy", "kubectl get deployments -A -o json"),
    ("events", "kubectl get events -A -o json --sort-by=.lastTimestamp"),
];

pub fn k8s_pull_cmd(what: &str) -> Option<String> {
    let k = K8S_CMDS.iter().find(|(w, _)| *w == what)?.1;
    Some(format!("echo '---OPS:K8S-{}---'; {} 2>&1", what.to_uppercase(), k))
}

pub fn k8s_logs_cmd(ns: &str, pod: &str) -> String {
    format!(
        "echo '---OPS:K8S-LOGS---'; kubectl logs -n '{}' '{}' --tail=200 2>&1 | head -400",
        ns, pod
    )
}

pub const DOCKER_PS_CMD: &str =
    "echo '---OPS:DOCKER-PS---'; docker ps -a --format '{{.Names}}|{{.State}}|{{.Status}}|{{.Image}}|{{.Label \"com.docker.compose.project\"}}' 2>&1";
pub const DOCKER_IMAGES_CMD: &str =
    "echo '---OPS:DOCKER-IMAGES---'; docker images --format '{{.Repository}}:{{.Tag}}|{{.Size}}|{{.CreatedSince}}' 2>&1";
/// Compose 项目拉取：列表走容器标签（com.docker.compose.project），与 v1/v2 项目都兼容、
/// 不依赖 `docker compose ls`（v1 没有该子命令）；up/down/logs 动作才需要 v2 插件。
/// working_dir/config_files 也来自标签，up 时无需用户填路径。
/// 行格式 `proj|项目名|运行数|总数|容器csv|工作目录|config_files`；插件缺失打一行 COMPOSENO。
/// awk 侧用项目名形态过滤（[a-zA-Z0-9][a-zA-Z0-9_-]*），docker 不存在/权限错误的报错行含空格被滤掉。
pub const COMPOSE_LS_CMD: &str = concat!(
    "echo '---OPS:COMPOSE---'; ",
    "docker compose version >/dev/null 2>&1 || echo 'COMPOSENO|docker compose 插件不可用（v1 docker-compose 无项目管理；装机链路装的是 docker-compose-plugin）'; ",
    "docker ps -a --format '{{.Label \"com.docker.compose.project\"}}|{{.State}}|{{.Names}}|{{.Label \"com.docker.compose.project.working_dir\"}}|{{.Label \"com.docker.compose.project.config_files\"}}' 2>&1 ",
    "| awk -F'|' '$1 ~ /^[a-zA-Z0-9][a-zA-Z0-9_-]*$/{p[$1]++;if($2==\"running\")r[$1]++;c[$1]=c[$1]==\"\"?$3:c[$1]\",\"$3;if(w[$1]==\"\")w[$1]=$4;if(f[$1]==\"\")f[$1]=$5}",
    "END{for(k in p)printf \"proj|%s|%d|%d|%s|%s|%s\\n\",k,r[k]+0,p[k],c[k],w[k],f[k]}'"
);
/// 服务清单一次拉全：运行态（list-units）+ 自启态（list-unit-files），GUI 侧按服务名 join。
/// 两条都是毫秒级；逐个 `systemctl status` / `is-enabled` 才慢，列表不做逐个查询。
pub const SVC_LIST_CMD: &str = concat!(
    "echo '---OPS:SVC-UNITS---'; ",
    "systemctl list-units --type=service --all --no-pager --no-legend 2>&1; ",
    "echo '---OPS:SVC-FILES---'; ",
    "systemctl list-unit-files --type=service --no-pager --no-legend 2>&1"
);
/// 单服务详情（展开三角按需拉）。status 在服务未运行时退出码为 3——`|| true` 归零，
/// 否则作业被判 failed（输出其实没问题）
pub fn svc_status_cmd(unit: &str) -> String {
    format!(
        "echo '---OPS:SVC-STATUS---'; systemctl status '{}' --no-pager -l 2>&1 || true",
        unit
    )
}
/// 进程清单：top 200（GUI 侧 bash -c 无 pipefail，head 截断不会把 ps 的 SIGPIPE 变成失败）。
/// 只取 comm 不取完整命令行——cmdline 里有代理 URL 等敏感参数（AGENTS.md ps 泄露面）
pub fn ps_pull_cmd(sort: &str) -> String {
    format!(
        "echo '---OPS:PS---'; ps -eo pid,ppid,user:20,%cpu,%mem,rss,stat,etime,comm --sort=-{} --no-headers 2>&1 | head -200",
        sort
    )
}
/// 私服面板状态拉取：容器、数据目录占用、仓库→tags、缓存实例。全部自包含
/// （不依赖上传脚本）；curl 一律 --noproxy '*'（代理机器上 localhost 会被
/// 代理劫持成 502）。行格式见 parse_registry_status。
pub const REG_STATUS_CMD: &str = concat!(
    "echo '---OPS:REG-STATUS---'; ",
    "docker ps -a --filter name=registry --format '{{.Names}}|{{.Image}}|{{.Status}}|{{.Ports}}' 2>&1; ",
    "for d in /data/registry /data/registry-cache; ",
    "do [ -d \"$d\" ] && echo \"DU|$d|$(du -sh \"$d\" 2>/dev/null | cut -f1)\"; done; ",
    "cat=$(curl --noproxy '*' -s --max-time 3 http://127.0.0.1:5000/v2/_catalog 2>/dev/null); ",
    "if printf '%s' \"$cat\" | grep -q repositories; then ",
    "printf '%s' \"$cat\" | tr ',' '\\n' | tr -d '[]{}\"' | sed -E 's/^repositories://' ",
    "| grep -v '^[[:space:]]*$' | while read -r r; do ",
    "t=$(curl --noproxy '*' -s --max-time 3 \"http://127.0.0.1:5000/v2/$r/tags/list\" ",
    "| tr -d '[]{}\"' | sed -E 's/.*tags://' | tr ',' ' '); ",
    "echo \"REPO|$r|$t\"; done; ",
    "else echo 'REGDOWN|:5000 /v2/ 无响应（私服没起？防火墙放行 5000 了？）'; fi; ",
    "if curl --noproxy '*' -s -o /dev/null --max-time 3 http://127.0.0.1:5001/v2/; ",
    "then echo 'CACHEUP|5001'; fi"
);
pub const CERT_CHECK_CMD: &str =
    "echo '---OPS:CERT---'; kubeadm certs check-expiration 2>&1";
pub const ETCD_SNAPSHOT_CMD: &str = concat!(
    "echo '---OPS:CERT---'; ",
    "ETCD_POD=$(kubectl -n kube-system get pods -l component=etcd -o jsonpath='{.items[0].metadata.name}'); ",
    "TS=$(date +%Y%m%d%H%M%S); ",
    "kubectl -n kube-system exec \"$ETCD_POD\" -- etcdctl ",
    "--endpoints=https://127.0.0.1:2379 ",
    "--cacert=/etc/kubernetes/pki/etcd/ca.crt ",
    "--cert=/etc/kubernetes/pki/etcd/server.crt ",
    "--key=/etc/kubernetes/pki/etcd/server.key ",
    "snapshot save /var/lib/etcd/snapshot-manual-$TS.db 2>&1 && ",
    "echo \"[ok] etcd 快照已写入节点: /var/lib/etcd/snapshot-manual-$TS.db\""
);

// ---------- 解析 ----------

fn extract_after<'a>(out: &'a str, marker: &str) -> &'a str {
    out.split(marker).nth(1).unwrap_or("")
}

fn jget(item: &Value, ptr: &str) -> String {
    item.pointer(ptr)
        .map(|v| match v {
            Value::String(s) => s.clone(),
            Value::Number(n) => n.to_string(),
            Value::Bool(b) => b.to_string(),
            Value::Null => String::new(),
            other => other.to_string(),
        })
        .unwrap_or_default()
}

fn k8s_items(out: &str, what: &str) -> Vec<Value> {
    let body = extract_after(out, &format!("---OPS:K8S-{}---", what.to_uppercase()));
    let start = match body.find('{') {
        Some(i) => &body[i..],
        None => return vec![],
    };
    match serde_json::from_str::<Value>(start.trim()) {
        Ok(v) => v
            .pointer("/items")
            .and_then(|i| i.as_array())
            .cloned()
            .unwrap_or_default(),
        Err(_) => vec![],
    }
}

pub fn parse_k8s(out: &str, what: &str, data: &mut K8sData) {
    let items = k8s_items(out, what);
    match what {
        "nodes" => {
            data.nodes = items
                .iter()
                .map(|it| {
                    let ready = it
                        .pointer("/status/conditions")
                        .and_then(|c| c.as_array())
                        .and_then(|a| {
                            a.iter()
                                .find(|c| c.pointer("/type").and_then(|t| t.as_str()) == Some("Ready"))
                        })
                        .and_then(|c| c.pointer("/status").and_then(|v| v.as_str()))
                        .map(|st| st == "True")
                        .unwrap_or(false);
                    let ip = it
                        .pointer("/status/addresses")
                        .and_then(|a| a.as_array())
                        .and_then(|a| {
                            a.iter()
                                .find(|x| x.pointer("/type").and_then(|t| t.as_str()) == Some("InternalIP"))
                        })
                        .and_then(|x| x.pointer("/address"))
                        .and_then(|v| v.as_str())
                        .unwrap_or("")
                        .to_string();
                    NodeRow {
                        name: jget(it, "/metadata/name"),
                        ready,
                        version: jget(it, "/status/nodeInfo/kubeletVersion"),
                        ip,
                    }
                })
                .collect();
        }
        "pods" => {
            data.pods = items
                .iter()
                .map(|it| {
                    let cs = it.pointer("/status/containerStatuses").and_then(|c| c.as_array());
                    let (ready_n, total, restarts) = match cs {
                        Some(a) => (
                            a.iter().filter(|c| c.pointer("/ready").and_then(|v| v.as_bool()) == Some(true)).count(),
                            a.len(),
                            a.iter().filter_map(|c| c.pointer("/restartCount").and_then(|v| v.as_u64())).sum::<u64>() as u32,
                        ),
                        None => (0, 0, 0),
                    };
                    PodRow {
                        ns: jget(it, "/metadata/namespace"),
                        name: jget(it, "/metadata/name"),
                        status: jget(it, "/status/phase"),
                        ready: format!("{ready_n}/{total}"),
                        restarts,
                        node: jget(it, "/spec/nodeName"),
                    }
                })
                .collect();
        }
        "svc" => {
            data.svcs = items
                .iter()
                .map(|it| {
                    let ports = it
                        .pointer("/spec/ports")
                        .and_then(|p| p.as_array())
                        .map(|a| {
                            a.iter()
                                .map(|p| {
                                    let port = p.pointer("/port").and_then(|v| v.as_i64()).unwrap_or(0);
                                    let node = p.pointer("/nodePort").and_then(|v| v.as_i64());
                                    let proto = p.pointer("/protocol").and_then(|v| v.as_str()).unwrap_or("TCP");
                                    match node {
                                        Some(np) => format!("{port}:{np}/{proto}"),
                                        None => format!("{port}/{proto}"),
                                    }
                                })
                                .collect::<Vec<_>>()
                                .join(",")
                        })
                        .unwrap_or_default();
                    SvcRow {
                        ns: jget(it, "/metadata/namespace"),
                        name: jget(it, "/metadata/name"),
                        typ: jget(it, "/spec/type"),
                        cluster_ip: jget(it, "/spec/clusterIP"),
                        ports,
                    }
                })
                .collect();
        }
        "deploy" => {
            data.deploys = items
                .iter()
                .map(|it| {
                    let desired = it.pointer("/spec/replicas").and_then(|v| v.as_i64()).unwrap_or(0);
                    let ready = it.pointer("/status/readyReplicas").and_then(|v| v.as_i64()).unwrap_or(0);
                    let images = it
                        .pointer("/spec/template/spec/containers")
                        .and_then(|c| c.as_array())
                        .map(|a| {
                            a.iter()
                                .filter_map(|c| c.pointer("/image").and_then(|v| v.as_str()))
                                .collect::<Vec<_>>()
                                .join(",")
                        })
                        .unwrap_or_default();
                    DeployRow {
                        ns: jget(it, "/metadata/namespace"),
                        name: jget(it, "/metadata/name"),
                        ready: format!("{ready}/{desired}"),
                        desired,
                        images,
                    }
                })
                .collect();
        }
        "events" => {
            data.events = items
                .iter()
                .map(|it| EventRow {
                    reason: jget(it, "/reason"),
                    object: jget(it, "/involvedObject/name"),
                    message: jget(it, "/message"),
                    count: jget(it, "/count"),
                    last: jget(it, "/lastTimestamp"),
                })
                .collect();
            // 新事件在前
            data.events.reverse();
        }
        _ => {}
    }
}

pub fn parse_docker_ps(out: &str) -> Vec<CtrRow> {
    extract_after(out, "---OPS:DOCKER-PS---")
        .lines()
        .filter_map(|l| {
            let t = l.trim();
            if t.is_empty() || !t.contains('|') {
                return None;
            }
            let p: Vec<&str> = t.splitn(5, '|').collect();
            if p.len() < 4 {
                return None;
            }
            Some(CtrRow {
                name: p[0].trim().into(),
                state: p[1].trim().into(),
                status: p[2].trim().into(),
                image: p[3].trim().into(),
                project: p.get(4).map(|s| s.trim().to_string()).unwrap_or_default(),
            })
        })
        .collect()
}

pub fn parse_docker_images(out: &str) -> Vec<ImgRow> {
    extract_after(out, "---OPS:DOCKER-IMAGES---")
        .lines()
        .filter_map(|l| {
            let t = l.trim();
            if t.is_empty() || !t.contains('|') {
                return None;
            }
            let p: Vec<&str> = t.splitn(3, '|').collect();
            if p.len() < 3 {
                return None;
            }
            Some(ImgRow {
                repo: p[0].trim().into(),
                size: p[1].trim().into(),
                created: p[2].trim().into(),
            })
        })
        .collect()
}

/// 解析 COMPOSE_LS_CMD 的输出：`proj|项目名|运行数|总数|容器csv|工作目录|config_files`
/// 收进项目行，`COMPOSENO|提示` 作为警告返回，其余行（docker 报错等）忽略。
pub fn parse_compose_ls(out: &str) -> (Option<String>, Vec<ComposeProj>) {
    let mut warn = None;
    let mut projs = Vec::new();
    for l in extract_after(out, "---OPS:COMPOSE---").lines() {
        let t = l.trim();
        if let Some(w) = t.strip_prefix("COMPOSENO|") {
            warn = Some(w.trim().to_string());
            continue;
        }
        let Some(t) = t.strip_prefix("proj|") else { continue };
        let p: Vec<&str> = t.splitn(6, '|').collect();
        if p.len() < 6 {
            continue;
        }
        projs.push(ComposeProj {
            name: p[0].trim().into(),
            running: p[1].trim().parse().unwrap_or(0),
            total: p[2].trim().parse().unwrap_or(0),
            containers: p[3].trim().into(),
            workdir: p[4].trim().into(),
            config_files: p[5].trim().into(),
        });
    }
    projs.sort_by(|a, b| a.name.to_lowercase().cmp(&b.name.to_lowercase()));
    (warn, projs)
}

/// 解析 SVC_LIST_CMD：`---OPS:SVC-UNITS---`（unit load active sub desc...）与
/// `---OPS:SVC-FILES---`（unitfile state [vendor preset]）两段按服务名 join。
/// 以 unit-files 为底（全量已安装服务，含未加载的），list-units 叠加运行态；
/// 排序：运行中的在前，其余按名字。
pub fn parse_svc_list(out: &str) -> Vec<UnitRow> {
    let body = extract_after(out, "---OPS:SVC-UNITS---");
    let (units_part, files_part) = match body.split_once("---OPS:SVC-FILES---") {
        Some((a, b)) => (a.to_string(), Some(b.to_string())),
        None => (body.to_string(), None),
    };
    // 运行态：unit -> (load, active, sub, desc)。前 4 个 token 定长，描述吸收余列（可含空格）
    let mut run: std::collections::BTreeMap<String, (String, String, String, String)> = Default::default();
    for l in units_part.lines() {
        let t = l.trim();
        if t.is_empty() {
            continue;
        }
        let toks: Vec<&str> = t.split_whitespace().collect();
        if toks.len() < 4 {
            continue;
        }
        run.insert(
            toks[0].trim().to_string(),
            (
                toks[1].trim().to_string(),
                toks[2].trim().to_string(),
                toks[3].trim().to_string(),
                if toks.len() > 4 { toks[4..].join(" ") } else { String::new() },
            ),
        );
    }
    // 自启态：unit -> state（第 2 个 token；systemd ≥254 的 VENDOR PRESET 列在后面，忽略）
    let mut en: std::collections::BTreeMap<String, String> = Default::default();
    if let Some(fp) = files_part {
        for l in fp.lines() {
            let t = l.trim();
            if t.is_empty() {
                continue;
            }
            let toks: Vec<&str> = t.split_whitespace().collect();
            if toks.len() < 2 {
                continue;
            }
            en.insert(toks[0].trim().to_string(), toks[1].trim().to_string());
        }
    }
    // 行集 = files ∪ units：已安装未加载的服务也进列表（active/sub 显示 "-"）
    let mut names: std::collections::BTreeSet<String> = en.keys().cloned().collect();
    names.extend(run.keys().cloned());
    let mut rows: Vec<UnitRow> = names
        .into_iter()
        .map(|unit| {
            let (load, active, sub, desc) = match run.get(&unit) {
                Some((ld, a, s, d)) => (ld.clone(), a.clone(), s.clone(), d.clone()),
                None => ("-".to_string(), "-".to_string(), "-".to_string(), String::new()),
            };
            let enabled = en.get(&unit).cloned().unwrap_or_else(|| "-".to_string());
            UnitRow {
                unit,
                load,
                active,
                sub,
                enabled,
                desc,
            }
        })
        .collect();
    rows.sort_by(|a, b| {
        let ka = (a.active != "active", a.unit.to_lowercase());
        let kb = (b.active != "active", b.unit.to_lowercase());
        ka.cmp(&kb)
    });
    rows
}

/// 解析进程清单：pid ppid user %cpu %mem rss stat etime comm——前 8 列定长，comm 吸收余列
/// （进程名可含空格，如 "tmux: server"）
pub fn parse_ps(out: &str) -> Vec<PsRow> {
    extract_after(out, "---OPS:PS---")
        .lines()
        .filter_map(|l| {
            let t = l.trim();
            if t.is_empty() {
                return None;
            }
            let toks: Vec<&str> = t.split_whitespace().collect();
            if toks.len() < 9 {
                return None;
            }
            Some(PsRow {
                pid: toks[0].into(),
                ppid: toks[1].into(),
                user: toks[2].into(),
                cpu: toks[3].into(),
                mem: toks[4].into(),
                rss: toks[5].into(),
                stat: toks[6].into(),
                etime: toks[7].into(),
                comm: toks[8..].join(" "),
            })
        })
        .collect()
}

/// 解析 REG_STATUS_CMD 的输出。行格式：
///   容器 `name|image|status|ports`（docker ps 原生格式）
///   `DU|目录|大小`  `REPO|仓库名|空格分隔 tags`  `REGDOWN|提示`  `CACHEUP|5001`
pub fn parse_registry_status(out: &str) -> RegistryData {
    let mut d = RegistryData::default();
    for l in extract_after(out, "---OPS:REG-STATUS---").lines() {
        let t = l.trim();
        if t.is_empty() {
            continue;
        }
        if let Some(rest) = t.strip_prefix("DU|") {
            let p: Vec<&str> = rest.splitn(2, '|').collect();
            if p.len() == 2 {
                d.dus.push(RegDu { dir: p[0].into(), size: p[1].into() });
            }
            continue;
        }
        if let Some(rest) = t.strip_prefix("REPO|") {
            let p: Vec<&str> = rest.splitn(2, '|').collect();
            if p.len() == 2 {
                d.repos.push(RegRepo { name: p[0].into(), tags: p[1].trim().into() });
            }
            continue;
        }
        if let Some(m) = t.strip_prefix("REGDOWN|") {
            d.down = Some(m.trim().into());
            continue;
        }
        if t.starts_with("CACHEUP|") {
            d.cache_up = true;
            continue;
        }
        if t.contains('|') {
            let p: Vec<&str> = t.splitn(4, '|').collect();
            if p.len() == 4 {
                d.containers.push(RegCtr {
                    name: p[0].trim().into(),
                    image: p[1].trim().into(),
                    status: p[2].trim().into(),
                    ports: p[3].trim().into(),
                });
            }
        }
    }
    d
}

/// 解析 `kvm-setup.sh cache-list` 的 ---VM-CACHE--- 块。
/// 行格式：name|os|version|arch|format|mtime|size|bytes|vsize|epoch|path|verify|sig
/// 兼容旧版脚本的 11 列输出（verify/sig 记为 "-"）。
pub fn parse_vm_cache_list(out: &str) -> Vec<VmCacheRow> {
    let mut rows = Vec::new();
    for l in extract_after(out, "---VM-CACHE---").lines() {
        let t = l.trim();
        if t.is_empty() || t.starts_with("---") {
            continue;
        }
        let p: Vec<&str> = t.split('|').collect();
        if p.len() < 11 || !p[0].starts_with(".cache-") {
            continue;
        }
        rows.push(VmCacheRow {
            name: p[0].into(),
            os: p[1].into(),
            version: p[2].into(),
            arch: p[3].into(),
            format: p[4].into(),
            mtime: p[5].into(),
            size: p[6].into(),
            bytes: p[7].into(),
            vsize: p[8].into(),
            epoch: p[9].into(),
            path: p[10].into(),
            verify: p.get(11).copied().unwrap_or("-").into(),
            sig: p.get(12).copied().unwrap_or("-").into(),
        });
    }
    rows
}

// ---------- 作业完成处理（handle_finished 里 ops- 前缀统一入口） ----------

pub fn handle_ops_finished(app: &mut App, tag: &str, mid: &str, out: &str, ok: bool) {
    // 动态 tag：单服务 status（展开三角按需拉取）——按服务名回填详情缓存
    if let Some(unit) = tag.strip_prefix("ops-svc-status:") {
        let body = extract_after(out, "---OPS:SVC-STATUS---").trim().to_string();
        app.ops.svc_detail.insert(format!("{mid}:{unit}"), body);
        return;
    }
    match tag {
        "ops-k8s-nodes" | "ops-k8s-pods" | "ops-k8s-svc" | "ops-k8s-deploy" | "ops-k8s-events" => {
            let what = tag.trim_start_matches("ops-k8s-");
            app.ops.k8s_loading.remove(&format!("{mid}:{what}"));
            let entry = app.ops.k8s_data.entry(mid.to_string()).or_default();
            parse_k8s(out, what, entry);
        }
        // Pod 日志走弹窗展示（ops-pod-logs 的输出不再进底部日志面板，避免同内容两处重复）；
        // kubelet 等服务日志（ops-kubelet-logs）仍走日志面板，不弹窗
        "ops-pod-logs" => {
            let body = extract_after(out, "---OPS:K8S-LOGS---").trim().to_string();
            app.ops.k8s_logs_view = Some(("Pod 日志（最近 200 行）".into(), body));
        }
        "ops-docker-ps" => {
            app.ops.docker_loading.remove(&format!("{mid}:ps"));
            let d = app.ops.docker_data.entry(mid.to_string()).or_default();
            d.containers = parse_docker_ps(out);
        }
        "ops-docker-images" => {
            app.ops.docker_loading.remove(&format!("{mid}:images"));
            let d = app.ops.docker_data.entry(mid.to_string()).or_default();
            d.images = parse_docker_images(out);
        }
        "ops-reg-status" => {
            app.ops.registry_loading.remove(&format!("{mid}:status"));
            let d = parse_registry_status(out);
            app.ops.registry_data.insert(mid.to_string(), d);
        }
        "ops-reg-del" => {
            // 删完自动重拉一次状态：catalog 立即如实更新（磁盘释放要等 GC）
            app.ops.registry_loading.insert(format!("{mid}:status"));
            run_ops_cmd(app, mid, "私服状态", REG_STATUS_CMD, "ops-reg-status", 60);
        }
        "ops-vmcache-list" => {
            app.ops.vm_cache_loading.remove(&format!("{mid}:list"));
            app.ops.vm_cache_data.insert(mid.to_string(), parse_vm_cache_list(out));
        }
        "ops-vmcache-del" => {
            // 删完自动重拉清单，页面立刻反映磁盘释放
            if ok {
                run_vm_cache_cmd(app, mid, "cache-list", "虚拟机缓存列表", "ops-vmcache-list");
            }
        }
        "ops-ports" => {
            // 端口面盘点：与向导 sec-ports 卡共用 app.port_audit 缓存（属性窗口「端口面」段同步刷新）
            app.ops.ports_loading.remove(&format!("{mid}:pull"));
            match crate::steps::builtin::parse_ports(out) {
                Some(entries) => {
                    app.port_audit.insert(
                        mid.to_string(),
                        crate::steps::builtin::PortAudit {
                            at: crate::util::now_string(),
                            entries,
                        },
                    );
                }
                None => {
                    // 缺 ---END--- = 输出截断：保留上次数据（语义同 kvm-inventory / sec-ports 卡）
                    app.toast("端口面输出不完整（可能被截断），保留上次数据；详见日志");
                }
            }
        }
        "ops-port-act" => {
            // 放行/撤销成功后自动重拉一次盘点，表格立即反映（同 ops-vmcache-del 的自动重拉）
            if ok {
                ports_pull(app, mid);
            }
        }
        "ops-compose-ls" => {
            app.ops.docker_loading.remove(&format!("{mid}:compose"));
            let d = app.ops.docker_data.entry(mid.to_string()).or_default();
            let (warn, projs) = parse_compose_ls(out);
            d.compose = projs;
            d.compose_warn = warn.unwrap_or_default();
        }
        "ops-svc-list" => {
            app.ops.sys_loading.remove(&format!("{mid}:svc"));
            app.ops.svc_data.insert(mid.to_string(), parse_svc_list(out));
        }
        "ops-ps" => {
            app.ops.sys_loading.remove(&format!("{mid}:ps"));
            app.ops.ps_data.insert(mid.to_string(), parse_ps(out));
        }
        "ops-file" => { /* 结果已写日志 */ }
        _ => {}
    }
    let _ = ok;
}

// ---------- 实时监控图表（任务管理器性能页风格） ----------

/// 采样命令：全部读 /proc 与 df，无需 sudo，执行 <0.2s。CPU/网速由 GUI 对相邻样本做差。
/// 分隔符必须加单引号：zsh 默认开启 `=` 文件名展开，裸 `===CPU===` 会被当成
/// `=命令`（查找名为 `==CPU===` 的程序）→ `zsh:1: ==CPU=== not found`、exit 1。
/// 单引号在 bash/zsh/sh 下都抑制该展开，输出仍是字面 `===CPU===`，parse_sysstat 不变。
pub const SYSSTAT_CMD: &str = concat!(
    "echo '===CPU==='; grep '^cpu ' /proc/stat; ",
    "echo '===MEM==='; awk '/MemTotal/{print \"total\",$2}/MemAvailable/{print \"avail\",$2}' /proc/meminfo; ",
    "echo '===LOAD==='; cat /proc/loadavg; ",
    "echo '===NET==='; cat /proc/net/dev; ",
    "echo '===DISK==='; df -kP 2>/dev/null | grep '^/dev/'"
);

/// 一个采样点（原始计数器；CPU%/网速由相邻两点做差得出）
#[derive(Clone, Debug, Default)]
pub struct SysSample {
    pub at_unix: i64,
    /// /proc/stat 的 cpu 总时间与空闲时间（含 iowait）
    pub cpu_total: u64,
    pub cpu_idle: u64,
    /// 字节
    pub mem_used: u64,
    pub mem_total: u64,
    pub load1: f32,
    /// 全部物理网卡的字节计数器（累计值）
    pub rx_bytes: u64,
    pub tx_bytes: u64,
    /// (挂载点, 已用%)
    pub disks: Vec<(String, f32)>,
}

impl SysSample {
    /// 入库：保留最近 cap 条
    pub fn push(hist: &mut std::collections::VecDeque<SysSample>, s: SysSample, cap: usize) {
        hist.push_back(s);
        while hist.len() > cap {
            hist.pop_front();
        }
    }

    /// CPU 使用率序列（%）：相邻两点做差，首点无前驱不出值
    pub fn cpu_series(hist: &std::collections::VecDeque<SysSample>) -> Vec<f32> {
        hist.iter()
            .zip(hist.iter().skip(1))
            .map(|(a, b)| {
                let dt = b.cpu_total.saturating_sub(a.cpu_total);
                let di = b.cpu_idle.saturating_sub(a.cpu_idle);
                if dt == 0 {
                    0.0
                } else {
                    ((dt - di) as f32 / dt as f32 * 100.0).clamp(0.0, 100.0)
                }
            })
            .collect()
    }

    /// 内存已用序列（GiB）
    pub fn mem_series(hist: &std::collections::VecDeque<SysSample>) -> Vec<f32> {
        hist.iter()
            .map(|s| s.mem_used as f64 / (1024.0 * 1024.0 * 1024.0))
            .map(|g| ((g * 10.0).round() / 10.0) as f32)
            .collect()
    }

    /// 网络速率序列（KB/s）：相邻两点做差除以时间间隔
    pub fn net_series(hist: &std::collections::VecDeque<SysSample>) -> (Vec<f32>, Vec<f32>) {
        let mut rx = Vec::new();
        let mut tx = Vec::new();
        for pair in hist.iter().zip(hist.iter().skip(1)) {
            let (a, b) = pair;
            let dt = (b.at_unix - a.at_unix).max(1) as f32;
            rx.push((b.rx_bytes.saturating_sub(a.rx_bytes) as f32 / dt / 1024.0).round());
            tx.push((b.tx_bytes.saturating_sub(a.tx_bytes) as f32 / dt / 1024.0).round());
        }
        (rx, tx)
    }
}

/// 采样间隔与在途看门狗。旁路作业本身有界（连接 8s + 执行 15s ≈ 23s），
/// 看门狗取 30s 留出余量：作业万一不回调，也不会让 inflight 永久卡死图表。
pub const SYSSTAT_POLL_INTERVAL: std::time::Duration = std::time::Duration::from_secs(3);
pub const SYSSTAT_INFLIGHT_TIMEOUT: std::time::Duration = std::time::Duration::from_secs(30);

/// 每机实时监控：开关 + 采样节流 + 历史环（cap 150 条 ≈ 7.5 分钟 @3s）
#[derive(Default)]
pub struct SysStat {
    pub on: bool,
    pub inflight: bool,
    /// 当前在途采样作业 id：停止监控时精确取消它（不能用 cancel_all_for_machine，
    /// 那会把同一台机上的云镜像下载等长作业一起取消）。完成时按 id 精确清理。
    pub job_id: Option<u64>,
    pub last: Option<std::time::Instant>,
    pub hist: BTreeMap<String, std::collections::VecDeque<SysSample>>,
    pub last_err: String,
}

impl SysStat {
    /// 切换监控开关。仅在"开→关"时复位在途状态并返回需要取消的作业 id。
    pub(crate) fn toggle(&mut self) -> Option<u64> {
        self.on = !self.on;
        if self.on {
            None
        } else {
            self.inflight = false;
            self.last = None;
            self.last_err.clear();
            self.job_id.take()
        }
    }

    /// 作业收尾：仅当完成的就是当前在途作业才清状态。
    /// 防止被取消的旧作业迟到收尾时，误清掉用户立刻重启后的新一轮状态。
    pub(crate) fn finish(&mut self, job_id: u64) {
        if self.job_id == Some(job_id) {
            self.job_id = None;
            self.inflight = false;
        }
    }
}

/// 纯判定：本次帧是否该下发采样。inflight 超过看门狗视为卡住（放行重试），
/// 避免任何意外让监控永久停摆。抽成纯函数便于单测边界。
pub(crate) fn sysstat_should_poll(
    last: Option<std::time::Instant>,
    inflight: bool,
    now: std::time::Instant,
) -> bool {
    let due = last
        .map(|t| now.saturating_duration_since(t) >= SYSSTAT_POLL_INTERVAL)
        .unwrap_or(true);
    let stuck = inflight
        && last
            .map(|t| now.saturating_duration_since(t) >= SYSSTAT_INFLIGHT_TIMEOUT)
            .unwrap_or(false);
    due && (!inflight || stuck)
}

/// 解析 SYSSTAT_CMD 输出；结构缺失返回 None
pub fn parse_sysstat(out: &str) -> Option<SysSample> {
    let section = |m: &str| -> String {
        out.split(m).nth(1).unwrap_or("").to_string()
    };
    let cpu_line = section("===CPU===")
        .lines()
        .map(str::trim)
        .find(|l| l.starts_with("cpu "))?
        .to_string();
    let nums: Vec<u64> = cpu_line
        .split_whitespace()
        .skip(1)
        .filter_map(|t| t.parse().ok())
        .collect();
    if nums.is_empty() {
        return None;
    }
    let cpu_total: u64 = nums.iter().sum();
    let cpu_idle = nums.get(3).unwrap_or(&0) + nums.get(4).unwrap_or(&0);

    let mem_sec = section("===MEM===");
    let mut mem_total = 0u64;
    let mut mem_avail = 0u64;
    for l in mem_sec.lines() {
        let t: Vec<&str> = l.split_whitespace().collect();
        if t.len() == 2 {
            match t[0] {
                "total" => mem_total = t[1].parse().unwrap_or(0),
                "avail" => mem_avail = t[1].parse().unwrap_or(0),
                _ => {}
            }
        }
    }
    if mem_total == 0 {
        return None;
    }

    let load1 = section("===LOAD===")
        .lines()
        .map(str::trim)
        .find(|l| !l.is_empty())
        .and_then(|l| l.split_whitespace().next())
        .and_then(|t| t.parse().ok())
        .unwrap_or(0.0);

    // /proc/net/dev：`iface: rx_bytes ... tx_bytes ...`；排除 lo
    let mut rx = 0u64;
    let mut tx = 0u64;
    for l in section("===NET===").lines() {
        let Some((iface, rest)) = l.split_once(':') else { continue };
        let iface = iface.trim();
        if iface == "lo" || iface.is_empty() {
            continue;
        }
        let t: Vec<&str> = rest.split_whitespace().collect();
        if t.len() >= 9 {
            rx += t[0].parse::<u64>().unwrap_or(0);
            tx += t[8].parse::<u64>().unwrap_or(0);
        }
    }

    // df -kP：`dev blocks used avail cap% mount`
    let mut disks = Vec::new();
    for l in section("===DISK===").lines() {
        let t: Vec<&str> = l.split_whitespace().collect();
        if t.len() >= 6 {
            if let Ok(pct) = t[4].trim_end_matches('%').parse::<f32>() {
                disks.push((t[5].to_string(), pct.clamp(0.0, 100.0)));
            }
        }
    }

    Some(SysSample {
        at_unix: crate::util::now_unix_secs(),
        cpu_total,
        cpu_idle,
        mem_used: mem_total.saturating_sub(mem_avail) * 1024,
        mem_total: mem_total * 1024,
        load1,
        rx_bytes: rx,
        tx_bytes: tx,
        disks,
    })
}

/// 采样下发（不走 sudo：读 /proc 与 df 都不需要提权）
fn run_sysstat_poll(app: &mut App, machine_id: &str) -> u64 {
    let Some(m) = app.state.machine(machine_id).cloned() else { return 0 };
    let req = crate::ssh::ExecRequest {
        command: SYSSTAT_CMD.to_string(),
        stdin_data: String::new(),
        pty: false,
        timeout: Duration::from_secs(15),
        no_output_watchdog: None,
        cancel: None,
    };
    // 关键：旁路连接。普通 spawn 会让采样排在共享连接锁后面——创建 VM 下载云镜像
    // 时锁被长时间独占，采样作业一直拿不到连接 → inflight 不复位 → 图表永远空白。
    app.spawn_side_raw(m, "系统指标采样".into(), "ops-sysstat".into(), req)
}

// ---------- 动作执行状态（哪个动作执行了、结果如何） ----------

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ActionStatus {
    Running,
    Ok,
    Failed,
}

#[derive(Clone, Debug)]
pub struct ActionRun {
    pub status: ActionStatus,
}

fn action_key(mid: &str, title: &str) -> String {
    format!("{mid}|{title}")
}

pub(crate) fn record_action_start(app: &mut App, mid: &str, title: &str) {
    record_action_start_st(&mut app.ops, mid, title);
}

fn record_action_start_st(st: &mut OpsState, mid: &str, title: &str) {
    st.action_runs.insert(
        action_key(mid, title),
        ActionRun { status: ActionStatus::Running },
    );
}

pub(crate) fn record_action_end(app: &mut App, mid: &str, title: &str, ok: bool) {
    record_action_end_st(&mut app.ops, mid, title, ok);
}

fn record_action_end_st(st: &mut OpsState, mid: &str, title: &str, ok: bool) {
    let key = action_key(mid, title);
    // 只在确实登记过（Running）时落定：避免别的入口误写
    if let Some(r) = st.action_runs.get_mut(&key) {
        *r = ActionRun {
            status: if ok { ActionStatus::Ok } else { ActionStatus::Failed },
        };
    }
}

pub(crate) fn action_state(app: &App, mid: &str, title: &str) -> Option<ActionStatus> {
    action_state_in(&app.ops, mid, title)
}

fn action_state_in(state: &OpsState, mid: &str, title: &str) -> Option<ActionStatus> {
    state.action_runs.get(&action_key(mid, title)).map(|r| r.status)
}

// ---------- 通用启动器 ----------

/// 在机器上跑一条运维命令（走 sudo 包装与预喂密码，同 launch_step 的约定）
pub fn run_ops_cmd(app: &mut App, machine_id: &str, title: &str, inner: &str, tag: &str, timeout_secs: u64) {
    run_ops_cmd_uploads(app, machine_id, title, inner, tag, timeout_secs, vec![]);
}

/// run_ops_cmd 的带上传版本（如需先把内嵌脚本传到远端再执行）
pub fn run_ops_cmd_uploads(
    app: &mut App,
    machine_id: &str,
    title: &str,
    inner: &str,
    tag: &str,
    timeout_secs: u64,
    uploads: Vec<(String, Vec<u8>)>,
) {
    let Some(m) = app.state.machine(machine_id).cloned() else { return };
    // 非 root 登录走 sudo -S，密码为空（未勾"记住密码"重启即丢）时 sudo 静默失败，
    // 表现为"无输出 exit=1"——提前拦截给出明确指引（与 launch_step 同款守卫）
    if !m.root_login()
        && matches!(&m.auth, crate::model::AuthMethod::Password { password } if password.is_empty())
    {
        app.toast(format!(
            "机器「{}」没有保存密码：未勾选「记住密码」时重启后密码不保留，请编辑机器重新输入",
            m.name
        ));
        return;
    }
    let use_sudo = !m.root_login();
    let inner = format!("export no_proxy='{np}' NO_PROXY='{np}'; {inner}", np = OPS_NO_PROXY);
    // bash -c 整体提权（wrap_final 是 sudo 直跑单命令，多段命令会权限分裂：
    // 第一段 sudo、分号后的段落裸跑为登录用户）
    let cmd = if use_sudo {
        format!("sudo -S -p '' -E bash -c {}", crate::util::shell_quote(&inner))
    } else {
        inner.clone()
    };
    let mut stdin_data = String::new();
    if use_sudo {
        if let Some(pw) = m.login_password() {
            if !pw.is_empty() {
                stdin_data.push_str(pw);
                stdin_data.push('\n');
            }
        }
    }
    let req = crate::ssh::ExecRequest {
        command: cmd,
        stdin_data,
        pty: false,
        timeout: std::time::Duration::from_secs(timeout_secs.max(15)),
        no_output_watchdog: None,
        cancel: None,
    };
    // 日志视图自动跟随：切到目标机器页签，输出落哪里就看到哪里
    app.log_view_machine = Some(machine_id.to_string());
    app.spawn_raw(m, title.to_string(), tag.to_string(), req, uploads);
}

/// K8s管理页：上传 k8s-ops.sh 后执行指定子命令（status / smoke-test 等）
fn run_k8sops_action(
    app: &mut App,
    machine_id: &str,
    action: &str,
    title: &str,
    tag: &str,
    timeout_secs: u64,
) {
    let script = crate::scripts::ScriptName::K8sOps;
    let uploads = vec![(
        script.file_name().to_string(),
        script.content().as_bytes().to_vec(),
    )];
    // 远端路径不在 GUI 侧预算（home_cache 重启即空，且 sudo 的 always_set_home 会
    // 把执行时 $HOME 改写成 /root）——改在远端执行时动态解析：sudo 注入的
    // SUDO_USER 做 ~ 展开 = 登录用户家目录（root 直登场景回退 $HOME），确定正确
    let inner = format!(
        "H=$(eval echo ~\"$SUDO_USER\" 2>/dev/null || echo \"$HOME\"); \
         bash \"$H/.config/linux-setup-gui/{}\" {}",
        script.file_name(),
        action
    );
    run_ops_cmd_uploads(app, machine_id, title, &inner, tag, timeout_secs, uploads);
}

/// 运维台虚拟机缓存：上传 kvm-setup.sh 后执行子命令（cache-list / cache-delete）
fn run_vm_cache_cmd(
    app: &mut App,
    machine_id: &str,
    args: &str,
    title: &str,
    tag: &str,
) {
    let script = crate::scripts::ScriptName::KvmSetup;
    let uploads = vec![(
        script.file_name().to_string(),
        script.content().as_bytes().to_vec(),
    )];
    // 远端家目录动态解析，不用 home_cache（sudo 下 $HOME 会被强制改成 /root）
    let inner = format!(
        "H=$(eval echo ~\"$SUDO_USER\" 2>/dev/null || echo \"$HOME\"); \
         bash \"$H/.config/linux-setup-gui/{}\" {}",
        script.file_name(),
        args
    );
    run_ops_cmd_uploads(app, machine_id, title, &inner, tag, 600, uploads);
}

/// 运维台端口维护：上传 setup-security.sh 后执行子命令（port add·remove 动作；盘点见 ports_pull）。
/// 远端家目录动态解析，不用 home_cache（sudo 下 $HOME 会被强制改成 /root）——同 run_k8sops_action
fn run_security_cmd(
    app: &mut App,
    machine_id: &str,
    args: &str,
    title: &str,
    tag: &str,
    timeout_secs: u64,
) {
    let script = crate::scripts::ScriptName::SetupSecurity;
    let uploads = vec![(
        script.file_name().to_string(),
        script.content().as_bytes().to_vec(),
    )];
    let inner = format!(
        "H=$(eval echo ~\"$SUDO_USER\" 2>/dev/null || echo \"$HOME\"); \
         bash \"$H/.config/linux-setup-gui/{}\" {}",
        script.file_name(),
        args
    );
    run_ops_cmd_uploads(app, machine_id, title, &inner, tag, timeout_secs, uploads);
}

/// 端口面盘点：比 run_security_cmd 多一个 `---OPS:PORTS---` 标记（handle_ops_finished 按它切段），
/// 结果写入与向导 sec-ports 卡共用的 app.port_audit
fn ports_pull(app: &mut App, machine_id: &str) {
    let script = crate::scripts::ScriptName::SetupSecurity;
    let uploads = vec![(
        script.file_name().to_string(),
        script.content().as_bytes().to_vec(),
    )];
    let inner = format!(
        "H=$(eval echo ~\"$SUDO_USER\" 2>/dev/null || echo \"$HOME\"); \
         echo '---OPS:PORTS---'; \
         bash \"$H/.config/linux-setup-gui/{}\" ports",
        script.file_name()
    );
    run_ops_cmd_uploads(app, machine_id, "端口面盘点", &inner, "ops-ports", 120, uploads);
}

/// 服务清单拉取（一次拉全，两条 systemctl 毫秒级）
fn svc_list_pull(app: &mut App, machine_id: &str) {
    run_ops_cmd(app, machine_id, "服务清单", SVC_LIST_CMD, "ops-svc-list", 60);
}

/// 进程清单拉取（top 200，按 ps_sort 排序）
fn ps_pull(app: &mut App, machine_id: &str) {
    let sort = if app.ops.ps_sort.is_empty() { "%cpu" } else { app.ops.ps_sort.as_str() };
    run_ops_cmd(app, machine_id, "进程列表", &ps_pull_cmd(sort), "ops-ps", 60);
}

/// 单个服务的 systemctl status（展开三角按需拉；rc 已在命令里归零）。
/// 动态 tag 带服务名，handle_ops_finished 按前缀回填 svc_detail
fn svc_status_fetch(app: &mut App, machine_id: &str, unit: &str) {
    run_ops_cmd(
        app,
        machine_id,
        &format!("服务状态 {}", unit),
        &svc_status_cmd(unit),
        &format!("ops-svc-status:{}", unit),
        60,
    );
}

/// K8s管理页：只读测试当前集群环境（k8s-ops.sh status：节点/Pod/kubelet/etcd/证书）
pub fn run_k8sops_env_test(app: &mut App, machine_id: &str) {
    run_k8sops_action(app, machine_id, "status", "测试当前环境", "ops-env-test", 120);
}

/// K8s管理页：一键集群冒烟测试（上传 k8s-ops.sh 后执行 smoke-test 子命令，
/// 脚本侧自动创建/清理测试资源，验证 调度 / Service / DNS）
pub fn run_k8sops_smoke(app: &mut App, machine_id: &str) {
    // 脚本侧默认最多等 180s（就绪即返回，镜像/调度硬错误早退），留足预热与 DNS 阶段的余量
    run_k8sops_action(app, machine_id, "smoke-test", "K8s 冒烟测试", "ops-smoke-test", 420);
}

// ---------- 渲染 ----------

fn record_adhoc_history(app: &mut App, cmd: &str) {
    app.history.adhoc_push(cmd);
}

pub(crate) fn render(app: &mut App, ui: &mut egui::Ui) {
    if app.ops.sub.is_none() {
        app.ops.sub = Some(OpsSub::Adhoc);
    }
    // 采集完成的文件 → 保存对话框
    if let Some((hint, data)) = app.ops.files_pulled.take() {
        if let Some(path) = rfd::FileDialog::new().set_file_name(&hint).save_file() {
            match std::fs::write(&path, &data) {
                Ok(_) => {
                    app.toast(format!("已保存 {}（{}）", path.display(), human_size(data.len())));
                }
                Err(e) => app.toast(format!("保存失败: {e}")),
            }
        }
    }
    ui.horizontal(|ui| {
        let subs = [
            (OpsSub::Adhoc, "命令台"),
            (OpsSub::Syspeek, "系统速查"),
            (OpsSub::SysSvc, "服务 / 进程"),
            (OpsSub::Charts, "实时图表"),
            (OpsSub::K8s, "K8s 运维"),
            (OpsSub::Docker, "Docker 运维"),
            (OpsSub::Ports, "端口维护"),
            (OpsSub::Registry, "私服运维"),
            (OpsSub::Maint, "集群维护"),
            (OpsSub::VmCache, "虚拟机缓存"),
            (OpsSub::Files, "文件分发/采集"),
            (OpsSub::Patrol, "定时巡检"),
        ];
        let cur = app.ops.sub.unwrap();
        for (s, label) in subs {
            if ui.selectable_label(cur == s, egui::RichText::new(label).size(15.0)).clicked() {
                app.ops.sub = Some(s);
            }
        }
    });
    ui.separator();
    // 最近动作不再单独展示状态条：按钮旁的 ✓/✗/⟳ 徽标负责即时反馈，
    // 完整执行记录（何时/哪台/结果/日志）在「任务历史」页
    match app.ops.sub.unwrap() {
        OpsSub::Adhoc => render_adhoc(app, ui),
        OpsSub::Syspeek => render_syspeek(app, ui),
        OpsSub::SysSvc => render_sys_svc(app, ui),
        OpsSub::Charts => render_charts(app, ui),
        OpsSub::K8s => render_k8s(app, ui),
        OpsSub::Docker => render_docker(app, ui),
        OpsSub::Ports => render_ports(app, ui),
        OpsSub::Registry => render_registry(app, ui),
        OpsSub::Maint => render_maint(app, ui),
        OpsSub::VmCache => render_vm_cache(app, ui),
        OpsSub::Files => render_files(app, ui),
        OpsSub::Patrol => render_patrol(app, ui),
    }

    // Pod 日志查看窗：CentralPanel+底栏让内容占满整窗（不再出现大块空白）；
    // 渲染与底部日志面板同款——等宽 + ANSI 脚本色（容器日志里的彩色输出原样还原）
    if let Some((title, body)) = app.ops.k8s_logs_view.clone() {
        let mut open = true;
        egui::Window::new(title)
            .open(&mut open)
            .resizable(true)
            .default_width(860.0)
            .default_height(520.0)
            .min_width(480.0)
            .min_height(300.0)
            .show(ui.ctx(), |ui| {
                // egui 0.38：TopBottomPanel 并入 Panel；show_inside 改名 show（传父 ui）
                egui::Panel::bottom("pod_log_close_row").show(ui, |ui| {
                    // right_to_left：先声明的靠右，所以视觉顺序是「复制」「关闭」
                    ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                        if ui.button("关闭").clicked() {
                            app.ops.k8s_logs_view = None;
                        }
                        if ui.button("复制").on_hover_text("复制全部日志到剪贴板").clicked() {
                            ui.ctx().copy_text(body.clone());
                            app.toast("已复制 Pod 日志");
                        }
                    });
                });
                egui::CentralPanel::default().show(ui, |ui| {
                    egui::ScrollArea::vertical()
                        .auto_shrink([false, false])
                        .show(ui, |ui| {
                            let wrap_width = ui.available_width().max(200.0);
                            if body.trim().is_empty() {
                                ui.label(egui::RichText::new("（无日志输出）").weak());
                                return;
                            }
                            for line in body.lines() {
                                if line.contains('\x1b') {
                                    ui.label(crate::util::ansi_layout_job(
                                        line,
                                        wrap_width,
                                        egui::Color32::from_rgb(210, 210, 210),
                                        crate::ui::logs::LOG_FONT_SIZE,
                                    ));
                                } else {
                                    ui.label(
                                        egui::RichText::new(line)
                                            .monospace()
                                            .color(egui::Color32::from_rgb(210, 210, 210))
                                            .size(crate::ui::logs::LOG_FONT_SIZE),
                                    );
                                }
                            }
                        });
                });
            });
        if !open {
            app.ops.k8s_logs_view = None;
        }
    }
}

// ---- 命令台 ----

fn render_adhoc(app: &mut App, ui: &mut egui::Ui) {
    ui.heading("Ad-hoc 命令台");
    ui.label(egui::RichText::new("对单台机器或勾选的一批机器并行执行任意命令；输出进底部日志面板").weak());
    ui.separator();

    if app.ops.adhoc_sel.is_empty() {
        app.ops.adhoc_sel = app.selected.clone().unwrap_or_default();
    }
    ui.horizontal(|ui| {
        ui.label("单机：");
        machine_combo(ui, "adhoc_machine", &app.state.machines, &mut app.ops.adhoc_sel);
        ui.separator();
        ui.label("批量：");
        if ui
            .button("选择机器…")
            .on_hover_text("树形勾选（层级 = 跳板链，重名机器看 IP 区分）")
            .clicked()
        {
            app.ops.adhoc_pick_open = true;
        }
        if ui.button("全选").clicked() {
            for m in &app.state.machines {
                app.ops.adhoc_batch.insert(m.id.clone());
            }
        }
        if ui.button("清空").clicked() {
            app.ops.adhoc_batch.clear();
        }
        ui.label(format!("已勾 {} 台", app.ops.adhoc_batch.len()));
    });

    // ---- 批量选择树形弹窗：勾选即进批量清单（勾选状态实时生效） ----
    if app.ops.adhoc_pick_open {
        let machines: Vec<crate::model::Machine> = app.state.machines.clone();
        let parents = crate::ui::machine_combo::machine_parents(&machines);
        let mut open = app.ops.adhoc_pick_open;
        let mut close = false; // 闭包内不直接改 open（借用冲突），经 close 中转
        egui::Window::new("批量选择机器（树形）")
            .open(&mut open)
            .default_width(460.0)
            .show(ui, |ui| {
                ui.label(
                    egui::RichText::new(
                        "层级 = 跳板链（VM 挂在宿主机之下，深链机器自动提到顶层保证可选）；\
                         重名机器看 IP 区分。勾选即加入批量清单，取消勾选即移出",
                    )
                    .weak()
                    .small(),
                );
                egui::ScrollArea::vertical()
                    .id_salt("adhoc_pick_tree")
                    .max_height(360.0)
                    .show(ui, |ui| {
                        crate::ui::machine_combo::pick_tree(
                            ui,
                            None,
                            1,
                            &machines,
                            &parents,
                            &mut app.ops.adhoc_batch,
                            &|m: &crate::model::Machine| {
                                format!("（{}·{}）", m.host, m.role.label())
                            },
                        );
                    });
                ui.separator();
                ui.horizontal(|ui| {
                    ui.label(format!("已勾 {} 台", app.ops.adhoc_batch.len()));
                    if ui.button("全选").clicked() {
                        for m in &machines {
                            app.ops.adhoc_batch.insert(m.id.clone());
                        }
                    }
                    if ui.button("清空").clicked() {
                        app.ops.adhoc_batch.clear();
                    }
                    if ui.button("关闭").clicked() {
                        close = true;
                    }
                });
            });
        if close {
            open = false;
        }
        app.ops.adhoc_pick_open = open;
    }

    ui.add_space(4.0);
    ui.label("命令：");
    let mut cmd = app.ops.adhoc_cmd.clone();
    ui.add(
        egui::TextEdit::multiline(&mut cmd)
            .code_editor()
            .desired_rows(3)
            .desired_width(820.0),
    );
    app.ops.adhoc_cmd = cmd;
    ui.horizontal(|ui| {
        ui.checkbox(&mut app.ops.adhoc_sudo, "sudo 执行（非 root 登录时）");
        ui.separator();
        ui.checkbox(&mut app.ops.adhoc_allow_write, "允许写命令")
            .on_hover_text("默认关闭 = 只读白名单：白名单外的命令被拦下。\n\
                打开后放行写命令（高危命令仍要求单机 + 确认框）");
        ui.separator();
        ui.label("超时(秒)");
        ui.add(egui::DragValue::new(&mut app.ops.adhoc_timeout_secs).range(15..=86400).speed(0.5));
        let run_enabled = !app.ops.adhoc_cmd.trim().is_empty();
        let inner_now = app.ops.adhoc_cmd.trim().to_string();
        let class = crate::adhoc_guard::classify(&inner_now);
        // 单机执行：高危走确认框（RunRawCmd 确认后原样执行）；其余按分级放行/拦截
        if ui
            .add_enabled(run_enabled, egui::Button::new(egui::RichText::new("在单机执行").strong()))
            .clicked()
        {
            let mid = app.ops.adhoc_sel.clone();
            record_adhoc_history(app, &inner_now);
            match class {
                crate::adhoc_guard::AdhocClass::ReadOnly | crate::adhoc_guard::AdhocClass::Write => {
                    if class == crate::adhoc_guard::AdhocClass::Write && !app.ops.adhoc_allow_write {
                        app.toast("命令不在只读白名单内：勾选「允许写命令」后可执行");
                    } else {
                        run_ops_cmd(app, &mid, "Ad-hoc 命令", &inner_now, "adhoc", app.ops.adhoc_timeout_secs);
                    }
                }
                crate::adhoc_guard::AdhocClass::Dangerous => {
                    app.confirm = Some(crate::app::ConfirmDialog {
                        title: "高危命令确认".into(),
                        body: format!("该命令被判定为高危（重启/清盘/销毁类），仅在单机上执行：\n{inner_now}"),
                        yes_label: "确认执行".into(),
                        gate: Some(crate::app::ConfirmGate::MachinePassword(mid.clone())),
                        gate_input: String::new(),
                        action: crate::app::ConfirmAction::RunRawCmd {
                            machine_id: mid,
                            title: "Ad-hoc 命令（高危）".into(),
                            command: inner_now.clone(),
                            tag: "adhoc".into(),
                        },
                    });
                }
            }
        }
        let batch_n = app.ops.adhoc_batch.len();
        if ui
            .add_enabled(
                run_enabled && batch_n > 0,
                egui::Button::new(egui::RichText::new(format!("并行执行 ({batch_n})")).strong()),
            )
            .clicked()
        {
            let ids: Vec<String> = app.ops.adhoc_batch.iter().cloned().collect();
            record_adhoc_history(app, &inner_now);
            // S3：高危命令强制串行——批量（并行多台）一律拒绝，不论开关
            if class == crate::adhoc_guard::AdhocClass::Dangerous {
                app.toast("高危命令不允许批量并行下发：改在单机执行（会先弹确认框）");
            } else if class == crate::adhoc_guard::AdhocClass::Write && !app.ops.adhoc_allow_write {
                app.toast("命令不在只读白名单内：勾选「允许写命令」后可执行");
            } else {
                for id in ids {
                    run_ops_cmd(app, &id, "Ad-hoc 批量", &inner_now, "adhoc", app.ops.adhoc_timeout_secs);
                }
            }
        }
        // 分级提示：让操作员在下发前知道这条命令会被怎么对待
        match class {
            crate::adhoc_guard::AdhocClass::ReadOnly => ui
                .label(egui::RichText::new("只读（白名单内）").color(egui::Color32::from_rgb(120, 200, 120)).small()),
            crate::adhoc_guard::AdhocClass::Write => ui.label(
                egui::RichText::new(if app.ops.adhoc_allow_write {
                    "写命令（已允许）"
                } else {
                    "写命令（默认拦截：勾选「允许写命令」可放行）"
                })
                .color(egui::Color32::from_rgb(230, 200, 120))
                .small(),
            ),
            crate::adhoc_guard::AdhocClass::Dangerous => ui
                .label(egui::RichText::new("高危：仅限单机执行 + 确认框；禁止批量并行").color(egui::Color32::from_rgb(235, 130, 130)).small()),
        };
        // 常用诊断（帮开发看问题的快捷填入）
        const DIAG: &[(&str, &str)] = &[
            ("磁盘/内存/负载 一览", "df -h; echo; free -h; echo; uptime"),
            ("CPU 占用 Top", "top -bn1 | head -20"),
            ("日志目录占用 Top", "du -sh /var/log/* 2>/dev/null | sort -rh | head -10"),
            ("最近系统报错", "journalctl -p err -n 50 --no-pager"),
            ("端口监听", "ss -tlnp"),
            ("TCP 连接状态分布", "ss -s; echo; ss -H -tan 2>/dev/null | awk '{print $1}' | sort | uniq -c | sort -rn"),
            ("失败的服务", "systemctl --failed"),
            ("内核消息", "dmesg -T | tail -30"),
            ("谁在吃磁盘", "du -h --max-depth=2 / 2>/dev/null | sort -rh | head -20"),
            ("Inode 占用", "df -i"),
            ("被删仍占用的文件", "ls -l /proc/[0-9]*/fd 2>/dev/null | grep -F '(deleted)' | head -20"),
        ];
        egui::ComboBox::from_id_salt("adhoc_diag")
            .selected_text("常用诊断")
            .show_ui(ui, |ui| {
                for (label, cmd) in DIAG {
                    if ui.selectable_label(false, *label).clicked() {
                        app.ops.adhoc_cmd = cmd.to_string();
                    }
                }
            });
    });
    ui.separator();
    ui.label(egui::RichText::new("提示：输出在底部日志面板（按机器分页）；危险命令请先在单机验证").weak());

    // ---- 历史命令（填充页面下方空区；点击填入命令框） ----
    ui.separator();
    ui.horizontal(|ui| {
        ui.heading("历史命令");
        if !app.history.adhoc_list(1).is_empty()
            && ui
                .small_button("清理历史")
                .on_hover_text("移除所有已保存的历史命令并刷新下方列表")
                .clicked()
        {
            app.history.adhoc_clear();
        }
    });
    ui.label(
        egui::RichText::new("点击填入命令框；执行过的命令自动记录（最近 20 条，跨重启保留）").weak().small(),
    );
    egui::ScrollArea::vertical()
        .id_salt("adhoc_history_list")
        .auto_shrink([false, true])
        .show(ui, |ui| {
            let hist = app.history.adhoc_list(20);
            if hist.is_empty() {
                ui.label(egui::RichText::new("（暂无历史；执行过的命令会记在这里）").weak());
                return;
            }
            let mut remove: Option<usize> = None;
            for (i, h) in hist.iter().enumerate() {
                let one_line: String = h.replace('\n', " ⏎ ").chars().take(140).collect();
                let active = app.ops.adhoc_cmd.trim() == *h;
                ui.horizontal(|ui| {
                    if ui
                        .selectable_label(active, egui::RichText::new(one_line).monospace())
                        .on_hover_text(h.as_str())
                        .clicked()
                    {
                        app.ops.adhoc_cmd = h.clone();
                    }
                    if ui
                        .small_button("×")
                        .on_hover_text("删除这条历史")
                        .clicked()
                    {
                        remove = Some(i);
                    }
                });
            }
            if let Some(i) = remove {
                app.history.adhoc_remove(&hist[i]);
            }
        });
}

// ---- K8s ----

fn k8s_machine_sel(app: &mut App) -> String {
    if app.ops.k8s_sel.is_empty() {
        // 默认选控制面
        if let Some(cp) = app.state.machines.iter().find(|m| m.role == crate::model::Role::ControlPlane) {
            app.ops.k8s_sel = cp.id.clone();
        } else if let Some(first) = app.state.machines.first() {
            app.ops.k8s_sel = first.id.clone();
        }
    }
    app.ops.k8s_sel.clone()
}

fn k8s_pull(app: &mut App, mid: &str, what: &str) {
    let Some(cmd) = k8s_pull_cmd(what) else { return };
    app.ops.k8s_loading.insert(format!("{mid}:{what}"));
    run_ops_cmd(app, mid, &format!("K8s 拉取 {what}"), &cmd, &format!("ops-k8s-{what}"), 120);
}

/// 资源区块标题：名字（数量）+ 右侧「刷新」按钮（拉取中置灰）。
/// 展开时区块里没有数据给一句弱提示，避免“按了开关却什么都没有”的困惑
fn k8s_section_header(app: &mut App, ui: &mut egui::Ui, mid: &str, what: &str, title: &str, count: usize) {
    k8s_section_header_with(app, ui, mid, what, title, count, |_| {});
}

/// 区块标题行：标题 + 刷新 + 可选的同行控件（如 Pods 的节点过滤下拉）
fn k8s_section_header_with(
    app: &mut App,
    ui: &mut egui::Ui,
    mid: &str,
    what: &str,
    title: &str,
    count: usize,
    extra: impl FnOnce(&mut egui::Ui),
) {
    let loading = app.ops.k8s_loading.contains(&format!("{mid}:{what}"));
    ui.horizontal(|ui| {
        ui.heading(format!("{title}（{count}）"));
        if ui
            .add_enabled(!loading, egui::Button::new("刷新").small())
            .on_hover_text("重新拉取这一区数据")
            .clicked()
        {
            k8s_pull(app, mid, what);
        }
        if loading {
            ui.label(egui::RichText::new("拉取中…").weak());
        }
        extra(ui);
    });
}

fn k8s_action(app: &mut App, mid: &str, title: &str, cmd: &str, confirm: Option<(String, String)>) {
    k8s_action_tagged(app, mid, title, cmd, "ops-act", confirm);
}

/// 同 k8s_action，但指定完成分发 tag（如 registry 删 tag 用 "ops-reg-del" 触发自动刷新）
fn k8s_action_tagged(
    app: &mut App,
    mid: &str,
    title: &str,
    cmd: &str,
    tag: &str,
    confirm: Option<(String, String)>,
) {
    match confirm {
        None => run_ops_cmd(app, mid, title, cmd, tag, 120),
        Some((dtitle, body)) => {
            app.confirm = Some(crate::app::ConfirmDialog {
                title: dtitle,
                body,
                yes_label: "确认执行".into(),
                action: crate::app::ConfirmAction::RunRawCmd {
                    machine_id: mid.to_string(),
                    title: title.to_string(),
                    command: cmd.to_string(),
                    tag: tag.to_string(),
                },
                gate: None,
                gate_input: String::new(),
            });
        }
    }
}

/// 集群里的执行机：控制面在前（角色优先，同角色按名字排）；没有成员 → None。
/// 语义与 k8s_mgmt 的 members_ordered 一致（流水线/节点状态都落在控制面上）。
fn k8s_cluster_cp(machines: &[crate::model::Machine], cluster_id: &str) -> Option<String> {
    let mut ms: Vec<&crate::model::Machine> = machines
        .iter()
        .filter(|m| m.cluster_id.as_deref() == Some(cluster_id))
        .collect();
    ms.sort_by(|a, b| {
        let ka = (a.role != crate::model::Role::ControlPlane, a.name.to_lowercase());
        let kb = (b.role != crate::model::Role::ControlPlane, b.name.to_lowercase());
        ka.cmp(&kb)
    });
    ms.first().map(|m| m.id.clone())
}

/// K8s 运维页的目标选择：有集群定义时用集群下拉（执行机 = 集群里第一台控制面）；
/// 还没建过集群才退回原来的机器下拉。返回执行机 id。
fn k8s_target_machine(app: &mut App, ui: &mut egui::Ui) -> Option<String> {
    if app.state.clusters.is_empty() {
        ui.label("控制面机器：");
        let _sel = k8s_machine_sel(app);
        machine_combo(ui, "k8s_panel_machine", &app.state.machines, &mut app.ops.k8s_sel);
        return if app.ops.k8s_sel.is_empty() { None } else { Some(app.ops.k8s_sel.clone()) };
    }
    // 未选过/选中的集群已删除 → 默认挑第一个含控制面的集群
    let has_cp = |c: &crate::model::Cluster| k8s_cluster_cp(&app.state.machines, &c.id).is_some();
    if app.state.clusters.iter().all(|c| c.id != app.ops.k8s_cluster) {
        app.ops.k8s_cluster = app
            .state
            .clusters
            .iter()
            .find(|c| has_cp(c))
            .map(|c| c.id.clone())
            .unwrap_or_default();
    }
    let sel = app.ops.k8s_cluster.clone();
    let name = app
        .state
        .clusters
        .iter()
        .find(|c| c.id == sel)
        .map(|c| c.name.clone())
        .unwrap_or_default();
    ui.label("集群：");
    egui::ComboBox::from_id_salt("k8s_panel_cluster")
        .selected_text(if name.is_empty() { "（无集群）".into() } else { name })
        .show_ui(ui, |ui| {
            for c in &app.state.clusters {
                ui.selectable_value(&mut app.ops.k8s_cluster, c.id.clone(), c.name.as_str());
            }
        });
    k8s_cluster_cp(&app.state.machines, &sel)
}

fn render_k8s(app: &mut App, ui: &mut egui::Ui) {
    let mut mid = String::new();
    let mut has_target = false;
    ui.horizontal(|ui| {
        ui.heading("K8s 运维");
        let m = k8s_target_machine(app, ui);
        has_target = m.is_some();
        mid = m.unwrap_or_default();
        // 资源开关：按下显示对应区块（按钮内打勾），再按收起；首次展开没有数据时自动拉取
        for (what, label) in
            [("nodes", "节点"), ("pods", "Pods"), ("svc", "Services"), ("deploy", "Deployments"), ("events", "Events")]
        {
            let loading = app.ops.k8s_loading.contains(&format!("{mid}:{what}"));
            let shown = app.ops.k8s_shown.contains(what);
            let btn = if loading {
                egui::Button::new("拉取中…")
            } else if shown {
                egui::Button::new(format!("{label} ✓"))
            } else {
                egui::Button::new(label)
            };
            if ui
                .add_enabled(!loading && has_target, btn)
                .on_hover_text(if shown { "再按一次收起这一区" } else { "按下显示这一区（无数据会自动拉取）" })
                .clicked()
            {
                if shown {
                    app.ops.k8s_shown.remove(what);
                } else {
                    app.ops.k8s_shown.insert(what.to_string());
                    // 首次展开：该区块还没有数据就自动拉一次（已有数据不重拉，用区块内「刷新」）
                    let empty = app
                        .ops
                        .k8s_data
                        .get(&mid)
                        .map(|d| match what {
                            "nodes" => d.nodes.is_empty(),
                            "pods" => d.pods.is_empty(),
                            "svc" => d.svcs.is_empty(),
                            "deploy" => d.deploys.is_empty(),
                            "events" => d.events.is_empty(),
                            _ => true,
                        })
                        .unwrap_or(true);
                    if empty {
                        k8s_pull(app, &mid, what);
                    }
                }
            }
        }
        if ui
            .small_button("kubelet 日志")
            .on_hover_text("journalctl -u kubelet -n 200：kubelet 服务日志（输出进底部日志面板）")
            .clicked()
        {
            run_ops_cmd(
                app, &mid,
                "服务日志 kubelet",
                "journalctl -u \"kubelet\" -n 200 --no-pager",
                "ops-kubelet-logs",
                60,
            );
        }
    });
    ui.label(egui::RichText::new("需要机器上有 kubectl（控制面默认有）；写操作会先弹确认").weak());
    ui.separator();

    let Some(data) = app.ops.k8s_data.get(&mid).cloned() else {
        ui.label(egui::RichText::new("（按上面的开关拉取并显示数据）").weak());
        return;
    };

    // Deployments
    if app.ops.k8s_shown.contains("deploy") {
        k8s_section_header(app, ui, &mid, "deploy", "Deployments", data.deploys.len());
        if data.deploys.is_empty() {
            if !app.ops.k8s_loading.contains(&format!("{mid}:deploy")) {
                ui.label(egui::RichText::new("（无数据：点「刷新」拉取）").weak());
            }
            ui.separator();
        } else {
        egui::ScrollArea::vertical().id_salt("k8s_deploys").max_height(130.0).show(ui, |ui| {
            egui::Grid::new(("k8s_dep", mid.as_str())).num_columns(6).spacing([10.0, 3.0]).show(ui, |ui| {
                for h in ["NS", "名称", "副本", "镜像", "scale", "操作"] {
                    ui.label(egui::RichText::new(h).weak());
                }
                ui.end_row();
                for d in &data.deploys {
                    ui.label(d.ns.as_str());
                    ui.label(d.name.as_str());
                    ui.label(d.ready.as_str());
                    ui.label(egui::RichText::new(d.images.as_str()).weak().small());
                    let key = format!("{}/{}", d.ns, d.name);
                    let mut n = *app.ops.k8s_scale_draft.get(&key).unwrap_or(&d.desired);
                    if ui.add(egui::DragValue::new(&mut n).range(0..=999)).changed() {
                        app.ops.k8s_scale_draft.insert(key.clone(), n);
                    }
                    ui.horizontal(|ui| {
                        let target = *app.ops.k8s_scale_draft.get(&key).unwrap_or(&d.desired);
                        if target != d.desired
                            && ui.small_button(format!("scale→{n}")).clicked()
                        {
                            let cmd = format!(
                                "kubectl scale deployment/{} --replicas={} -n '{}'",
                                d.name, target, d.ns
                            );
                            k8s_action(app, &mid, &format!("scale {key} → {target}"), &cmd, None);
                        }
                        if ui.small_button("重启").on_hover_text("rollout restart").clicked() {
                            let cmd = format!(
                                "kubectl rollout restart deployment/{} -n '{}'",
                                d.name, d.ns
                            );
                            k8s_action(app, &mid, &format!("重启 {key}"), &cmd, None);
                        }
                    });
                    ui.end_row();
                }
            });
        });
        ui.separator();
        }
    }

    // Pods
    if app.ops.k8s_shown.contains("pods") {
        // 节点过滤下拉（全部 = 不限）与「Pods(x) 刷新」同一行
        let mut node_opts: Vec<String> = data.pods.iter().map(|p| p.node.clone()).collect();
        node_opts.extend(data.nodes.iter().map(|n| n.name.clone()));
        node_opts.retain(|n| !n.is_empty());
        node_opts.sort();
        node_opts.dedup();
        let mut pod_node = app.ops.k8s_pod_node.clone();
        k8s_section_header_with(app, ui, &mid, "pods", "Pods", data.pods.len(), |ui| {
            ui.label("节点：");
            egui::ComboBox::from_id_salt(("k8s_pod_node", mid.as_str()))
                .selected_text(if pod_node.is_empty() {
                    "全部".to_string()
                } else {
                    pod_node.clone()
                })
                .show_ui(ui, |ui| {
                    ui.selectable_value(&mut pod_node, String::new(), "全部");
                    for n in &node_opts {
                        ui.selectable_value(&mut pod_node, n.clone(), n.as_str());
                    }
                });
        });
        app.ops.k8s_pod_node = pod_node;
        if data.pods.is_empty() {
            if !app.ops.k8s_loading.contains(&format!("{mid}:pods")) {
                ui.label(egui::RichText::new("（无数据：点「刷新」拉取）").weak());
            }
            ui.separator();
        } else {
        let pods: Vec<_> = data
            .pods
            .iter()
            .filter(|p| app.ops.k8s_pod_node.is_empty() || p.node == app.ops.k8s_pod_node)
            .collect();
        if pods.is_empty() {
            ui.label(egui::RichText::new("（该节点下没有 Pod）").weak());
        } else {
        // TableBuilder：表头冻结，正文滚动时 NS/名称/状态… 一直可见。
        // 操作列按钮统一放 horizontal 布局：当前与以后新增多少个按钮都不换行，
        // 列宽给足最小宽度避免按钮被挤到列外
        egui_extras::TableBuilder::new(ui)
            .id_salt(("k8s_pods", mid.as_str()))
            .vscroll(true)
            .max_scroll_height(220.0)
            .column(egui_extras::Column::auto().at_least(70.0)) // NS
            .column(
                egui_extras::Column::auto()
                    .at_least(240.0)
                    .resizable(true)
                    .range(150.0..=600.0)
                    .clip(true), // 名称
            )
            .column(egui_extras::Column::auto().at_least(90.0)) // 状态
            .column(egui_extras::Column::auto().at_least(60.0)) // 就绪
            .column(egui_extras::Column::auto().at_least(55.0)) // 重启
            .column(egui_extras::Column::auto().at_least(170.0)) // 节点
            .column(egui_extras::Column::auto().at_least(220.0)) // 操作（按钮横排不换行）
            .header(20.0, |mut h| {
                for t in ["NS", "名称", "状态", "就绪", "重启", "节点", "操作"] {
                    h.col(|ui| {
                        ui.label(egui::RichText::new(t).weak());
                    });
                }
            })
            .body(|mut body| {
                for p in &pods {
                    body.row(26.0, |mut row| {
                        row.col(|ui| {
                            ui.label(p.ns.as_str());
                        });
                        row.col(|ui| {
                            ui.label(p.name.as_str());
                        });
                        row.col(|ui| {
                            let color = match p.status.as_str() {
                                "Running" => egui::Color32::from_rgb(70, 180, 100),
                                "Succeeded" | "Completed" => egui::Color32::GRAY,
                                _ => egui::Color32::from_rgb(230, 130, 60),
                            };
                            ui.label(egui::RichText::new(p.status.as_str()).color(color));
                        });
                        row.col(|ui| {
                            ui.label(p.ready.as_str());
                        });
                        row.col(|ui| {
                            if p.restarts > 0 {
                                ui.label(egui::RichText::new(p.restarts.to_string())
                                    .color(egui::Color32::from_rgb(230, 170, 60)));
                            } else {
                                ui.label("0");
                            }
                        });
                        row.col(|ui| {
                            ui.label(egui::RichText::new(p.node.as_str()).weak());
                        });
                        row.col(|ui| {
                            ui.horizontal(|ui| {
                                if ui.small_button("日志").clicked() {
                                    let cmd = k8s_logs_cmd(&p.ns, &p.name);
                                    run_ops_cmd(app, &mid, &format!("日志 {}", p.name), &cmd, "ops-pod-logs", 60);
                                }
                                if ui
                                    .small_button("重建")
                                    .on_hover_text("删除 Pod；受 Deployment/daemonset 管控时自动重建")
                                    .clicked()
                                {
                                    let cmd = format!("kubectl delete pod '{}' -n '{}'", p.name, p.ns);
                                    k8s_action(
                                        app,
                                        &mid,
                                        &format!("重建 Pod {}", p.name),
                                        &cmd,
                                        Some((
                                            format!("重建 Pod {}", p.name),
                                            format!("删除 Pod {}/{}（受控的会自动重建）。确认？", p.ns, p.name),
                                        )),
                                    );
                                }
                            });
                        });
                    });
                }
            });
        }
        ui.separator();
        }
    }

    // Nodes
    if app.ops.k8s_shown.contains("nodes") {
        k8s_section_header(app, ui, &mid, "nodes", "节点", data.nodes.len());
        if data.nodes.is_empty() {
            if !app.ops.k8s_loading.contains(&format!("{mid}:nodes")) {
                ui.label(egui::RichText::new("（无数据：点「刷新」拉取）").weak());
            }
            ui.separator();
        } else {
        egui::Grid::new(("k8s_nodes", mid.as_str())).num_columns(6).spacing([10.0, 3.0]).show(ui, |ui| {
            for h in ["名称", "就绪", "版本", "IP", "", ""] {
                ui.label(egui::RichText::new(h).weak());
            }
            ui.end_row();
            for n in &data.nodes {
                ui.label(n.name.as_str());
                ui.label(
                    egui::RichText::new(if n.ready { "Ready" } else { "NotReady" })
                        .color(if n.ready { egui::Color32::from_rgb(70, 180, 100) } else { egui::Color32::from_rgb(230, 90, 90) }),
                );
                ui.label(n.version.as_str());
                ui.label(n.ip.as_str());
                if ui.small_button("cordon").on_hover_text("标记不可调度").clicked() {
                    let cmd = format!("kubectl cordon '{}'", n.name);
                    k8s_action(app, &mid, &format!("cordon {}", n.name), &cmd, None);
                }
                ui.horizontal(|ui| {
                    if ui.small_button("uncordon").clicked() {
                        let cmd = format!("kubectl uncordon '{}'", n.name);
                        k8s_action(app, &mid, &format!("uncordon {}", n.name), &cmd, None);
                    }
                    if ui
                        .small_button("drain")
                        .on_hover_text("驱逐工作负载并标记不可调度（--ignore-daemonsets --delete-emptydir-data）")
                        .clicked()
                    {
                        let cmd = format!(
                            "kubectl drain '{}' --ignore-daemonsets --delete-emptydir-data --force",
                            n.name
                        );
                        k8s_action(
                            app,
                            &mid,
                            &format!("drain {}", n.name),
                            &cmd,
                            Some((
                                format!("drain 节点 {}", n.name),
                                format!("将驱逐 {} 上的全部工作负载（DaemonSet 除外）。确认？", n.name),
                            )),
                        );
                    }
                });
                ui.end_row();
            }
        });
        ui.separator();
        }
    }

    // Services
    if app.ops.k8s_shown.contains("svc") {
        k8s_section_header(app, ui, &mid, "svc", "Services", data.svcs.len());
        if data.svcs.is_empty() {
            if !app.ops.k8s_loading.contains(&format!("{mid}:svc")) {
                ui.label(egui::RichText::new("（无数据：点「刷新」拉取）").weak());
            }
            ui.separator();
        } else {
        egui::ScrollArea::vertical().id_salt("k8s_svc").max_height(140.0).show(ui, |ui| {
            egui::Grid::new(("k8s_svcs", mid.as_str())).num_columns(5).spacing([10.0, 3.0]).show(ui, |ui| {
                for h in ["NS", "名称", "类型", "ClusterIP", "端口"] {
                    ui.label(egui::RichText::new(h).weak());
                }
                ui.end_row();
                for s in &data.svcs {
                    ui.label(s.ns.as_str());
                    ui.label(s.name.as_str());
                    ui.label(s.typ.as_str());
                    ui.label(s.cluster_ip.as_str());
                    ui.label(egui::RichText::new(s.ports.as_str()).small());
                    ui.end_row();
                }
            });
        });
        ui.separator();
        }
    }

    // Events
    if app.ops.k8s_shown.contains("events") {
        k8s_section_header(app, ui, &mid, "events", "Events", data.events.len());
        if data.events.is_empty() {
            if !app.ops.k8s_loading.contains(&format!("{mid}:events")) {
                ui.label(egui::RichText::new("（无数据：点「刷新」拉取）").weak());
            }
        } else {
        egui::ScrollArea::vertical().id_salt("k8s_events").max_height(160.0).show(ui, |ui| {
            egui::Grid::new(("k8s_events", mid.as_str())).num_columns(5).spacing([10.0, 3.0]).show(ui, |ui| {
                for h in ["时间", "对象", "原因", "次数", "消息"] {
                    ui.label(egui::RichText::new(h).weak());
                }
                ui.end_row();
                for e in data.events.iter().take(60) {
                    ui.label(egui::RichText::new(e.last.as_str()).weak().small());
                    ui.label(e.object.as_str());
                    ui.label(e.reason.as_str());
                    ui.label(e.count.as_str());
                    ui.label(egui::RichText::new(e.message.as_str()).small());
                    ui.end_row();
                }
            });
        });
        }
    }
}

// ---- Docker ----

fn render_docker(app: &mut App, ui: &mut egui::Ui) {
    ui.horizontal(|ui| {
        ui.heading("Docker 运维");
        ui.label("机器：");
        if app.ops.docker_sel.is_empty() {
            app.ops.docker_sel = app.selected.clone().unwrap_or_default();
        }
        machine_combo(ui, "docker_panel_machine", &app.state.machines, &mut app.ops.docker_sel);
        let mid = app.ops.docker_sel.clone();
        let loading_ps = app.ops.docker_loading.contains(&format!("{mid}:ps"));
        let loading_img = app.ops.docker_loading.contains(&format!("{mid}:images"));
        if ui.add_enabled(!loading_ps, if loading_ps { egui::Button::new("拉取中…") } else { egui::Button::new("拉取容器") }).clicked() {
            app.ops.docker_loading.insert(format!("{mid}:ps"));
            run_ops_cmd(app, &mid, "Docker 容器列表", DOCKER_PS_CMD, "ops-docker-ps", 60);
        }
        if ui.add_enabled(!loading_img, if loading_img { egui::Button::new("拉取中…") } else { egui::Button::new("拉取镜像") }).clicked() {
            app.ops.docker_loading.insert(format!("{mid}:images"));
            run_ops_cmd(app, &mid, "Docker 镜像列表", DOCKER_IMAGES_CMD, "ops-docker-images", 60);
        }
        let loading_cmp = app.ops.docker_loading.contains(&format!("{mid}:compose"));
        if ui.add_enabled(!loading_cmp, if loading_cmp { egui::Button::new("拉取中…") } else { egui::Button::new("拉取 Compose 项目") })
            .on_hover_text("按容器标签聚合 compose 项目（v1/v2 兼容）；up/down 动作需要 docker compose v2 插件")
            .clicked()
        {
            app.ops.docker_loading.insert(format!("{mid}:compose"));
            run_ops_cmd(app, &mid, "Compose 项目列表", COMPOSE_LS_CMD, "ops-compose-ls", 60);
        }
        if ui
            .small_button("清理 system prune")
            .on_hover_text("docker system prune -f：清理停止容器/悬空镜像/网络（不含卷）")
            .clicked()
        {
            k8s_action(
                app,
                &mid,
                "docker system prune",
                "docker system prune -f 2>&1",
                Some(("清理 Docker".into(), "将删除：已停止容器、悬空镜像、未使用网络（不含数据卷）。确认？".into())),
            );
        }
        if ui
            .small_button("清理镜像")
            .on_hover_text("docker image prune -a -f：删除所有未被容器引用的镜像（谨慎）")
            .clicked()
        {
            k8s_action(
                app,
                &mid,
                "docker image prune -a",
                "docker image prune -a -f 2>&1",
                Some(("清理镜像".into(), "将删除所有未被容器使用的镜像（重新 pull 需要网络）。确认？".into())),
            );
        }
        if ui
            .small_button("docker 服务日志")
            .on_hover_text("journalctl -u docker -n 200：docker daemon 服务日志（原在系统速查，按服务归属移到这里）")
            .clicked()
        {
            run_ops_cmd(
                app, &mid,
                "服务日志 docker",
                "journalctl -u \"docker\" -n 200 --no-pager",
                "ops-docker-logs",
                60,
            );
        }
    });
    ui.separator();

    let mid = app.ops.docker_sel.clone();
    let Some(data) = app.ops.docker_data.get(&mid).cloned() else {
        ui.label(egui::RichText::new("（点「拉取容器」拉取；机器上需有 docker）").weak());
        return;
    };

    if !data.containers.is_empty() {
        ui.heading(format!("容器（{}）", data.containers.len()));
        egui::ScrollArea::vertical().id_salt("docker_ctrs").max_height(320.0).show(ui, |ui| {
            egui::Grid::new(("docker_ctrs", mid.as_str())).num_columns(7).spacing([10.0, 3.0]).show(ui, |ui| {
                for h in ["名称", "状态", "详情", "镜像", "项目", "", ""] {
                    ui.label(egui::RichText::new(h).weak());
                }
                ui.end_row();
                for c in &data.containers {
                    let running = c.state == "running";
                    ui.label(c.name.as_str());
                    ui.label(
                        egui::RichText::new(c.state.as_str()).color(if running {
                            egui::Color32::from_rgb(70, 180, 100)
                        } else {
                            egui::Color32::GRAY
                        }),
                    );
                    ui.label(egui::RichText::new(c.status.as_str()).small());
                    ui.label(egui::RichText::new(c.image.as_str()).weak().small());
                    ui.label(
                        egui::RichText::new(if c.project.is_empty() { "-" } else { c.project.as_str() })
                            .weak()
                            .small(),
                    );
                    ui.horizontal(|ui| {
                        if running {
                            if ui.small_button("停止").on_hover_text("stop").clicked() {
                                run_ops_cmd(app, &mid, &format!("停止 {}", c.name), &format!("docker stop '{}'", c.name), "ops-act", 120);
                            }
                            if ui.small_button("重启").on_hover_text("restart").clicked() {
                                run_ops_cmd(app, &mid, &format!("重启 {}", c.name), &format!("docker restart '{}'", c.name), "ops-act", 120);
                            }
                        } else if ui.small_button("启动").on_hover_text("start").clicked() {
                            run_ops_cmd(app, &mid, &format!("启动 {}", c.name), &format!("docker start '{}'", c.name), "ops-act", 120);
                        }
                        if ui.small_button("日志").on_hover_text("最近 200 行日志").clicked() {
                            run_ops_cmd(app, &mid, &format!("日志 {}", c.name), &format!("docker logs --tail 200 '{}' 2>&1", c.name), "ops-act", 60);
                        }
                    });
                    ui.end_row();
                }
            });
        });
        ui.separator();
    }

    if !data.compose.is_empty() || !data.compose_warn.is_empty() {
        ui.heading(format!("Compose 项目（{}）", data.compose.len()));
        if !data.compose_warn.is_empty() {
            ui.label(
                egui::RichText::new(&data.compose_warn)
                    .color(egui::Color32::from_rgb(210, 160, 40))
                    .small(),
            );
        }
        egui::ScrollArea::vertical().id_salt("docker_compose").max_height(220.0).show(ui, |ui| {
            egui::Grid::new(("docker_compose", mid.as_str())).num_columns(6).spacing([10.0, 3.0]).show(ui, |ui| {
                for h in ["项目", "运行/总数", "容器", "目录", "", ""] {
                    ui.label(egui::RichText::new(h).weak());
                }
                ui.end_row();
                for p in &data.compose {
                    ui.label(p.name.as_str());
                    ui.label(format!("{}/{}", p.running, p.total));
                    let cs = if p.containers.chars().count() > 40 {
                        format!("{}…", p.containers.chars().take(40).collect::<String>())
                    } else {
                        p.containers.clone()
                    };
                    ui.label(egui::RichText::new(cs).weak().small());
                    ui.label(egui::RichText::new(p.workdir.as_str()).weak().small());
                    ui.horizontal(|ui| {
                        let can_up = !p.workdir.is_empty() && !p.config_files.is_empty();
                        if ui
                            .add_enabled(can_up, egui::Button::new("up"))
                            .on_hover_text("cd 目录 && docker compose -f <配置> -p 项目 up -d")
                            .clicked()
                        {
                            let cmd = format!(
                                "cd '{}' && docker compose -f '{}' -p '{}' up -d 2>&1",
                                p.workdir, p.config_files, p.name
                            );
                            run_ops_cmd(app, &mid, &format!("compose up {}", p.name), &cmd, "ops-act", 300);
                        }
                        if ui
                            .small_button("down")
                            .on_hover_text("docker compose -p 项目 down：停止并删除容器与网络（数据卷保留）")
                            .clicked()
                        {
                            k8s_action_tagged(
                                app,
                                &mid,
                                &format!("compose down {}", p.name),
                                &format!("docker compose -p '{}' down 2>&1", p.name),
                                "ops-act",
                                Some((
                                    "Compose down".into(),
                                    format!("将停止并删除项目「{}」的容器与网络（数据卷保留）。确认？", p.name),
                                )),
                            );
                        }
                        if ui
                            .small_button("日志")
                            .on_hover_text("docker compose -p 项目 logs --tail 200")
                            .clicked()
                        {
                            let cmd = format!("docker compose -p '{}' logs --tail 200 2>&1", p.name);
                            run_ops_cmd(app, &mid, &format!("compose logs {}", p.name), &cmd, "ops-act", 60);
                        }
                    });
                    ui.end_row();
                }
            });
        });
        ui.separator();
    }

    if !data.images.is_empty() {
        ui.heading(format!("镜像（{}）", data.images.len()));
        egui::ScrollArea::vertical().id_salt("docker_imgs").max_height(420.0).show(ui, |ui| {
            egui::Grid::new(("docker_imgs", mid.as_str())).num_columns(3).spacing([14.0, 3.0]).show(ui, |ui| {
                for h in ["仓库:标签", "大小", "创建时间"] {
                    ui.label(egui::RichText::new(h).weak());
                }
                ui.end_row();
                for i in &data.images {
                    ui.label(i.repo.as_str());
                    ui.label(i.size.as_str());
                    ui.label(egui::RichText::new(i.created.as_str()).weak());
                    ui.end_row();
                }
            });
        });
    }
}

// ---- 端口维护 ----

fn port_entries<'a>(
    a: &'a crate::steps::builtin::PortAudit,
    kind: &str,
) -> Vec<&'a crate::steps::builtin::PortAuditEntry> {
    a.entries.iter().filter(|e| e.kind == kind).collect()
}

fn render_ports(app: &mut App, ui: &mut egui::Ui) {
    ui.horizontal(|ui| {
        ui.heading("端口维护");
        ui.label("机器：");
        if app.ops.ports_sel.is_empty() {
            app.ops.ports_sel = app.selected.clone().unwrap_or_default();
        }
        machine_combo(ui, "ports_machine", &app.state.machines, &mut app.ops.ports_sel);
        let mid = app.ops.ports_sel.clone();
        let loading = app.ops.ports_loading.contains(&format!("{mid}:pull"));
        if ui
            .add_enabled(
                !loading,
                if loading { egui::Button::new("拉取中…") } else { egui::Button::new("盘点") },
            )
            .on_hover_text("运行 setup-security.sh ports（只读）：本机 LISTEN / DNAT / K8s NodePort / NAT VM")
            .clicked()
        {
            app.ops.ports_loading.insert(format!("{mid}:pull"));
            ports_pull(app, &mid);
        }
    });
    ui.separator();

    let mid = app.ops.ports_sel.clone();

    // ---- 放行 / 撤销（动作区在上常驻可见；盘点数据在下方占满剩余窗口高度） ----
    ui.heading("放行 / 撤销");
    ui.label(
        egui::RichText::new(
            "后端立场同「22 端口限运维网段」：firewalld active 才动 / ufw 未启用不擅自 enable / 都没有提示手工（云安全组/nftables）。\
装机链路默认关 firewalld 的机器上\"放行\"是空操作（端口本就全开）；撤销 = 删除该端口全部来源的放行规则",
        )
        .weak()
        .small(),
    );
    if app.ops.ports_proto.is_empty() {
        app.ops.ports_proto = "tcp".into();
    }
    ui.horizontal(|ui| {
        egui::ComboBox::from_label("动作")
            .selected_text(if app.ops.ports_action_add { "放行 add" } else { "撤销 remove" })
            .width(110.0)
            .show_ui(ui, |ui| {
                ui.selectable_value(&mut app.ops.ports_action_add, true, "放行 add");
                ui.selectable_value(&mut app.ops.ports_action_add, false, "撤销 remove");
            });
        ui.label("端口：");
        ui.add(egui::TextEdit::singleline(&mut app.ops.ports_port).desired_width(90.0).hint_text("如 8080"));
        egui::ComboBox::from_label("协议")
            .selected_text(app.ops.ports_proto.as_str())
            .width(70.0)
            .show_ui(ui, |ui| {
                ui.selectable_value(&mut app.ops.ports_proto, "tcp".to_string(), "tcp");
                ui.selectable_value(&mut app.ops.ports_proto, "udp".to_string(), "udp");
            });
        ui.label("来源 CIDR：");
        ui.add(
            egui::TextEdit::singleline(&mut app.ops.ports_cidr)
                .desired_width(220.0)
                .hint_text("逗号分隔，如 192.168.122.0/24"),
        );
        ui.checkbox(&mut app.ops.ports_any, "全网放行");
    });

    let add = app.ops.ports_action_add;
    let port_v = app.ops.ports_port.trim().to_string();
    let port_ok = port_v.parse::<u32>().map(|n| (1..=65535).contains(&n)).unwrap_or(false);
    let cidr_v = app.ops.ports_cidr.trim().to_string();
    let cidr_ok = cidr_v.is_empty() || cidr_v.chars().all(|c| c.is_ascii_alphanumeric() || "./,".contains(c));
    // XOR：CIDR 与「全网放行」必须二选一（都不给 / 都给都拒绝，脚本侧同样兜底）
    let source_ok = !add || (app.ops.ports_any != cidr_v.is_empty());
    if !port_v.is_empty() && !port_ok {
        ui.label(
            egui::RichText::new("端口必须是 1-65535 的数字")
                .small()
                .color(egui::Color32::from_rgb(220, 90, 90)),
        );
    }
    if add && !source_ok {
        ui.label(
            egui::RichText::new("放行需要「来源 CIDR」或「全网放行」二选一")
                .small()
                .color(egui::Color32::from_rgb(220, 90, 90)),
        );
    }
    let spec = format!("{}/{}", port_v, app.ops.ports_proto);
    let args = if add {
        if app.ops.ports_any {
            format!("port add -y {} --any", spec)
        } else {
            format!("port add -y {} {}", spec, cidr_v)
        }
    } else {
        format!("port remove -y {}", spec)
    };
    ui.label(
        egui::RichText::new(format!("将执行：bash setup-security.sh {}", args))
            .monospace()
            .weak()
            .small(),
    );
    let ready = port_ok && cidr_ok && source_ok && !mid.is_empty();
    if ui
        .add_enabled(ready, egui::Button::new(if add { "放行" } else { "撤销" }))
        .clicked()
    {
        let title = format!("端口{} {}", if add { "放行" } else { "撤销" }, spec);
        run_security_cmd(app, &mid, &args, &title, "ops-port-act", 120);
    }

    // ---- 盘点数据（四段合一个滚动区占满剩余高度；段内不再各自限高） ----
    ui.separator();
    match app.port_audit.get(&mid) {
        None => {
            ui.label(
                egui::RichText::new(
                    "（点「盘点」拉取。VM 映射、NodePort、本地服务全挤在宿主机同一层网络栈——这里看每个对外端口归谁）",
                )
                .weak(),
            );
        }
        Some(a) => {
            // auto_shrink(false)：占满剩余窗口高度（默认收缩模式内容少时只显示一小块）
            egui::ScrollArea::vertical().id_salt("ports_all").auto_shrink([false, false]).show(ui, |ui| {
                let listen = port_entries(a, "listen");
                if !listen.is_empty() {
                    ui.heading(format!("监听 LISTEN（{}）", listen.len()));
                    egui::Grid::new(("ports_listen", mid.as_str())).num_columns(3).spacing([10.0, 3.0]).show(ui, |ui| {
                        for h in ["协议", "本地地址:端口", "进程"] {
                            ui.label(egui::RichText::new(h).weak());
                        }
                        ui.end_row();
                        for e in &listen {
                            ui.label(e.cols.first().cloned().unwrap_or_default());
                            ui.label(e.cols.get(1).cloned().unwrap_or_default());
                            ui.label(egui::RichText::new(e.cols.get(2).cloned().unwrap_or_default()).weak());
                            ui.end_row();
                        }
                    });
                }
                let dnats = port_entries(a, "dnat");
                if !dnats.is_empty() {
                    ui.heading(format!("DNAT / 映射（{}）", dnats.len()));
                    for e in &dnats {
                        let rule = e.cols.first().cloned().unwrap_or_default();
                        let rule = if rule.chars().count() > 120 {
                            format!("{}…", rule.chars().take(120).collect::<String>())
                        } else {
                            rule
                        };
                        ui.label(egui::RichText::new(rule).monospace().small());
                    }
                }
                let nps = port_entries(a, "nodeport");
                if !nps.is_empty() {
                    ui.heading(format!("K8s NodePort（{}）", nps.len()));
                    egui::Grid::new(("ports_np", mid.as_str())).num_columns(2).spacing([10.0, 3.0]).show(ui, |ui| {
                        for h in ["ns/name", "port:nodePort/proto"] {
                            ui.label(egui::RichText::new(h).weak());
                        }
                        ui.end_row();
                        for e in &nps {
                            ui.label(e.cols.first().cloned().unwrap_or_default());
                            ui.label(e.cols.get(1).cloned().unwrap_or_default());
                            ui.end_row();
                        }
                    });
                }
                let vms = port_entries(a, "vm");
                if !vms.is_empty() {
                    ui.heading(format!("NAT VM（{}）", vms.len()));
                    egui::Grid::new(("ports_vm", mid.as_str())).num_columns(4).spacing([10.0, 3.0]).show(ui, |ui| {
                        for h in ["名称", "状态", "IP", "MAC"] {
                            ui.label(egui::RichText::new(h).weak());
                        }
                        ui.end_row();
                        for e in &vms {
                            ui.label(e.cols.first().cloned().unwrap_or_default());
                            ui.label(e.cols.get(1).cloned().unwrap_or_default());
                            ui.label(e.cols.get(2).cloned().unwrap_or_default());
                            ui.label(egui::RichText::new(e.cols.get(3).cloned().unwrap_or_default()).weak());
                            ui.end_row();
                        }
                    });
                }
                if a.entries.is_empty() {
                    ui.label(egui::RichText::new("盘点为空（各段都取不到；日志里 [warn] 有原因）").weak());
                }
                ui.label(
                    egui::RichText::new(format!("盘点时间：{} · 右侧属性窗口「端口面」段同步显示", a.at))
                        .weak()
                        .small(),
                );
            });
        }
    }
}

// ---- 服务 / 进程 ----

fn render_sys_svc(app: &mut App, ui: &mut egui::Ui) {
    ui.horizontal(|ui| {
        ui.heading("服务 / 进程");
        ui.separator();
        if ui.selectable_label(app.ops.sys_svc_tab, egui::RichText::new("服务").size(15.0)).clicked() {
            app.ops.sys_svc_tab = true;
        }
        if ui.selectable_label(!app.ops.sys_svc_tab, egui::RichText::new("进程").size(15.0)).clicked() {
            app.ops.sys_svc_tab = false;
        }
        ui.separator();
        ui.label("机器：");
        if app.ops.sys_sel.is_empty() {
            app.ops.sys_sel = app.selected.clone().unwrap_or_default();
        }
        machine_combo(ui, "sys_svc_machine", &app.state.machines, &mut app.ops.sys_sel);
    });
    ui.separator();
    let mid = app.ops.sys_sel.clone();
    if mid.is_empty() {
        ui.label(egui::RichText::new("（先选择一台机器）").weak());
        return;
    }
    if app.ops.sys_svc_tab {
        render_svc_view(app, ui, &mid);
    } else {
        render_ps_view(app, ui, &mid);
    }
}

/// 服务视图：清单一次拉全（毫秒级两条 systemctl），详情（status）展开三角时按需拉单服务
fn render_svc_view(app: &mut App, ui: &mut egui::Ui, mid: &str) {
    // 首次进入自动拉一次（k8s 区块同口径：无数据且不在拉取中）
    let loading = app.ops.sys_loading.contains(&format!("{mid}:svc"));
    if !app.ops.svc_data.contains_key(mid) && !loading {
        app.ops.sys_loading.insert(format!("{mid}:svc"));
        svc_list_pull(app, mid);
    }
    ui.horizontal(|ui| {
        let count = app.ops.svc_data.get(mid).map(|v| v.len()).unwrap_or(0);
        if count > 0 {
            ui.heading(format!("服务（{}）", count));
        } else {
            ui.heading("服务");
        }
        ui.label("过滤：");
        ui.add(egui::TextEdit::singleline(&mut app.ops.svc_filter).desired_width(200.0).hint_text("服务名/描述，如 ssh"));
        if ui
            .add_enabled(!loading, if loading { egui::Button::new("拉取中…") } else { egui::Button::new("刷新") })
            .clicked()
        {
            app.ops.sys_loading.insert(format!("{mid}:svc"));
            svc_list_pull(app, mid);
        }
    });
    ui.label(
        egui::RichText::new(
            "运行态 list-units × 自启态 list-unit-files（一次拉全）；▶ 展开看单服务 status（按需拉取）。v1 只读：start/stop/enable 等写动作暂不提供（stop sshd 会锁死运维台），需要时走命令台",
        )
        .weak()
        .small(),
    );

    let Some(rows) = app.ops.svc_data.get(mid).cloned() else {
        return;
    };
    let filter = app.ops.svc_filter.trim().to_lowercase();
    let shown: Vec<&UnitRow> = rows
        .iter()
        .filter(|r| {
            filter.is_empty()
                || r.unit.to_lowercase().contains(&filter)
                || r.desc.to_lowercase().contains(&filter)
        })
        .collect();
    ui.separator();
    // auto_shrink(false)：占满工具栏以下的剩余窗口高度（默认收缩模式内容少时只显示一小块）
    egui::ScrollArea::vertical().id_salt("svc_rows").auto_shrink([false, false]).show(ui, |ui| {
        if shown.is_empty() {
            ui.label(egui::RichText::new("（无匹配服务）").weak());
            return;
        }
        for r in &shown {
            let key = format!("{mid}:{}", r.unit);
            let opened = app.ops.svc_shown.contains(&key);
            ui.horizontal(|ui| {
                if ui.small_button(if opened { "▼" } else { "▶" }).clicked() {
                    if opened {
                        app.ops.svc_shown.remove(&key);
                    } else {
                        app.ops.svc_shown.insert(key.clone());
                        // 详情按需拉：展开时没缓存才拉（详情区有「刷新状态」手动重拉）
                        if !app.ops.svc_detail.contains_key(&key) {
                            svc_status_fetch(app, mid, &r.unit);
                        }
                    }
                }
                ui.label(egui::RichText::new(r.unit.as_str()).monospace());
                if r.load == "not-found" {
                    ui.label(egui::RichText::new("not-found").color(egui::Color32::from_rgb(220, 120, 40)))
                        .on_hover_text(
                            "unit 文件在磁盘上不存在（被卸载/改名/启用软链残留）——别的 unit 还在引用它；\
                             用 systemctl list-dependencies --reverse <名> 或 grep -r <名> /etc/systemd/system 找到引用后清理",
                        );
                }
                let active_color = if r.active == "active" {
                    egui::Color32::from_rgb(70, 180, 100)
                } else if r.active == "failed" {
                    egui::Color32::from_rgb(220, 90, 90)
                } else {
                    egui::Color32::GRAY
                };
                ui.label(
                    egui::RichText::new(if r.active == "-" { "未加载" } else { r.active.as_str() })
                        .color(active_color),
                );
                if r.active != "-" {
                    ui.label(egui::RichText::new(r.sub.as_str()).weak());
                }
                let en_color = match r.enabled.as_str() {
                    "enabled" => egui::Color32::from_rgb(70, 140, 220),
                    "disabled" => egui::Color32::GRAY,
                    _ => egui::Color32::from_rgb(160, 150, 120),
                };
                ui.label(egui::RichText::new(r.enabled.as_str()).color(en_color));
                ui.label(egui::RichText::new(r.desc.as_str()).weak());
            });
            if opened {
                let detail = app.ops.svc_detail.get(&key).cloned();
                ui.indent(key.as_str(), |ui| {
                    match detail {
                        Some(d) if !d.is_empty() => {
                            ui.add(
                                egui::Label::new(egui::RichText::new(d).monospace()).selectable(true),
                            );
                        }
                        _ => {
                            ui.label(egui::RichText::new("（status 拉取中，或无输出——详见日志面板）").weak().small());
                        }
                    }
                    ui.horizontal(|ui| {
                        if ui.small_button("刷新状态").clicked() {
                            svc_status_fetch(app, mid, &r.unit);
                        }
                        if ui.small_button("日志 200 行").clicked() {
                            run_ops_cmd(
                                app,
                                mid,
                                &format!("服务日志 {}", r.unit),
                                &format!("journalctl -u '{}' -n 200 --no-pager", r.unit),
                                "ops-svc-logs",
                                60,
                            );
                        }
                    });
                });
                ui.separator();
            }
        }
    });
}

/// 进程视图：top 200 按 CPU/内存排序（排序切换即重拉，ps 毫秒级）；只读
fn render_ps_view(app: &mut App, ui: &mut egui::Ui, mid: &str) {
    let loading = app.ops.sys_loading.contains(&format!("{mid}:ps"));
    if !app.ops.ps_data.contains_key(mid) && !loading {
        app.ops.sys_loading.insert(format!("{mid}:ps"));
        ps_pull(app, mid);
    }
    let count = app.ops.ps_data.get(mid).map(|v| v.len()).unwrap_or(0);
    let sort_label = if app.ops.ps_sort == "%mem" { "内存" } else { "CPU" };
    ui.horizontal(|ui| {
        ui.heading(format!("进程 top 200 · 按{}（{} 行）", sort_label, count));
        if ui.small_button("按 CPU").clicked() && app.ops.ps_sort != "%cpu" {
            app.ops.ps_sort = "%cpu".into();
            app.ops.sys_loading.insert(format!("{mid}:ps"));
            ps_pull(app, mid);
        }
        if ui.small_button("按内存").clicked() && app.ops.ps_sort != "%mem" {
            app.ops.ps_sort = "%mem".into();
            app.ops.sys_loading.insert(format!("{mid}:ps"));
            ps_pull(app, mid);
        }
        ui.label("过滤：");
        ui.add(egui::TextEdit::singleline(&mut app.ops.ps_filter).desired_width(180.0).hint_text("进程名/用户"));
        if ui
            .add_enabled(!loading, if loading { egui::Button::new("拉取中…") } else { egui::Button::new("刷新") })
            .clicked()
        {
            app.ops.sys_loading.insert(format!("{mid}:ps"));
            ps_pull(app, mid);
        }
    });
    ui.label(
        egui::RichText::new(
            "只读；只显示进程名（完整命令行可能含代理 URL 等敏感参数）——看完整列表或结束进程走命令台",
        )
        .weak()
        .small(),
    );
    let Some(rows) = app.ops.ps_data.get(mid).cloned() else {
        return;
    };
    let filter = app.ops.ps_filter.trim().to_lowercase();
    let shown: Vec<&PsRow> = rows
        .iter()
        .filter(|r| {
            filter.is_empty()
                || r.comm.to_lowercase().contains(&filter)
                || r.user.to_lowercase().contains(&filter)
        })
        .collect();
    ui.separator();
    egui::ScrollArea::vertical().id_salt("ps_rows").auto_shrink([false, false]).show(ui, |ui| {
        egui::Grid::new(("ps_rows", mid)).num_columns(9).spacing([10.0, 2.0]).show(ui, |ui| {
            for h in ["PID", "PPID", "用户", "CPU%", "MEM%", "RSS(KB)", "状态", "时长", "进程名"] {
                ui.label(egui::RichText::new(h).weak());
            }
            ui.end_row();
            for r in &shown {
                ui.monospace(r.pid.as_str());
                ui.label(egui::RichText::new(r.ppid.as_str()).weak().small());
                ui.label(egui::RichText::new(r.user.as_str()).small());
                let cpu: f32 = r.cpu.parse().unwrap_or(0.0);
                ui.label(
                    egui::RichText::new(r.cpu.as_str())
                        .color(if cpu >= 50.0 { egui::Color32::from_rgb(220, 120, 40) } else { egui::Color32::GRAY })
                        .monospace(),
                );
                ui.monospace(r.mem.as_str());
                ui.label(egui::RichText::new(r.rss.as_str()).weak().small());
                ui.label(egui::RichText::new(r.stat.as_str()).small());
                ui.label(egui::RichText::new(r.etime.as_str()).weak().small());
                ui.label(r.comm.as_str());
                ui.end_row();
            }
        });
    });
}

// ---- 集群维护 ----

fn render_maint(app: &mut App, ui: &mut egui::Ui) {
    ui.heading("集群维护");
    ui.label(egui::RichText::new("在控制面机器上执行；输出见日志面板").weak());
    ui.separator();
    ui.horizontal(|ui| {
        ui.label("控制面：");
        let sel = k8s_machine_sel(app);
        machine_combo(ui, "maint_machine", &app.state.machines, &mut app.ops.k8s_sel);
        if ui.button("证书到期检查").on_hover_text("kubeadm certs check-expiration").clicked() {
            run_ops_cmd(app, &sel, "证书到期检查", CERT_CHECK_CMD, "ops-act", 120);
        }
        if ui
            .button("etcd 快照备份")
            .on_hover_text("在 etcd Pod 内执行 snapshot save，写入节点 /var/lib/etcd/")
            .clicked()
        {
            k8s_action(
                app,
                &sel,
                "etcd 快照备份",
                ETCD_SNAPSHOT_CMD,
                None,
            );
        }
        if ui.button("集群状态").on_hover_text("kubectl get nodes + top 摘要").clicked() {
            run_ops_cmd(app, &sel, "集群状态", "kubectl get nodes -o wide 2>&1; echo; kubectl get pods -A --no-headers 2>&1 | awk '{print $4}' | sort | uniq -c | sort -rn | head -10", "ops-act", 120);
        }
    });
    ui.separator();
    ui.label(egui::RichText::new("etcd 快照恢复（手动，应急用）：").weak());
    // 多行续行格式：显示不折行、复制出来可直接粘贴执行；文本框可编辑且跨帧持久，
    // 先在框内把 <etcd-pod>/<TS> 替换成实际值，再点复制
    const ETCD_RESTORE_TMPL: &str = r"sudo kubectl -n kube-system exec -i <etcd-pod> -- etcdctl \
  --endpoints=https://127.0.0.1:2379 \
  --cacert=/etc/kubernetes/pki/etcd/ca.crt \
  --cert=/etc/kubernetes/pki/etcd/server.crt \
  --key=/etc/kubernetes/pki/etcd/server.key \
  snapshot restore /var/lib/etcd/snapshot-manual-<TS>.db";
    if app.ops.maint_rec_text.is_empty() {
        app.ops.maint_rec_text = ETCD_RESTORE_TMPL.to_string();
    }
    let mut rec = app.ops.maint_rec_text.clone();
    ui.horizontal(|ui| {
        if ui
            .small_button("复制命令")
            .on_hover_text("复制文本框当前内容到剪贴板（可先在框内替换 <etcd-pod> / <TS>）")
            .clicked()
        {
            ui.ctx().copy_text(rec.clone());
            app.toast("已复制 etcd 恢复命令");
        }
        if ui
            .small_button("重置")
            .on_hover_text("恢复成模板原文（清掉自己的改动）")
            .clicked()
        {
            app.ops.maint_rec_text = ETCD_RESTORE_TMPL.to_string();
        }
        ui.label(
            egui::RichText::new(
                "<etcd-pod> = etcd 静态 Pod 名（kubectl -n kube-system get pods -l component=etcd）；\
                 <TS> = etcd-backup 输出的快照时间戳",
            )
            .weak()
            .small(),
        );
    });
    if ui
        .add(
            egui::TextEdit::multiline(&mut rec)
                .code_editor()
                .desired_rows(6)
                .desired_width(f32::INFINITY),
        )
        .changed()
    {
        app.ops.maint_rec_text = rec;
    }
    ui.label(egui::RichText::new("节点排水/恢复调度在「K8s 运维 → 节点」表格里操作").weak());
}

// ---- 系统速查 ----

// 实时监控（有界版）：3 秒一个快照，共 10 轮后自动结束（GUI 作业不能无限循环）。
// 想持续看就再点一次；Ctrl+类交互走不了，取消用日志面板/作业取消。
pub const SYSPEEK_WATCH_CMD: &str = concat!(
    "for i in $(seq 1 10); do",
    " echo \"===== 快照 $i/10  $(date '+%H:%M:%S') =====\";",
    " echo '--- 负载 ---'; uptime;",
    " echo '--- CPU(top) ---'; top -bn1 2>/dev/null | head -3 | tail -2;",
    " echo '--- 内存 ---'; free -h 2>/dev/null | head -2;",
    " echo '--- 磁盘 ---'; df -h 2>/dev/null | grep -E '^/dev|Filesystem';",
    " echo '==========================';",
    " [ \"$i\" = 10 ] || sleep 3;",
    "done"
);

fn render_syspeek(app: &mut App, ui: &mut egui::Ui) {
    ui.heading("系统速查");
    ui.label(
        egui::RichText::new("一键执行只读诊断命令，输出见日志面板。全部不改系统，随便点。")
            .weak(),
    );
    ui.separator();
    ui.horizontal(|ui| {
        ui.label("机器：");
        if app.ops.syspeek_sel.is_empty() {
            app.ops.syspeek_sel = app.selected.clone().unwrap_or_default();
        }
        machine_combo(ui, "syspeek_machine", &app.state.machines, &mut app.ops.syspeek_sel);
        let sel = app.ops.syspeek_sel.clone();
        if sel.is_empty() {
            ui.label(egui::RichText::new("（先选择机器）").weak());
        } else {
            let running = app.running.get(&sel).copied().unwrap_or(0);
            if running > 0
                && ui
                    .small_button(format!("停止({running})"))
                    .on_hover_text("取消这台机器上正在运行的作业（含其他页面发起的）")
                    .clicked()
            {
                app.jobs.cancel_all_for_machine(&sel);
            }
        }
    });
    ui.separator();

    let go = |app: &mut App, ui: &mut egui::Ui, sel: &str, label: &str, tip: &str, cmd: &str, timeout: u64| {
        // 速查是一次性只读命令，完成后不在按钮里/旁留常驻 ✓/✗（结果看日志面板，
        // 完整记录在任务历史）；只有执行中把按钮置灰并显示 ⟳，避免重复点击
        let running = action_state(app, sel, label) == Some(ActionStatus::Running);
        let btn = if running {
            egui::Button::new(format!("{label} ⟳"))
        } else {
            egui::Button::new(label)
        };
        if ui
            .add_enabled(!running, btn)
            .on_hover_text(tip)
            .clicked()
            && !sel.is_empty()
        {
            run_ops_cmd(app, sel, label, cmd, "ops-syspeek", timeout);
        }
    };
    let sel = app.ops.syspeek_sel.clone();

    ui.heading("磁盘");
    ui.horizontal_wrapped(|ui| {
        go(app, ui, &sel, "磁盘用量", "df -h：各挂载点的容量/已用/可用", "df -h", 30);
        go(
            app, ui, &sel,
            "分区结构",
            "lsblk：块设备树（容量/类型/挂载点）",
            "lsblk -o NAME,SIZE,TYPE,FSTYPE,MOUNTPOINT,MODEL 2>/dev/null || lsblk",
            30,
        );
        go(
            app, ui, &sel,
            "目录占用 TOP",
            "排除 /proc /sys /dev /run 后 du -sh /* 排序；最多扫 45 秒，避免扫描网络挂载或海量小文件长期卡住",
            "timeout 45 du -sh --exclude=/proc --exclude=/sys --exclude=/dev --exclude=/run /* 2>/dev/null | sort -rh | head -20",
            60,
        );
        go(
            app, ui, &sel,
            "磁盘 IO",
            "iostat -x 1 3：每秒一次共 3 个快照的设备级读写（需 sysstat 包，未装给提示）",
            "command -v iostat >/dev/null 2>&1 && iostat -x 1 3 || echo 'iostat 未安装（sysstat 包）：apt install sysstat 或 dnf install sysstat'",
            60,
        );
    });
    ui.add_space(4.0);

    ui.heading("内存 / CPU");
    ui.horizontal_wrapped(|ui| {
        go(app, ui, &sel, "内存余量", "free -h：总量/已用/可用 + swap", "free -h", 30);
        go(
            app, ui, &sel,
            "吃内存的进程",
            "ps aux --sort=-%mem | head -11：按内存排序的前 10 个进程",
            "ps aux --sort=-%mem | head -11",
            30,
        );
        go(
            app, ui, &sel,
            "吃 CPU 的进程",
            "ps aux --sort=-%cpu | head -11：按 CPU 排序的前 10 个进程",
            "ps aux --sort=-%cpu | head -11",
            30,
        );
        go(app, ui, &sel, "CPU 信息", "lscpu：型号/核数/频率/架构等", "lscpu", 30);
    });
    ui.add_space(4.0);

    ui.heading("实时监控");
    ui.label(
        egui::RichText::new(
            "每 3 秒一个快照（负载/CPU/内存/磁盘），共 10 轮约 30 秒后自动结束，输出进日志面板；想持续看就再点一次"
        )
        .weak()
        .small(),
    );
    ui.horizontal_wrapped(|ui| {
        go(
            app, ui, &sel,
            "实时监控（30 秒）",
            "10 个快照：负载 + CPU top + 内存 + 磁盘",
            SYSPEEK_WATCH_CMD,
            60,
        );
        go(
            app, ui, &sel,
            "top 快照",
            "top -bn1 完整第一屏：当前进程全景（一次性，立即结束）",
            "top -bn1 | head -25",
            30,
        );
    });
    ui.label(
        egui::RichText::new(
            "提示：htop 这类全屏交互程序需要键盘，GUI 作业通道没键盘——想用就复制左侧机器的 \
             SSH 命令直接连上去跑；上面的实时监控是 GUI 里等效的只读替代",
        )
        .weak()
        .small(),
    );

    // ---- 日志速查 ----
    ui.separator();
    ui.heading("日志速查");
    ui.label(
        egui::RichText::new(
            "系统级日志一键查看（journalctl 优先，无 systemd 时回退 /var/log 文本日志）；\
            docker 服务日志在「Docker 运维」、kubelet 日志在「K8s 运维」，\
            单容器日志 / Pod 日志也在对应页里点行的「日志」",
        )
        .weak()
        .small(),
    );
    ui.horizontal_wrapped(|ui| {
        go(
            app, ui, &sel,
            "系统日志 200 行",
            "journalctl -n 200；无 systemd 时回退 tail /var/log/syslog 或 messages",
            "journalctl -n 200 --no-pager 2>/dev/null || (tail -n 200 /var/log/syslog 2>/dev/null || tail -n 200 /var/log/messages 2>/dev/null || echo '没有可读的系统日志（非 systemd 且无 /var/log/syslog|messages）')",
            60,
        );
        go(
            app, ui, &sel,
            "错误与警告 100 条",
            "journalctl -p warning：只看 warning 及以上级别",
            "journalctl -p warning -n 100 --no-pager 2>/dev/null || echo 'journalctl 不可用'",
            60,
        );
        go(
            app, ui, &sel,
            "本次开机日志尾部",
            "journalctl -b：本次启动到现在的日志，取尾部 200 行",
            "journalctl -b --no-pager 2>/dev/null | tail -200",
            60,
        );
        go(
            app, ui, &sel,
            "内核消息 dmesg",
            "dmesg 尾部 100 行（硬件/驱动/OOM 类信息）",
            "dmesg --color=never 2>/dev/null | tail -100 || echo 'dmesg 不可用'",
            30,
        );
    });
    ui.horizontal(|ui| {
        ui.label("指定服务：");
        ui.add(
            egui::TextEdit::singleline(&mut app.ops.syspeek_unit)
                .desired_width(200.0)
                .hint_text("服务名，如 docker / kubelet / ssh"),
        );
        let unit = app.ops.syspeek_unit.trim().to_string();
        let unit_ok = !unit.is_empty()
            && unit.chars().all(|c| c.is_ascii_alphanumeric() || "@._-".contains(c));
        if ui
            .add_enabled(unit_ok, egui::Button::new("最近 200 行"))
            .on_hover_text("journalctl -u <服务名> -n 200；服务名只允许字母数字和 @ . _ -")
            .clicked()
            && !sel.is_empty()
        {
            let cmd = format!("journalctl -u \"{}\" -n 200 --no-pager", unit);
            run_ops_cmd(app, &sel, &format!("服务日志 {unit}"), &cmd, "ops-syspeek", 60);
        }
        if !unit_ok && !unit.is_empty() {
            ui.label(egui::RichText::new("服务名含非法字符").small().color(egui::Color32::from_rgb(240, 120, 120)));
        }
    });
    ui.horizontal_wrapped(|ui| {
        // docker 服务日志在「Docker 运维」、kubelet 日志在「K8s 运维」（按服务归属放页）
        for (name, unit) in [("sshd", "ssh")] {
            if ui
                .small_button(format!("{name} 日志"))
                .on_hover_text(format!("journalctl -u {unit} -n 200"))
                .clicked()
                && !sel.is_empty()
            {
                let cmd = format!("journalctl -u \"{unit}\" -n 200 --no-pager");
                run_ops_cmd(app, &sel, &format!("服务日志 {unit}"), &cmd, "ops-syspeek", 60);
            }
        }
    });

    // ---- 实时图表已拆到独立子页 OpsSub::Charts（原页太长且无滚动条看不全）----
}

// ---- 实时图表（任务管理器性能页风格，独立子页）----
fn render_charts(app: &mut App, ui: &mut egui::Ui) {
    ui.heading("实时图表");
    ui.label(
        egui::RichText::new("每 3 秒采样一次（读 /proc 与 df，只读）；与「系统速查」共用同一台被观测机器的采样历史")
            .weak()
            .small(),
    );
    ui.horizontal(|ui| {
        ui.label("机器：");
        if app.ops.syspeek_sel.is_empty() {
            app.ops.syspeek_sel = app.selected.clone().unwrap_or_default();
        }
        machine_combo(ui, "charts_machine", &app.state.machines, &mut app.ops.syspeek_sel);
    });
    ui.separator();

    let sel0 = app.ops.syspeek_sel.clone();
    ui.horizontal(|ui| {
        let on = app.ops.sysstat.on;
        let label = if on { "⏹ 停止监控" } else { "▶ 开始监控" };
        if ui
            .button(egui::RichText::new(label).strong())
            .on_hover_text("每 3 秒采样一次（读 /proc 与 df，只读），曲线只在本页显示期间滚动")
            .clicked()
        {
            // 停止时精确取消在途采样：否则作业会在池里排队（等长作业释放连接），
            // 迟迟不结束 → running 计数卡住 → 机器树一直显示"运行中×N"。
            if let Some(jid) = app.ops.sysstat.toggle() {
                app.jobs.cancel_job(jid);
            }
        }
        let n = app.ops.sysstat.hist.get(&sel0).map(|h| h.len()).unwrap_or(0);
        ui.label(
            egui::RichText::new(if on {
                format!("采样中：{} 个点 · 每 3 秒一个", n)
            } else {
                format!("已停止（{} 个历史点）", n)
            })
            .weak()
            .small(),
        );
        if !app.ops.sysstat.last_err.is_empty() {
            ui.label(
                egui::RichText::new(&app.ops.sysstat.last_err)
                    .small()
                    .color(egui::Color32::from_rgb(240, 120, 120)),
            );
        }
    });

    let hist = app.ops.sysstat.hist.get(&sel0).cloned().unwrap_or_default();
    if app.ops.sysstat.on && !sel0.is_empty() {
        let now = std::time::Instant::now();
        if sysstat_should_poll(app.ops.sysstat.last, app.ops.sysstat.inflight, now) {
            // 上一次采样超过看门狗还没回调 → 判定卡住，放行本次重试
            if app.ops.sysstat.inflight {
                app.ops.sysstat.last_err = "上次采样无响应，已自动重试".into();
            }
            app.ops.sysstat.inflight = true;
            app.ops.sysstat.last = Some(now);
            let jid = run_sysstat_poll(app, &sel0);
            if jid != 0 {
                app.ops.sysstat.job_id = Some(jid);
            }
        }
    }

    if hist.len() < 2 {
        let hint = if app.ops.sysstat.on && !sel0.is_empty() {
            // 明确区分"正在采"与"没开"，避免长作业期间用户以为图表坏了
            if app.ops.sysstat.inflight {
                "（采集中…首次连接建立后约 6 秒出现第一条曲线）"
            } else {
                "（等待下次采样，约 3 秒）"
            }
        } else {
            "（还没有足够的采样点：点「开始监控」，约 6 秒后出现第一条曲线）"
        };
        ui.label(egui::RichText::new(hint).weak());
        return;
    }

    let cpu = SysSample::cpu_series(&hist);
    let cur_cpu = cpu.last().copied().unwrap_or(0.0);
    bar_chart(
        ui,
        format!("CPU 使用率   {:.0}%", cur_cpu).as_str(),
        &cpu,
        100.0,
        egui::Color32::from_rgb(90, 170, 250),
    );
    let mem = SysSample::mem_series(&hist);
    let total = hist.back().map(|s| s.mem_total as f64 / (1024.0 * 1024.0 * 1024.0)).unwrap_or(0.0);
    bar_chart(
        ui,
        format!("内存   {:.1} / {:.1} GiB", mem.last().copied().unwrap_or(0.0), total).as_str(),
        &mem,
        total as f32 * 1.05,
        egui::Color32::from_rgb(100, 210, 130),
    );
    let (rx, tx) = SysSample::net_series(&hist);
    let cur_rx = rx.last().copied().unwrap_or(0.0);
    let cur_tx = tx.last().copied().unwrap_or(0.0);
    let net_max = rx.iter().chain(tx.iter()).copied().fold(1.0f32, f32::max) * 1.2;
    bar_chart(
        ui,
        format!("网络 ↓{:.0} KB/s  ↑{:.0} KB/s", cur_rx, cur_tx).as_str(),
        &rx,
        net_max,
        egui::Color32::from_rgb(240, 185, 80),
    );
    bar_chart(ui, "网络 ↑（发送）", &tx, net_max, egui::Color32::from_rgb(120, 200, 210));

    // 负载与磁盘挂载占用
    ui.horizontal(|ui| {
        let load1 = hist.back().map(|s| s.load1).unwrap_or(0.0);
        let cores = app
            .state
            .machine(&sel0)
            .and_then(|m| m.probe.as_ref())
            .map(|p| p.cpu_cores)
            .unwrap_or(0);
        ui.label(
            egui::RichText::new(format!(
                "负载 {:.2}{}",
                load1,
                if cores > 0 {
                    format!("（{} 核，> {} 视为过载）", cores, cores)
                } else {
                    String::new()
                }
            ))
            .strong(),
        );
    });
    let disks = hist.back().map(|s| s.disks.clone()).unwrap_or_default();
    for (mount, pct) in &disks {
        ui.horizontal(|ui| {
            ui.label(
                egui::RichText::new(format!("{mount}"))
                    .monospace()
                    .small(),
            )
            .on_hover_text("该挂载点的使用率");
            let bar = egui::ProgressBar::new(*pct / 100.0).show_percentage().desired_width(220.0);
            let resp = ui.add(bar);
            if *pct >= 90.0 {
                resp.on_hover_text("⚠ 超过 90%，考虑清理");
            }
            ui.label(egui::RichText::new(format!("{:.0}%", pct)).small());
        });
    }
}

/// 迷你柱状历史图（无第三方依赖）：柱高按 y_max 归一，横向铺满
fn bar_chart(ui: &mut egui::Ui, title: &str, data: &[f32], y_max: f32, color: egui::Color32) {
    ui.horizontal(|ui| {
        ui.label(egui::RichText::new(title).strong());
        ui.label(
            egui::RichText::new(format!("量程 {:.0}", y_max.max(0.001)))
                .weak()
                .small(),
        );
    });
    let size = egui::vec2(ui.available_width(), 80.0);
    let (rect, _) = ui.allocate_exact_size(size, egui::Sense::hover());
    let painter = ui.painter_at(rect);
    painter.rect_filled(rect, 2.0, egui::Color32::from_rgb(24, 26, 31));
    // 横向网格 25/50/75%
    for f in [0.25f32, 0.5, 0.75] {
        let y = rect.bottom() - rect.height() * f;
        painter.line_segment(
            [egui::pos2(rect.left(), y), egui::pos2(rect.right(), y)],
            egui::Stroke::new(1.0, egui::Color32::from_gray(45)),
        );
    }
    let n = data.len();
    if n == 0 {
        return;
    }
    let max = y_max.max(0.001);
    let w = rect.width() / n as f32;
    for (i, v) in data.iter().enumerate() {
        let hh = (v / max).clamp(0.0, 1.0) * rect.height();
        if hh <= 0.5 {
            continue;
        }
        painter.rect_filled(
            egui::Rect::from_min_size(
                egui::pos2(rect.left() + w * i as f32, rect.bottom() - hh),
                egui::vec2((w - 1.0).max(1.0), hh),
            ),
            0.0,
            color,
        );
    }
}

// ---- 私服运维 ----

fn render_registry(app: &mut App, ui: &mut egui::Ui) {
    if app.ops.registry_sel.is_empty() {
        app.ops.registry_sel = app.selected.clone().unwrap_or_default();
    }
    // 提到布局闭包外：下拉切换后本帧按钮/表格即用新选中的机器
    let mid = app.ops.registry_sel.clone();
    ui.horizontal(|ui| {
        ui.heading("私服运维");
        ui.label("机器：");
        machine_combo(ui, "registry_panel_machine", &app.state.machines, &mut app.ops.registry_sel);
        let loading = app.ops.registry_loading.contains(&format!("{mid}:status"));
        if ui.add_enabled(!loading, if loading { egui::Button::new("拉取中…") } else { egui::Button::new("刷新状态") }).clicked() {
            app.ops.registry_loading.insert(format!("{mid}:status"));
            run_ops_cmd(app, &mid, "私服状态", REG_STATUS_CMD, "ops-reg-status", 60);
        }
        if ui
            .small_button("连通性测试")
            .on_hover_text("curl --noproxy 直连 :5000 与 :5001 的 /v2/，打印 HTTP 响应码")
            .clicked()
        {
            run_ops_cmd(
                app, &mid, "私服连通性测试",
                concat!(
                    "echo '---OPS:REG-TEST---'; ",
                    "curl --noproxy '*' -s -o /dev/null -w ':5000 /v2/ => HTTP %{http_code}\\n' --max-time 3 http://127.0.0.1:5000/v2/; ",
                    "curl --noproxy '*' -s -o /dev/null -w ':5001 /v2/ => HTTP %{http_code}\\n' --max-time 3 http://127.0.0.1:5001/v2/ || true"
                ),
                "ops-act", 30,
            );
        }
        if ui
            .small_button("重启 registry")
            .on_hover_text("docker restart registry（host 实例；缓存实例去 Docker 运维页重启 registry-cache）")
            .clicked()
        {
            k8s_action(
                app, &mid, "重启 registry", "docker restart registry 2>&1",
                Some(("重启 registry".into(), "将 docker restart registry，进行中的 push/pull 会中断。确认？".into())),
            );
        }
        if ui
            .small_button("GC 回收空间")
            .on_hover_text("停 registry → garbage-collect 回收无引用 blob → 拉起；先删 tag 才有空间可回收，\
            期间短暂停服。注意：GC 只释放磁盘，不清 catalog 条目——无 tag 仓库点「移除残留目录」")
            .clicked()
        {
            let gc = concat!(
                "img=$(docker inspect -f '{{.Config.Image}}' registry 2>/dev/null); ",
                "src=$(docker inspect -f '{{range .Mounts}}{{if eq .Destination \"/var/lib/registry\"}}{{.Source}}{{end}}{{end}}' registry 2>/dev/null); ",
                "if [ -z \"$img\" ] || [ -z \"$src\" ]; then echo '未找到 registry 容器或数据挂载（本机没部署私服？）'; exit 1; fi; ",
                "echo \"GC：容器=$img 数据=$src（停服 → 回收 → 拉起）\"; ",
                "docker stop registry >/dev/null; ",
                "docker run --rm -v \"$src\":/var/lib/registry \"$img\" registry garbage-collect /etc/distribution/config.yml 2>&1; ",
                "rc=$?; docker start registry >/dev/null; ",
                "echo \"GC 退出码=$rc（registry 已拉起）\""
            );
            k8s_action(
                app, &mid, "registry GC 回收", gc,
                Some((
                    "registry GC 回收".into(),
                    "将停止 registry → 运行 garbage-collect 回收无引用 blob → 重新拉起（约十几秒停服）。\n\
                     注意：只有先删除 tag，GC 才有空间可回收；正在进行的 push/pull 会中断。确认？".into(),
                )),
            );
        }
        ui.label(egui::RichText::new("删 tag 需部署时开了 DELETE 开关（setup-registry.sh 默认已开）").weak().small());
    });
    ui.separator();

    let Some(data) = app.ops.registry_data.get(&mid).cloned() else {
        ui.label(egui::RichText::new("点「刷新状态」拉取私服运行情况（容器 / 数据目录占用 / 仓库目录）").weak());
        return;
    };

    egui::ScrollArea::vertical().auto_shrink([false, false]).show(ui, |ui| {

        if !data.containers.is_empty() {
            ui.label(egui::RichText::new("实例").strong());
            egui::Grid::new(("reg_ctrs", mid.as_str())).num_columns(5).spacing([10.0, 3.0]).show(ui, |ui| {
                for h in ["容器", "镜像", "状态", "端口", ""] {
                    ui.label(egui::RichText::new(h).weak());
                }
                ui.end_row();
                for c in &data.containers {
                    let up = c.status.starts_with("Up");
                    ui.label(c.name.as_str());
                    ui.label(egui::RichText::new(c.image.as_str()).weak().small());
                    ui.label(
                        egui::RichText::new(c.status.as_str()).color(if up {
                            egui::Color32::from_rgb(70, 180, 100)
                        } else {
                            egui::Color32::GRAY
                        }),
                    );
                    ui.label(egui::RichText::new(c.ports.as_str()).small());
                    ui.end_row();
                }
            });
            ui.separator();
        }
        if !data.dus.is_empty() {
            for d in &data.dus {
                ui.label(format!("数据目录 {}：{}", d.dir, d.size));
            }
            ui.separator();
        }
        if let Some(m) = &data.down {
            ui.label(
                egui::RichText::new(format!("⚠ host 实例{m}")).color(egui::Color32::from_rgb(220, 90, 90)),
            );
        } else if data.cache_up {
            ui.label(
                egui::RichText::new("缓存实例 :5001 在跑（客户端 daemon.json 的 --mirror 可指它）")
                    .color(egui::Color32::from_rgb(70, 180, 100))
                    .small(),
            );
        }

        ui.label(egui::RichText::new(format!("仓库目录（{} 个仓库）", data.repos.len())).strong());
        // 清理顺序提示放显眼位置：移除残留目录在删 tag 后马上就会出现，
        // 但磁盘要 GC 才释放——防止有人刚删完顺手就把残留目录移了（顺序反了不影响结果，只是白丢一次 GC 时机）
        ui.label(
            egui::RichText::new(
                "推荐清理顺序：删 tag（只摘引用，客户端立即拉不到）→ 「GC 回收空间」（释放磁盘）→ 最后才对无 tag 项点「移除残留目录」清条目。\
                 刚删完先别点移除——磁盘还没回收",
            )
            .weak()
            .small(),
        );
        egui::Grid::new(("reg_repos", mid.as_str())).num_columns(3).spacing([10.0, 3.0]).show(ui, |ui| {
            for h in ["仓库", "tags", ""] {
                ui.label(egui::RichText::new(h).weak());
            }
            ui.end_row();
            for r in &data.repos {
                ui.label(r.name.as_str());
                ui.horizontal(|ui| {
                    let tags = r.tags.trim();
                    if tags.is_empty() || tags == "null" {
                        // 删 tag 只摘引用；GC 只回收孤儿 blob 释放磁盘——都不会移除
                        // 仓库目录本身，所以 catalog 仍会列出该仓库（tags 为空）。
                        // 想让条目彻底消失：点「移除残留目录」删掉数据目录里的仓库目录
                        ui.label(egui::RichText::new("(已删 tag，待回收)").weak().small());
                        if ui
                            .small_button("移除残留目录")
                            .on_hover_text("删掉 registry 数据目录里该仓库的残留目录（catalog 条目随之消失）。\
                            仅适用于 setup-registry.sh 部署的 registry host 实例；磁盘请先跑 GC")
                            .clicked()
                        {
                            let cmd = format!(
                                "docker exec registry rm -rf \
                                 \"/var/lib/registry/docker/registry/v2/repositories/{repo}\" && \
                                 echo '[ok] 已移除 {repo} 残留目录'",
                                repo = r.name
                            );
                            k8s_action_tagged(
                                app, &mid, &format!("移除残留目录 {}", r.name), &cmd, "ops-reg-del",
                                Some((
                                    format!("移除残留目录 {}", r.name),
                                    format!("将删除 registry 数据目录里 {} 的仓库目录（不可恢复）。\
                                     若还没跑 GC，先跑 GC 释放磁盘。确认？", r.name),
                                )),
                            );
                        }
                    } else {
                        for tag in tags.split_whitespace() {
                            // 确认弹窗本身已防误触；不加 per-tag busy 标记——
                            // 取消确认时标记无人清除会永久卡住（实测踩坑），
                            // 删除完成后的自动刷新（ops-reg-del）会让列表如实更新
                            if ui
                                .small_button(egui::RichText::new(format!("{tag} ×")).small())
                                .on_hover_text(format!("删除 {}/{}（摘除引用；磁盘等 GC 释放）", r.name, tag))
                                .clicked()
                            {
                                let cmd = format!(
                                    concat!(
                                        "d=$(curl --noproxy '*' -sI -H 'Accept: application/vnd.docker.distribution.manifest.v2+json' ",
                                        "\"http://127.0.0.1:5000/v2/{repo}/manifests/{tag}\" ",
                                        "| grep -i '^docker-content-digest' | tr -d '\\r' | awk '{{print $2}}'); ",
                                        "if [ -n \"$d\" ]; then ",
                                        "curl --noproxy '*' -s -o /dev/null -w 'HTTP %{{http_code}}\\n' -X DELETE ",
                                        "\"http://127.0.0.1:5000/v2/{repo}/manifests/$d\"; echo \"digest=$d\"; ",
                                        "else echo '未取到 digest（tag 不存在或仓库不可达？）'; fi"
                                    ),
                                    repo = r.name,
                                    tag = tag,
                                );
                                k8s_action_tagged(
                                    app, &mid, &format!("删除 {}/{}", r.name, tag), &cmd, "ops-reg-del",
                                    Some((
                                        format!("删除 tag {}/{}", r.name, tag),
                                        format!("将 DELETE {}/{} 的 manifest（摘除引用，客户端立即拉不到它）。\n\
                                         磁盘空间要等「GC 回收空间」才释放；镜像本体还在数据目录里，重新 push 即恢复。确认？", r.name, tag),
                                    )),
                                );
                            }
                        }
                    }
                });
                ui.end_row();
            }
        });
    });
}

// ---- 文件分发/采集 ----

fn render_files(app: &mut App, ui: &mut egui::Ui) {
    ui.heading("文件分发 / 采集");
    ui.label(egui::RichText::new("分发：本机文件 → 所选机器的目标路径（SFTP）；采集：远端文件拉回本机保存").weak());
    ui.separator();

    ui.heading("分发（下发文件）");
    ui.horizontal(|ui| {
        ui.label("本地文件：");
        ui.add(egui::TextEdit::singleline(&mut app.ops.files_push_local).desired_width(340.0));
        if ui.button("浏览…").clicked() {
            if let Some(p) = rfd::FileDialog::new().pick_file() {
                app.ops.files_push_local = p.display().to_string();
            }
        }
    });
    ui.horizontal(|ui| {
        ui.label("远端目标：");
        ui.add(
            egui::TextEdit::singleline(&mut app.ops.files_push_remote)
                .desired_width(340.0)
                .hint_text("如 /etc/docker/daemon.json 或 /root/dist/app.conf"),
        );
    });
    ui.horizontal(|ui| {
        ui.label("目标机器：");
        // 通用机器下拉框（与采集/单机命令一致）：显示"宿主机 / 机器名"路径，
        // 重名机器（如两台宿主机下的 vm1）靠路径区分。选中即加入分发清单，
        // 可继续选其他机器累积多台
        let before = app.ops.files_sel.clone();
        let mut sel = before.clone();
        machine_combo(ui, "files_push_machine", &app.state.machines, &mut sel);
        if sel != before && !sel.is_empty() {
            app.ops.files_targets.insert(sel.clone());
            app.ops.files_sel = sel;
        }
        if ui.button("全选").clicked() {
            for m in &app.state.machines {
                app.ops.files_targets.insert(m.id.clone());
            }
        }
        if ui.button("清空").clicked() {
            app.ops.files_targets.clear();
        }
        ui.label(format!("已选 {} 台", app.ops.files_targets.len()));
    });
    // 已选目标按完整路径展示（与下拉框一致），点标签即从清单移除
    if !app.ops.files_targets.is_empty() {
        let machines = app.state.machines.clone();
        ui.horizontal_wrapped(|ui| {
            let mut remove: Option<String> = None;
            for id in &app.ops.files_targets {
                let label = machine_label(&machines, id);
                if ui.small_button(format!("{label} ×")).clicked() {
                    remove = Some(id.clone());
                }
            }
            if let Some(id) = remove {
                app.ops.files_targets.remove(&id);
            }
        });
    }
    let can_push = !app.ops.files_push_local.is_empty()
        && !app.ops.files_push_remote.is_empty()
        && !app.ops.files_targets.is_empty();
    if ui.add_enabled(can_push, egui::Button::new(egui::RichText::new("分发到已选机器").strong())).clicked() {
        push_file(app);
    }
    ui.separator();

    ui.heading("采集（拉回文件）");
    ui.horizontal(|ui| {
        ui.label("机器：");
        if app.ops.files_pull_machine.is_empty() {
            app.ops.files_pull_machine = app.selected.clone().unwrap_or_default();
        }
        machine_combo(ui, "files_pull_machine", &app.state.machines, &mut app.ops.files_pull_machine);
        ui.label("远端路径：");
        ui.add(
            egui::TextEdit::singleline(&mut app.ops.files_pull_remote)
                .desired_width(340.0)
                .hint_text("如 /var/log/app/app.log"),
        );
        if ui.add_enabled(!app.ops.files_pull_remote.is_empty(), egui::Button::new("拉取并保存…")).clicked() {
            pull_file(app);
        }
    });
    ui.label(egui::RichText::new("大文件（>50MB）会较慢；二进制文件同样支持").weak());
}

fn push_file(app: &mut App) {
    let Ok(content) = std::fs::read(&app.ops.files_push_local) else {
        app.toast(format!("读取本地文件失败: {}", app.ops.files_push_local));
        return;
    };
    let remote = app.ops.files_push_remote.clone();
    let targets: Vec<crate::model::Machine> = app
        .state
        .machines
        .iter()
        .filter(|m| app.ops.files_targets.contains(&m.id))
        .cloned()
        .collect();
    let pool = app.pool.clone();
    let events = app.jobs.events_tx.clone();
    app.toast(format!("开始分发到 {} 台机器…", targets.len()));
    for m in targets {
        let pool = pool.clone();
        let events = events.clone();
        let remote = remote.clone();
        let mid = m.id.clone();
        let name = m.name.clone();
        let content = content.clone();
        let bytes_len = content.len();
        app.jobs.spawn_future(async move {
            let result = async {
                let conn = pool.get(&m).await?;
                let mut g = conn.lock().await;
                g.upload_file(&remote, &content).await
            }
            .await;
            let _ = events.send(crate::jobs::JobEvent::Log {
                machine_id: mid.clone(),
                job_id: 0,
                text: format!(
                    "[分发]  {} → {}:{}  {}\n",
                    human_size(bytes_len),
                    name,
                    remote,
                    if result.is_ok() { "[ok]" } else { "[ERROR] 失败" }
                ),
            });
        });
    }
}

fn pull_file(app: &mut App) {
    let m = app.state.machine(&app.ops.files_pull_machine).cloned();
    let Some(m) = m else { return };
    let remote = app.ops.files_pull_remote.clone();
    let pool = app.pool.clone();
    let events = app.jobs.events_tx.clone();
    let mid = m.id.clone();
    app.jobs.spawn_future(async move {
        let result = async {
            let conn = pool.get(&m).await?;
            let mut g = conn.lock().await;
            match g.download_file(&remote).await {
                Ok(bytes) => Ok(bytes),
                Err(sftp_err) => {
                    // SFTP 以登录用户身份打开文件；脚本侧 log.sh 刻意把运行日志 chmod 600
                    // （root 私有），/var/log/linux-setup 下这类文件 SFTP 必被拒。
                    // 回退 sudo cat 读文本——输出走 exec 的 String 管道，只适合文本类
                    // root 私有文件；可读文件仍走 SFTP（保真二进制）。
                    let sudo = !m.root_login();
                    let no_pass = m.login_password().map(|p| p.is_empty()).unwrap_or(true);
                    anyhow::ensure!(
                        !sudo || !no_pass,
                        "SFTP 打开 {remote} 失败: {sftp_err}；该文件属 root 私有，且没有可用的 sudo 密码，无法回退 sudo 读取（可在命令台执行: sudo cat {remote}）"
                    );
                    let cmd = if sudo {
                        format!("sudo -S -p '' -E cat {}", crate::util::shell_quote(&remote))
                    } else {
                        format!("cat {}", crate::util::shell_quote(&remote))
                    };
                    let (tx, mut rx) = tokio::sync::mpsc::channel::<String>(64);
                    let (_stx, srx) = tokio::sync::mpsc::channel(4);
                    let req = crate::ssh::ExecRequest {
                        command: cmd,
                        stdin_data: if sudo {
                            m.login_password()
                                .map(|p| format!("{p}\n"))
                                .unwrap_or_default()
                        } else {
                            String::new()
                        },
                        pty: false,
                        timeout: std::time::Duration::from_secs(120),
                        no_output_watchdog: None,
                        cancel: None,
                    };
                    let outcome = g.exec_stream(&req, tx, srx).await?;
                    let mut text = String::new();
                    while let Some(chunk) = rx.recv().await {
                        text.push_str(&chunk);
                    }
                    anyhow::ensure!(
                        outcome.ok(),
                        "sudo 读取 {remote} 失败: {}",
                        outcome.summary()
                    );
                    Ok(text.into_bytes())
                }
            }
        }
        .await;
        match result {
            Ok(bytes) => {
                let hint = remote.rsplit('/').next().unwrap_or("download.bin").to_string();
                let _ = events.send(crate::jobs::JobEvent::FilePulled {
                    machine_id: mid,
                    hint,
                    data: bytes,
                });
            }
            Err(e) => {
                let _ = events.send(crate::jobs::JobEvent::Log {
                    machine_id: mid,
                    job_id: 0,
                    text: format!("[ERROR] 拉取失败: {e}\n"),
                });
            }
        }
    });
}

fn human_size(n: usize) -> String {
    if n >= 1024 * 1024 {
        format!("{:.1}MB", n as f64 / 1024.0 / 1024.0)
    } else if n >= 1024 {
        format!("{:.1}KB", n as f64 / 1024.0)
    } else {
        format!("{n}B")
    }
}

// ---- 定时巡检 ----

fn render_patrol(app: &mut App, ui: &mut egui::Ui) {
    ui.heading("定时巡检");
    ui.label(egui::RichText::new("按间隔对所有机器自动跑「探测 + 连通性体检」；结果写日志，异常时弹提示。软件运行期间有效。").weak());
    ui.separator();
    let mut enabled = app.state.patrol.enabled;
    if ui.checkbox(&mut enabled, "启用定时巡检").changed() {
        app.state.patrol.enabled = enabled;
        app.mark_dirty();
    }
    ui.horizontal(|ui| {
        ui.label("间隔（分钟）：");
        let mut mins = app.state.patrol.interval_min;
        if ui.add(egui::DragValue::new(&mut mins).range(1..=1440).speed(0.5)).changed() {
            app.state.patrol.interval_min = mins;
            app.mark_dirty();
        }
        ui.separator();
        let next_in = app
            .patrol_last_run
            .elapsed()
            .as_secs()
            .saturating_sub(0);
        let remain = (app.state.patrol.interval_min as u64 * 60).saturating_sub(next_in);
        if enabled {
            ui.label(format!("下次巡检：约 {} 分钟后", remain / 60 + 1));
        }
        if ui.button("立即巡检一次").clicked() {
            app.run_patrol_once();
        }
    });
    ui.separator();
    ui.label("巡检内容 = 向导的「探测 + 连通性体检」：发行版识别 + 直连/代理出网测试。");
    ui.label(egui::RichText::new("巡检期间机器步骤状态里的「探测」会刷新；成功不弹提示（避免打扰），失败标红并弹提示。").weak());
}

// ---------- 虚拟机缓存维护 ----------

fn render_vm_cache(app: &mut App, ui: &mut egui::Ui) {
    ui.heading("虚拟机缓存维护");
    ui.label(
        egui::RichText::new(
            "查看 KVM 宿主机上已下载的云镜像缓存（/var/lib/libvirt/images/.cache-*）：\
             文件名、系统名/版本、架构、格式、下载时间、实际大小、虚拟容量、校验结果与路径；\
             含 .part 未完成残留。下载时若源站提供 <镜像>.CHECKSUM / .CHECKSUM.asc 会一并缓存，\
             列表按 CHECKSUM 比对哈希（.asc 仅提示存在，不做 GPG 验签）。\
             删除只清理缓存及其校验文件，不动已有虚拟机磁盘。",
        )
        .weak(),
    );
    ui.separator();

    if app.ops.vm_cache_sel.is_empty() {
        app.ops.vm_cache_sel = app.selected.clone().unwrap_or_default();
    }
    let mid = app.ops.vm_cache_sel.clone();
    ui.horizontal(|ui| {
        ui.label("宿主机：");
        machine_combo(ui, "vmcache_machine", &app.state.machines, &mut app.ops.vm_cache_sel);
        if ui.button("刷新").on_hover_text("拉取所选机器上的最新缓存清单").clicked() {
            if mid.is_empty() {
                app.toast("请先选择一台 KVM 宿主机");
            } else {
                app.ops.vm_cache_loading.insert(format!("{mid}:list"));
                run_vm_cache_cmd(app, &mid, "cache-list", "虚拟机缓存列表", "ops-vmcache-list");
            }
        }
        if let Some(rows) = app.ops.vm_cache_data.get(&mid) {
            let total: u64 = rows.iter().filter_map(|r| r.bytes.parse::<u64>().ok()).sum();
            ui.label(format!("{} 个缓存，合计 {}", rows.len(), human_size(total as usize)));
        }
    });
    if mid.is_empty() {
        ui.label("选择机器后点「刷新」");
        return;
    }
    let loading = app.ops.vm_cache_loading.contains(&format!("{mid}:list"));
    if loading {
        ui.label("正在拉取缓存清单…");
    }
    let rows = app.ops.vm_cache_data.get(&mid).cloned().unwrap_or_default();
    if rows.is_empty() && !loading {
        ui.label("（暂无缓存，或尚未刷新）");
        return;
    }
    egui::ScrollArea::vertical().max_height(560.0).show(ui, |ui| {
        egui::Grid::new(("vm_cache", mid.as_str()))
            .num_columns(10)
            .spacing([10.0, 4.0])
            .show(ui, |ui| {
                ui.label(egui::RichText::new("文件名").strong());
                ui.label(egui::RichText::new("系统").strong());
                ui.label(egui::RichText::new("版本").strong());
                ui.label(egui::RichText::new("架构").strong());
                ui.label(egui::RichText::new("格式").strong());
                ui.label(egui::RichText::new("时间").strong());
                ui.label(egui::RichText::new("大小").strong());
                ui.label(egui::RichText::new("虚拟容量").strong());
                ui.label(egui::RichText::new("校验").strong());
                ui.label(egui::RichText::new("操作").strong());
                ui.end_row();

                for r in &rows {
                    ui.label(&r.name).on_hover_text(&r.path);
                    ui.label(&r.os);
                    ui.label(&r.version);
                    ui.label(&r.arch);
                    ui.label(&r.format);
                    ui.label(&r.mtime);
                    ui.label(&r.size).on_hover_text(format!(
                        "{} bytes (epoch {})", r.bytes, r.epoch
                    ));
                    ui.label(&r.vsize);
                    let (verify_text, verify_color) = match r.verify.as_str() {
                        "ok" => (
                            if r.sig == "yes" { "通过（含 .asc）" } else { "通过" },
                            egui::Color32::from_rgb(70, 180, 100),
                        ),
                        "mismatch" => ("不匹配", egui::Color32::from_rgb(230, 80, 70)),
                        "no-checksum" => (
                            if r.sig == "yes" { "无 CHECKSUM（有 .asc）" } else { "无校验文件" },
                            egui::Color32::GRAY,
                        ),
                        "unsupported" => ("无法校验", egui::Color32::from_rgb(230, 130, 60)),
                        "partial" => ("未完成", egui::Color32::GRAY),
                        _ => ("-", egui::Color32::GRAY),
                    };
                    ui.label(egui::RichText::new(verify_text).color(verify_color))
                        .on_hover_text("对照同目录 <镜像>.CHECKSUM 比对哈希（SHA256/SHA512 等）；.asc 仅检查是否存在");
                    if ui
                        .small_button("删除")
                        .on_hover_text(format!("删除缓存 {}", r.name))
                        .clicked()
                    {
                        let args = format!("cache-delete {}", crate::util::shell_quote(&r.name));
                        run_vm_cache_cmd(
                            app,
                            &mid,
                            &args,
                            &format!("删除缓存 {}", r.name),
                            "ops-vmcache-del",
                        );
                    }
                    ui.end_row();
                }
            });
    });
}

// ---------- 测试 ----------

#[cfg(test)]
mod tests {
    use super::*;

    // REG_STATUS_CMD 的行格式：容器原生管道行 + DU/REPO/REGDOWN/CACHEUP 标记行
    #[test]
    fn parse_vm_cache_list_rows() {
        let out = concat!(
            "[warn] something\n",
            "---VM-CACHE---\n",
            ".cache-Fedora-Cloud-Base-Generic-44-1.6.x86_64.qcow2|Fedora Cloud|44|x86_64|",
            "qcow2|2026-12-25 10:20:30|580M|608174080|10G|1766640000|",
            "/var/lib/libvirt/images/.cache-Fedora-Cloud-Base-Generic-44-1.6.x86_64.qcow2|ok|yes\n",
            ".cache-old.img|Ubuntu|24.04|x86_64|img|-|1G|1000000000|2G|1700000000|",
            "/var/lib/libvirt/images/.cache-old.img\n",
            "vm1.qcow2|Unknown|-|-|qcow2|-|-|-|-|-|/var/lib/libvirt/images/vm1.qcow2\n"
        );
        let rows = parse_vm_cache_list(out);
        assert_eq!(rows.len(), 2, "只收 .cache-* 行");
        assert_eq!(rows[0].name, ".cache-Fedora-Cloud-Base-Generic-44-1.6.x86_64.qcow2");
        assert_eq!(rows[0].os, "Fedora Cloud");
        assert_eq!(rows[0].version, "44");
        assert_eq!(rows[0].size, "580M");
        assert_eq!(rows[0].vsize, "10G");
        assert_eq!(rows[0].epoch, "1766640000");
        assert_eq!(rows[0].verify, "ok");
        assert_eq!(rows[0].sig, "yes");
        assert_eq!(rows[1].verify, "-", "旧版 11 列输出缺校验列时不丢行");
        assert_eq!(rows[1].sig, "-");
        assert!(parse_vm_cache_list("no marker here").is_empty());
    }

    #[test]
    fn parse_registry_status_basic() {
        let out = "junk\n---OPS:REG-STATUS---\nregistry|registry:3.1.4|Up 10 minutes|0.0.0.0:5000->5000/tcp\n\
                   registry-cache|registry:3.1.4|Up 10 minutes|0.0.0.0:5001->5000/tcp\n\
                   DU|/data/registry|1.2G\nDU|/data/registry-cache|300M\n\
                   REPO|redis|7-alpine 6-alpine\nREPO|nginx|1.25\nREPO|empty|\nCACHEUP|5001\n\n";
        let d = parse_registry_status(out);
        assert_eq!(d.containers.len(), 2);
        assert_eq!(d.containers[0].name, "registry");
        assert_eq!(d.containers[0].image, "registry:3.1.4");
        assert_eq!(d.dus.len(), 2);
        assert_eq!(d.dus[1].size, "300M");
        assert_eq!(d.repos.len(), 3);
        assert_eq!(d.repos[0].tags, "7-alpine 6-alpine");
        assert_eq!(d.repos[2].tags, "", "空 tags 保留为空串（UI 显示 无 tag）");
        assert!(d.down.is_none());
        assert!(d.cache_up);
    }

    #[test]
    fn parse_registry_status_down() {
        let out = "---OPS:REG-STATUS---\nREGDOWN|:5000 /v2/ 无响应（私服没起？防火墙放行 5000 了？）\n";
        let d = parse_registry_status(out);
        assert!(d.containers.is_empty());
        assert_eq!(d.down.as_deref(), Some(":5000 /v2/ 无响应（私服没起？防火墙放行 5000 了？）"));
        assert!(!d.cache_up);
    }

    #[test]
    fn parse_docker_ps_basic() {
        let out = "junk\n---OPS:DOCKER-PS---\nweb1|running|Up 2 hours|nginx:1.27|blog\ndb|exited|Exited (0) 3 days ago|postgres:16|\n\n";
        let v = parse_docker_ps(out);
        assert_eq!(v.len(), 2);
        assert_eq!(v[0].name, "web1");
        assert_eq!(v[0].state, "running");
        assert_eq!(v[1].image, "postgres:16");
        // 第 5 字段 = compose 项目标签；空 = 非 compose 容器
        assert_eq!(v[0].project, "blog");
        assert_eq!(v[1].project, "");
    }

    #[test]
    fn parse_docker_images_basic() {
        let out = "---OPS:DOCKER-IMAGES---\nnginx:1.27|187MB|3 days ago\nredis:7|116MB|2 weeks ago";
        let v = parse_docker_images(out);
        assert_eq!(v.len(), 2);
        assert_eq!(v[0].repo, "nginx:1.27");
        assert_eq!(v[1].size, "116MB");
    }

    #[test]
    fn parse_compose_ls_basic() {
        let out = "junk\n---OPS:COMPOSE---\nCOMPOSENO|插件不可用\n\
                   proj|blog|2|3|web,api,db|/root/blog|/root/blog/docker-compose.yml\n\
                   proj|tools|0|1|cron|/root/tools|/root/tools/compose.yaml\n\
                   bash: docker: command not found\n";
        let (warn, projs) = parse_compose_ls(out);
        assert_eq!(warn.as_deref(), Some("插件不可用"));
        assert_eq!(projs.len(), 2);
        assert_eq!(projs[0].name, "blog");
        assert_eq!(projs[0].running, 2);
        assert_eq!(projs[0].total, 3);
        assert_eq!(projs[0].containers, "web,api,db");
        assert_eq!(projs[0].workdir, "/root/blog");
        assert_eq!(projs[0].config_files, "/root/blog/docker-compose.yml");
        // 按名字排序（大小写不敏感）
        assert_eq!(projs[1].name, "tools");
        assert_eq!(projs[1].running, 0);
        assert_eq!(projs[1].total, 1);
    }

    #[test]
    fn parse_svc_list_joins_units_and_files() {
        let out = "junk\n\
                   ---OPS:SVC-UNITS---\n\
                   ssh.service loaded active running OpenSSH server daemon\n\
                   docker.service loaded failed failed Docker Application Container Engine\n\
                   user@1000.service loaded active running User Manager for UID 1000\n\
                   ghost.service not-found inactive dead ghost.service\n\
                   ---OPS:SVC-FILES---\n\
                   ssh.service enabled\n\
                   docker.service enabled\n\
                   backup.service disabled\n\
                   auditd.service static\n";
        let rows = parse_svc_list(out);
        // files ∪ units = ssh/docker/user@1000/ghost/backup/auditd 共 6 行；运行中（active）排最前
        assert_eq!(rows.len(), 6);
        assert_eq!(rows[0].unit, "ssh.service");
        let get = |n: &str| rows.iter().find(|r| r.unit == n).expect("row");
        let ssh = get("ssh.service");
        assert_eq!(ssh.load, "loaded");
        assert_eq!(ssh.active, "active");
        assert_eq!(ssh.sub, "running");
        assert_eq!(ssh.enabled, "enabled");
        assert_eq!(ssh.desc, "OpenSSH server daemon");
        // not-found：unit 文件不在磁盘上（依赖引用残留），LOAD 列要透传给 UI 做标记
        let ghost = get("ghost.service");
        assert_eq!(ghost.load, "not-found");
        assert_eq!(ghost.active, "inactive");
        // 只在 unit-files 里、未加载的服务：load/active/sub = "-"，enabled 有值
        let backup = get("backup.service");
        assert_eq!(backup.load, "-");
        assert_eq!(backup.active, "-");
        assert_eq!(backup.enabled, "disabled");
        assert_eq!(get("auditd.service").enabled, "static");
        // 排序：active 的 2 行在最前；failed/not-found/未加载的按名字排在后
        assert_eq!(rows.iter().take(2).all(|r| r.active == "active"), true);
        assert_eq!(get("docker.service").active, "failed");
    }

    #[test]
    fn parse_ps_comm_with_spaces_and_short_rows() {
        let out = "---OPS:PS---\n\
                   1 0 root 0.1 0.3 20480 Ss 5-03:11 systemd\n\
                   812 1 huang 12.5 1.2 102400 Sl 2-14:03 tmux: server\n\
                   truncated\n\n";
        let v = parse_ps(out);
        assert_eq!(v.len(), 2);
        assert_eq!(v[0].pid, "1");
        assert_eq!(v[0].comm, "systemd");
        // comm 含空格：余列吸收
        assert_eq!(v[1].comm, "tmux: server");
        assert_eq!(v[1].cpu, "12.5");
    }

    #[test]
    fn parse_k8s_nodes() {
        let json = r#"{"kind":"List","apiVersion":"v1","items":[
            {"metadata":{"name":"master"},"status":{"conditions":[{"type":"Ready","status":"True"}],"nodeInfo":{"kubeletVersion":"v1.34.1"},"addresses":[{"type":"InternalIP","address":"192.168.122.10"}]}},
            {"metadata":{"name":"worker1"},"status":{"conditions":[{"type":"Ready","status":"False"}],"nodeInfo":{"kubeletVersion":"v1.34.1"},"addresses":[{"type":"InternalIP","address":"192.168.122.11"}]}}
        ]}"#;
        let out = format!("---OPS:K8S-NODES---\n{json}");
        let mut data = K8sData::default();
        parse_k8s(&out, "nodes", &mut data);
        assert_eq!(data.nodes.len(), 2);
        assert!(data.nodes[0].ready);
        assert!(!data.nodes[1].ready);
        assert_eq!(data.nodes[0].ip, "192.168.122.10");
        assert_eq!(data.nodes[1].version, "v1.34.1");
    }

    #[test]
    fn parse_k8s_pods_and_events() {
        let pods = r#"{"items":[
            {"metadata":{"namespace":"kube-system","name":"etcd-master"},"status":{"phase":"Running","containerStatuses":[{"ready":true,"restartCount":2},{"ready":true,"restartCount":0}]},"spec":{"nodeName":"master"}},
            {"metadata":{"namespace":"default","name":"web"},"status":{"phase":"Pending"},"spec":{"nodeName":"worker1"}}
        ]}"#;
        let mut data = K8sData::default();
        parse_k8s(&format!("---OPS:K8S-PODS---\n{pods}"), "pods", &mut data);
        assert_eq!(data.pods.len(), 2);
        assert_eq!(data.pods[0].ready, "2/2");
        assert_eq!(data.pods[0].restarts, 2);
        assert_eq!(data.pods[1].status, "Pending");

        let events = r#"{"items":[
            {"reason":"BackOff","involvedObject":{"name":"web-xxx"},"message":"Back-off restarting","count":5,"lastTimestamp":"2026-12-16T10:00:00Z"}
        ]}"#;
        parse_k8s(&format!("---OPS:K8S-EVENTS---\n{events}"), "events", &mut data);
        assert_eq!(data.events.len(), 1);
        assert_eq!(data.events[0].reason, "BackOff");
        assert_eq!(data.events[0].count, "5");
    }

    #[test]
    fn parse_k8s_svc_deploy() {
        let svc = r#"{"items":[
            {"metadata":{"namespace":"default","name":"kubernetes"},"spec":{"type":"ClusterIP","clusterIP":"10.96.0.1","ports":[]}},
            {"metadata":{"namespace":"default","name":"nginx"},"spec":{"type":"NodePort","clusterIP":"10.96.0.50","ports":[{"port":80,"nodePort":30080,"protocol":"TCP"}]}}
        ]}"#;
        let mut data = K8sData::default();
        parse_k8s(&format!("---OPS:K8S-SVC---\n{svc}"), "svc", &mut data);
        assert_eq!(data.svcs.len(), 2);
        assert_eq!(data.svcs[1].ports, "80:30080/TCP");

        let dep = r#"{"items":[
            {"metadata":{"namespace":"default","name":"web"},"spec":{"replicas":3},"status":{"readyReplicas":2},"spec2":{},"templatePlaceholder":0}
        ]}"#;
        // 注意：deploy 的 images 取 /spec/template/spec/containers
        let dep_full = r#"{"items":[
            {"metadata":{"namespace":"default","name":"web"},"spec":{"replicas":3,"template":{"spec":{"containers":[{"image":"nginx:1.27"},{"image":"sidecar:1"}]}}},"status":{"readyReplicas":2}}
        ]}"#;
        parse_k8s(&format!("---OPS:K8S-DEPLOY---\n{dep}"), "deploy", &mut data);
        parse_k8s(&format!("---OPS:K8S-DEPLOY---\n{dep_full}"), "deploy", &mut data);
        assert_eq!(data.deploys.len(), 1);
        assert_eq!(data.deploys[0].ready, "2/3");
        assert_eq!(data.deploys[0].images, "nginx:1.27,sidecar:1");
    }
}



#[cfg(test)]
mod sysstat_tests {
    use super::*;

    #[test]
    fn sysstat_toggle_cancels_and_finish_is_id_guarded() {
        let mut st = SysStat::default();
        // 开启不做取消
        assert_eq!(st.toggle(), None);
        assert!(st.on);

        // 采样在途
        st.inflight = true;
        st.last = Some(std::time::Instant::now());
        st.job_id = Some(7);
        st.last_err = "旧错误".into();

        // 停止：返回在途 id 供精确取消，清掉在途状态与错误
        assert_eq!(st.toggle(), Some(7));
        assert!(!st.on);
        assert!(!st.inflight);
        assert!(st.last.is_none());
        assert!(st.job_id.is_none());
        assert!(st.last_err.is_empty());

        // 被取消的旧作业 7 迟到收尾：不能误清新一轮（id=9）的状态
        st.on = true;
        st.inflight = true;
        st.job_id = Some(9);
        st.finish(7);
        assert!(st.inflight, "旧作业收尾不应清掉新一轮在途标记");
        assert_eq!(st.job_id, Some(9));

        // 当前作业 9 收尾：正常清理
        st.finish(9);
        assert!(!st.inflight);
        assert!(st.job_id.is_none());
    }

    #[test]
    fn sysstat_should_poll_throttle_and_watchdog() {
        let now = std::time::Instant::now();
        // 首次立即采
        assert!(sysstat_should_poll(None, false, now));
        // 在途时不重复下发
        assert!(!sysstat_should_poll(Some(now), true, now));
        // 距上次 <3s 不采
        assert!(!sysstat_should_poll(
            Some(now - SYSSTAT_POLL_INTERVAL + std::time::Duration::from_millis(500)),
            false,
            now
        ));
        // ≥3s 且不在途 → 采
        assert!(sysstat_should_poll(Some(now - SYSSTAT_POLL_INTERVAL), false, now));
        // 在途但未到看门狗 → 不采
        assert!(!sysstat_should_poll(
            Some(now - SYSSTAT_INFLIGHT_TIMEOUT + std::time::Duration::from_secs(1)),
            true,
            now
        ));
        // 在途且超过看门狗 → 放行重试（防永久卡死）
        assert!(sysstat_should_poll(Some(now - SYSSTAT_INFLIGHT_TIMEOUT), true, now));
        // 时钟回拨用 saturating_duration_since，不 panic
        assert!(!sysstat_should_poll(Some(now + std::time::Duration::from_secs(10)), true, now));
    }

    #[test]
    fn sysstat_cmd_quotes_markers_for_zsh() {
        // 回归：裸 ===CPU=== 在 zsh（含 oh-my-zsh）下触发 `=` 文件名展开，
        // 变成查找命令 `==CPU===` 而失败（198 上的现象）。每个分隔符必须单引号包裹。
        for marker in ["CPU", "MEM", "LOAD", "NET", "DISK"] {
            assert!(
                SYSSTAT_CMD.contains(&format!("echo '==={marker}==='")),
                "marker {marker} must be quoted in SYSSTAT_CMD: {SYSSTAT_CMD}"
            );
        }
        // 不能残留裸标记（引号只加在 echo 参数上，输出仍是 ===CPU=== 给 parse 切分）
        assert!(!SYSSTAT_CMD.contains("echo ==="), "unquoted marker in {SYSSTAT_CMD}");
    }

    #[test]
    fn parse_sysstat_sample() {
        let out = concat!(
            "===CPU===\ncpu  100 0 200 9000 100 0 0 0 0 0\n",
            "===MEM===\ntotal 8000000\navail 3000000\n",
            "===LOAD===\n0.52 0.58 0.59 2/456 123\n",
            "===NET===\n  lo: 100 1 0 0 0 0 0 0 100 1 0 0 0 0 0 0\n",
            "  eth0: 1000000 100 0 0 0 0 0 0 2000000 200 0 0 0 0 0 0\n",
            "===DISK===\n/dev/sda3 102400000 20480000 81920000 20% /\n",
            "overlay 1000 500 500 50% /var/lib/docker\n"
        );
        let s = parse_sysstat(&out).expect("应解析成功");
        // cpu 总时间 = 100+0+200+9000+100 = 9400；idle = 9000+100 = 9100
        assert_eq!(s.cpu_total, 9400);
        assert_eq!(s.cpu_idle, 9100);
        assert_eq!(s.mem_total, 8_000_000 * 1024);
        assert_eq!(s.mem_used, 5_000_000 * 1024);
        assert!((s.load1 - 0.52).abs() < 1e-4);
        // lo 被排除，只累计物理网卡
        assert_eq!(s.rx_bytes, 1_000_000);
        assert_eq!(s.tx_bytes, 2_000_000);
        // 两块挂载：根分区 20%、docker overlay 50%
        assert_eq!(s.disks.len(), 2);
        assert_eq!(s.disks[0], ("/".to_string(), 20.0));
        assert_eq!(s.disks[1], ("/var/lib/docker".to_string(), 50.0));
    }

    #[test]
    fn sysstat_series_derive_and_garbage() {
        // 乱输出 → None
        assert!(parse_sysstat("command not found").is_none());
        // 相邻两点做差：cpu 9000→9500（500 中 idle 走 480）→ 使用率 4%
        let mut hist = std::collections::VecDeque::new();
        let mut a = parse_sysstat(
            "===CPU===\ncpu  100 0 200 9000 100 0 0 0 0 0\n===MEM===\ntotal 1000000\navail 500000\n===LOAD===\n0.1 0 0 1 1\n===NET===\n  eth0: 1000000 1 0 0 0 0 0 0 500000 1 0 0 0 0 0 0\n===DISK===\n/dev/sda1 100 50 50 50% /\n",
        )
        .unwrap();
        a.at_unix = 100;
        let mut b = parse_sysstat(
            "===CPU===\ncpu  120 0 200 9480 100 0 0 0 0 0\n===MEM===\ntotal 1000000\navail 400000\n===LOAD===\n0.2 0 0 1 1\n===NET===\n  eth0: 3100000 1 0 0 0 0 0 0 1000000 1 0 0 0 0 0 0\n===DISK===\n/dev/sda1 100 50 50 50% /\n",
        )
        .unwrap();
        b.at_unix = 103; // 3 秒间隔
        SysSample::push(&mut hist, a, 150);
        SysSample::push(&mut hist, b.clone(), 150);
        let cpu = SysSample::cpu_series(&hist);
        assert_eq!(cpu.len(), 1);
        assert!((cpu[0] - 4.0).abs() < 1e-3, "cpu 使用率应为 4%，得到 {}", cpu[0]);
        let (rx, tx) = SysSample::net_series(&hist);
        // (3100000-1000000)/3s/1024 ≈ 684 KB/s；(1000000-500000)/3s/1024 ≈ 163 KB/s
        assert_eq!(rx[0], 684.0);
        assert_eq!(tx[0], 163.0);
        // 环容量：超过 cap 丢弃最旧的
        for i in 0..200 {
            let mut s = b.clone();
            s.at_unix = i;
            SysSample::push(&mut hist, s, 150);
        }
        assert_eq!(hist.len(), 150);
    }
}


#[cfg(test)]
mod action_tests {
    use super::*;

    #[test]
    fn action_run_lifecycle() {
        let mut st = OpsState::default();
        // 未登记的动作：查不到状态
        assert!(action_state_in(&st, "m1", "磁盘用量").is_none());
        // 登记执行中 → 落定成功
        record_action_start_st(&mut st, "m1", "磁盘用量");
        assert_eq!(action_state_in(&st, "m1", "磁盘用量"), Some(ActionStatus::Running));
        record_action_end_st(&mut st, "m1", "磁盘用量", true);
        assert_eq!(action_state_in(&st, "m1", "磁盘用量"), Some(ActionStatus::Ok));
        // 失败落定
        record_action_start_st(&mut st, "m1", "系统日志 200 行");
        record_action_end_st(&mut st, "m1", "系统日志 200 行", false);
        assert_eq!(action_state_in(&st, "m1", "系统日志 200 行"), Some(ActionStatus::Failed));
        // 未登记过的动作不误写（record_end 守卫）
        record_action_end_st(&mut st, "m1", "从没点过的动作", true);
        assert!(action_state_in(&st, "m1", "从没点过的动作").is_none());
        // 按 机器|动作 作键：不同机器的同名动作互不串扰
        record_action_start_st(&mut st, "m2", "磁盘用量");
        assert_eq!(action_state_in(&st, "m2", "磁盘用量"), Some(ActionStatus::Running));
        assert_eq!(action_state_in(&st, "m1", "磁盘用量"), Some(ActionStatus::Ok));
    }
}

#[cfg(test)]
mod k8s_panel_tests {
    use super::*;

    #[test]
    fn cluster_cp_prefers_control_plane() {
        use crate::model::Machine;
        let mut cp = Machine::new("cp", "10.0.0.1");
        cp.role = crate::model::Role::ControlPlane;
        cp.cluster_id = Some("c1".into());
        let mut w1 = Machine::new("zz", "10.0.0.2");
        w1.cluster_id = Some("c1".into());
        let mut other = Machine::new("other", "10.0.0.3");
        other.cluster_id = Some("c2".into());
        let ms = vec![w1.clone(), other.clone(), cp.clone()];
        assert_eq!(k8s_cluster_cp(&ms, "c1"), Some(cp.id.clone()), "控制面优先于同集群 worker");
        assert_eq!(k8s_cluster_cp(&ms, "c2"), Some(other.id.clone()));
        assert_eq!(k8s_cluster_cp(&ms, "c9"), None, "空集群没有执行机");
        // 无控制面的集群：回退第一个成员（按名字排）
        w1.role = crate::model::Role::ControlPlane;
        let mut w2 = Machine::new("aa", "10.0.0.4");
        w2.cluster_id = Some("c3".into());
        w2.role = crate::model::Role::Worker;
        let ms = vec![w1, w2.clone()];
        assert_eq!(k8s_cluster_cp(&ms, "c3"), Some(w2.id));
    }
}
