//! 资产台账导出：机器清单 + 探测现状 → CSV / Markdown。
//!
//! 数据只来自内存里的 Machine（含最近一次 ProbeReport），不另行连接机器——
//! 台账的时效性就是"上次探测"，导出前想刷新就先跑一轮探测/巡检。
//! 密码永不导出（本来就不落盘，这里也只写认证方式）。

use crate::model::Machine;

/// CSV 字段转义: 含逗号/引号/换行的值用引号包起来，内部引号翻倍
fn csv_field(v: &str) -> String {
    if v.contains(',') || v.contains('"') || v.contains('\n') || v.contains('\r') {
        format!("\"{}\"", v.replace('"', "\"\""))
    } else {
        v.to_string()
    }
}

fn bytes_gb(b: u64) -> String {
    if b == 0 {
        return String::new();
    }
    let gb = b as f64 / 1024.0 / 1024.0 / 1024.0;
    if gb >= 10.0 {
        format!("{:.0}G", gb)
    } else {
        format!("{:.1}G", gb)
    }
}

fn auth_label(m: &Machine) -> &'static str {
    match &m.auth {
        crate::model::AuthMethod::Password { .. } if m.is_root => "密码（root 直登）",
        crate::model::AuthMethod::Password { .. } => "密码（sudo）",
        crate::model::AuthMethod::KeyFile { .. } => "私钥",
    }
}

fn kvm_label(p: &crate::model::ProbeReport) -> String {
    if !p.kvm_installed {
        return "未安装".into();
    }
    let base = if p.libvirtd == "active" {
        "可用".to_string()
    } else {
        format!("libvirt {}", if p.libvirtd.is_empty() { "未运行" } else { &p.libvirtd })
    };
    match p.vm_count {
        Some(n) => format!("{base} · {n} 台 VM"),
        None => base,
    }
}

fn health_label(m: &Machine) -> String {
    let mut out = match m.health.as_ref() {
        Some(h) if h.direct_ok && h.proxy_ok => "直连√ 代理√".to_string(),
        Some(h) if h.direct_ok => "直连√ 代理×".to_string(),
        Some(h) if h.proxy_ok => "直连× 代理√".to_string(),
        Some(_) => "直连× 代理×".to_string(),
        None => "未体检".to_string(),
    };
    if m.conn_fail_at.is_some() {
        out.push_str(" · SSH 连接失败");
    }
    out
}

/// 一台机器 → 台账的各个字段（CSV 与 Markdown 共用，保证两边不各写各的）
fn row<'a>(m: &'a Machine, groups: &[crate::model::Group]) -> Vec<String> {
    let group = m
        .group_id
        .as_ref()
        .and_then(|gid| groups.iter().find(|g| &g.id == gid))
        .map(|g| g.name.clone())
        .unwrap_or_default();
    let p = m.probe.clone().unwrap_or_default();
    let distro = m
        .distro
        .as_ref()
        .map(|d| {
            if d.arch.is_empty() {
                d.pretty.clone()
            } else {
                format!("{} ({})", d.pretty, d.arch)
            }
        })
        .filter(|s| !s.is_empty())
        .unwrap_or_else(|| "未探测".into());
    let disks = p
        .disks
        .iter()
        .map(|d| format!("{} {}", d.name, d.size))
        .collect::<Vec<_>>()
        .join("；");
    vec![
        m.name.clone(),
        m.host.clone(),
        m.port.to_string(),
        m.username.clone(),
        auth_label(m).to_string(),
        group,
        m.role.label().to_string(),
        distro,
        p.primary_gateway.clone(),
        if p.cpu_cores > 0 {
            format!("{}核 {}", p.cpu_cores, p.cpu_model)
        } else {
            String::new()
        },
        bytes_gb(p.mem_total_bytes),
        disks,
        p.mirror_summary(),
        {
            let cs = p.container_summary();
            if cs.is_empty() { "未使用".to_string() } else { cs }
        },
        p.time_summary(),
        if p.kvm_installed || p.vm_count.is_some() {
            kvm_label(&p)
        } else {
            "未安装".into()
        },
        health_label(m),
        m.probe.as_ref().map(|p| p.checked_at.clone()).unwrap_or_default(),
        m.notes.clone(),
    ]
}

const HEADERS: &[&str] = &[
    "名称",
    "地址",
    "端口",
    "用户",
    "登录方式",
    "分组",
    "角色",
    "系统",
    "网关",
    "CPU",
    "内存",
    "磁盘",
    "软件源",
    "容器",
    "时间同步",
    "KVM",
    "出网/连接",
    "最近探测",
    "备注",
];

/// CSV（带 BOM，Excel 直接打开中文不乱码）。行按名称排序
pub fn csv(machines: &[Machine], groups: &[crate::model::Group]) -> String {
    let mut sorted: Vec<&Machine> = machines.iter().collect();
    sorted.sort_by(|a, b| a.name.to_ascii_lowercase().cmp(&b.name.to_ascii_lowercase()));
    let mut out = String::from("\u{feff}");
    out.push_str(&HEADERS.iter().map(|h| csv_field(h)).collect::<Vec<_>>().join(","));
    out.push('\n');
    for m in sorted {
        let cells: Vec<String> = row(m, groups).iter().map(|v| csv_field(v)).collect();
        out.push_str(&cells.join(","));
        out.push('\n');
    }
    out
}

/// Markdown 表（列裁剪过：台账文档场景更关心"是什么系统、什么配置、现状如何"）。
/// CSV 的 19 列在 MD 里读起来太宽，这里只挑关键的 10 列
pub fn markdown(machines: &[Machine], groups: &[crate::model::Group]) -> String {
    let mut sorted: Vec<&Machine> = machines.iter().collect();
    sorted.sort_by(|a, b| a.name.to_ascii_lowercase().cmp(&b.name.to_ascii_lowercase()));
    let mut out = format!(
        "# 机器台账\n\n- 生成时间: {}\n- 机器数: {}\n- 说明: 现状列为最近一次探测的结果（可先跑一轮探测/巡检再导出）\n\n",
        crate::util::now_string(),
        sorted.len()
    );
    out.push_str("| 名称 | 地址 | 系统 | 分组 | CPU | 内存 | 源 | Docker | 时间 | 备注 |\n");
    out.push_str("|---|---|---|---|---|---|---|---|---|---|\n");
    for m in sorted {
        let r = row(m, groups);
        // row 的列序见 HEADERS: 0名称 1地址 2端口 3用户 4登录 5分组 6角色 7系统 8网关
        // 9CPU 10内存 11磁盘 12源 13Docker 14时间 15KVM 16出网 17探测时间 18备注
        let md_cell = |v: &String| v.replace('|', "\\|").replace('\n', " ");
        out.push_str(&format!(
            "| {} | {} | {} | {} | {} | {} | {} | {} | {} | {} |\n",
            md_cell(&r[0]),
            md_cell(&r[1]),
            md_cell(&r[7]),
            md_cell(&r[5]),
            md_cell(&r[9]),
            md_cell(&r[10]),
            md_cell(&r[12]),
            md_cell(&r[13]),
            md_cell(&r[14]),
            md_cell(&r[18]),
        ));
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::model::{AuthMethod, Group, Machine, ProbeReport, Role};

    fn machine(name: &str, host: &str) -> Machine {
        let mut m = Machine::new(name, host);
        m.name = name.into();
        m.notes = "web 前端".into();
        m
    }

    fn group(id: &str, name: &str) -> Group {
        Group { id: id.into(), name: name.into() }
    }

    #[test]
    fn csv_escapes_and_orders() {
        let mut m = machine("db, 主", "10.0.0.9");
        m.notes = "含\"引号\"与,逗号".into();
        let plain = machine("web", "10.0.0.10");
        let groups = vec![group("g1", "生产")];
        let out = csv(&[plain.clone(), m.clone()], &groups);
        // BOM + 表头
        assert!(out.starts_with('\u{feff}'));
        assert!(out.contains("名称,地址,端口,用户,登录方式"));
        // 行按名称排序: db 在 web 前
        let db_line = out.lines().find(|l| l.contains("10.0.0.9")).unwrap();
        let web_line = out.lines().find(|l| l.contains("10.0.0.10")).unwrap();
        assert!(out.find(db_line) < out.find(web_line));
        // 含逗号/引号的字段被引号包裹、内部引号翻倍
        assert!(db_line.contains("\"db, 主\""));
        assert!(db_line.contains("\"含\"\"引号\"\"与,逗号\""));
        // 未探测的机器: 系统列有兜底文案，密码不出现在任何地方
        assert!(db_line.contains("未探测"));
        assert!(!out.contains("password"), "no secrets in the export");
    }

    #[test]
    fn csv_carries_probe_status() {
        let mut m = machine("web", "10.0.0.10");
        m.distro = Some(crate::model::DistroInfo {
            pretty: "Ubuntu 24.04 LTS".into(),
            arch: "x86_64".into(),
            ..Default::default()
        });
        m.role = Role::ControlPlane;
        m.probe = Some(ProbeReport {
            cpu_cores: 8,
            cpu_model: "Intel i7".into(),
            mem_total_bytes: 17_179_869_184,
            primary_gateway: "192.168.1.1".into(),
            mirror_kind: "domestic".into(),
            mirror_provider: "阿里云".into(),
            docker_version: "Docker version 27.5.1".into(),
            timezone: "Asia/Shanghai".into(),
            ntp_synced: true,
            ntp_detail: "Stratum=3 Leap=Normal".into(),
            kvm_installed: true,
            libvirtd: "active".into(),
            vm_count: Some(2),
            checked_at: "2026-12-19 10:00:00".into(),
            ..Default::default()
        });
        let out = csv(&[m], &[]);
        let line = out.lines().nth(1).unwrap();
        assert!(line.contains("Ubuntu 24.04 LTS (x86_64)"));
        assert!(line.contains("8核 Intel i7"));
        assert!(line.contains("16G"), "memory in GB: {line}");
        assert!(line.contains("源: 已国内(阿里云)"));
        assert!(line.contains("容器: docker 27.5.1"), "container summary: {line}");
        assert!(line.contains("时间: Asia/Shanghai · 已同步"));
        assert!(line.contains("可用 · 2 台 VM"));
        assert!(line.contains("控制面"));
    }

    #[test]
    fn markdown_is_a_readable_table() {
        let mut m = machine("web", "10.0.0.10");
        m.group_id = Some("g1".into());
        m.probe = Some(ProbeReport {
            timezone: "UTC".into(),
            ..Default::default()
        });
        let groups = vec![group("g1", "生产")];
        let out = markdown(&[m], &groups);
        assert!(out.starts_with("# 机器台账"));
        assert!(out.contains("机器数: 1"));
        assert!(out.contains("| 名称 | 地址 | 系统 | 分组 |"));
        assert!(out.contains("| web | 10.0.0.10 |"));
        assert!(out.contains("生产"));
        // 未探测的机器: 系统列有"未探测"占位；探过一半的（只有时区）如实显示"未同步"
        assert!(out.contains("未探测"));
        assert!(out.contains("时间: UTC · 未同步"));
        // 竖线被转义，表格不会被备注撑破
        let mut n = machine("bad | name", "10.0.0.9");
        n.notes = "a|b".into();
        let out = markdown(&[n], &[]);
        assert!(out.contains("bad \\| name"));
        assert!(out.contains("a\\|b"));
    }

    #[test]
    fn auth_and_health_labels() {
        let mut m = machine("k", "10.0.0.1");
        m.auth = AuthMethod::KeyFile { path: "/id".into(), passphrase: None };
        assert_eq!(auth_label(&m), "私钥");
        m.auth = AuthMethod::Password { password: String::new() };
        m.is_root = false;
        assert_eq!(auth_label(&m), "密码（sudo）");
        m.is_root = true;
        assert_eq!(auth_label(&m), "密码（root 直登）");

        // 连接失败的机器在出网列带标记
        m.conn_fail_at = Some("2026-12-19 11:00:00".into());
        let r = row(&m, &[]);
        assert!(r[16].contains("SSH 连接失败"), "health column: {}", r[16]);
    }
}
