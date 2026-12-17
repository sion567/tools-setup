//! 运维台：Ad-hoc 命令、K8s 面板、Docker 面板、集群维护、文件分发、定时巡检。
//!
//! 数据拉取统一模式：组合命令带 `---OPS:<WHAT>---` 标记，k8s 用 `-o json`（serde 解析），
//! docker 用 `--format` 竖线分隔；解析结果缓存在 OpsState，按机器隔离。

use crate::app::App;
use serde_json::Value;
use std::collections::{BTreeMap, BTreeSet};

// ---------- 子页 ----------
#[derive(Clone, Copy, PartialEq, Eq)]
pub enum OpsSub {
    Adhoc,
    K8s,
    Docker,
    Maint,
    Files,
    Patrol,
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

// ---------- Docker 数据 ----------
#[derive(Clone, Debug)]
pub struct CtrRow {
    pub name: String,
    pub state: String,
    pub status: String,
    pub image: String,
}

#[derive(Clone, Debug)]
pub struct ImgRow {
    pub repo: String,
    pub size: String,
    pub created: String,
}

#[derive(Clone, Default)]
pub struct DockerData {
    pub containers: Vec<CtrRow>,
    pub images: Vec<ImgRow>,
}

// ---------- 状态 ----------
#[derive(Default)]
pub struct OpsState {
    pub sub: Option<OpsSub>, // None = 首次进入，默认 Adhoc
    pub adhoc_sel: String,
    pub adhoc_batch: BTreeSet<String>,
    pub adhoc_cmd: String,
    pub adhoc_sudo: bool,
    pub adhoc_timeout_secs: u64,
    pub adhoc_history: Vec<String>,
    pub k8s_sel: String,
    pub k8s_data: BTreeMap<String, K8sData>,
    pub k8s_loading: BTreeSet<String>, // "mid:what"
    pub k8s_scale_draft: BTreeMap<String, i64>, // "ns/name" -> 目标副本
    pub k8s_logs_view: Option<(String, String)>, // (标题, 内容)
    pub docker_sel: String,
    pub docker_data: BTreeMap<String, DockerData>,
    pub docker_loading: BTreeSet<String>,
    pub files_push_local: String,
    pub files_push_remote: String,
    pub files_pull_remote: String,
    pub files_pull_machine: String,
    pub files_targets: BTreeSet<String>,
    pub files_pulled: Option<(String, Vec<u8>)>, // (默认文件名, 内容) → UI 线程弹保存框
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
    "echo '---OPS:DOCKER-PS---'; docker ps -a --format '{{.Names}}|{{.State}}|{{.Status}}|{{.Image}}' 2>&1";
pub const DOCKER_IMAGES_CMD: &str =
    "echo '---OPS:DOCKER-IMAGES---'; docker images --format '{{.Repository}}:{{.Tag}}|{{.Size}}|{{.CreatedSince}}' 2>&1";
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
            let p: Vec<&str> = t.splitn(4, '|').collect();
            if p.len() < 4 {
                return None;
            }
            Some(CtrRow {
                name: p[0].trim().into(),
                state: p[1].trim().into(),
                status: p[2].trim().into(),
                image: p[3].trim().into(),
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

// ---------- 作业完成处理（handle_finished 里 ops- 前缀统一入口） ----------

pub fn handle_ops_finished(app: &mut App, tag: &str, mid: &str, out: &str, ok: bool) {
    match tag {
        "ops-k8s-nodes" | "ops-k8s-pods" | "ops-k8s-svc" | "ops-k8s-deploy" | "ops-k8s-events" => {
            let what = tag.trim_start_matches("ops-k8s-");
            app.ops.k8s_loading.remove(&format!("{mid}:{what}"));
            let entry = app.ops.k8s_data.entry(mid.to_string()).or_default();
            parse_k8s(out, what, entry);
        }
        "ops-k8s-logs" => {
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
        "ops-file" => { /* 结果已写日志 */ }
        _ => {}
    }
    let _ = ok;
}

// ---------- 通用启动器 ----------

/// 在机器上跑一条运维命令（走 sudo 包装与预喂密码，同 launch_step 的约定）
pub fn run_ops_cmd(app: &mut App, machine_id: &str, title: &str, inner: &str, tag: &str, timeout_secs: u64) {
    let Some(m) = app.state.machine(machine_id).cloned() else { return };
    let use_sudo = !m.root_login();
    let cmd = crate::steps::schema::wrap_final(inner, use_sudo, false);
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
    app.spawn_raw(m, title.to_string(), tag.to_string(), req, vec![]);
}

// ---------- 渲染 ----------

fn record_adhoc_history(app: &mut App, cmd: &str) {
    let cmd = cmd.trim().to_string();
    if cmd.is_empty() {
        return;
    }
    let h = &mut app.ops.adhoc_history;
    h.retain(|x| x != &cmd);
    h.insert(0, cmd);
    h.truncate(20);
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
            (OpsSub::K8s, "K8s 运维"),
            (OpsSub::Docker, "Docker 运维"),
            (OpsSub::Maint, "集群维护"),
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
    match app.ops.sub.unwrap() {
        OpsSub::Adhoc => render_adhoc(app, ui),
        OpsSub::K8s => render_k8s(app, ui),
        OpsSub::Docker => render_docker(app, ui),
        OpsSub::Maint => render_maint(app, ui),
        OpsSub::Files => render_files(app, ui),
        OpsSub::Patrol => render_patrol(app, ui),
    }

    // Pod 日志查看窗
    if let Some((title, body)) = app.ops.k8s_logs_view.clone() {
        let mut open = true;
        egui::Window::new(title)
            .open(&mut open)
            .resizable(true)
            .default_width(860.0)
            .default_height(520.0)
            .show(ui.ctx(), |ui| {
                egui::ScrollArea::vertical().auto_shrink([false, false]).show(ui, |ui| {
                    let mut text = body.clone();
                    ui.add(egui::TextEdit::multiline(&mut text).code_editor());
                });
                if ui.button("关闭").clicked() {
                    app.ops.k8s_logs_view = None;
                }
            });
        if !open {
            app.ops.k8s_logs_view = None;
        }
    }
}

fn machine_combo(ui: &mut egui::Ui, id_salt: &str, names: &[(String, String)], sel: &mut String) {
    egui::ComboBox::from_id_salt(id_salt)
        .selected_text(
            names
                .iter()
                .find(|(id, _)| id == sel)
                .map(|(_, n)| n.as_str())
                .unwrap_or("选择机器…"),
        )
        .show_ui(ui, |ui| {
            for (id, name) in names.iter() {
                ui.selectable_value(sel, id.clone(), name);
            }
        });
}

// ---- 命令台 ----

fn render_adhoc(app: &mut App, ui: &mut egui::Ui) {
    let machine_names: Vec<(String, String)> =
        app.state.machines.iter().map(|m| (m.id.clone(), m.name.clone())).collect();
    ui.heading("Ad-hoc 命令台");
    ui.label(egui::RichText::new("对单台机器或勾选的一批机器并行执行任意命令；输出进底部日志面板").weak());
    ui.separator();

    if app.ops.adhoc_sel.is_empty() {
        app.ops.adhoc_sel = app.selected.clone().unwrap_or_default();
    }
    ui.horizontal(|ui| {
        ui.label("单机：");
        machine_combo(ui, "adhoc_machine", &machine_names, &mut app.ops.adhoc_sel);
        ui.separator();
        ui.label("批量：");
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

    // 批量勾选列表
    egui::ScrollArea::vertical().id_salt("adhoc_batch").max_height(110.0).show(ui, |ui| {
        let machines: Vec<(String, String)> =
            app.state.machines.iter().map(|m| (m.id.clone(), m.name.clone())).collect();
        ui.horizontal_wrapped(|ui| {
            for (id, name) in &machines {
                let mut on = app.ops.adhoc_batch.contains(id);
                if ui.checkbox(&mut on, name).changed() {
                    if on {
                        app.ops.adhoc_batch.insert(id.clone());
                    } else {
                        app.ops.adhoc_batch.remove(id);
                    }
                }
            }
        });
    });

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
        ui.label("超时(秒)");
        ui.add(egui::DragValue::new(&mut app.ops.adhoc_timeout_secs).range(15..=86400).speed(0.5));
        let run_enabled = !app.ops.adhoc_cmd.trim().is_empty();
        if ui
            .add_enabled(run_enabled, egui::Button::new(egui::RichText::new("在单机执行").strong()))
            .clicked()
        {
            let mid = app.ops.adhoc_sel.clone();
            let inner = app.ops.adhoc_cmd.trim().to_string();
            record_adhoc_history(app, &inner);
            run_ops_cmd(app, &mid, "Ad-hoc 命令", &inner, "adhoc", app.ops.adhoc_timeout_secs);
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
            let inner = app.ops.adhoc_cmd.trim().to_string();
            record_adhoc_history(app, &inner);
            for id in ids {
                run_ops_cmd(app, &id, "Ad-hoc 批量", &inner, "adhoc", app.ops.adhoc_timeout_secs);
            }
        }
        // 常用诊断（帮开发看问题的快捷填入）
        const DIAG: &[(&str, &str)] = &[
            ("磁盘/内存/负载 一览", "df -h; echo; free -h; echo; uptime"),
            ("CPU 占用 Top", "top -bn1 | head -20"),
            ("日志目录占用 Top", "du -sh /var/log/* 2>/dev/null | sort -rh | head -10"),
            ("最近系统报错", "journalctl -p err -n 50 --no-pager"),
            ("端口监听", "ss -tlnp"),
            ("失败的服务", "systemctl --failed"),
            ("内核消息", "dmesg -T | tail -30"),
            ("谁在吃磁盘", "du -h --max-depth=2 / 2>/dev/null | sort -rh | head -20"),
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
        // 快捷历史
        if !app.ops.adhoc_history.is_empty() {
            ui.separator();
            egui::ComboBox::from_id_salt("adhoc_history")
                .selected_text("历史")
                .show_ui(ui, |ui| {
                    for h in app.ops.adhoc_history.clone() {
                        if ui.selectable_label(false, h.as_str()).clicked() {
                            app.ops.adhoc_cmd = h;
                        }
                    }
                });
        }
    });
    if !app.ops.adhoc_cmd.trim().is_empty()
        && !app.ops.adhoc_history.contains(&app.ops.adhoc_cmd.trim().to_string())
    {
        // 回车执行时记历史；这里提供手动记录时机：点执行时
    }
    ui.separator();
    ui.label(egui::RichText::new("提示：输出在底部日志面板（按机器分页）；危险命令请先在单机验证").weak());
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

fn k8s_action(app: &mut App, mid: &str, title: &str, cmd: &str, confirm: Option<(String, String)>) {
    match confirm {
        None => run_ops_cmd(app, mid, title, cmd, "ops-act", 120),
        Some((dtitle, body)) => {
            app.confirm = Some(crate::app::ConfirmDialog {
                title: dtitle,
                body,
                yes_label: "确认执行".into(),
                action: crate::app::ConfirmAction::RunRawCmd {
                    machine_id: mid.to_string(),
                    title: title.to_string(),
                    command: cmd.to_string(),
                },
            });
        }
    }
}

fn render_k8s(app: &mut App, ui: &mut egui::Ui) {
    let machine_names: Vec<(String, String)> =
        app.state.machines.iter().map(|m| (m.id.clone(), m.name.clone())).collect();
    ui.horizontal(|ui| {
        ui.heading("K8s 运维");
        ui.label("控制面机器：");
        let _sel = k8s_machine_sel(app);
        machine_combo(ui, "k8s_panel_machine", &machine_names, &mut app.ops.k8s_sel);
        let mid = app.ops.k8s_sel.clone();
        for (what, label) in [("nodes", "节点"), ("pods", "Pods"), ("svc", "Services"), ("deploy", "Deployments"), ("events", "Events")] {
            let loading = app.ops.k8s_loading.contains(&format!("{mid}:{what}"));
            let btn = if loading { egui::Button::new("拉取中…") } else { egui::Button::new(format!("刷新 {label}")) };
            if ui.add_enabled(!loading, btn).clicked() {
                k8s_pull(app, &mid, what);
            }
        }
    });
    ui.label(egui::RichText::new("需要机器上有 kubectl（控制面默认有）；写操作会先弹确认").weak());
    ui.separator();

    let mid = app.ops.k8s_sel.clone();
    let Some(data) = app.ops.k8s_data.get(&mid).cloned() else {
        ui.label(egui::RichText::new("（点上面的按钮拉取数据）").weak());
        return;
    };

    // Deployments
    if !data.deploys.is_empty() {
        ui.heading("Deployments");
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

    // Pods
    if !data.pods.is_empty() {
        ui.heading(format!("Pods（{}）", data.pods.len()));
        egui::ScrollArea::vertical().id_salt("k8s_pods").max_height(220.0).show(ui, |ui| {
            egui::Grid::new(("k8s_pods", mid.as_str())).num_columns(7).spacing([10.0, 3.0]).show(ui, |ui| {
                for h in ["NS", "名称", "状态", "就绪", "重启", "节点", "操作"] {
                    ui.label(egui::RichText::new(h).weak());
                }
                ui.end_row();
                for p in &data.pods {
                    ui.label(p.ns.as_str());
                    ui.label(p.name.as_str());
                    let color = match p.status.as_str() {
                        "Running" => egui::Color32::from_rgb(70, 180, 100),
                        "Succeeded" | "Completed" => egui::Color32::GRAY,
                        _ => egui::Color32::from_rgb(230, 130, 60),
                    };
                    ui.label(egui::RichText::new(p.status.as_str()).color(color));
                    ui.label(p.ready.as_str());
                    if p.restarts > 0 {
                        ui.label(egui::RichText::new(p.restarts.to_string()).color(egui::Color32::from_rgb(230, 170, 60)));
                    } else {
                        ui.label("0");
                    }
                    ui.label(egui::RichText::new(p.node.as_str()).weak());
                    ui.horizontal(|ui| {
                        if ui.small_button("日志").clicked() {
                            let cmd = k8s_logs_cmd(&p.ns, &p.name);
                            run_ops_cmd(app, &mid, &format!("日志 {}", p.name), &cmd, "ops-k8s-logs", 60);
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
                    ui.end_row();
                }
            });
        });
        ui.separator();
    }

    // Nodes
    if !data.nodes.is_empty() {
        ui.heading("节点");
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

    // Services
    if !data.svcs.is_empty() {
        ui.heading("Services");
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

    // Events
    if !data.events.is_empty() {
        ui.heading(format!("近期 Events（{}）", data.events.len()));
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

// ---- Docker ----

fn render_docker(app: &mut App, ui: &mut egui::Ui) {
    let machine_names: Vec<(String, String)> =
        app.state.machines.iter().map(|m| (m.id.clone(), m.name.clone())).collect();
    ui.horizontal(|ui| {
        ui.heading("Docker 运维");
        ui.label("机器：");
        if app.ops.docker_sel.is_empty() {
            app.ops.docker_sel = app.selected.clone().unwrap_or_default();
        }
        machine_combo(ui, "docker_panel_machine", &machine_names, &mut app.ops.docker_sel);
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
            egui::Grid::new(("docker_ctrs", mid.as_str())).num_columns(6).spacing([10.0, 3.0]).show(ui, |ui| {
                for h in ["名称", "状态", "详情", "镜像", "", ""] {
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

// ---- 集群维护 ----

fn render_maint(app: &mut App, ui: &mut egui::Ui) {
    let machine_names: Vec<(String, String)> =
        app.state.machines.iter().map(|m| (m.id.clone(), m.name.clone())).collect();
    ui.heading("集群维护");
    ui.label(egui::RichText::new("在控制面机器上执行；输出见日志面板").weak());
    ui.separator();
    ui.horizontal(|ui| {
        ui.label("控制面：");
        let sel = k8s_machine_sel(app);
        machine_combo(ui, "maint_machine", &machine_names, &mut app.ops.k8s_sel);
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
    let mut rec = "sudo bash -c 'kubectl -n kube-system exec -i <etcd-pod> -- etcdctl --endpoints=https://127.0.0.1:2379 --cacert=/etc/kubernetes/pki/etcd/ca.crt --cert=/etc/kubernetes/pki/etcd/server.crt --key=/etc/kubernetes/pki/etcd/server.key snapshot restore /var/lib/etcd/snapshot-manual-<TS>.db'".to_string();
    ui.add(egui::TextEdit::multiline(&mut rec).code_editor().desired_rows(3));
    ui.label(egui::RichText::new("节点排水/恢复调度在「K8s 运维 → 节点」表格里操作").weak());
}

// ---- 文件分发/采集 ----

fn render_files(app: &mut App, ui: &mut egui::Ui) {
    let machine_names: Vec<(String, String)> =
        app.state.machines.iter().map(|m| (m.id.clone(), m.name.clone())).collect();
    ui.heading("文件分发 / 采集");
    ui.label(egui::RichText::new("分发：本机文件 → 勾选机器的目标路径（SFTP）；采集：远端文件拉回本机保存").weak());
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
        if ui.button("全选").clicked() {
            for m in &app.state.machines {
                app.ops.files_targets.insert(m.id.clone());
            }
        }
        if ui.button("清空").clicked() {
            app.ops.files_targets.clear();
        }
        ui.label(format!("已勾 {} 台", app.ops.files_targets.len()));
    });
    ui.horizontal_wrapped(|ui| {
        let machines: Vec<(String, String)> =
            app.state.machines.iter().map(|m| (m.id.clone(), m.name.clone())).collect();
        for (id, name) in &machines {
            let mut on = app.ops.files_targets.contains(id);
            if ui.checkbox(&mut on, name).changed() {
                if on {
                    app.ops.files_targets.insert(id.clone());
                } else {
                    app.ops.files_targets.remove(id);
                }
            }
        }
    });
    let can_push = !app.ops.files_push_local.is_empty()
        && !app.ops.files_push_remote.is_empty()
        && !app.ops.files_targets.is_empty();
    if ui.add_enabled(can_push, egui::Button::new(egui::RichText::new("分发到勾选机器").strong())).clicked() {
        push_file(app);
    }
    ui.separator();

    ui.heading("采集（拉回文件）");
    ui.horizontal(|ui| {
        ui.label("机器：");
        if app.ops.files_pull_machine.is_empty() {
            app.ops.files_pull_machine = app.selected.clone().unwrap_or_default();
        }
        machine_combo(ui, "files_pull_machine", &machine_names, &mut app.ops.files_pull_machine);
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
            g.download_file(&remote).await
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

// ---------- 测试 ----------

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parse_docker_ps_basic() {
        let out = "junk\n---OPS:DOCKER-PS---\nweb1|running|Up 2 hours|nginx:1.27\ndb|exited|Exited (0) 3 days ago|postgres:16\n\n";
        let v = parse_docker_ps(out);
        assert_eq!(v.len(), 2);
        assert_eq!(v[0].name, "web1");
        assert_eq!(v[0].state, "running");
        assert_eq!(v[1].image, "postgres:16");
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


