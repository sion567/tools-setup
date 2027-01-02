//! 内置步骤注册表：5 个脚本 + k8s 流水线 + KVM + 镜像备份。
//!
//! 未来这些声明可逐步迁移到外置 TOML（steps/custom.rs 同样解析成 StepDef）。
//! 命令构造里对个别步骤有家族特判（mirror 官方源 / docker 的 "4" / init 的 rhel 专属 flag）。

use super::schema::{build_command, CapFlags, Danger, ParamDef, ParamType, ScriptSource, StepDef, StepGroupDef};
use crate::model::{DistroInfo, Family, Role};
use crate::scripts::ScriptName;
use std::collections::BTreeMap;

// ---------- 向导步骤分组（只影响呈现，不进执行链）----------
pub const GROUP_BASICS: &str = "basics";
pub const GROUP_MIRROR: &str = "mirror";
pub const GROUP_SYSCONF: &str = "sysconf";
pub const GROUP_DOCKER: &str = "docker";
pub const GROUP_K8S: &str = "k8s";
pub const GROUP_K8S_OPS: &str = "k8s-ops";
pub const GROUP_KVM: &str = "kvm";
pub const GROUP_SECURITY: &str = "security";
pub const GROUP_CUSTOM: &str = "custom";

/// 分组表：chip 排列顺序；custom 兜底排最后。
/// 加新组 = 这里加一行 + 相关步骤改 group 字段。
pub fn step_groups() -> Vec<StepGroupDef> {
    vec![
        StepGroupDef { id: GROUP_BASICS.into(), title: "基础环境".into(), order: 10, hint: String::new() },
        StepGroupDef { id: GROUP_MIRROR.into(), title: "软件源与更新".into(), order: 20, hint: String::new() },
        StepGroupDef {
            id: GROUP_SYSCONF.into(), title: "系统配置".into(), order: 25,
            hint: "主机级配置：时间同步等。排在软件源之后——装包类配置（chrony）需要源就绪".into(),
        },
        StepGroupDef { id: GROUP_DOCKER.into(), title: "Docker".into(), order: 30, hint: String::new() },
        StepGroupDef {
            id: GROUP_K8S.into(), title: "K8s 集群".into(), order: 40,
            hint: "单机安装：kubelet/kubeadm/kubectl + containerd；集群初始化/加入/升级在「K8s 管理」页".into(),
        },
        StepGroupDef {
            id: GROUP_K8S_OPS.into(), title: "K8s 运维".into(), order: 45,
            hint: "集群已运行后的 day-2 巡检/etcd/证书/排障；升级与排水在「K8s 管理」页".into(),
        },
        StepGroupDef {
            id: GROUP_KVM.into(), title: "KVM 虚拟化".into(), order: 50,
            hint: "装好后进「KVM 管理」页操作虚拟机".into(),
        },
        StepGroupDef {
            id: GROUP_SECURITY.into(), title: "安全基线".into(), order: 55,
            hint: "主机安全加固：口令/SSH/公钥/应急账号/审计（scripts/setup-security.sh）。排在装机与集群链路之外按需执行——防火墙收口与「初始化」的关防火墙语义相反".into(),
        },
        StepGroupDef { id: GROUP_CUSTOM.into(), title: "自定义步骤".into(), order: 900, hint: String::new() },
    ]
}

// ---------- 原生步骤 id ----------
pub const NATIVE_DETECT: &str = "detect";
/// 汇总机现网 registry 探测：只读 docker inspect + 本机 curl，REGFACT 行输出，
/// 完成后覆盖保存到「部署 registry 私服(+docker.io 缓存)」卡的参数（apply_registry_facts）
pub const NATIVE_REGISTRY_FACTS: &str = "bk-registry-facts";

/// K8s series 下拉：内置兜底窗口（BUILTIN_SERIES，升序）+ 标签规则。
/// 设置页探测过最新窗口后，向导渲染经 param_dynamic_select_options 动态覆盖选项；
/// 这里的静态清单是探测失败/无缓存时的兜底。窗口滑动后维护点收敛在
/// steps/k8s_series.rs 的 BUILTIN_SERIES 一处。
fn param_k8s_series(help: &str) -> ParamDef {
    let builtin: Vec<String> =
        crate::steps::k8s_series::BUILTIN_SERIES.iter().map(|s| s.to_string()).collect();
    let mut options = crate::steps::k8s_series::window_options(&builtin, &[]);
    options.rotate_right(1); // 默认 = 最新（最后一档）置顶；不做"成熟度"猜测，选档交给用户
    ParamDef {
        key: "series".into(),
        label: "K8s 大版本".into(),
        ptype: ParamType::Select { options },
        help: help.into(),
        visible_if: None,
    }
}

fn param_kops_series(help: &str) -> ParamDef {
    let builtin: Vec<String> =
        crate::steps::k8s_series::BUILTIN_SERIES.iter().map(|s| s.to_string()).collect();
    let mut options = vec![("".to_string(), "当前系列·补丁升级".to_string())];
    options.extend(crate::steps::k8s_series::window_options(&builtin, &[]));
    ParamDef {
        key: "series".into(),
        label: "目标系列（留当前系列=补丁升级）".into(),
        ptype: ParamType::Select { options },
        help: help.into(),
        visible_if: None,
    }
}
pub const NATIVE_JOIN_WORKER: &str = "join-worker";

/// 大流量长作业名单：总超时下限 24h（LONG_JOB_TIMEOUT_SECS），不被全局 1h 掐断。
/// 凡是经网络下载几百 MB~GB 级包/镜像的步骤都在列；轻量步骤（配置改写、本地扫描、
/// 秒级 virsh）保持全局上限，作为失控保险丝。无输出看门狗与手动取消不受影响。
/// （builtin_steps 末尾统一打标；此处是唯一事实来源，改动需同步回归测试）
pub const LONG_JOB_STEPS: [&str; 20] = [
    "kvm-create",           // 云镜像下载 580MB+
    "sys-update",           // 全量升级可达 GB
    "kernel-update",        // 内核+固件几百 MB
    "docker-update",        // docker-ce 全家桶
    "k8s-update",           // kubelet/kubeadm/kubectl
    "docker",               // 安装 Docker CE（docker-ce/containerd 下载）
    "containerd-install",   // containerd 下载/升级
    "k8s",                  // 安装 Kubernetes 组件
    "k8s-node-prep",        // CNI 二进制下载
    "init",                 // kubeadm init 拉控制面镜像
    "cni",                  // flannel manifest + 镜像拉取
    "join-cp",              // join 拉镜像
    "join-worker",
    "kops-upgrade-control", // kubeadm upgrade 下载
    "kops-upgrade-node",
    "bk-export",            // 镜像包 GB 级
    "bk-import-load",
    "bk-import-registry",
    "bk-import-harbor",
    "bk-push-images",
];

/// KVM 基础四步：归属装机向导（宿主机从"没有 KVM"到"能用"的全部前置动作，
/// osdb-update 是 oslist 的数据源维护，与 oslist 相邻成对）。
/// 其余 kvm-* 步骤（桥接/创建/生命周期管理）仍只在 KVM 管理页出现。
pub const KVM_WIZARD_STEPS: [&str; 4] = ["kvm-check", "kvm-oslist", "kvm-osdb-update", "kvm-install"];

/// 步骤 id 是否属于 KVM 基础三步（向导/批量页与 KVM 管理页用它划分归属）
pub fn is_kvm_basic_step(id: &str) -> bool {
    KVM_WIZARD_STEPS.contains(&id)
}

/// 结果徽章只留本会话、不落盘的步骤：针对单台 VM 的生命周期/快照操作与只读查询。
/// VM 可以随意创建、销毁，宿主机卡片上常驻一枚「成功」徽章只会误导
/// （销毁的是哪台 VM、它还在不在都不确定）；这些徽章本会话内照常显示（跑完即有反馈），
/// 重启加载 state.json 时被剔除。宿主机级动作（bridge/natrange/unbridge/uninstall/
/// 基础四步）的徽章仍持久化——「这台宿主机装过 KVM / 改过桥接」是有意义的事实。
pub fn is_session_only_step(id: &str) -> bool {
    matches!(
        id,
        "kvm-create"
            | "kvm-img-url"
            | "kvm-list"
            | "kvm-start"
            | "kvm-reboot"
            | "kvm-stop"
            | "kvm-resize"
            | "kvm-autostart"
            | "kvm-clone"
            | "kvm-destroy"
            | "kvm-snapshot"
            | "kvm-snapshot-list"
            | "kvm-snapshot-restore"
            | "kvm-snapshot-delete"
            | "kvm-isolate"
            | "kvm-forensics"
    )
}

/// K8s 集群级步骤：归属「K8s 管理」页（按组=集群编排），装机向导隐藏。
/// 划界原则 = 作用对象：这些动作作用于集群（init 一次、join 依赖 init、
/// 升级有官方顺序），不是单机动作；装包/容器运行时留在向导（见 GROUP_K8S）。
/// 升级五步原先在 GROUP_K8S_OPS，排水/解除排水是升级伴生动作一起迁移；
/// upgrade-precheck 是升级链的每节点前置（repo-switch 在向导 GROUP_K8S），一起放管理页。
pub const K8S_MGMT_STEPS: [&str; 15] = [
    "k8s-node-prep",
    "init-precheck",
    "init",
    "cni",
    "join-cp",
    NATIVE_JOIN_WORKER,
    "reset",
    "kops-upgrade-precheck",
    "kops-upgrade-plan",
    "kops-upgrade-control",
    "kops-drain",
    "kops-uncordon",
    "kops-upgrade-node",
    "kops-workload-on",
    "kops-workload-off",
];

/// 步骤 id 是否属于「K8s 管理」页（向导/批量页用它隐藏，K8s 管理页用它取步骤）
pub fn is_k8s_mgmt_step(id: &str) -> bool {
    K8S_MGMT_STEPS.contains(&id)
}

// ---------- 探测 / 体检命令 ----------

/// 发行版 + 架构 + 会话网卡探测，附带现状采集：网卡 IP / 软件源 / Docker。
/// 全部只读命令，无需 root；目标机缺命令/文件时输出为空，解析端容错。
pub const DETECT_CMD: &str = concat!(
    "cat /etc/os-release 2>/dev/null; echo ---ARCH---; uname -m; ",
    "echo ---ROUTE---; ip -4 route get 1.1.1.1 2>/dev/null | head -1; ",
    "echo ---NET---; ip -4 -o addr show 2>/dev/null | head -20; ",
    // ---MIRROR--- 只统计"启用中"的源：
    // * yum 系：awk 按 [section] 缓存 baseurl/metalink 行，enabled=0 的 section 整段丢弃
    //   （否则 cisco-openh264 / updates-testing 这类禁用仓库的官方 metalink 也计入，
    //    六比六平票把已换好阿里云主源的机器判成"官方源"）
    // * deb822 .sources：同理过滤 Enabled: no 的 stanza；传统 sources.list/*.list 无禁用概念
    //   （mawk 不认 [[:space:]]，awk 里用 [ \\t]）
    "echo ---MIRROR---; ( grep -hE '^(deb|deb-src|URIs:) ' /etc/apt/sources.list ",
    "/etc/apt/sources.list.d/*.list 2>/dev/null; ",
    "awk 'FNR==1{f++} /^\\[[^]]*\\]/{s=substr($0,2,index($0,\"]\")-2)} ",
    "/^[ \\t]*enabled[ \\t]*=[ \\t]*0/{dis[f SUBSEP s]=1} ",
    "/^(baseurl|mirrorlist|metalink)[ \\t]*=/{k=f SUBSEP s;urls[k]=urls[k] $0 \"\\n\"} ",
    "END{for(x in urls)if(!(x in dis))printf \"%s\",urls[x]}' ",
    "/etc/yum.repos.d/*.repo /usr/share/dnf5/repos.d/*.repo 2>/dev/null; ",
    "awk 'BEGIN{buf=\"\";dis=0} /^[ \\t]*$/{if(buf!=\"\"&&!dis)printf \"%s\",buf;buf=\"\";dis=0;next} ",
    "tolower($1)==\"enabled:\"&&tolower($2)~/^no/{dis=1} /^(deb|deb-src|URIs):[ \\t]/{buf=buf $0 \"\\n\"} ",
    "END{if(buf!=\"\"&&!dis)printf \"%s\",buf}' /etc/apt/sources.list.d/*.sources 2>/dev/null ) | head -20; ",
    "echo ---DOCKER---; docker -v 2>/dev/null; ",
    "cat /etc/docker/daemon.json 2>/dev/null; ",
    // ---CONTAINERD---：K8s 节点的 CRI 运行时（docker/containerd 可能只装其一或共存）
    "echo ---CONTAINERD---; containerd --version 2>/dev/null; ",
    // ---KVM--- qemu 的二进制名与宿主机架构同名（x86_64 / aarch64），按架构探测；
    // libvirt 可能是单体 libvirtd，也可能是模块化 daemon（Fedora 35+：virtqemud.socket
    // 监听、服务按需拉起，libvirtd 平时 inactive）——任一 active 即视为可用，只输出一行
    "echo ---KVM---; command -v \"qemu-system-$(uname -m)\" >/dev/null 2>&1 && echo HAS_QEMU; ",
    "[ -e /dev/kvm ] && echo HAS_DEVKVM; ",
    "lv=$(systemctl is-active libvirtd 2>/dev/null); [ \"$lv\" = active ] || lv=$(systemctl is-active virtqemud.socket 2>/dev/null); echo \"${lv:-inactive}\"; ",
    "virsh -c qemu:///system list --all 2>/dev/null | grep -c '^ *[0-9]' || true; ",
    "echo ---CPU---; awk -F: '/model name/{print substr($2,2); exit}' /proc/cpuinfo 2>/dev/null; nproc 2>/dev/null; ",
    "echo ---MEM---; awk '/MemTotal/{print $2*1024}' /proc/meminfo 2>/dev/null; ",
    "echo ---DISK---; lsblk -dn -o NAME,SIZE,TYPE,MODEL 2>/dev/null | awk '$3==\"disk\"'; ",
    "echo ---HOST---; uname -n 2>/dev/null; uname -r 2>/dev/null; ",
    // ---TIME--- 时间同步现状（K8s/etcd 对时钟敏感，巡检项）:
    // timedatectl 两行值（时区 / 是否已同步）+ chronyc 的 Stratum/Leap；全部只读、无需 root
    "echo ---TIME---; timedatectl show -p Timezone -p NTPSynchronized -value 2>/dev/null; ",
    "chronyc tracking 2>/dev/null | awk -F': *' '/^(Stratum|Leap)/{printf \"%s=%s \", $1, $2}' 2>/dev/null; echo"
);

/// 汇总机现网 registry 探测命令（自包含 shell，无需上传 setup-registry.sh）：
/// host/cache 两个容器各出一行 REGFACT k=v…（role/state/label/image/port/dir[/upstream]）。
/// 与 scripts/setup-registry.sh 的 `facts` 子命令同款语义；curl 显式 --noproxy '*'，
/// 机器配了 http_proxy 时 localhost 也会被劫持成 502（同脚本侧踩坑记录）
pub const REGISTRY_FACTS_CMD: &str = concat!(
    "for spec in host:registry cache:registry-cache; do ",
    "role=${spec%%:*}; name=${spec#*:}; ",
    "img=$(docker inspect -f '{{.Config.Image}}' \"$name\" 2>/dev/null) || { echo \"REGFACT role=$role state=absent\"; continue; }; ",
    "label=$(docker inspect -f '{{index .Config.Labels \"org.linux-setup.role\"}}' \"$name\" 2>/dev/null); ",
    "port=$(docker inspect -f '{{(index (index .HostConfig.PortBindings \"5000/tcp\") 0).HostPort}}' \"$name\" 2>/dev/null); ",
    "dir=$(docker inspect -f '{{range .Mounts}}{{if eq .Destination \"/var/lib/registry\"}}{{.Source}}{{end}}{{end}}' \"$name\" 2>/dev/null); ",
    "run=$(docker inspect -f '{{.State.Running}}' \"$name\" 2>/dev/null); ",
    "code=$(curl --noproxy '*' -s -o /dev/null -w '%{http_code}' --max-time 3 \"http://127.0.0.1:${port:-0}/v2/\" 2>/dev/null); ",
    "if [ \"$run\" = \"true\" ] && [ \"$code\" = \"200\" ]; then st=healthy; else st=unhealthy; fi; ",
    "up=\"\"; [ \"$role\" = \"cache\" ] && up=$(docker inspect -f '{{json .Config.Env}}' \"$name\" 2>/dev/null | tr ',' '\\n' | sed -n 's/.*REGISTRY_PROXY_REMOTEURL=\\([^\"]*\\).*/\\1/p' | cut -d= -f2-); ",
    "echo \"REGFACT role=$role state=$st label=$label image=$img port=$port dir=$dir${up:+ upstream=$up}\"; ",
    "done"
);

/// REGFACT 行（REGISTRY_FACTS_CMD / setup-registry.sh facts 的输出）解析结果
#[derive(Debug, PartialEq, Clone)]
pub struct RegFact {
    pub role: String,
    pub state: String,
    pub label: String,
    pub image: String,
    pub port: String,
    pub dir: String,
    pub upstream: String,
}

/// 解析探测输出里的 REGFACT 行；非 REGFACT 行忽略，字段缺失留空
pub fn parse_registry_facts(out: &str) -> Vec<RegFact> {
    let mut v = Vec::new();
    for line in out.lines() {
        let Some(rest) = line.trim().strip_prefix("REGFACT ") else { continue };
        let mut f = RegFact {
            role: String::new(),
            state: String::new(),
            label: String::new(),
            image: String::new(),
            port: String::new(),
            dir: String::new(),
            upstream: String::new(),
        };
        for kv in rest.split_whitespace() {
            let Some((k, val)) = kv.split_once('=') else { continue };
            match k {
                "role" => f.role = val.to_string(),
                "state" => f.state = val.to_string(),
                "label" => f.label = val.to_string(),
                "image" => f.image = val.to_string(),
                "port" => f.port = val.to_string(),
                "dir" => f.dir = val.to_string(),
                "upstream" => f.upstream = val.to_string(),
                _ => {}
            }
        }
        if !f.role.is_empty() {
            v.push(f);
        }
    }
    v
}

/// 连通性体检：真直连（强制绕过机器自身的代理环境变量）+ 代理 TCP/HTTP + 机器代理配置探测。
/// 注意 DIRECT 必须带 --noproxy '*'：否则 curl 会继承机器的 http_proxy 环境变量，
/// "直连测试"变成"经机器自己的代理"，把代理的 CONNECT 应答误判成直连成功。
/// 三段网络探测是整条命令的大头（机器出不了网时代理/直连各自吃满超时，顺序跑最坏
/// 8+3+8≈19s，KVM「重测」的慢就慢在这），改为远端后台并发：结果先落 mktemp 临时文件，
/// wait 后按原顺序 echo 标记+cat——parse_health 顺序解析不受影响，总耗时降到最慢一段
/// （超时也收紧为 connect 3s / max 6s：health_url 是国内镜像站，3s 建连足够判负）。
pub fn health_cmd(health_url: &str, proxy: &crate::settings::ProxyConfig) -> String {
    let proxy_url = proxy.http_url();
    format!(
        concat!(
            "t=$(mktemp -d); ",
            "{{ curl -sI --noproxy '*' --connect-timeout 3 --max-time 6 '{url}' 2>&1 | head -1; }} > \"$t/d\" & ",
            "{{ timeout 3 bash -c 'exec 3<>/dev/tcp/{host}/{port}' 2>/dev/null && echo OPEN || echo CLOSED; }} > \"$t/p\" & ",
            "{{ curl -sI --connect-timeout 3 --max-time 6 -x '{proxy_url}' '{url}' 2>&1 | head -1; }} > \"$t/x\" & ",
            "wait; ",
            "echo ---DIRECT---; cat \"$t/d\"; ",
            "echo ---PROXYTCP---; cat \"$t/p\"; ",
            "echo ---PROXY---; cat \"$t/x\"; ",
            "rm -rf \"$t\"; ",
            "echo ---PROXYENV---; ",
            "(env 2>/dev/null | grep -iE '^(https?_proxy|all_proxy|no_proxy)='; ",
            "grep -rih 'Proxy' /etc/apt/apt.conf.d/ 2>/dev/null | head -2; ",
            "grep -i proxy /etc/environment 2>/dev/null | head -2) | head -6; ",
            // 容器代理卡「无需执行」的判定依据：daemon 代理 drop-in 是否已写入
            // （apply 的产物只有环境变量/apt//etc/environment，覆盖不到这两份）
            "echo ---PROXYDROP---; ",
            "test -f /etc/systemd/system/docker.service.d/proxy.conf && echo DOCKER_PROXY_DROPIN; ",
            "test -f /etc/systemd/system/containerd.service.d/proxy.conf && echo CONTAINERD_PROXY_DROPIN; ",
            "echo ---END---"
        ),
        url = health_url,
        host = proxy.host,
        port = proxy.http_port,
        proxy_url = proxy_url
    )
}

/// worker join 的心跳包装命令（不含 sudo 包裹：launch_step 走 wrap_final 整体提权）。
/// 背景（实测踩坑）：kubeadm join 在 [kubelet-check] 阶段等 kubelet healthz 时最长静默 4m，
/// 而 GUI 无输出看门狗默认 180s——裸跑 kubeadm 会被看门狗误判卡死、掐断 channel 杀掉 join，
/// 永远拿不到 kubeadm 的真实退出码。按 AGENTS.md「长静默命令打心跳喂狗」的约定（对齐脚本
/// 侧 log_cmd）：kubeadm 后台跑、输出原样透传，循环每 20s 打一行 [hb]（看门狗最小可配
/// 30s，留裕量），结束后 wait 透传退出码给 GUI 判成败。
/// 结构必须是「单命令」：wrap_final 生成 `sudo {inner}` 直跑（分号会把命令拆成 sudo 一段
/// + 裸跑多段），所以 kubeadm 连同心跳整体走 `bash -c` + shell_quote 提权（run_ops_cmd
/// 模式）；np 由调用点传 OPS_NO_PROXY（ui 层常量，steps 层不反向引 ui）：worker 会话的
/// 旧 no_proxy 可能缺内网网段，kubeadm 连 master 6443 不能被推进外网代理。
pub(crate) fn join_worker_cmd(np: &str, jc: &str) -> String {
    let script = format!(
        "{jc} & pid=$!; while kill -0 \"$pid\" 2>/dev/null; do sleep 20; \
         kill -0 \"$pid\" 2>/dev/null && echo '[hb] kubeadm join still running \
         (kubelet-check can be silent up to 4m)'; done; wait \"$pid\"; rc=$?; \
         echo \"[join] kubeadm exit=$rc\"; exit \"$rc\"",
        jc = jc
    );
    format!(
        "env no_proxy='{np}' NO_PROXY='{np}' bash -c {script}",
        np = np,
        script = crate::util::shell_quote(&script)
    )
}

#[allow(dead_code)] // 供未来独立调用；App 侧用 parse_os_release + 原始输出
pub fn parse_detect(output: &str, arch: &str) -> DistroInfo {
    let os_part = output.split("---ARCH---").next().unwrap_or("");
    let mut info = crate::scripts::parse_os_release(os_part);
    info.arch = arch.to_string();
    if info.pretty.is_empty() {
        info.pretty = format!("{} {}", info.id, info.version);
    }
    info
}

pub fn parse_health(output: &str) -> crate::model::HealthReport {
    let get = |marker: &str| -> String {
        output
            .split(marker)
            .nth(1)
            .unwrap_or("")
            .lines()
            .map(str::trim)
            .find(|l| !l.is_empty())
            .unwrap_or("")
            .to_string()
    };
    let direct = get("---DIRECT---");
    let proxy_tcp = get("---PROXYTCP---");
    let via_proxy = get("---PROXY---");
    // 机器自身是否配置了代理（环境变量 / apt 配置 / /etc/environment）——
    // 有配置时"直连"结论若为真，也是绕过代理后的真直连。
    // 窗口必须用 ---PROXYDROP--- 截断：后面的 drop-in 标记行非空，混进来会把
    // "没配代理但有 drop-in"的机器误判成 has_proxy_env
    let proxy_env_raw = output
        .split("---PROXYENV---")
        .nth(1)
        .unwrap_or("")
        .split("---PROXYDROP---")
        .next()
        .unwrap_or("")
        .split("---END---")
        .next()
        .unwrap_or("");
    let has_proxy_env = proxy_env_raw.lines().map(str::trim).any(|l| !l.is_empty());
    let proxy_drop = output
        .split("---PROXYDROP---")
        .nth(1)
        .unwrap_or("")
        .split("---END---")
        .next()
        .unwrap_or("");
    let docker_proxy_dropin = proxy_drop.contains("DOCKER_PROXY_DROPIN");
    let containerd_proxy_dropin = proxy_drop.contains("CONTAINERD_PROXY_DROPIN");
    let h = crate::model::HealthReport {
        direct_ok: direct.contains("HTTP/"),
        proxy_ok: proxy_tcp.contains("OPEN") && via_proxy.contains("HTTP/"),
        has_proxy_env,
        docker_proxy_dropin,
        containerd_proxy_dropin,
        detail: format!(
            "直连: {}; 代理端口: {}; 走代理: {}; 机器代理配置: {}; drop-in: docker {}/containerd {}",
            if direct.is_empty() { "无响应" } else { &direct },
            proxy_tcp,
            if via_proxy.is_empty() { "无响应" } else { &via_proxy },
            if has_proxy_env { "有" } else { "无" },
            if docker_proxy_dropin { "有" } else { "无" },
            if containerd_proxy_dropin { "有" } else { "无" }
        ),
        checked_at: crate::util::now_string(),
    };
    h
}

/// 国内软件源 / Docker 加速域名（按后缀匹配）；均为 GBK 安全字面量
const DOMESTIC_SUFFIXES: &[&str] = &[
    "aliyun.com",
    "aliyuncs.com",
    "tuna.tsinghua.edu.cn",
    "ustc.edu.cn",
    "huaweicloud.com",
    "tencent.com",
    "163.com",
    "bfsu.edu.cn",
    "nju.edu.cn",
    "sjtu.edu.cn",
    "zju.edu.cn",
    "pku.edu.cn",
    "bit.edu.cn",
    "sysu.edu.cn",
    "dgut.edu.cn",
    "daocloud.io",
    "dockerproxy.com",
    "mirror.azure.cn",
    "openeuler.org",
    "openanolis.cn",
    "iscas.ac.cn",
];

/// 官方源域名（未换源特征）
const OFFICIAL_SUFFIXES: &[&str] = &[
    "debian.org",
    "ubuntu.com",
    "centos.org",
    "fedoraproject.org",
    "redhat.com",
    "opensuse.org",
    "rocklinux.org",
    "almalinux.org",
    "rpmfusion.org",
];

fn url_host(line: &str) -> Option<String> {
    let s = line.trim();
    let pos = s.find("://")?;
    let rest = &s[pos + 3..];
    let end = rest.find(|c: char| c == '/' || c.is_whitespace()).unwrap_or(rest.len());
    let host = &rest[..end];
    if host.is_empty() {
        None
    } else {
        Some(host.to_string())
    }
}

fn classify_host(host: &str) -> &'static str {
    let h = host.to_ascii_lowercase();
    if DOMESTIC_SUFFIXES.iter().any(|s| h.ends_with(s)) {
        "domestic"
    } else if OFFICIAL_SUFFIXES.iter().any(|s| h.ends_with(s)) {
        "official"
    } else {
        "unknown"
    }
}

fn provider_name(host: &str) -> &'static str {
    let h = host.to_ascii_lowercase();
    let table: &[(&str, &str)] = &[
        ("aliyun", "阿里云"),
        ("tuna", "清华 TUNA"),
        ("ustc", "中科大"),
        ("huaweicloud", "华为云"),
        ("tencent", "腾讯云"),
        ("163.com", "网易 163"),
        ("bfsu", "北外"),
        ("nju", "南大"),
        ("sjtu", "交大"),
        ("zju", "浙大"),
        ("pku", "北大"),
        ("bit", "北理工"),
        ("sysu", "中大"),
        ("dgut", "东莞理工"),
        ("daocloud", "DaoCloud"),
        ("mirror.azure.cn", "Azure 中国"),
        ("openeuler", "openEuler"),
        ("openanolis", "龙蜥 Anolis"),
        ("iscas", "软件所 ISCAS"),
    ];
    for (pat, name) in table {
        if h.contains(pat) {
            return name;
        }
    }
    "国内源"
}

/// ---PORTS--- 段标记（与 setup-security.sh 的 `ports` 子命令对应；---END--- 是全局收尾守卫）
pub const PORTS_BEGIN: &str = "---PORTS---";

/// sec-ports 盘点的一行（setup-security.sh `ports` 子命令的 ---PORTS--- 块）
#[derive(Clone, Debug, PartialEq)]
pub struct PortAuditEntry {
    /// 行类型：listen / dnat / nodeport / vm（脚本新增段时 GUI 原样透传）
    pub kind: String,
    /// kind 之后按 | 切出的字段；展示方式由渲染侧按 kind 决定
    pub cols: Vec<String>,
}

/// 一次 sec-ports 盘点的完整结果（易变数据：只进内存缓存，不落 state.json）
#[derive(Clone, Debug, Default, PartialEq)]
pub struct PortAudit {
    /// 采集时间（本地可读格式）
    pub at: String,
    pub entries: Vec<PortAuditEntry>,
}

/// 解析 `ports` 子命令的 ---PORTS--- 块（行格式 kind|col|col|...）。
/// 截断守卫：块内必须有收尾 ---END---，缺了说明 SSH 半路断开/输出被截断，
/// 返回 None，调用方保留上次数据（语义同 kvm::inventory_complete）。
/// 块没起头（命令没跑成）同样返回 None。
pub fn parse_ports(out: &str) -> Option<Vec<PortAuditEntry>> {
    let mut lines = out.lines().skip_while(|l| l.trim() != PORTS_BEGIN);
    lines.next()?;
    let mut entries = Vec::new();
    let mut closed = false;
    for line in lines {
        let t = line.trim_end();
        if t == "---END---" {
            closed = true;
            break;
        }
        // 碰到别的段标记 = 契约被破坏，按截断处理；空行跳过
        if t.starts_with("---") {
            break;
        }
        if t.is_empty() {
            continue;
        }
        let mut parts = t.splitn(4, '|');
        let kind = parts.next().unwrap_or("").trim().to_string();
        let cols: Vec<String> = parts.map(|s| s.trim().to_string()).collect();
        if kind.is_empty() || cols.is_empty() {
            continue;
        }
        entries.push(PortAuditEntry { kind, cols });
    }
    if closed {
        Some(entries)
    } else {
        None
    }
}

/// 解析探测输出里的现状段落（---NET--- / ---MIRROR--- / ---DOCKER--- / ---ROUTE---）
pub fn parse_probe(out: &str) -> crate::model::ProbeReport {
    use crate::model::{DiskInfo, NicInfo, ProbeReport};
    let section = |marker: &str| -> String {
        out.split(marker)
            .nth(1)
            .unwrap_or("")
            .to_string()
    };
    let net_raw = section("---NET---");
    let net_raw = net_raw
        .split("---MIRROR---")
        .next()
        .unwrap_or("")
        .split("---DOCKER---")
        .next()
        .unwrap_or("")
        .split("---KVM---")
        .next()
        .unwrap_or("")
        .split("---HEALTH---")
        .next()
        .unwrap_or("");
    let mirror_raw = section("---MIRROR---");
    let mirror_raw = mirror_raw
        .split("---DOCKER---")
        .next()
        .unwrap_or("")
        .split("---KVM---")
        .next()
        .unwrap_or("")
        .split("---HEALTH---")
        .next()
        .unwrap_or("");
    let docker_raw = section("---DOCKER---");
    let docker_raw = docker_raw
        .split("---CONTAINERD---")
        .next()
        .unwrap_or("")
        .split("---KVM---")
        .next()
        .unwrap_or("")
        .split("---HEALTH---")
        .next()
        .unwrap_or("");
    let kvm_raw = section("---KVM---");
    let kvm_raw = kvm_raw
        .split("---CPU---")
        .next()
        .unwrap_or("")
        .split("---HEALTH---")
        .next()
        .unwrap_or("");
    // 硬件/系统属性段（CPU 型号与核数 / 内存字节 / 物理磁盘 / 主机名与内核）——
    // 多为固定不变的属性，右侧属性窗口展示
    let cpu_raw = section("---CPU---");
    let cpu_raw = cpu_raw
        .split("---MEM---")
        .next()
        .unwrap_or("")
        .split("---HEALTH---")
        .next()
        .unwrap_or("");
    let mem_raw = section("---MEM---");
    let mem_raw = mem_raw
        .split("---DISK---")
        .next()
        .unwrap_or("")
        .split("---HEALTH---")
        .next()
        .unwrap_or("");
    let disk_raw = section("---DISK---");
    let disk_raw = disk_raw
        .split("---HOST---")
        .next()
        .unwrap_or("")
        .split("---HEALTH---")
        .next()
        .unwrap_or("");
    let host_raw = section("---HOST---");
    let host_raw = host_raw
        .split("---TIME---")
        .next()
        .unwrap_or("")
        .split("---HEALTH---")
        .next()
        .unwrap_or("");
    let time_raw = section("---TIME---");
    let time_raw = time_raw.split("---HEALTH---").next().unwrap_or("");
    let route_line = section("---ROUTE---")
        .split("---NET---")
        .next()
        .unwrap_or("")
        .lines()
        .map(str::trim)
        .find(|l| !l.is_empty())
        .unwrap_or("")
        .to_string();

    let mut report = ProbeReport {
        checked_at: crate::util::now_string(),
        ..Default::default()
    };

    // 默认路由：`1.1.1.1 via <网关> dev <网卡> ... src <本机IP>`（键值是相邻的两个 token）
    let grab = |key: &str| -> String {
        route_line
            .split_whitespace()
            .zip(route_line.split_whitespace().skip(1))
            .find(|(k, _)| *k == key)
            .map(|(_, v)| v.to_string())
            .unwrap_or_default()
    };
    report.primary_gateway = grab("via");
    report.primary_iface = grab("dev");
    report.primary_ip = grab("src");

    // 网卡：`2: eth0    inet 192.168.40.241/24 brd ...`
    for line in net_raw.lines() {
        let cols: Vec<&str> = line.split_whitespace().collect();
        // ip -4 -o addr show: <ifindex>: <iface>  inet <cidr> ...
        if cols.len() >= 4 && cols[2] == "inet" {
            report.nics.push(NicInfo {
                iface: cols[1].trim_end_matches(':').to_string(),
                ipv4: cols[3].to_string(),
                state: if line.contains("scope global") {
                    "global".into()
                } else {
                    String::new()
                },
            });
        }
    }

    // 软件源：提取每行的 host，按出现次数加权投票定整体判定。
    // 不能只看第一个 host：残留的次要官方仓库（如 fedora-cisco-openh264，
    // 国内无镜像、repo 文件名排序又恰在最前）会把已换好主源的机器误判成"官方源"
    let mut hosts: Vec<String> = Vec::new();
    let (mut domestic, mut official) = (0usize, 0usize);
    let mut first_domestic = String::new();
    for line in mirror_raw.lines() {
        if let Some(h) = url_host(line) {
            if !hosts.contains(&h) {
                hosts.push(h.clone());
            }
            match classify_host(&h) {
                "domestic" => {
                    domestic += 1;
                    if first_domestic.is_empty() {
                        first_domestic = h;
                    }
                }
                "official" => official += 1,
                _ => {}
            }
        }
    }
    report.mirror_hosts = hosts.iter().take(6).cloned().collect();
    if domestic > official {
        report.mirror_kind = "domestic".into();
        report.mirror_provider = provider_name(&first_domestic).to_string();
    } else if official > 0 {
        report.mirror_kind = "official".into();
    } else {
        report.mirror_kind = "unknown".into();
    }

    // Docker：首行必须是 "Docker version ..." 才算版本行——docker 未装时 docker -v
    // 无输出（2>/dev/null 连 not found 一起吞掉），残留的 /etc/docker/daemon.json 会成为
    // 首行，不能把它当版本行（曾让状态栏渲染出 "docker {"）；此时整段仍按 daemon.json
    // 解析，registry-mirrors 照常提取。随后尝试 daemon.json 提取 registry-mirrors
    let docker_lines: Vec<&str> = docker_raw.lines().map(str::trim).filter(|l| !l.is_empty()).collect();
    let (version_line, json_text) = match docker_lines.split_first() {
        Some((first, rest)) if first.starts_with("Docker version") => {
            (Some(*first), rest.join("\n"))
        }
        _ => (None, docker_lines.join("\n")),
    };
    report.docker_version = version_line.unwrap_or("").to_string();
    if let Ok(v) = serde_json::from_str::<serde_json::Value>(&json_text) {
        if let Some(arr) = v.get("registry-mirrors").and_then(|m| m.as_array()) {
            report.docker_mirrors = arr
                .iter()
                .filter_map(|s| s.as_str().map(str::to_string))
                .collect();
        }
    }

    // containerd：`containerd --version` 首行（K8s 节点的 CRI 运行时）。
    // 窗口必须用下一段标记截断：containerd 未装时命令无输出，不截断的话
    // 首个非空行是后面的 "---KVM---" 标记（曾让状态栏渲染出假的「容器: containerd」）。
    // 行还要以 "containerd" 开头才算版本行（与 docker 段的 "Docker version" 前缀防呆同思路）
    let containerd_raw = section("---CONTAINERD---");
    let containerd_raw = containerd_raw
        .split("---KVM---")
        .next()
        .unwrap_or("")
        .split("---HEALTH---")
        .next()
        .unwrap_or("");
    report.containerd_version = containerd_raw
        .lines()
        .map(str::trim)
        .find(|l| l.starts_with("containerd"))
        .unwrap_or("")
        .to_string();

    // KVM 现状：HAS_QEMU / HAS_DEVKVM 标记行、libvirt 状态行、VM 计数行。
    // libvirt 可能以单体 libvirtd 或模块化 virtqemud.socket 运行，状态行可能出现多个：
    // 任一 active 即视为可用，否则保留最后看到的状态
    let mut libvirt_active = false;
    let mut kvm_lines = kvm_raw.lines().map(str::trim).filter(|l| !l.is_empty());
    while let Some(l) = kvm_lines.next() {
        match l {
            "HAS_QEMU" => report.kvm_installed = true,
            "HAS_DEVKVM" => report.kvm_dev = true,
            "active" | "inactive" | "unknown" | "failed" => {
                libvirt_active |= l == "active";
                report.libvirtd = l.to_string();
            }
            _ => {
                if let Ok(n) = l.parse::<u32>() {
                    report.vm_count = Some(n);
                }
            }
        }
    }
    if libvirt_active {
        report.libvirtd = "active".into();
    }

    // 硬件/系统属性
    let mut cpu_lines = cpu_raw.lines().map(str::trim).filter(|l| !l.is_empty());
    report.cpu_model = cpu_lines.next().unwrap_or("").to_string();
    report.cpu_cores = cpu_lines
        .next()
        .and_then(|l| l.parse::<u32>().ok())
        .unwrap_or(0);
    report.mem_total_bytes = mem_raw
        .lines()
        .map(str::trim)
        .find_map(|l| l.parse::<u64>().ok())
        .unwrap_or(0);
    // lsblk 行：NAME SIZE TYPE MODEL...（TYPE=disk 已由采集端过滤；MODEL 可能含空格）
    for l in disk_raw.lines() {
        let t: Vec<&str> = l.split_whitespace().collect();
        if t.len() >= 2 && t.get(2).copied() == Some("disk") {
            report.disks.push(DiskInfo {
                name: t[0].to_string(),
                size: t[1].to_string(),
                model: if t.len() > 3 { t[3..].join(" ") } else { String::new() },
            });
        }
    }
    let mut host_lines = host_raw.lines().map(str::trim).filter(|l| !l.is_empty());
    report.hostname = host_lines.next().unwrap_or("").to_string();
    report.kernel = host_lines.next().unwrap_or("").to_string();

    // 时间同步现状: 前两行是 timedatectl 的值（时区 / 是否已同步），后面是 chronyc 的
    // Stratum/Leap（"Stratum=3 Leap=Normal" 这样的键值对串）。段缺失（旧版输出 /
    // timedatectl 不可用）时全部保持默认，不影响其余字段
    let mut time_lines = time_raw.lines().map(str::trim).filter(|l| !l.is_empty());
    report.timezone = time_lines.next().unwrap_or("").to_string();
    report.ntp_synced = time_lines.next() == Some("yes");
    report.ntp_detail = time_lines.collect::<Vec<_>>().join(" · ");
    report
}

/// 从脚本输出抓 `kubeadm join ...` 行
pub fn parse_join_command(output: &str) -> Option<String> {
    for line in output.lines() {
        let t = line.trim();
        if t.starts_with("kubeadm join ") {
            return Some(t.to_string());
        }
    }
    None
}

/// 从 create 输出抓 VM 随机密码行
pub fn parse_vm_password(output: &str) -> Option<String> {
    for line in output.lines() {
        if let Some(rest) = line.trim().strip_prefix("login pass :") {
            let v = rest.trim();
            if !v.is_empty() && !v.contains('*') {
                return Some(v.to_string());
            }
        }
    }
    None
}

/// 从 create 输出抓 `login user :` 行（create 实际注入的 VM 登录用户）
pub fn parse_vm_login_user(output: &str) -> Option<String> {
    for line in output.lines() {
        if let Some(rest) = line.trim().strip_prefix("login user :") {
            let v = rest.trim();
            if !v.is_empty() {
                return Some(v.to_string());
            }
        }
    }
    None
}

// ---------- 家族特判 ----------

/// deb 系官方源域名（按发行版 id）
fn deb_official_host(distro: Option<&DistroInfo>) -> &'static str {
    match distro.map(|d| d.id.as_str()) {
        Some("debian") => "deb.debian.org",
        _ => "archive.ubuntu.com",
    }
}

/// 对参数做家族特判，返回构造 build_command 输入的参数表
pub fn prepare_params(
    def: &StepDef,
    raw: &BTreeMap<String, String>,
    distro: Option<&DistroInfo>,
) -> anyhow::Result<BTreeMap<String, String>> {
    let mut p = raw.clone();
    match def.id.as_str() {
        "mirror" => {
            let custom = p.get("custom_host").cloned().unwrap_or_default().trim().to_string();
            if p.get("restore_official").map(|v| v == "true").unwrap_or(false) {
                match distro.and_then(|d| d.family) {
                    Some(Family::Deb) => {
                        p.insert("mirror".into(), deb_official_host(distro).into());
                    }
                    Some(Family::Rhel) => {
                        anyhow::bail!("RHEL 系脚本没有恢复官方源的 CLI 入口（仅交互菜单可恢复）");
                    }
                    _ => anyhow::bail!("未探测发行版，无法确定官方源地址"),
                }
            } else if p.get("mirror").map(|v| v == "custom").unwrap_or(false) {
                if custom.is_empty() {
                    anyhow::bail!("请填写自定义镜像域名");
                }
                p.insert("mirror".into(), custom);
            }
            // 传给模板的参数只保留 mirror（custom_host/restore_official 不在模板里，无占位即忽略）
        }
        "docker" => {
            // deb: "4" = download.docker.com（脚本内置分支）
            // rhel: 没有 4 分支，"4" 会被当主机名 → 显式换成官方域名
            if p.get("mirror").map(|v| v == "4").unwrap_or(false)
                && distro.and_then(|d| d.family) == Some(Family::Rhel)
            {
                p.insert("mirror".into(), "download.docker.com".into());
            }
        }
        "init" => {
            // deb 脚本的 init 解析器不认识 rhel 专属 flag，传了会 die
            if distro.and_then(|d| d.family) != Some(Family::Rhel) {
                p.remove("disable_firewall");
                p.remove("selinux_permissive");
            }
        }
        "kvm-create" => {
            // --cloud [URL] / --iso 路径二选一；都不填走默认清华云镜像
            let iso = p.get("iso").cloned().unwrap_or_default().trim().to_string();
            let url = p.get("cloud_url").cloned().unwrap_or_default().trim().to_string();
            let source = if !iso.is_empty() {
                format!("--iso {}", crate::util::shell_quote(&iso))
            } else if !url.is_empty() {
                format!("--cloud {}", crate::util::shell_quote(&url))
            } else {
                "--cloud".to_string()
            };
            p.insert("source".into(), source);
        }
        _ => {}
    }
    Ok(p)
}

/// 构造某步骤的完整内层命令（含特判）；原生步骤返回 Err
pub fn command_for(
    def: &StepDef,
    raw: &BTreeMap<String, String>,
    distro: Option<&DistroInfo>,
) -> anyhow::Result<String> {
    let p = prepare_params(def, raw, distro)?;
    build_command(def, &p, distro.and_then(|d| d.family))
}

/// kvm-img-url 的 osvar 注入：永远跟随「创建虚拟机」卡片的当前值。
/// create 未设置时回落两卡片共同的默认 ubuntu24.04——预览按钮预览的就是
/// 创建时用的镜像，从机制上杜绝两边不一致（卡片上不再放独立的 os-variant 输入框）。
/// 兜底替换不做转义，这里自带 shell_quote
pub fn img_url_params(
    raw: &BTreeMap<String, String>,
    create_osvar: Option<&str>,
) -> BTreeMap<String, String> {
    let mut p = raw.clone();
    let osv = create_osvar
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .unwrap_or("ubuntu24.04");
    p.insert("osvar".into(), crate::util::shell_quote(osv));
    p
}

// ---------- 步骤声明 ----------

/// 改网络的步骤: 脚本带自动回滚（--rollback），GUI 看到标记后另开连接确认或回滚。
/// 仍带 netplan_watch: 它的前置预检会清掉旧版 netplan try 留下的残留锁
fn caps_net() -> CapFlags {
    CapFlags { netplan_watch: true, net_confirm: true, ..Default::default() }
}

pub fn builtin_steps() -> Vec<StepDef> {
    let pf = |deb: ScriptName, rhel: ScriptName| ScriptSource::EmbeddedPerFamily { deb, rhel };
    let both = vec![Family::Deb, Family::Rhel];

    let mut v: Vec<StepDef> = vec![
        // ---- 原生：探测/体检 ----
        StepDef {
            id: NATIVE_DETECT.into(),
            group: GROUP_BASICS.into(),
            title: "探测 + 连通性体检".into(),
            order: 0,
            families: vec![],
            roles: vec![],            script: None,
            template: String::new(),
            params: vec![],
            needs_root: false,
            pty: false,
            confirm_token: None,
            danger: Danger::Normal,
            caps: CapFlags::default(),
            suggest_skip_if_direct: false,
            description: "识别发行版/架构；测试直连与代理出网能力，自动给出代理步骤建议".into(),
            native: true,
        },
        // ---- 静态 IP ----
        StepDef {
            id: "static-ip".into(),
            group: GROUP_BASICS.into(),
            title: "静态 IP".into(),
            order: 10,
            families: vec![],
            roles: vec![],            script: Some(ScriptSource::Embedded(ScriptName::SetupIp)),
            template: "bash {script} --rollback {dry_run} -y {iface} {ip} {gateway} {dns}".into(),
            params: vec![
                ParamDef::text("iface", "网卡", "", Some("-i"), false)
                    .with_help("留空=自动探测默认路由网卡"),
                ParamDef::text("ip", "IP[/前缀]", "", None, true)
                    .with_help("如 192.168.1.100 或 192.168.1.100/24（省略前缀默认 /24）"),
                ParamDef::text("gateway", "网关", "", None, true),
                ParamDef::text("dns", "DNS", "", None, false)
                    .with_help("逗号分隔；留空默认 223.5.5.5 + 114.114.114.114"),
                ParamDef::checkbox("dry_run", "试运行(-n)", false, "-n")
                    .with_help("只打印将写入的配置，不实际修改"),
            ],
            needs_root: true,
            pty: true,
            confirm_token: None,
            danger: Danger::Warn,
            caps: caps_net() | CapFlags { update_host_after: true, ..CapFlags::default() },
            suggest_skip_if_direct: false,
            description: "跨发行版静态 IP（netplan/nmcli/ifupdown/networkd 自动适配）。\
改网络带自动回滚：GUI 另开连接到新地址确认，连不上或没确认就自动还原——改 IP 把自己\
踢下线也不会失联，四种后端一视同仁".into(),
            native: false,
        },
        // ---- 代理 ----
        StepDef {
            id: "proxy".into(),
            group: GROUP_BASICS.into(),
            title: "代理接入".into(),
            order: 12,
            families: vec![],
            roles: vec![],            script: Some(ScriptSource::Embedded(ScriptName::SetupProxy)),
            template: "bash {script} {action}".into(),
            params: vec![ParamDef::select(
                "action",
                "动作",
                &[("apply", "apply: 只配上网拿包（apt/dnf 源 + /etc/environment，不碰容器）"),
                  ("test", "test: 端到端连通性测试"),
                  ("show", "show: 查看当前配置"),
                  ("remove", "remove: 撤销本脚本写过的配置")],
                0,
            )],
            needs_root: true,
            pty: false,
            confirm_token: None,
            danger: Danger::Normal,
            caps: CapFlags::default(),
            suggest_skip_if_direct: true,
            description: "本内网无直接出网能力时需要；直连体检通过时会建议跳过。\
                apply 只配 apt/dnf 拿包通道与 /etc/environment，**不预埋容器代理**；\
                dockerd / containerd 的代理在 Docker 组 / K8s 集群组的「容器代理配置」卡片单独配置\
                （只连内网私服的机器无需配）。设置页可改代理参数，上传前自动注入脚本常量块".into(),
            native: false,
        },
        // ---- 换源 ----
        StepDef {
            id: "mirror".into(),
            group: GROUP_MIRROR.into(),
            title: "换国内镜像源".into(),
            order: 30,
            families: both.clone(),
            roles: vec![],            script: Some(pf(ScriptName::SetupDeb, ScriptName::SetupRhel)),
            template: "bash {script} mirror {mirror}".into(),
            params: vec![
                ParamDef::select(
                    "mirror",
                    "镜像",
                    &[("1", "阿里云"), ("2", "清华 TUNA"), ("3", "中科大"), ("custom", "自定义域名")],
                    0,
                ),
                // 仅在镜像下拉选「自定义域名」时显示：选编号镜像时 custom_host
                // 根本不生效（specialize 只在 mirror=custom 时读它），藏着才不误导
                ParamDef::text("custom_host", "自定义域名", "", None, false)
                    .visible_if("mirror", "custom"),
                ParamDef::checkbox("restore_official", "恢复官方源（仅 deb 系）", false, "")
                    .with_help("RHEL 系脚本不支持 CLI 恢复官方源"),
            ],
            needs_root: true,
            pty: false,
            confirm_token: None,
            danger: Danger::Warn,
            caps: CapFlags::default(),
            suggest_skip_if_direct: false,
            description: "apt/dnf 仓库换国内镜像（含 Fedora 44+），自动备份原配置".into(),
            native: false,
        },
        // ---- 时间同步（chrony；主机级配置，归「系统配置」组：换源后跑——装 chrony 需可用软件源；
        //      仍是 Docker/K8s 前置项。静态IP/代理接入留在基础环境：它们是换源的拿包通道前置）----
        //      order=35 是全局排序键：registry() 按它排连跑队列，组只是展示分组，
        //      必须落在换源(30)之后、Docker(40)之前，不能按组内位次重新编号
        StepDef {
            id: "time-sync".into(),
            group: GROUP_SYSCONF.into(),
            title: "时间同步 (chrony)".into(),
            order: 35,
            families: vec![],
            roles: vec![],
            script: Some(ScriptSource::Embedded(ScriptName::SetupTime)),
            // tz/servers 都带各自的 flag（ParamDef 的 flag 字段），模板里不要重复写
            template: "bash {script} apply {tz} {servers} -y".into(),
            params: vec![
                ParamDef::text("tz", "时区", "Asia/Shanghai", Some("-z"), true)
                    .with_help("timedatectl 的时区名；保持上海时区直接用默认值"),
                ParamDef::text("servers", "NTP 服务器(可选)", "", Some("-S"), false)
                    .with_help("逗号分隔；留空 = 脚本内置 ntp.aliyun.com + ntp.tencent.com；设置页「默认 NTP 服务器」只作为新机器/首次启用时的默认填值，每台机器可在此单独覆盖；内网可填 192.168.40.198"),
            ],
            needs_root: true,
            pty: false,
            confirm_token: None,
            danger: Danger::Normal,
            caps: CapFlags::default(),
            suggest_skip_if_direct: false,
            description: "装 chrony（缺才装）、配 NTP 服务器与时区，等服务真正同步并当场验证。\
排在「换国内镜像源」之后：装 chrony 需可用软件源，新装机索引为空时脚本也会自己\
apt-get update 后重试；需能访问 NTP 服务器，出网走代理的机器先跑「代理接入」\
（离线机房可在参数里填内网 NTP）；K8s/etcd 对时钟敏感（证书校验、事件顺序都依赖它），\
装集群前建议先跑本步；探测里「时间: 未同步」的机器就是它要修的".into(),
            native: false,
        },
        // ---- 安全基线（scripts/setup-security.sh；全局 order 取 115-165 空闲段，
        //      位次是 registry() 的连跑队列排序键，绝不按组内位次重编号）----
        StepDef {
            id: "sec-password".into(),
            group: GROUP_SECURITY.into(),
            title: "口令策略与失败锁定".into(),
            order: 115,
            families: vec![],
            roles: vec![],
            script: Some(ScriptSource::Embedded(ScriptName::SetupSecurity)),
            template: "bash {script} password -l {minlen} -y".into(),
            params: vec![
                ParamDef::select("minlen", "最短口令长度", &[("12", "12"), ("14", "14"), ("16", "16")], 0)
                    .with_help("pwquality minlen；四类字符各至少 1 个 + 禁字典词"),
            ],
            needs_root: true,
            pty: false,
            confirm_token: None,
            danger: Danger::Normal,
            caps: CapFlags::default(),
            suggest_skip_if_direct: false,
            description: "口令基线：pwquality 复杂度 + login.defs 90/7/14 有效期 + faillock 连续 5 次失败锁 10 分钟 \
+ pam_pwhistory 口令历史（opasswd 预建 600）。PAM 走各家族正门：deb 投递 pam-configs 片段后 pam-auth-update，\
RHEL 用 authselect enable-feature with-faillock。存量用户的有效期要单独 chage，本步只改全局默认".into(),
            native: false,
        },
        StepDef {
            id: "sec-ssh".into(),
            group: GROUP_SECURITY.into(),
            title: "SSH 加固".into(),
            order: 116,
            families: vec![],
            roles: vec![],
            script: Some(ScriptSource::Embedded(ScriptName::SetupSecurity)),
            template: "bash {script} ssh -y {allow_groups} {disable_password} {force}".into(),
            params: vec![
                ParamDef::text("allow_groups", "登录白名单组(可选)", "", Some("-g"), false)
                    .with_help("AllowGroups：只有组内成员能登录（组不存在脚本先创建——sshd -t 对缺组不报错但运行期全拒）；留空不启用"),
                ParamDef::checkbox("disable_password", "关闭密码登录（先确认密钥能登录）", false, "--disable-password")
                    .with_help("危险：机器条目还是密码认证时勾选 = 运维台自己把自己锁死——先把认证方式改成密钥并验证"),
                ParamDef::checkbox("force", "覆盖已有加固配置", false, "--force")
                    .with_help("默认保留已有的 40-setup-security.conf 不覆盖"),
            ],
            needs_root: true,
            pty: false,
            confirm_token: None,
            danger: Danger::Warn,
            caps: CapFlags::default(),
            suggest_skip_if_direct: false,
            description: "下发 sshd_config.d/40 加固（禁 root 直登、MaxAuthTries=3、VERBOSE 记密钥指纹等）。\
防锁死顺序内建在脚本里：改前备份 → sshd -t（旧版 OpenSSH 自动换 ChallengeResponseAuthentication 旧名重试）\
→ 仍失败回滚全部改动 → reload（不 restart）。执行后保持当前会话，另开连接验证再退出".into(),
            native: false,
        },
        StepDef {
            id: "sec-keys".into(),
            group: GROUP_SECURITY.into(),
            title: "部署公钥 (带归属注释)".into(),
            order: 117,
            families: vec![],
            roles: vec![],
            script: Some(ScriptSource::Embedded(ScriptName::SetupSecurity)),
            template: "bash {script} keys add -y {user} {owner} {pubkey}".into(),
            params: vec![
                ParamDef::text("user", "目标用户", "", None, true),
                ParamDef::text("owner", "归属注释(可选)", "", Some("-c"), false)
                    .with_help("写进 authorized_keys 注释行：# owner: <注释> added: <日期>——离职撤销与台账清点的唯一线索"),
                ParamDef::text("pubkey", "公钥(一行)", "", None, true)
                    .via_stdin("--key-stdin")
                    .with_help("ssh-ed25519/ssh-rsa/ecdsa 公钥整行；经 stdin 下发，不落远端命令行"),
            ],
            needs_root: true,
            pty: false,
            confirm_token: None,
            danger: Danger::Normal,
            caps: CapFlags::default(),
            suggest_skip_if_direct: false,
            description: "authorized_keys 追加公钥 + 700/600 权限 + RHEL 系 restorecon；重复投递同一把钥匙自动跳过。\
撤销用 CLI：setup-security.sh keys revoke <标识>（备份→只删匹配行→复核），对多台批量就勾选机器连跑".into(),
            native: false,
        },
        StepDef {
            id: "sec-breakglass".into(),
            group: GROUP_SECURITY.into(),
            title: "应急账号 break-glass".into(),
            order: 118,
            families: vec![],
            roles: vec![],
            script: Some(ScriptSource::Embedded(ScriptName::SetupSecurity)),
            template: "bash {script} breakglass -y -a {source_net} {bgpass}".into(),
            params: vec![
                ParamDef::text("source_net", "允许口令登录的网段", "", None, true)
                    .with_help("逗号分隔 CIDR 或裸 IP，如 10.0.9.0/24,192.168.122.1——必须是带外/跳板网段，绝不能是办公网"),
                ParamDef::text("bgpass", "口令(可选)", "", None, false)
                    .via_stdin("--pass-stdin")
                    .with_help("留空=脚本生成 20 位强随机口令（大小写/数字/安全特殊字符四类各至少 1；\
                        GUI 日志会把 login pass 行打码，看不到明文）——推荐在密码管理器里生成后填在这里，\
                        最少 12 位，再双人信封/密码库存档"),
            ],
            needs_root: true,
            pty: false,
            confirm_token: None,
            danger: Danger::Warn,
            caps: CapFlags::default(),
            suggest_skip_if_direct: false,
            description: "建 breakglass 账号（90 天口令轮换）+ 50-breakglass.conf：口令登录仅对带外网段开放。\
随机口令以 `login pass :` 行出现在作业日志里，当场抄进双人信封/密码库（双人保管），\
按 90 天轮换、每半年开箱演练——没演练过的应急账号出事时一定用不了".into(),
            native: false,
        },
        StepDef {
            id: "sec-firewall".into(),
            group: GROUP_SECURITY.into(),
            title: "22 端口限运维网段".into(),
            order: 120,
            families: vec![],
            roles: vec![],
            script: Some(ScriptSource::Embedded(ScriptName::SetupSecurity)),
            template: "bash {script} firewall -y {ops_cidr}".into(),
            params: vec![
                ParamDef::text("ops_cidr", "运维网段", "", None, true)
                    .with_help("逗号分隔 CIDR，如 192.168.122.0/24,10.0.9.0/24——确认本会话来源在清单内再执行"),
            ],
            needs_root: true,
            pty: false,
            confirm_token: None,
            danger: Danger::Warn,
            caps: CapFlags::default(),
            suggest_skip_if_direct: false,
            description: "firewalld rich rule（仅 22 对运维网段开放，移除通用 ssh 服务）/ ufw 等价规则。\
注意与「初始化」的关闭防火墙语义相反：K8s 装机链路默认关 firewalld，本卡会重新启用并写规则——\
先装机后收口；ufw 未启用时不擅自 enable（default-deny 可能断别的端口）".into(),
            native: false,
        },
        StepDef {
            id: "sec-port".into(),
            group: GROUP_SECURITY.into(),
            title: "端口放行/撤销".into(),
            order: 121,
            families: vec![],
            roles: vec![],
            script: Some(ScriptSource::Embedded(ScriptName::SetupSecurity)),
            template: "bash {script} port {action} {port_spec} {cidr} {any_src}".into(),
            params: vec![
                ParamDef::select("action", "动作", &[("add", "放行 add"), ("remove", "撤销 remove")], 0),
                ParamDef::text("port_spec", "端口", "", None, true)
                    .with_help("端口[/协议]，如 8080 或 53/udp（协议缺省 tcp）"),
                ParamDef::text("cidr", "来源网段", "", None, false)
                    .with_help("逗号分隔 CIDR，与「全网放行」二选一；撤销动作忽略本项"),
                ParamDef::checkbox("any_src", "全网放行", false, "--any")
                    .with_help("对所有来源放行（须显式勾选；22 端口会被脚本拒绝——22 走「22 端口限运维网段」卡）"),
            ],
            needs_root: true,
            pty: false,
            confirm_token: None,
            danger: Danger::Normal,
            caps: CapFlags::default(),
            suggest_skip_if_direct: false,
            description: "在宿主机防火墙上放行/撤销一个端口（firewalld rich rule / ufw allow，限源或全网）。\
幂等：已存在 → skipped，有增删 → changed。与 sec-firewall 同一后端立场：firewalld 仅 active 才动、\
ufw 未启用不擅自 enable、都没有则提示手工（云安全组/nftables），不程序化写 iptables/nftables。\
撤销会删除该端口全部来源的放行规则，其背后的服务可能随之不可达".into(),
            native: false,
        },
        StepDef {
            id: "sec-auditd".into(),
            group: GROUP_SECURITY.into(),
            title: "公钥/账号改写监控 (auditd)".into(),
            order: 125,
            families: vec![],
            roles: vec![],
            script: Some(ScriptSource::Embedded(ScriptName::SetupSecurity)),
            template: "bash {script} auditd -y".into(),
            params: vec![],
            needs_root: true,
            pty: false,
            confirm_token: None,
            danger: Danger::Normal,
            caps: CapFlags::default(),
            suggest_skip_if_direct: false,
            description: "auditd 规则：authorized_keys（按本地家目录逐文件 -w，audit 的 -w 不递归）、sshd_config、\
passwd/shadow/sudoers 的改写监控；规则写入 /etc/audit/rules.d/ 并 augenrules 加载".into(),
            native: false,
        },
        StepDef {
            id: "sec-logship".into(),
            group: GROUP_SECURITY.into(),
            title: "认证日志实时外送".into(),
            order: 126,
            families: vec![],
            roles: vec![],
            script: Some(ScriptSource::Embedded(ScriptName::SetupSecurity)),
            template: "bash {script} logship -y {server} {port}".into(),
            params: vec![
                ParamDef::text("server", "日志服务器", "", None, true),
                ParamDef::text("port", "端口", "514", None, false),
            ],
            needs_root: true,
            pty: false,
            confirm_token: None,
            danger: Danger::Normal,
            caps: CapFlags::default(),
            suggest_skip_if_direct: false,
            description: "rsyslog 把 auth,authpriv 实时外送到独立日志服务器（默认 UDP 514，TCP 见脚本 --tcp）——\
运维有 root，删本机日志是顺手的事，集中外送+留存 180 天以上才有追责依据".into(),
            native: false,
        },
        StepDef {
            id: "sec-ports".into(),
            group: GROUP_SECURITY.into(),
            title: "端口面盘点 (只读)".into(),
            order: 129,
            families: vec![],
            roles: vec![],
            script: Some(ScriptSource::Embedded(ScriptName::SetupSecurity)),
            template: "bash {script} ports".into(),
            params: vec![],
            needs_root: true,
            pty: false,
            confirm_token: None,
            danger: Danger::Normal,
            caps: CapFlags::default(),
            suggest_skip_if_direct: false,
            description: "只读盘点宿主机的对外端口面：本机 LISTEN（tcp/udp + 进程名）、现有 DNAT/REDIRECT 规则、\
K8s NodePort（有 kubectl 凭据才查，NO_PROXY 覆盖集群网段 + 10s 超时）、NAT VM 清单（有 virsh 才列）。\
任一段取不到只 [warn] + 空段，不判失败；解析后的表格显示在右侧属性窗口「端口面」段，\
重复执行即刷新。回答\"宿主机上每个对外端口归谁\"——VM 映射、NodePort、本地服务都挤同一层网络栈".into(),
            native: false,
        },
        StepDef {
            id: "sec-audit".into(),
            group: GROUP_SECURITY.into(),
            title: "基线体检 (只读)".into(),
            order: 130,
            families: vec![],
            roles: vec![],
            script: Some(ScriptSource::Embedded(ScriptName::SetupSecurity)),
            template: "bash {script} audit".into(),
            params: vec![],
            needs_root: true,
            pty: false,
            confirm_token: None,
            danger: Danger::Normal,
            caps: CapFlags::default(),
            suggest_skip_if_direct: false,
            description: "只读核对手册表 A：sshd 有效值（sshd -T）、口令策略、PAM 接线、审计与外送配置是否就位，\
并输出全部 authorized_keys 的公钥指纹（密钥台账表 B 的填报材料）".into(),
            native: false,
        },
        StepDef {
            id: "sec-sweep".into(),
            group: GROUP_SECURITY.into(),
            title: "回扫后门 (只读)".into(),
            order: 131,
            families: vec![],
            roles: vec![],
            script: Some(ScriptSource::Embedded(ScriptName::SetupSecurity)),
            template: "bash {script} sweep".into(),
            params: vec![],
            needs_root: true,
            pty: false,
            confirm_token: None,
            danger: Danger::Normal,
            caps: CapFlags::default(),
            suggest_skip_if_direct: false,
            description: "只读回扫（D+7 用）：UID 0 账号、全盘 authorized_keys 清点、各用户 crontab、\
cron 目录与 systemd timer、sudoers NOPASSWD、近期登录记录".into(),
            native: false,
        },
        // ---- Docker ----
        StepDef {
            id: "docker".into(),
            group: GROUP_DOCKER.into(),
            title: "安装 Docker CE".into(),
            order: 40,
            families: both.clone(),
            roles: vec![],            script: Some(pf(ScriptName::SetupDeb, ScriptName::SetupRhel)),
            template: "bash {script} docker {mirror} {test}".into(),
            params: vec![
                ParamDef::select(
                    "mirror",
                    "仓库镜像",
                    &[("1", "阿里云"), ("2", "清华 TUNA"), ("3", "中科大"), ("4", "官方 download.docker.com")],
                    0,
                ),
                ParamDef::checkbox("test", "装完跑 hello-world 测试", true, "--test")
                    .with_help("注意：测试失败不影响退出码，看日志判定"),
            ],
            needs_root: true,
            pty: false,
            confirm_token: None,
            danger: Danger::Normal,
            caps: CapFlags::default(),
            suggest_skip_if_direct: false,
            description: "Docker CE + containerd.io + buildx/compose 插件；代理链路自动复用".into(),
            native: false,
        },
        // ---- 容器代理配置：从「代理接入」拆出的显式动作卡，紧跟安装步骤（不漏配）----
        StepDef {
            id: "proxy-docker".into(),
            group: GROUP_DOCKER.into(),
            title: "容器代理配置".into(),
            order: 41,
            families: vec![],
            roles: vec![],
            script: Some(ScriptSource::Embedded(ScriptName::SetupProxy)),
            template: "bash {script} docker".into(),
            params: vec![],
            needs_root: true,
            pty: false,
            confirm_token: None,
            danger: Danger::Normal,
            caps: CapFlags::default(),
            suggest_skip_if_direct: true,
            description: "给 dockerd 配代理并重启 docker：写 \
                /etc/systemd/system/docker.service.d/proxy.conf（EnvironmentFile=-/etc/environment）。\
                依赖先跑「代理接入 apply」写好 /etc/environment（未写时脚本会告警）；\
                只连内网私服、不需要 dockerd 出网的机器可不跑（直连体检通过时也会建议跳过）。\
                重启 docker 会打断运行中的容器".into(),
            native: false,
        },
        // ---- 私服 / 公共加速器（接入哪个点哪个；两者都不点 = 不做镜像源配置）----
        StepDef {
            id: "registry-private".into(),
            group: GROUP_DOCKER.into(),
            title: "设置私服接入（只改 Docker）".into(),
            order: 43,
            families: vec![],
            roles: vec![],
            script: Some(ScriptSource::Embedded(ScriptName::BkSetupRegistryClient)),
            template: "bash {script} --target docker {tls} {addr} {restart}".into(),
            params: vec![
                ParamDef::text("addr", "私服地址", "", None, true)
                    .with_help("host:port，如 192.168.40.91:5000；多个用空格或逗号分隔"),
                ParamDef::select(
                    "tls",
                    "私服协议",
                    &[
                        ("", "HTTP 私服（默认，加入 insecure-registries）"),
                        ("--https", "可信 HTTPS 私服（不加入 insecure-registries）"),
                        ("--self-signed", "自签 HTTPS 私服（加入 insecure-registries）"),
                    ],
                    0,
                )
                .with_help("受系统 CA 信任的 HTTPS 私服无需加入 insecure-registries"),
                ParamDef::checkbox("restart", "写完自动重启 docker", true, "--restart"),
            ],
            needs_root: true,
            pty: false,
            confirm_token: None,
            danger: Danger::Normal,
            caps: CapFlags::default(),
            suggest_skip_if_direct: false,
            description: "只改 Docker 的 /etc/docker/daemon.json：把私服地址写入 insecure-registries \
                （可信 HTTPS 私服不加入），让 docker pull 192.168.40.91:5000/redis:7 这类带前缀的 \
                镜像直连私服。**不碰 containerd、不碰 registry-mirrors**。要让 nginx 等 docker.io \
                原名走加速器/内网缓存，请再跑「设置公共加速器」；K8s 节点请到 K8s 集群组配置 containerd。\
                地址按累加合并，多次/多个地址互不覆盖".into(),
            native: false,
        },
        StepDef {
            id: "registry-accelerator".into(),
            group: GROUP_DOCKER.into(),
            title: "设置公共加速器（只改 Docker）".into(),
            order: 42,
            families: vec![],
            roles: vec![],
            script: Some(ScriptSource::Embedded(ScriptName::BkSetupRegistryClient)),
            template: "bash {script} --target docker --mirror {mirror} {restart}".into(),
            params: vec![
                ParamDef::text("mirror", "加速器地址(可留空)", "", None, false)
                    .with_help("留空=用「设置 → 镜像加速器」里的列表（设置页为空时本步会报错，\
可直接在此填地址）；可填多个（逗号/空格分隔，按序回退），也可填内网代理缓存地址，如 192.168.40.91:5000"),
                ParamDef::checkbox("restart", "写完自动重启 docker", true, "--restart"),
            ],
            needs_root: true,
            pty: false,
            confirm_token: None,
            danger: Danger::Normal,
            caps: CapFlags::default(),
            suggest_skip_if_direct: false,
            description: "只改 Docker 的 /etc/docker/daemon.json 的 registry-mirrors，让 \
                docker pull nginx 这类 docker.io 镜像走公共加速器或内网 pull-through 缓存；\
                http:// 的 mirror 会自动把 host:port 补进 insecure-registries（否则 Docker 报 \
                server gave HTTP response to HTTPS client）。**不碰 containerd**。地址留空用「设置 → 镜像加速器」；\
                重复执行以最后一次的 mirror 列表整份替换（旧配置有备份）".into(),
            native: false,
        },
        // ---- K8s ----
        StepDef {
            id: "k8s".into(),
            group: GROUP_K8S.into(),
            title: "安装 kubelet/kubeadm/kubectl".into(),
            order: 50,
            families: both.clone(),
            roles: vec![],            script: Some(pf(ScriptName::SetupDeb, ScriptName::SetupRhel)),
            template: "bash {script} k8s -k {series}".into(),
            params: vec![param_k8s_series(
                "pkgs.k8s.io 只维护最近三个 minor（旧 series 冻结且收不到补丁）；装哪个大版本，之后升级也只在该 series 内",
            )],
            needs_root: true,
            pty: false,
            confirm_token: None,
            danger: Danger::Normal,
            caps: CapFlags::default(),
            suggest_skip_if_direct: false,
            description: "官方 pkgs.k8s.io 源；含 cri-tools（节点排障用 crictl）；deb 系装完自动锁版本".into(),
            native: false,
        },
        // ---- containerd：安装 / 配置 / 私服接入 / 公共加速器，四件事彻底拆开 ----
        StepDef {
            id: "containerd-install".into(),
            group: GROUP_K8S.into(),
            title: "安装 containerd".into(),
            order: 58,
            families: both.clone(),
            roles: vec![],
            script: Some(pf(ScriptName::SetupDeb, ScriptName::SetupRhel)),
            template: "bash {script} containerd-install".into(),
            params: vec![],
            needs_root: true,
            pty: false,
            confirm_token: None,
            danger: Danger::Normal,
            caps: CapFlags::default(),
            suggest_skip_if_direct: false,
            description: "只安装/升级 containerd 到 >= 1.7（CRI v1，kubeadm 硬要求）：已有 >= 1.7 直接跳过；\
                低于 1.7 时打印红色 [ERROR] 提示并自动从 docker-ce 源升级 containerd.io \
                （只装 runtime，不装 Docker）。不改 config.toml、不碰 certs.d".into(),
            native: false,
        },
        StepDef {
            id: "proxy-containerd".into(),
            group: GROUP_K8S.into(),
            title: "容器代理配置".into(),
            order: 59,
            families: vec![],
            roles: vec![],
            script: Some(ScriptSource::Embedded(ScriptName::SetupProxy)),
            template: "bash {script} containerd".into(),
            params: vec![],
            needs_root: true,
            pty: false,
            confirm_token: None,
            danger: Danger::Normal,
            caps: CapFlags::default(),
            suggest_skip_if_direct: true,
            description: "给 containerd（CRI）配代理并重启 containerd：写 \
                /etc/systemd/system/containerd.service.d/proxy.conf（EnvironmentFile=-/etc/environment）。\
                无直连网络的节点建议在「配置 containerd」之前执行——kubelet/CRI 拉镜像走 daemon，\
                drop-in 先就位最稳（pause 预拉由脚本从 /etc/environment 现读代理，需先跑「代理接入 apply」）；\
                只连内网私服的机器可不跑。重启 containerd 会短暂中断本机容器".into(),
            native: false,
        },
        StepDef {
            id: "containerd-config".into(),
            group: GROUP_K8S.into(),
            title: "配置 containerd".into(),
            order: 60,
            families: both.clone(),
            roles: vec![],
            script: Some(pf(ScriptName::SetupDeb, ScriptName::SetupRhel)),
            template: "bash {script} containerd-config".into(),
            params: vec![],
            needs_root: true,
            pty: false,
            confirm_token: None,
            danger: Danger::Normal,
            caps: CapFlags::default(),
            suggest_skip_if_direct: false,
            description: "只做 containerd 基础配置：启用 config_path=/etc/containerd/certs.d \
                （旧式 registry.mirrors 先迁移到 certs.d 再移除，避免 2.x 互斥报错）、\
                SystemdCgroup=true、对齐 kubeadm 要求的 pause 版本、校验 CRI 并预拉 pause。\
                **常规不写任何 hosts.toml**（仅旧式 registry.mirrors 迁移时写缺失文件）：安装由「安装 containerd」负责；拉镜像代理由 K8s 组「容器代理配置」卡负责（按需）；\
                docker.io mirror 与 registry.k8s.io 映射由「设置公共加速器」负责，私服直连由「设置私服接入」负责".into(),
            native: false,
        },
        StepDef {
            id: "k8s-registry-private".into(),
            group: GROUP_K8S.into(),
            title: "设置私服接入（只改 containerd）".into(),
            order: 62,
            families: both.clone(),
            roles: vec![],
            script: Some(ScriptSource::Embedded(ScriptName::BkSetupRegistryClient)),
            template: "bash {script} --target containerd {tls} {addr} {restart}".into(),
            params: vec![
                ParamDef::text("addr", "私服地址", "", None, true)
                    .with_help("host:port，如 192.168.40.91:5000；多个用空格或逗号分隔"),
                ParamDef::select(
                    "tls",
                    "私服协议",
                    &[
                        ("", "HTTP 私服（默认，hosts.toml 走 http://）"),
                        ("--https", "可信 HTTPS 私服（hosts.toml 走 https://）"),
                        ("--self-signed", "自签 HTTPS（hosts.toml 写 skip_verify）"),
                    ],
                    0,
                ),
                ParamDef::checkbox("restart", "写完自动重启 containerd", true, "--restart"),
            ],
            needs_root: true,
            pty: false,
            confirm_token: None,
            danger: Danger::Normal,
            caps: CapFlags::default(),
            suggest_skip_if_direct: false,
            description: "只改 containerd 的 /etc/containerd/certs.d/<私服地址>/hosts.toml，让 kubelet/crictl \
                拉 192.168.40.91:5000/redis:7 这类带前缀镜像时按 HTTP/HTTPS 直连私服；\
                **不碰 Docker 的 daemon.json、不碰 docker.io**。地址按累加合并，与 Docker 侧互不覆盖".into(),
            native: false,
        },
        StepDef {
            id: "k8s-registry-accelerator".into(),
            group: GROUP_K8S.into(),
            title: "设置公共加速器（只改 containerd）".into(),
            order: 61,
            families: both.clone(),
            roles: vec![],
            script: Some(ScriptSource::Embedded(ScriptName::BkSetupRegistryClient)),
            template: "bash {script} --target containerd --mirror {mirror} {restart}".into(),
            params: vec![
                ParamDef::text("mirror", "加速器地址(可留空)", "", None, false)
                    .with_help("留空=用「设置 → 镜像加速器」里的列表（设置页为空时本步会报错，\
可直接在此填地址）；可填多个（逗号/空格分隔，按序回退），也可填内网代理缓存地址，如 192.168.40.91:5000"),
                ParamDef::checkbox("restart", "写完自动重启 containerd", true, "--restart"),
            ],
            needs_root: true,
            pty: false,
            confirm_token: None,
            danger: Danger::Normal,
            caps: CapFlags::default(),
            suggest_skip_if_direct: false,
            description: "统管 containerd 侧镜像源：写 /etc/containerd/certs.d/docker.io/hosts.toml \
                （让 kubelet/crictl 拉 flannel/nginx 等 docker.io 镜像透明走公共加速器或内网 pull-through 缓存）\
                与 /etc/containerd/certs.d/registry.k8s.io/hosts.toml（kubeadm 改写 sandbox 时的阿里云兜底映射，\
                已有文件不覆盖）。**不碰 Docker 的 daemon.json**。须在「配置 containerd」之后执行；\
                地址留空用「设置 → 镜像加速器」；重复执行以最后一次的 mirror 列表整份替换".into(),
            native: false,
        },
        // ---- node-prep（K8s 管理页·节点准备：worker 侧 hostname/swap；控制面由 init 覆盖） ----
        StepDef {
            id: "k8s-node-prep".into(),
            group: GROUP_K8S.into(),
            title: "节点准备 (hostname/swap/内核)".into(),
            order: 45,
            families: both.clone(),
            roles: vec![],
            script: Some(pf(ScriptName::SetupDeb, ScriptName::SetupRhel)),
            template: "bash {script} node-prep {hostname} {disable_swap}".into(),
            params: vec![
                ParamDef::text("hostname", "主机名 (Node 名)", "", Some("-n"), false)
                    .with_help("k8s Node 名(=主机名),留空时默认取机器名;各节点必须唯一——\
                        云镜像默认全同名,不设则 worker join 撞 Node 名"),
                ParamDef::checkbox("disable_swap", "关闭 swap", true, "--disable-swap")
                    .with_help("kubelet 预检要求；含 fstab 注释与 zram-generator 处理，重启不复活"),
            ],
            needs_root: true,
            pty: false,
            confirm_token: None,
            danger: Danger::Normal,
            caps: CapFlags::default(),
            suggest_skip_if_direct: false,
            description: "worker 加入前的前置：唯一主机名（k8s Node 名）+ 关闭 swap（含 zram）+\
                内核前置（overlay/br_netfilter、ip_forward=1、bridge-nf-call）+ CNI 基础二进制；\
                join 前必须先在 worker 上跑本步，否则 kubeadm join 预检会报 ip_forward 不是 1。\
                控制面的同名事项在「初始化控制面」卡片里".into(),
            native: false,
        },
        // ---- k8s-hosts（集群 /etc/hosts 解析：init/node-prep 只补本机，本步补齐跨节点互认） ----
        StepDef {
            id: "k8s-hosts".into(),
            group: GROUP_K8S.into(),
            title: "配置集群 hosts 解析".into(),
            order: 47,
            families: both.clone(),
            roles: vec![],
            script: Some(pf(ScriptName::SetupDeb, ScriptName::SetupRhel)),
            template: "bash {script} hosts-add {entries}".into(),
            params: vec![
                ParamDef::text("entries", "hosts 映射（每行 IP 主机名）", "", None, false)
                    .with_help("留空自动取所属集群全部成员的 IP 与 Node 名（未归属集群时只写本机自解析，幂等无害）；也可手填，每行一条 'IP 主机名'"),
            ],
            needs_root: true,
            pty: false,
            confirm_token: None,
            danger: Danger::Normal,
            caps: CapFlags::default(),
            suggest_skip_if_direct: false,
            description: "幂等同步全集群 IP↔主机名映射到本机 /etc/hosts（改前备份）；\
                init/节点准备已自动补本机自解析，本步补跨节点互认，防止 kubeadm/kubelet/flannel 解析不到对端".into(),
            native: false,
        },
        // ---- init-precheck（init 前只读预检：把镜像仓库/CRI/pause/代理问题提前暴露） ----
        StepDef {
            id: "init-precheck".into(),
            group: GROUP_K8S.into(),
            title: "环境预检 (init 前)".into(),
            order: 65,
            families: both.clone(),
            roles: vec![Role::ControlPlane],
            script: Some(pf(ScriptName::SetupDeb, ScriptName::SetupRhel)),
            template: "bash {script} precheck".into(),
            params: vec![],
            needs_root: true,
            pty: false,
            confirm_token: None,
            danger: Danger::Normal,
            caps: CapFlags::default(),
            suggest_skip_if_direct: false,
            description: "init 前只读环境预检：kubeadm/containerd CRI、swap、本地 pause 镜像、\
                阿里云仓库与各控制面镜像 manifest 可达性、containerd 代理 drop-in、docker.io 加速器、\
                磁盘/时间/内核开关；有 [fail] 先处理，不要把环境问题当成脚本故障".into(),
            native: false,
        },
        // ---- init ----
        StepDef {
            id: "init".into(),
            group: GROUP_K8S.into(),
            title: "初始化控制面".into(),
            order: 70,
            families: both.clone(),
            roles: vec![Role::ControlPlane],            script: Some(pf(ScriptName::SetupDeb, ScriptName::SetupRhel)),
            template: "bash {script} init {advertise} {cidr} {hostname} {disable_swap} {disable_firewall} {selinux_permissive}".into(),
            params: vec![
                ParamDef::text("advertise", "advertise IP", "", Some("-a"), false)
                    .with_help("多网卡/多 IP 时指定 apiserver 广播地址"),
                ParamDef::text("cidr", "Pod CIDR", "10.244.0.0/16", Some("-c"), false)
                    .with_help("与 flannel 默认段一致；CNI 步骤会自动读取这个配置"),
                ParamDef::text("hostname", "主机名", "", Some("--hostname"), false)
                    .with_help("留空默认取机器名。k8s Node 名=主机名，各节点必须唯一\
                        （云镜像默认全同名，不设 worker join 会撞名）"),
                ParamDef::checkbox("disable_swap", "关闭 swap", true, "--disable-swap"),
                ParamDef::checkbox("disable_firewall", "关闭 firewalld（RHEL 系）", false, "--disable-firewall")
                    .with_help("firewalld 激活时必须勾选，否则 init 拒绝执行"),
                ParamDef::checkbox("selinux_permissive", "SELinux 设为 permissive（RHEL 系）", false, "--selinux-permissive"),
            ],
            needs_root: true,
            pty: false,
            confirm_token: None,
            danger: Danger::Warn,
            caps: CapFlags::default(),
            suggest_skip_if_direct: false,
            description: "kubeadm init，下载 ~300MB 镜像需数分钟".into(),
            native: false,
        },
        // ---- CNI ----
        StepDef {
            id: "cni".into(),
            group: GROUP_K8S.into(),
            title: "安装 CNI (flannel/calico)".into(),
            order: 80,
            families: both.clone(),
            roles: vec![],            script: Some(pf(ScriptName::SetupDeb, ScriptName::SetupRhel)),
            template: "bash {script} cni {cni}".into(),
            params: vec![
                ParamDef::select("cni", "网络插件", &[("flannel", "flannel（轻量；无网络策略）"), ("calico", "calico（生产；支持 NetworkPolicy）")], 0)
                    .with_help("pod 网段自动读取 init 时的配置；生产建议 calico"),
            ],
            needs_root: true,
            pty: false,
            confirm_token: None,
            danger: Danger::Normal,
            caps: CapFlags::default(),
            suggest_skip_if_direct: false,
            description: "flannel 开箱即用；calico 生产用（含 NetworkPolicy）。节点 ~1-5 分钟后 Ready".into(),
            native: false,
        },
        // ---- join（控制面侧：生成命令）----
        StepDef {
            id: "join-cp".into(),
            group: GROUP_K8S.into(),
            title: "生成 worker join 命令".into(),
            order: 90,
            families: both.clone(),
            roles: vec![Role::ControlPlane],            script: Some(pf(ScriptName::SetupDeb, ScriptName::SetupRhel)),
            template: "bash {script} join".into(),
            params: vec![],
            needs_root: true,
            pty: false,
            confirm_token: None,
            danger: Danger::Normal,
            caps: CapFlags { capture_join: true, ..CapFlags::default() },
            suggest_skip_if_direct: false,
            description: "kubeadm token create --print-join-command；抓到的命令存入所属组，供批量页一键下发".into(),
            native: false,
        },
        // ---- join（worker 侧：执行命令）----
        StepDef {
            id: NATIVE_JOIN_WORKER.into(),
            group: GROUP_K8S.into(),
            title: "加入集群 (join)".into(),
            order: 95,
            families: vec![],
            roles: vec![Role::Worker],            script: None,
            template: String::new(),
            params: vec![],
            needs_root: true,
            pty: false,
            confirm_token: None,
            danger: Danger::Normal,
            caps: CapFlags::default(),
            suggest_skip_if_direct: false,
            description: "执行所属组控制面抓到的 join 命令（先在控制面跑「生成 join 命令」）；\
                kubeadm 的 kubelet-check 阶段最长静默 4m，GUI 自动打心跳喂看门狗，请勿手动中断".into(),
            native: true,
        },
        // ---- reset ----
        StepDef {
            id: "reset".into(),
            group: GROUP_K8S.into(),
            title: "销毁集群 (reset)".into(),
            order: 110,
            families: both.clone(),
            roles: vec![],            script: Some(pf(ScriptName::SetupDeb, ScriptName::SetupRhel)),
            template: "bash {script} reset -y".into(),
            params: vec![],
            needs_root: true,
            pty: true,
            confirm_token: Some("reset".into()),
            danger: Danger::Destructive,
            caps: CapFlags::default(),
            suggest_skip_if_direct: false,
            description: "kubeadm reset：删除本节点所有集群数据（GUI 代答确认词 reset）".into(),
            native: false,
        },
    ];

    // ---- 更新/维护（运维日常动作；order 190+ 排在流水线尾部，按需勾选）----
    // 「刷新软件源索引」卡片已移除（2026-12-27）：deb/rhel 的装包自带刷新（2026-12-31 起
    // stamp+TTL 跨操作持久，TTL 内后续操作跳过刷新，失败不阻断）——独立刷新步骤成了冗余；
    // 脚本侧 index-update 动作保留给 CLI。只想刷不升：跑「更新系统软件包」前看它说明。
    let sys_update = StepDef {
        id: "sys-update".into(),
        group: GROUP_MIRROR.into(),
        title: "更新系统软件包".into(),
        order: 200,
        families: both.clone(),
        roles: vec![],        script: Some(pf(ScriptName::SetupDeb, ScriptName::SetupRhel)),
        template: "bash {script} update".into(),
        params: vec![],
        needs_root: true,
        pty: false,
        confirm_token: None,
        danger: Danger::Warn,
        caps: CapFlags::default(),
        suggest_skip_if_direct: false,
        description: "刷新索引并升级全部软件包（deb: apt upgrade 非交互、配置冲突保留原值；\
            rhel: dnf upgrade）。**不含内核**——内核更新请用专门的「更新系统内核」步骤（需重启）。\
            只想刷索引不升级：用「刷新软件源索引」".into(),
        native: false,
    };

    let kernel_update = StepDef {
        id: "kernel-update".into(),
        group: GROUP_MIRROR.into(),
        title: "更新系统内核".into(),
        order: 230,
        families: both.clone(),
        roles: vec![],        script: Some(pf(ScriptName::SetupDeb, ScriptName::SetupRhel)),
        template: "bash {script} kernel-update".into(),
        params: vec![],
        needs_root: true,
        pty: false,
        confirm_token: None,
        danger: Danger::Warn,
        caps: CapFlags::default(),
        suggest_skip_if_direct: false,
        description: "单独升级内核（deb: 探测元包 generic/virtual/hwe 等后显式升级 + 固件；\
            rhel: dnf update kernel*）。**需重启才生效**——建议在可接受的重启窗口执行，\
            远程重启用运维台的 reboot；旧内核保留，起不来可在 grub 选旧版回退".into(),
        native: false,
    };

    let docker_update = StepDef {
        id: "docker-update".into(),
        group: GROUP_DOCKER.into(),
        title: "更新 Docker CE".into(),
        order: 210,
        families: both.clone(),
        roles: vec![],        script: Some(pf(ScriptName::SetupDeb, ScriptName::SetupRhel)),
        template: "bash {script} docker-update".into(),
        params: vec![],
        needs_root: true,
        pty: false,
        confirm_token: None,
        danger: Danger::Warn,
        caps: CapFlags::default(),
        suggest_skip_if_direct: false,
        description: "把 docker-ce/containerd/buildx/compose 插件升到仓库最新版\
            （不动仓库与 daemon.json 配置）。升级会自动重启 docker daemon，容器按 restart 策略恢复".into(),
        native: false,
    };

    let repo_switch = StepDef {
        id: "repo-switch".into(),
        group: GROUP_K8S.into(),
        title: "切 K8s 软件源到目标系列".into(),
        order: 219,
        families: both.clone(),
        roles: vec![],        script: Some(pf(ScriptName::SetupDeb, ScriptName::SetupRhel)),
        template: "bash {script} repo-switch -k {series}".into(),
        params: vec![param_k8s_series(
            "跨 minor 升级第一步：把本机 pkgs.k8s.io 源切到目标系列并刷新索引（每个节点都要做）",
        )],
        needs_root: true,
        pty: false,
        confirm_token: None,
        danger: Danger::Normal,
        caps: CapFlags::default(),
        suggest_skip_if_direct: false,
        description: "只改 kubernetes 源文件并刷新包索引，不装/不卸任何包（幂等，重跑同内容）；\
            切完后走「K8s 管理」页的 upgrade-precheck → upgrade-control → upgrade-node \
            完成受控升级；系列内补丁升级仍用「更新 K8s 组件」".into(),
        native: false,
    };

    let k8s_update = StepDef {
        id: "k8s-update".into(),
        group: GROUP_K8S.into(),
        title: "更新 K8s 组件".into(),
        order: 220,
        families: both.clone(),
        roles: vec![],        script: Some(pf(ScriptName::SetupDeb, ScriptName::SetupRhel)),
        template: "bash {script} k8s-update -k {series}".into(),
        params: vec![param_k8s_series("必须与本机已装系列一致（脚本会拒绝跨 minor）")],
        needs_root: true,
        pty: false,
        confirm_token: None,
        danger: Danger::Warn,
        caps: CapFlags::default(),
        suggest_skip_if_direct: false,
        description: "系列内补丁升级 kubelet/kubeadm/kubectl（deb: 解锁→升级→再锁版本；\
            rhel: --disableexcludes 绕过 repo 排除）。本机已装 kubeadm 的系列与所选不同时\
            脚本直接拒绝——跨 minor 必须走受控升级链：repo-switch → upgrade-precheck → \
            upgrade-control（仅首控制面）→ upgrade-node。只更新二进制，\
            控制面集群本体升级仍需 kubeadm upgrade apply".into(),
        native: false,
    };

    v.extend([sys_update, docker_update, repo_switch, k8s_update, kernel_update]);

    // ---- K8s day-2 运维（k8s-ops.sh，v1.0；order 240+，按需勾选）----
    // 与发行版无关的单脚本（不区分 deb/rhel），控制面动作限定 roles。
    // 破坏性动作（drain/restore）走 PTY + confirm_token 代答，与 reset 同协议。
    let kops = |id: &str, title: &str, order: u32| -> StepDef {
        StepDef {
            id: id.into(),
            group: GROUP_K8S_OPS.into(),
            title: title.into(),
            order,
            families: both.clone(),
            roles: vec![Role::ControlPlane],            script: Some(ScriptSource::Embedded(ScriptName::K8sOps)),
            template: String::new(),
            params: vec![],
            needs_root: true,
            pty: false,
            confirm_token: None,
            danger: Danger::Normal,
            caps: CapFlags::default(),
            suggest_skip_if_direct: false,
            description: String::new(),
            native: false,
        }
    };

    let mut kops_status = kops("kops-status", "K8s 集群巡检", 240);
    kops_status.template = "bash {script} status".into();
    kops_status.description = "节点/异常 Pod/kubelet/etcd 健康/证书到期一次看完；\
        发现异常退出码 1（[STATUS] failed），巡检批次里一眼区分健康机".into();

    let mut kops_backup = kops("kops-etcd-backup", "etcd 快照备份", 241);
    kops_backup.template = "bash {script} etcd-backup {dir} {keep}".into();
    kops_backup.params = vec![
        ParamDef::text("dir", "备份目录", "/var/backups/k8s-etcd", None, false),
        ParamDef::text("keep", "保留份数", "5", Some("-k"), false),
    ];
    kops_backup.description = "借运行中的 etcd 静态 Pod 执行 snapshot save（hostPath 直落宿主机，\
        不依赖容器里有 tar），保存前先验证快照可读，按份数滚动清理".into();

    let mut kops_restore = kops("kops-etcd-restore", "恢复 etcd 快照 ⚠️", 242);
    kops_restore.template = "bash {script} etcd-restore {snapshot} -y".into();
    kops_restore.params = vec![ParamDef::text(
        "snapshot",
        "快照文件路径",
        "/var/backups/k8s-etcd/etcd-snapshot-XXXXXXXX-XXXXXX.db",
        None,
        true,
    )
    .with_help("etcd-backup 产物；HA 集群恢复本成员后，其余控制面需清 /var/lib/etcd 重新 join")];
    kops_restore.pty = true;
    kops_restore.confirm_token = Some("restore".into());
    kops_restore.danger = Danger::Destructive;
    kops_restore.description = "全站最高危：停 kubelet + 摘静态 Pod 清单 + 备份 /var/lib/etcd 后按快照重建，\
        再恢复清单（GUI 代答确认词 restore；旧数据保留在 /var/lib/etcd.bak-时间戳）".into();

    let mut kops_certs_check = kops("kops-certs-check", "K8s 证书到期检查", 243);
    kops_certs_check.template = "bash {script} certs-check".into();
    kops_certs_check.description = "kubeadm certs check-expiration；证书默认一年期，\
        到期 apiserver 整体趴窝——建议每月巡检，剩 30 天内就续期".into();

    let mut kops_certs_renew = kops("kops-certs-renew", "K8s 证书全量续期", 244);
    kops_certs_renew.template = "bash {script} certs-renew".into();
    kops_certs_renew.danger = Danger::Warn;
    kops_certs_renew.description = "kubeadm certs renew all（先整份备份 /etc/kubernetes/pki）+ 重启 kubelet，\
        控制面短暂抖动后自动恢复".into();

    // 与 certs-renew 同序号：靠插入顺序排在其后、upgrade-plan（245）之前
    let mut kops_upgrade_precheck = kops("kops-upgrade-precheck", "升级前置检查 (只读)", 244);
    kops_upgrade_precheck.template = "bash {script} upgrade-precheck -k {series}".into();
    kops_upgrade_precheck.params = vec![param_kops_series(
        "目标系列（留当前系列=按当前系列检查）；切源（repo-switch）之后跑才有目标版本的包索引",
    )];
    kops_upgrade_precheck.roles = vec![];
    kops_upgrade_precheck.description = "跨 minor 升级前的本机只读预检：cgroup v2、时间同步、\
        containerd 按目标系列分档（1.36+ 要求 2.x）、crictl 实测 CRI、CNI 二进制与 flannel、\
        版本偏差（拒绝降级/跳 minor）、目标镜像是否已在本地镜像库、pause 与 sandbox_image 对齐；\
        全过打 [STATUS] ok，有失败项 [STATUS] failed 且退出码 1".into();

    let mut kops_upgrade_plan = kops("kops-upgrade-plan", "查看 K8s 升级计划", 245);
    kops_upgrade_plan.template = "bash {script} upgrade-plan".into();
    kops_upgrade_plan.description = "kubeadm upgrade plan（只读）；自动刷新包索引保证版本列表是新的".into();

    let mut kops_upgrade_control = kops("kops-upgrade-control", "升级控制面 (仅首节点)", 246);
    kops_upgrade_control.template = "bash {script} upgrade-control -k {series} -y".into();
    kops_upgrade_control.params = vec![param_kops_series(
        "官方升级路径: 先控制面后 worker，逐系列小步走；kubeadm 装包/钉版/锁版本脚本自动处理",
    )];
    kops_upgrade_control.danger = Danger::Warn;
    kops_upgrade_control.description = "官方流程: 备份 /etc/kubernetes/pki -> etcd 快照（带 \
        pre-upgrade 标记、不参与轮转）-> 装新 kubeadm -> kubeadm upgrade apply -> drain 本节点 \
        (5m 超时) -> 装新 kubelet/kubectl -> daemon-reload + 重启 -> uncordon -> 验收 \
        (节点 Ready + kubelet 版本)；仅允许在第一个控制面节点执行（其余控制面用 upgrade-node），\
        已在该系列最新补丁时自动 [STATUS] skipped".into();

    let mut kops_drain = kops("kops-drain", "排水节点 (cordon+drain)", 247);
    kops_drain.template = "bash {script} drain {node} {force} -y".into();
    kops_drain.params = vec![
        ParamDef::text("node", "目标节点名", "", None, true).with_help("kubectl get nodes 里的名字"),
        ParamDef::checkbox("force", "连孤儿 Pod 一起驱逐 (--force)", false, "--force"),
    ];
    kops_drain.pty = true;
    kops_drain.confirm_token = Some("drain".into());
    kops_drain.danger = Danger::Warn;
    kops_drain.description = "在控制面上远程排水其他节点（驱逐的业务 Pod 会在别处重建）；\
        --ignore-daemonsets --delete-emptydir-data --timeout=5m 固定带上（GUI 代答确认词 drain）".into();

    let mut kops_uncordon = kops("kops-uncordon", "解除节点排水", 248);
    kops_uncordon.template = "bash {script} uncordon {node}".into();
    kops_uncordon.params = vec![ParamDef::text("node", "目标节点名", "", None, true)];
    kops_uncordon.description = "kubectl uncordon；已是可调度状态时 [STATUS] skipped".into();

    let mut kops_upgrade_node = kops("kops-upgrade-node", "升级本节点 (worker/次控制面)", 249);
    kops_upgrade_node.template = "bash {script} upgrade-node -k {series} {drain} -y".into();
    kops_upgrade_node.params = vec![
        param_kops_series(""),
        ParamDef::checkbox("drain", "不排水本机 (--no-drain)", false, "--no-drain")
            .with_help("默认升级前排水（5m 超时）+ 升级后自动恢复调度；单节点集群排水会短暂中断集群 DNS，勾这个跳过"),
    ];
    kops_upgrade_node.roles = vec![];
    kops_upgrade_node.danger = Danger::Warn;
    kops_upgrade_node.description = "默认排水 -> kubeadm upgrade node -> 装新 kubelet/kubectl -> \
        daemon-reload + 重启 -> 恢复调度 -> 验收（节点 Ready + kubelet 版本）；\
        在第一个控制面节点上执行会被拒绝（那里用 upgrade-control）；控制面必须先升".into();

    // ---- 控制面兼跑业务（机器不够的经典玩法：单节点/小集群让 master 也调度业务 Pod）----
    let mut kops_workload_on = kops("kops-workload-on", "控制面兼跑业务 (去调度污点)", 254);
    kops_workload_on.template = "bash {script} workload-on".into();
    kops_workload_on.description = "去掉控制面的 node-role.kubernetes.io/control-plane:NoSchedule 污点，\
        业务 Pod 开始往 master 上调度（单节点集群即成）；已是免污点状态时 [STATUS] skipped".into();

    let mut kops_workload_off = kops("kops-workload-off", "恢复控制面隔离 (重加污点)", 255);
    kops_workload_off.template = "bash {script} workload-off".into();
    kops_workload_off.description = "重新打上 control-plane:NoSchedule 污点：业务 Pod 不再往 master 调度\
        （已在跑的业务 Pod 不驱逐，重排时才挪走）；已是隔离状态时 [STATUS] skipped".into();

    // ---- 应用级排查（只读三件套 + 删除；凭据同 drain: admin.conf/KUBECONFIG）----
    let mut kops_pods = kops("kops-pods", "K8s Pod 列表", 250);
    kops_pods.template = "bash {script} pods {ns}".into();
    kops_pods.params = vec![ParamDef::text("ns", "命名空间", "", Some("-n"), false)
        .with_help("留空=全部命名空间")];
    kops_pods.description = "kubectl get pods -o wide（带 IP/节点列）；先看列表再用详情/日志定位".into();

    let mut kops_describe = kops("kops-describe", "K8s 资源详情", 251);
    kops_describe.template = "bash {script} describe {type} {name} {ns}".into();
    kops_describe.params = vec![
        ParamDef::text("type", "资源类型", "", None, true)
            .with_help("pod / svc / deploy / node / ns / cm ...（支持缩写）"),
        ParamDef::text("name", "资源名", "", None, true),
        ParamDef::text("ns", "命名空间", "", Some("-n"), false),
    ];
    kops_describe.description = "kubectl describe 原样输出；Events 在最下面，排障先看它".into();

    let mut kops_logs = kops("kops-logs", "K8s Pod 日志", 252);
    kops_logs.template = "bash {script} logs {pod} {ns} {container} {tail} {previous}".into();
    kops_logs.params = vec![
        ParamDef::text("pod", "Pod 名", "", None, true),
        ParamDef::text("ns", "命名空间", "", Some("-n"), false),
        ParamDef::text("container", "容器名", "", Some("-c"), false)
            .with_help("多容器 Pod 必填；单容器留空"),
        ParamDef::text("tail", "尾部行数", "200", Some("--tail"), false),
        ParamDef::checkbox("previous", "看上一次崩溃实例 (--previous)", false, "--previous")
            .with_help("CrashLoopBackOff 时看上次挂掉前的日志"),
    ];
    kops_logs.description = "kubectl logs（截尾输出，适配任务日志面板）；实时跟踪 -f 请 SSH 到节点直接敲".into();

    let mut kops_delete = kops("kops-delete", "K8s 删除资源 ⚠️", 253);
    kops_delete.template = "bash {script} delete {type} {name} {ns} -y".into();
    kops_delete.params = vec![
        ParamDef::text("type", "资源类型", "", None, true)
            .with_help("pod / svc / deploy / ...（删 namespace 会连带全部资源）"),
        ParamDef::text("name", "资源名", "", None, true),
        ParamDef::text("ns", "命名空间", "", Some("-n"), false),
    ];
    kops_delete.pty = true;
    kops_delete.confirm_token = Some("delete".into());
    kops_delete.danger = Danger::Destructive;
    kops_delete.description = "kubectl delete（GUI 代答确认词 delete）；删 deploy/ns 会连带终止其下 Pod".into();

    v.extend([kops_status, kops_backup, kops_restore, kops_certs_check, kops_certs_renew,
              kops_upgrade_precheck, kops_upgrade_plan, kops_upgrade_control, kops_drain,
              kops_uncordon, kops_upgrade_node, kops_pods, kops_describe, kops_logs, kops_delete,
              kops_workload_on, kops_workload_off]);

    // ---- KVM 系列（apt 系与 dnf/yum 系宿主机，x86_64 / aarch64）----
    // 基础四步（check/oslist/osdb-update/install）在装机向导展示；其余由 KVM 管理页使用。
    // order 排在 mirror(30) 之后、docker(40) 之前：连跑时先换国内源再装 KVM
    // （deb 走 apt、RHEL 系走 dnf——选哪个由脚本按机器上真实存在的包管理器决定）。
    // families 留空 = 任何 Linux 都适用：装不了的系统（zypper/无包管理器）由脚本明确报错，
    // 其余子命令只依赖 virsh。
    let kvm_base = |id: &str, title: &str, order: u32| -> StepDef {
        StepDef {
            id: id.into(),
            group: GROUP_CUSTOM.into(),
            title: title.into(),
            order,
            families: vec![],
            roles: vec![],
            script: Some(ScriptSource::Embedded(ScriptName::KvmSetup)),
            template: String::new(),
            params: vec![],
            needs_root: true,
            pty: false,
            confirm_token: None,
            danger: Danger::Normal,
            caps: CapFlags::default(),
            suggest_skip_if_direct: false,
            description: String::new(),
            native: false,
        }
    };

    let mut check = kvm_base("kvm-check", "KVM 硬件就绪检查", 35);
    check.group = GROUP_KVM.into();
    check.template = "bash {script} check".into();
    check.needs_root = false;
    check.description = "CPU 虚拟化能力检查（x86 看 VT-x/AMD-V，ARM 看 /dev/kvm）与嵌套虚拟化；不就绪时退出码 1".into();

    let mut oslist = kvm_base("kvm-oslist", "列出可用 os-variant", 36);
    oslist.group = GROUP_KVM.into();
    oslist.template = "bash {script} oslist".into();
    oslist.needs_root = false;
    oslist.description = "create -o 的合法值参考（输出原文展示）".into();

    let mut osdb = kvm_base("kvm-osdb-update", "更新 osinfo 系统库", 37);
    osdb.group = GROUP_KVM.into();
    osdb.template = "bash {script} osdb-update".into();
    osdb.description = "oslist 数据源太旧时用：先走发行版仓库升级，\
        不够再导入上游库（GitLab，国内网络不稳）。纯离线做法：把 osinfo-db-*.tar.xz \
        经「文件传输」传到远端 .config/linux-setup-gui/ 后再跑本步，自动本地导入。\
        跑完重跑「列出可用 os-variant」刷新候选".into();

    let mut install = kvm_base("kvm-install", "安装 KVM (qemu/libvirt)", 38);
    install.group = GROUP_KVM.into();
    install.template = "bash {script} install {gui}".into();
    install.params = vec![ParamDef::checkbox("gui", "安装图形管理界面 virt-manager", false, "--gui")];
    install.description = "qemu + libvirt + virt-install：按宿主机的包管理器自动选 apt 或 dnf/yum\
        （Ubuntu/Debian 与 Fedora/RHEL/Rocky/Alma 及其衍生版，x86_64/aarch64），加入 libvirt/kvm 组；\
        装完自动重探测，成功后在「KVM 管理」页的宿主机下拉里可选".into();

    let mut bridge = kvm_base("kvm-bridge", "桥接网卡 → br0", 30);
    bridge.template = "bash {script} bridge --rollback -i {iface} -b {br}".into();
    bridge.params = vec![
        ParamDef::text("iface", "宿主机网卡", "", None, true)
            .with_help("探测后自动带入默认路由网卡；多网卡时是下拉框"),
        ParamDef::text("br", "桥名", "br0", None, true),
    ];
    bridge.pty = true;
    bridge.danger = Danger::Warn;
    bridge.caps = caps_net();
    bridge.description = "宿主机 IP 移到 br0，网络瞬断。改网络带自动回滚：GUI 另开连接确认，\
netplan 与 NetworkManager 两条路径都有；nmcli 路径的确认提问 GUI 代答 y".into();

    let mut natrange = kvm_base("kvm-natrange", "修改 NAT 网段", 32);
    natrange.template = "bash {script} natrange {cidr} {dstart} {dend} -y".into();
    natrange.params = vec![
        ParamDef::text("cidr", "新网段 CIDR", "192.168.100.0/24", None, true)
            .with_help("网关=网段+1，DHCP=网段+2 ~ 广播-1（可留空自定义起止）；\
                与宿主机内网重叠会被拒绝——想让 VM 进内网请用「桥接网卡 → br0」"),
        ParamDef::text("dstart", "DHCP 起始(可选)", "", Some("--dhcp-start"), false)
            .with_help("留空=网段+2（如 192.168.100.2）"),
        ParamDef::text("dend", "DHCP 结束(可选)", "", Some("--dhcp-end"), false)
            .with_help("留空=广播-1（如 192.168.100.254）"),
    ];
    natrange.danger = Danger::Warn;
    natrange.description = "virsh net-edit 的非交互替代：重写 default NAT 网段并重启网络；\
        运行中的 NAT VM 要重启才拿新地址；与宿主机内网重叠会被脚本直接拒绝".into();

    let mut create = kvm_base("kvm-create", "创建虚拟机", 40);
    create.template = "bash {script} create -n {name} -m {mem} -c {vcpu} -s {disk} -u {vmuser} {vmpass} {osvar} {net} {autostart} {source}".into();
    create.params = vec![
        ParamDef::text("name", "VM 名称", "", None, true),
        ParamDef::text("mem", "内存 MB", "2048", None, true),
        ParamDef::text("vcpu", "vCPU", "2", None, true),
        ParamDef::text("disk", "磁盘 GB", "20", None, true),
        ParamDef::text("vmuser", "登录用户", "", None, true)
            .with_help("留空 = 自动带入宿主机的登录账号（打开卡片即填入）"),
        // 密码经 stdin 传给脚本（--pass-stdin）：命令行在远端 ps 和本机 trace.log 里都可见
        ParamDef::text("vmpass", "登录密码", "", None, false)
            .via_stdin("--pass-stdin")
            .with_help("留空=自动生成。密码不经过命令行、也不写进日志；\
                创建完成后在清单该 VM 的「记录凭据」里查看"),
        ParamDef::text("osvar", "os-variant", "ubuntu24.04", Some("-o"), true)
            .with_help("执行「列出可用 os-variant」后此参数变下拉框（候选=本机真实可用值）；\
                CentOS/Debian/AlmaLinux/Rocky 的 os-variant 会让默认云镜像自动跟着切，不用手填 URL。\
                本机 osinfo-db 不认识该值时脚本自动回落 generic（可先跑「更新 osinfo 系统库」）"),
        ParamDef::select("net", "网络", &[("--bridge br0", "桥接 br0"), ("--nat", "NAT")], 0)
            .with_help("点「刷新」虚拟机清单后自动探测本机网桥：br0 不存在时桥接项置灰并默认选 NAT"),
        ParamDef::checkbox("autostart", "宿主机开机自启", false, "--autostart"),
        ParamDef::text("cloud_url", "云镜像 URL(可选)", "", None, false)
            .with_help("留空=按 os-variant 自动选国内源（Ubuntu=清华；CentOS/Debian=南大；\
                Fedora=中科大动态解析；AlmaLinux=阿里云；Rocky 仅有官方源、内网需代理），\
                镜像的架构跟随宿主机（x86_64 / aarch64）。只在装未内置的系统（FreeBSD、\
                openEuler 等）、镜像站路径变动救急时才需要手填"),
        ParamDef::text("iso", "ISO 路径(可选)", "", None, false)
            .with_help("与云镜像二选一；ISO 方式需进 console 手动安装"),
    ];
    create.caps = CapFlags { capture_vm_pass: true, ..CapFlags::default() };
    create.danger = Danger::Warn;
    create.description = "cloud-init 注入账号+密码（免密 sudo）；登录密码填了就用填的，\
        留空才随机生成——创建完成后账号密码自动记入「记录凭据」，密码不再出现在日志里".into();

    let mut list = kvm_base("kvm-list", "虚拟机列表", 50);
    list.template = "bash {script} list".into();
    // 脚本的 do_list 要求 root，这里必须跟着要——否则非 root 登录用户下这一步必然
    // 以 "Must run as root" 失败（与其余 VM 管理步骤保持同一口径）
    list.description = "virsh list --all（与其余 VM 管理步骤一样需要 root）".into();

    let mut start = kvm_base("kvm-start", "启动 VM", 60);
    start.template = "bash {script} start {name}".into();
    start.params = vec![ParamDef::text("name", "VM 名称", "", None, true)];

    let mut reboot = kvm_base("kvm-reboot", "重启 VM", 61);
    reboot.template = "bash {script} reboot {name}".into();
    reboot.params = vec![ParamDef::text("name", "VM 名称", "", None, true)];
    reboot.description = "宿主机侧 virsh reboot（ACPI 重启运行中 VM，无需 VM 的 SSH 凭据）".into();

    let mut stop = kvm_base("kvm-stop", "优雅关机 VM", 62);
    stop.template = "bash {script} stop {name} {force}".into();
    stop.params = vec![
        ParamDef::text("name", "VM 名称", "", None, true),
        ParamDef::checkbox("force", "强制断电 (-f，30 秒未关机也可直接勾)", false, "-f"),
    ];

    let mut destroy = kvm_base("kvm-destroy", "永久删除 VM", 64);
    destroy.template = "bash {script} destroy {name} -y {snap}".into();
    destroy.params = vec![
        ParamDef::text("name", "VM 名称", "", None, true),
        ParamDef::checkbox("snap", "删除前先打快照", false, "--snapshot")
            .with_help("先打内部快照（tag 自动 snap-<时间戳>，存在 qcow2 磁盘内），\
                快照失败则中止删除、原 VM 不动；恢复用「快照管理 → 恢复 VM 快照」。\
                注意删除成功后磁盘连同快照一起消失"),
    ];
    destroy.danger = Danger::Destructive;
    destroy.description = "删除 VM 定义 + 磁盘，不可恢复；勾选快照则删除前先打内部快照\
        （虚拟机清单行的「销毁」始终直接删，不走快照）".into();

    let mut resize = kvm_base("kvm-resize", "调整 VM 规格", 65);
    resize.template = "bash {script} resize {name} {mem} {vcpu} {disk}".into();
    // 三个规格参数全可选（留空的维度不动），脚本侧校验数值与"至少给一项"
    resize.params = vec![
        ParamDef::text("name", "VM 名称", "", None, true),
        ParamDef::text("mem", "内存 MB(可选)", "", Some("-m"), false)
            .with_help("新内存（MB），仅关机状态可改（create 不预留热扩上限）；留空不动"),
        ParamDef::text("vcpu", "vCPU(可选)", "", Some("-c"), false)
            .with_help("新 vCPU 数，仅关机状态可改；留空不动"),
        ParamDef::text("disk", "磁盘扩容(可选)", "", Some("--disk"), false)
            .with_help("只扩大：+20G（现值上加）或 40G（目标值），小于现值被脚本拒绝；\
                运行中在线扩（virsh blockresize），关机走 qemu-img resize；\
                扩完需在 VM 内 growpart + resize2fs/xfs_growfs 扩文件系统"),
    ];
    resize.danger = Danger::Warn;
    resize.description = "调整已存在 VM 的内存/CPU/磁盘。内存与 CPU 仅关机状态可改，\
运行中执行会被脚本拒绝并提示先「优雅关机 VM」；磁盘只扩大不缩小（qcow2 收缩丢数据，\
正路是新建大盘迁移）。请求值与现值相同则记 skipped；磁盘扩完后需在 VM 内扩文件系统".into();

    let mut autostart = kvm_base("kvm-autostart", "开机自启开关", 66);
    autostart.template = "bash {script} autostart {name} {state}".into();
    autostart.params = vec![
        ParamDef::text("name", "VM 名称", "", None, true),
        ParamDef::select("state", "状态", &[("on", "on"), ("off", "off")], 0),
    ];

    let mut unbridge = kvm_base("kvm-unbridge", "撤销桥接", 70);
    unbridge.template = "bash {script} unbridge --rollback -b {br}".into();
    unbridge.params = vec![ParamDef::text("br", "桥名", "br0", None, true)];
    unbridge.pty = true;
    unbridge.danger = Danger::Warn;
    unbridge.caps = caps_net();
    unbridge.description = "网卡恢复直连 IP。改网络带自动回滚：GUI 另开连接确认，\
netplan 与 NetworkManager 两条路径都有".into();

    let mut uninstall = kvm_base("kvm-uninstall", "卸载 KVM", 72);
    uninstall.template = "bash {script} uninstall -y {purge}".into();
    uninstall.params = vec![ParamDef::checkbox(
        "purge",
        "同时删除全部虚拟机磁盘",
        false,
        "--purge-disks",
    )];
    uninstall.danger = Danger::Destructive;
    uninstall.confirm_token = Some("yes".into());
    uninstall.pty = true;

    // ---- 快照/克隆（清单行按钮也会自动填参数后调用）----
    let mut snapshot = kvm_base("kvm-snapshot", "创建 VM 快照", 80);
    snapshot.template = "bash {script} snapshot {name} {tag}".into();
    snapshot.params = vec![
        ParamDef::text("name", "VM 名称", "", None, true),
        ParamDef::text("tag", "快照 tag", "", None, false)
            .with_help("留空 = 自动生成 snap-<时间戳>"),
    ];
    snapshot.description = "virsh snapshot-create-as 内部快照（qcow2，运行中可打，含内存状态）".into();

    let mut snap_list = kvm_base("kvm-snapshot-list", "列出 VM 快照", 81);
    snap_list.template = "bash {script} snapshot-list {name}".into();
    snap_list.params = vec![ParamDef::text("name", "VM 名称", "", None, true)];
    snap_list.needs_root = false;

    let mut snap_restore = kvm_base("kvm-snapshot-restore", "恢复 VM 快照", 82);
    snap_restore.template = "bash {script} snapshot-restore {name} {tag} -y".into();
    snap_restore.params = vec![
        ParamDef::text("name", "VM 名称", "", None, true),
        ParamDef::text("tag", "快照 tag", "", None, true),
    ];
    snap_restore.danger = Danger::Warn;
    snap_restore.description = "virsh snapshot-revert：VM 回滚到快照时刻，之后的变更全部丢失".into();

    let mut snap_delete = kvm_base("kvm-snapshot-delete", "删除 VM 快照", 83);
    snap_delete.template = "bash {script} snapshot-delete {name} {tag}".into();
    snap_delete.params = vec![
        ParamDef::text("name", "VM 名称", "", None, true),
        ParamDef::text("tag", "快照 tag", "", None, true),
    ];

    // S5 事件响应：一键隔离（先快照、断业务网保管理网）与取证包（只读采集离线打包）
    let mut isolate = kvm_base("kvm-isolate", "一键隔离 VM", 85);
    isolate.template = "bash {script} isolate {name} -y --keep {keep}".into();
    isolate.params = vec![
        ParamDef::text("name", "VM 名称", "", None, true),
        ParamDef::text("keep", "保留的网卡源", "default", None, false)
            .with_help("默认保留 NAT default（跳板链经宿主机到 VM 的 NAT IP）；\
                管理路径挂在桥接上时填 br0"),
    ];
    // 隔离会卸业务网卡：走 Destructive 确认框（带二次口令门，与 KVM 页「隔离」按钮同口径）
    isolate.danger = Danger::Destructive;
    isolate.description = "事件响应：先打 pre-isolate 快照，再卸掉源不是 keep 的全部网卡\
        （运行中 live+config，关机仅 config）；会把网卡卸光的配置被拒绝；无可卸网卡时幂等".into();

    let mut forensics = kvm_base("kvm-forensics", "VM 取证包", 86);
    forensics.template = "bash {script} forensics {name} {target}".into();
    forensics.params = vec![
        ParamDef::text("name", "VM 名称", "", None, true),
        ParamDef::text("target", "guest SSH 地址", "", None, true)
            .with_help("user@VM-IP（如 root@192.168.122.10）；宿主机需有到该 VM 的 SSH key"),
    ];
    forensics.danger = Danger::Warn;
    forensics.description = "只读取证打包（tar.gz 0600，落在 VM 磁盘目录）：宿主机侧 virsh \
        dumpxml/网卡/快照 + guest 侧进程/连接/cron/timers/units/authorized_keys/最近 7 天改动\
        （ssh BatchMode 到不了则只留宿主机侧现场）。取证先于处置，分析离线做".into();

    let mut clone = kvm_base("kvm-clone", "克隆 VM", 84);
    clone.template = "bash {script} clone {src} -n {dst} -y".into();
    clone.params = vec![
        ParamDef::text("src", "源 VM", "", None, true),
        ParamDef::text("dst", "新 VM 名称", "", None, true),
    ];
    clone.danger = Danger::Warn;
    clone.description = "virt-clone 全量磁盘复制（源 VM 必须关机）；新 VM 的 machine-id 与源相同，\
        同 NAT 段可能同 IP，登录后清一次 /etc/machine-id 即可".into();

    // 预览云镜像 URL：只解析+HEAD 探测，把 404 提前到创建之前暴露（日志打印 CN/OFFICIAL 标签）。
    // osvar 不设独立参数——执行/预览时由 img_url_params() 注入「创建虚拟机」卡片的当前值
    let mut imgurl = kvm_base("kvm-img-url", "预览云镜像 URL", 39);
    imgurl.template = "bash {script} img-url -o {osvar} {cloud_url}".into();
    imgurl.params = vec![
        ParamDef::text("cloud_url", "云镜像 URL(可选)", "", None, false)
            .with_help("填了则只检查这个 URL；留空则按「创建虚拟机」卡片的 os-variant 自动解析并当场探测"),
    ];
    imgurl.needs_root = false;
    imgurl.description = "只解析+探测镜像 URL（不下载不建 VM），os-variant 自动取「创建虚拟机」\
        卡片的当前值：日志打印 [info] cloud image (CN mirror, direct) 或 \
        (OFFICIAL, proxy may be needed) 标签与文件大小；URL 不可达（404/断网）当场报错\
        ——创建前就知道会不会 404".into();

    v.extend([check, oslist, osdb, imgurl, install, bridge, natrange, create, list, start, reboot, stop, destroy, resize, autostart, unbridge, uninstall,
        snapshot, snap_list, snap_restore, snap_delete, clone, isolate, forensics]);

    // ---- docker 镜像备份系列（备份页使用；工作目录参数）----
    let bk_base = |id: &str, title: &str, order: u32, script: ScriptSource| -> StepDef {
        StepDef {
            id: id.into(),
            group: GROUP_CUSTOM.into(),
            title: title.into(),
            order,
            families: vec![],
            roles: vec![],            script: Some(script),
            template: String::new(),
            params: vec![],
            needs_root: false,
            pty: false,
            confirm_token: None,
            danger: Danger::Normal,
            caps: CapFlags { parse_summary: true, ..CapFlags::default() },
            suggest_skip_if_direct: false,
            description: String::new(),
            native: false,
        }
    };

    let mut bk_gen = bk_base("bk-gen", "生成镜像清单 images.txt", 10, ScriptSource::Embedded(ScriptName::BkGenImages));
    bk_gen.template = "mkdir -p {workdir} && cd {workdir} && bash {script} {out}".into();
    bk_gen.needs_root = true;
    bk_gen.params = vec![
        ParamDef::text("workdir", "工作目录", "/root/docker-backup", None, true)
            .with_help("输出都在这个目录，脚本会自动创建"),
        ParamDef::text("out", "输出文件名", "images.txt", None, false),
    ];
    bk_gen.description = "全量镜像清单（compose/k8s 里声明但缺失的以 # 注释列出）".into();

    let mut checkimg = bk_base("bk-check", "预筛 blob 缺失镜像", 20, ScriptSource::Embedded(ScriptName::BkCheckImages));
    checkimg.template = "mkdir -p {workdir} && cd {workdir} && bash {script} {threshold}".into();
    checkimg.needs_root = true;
    checkimg.params = vec![
        ParamDef::text("workdir", "工作目录", "/root/docker-backup", None, true),
        ParamDef::text("threshold", "阈值 %", "10", None, false)
            .with_help("CONTENT < DISK×阈值% 视为缺 blob，导出必坏包"),
    ];
    checkimg.description = "containerd 存储的已知坑（moby#49473）；退出码 2=有嫌疑镜像".into();

    let mut export = bk_base("bk-export", "导出镜像包", 30, ScriptSource::Embedded(ScriptName::BkExport));
    export.template = "mkdir -p {workdir} && cd {workdir} && ALLOW_PULL={allow_pull} WITH_MERGED={with_merged} bash {script} {group}".into();
    export.needs_root = true;
    export.params = vec![
        ParamDef::text("workdir", "工作目录", "/root/docker-backup", None, true),
        ParamDef::text("group", "组名", "", None, true).with_help("用于区分来源，如 测试组/机器名"),
        ParamDef::checkbox("allow_pull", "缺失镜像尝试 docker pull（需能出网）", false, "1"),
        ParamDef::checkbox("with_merged", "额外生成分片包（>2G 自动 split）", false, "1"),
    ];
    export.danger = Danger::Warn;
    export.description = "退出码恒为 0，结果以日志汇总行（总计/成功/失败）为准".into();

    let mut export_check = bk_base("bk-export-check", "校验已有导出包", 40, ScriptSource::Embedded(ScriptName::BkExport));
    export_check.template = "mkdir -p {workdir} && cd {workdir} && bash {script} check {group}".into();
    export_check.needs_root = true;
    export_check.params = vec![
        ParamDef::text("workdir", "工作目录", "/root/docker-backup", None, true),
        ParamDef::text("group", "组名(留空=全部)", "", None, false),
    ];

    let mut imp_check = bk_base("bk-import-check", "汇总机: 校验 submissions", 50, ScriptSource::Embedded(ScriptName::BkImport));
    imp_check.template = "mkdir -p {workdir} && cd {workdir} && bash {script} check {dir}".into();
    imp_check.params = vec![
        ParamDef::text("workdir", "工作目录", "/root/docker-import", None, true),
        ParamDef::text("dir", "包目录", "submissions", None, false),
    ];

    let mut imp_load = bk_base("bk-import-load", "汇总机: 校验并 docker load", 52, ScriptSource::Embedded(ScriptName::BkImport));
    imp_load.template = "mkdir -p {workdir} && cd {workdir} && bash {script} load-only {dir}".into();
    imp_load.needs_root = true;
    imp_load.params = vec![
        ParamDef::text("workdir", "工作目录", "/root/docker-import", None, true),
        ParamDef::text("dir", "包目录", "submissions", None, false),
    ];

    let mut imp_registry = bk_base("bk-import-registry", "汇总机: load + push 到 registry", 54, ScriptSource::Embedded(ScriptName::BkImport));
    imp_registry.template = "mkdir -p {workdir} && cd {workdir} && bash {script} registry {dir} {url}".into();
    imp_registry.needs_root = true;
    imp_registry.danger = Danger::Warn;
    imp_registry.params = vec![
        ParamDef::text("workdir", "工作目录", "/root/docker-import", None, true),
        ParamDef::text("dir", "包目录", "submissions", None, false),
        ParamDef::text("url", "registry 地址", "localhost:5000", None, true),
    ];

    let mut imp_harbor = bk_base("bk-import-harbor", "汇总机: load + push 到 Harbor", 56, ScriptSource::Embedded(ScriptName::BkImport));
    imp_harbor.template = "mkdir -p {workdir} && cd {workdir} && bash {script} harbor {dir} {url}".into();
    imp_harbor.needs_root = true;
    imp_harbor.danger = Danger::Warn;
    imp_harbor.params = vec![
        ParamDef::text("workdir", "工作目录", "/root/docker-import", None, true),
        ParamDef::text("dir", "包目录", "submissions", None, false),
        ParamDef::text("url", "Harbor 地址/项目", "registry.internal:443/base", None, true)
            .with_help("需先在机器上 docker login（非交互环境脚本拒绝代登录）"),
    ];

    // ---- 内网私服系列：解决"每台机器重复拉同一批镜像"（详见 scripts/README.md 的镜像备份/私服章节）----
    // 私服 + 缓存合成一张卡（setup-registry.sh v1.2.0 的 pair 动作，一键装俩容器）：
    // 两者都是 registry 镜像，但 REGISTRY_PROXY_REMOTEURL 一设实例即只读，
    // 私服(可 push)与 docker.io 缓存不能合一，脚本里是两个容器/端口/数据目录。
    // 部署幂等（防覆盖）：同名容器 /v2/ 健康就跳过沿用现网镜像/端口/目录（旧版部署或
    // 自建的也沿用，label 只标注来源），参数不一致以现网为准；不健康才拒绝重建；
    // 镜像版本不一致只 [warn] 不自动升级；端口被占自动顺延
    // ---- 原生：探测汇总机现网 registry 参数 → 覆盖保存到部署卡输入框 ----
    // 「卡片预填 ≠ 执行取值」：这里直接写 machine.params["bk-registry-host"]——卡片渲染、
    // ensure_params 执行取值、连跑队列读的是同一份数据，覆盖即三处同步；部署脚本侧
    // 仍有「同名容器健康即沿用现网」的兜底，两边语义一致（setup-registry.sh facts 同款）
    let mut reg_facts = bk_base(NATIVE_REGISTRY_FACTS, "汇总机: 探测现网私服参数(预填部署卡)", 42, ScriptSource::Embedded(ScriptName::BkSetupRegistry));
    reg_facts.script = None;
    reg_facts.native = true;
    reg_facts.needs_root = true;
    reg_facts.template = String::new();
    reg_facts.description = "只读探测这台机器上已有的 registry / registry-cache 容器（镜像/端口/数据目录/上游/健康），\
        把结果覆盖保存到「部署 registry 私服(+docker.io 缓存)」卡的输入框。已安装的机器先跑它再部署，\
        参数就和现网一致，不会再出现「传入端口与现网不一致」的沿用警告；没装的机器输出 state=absent，\
        输入框保持默认值".into();

    let mut reg_host = bk_base("bk-registry-host", "汇总机: 部署 registry 私服(+docker.io 缓存)", 44, ScriptSource::Embedded(ScriptName::BkSetupRegistry));
    reg_host.template = "REGISTRY_IMAGE={image} REGISTRY_DATA_DIR={data_dir} CACHE_ENABLED={cache_enabled} CACHE_DATA_DIR={cache_data_dir} REG_CACHE_UPSTREAM={upstream} bash {script} pair {port} {cache_port}".into();
    reg_host.needs_root = true;
    reg_host.params = vec![
        ParamDef::text("image", "registry 镜像", "registry:3.1.4", None, false),
        ParamDef::text("port", "私服端口", "5000", None, false),
        ParamDef::text("data_dir", "私服数据目录", "/data/registry", None, false),
        ParamDef::checkbox("cache_enabled", "同时部署 docker.io 缓存代理(5001)", true, "1"),
        ParamDef::text("cache_port", "缓存端口", "5001", None, false),
        ParamDef::text("cache_data_dir", "缓存数据目录", "/data/registry-cache", None, false),
        ParamDef::text("upstream", "缓存上游镜像站", "https://docker.1ms.run", None, false),
    ];
    reg_host.description = "一键装俩容器：registry(5000，可 push 的私有仓库，import/push-images 把镜像推进来) \
        + registry-cache(5001，docker.io pull-through 缓存，只能拉不能推、只对 docker.io 生效——\
        REGISTRY_PROXY_REMOTEURL 一设即只读，与私服必须分容器)。镜像版本可随上游升级换新（输入框）。\
        已装健康则自动跳过沿用现网（重复执行安全；不健康才拒绝重建，提示 remove，数据目录保留），\
        建议先跑「探测现网私服参数」卡把输入框刷成现网值，避免传入参数与现网不一致的沿用警告。\
        装完按日志提示给客户端跑 setup-registry-client.sh（私服地址 + --mirror 缓存地址）并放行防火墙端口".into();

    let mut reg_harbor = bk_base("bk-registry-harbor", "汇总机: 部署 Harbor", 46, ScriptSource::Embedded(ScriptName::BkSetupRegistry));
    reg_harbor.template = "HARBOR_HOST={host} bash {script} harbor {pkg}".into();
    reg_harbor.needs_root = true;
    reg_harbor.danger = Danger::Warn;
    reg_harbor.params = vec![
        ParamDef::text("pkg", "离线安装包路径", "", None, true)
            .with_help("harbor-offline-installer-*.tgz，先传到这台机器；放当前目录可只填文件名"),
        ParamDef::text("host", "访问主机名", "registry.internal", None, false),
    ];
    reg_harbor.description = "UI/权限/垃圾回收一步到位（2C4G+）；自动生成最小 harbor.yml（http），\
        admin 初始密码打印在日志里；客户端需 /etc/hosts 解析主机名".into();

    let mut reg_probe = bk_base("bk-registry-probe", "客户端: 探测私服地址", 47, ScriptSource::Embedded(ScriptName::BkSetupRegistryClient));
    reg_probe.template = "bash {script} probe {port} {addr}".into();
    reg_probe.needs_root = false;
    reg_probe.params = vec![
        ParamDef::text("port", "私服端口", "5000", None, false),
        ParamDef::text("addr", "直连地址(可选)", "", None, false)
            .with_help("桥接网络填 91 的内网 IP（如 192.168.40.91）；NAT 虚拟机留空，自动探测默认网关（=宿主机）"),
    ];
    reg_probe.description = "接入前先跑：逐个候选测 http://地址:端口/v2/（200/401 都算通），\
        顺便看仓库存货与 5001 缓存实例，日志直接给出下一步的接入命令；无需 root".into();

    let mut reg_client = bk_base("bk-registry-client", "客户端: 接入私服配置", 48, ScriptSource::Embedded(ScriptName::BkSetupRegistryClient));
    reg_client.template = "bash {script} {target} {mode} {tls} {addrs} {mirror} {restart}".into();
    reg_client.needs_root = true;
    reg_client.params = vec![
        ParamDef::select(
            "target",
            "配置面",
            &[
                ("--target both", "Docker + containerd（默认）"),
                ("--target docker", "只改 Docker（daemon.json）"),
                ("--target containerd", "只改 containerd（certs.d）"),
            ],
            0,
        )
        .with_help("两边配置面独立：Docker 读 daemon.json，kubelet/crictl 读 containerd certs.d"),
        ParamDef::select(
            "mode",
            "操作",
            &[
                ("", "配置/更新（默认）"),
                ("show", "查看当前配置（show）"),
                ("remove", "移除指定地址（remove）"),
            ],
            0,
        )
        .with_help("show 无需填地址；remove 时在下面填要移除的私服地址/缓存地址"),
        ParamDef::select(
            "tls",
            "私服协议",
            &[
                ("", "HTTP 私服（默认）"),
                ("--https", "可信 HTTPS 私服（不加 insecure-registries）"),
                ("--self-signed", "自签 HTTPS（containerd 写 skip_verify）"),
            ],
            0,
        ),
        ParamDef::text("addrs", "私服地址", "", None, false)
            .with_help("host:port，如 192.168.40.9:5000；多个用空格或逗号分隔（累加合并）；配置/移除时填，show 可留空"),
        ParamDef::text("mirror", "缓存/加速器地址(可选)", "", Some("--mirror"), false)
            .with_help("只对 docker.io 生效；可填多个（逗号/空格分隔，按序回退）；留空=不动已有 mirror 配置\
（要用设置页加速器列表请到 Docker/K8s 组的「设置公共加速器」卡片留空地址）；\
重复执行整份替换上次 mirror 列表；http:// 的 mirror 自动补 host:port 到 insecure-registries"),
        ParamDef::checkbox("restart", "写完自动重启 target 涉及的服务（打断运行中的容器）", false, "--restart"),
    ];
    reg_client.description = "高级全量入口（适合复杂布局）：先选配置面 Docker / containerd / 两边；\
        私服地址（可多个，累加）按配置面写 daemon.json insecure-registries 与 \
        certs.d/<地址>/hosts.toml；--mirror（可多个）配 registry-mirrors 与 certs.d/docker.io \
        （docker.io 镜像透明走缓存/加速器，整份替换上次列表；不带 --mirror 不动 mirror）；\
        可信 HTTPS 私服选 --https 则不加入 insecure-registries；操作可选配置/show/remove；\
        默认只提示重启，勾选才真重启".into();

    let mut pushimg = bk_base("bk-push-images", "本机镜像直推私服", 58, ScriptSource::Embedded(ScriptName::BkPushImages));
    pushimg.template = "mkdir -p {workdir} && cd {workdir} && bash {script} {addr} {all} {images}".into();
    pushimg.needs_root = true;
    pushimg.danger = Danger::Warn;
    pushimg.params = vec![
        ParamDef::text("workdir", "工作目录", "/root/docker-backup", None, true),
        ParamDef::text("addr", "私服地址", "", None, true)
            .with_help("host:port，如 192.168.40.9:5000"),
        ParamDef::checkbox("all", "推送本机全部镜像（--all）", true, "--all")
            .with_help("默认推本机全部带 tag 镜像；只推部分就取消勾选并填下面的镜像列表"),
        ParamDef::text("images", "镜像(可选)", "", None, false)
            .with_help("空格分隔多个；填了则只推这些（优先于全量勾选）。都不填时按本目录 images.txt"),
    ];
    pushimg.description = "不走备份包直接 tag+push（只推本机已有的，不联网拉）；layer 去重，重复跑不浪费带宽".into();

    // ---- skopeo 一步入私服系列：不落盘 tar、免 insecure-registries（不重启 docker）----
    let mut syncpush = bk_base("bk-sync-push", "源机: skopeo 一步直推私服", 59, ScriptSource::Embedded(ScriptName::BkSyncImages));
    syncpush.template = "mkdir -p {workdir} && cd {workdir} && bash {script} push {addr} {ns} {images} {all} {pull}".into();
    syncpush.needs_root = true;
    syncpush.params = vec![
        ParamDef::text("workdir", "工作目录", "/root/docker-sync", None, true),
        ParamDef::text("addr", "私服地址", "", None, true)
            .with_help("host:port，如 192.168.40.9:5000；--tls-verify=false 单次直推，无需配 insecure-registries"),
        ParamDef::text("ns", "命名空间(可选)", "", Some("--namespace"), false)
            .with_help("仓库名前缀，如 group-a → 私服/group-a/镜像名；registry 首次 push 自动建仓库，多机收集防同名互覆"),
        ParamDef::text("images", "镜像(可选)", "", None, false)
            .with_help("空格分隔多个；填了则只推这些（优先于全量勾选）。都不填时按本目录 images.txt，没有就报错"),
        ParamDef::checkbox("all", "推送本机全部镜像（--all）", true, "--all")
            .with_help("默认推本机全部带 tag 镜像；只推部分就取消勾选并填上面的镜像列表"),
        ParamDef::checkbox("pull", "缺失自动从公网/镜像站仓到仓直拷补拉（--pull-missing）", false, "--pull-missing"),
    ];
    syncpush.description = "skopeo 从本机 docker 直拷进私服，不落盘 tar；本机缺的可顺带从公网补齐（不落本机）。\
        skopeo 未装会尝试 apt/dnf 自动装；离线机器请先手工装 skopeo".into();

    let mut syncpull = bk_base("bk-sync-pull", "私服机: 从源机 ssh 拉取镜像", 60, ScriptSource::Embedded(ScriptName::BkSyncImages));
    syncpull.template = "mkdir -p {workdir} && cd {workdir} && REGISTRY_ADDR={addr} bash {script} pull {src} {ns} {images}".into();
    syncpull.needs_root = true;
    syncpull.params = vec![
        ParamDef::text("workdir", "工作目录", "/root/docker-sync", None, true),
        ParamDef::text("src", "源机 ssh 地址", "", None, true)
            .with_help("[user@]主机，如 root@192.168.40.21；需先在本机 ssh-copy-id 配免密（BatchMode 不交互输密码）"),
        ParamDef::text("addr", "目标私服地址", "127.0.0.1:5000", None, false),
        ParamDef::text("ns", "命名空间(可选)", "", Some("--namespace"), false)
            .with_help("建议填来源组/机器名，收集多台机器时防同名互覆"),
        ParamDef::text("images", "镜像(可选)", "", None, false)
            .with_help("空格分隔；留空则收集源机全部镜像（自动跳过 dangling/私服自身）"),
    ];
    syncpull.description = "源机连不通私服时的反向收集：ssh docker save 流式 load 回本机（不落盘），\
        再 skopeo 推入私服；传输进度实时回显".into();

    v.extend([bk_gen, checkimg, export, export_check,
        reg_facts, reg_host, reg_harbor, reg_probe, reg_client,
        imp_check, imp_load, imp_registry, imp_harbor, pushimg,
        syncpush, syncpull]);

    // 大流量长作业统一打标：凡是经网络下载几百 MB~GB 级包/镜像的步骤，总超时下限 24h
    // （LONG_JOB_TIMEOUT_SECS），不被全局 1h 掐断——慢链路（实测代理 28kB/s）下 1h 连
    // 正常下载都不够；无输出看门狗（心跳喂着）与手动取消不受影响。轻量步骤
    // （配置改写 / 本地扫描 / 秒级 virsh）保持全局上限，作为失控保险丝
    for s in &mut v {
        if LONG_JOB_STEPS.contains(&s.id.as_str()) {
            s.caps.long_job = true;
        }
    }

    v.sort_by_key(|s| s.order);
    v
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parse_ports_sections_and_truncation() {
        let out = "port exposure audit (read-only): listeners / DNAT / K8s NodePort / NAT VMs\n\
                   ---PORTS---\n\
                   listen|tcp|0.0.0.0:22|sshd\n\
                   listen|udp|0.0.0.0:53|dnsmasq\n\
                   dnat|-A PREROUTING -d 10.0.0.5/32 -p tcp --dport 8080 -j DNAT --to-destination 192.168.122.50:8080\n\
                   nodeport|default/nginx|31234:80/TCP\n\
                   vm|web1|running|192.168.122.50/24|52:54:00:aa\n\
                   ---END---\n\
                   [STATUS] ok\n";
        let entries = parse_ports(out).expect("完整块应可解析");
        assert_eq!(entries.len(), 5);
        assert_eq!(entries[0].kind, "listen");
        assert_eq!(entries[0].cols.join("|"), "tcp|0.0.0.0:22|sshd");
        assert_eq!(entries[2].kind, "dnat");
        assert_eq!(entries[3].cols.join("|"), "default/nginx|31234:80/TCP");
        assert_eq!(entries[4].cols.join("|"), "web1|running|192.168.122.50/24|52:54:00:aa");
        // 缺收尾 ---END--- = 截断 -> None（调用方保留上次数据）
        let truncated = out.replace("---END---\n", "");
        assert!(parse_ports(&truncated).is_none());
        // 块没起头（命令没跑成）-> None
        assert!(parse_ports("no marker at all").is_none());
    }

    fn distro(family: Option<Family>, id: &str) -> DistroInfo {
        DistroInfo {
            family,
            id: id.into(),
            version: "1".into(),
            codename: String::new(),
            arch: "x86_64".into(),
            pretty: String::new(),
        }
    }

    #[test]
    fn steps_unique_and_sorted() {
        let v = builtin_steps();
        let mut ids: Vec<_> = v.iter().map(|s| s.id.clone()).collect();
        ids.sort();
        ids.dedup();
        assert_eq!(ids.len(), v.len(), "步骤 id 重复");
        let orders: Vec<_> = v.iter().map(|s| s.order).collect();
        assert!(orders.windows(2).all(|w| w[0] <= w[1]), "声明顺序应按 order 排列");
    }

    // S5 隔离卡：keep 必须带 --keep 旗标——裸位置参数会被 do_isolate 的 *) 分支
    // 判成未知参数 die（review P0：KVM 页按钮与卡片都走同一模板，必失败）
    #[test]
    fn kvm_isolate_template_passes_keep_flag() {
        let v = builtin_steps();
        let s = v.iter().find(|s| s.id == "kvm-isolate").expect("kvm-isolate 卡片");
        assert!(
            s.template.contains("-y --keep {keep}"),
            "isolate 模板 must pass --keep, got: {}",
            s.template
        );
        assert_eq!(s.danger, Danger::Destructive, "隔离走 Destructive 确认（带口令门）");
    }

    // ---- join 心跳包装（join_worker_cmd）----

    // 包装必须是「单命令」：env no_proxy 前缀 + bash -c 单参数（shell_quote 整体引起来）——
    // wrap_final 生成 `sudo {inner}` 直跑，inner 里的裸分号会被拆成 sudo 一段 + 裸跑多段
    #[test]
    fn join_worker_cmd_single_command_shape() {
        let jc = "kubeadm join 10.0.0.1:6443 --token abc.123 --discovery-token-ca-cert-hash sha256:deadbeef";
        let cmd = join_worker_cmd("10.0.0.0/8 192.168.0.0/16", jc);
        assert!(
            cmd.starts_with(
                "env no_proxy='10.0.0.0/8 192.168.0.0/16' NO_PROXY='10.0.0.0/8 192.168.0.0/16' bash -c '"
            ),
            "前缀应为 env no_proxy/NO_PROXY + bash -c 单引号参数: {cmd}"
        );
        assert!(cmd.ends_with("'"), "bash -c 参数应整体以单引号收尾: {cmd}");
    }

    // 心跳喂狗：kubeadm 的 kubelet-check 阶段最长静默 4m > 无输出看门狗默认 180s，
    // 包装里必须有 [hb] 心跳行，且间隔（20s）小于看门狗最小可配值（settings.max(30)）
    #[test]
    fn join_worker_cmd_heartbeat_feeds_watchdog() {
        let cmd = join_worker_cmd("x", "kubeadm join 10.0.0.1:6443 --token abc.123");
        assert!(cmd.contains("sleep 20"), "心跳间隔 20s 应小于看门狗最小可配值 30s: {cmd}");
        assert!(cmd.contains("[hb] kubeadm join still running"), "缺少 [hb] 心跳行: {cmd}");
    }

    // 退出码透传：GUI 靠 bash -c 的退出码判 join 成败（失败走「join 有残留」提示），
    // kubeadm 后台跑后必须 wait 原进程并 exit 其状态，不能吞成 0
    #[test]
    fn join_worker_cmd_propagates_exit_code() {
        let cmd = join_worker_cmd("x", "kubeadm join 10.0.0.1:6443 --token abc.123");
        for frag in ["& pid=$!", "wait \"$pid\"", "rc=$?", "exit \"$rc\""] {
            assert!(cmd.contains(frag), "缺少退出码透传片段 {frag:?}: {cmd}");
        }
    }

    // join 命令原样进入包装，不得被改写/截断（含 --certificate-key 等控制面 join flag）
    #[test]
    fn join_worker_cmd_keeps_join_command_verbatim() {
        let jc = "kubeadm join 10.0.0.1:6443 --token abc.123 --discovery-token-ca-cert-hash sha256:cafe";
        let cmd = join_worker_cmd("x", jc);
        assert!(cmd.contains(jc), "join 命令应原样携带: {cmd}");
    }

    // ---- 内网私服系列（bk-registry-* / bk-push-images）----

    // 备份/私服系列每一步的模板占位符都必须有参数定义（{script} 除外）——
    // 防手滑写出 undefined 占位符；空参数靠 build_command 的空白收缩消化，不能留悬空 flag
    #[test]
    fn bk_steps_placeholders_defined() {
        for s in builtin_steps().into_iter().filter(|s| s.id.starts_with("bk-")) {
            let keys: Vec<&str> = s.params.iter().map(|p| p.key.as_str()).collect();
            let mut i = 0;
            while let Some(off) = s.template[i..].find('{') {
                let start = i + off;
                let Some(end_rel) = s.template[start..].find('}') else { break };
                let ph = &s.template[start + 1..start + end_rel];
                assert!(
                    ph == "script" || keys.contains(&ph),
                    "步骤 {} 模板占位符 {{{}}} 无参数定义（模板: {}）",
                    s.id, ph, s.template
                );
                i = start + end_rel + 1;
            }
        }
    }

    #[test]
    fn registry_client_optional_params_collapse() {
        let step = builtin_steps().into_iter().find(|s| s.id == "bk-registry-client").unwrap();
        // 只填地址：可选的 --mirror / --restart / mode 必须整体消失，不留悬空 flag
        let mut p: BTreeMap<String, String> = BTreeMap::new();
        p.insert("target".into(), "--target docker".into());
        p.insert("addrs".into(), "192.168.40.9:5000".into());
        let cmd = command_for(&step, &p, None).unwrap();
        // remote_path 会对脚本路径整体加双引号
        assert!(cmd.contains("setup-registry-client.sh\" --target docker 192.168.40.9:5000"), "{cmd}");
        assert!(!cmd.contains("--mirror"), "{cmd}");
        assert!(!cmd.contains("--restart"), "{cmd}");
        // 填缓存地址 + 勾选重启：flag 都在，且 --mirror 带值
        p.insert("mirror".into(), "192.168.40.9:5001".into());
        p.insert("restart".into(), "true".into());
        let cmd = command_for(&step, &p, None).unwrap();
        assert!(cmd.contains("--mirror 192.168.40.9:5001"), "{cmd}");
        assert!(cmd.ends_with("--restart"), "{cmd}");
        // 操作模式：show 不带地址；remove 把私服地址/缓存地址交给脚本精确移除
        let mut p: BTreeMap<String, String> = BTreeMap::new();
        p.insert("target".into(), "--target both".into());
        p.insert("mode".into(), "show".into());
        let cmd = command_for(&step, &p, None).unwrap();
        assert!(cmd.ends_with(" show"), "{cmd}");
        p.insert("mode".into(), "remove".into());
        p.insert("addrs".into(), "192.168.40.9:5000".into());
        p.insert("mirror".into(), "192.168.40.9:5001".into());
        let cmd = command_for(&step, &p, None).unwrap();
        assert!(cmd.contains(" remove 192.168.40.9:5000 --mirror 192.168.40.9:5001"), "{cmd}");
        // 可信 HTTPS 私服：--https 出现，且不写 mirror
        let mut p: BTreeMap<String, String> = BTreeMap::new();
        p.insert("target".into(), "--target containerd".into());
        p.insert("tls".into(), "--https".into());
        p.insert("addrs".into(), "registry.internal:5000".into());
        let cmd = command_for(&step, &p, None).unwrap();
        assert!(cmd.contains("--target containerd --https registry.internal:5000"), "{cmd}");
    }

    #[test]
    fn registry_wizard_cards_params() {
        let reg = builtin_steps();
        let priv_step = reg.iter().find(|s| s.id == "registry-private").unwrap();
        let accel_step = reg.iter().find(|s| s.id == "registry-accelerator").unwrap();
        // 两张向导卡片的模板占位符都必须有参数定义
        for s in [priv_step, accel_step] {
            let keys: Vec<&str> = s.params.iter().map(|p| p.key.as_str()).collect();
            let mut i = 0;
            while let Some(off) = s.template[i..].find('{') {
                let start = i + off;
                let Some(end_rel) = s.template[start..].find('}') else { break };
                let ph = &s.template[start + 1..start + end_rel];
                assert!(
                    ph == "script" || keys.contains(&ph),
                    "步骤 {} 模板占位符 {{{}}} 无参数定义（模板: {}）",
                    s.id, ph, s.template
                );
                i = start + end_rel + 1;
            }
        }
        // 私服接入：地址必填；重启勾选真实生效（取消后不留 --restart）
        let mut p: BTreeMap<String, String> = BTreeMap::new();
        p.insert("addr".into(), "192.168.40.91:5000".into());
        p.insert("restart".into(), "true".into());
        let cmd = command_for(priv_step, &p, None).unwrap();
        assert!(cmd.contains("--restart"), "{cmd}");
        p.insert("restart".into(), "false".into());
        let cmd = command_for(priv_step, &p, None).unwrap();
        assert!(!cmd.contains("--restart"), "{cmd}");
        let empty: BTreeMap<String, String> = BTreeMap::new();
        assert!(command_for(priv_step, &empty, None).is_err(), "私服地址必填");
        // 公共加速器：地址留空 = --mirror 不带值（走设置页 ACCELERATOR_DEFAULT）；
        // 填地址 = 带值；重启勾选不再写死
        let mut p: BTreeMap<String, String> = BTreeMap::new();
        p.insert("restart".into(), "true".into());
        let cmd = command_for(accel_step, &p, None).unwrap();
        assert!(cmd.contains("--mirror --restart"), "{cmd}");
        p.insert("mirror".into(), "192.168.40.91:5000,https://docker.1ms.run".into());
        p.insert("restart".into(), "false".into());
        let cmd = command_for(accel_step, &p, None).unwrap();
        assert!(cmd.contains("--mirror 192.168.40.91:5000,https://docker.1ms.run"), "{cmd}");
        assert!(!cmd.contains("--restart"), "{cmd}");
        // 0.1 设计：Docker 卡片固定 --target docker，绝不碰 containerd
        assert!(priv_step.template.contains("--target docker"));
        assert!(accel_step.template.contains("--target docker"));
        // 公共加速器(必做) 排在私服接入(按需) 前面，与脚本 Next 提示一致
        assert!(accel_step.order < priv_step.order);
    }

    #[test]
    fn proxy_daemon_cards_in_install_groups() {
        let reg = builtin_steps();
        // Docker 组：安装(40) → 容器代理配置(41)；K8s 组：安装 containerd(58) → 容器代理配置(59) → 配置(60)。
        // 独立卡片是为了「不会忘记操作」；CRI 拉镜像走 daemon，drop-in 在配置前就位最稳
        let d = reg.iter().find(|s| s.id == "proxy-docker").expect("proxy-docker 卡存在");
        assert_eq!(d.group, GROUP_DOCKER);
        assert_eq!(d.order, 41);
        assert_eq!(d.title, "容器代理配置");
        assert!(d.template.contains(" docker"), "{}", d.template);
        assert!(
            matches!(d.script, Some(ScriptSource::Embedded(ScriptName::SetupProxy))),
            "代理卡应内嵌 setup-proxy.sh"
        );
        let c = reg.iter().find(|s| s.id == "proxy-containerd").expect("proxy-containerd 卡存在");
        assert_eq!(c.group, GROUP_K8S);
        assert_eq!(c.order, 59);
        assert_eq!(c.title, "容器代理配置");
        assert!(c.template.contains(" containerd"), "{}", c.template);
        // 基础环境代理卡收窄：只剩 apply/test/show/remove，容器守护进程动作不在下拉里
        let proxy = reg.iter().find(|s| s.id == "proxy").unwrap();
        let action = proxy.params.iter().find(|p| p.key == "action").unwrap();
        let ParamType::Select { options } = &action.ptype else {
            panic!("action 应为下拉参数");
        };
        let vals: Vec<&str> = options.iter().map(|(v, _)| v.as_str()).collect();
        assert_eq!(vals, vec!["apply", "test", "show", "remove"]);
    }

    #[test]
    fn k8s_registry_cards_params() {
        let reg = builtin_steps();
        let install = reg.iter().find(|s| s.id == "containerd-install").unwrap();
        let priv_step = reg.iter().find(|s| s.id == "k8s-registry-private").unwrap();
        let accel_step = reg.iter().find(|s| s.id == "k8s-registry-accelerator").unwrap();
        for s in [install, priv_step, accel_step] {
            let keys: Vec<&str> = s.params.iter().map(|p| p.key.as_str()).collect();
            let mut i = 0;
            while let Some(off) = s.template[i..].find('{') {
                let start = i + off;
                let Some(end_rel) = s.template[start..].find('}') else { break };
                let ph = &s.template[start + 1..start + end_rel];
                assert!(ph == "script" || keys.contains(&ph), "步骤 {} 缺参数 {{{}}}", s.id, ph);
                i = start + end_rel + 1;
            }
        }
        let mut p: BTreeMap<String, String> = BTreeMap::new();
        p.insert("addr".into(), "192.168.40.91:5000".into());
        p.insert("tls".into(), "--self-signed".into());
        p.insert("restart".into(), "true".into());
        let cmd = command_for(priv_step, &p, None).unwrap();
        assert!(cmd.contains("--target containerd --self-signed 192.168.40.91:5000 --restart"), "{cmd}");
        let mut p: BTreeMap<String, String> = BTreeMap::new();
        p.insert("restart".into(), "true".into());
        let cmd = command_for(accel_step, &p, None).unwrap();
        assert!(cmd.contains("--target containerd --mirror --restart"), "{cmd}");
        // 必做的公共加速器排在按需的私服接入前面
        assert!(accel_step.order < priv_step.order);
    }

    #[test]
    fn registry_facts_parse() {
        // 噪声行 / 缺字段行 / 完整行 / absent 行，混合解析
        let out = concat!(
            "CONTAINER ID   IMAGE\n",
            "REGFACT role=host state=healthy label=host image=registry:3.1.4 port=5000 dir=/opt/registry/data\n",
            "REGFACT role=cache state=absent\n",
            "REGFACT role=cache state=unhealthy label= image=registry:2 port=5001 dir=/data/registry-cache upstream=https://docker.1ms.run\n",
            "registry-cache   registry:2\n",
        );
        let fs = parse_registry_facts(out);
        assert_eq!(fs.len(), 3, "{fs:?}");
        assert_eq!(fs[0].role, "host");
        assert_eq!(fs[0].state, "healthy");
        assert_eq!(fs[0].port, "5000");
        assert_eq!(fs[0].dir, "/opt/registry/data");
        assert_eq!(fs[1].state, "absent");
        assert_eq!(fs[2].image, "registry:2");
        assert_eq!(fs[2].label, "");
        assert_eq!(fs[2].upstream, "https://docker.1ms.run");
        assert!(parse_registry_facts("").is_empty());
        assert!(parse_registry_facts("no regfact here\n").is_empty());
    }

    #[test]
    fn registry_host_push_templates() {
        let steps = builtin_steps();
        let host = steps.iter().find(|s| s.id == "bk-registry-host").unwrap();
        // command_for 不填默认值（默认由 UI 参数卡片预填），这里按默认值显式给。
        // v1.2.0 合卡：一张卡跑 pair（私服 5000 + docker.io 缓存 5001，两个容器）
        let mut p: BTreeMap<String, String> = BTreeMap::new();
        p.insert("image".into(), "registry:3.1.4".into());
        p.insert("port".into(), "5000".into());
        p.insert("data_dir".into(), "/data/registry".into());
        p.insert("cache_enabled".into(), "true".into());
        p.insert("cache_port".into(), "5001".into());
        p.insert("cache_data_dir".into(), "/data/registry-cache".into());
        p.insert("upstream".into(), "https://docker.1ms.run".into());
        let cmd = command_for(host, &p, None).unwrap();
        assert!(cmd.contains(" pair 5000 5001"), "{cmd}");
        assert!(cmd.starts_with("REGISTRY_IMAGE=registry:3.1.4 REGISTRY_DATA_DIR=/data/registry "), "{cmd}");
        assert!(cmd.contains("CACHE_ENABLED=1"), "{cmd}");
        assert!(cmd.contains("CACHE_DATA_DIR=/data/registry-cache"), "{cmd}");
        // 取消勾选缓存 → Checkbox 渲染成空串，CACHE_ENABLED= 空，脚本只装私服
        let mut p2 = p.clone();
        p2.insert("cache_enabled".into(), "false".into());
        let cmd2 = command_for(host, &p2, None).unwrap();
        assert!(cmd2.contains("CACHE_ENABLED= CACHE_DATA_DIR"), "{cmd2}");

        let push = steps.iter().find(|s| s.id == "bk-push-images").unwrap();
        let mut p: BTreeMap<String, String> = BTreeMap::new();
        p.insert("workdir".into(), "/root/docker-backup".into());
        p.insert("addr".into(), "192.168.40.9:5000".into());
        p.insert("images".into(), "redis:7-alpine postgres:15-alpine".into());
        let cmd = command_for(push, &p, None).unwrap();
        // 多镜像会被整体 shell_quote 成单参数，脚本侧按空白拆分（push-images.sh v1.1.0）
        assert!(cmd.contains("'redis:7-alpine postgres:15-alpine'"), "{cmd}");
    }

    #[test]
    fn mirror_official_deb_vs_rhel() {
        let mirror = builtin_steps().into_iter().find(|s| s.id == "mirror").unwrap();
        let mut p: BTreeMap<String, String> = BTreeMap::new();
        p.insert("restore_official".into(), "true".into());
        let deb = command_for(&mirror, &p, Some(&distro(Some(Family::Deb), "ubuntu"))).unwrap();
        assert!(deb.ends_with("mirror archive.ubuntu.com"), "{deb}");
        let debian = command_for(&mirror, &p, Some(&distro(Some(Family::Deb), "debian"))).unwrap();
        assert!(debian.ends_with("mirror deb.debian.org"));
        assert!(command_for(&mirror, &p, Some(&distro(Some(Family::Rhel), "rocky"))).is_err());
    }

    #[test]
    fn docker_four_on_rhel() {
        let docker = builtin_steps().into_iter().find(|s| s.id == "docker").unwrap();
        let mut p: BTreeMap<String, String> = BTreeMap::new();
        p.insert("mirror".into(), "4".into());
        p.insert("test".into(), "false".into());
        let deb = command_for(&docker, &p, Some(&distro(Some(Family::Deb), "ubuntu"))).unwrap();
        assert!(deb.ends_with("docker 4"), "{deb}");
        let rhel = command_for(&docker, &p, Some(&distro(Some(Family::Rhel), "rocky"))).unwrap();
        assert!(rhel.ends_with("docker download.docker.com"), "{rhel}");
    }

    #[test]
    fn init_rhel_flags_dropped_on_deb() {
        let init = builtin_steps().into_iter().find(|s| s.id == "init").unwrap();
        let mut p: BTreeMap<String, String> = BTreeMap::new();
        p.insert("cidr".into(), "10.244.0.0/16".into());
        p.insert("disable_swap".into(), "true".into());
        p.insert("disable_firewall".into(), "true".into());
        p.insert("selinux_permissive".into(), "true".into());
        let deb = command_for(&init, &p, Some(&distro(Some(Family::Deb), "ubuntu"))).unwrap();
        assert!(!deb.contains("--disable-firewall"), "{deb}");
        assert!(!deb.contains("--selinux-permissive"), "{deb}");
        assert!(deb.contains("--disable-swap"));
        let rhel = command_for(&init, &p, Some(&distro(Some(Family::Rhel), "almalinux"))).unwrap();
        assert!(rhel.contains("--disable-firewall --selinux-permissive"), "{rhel}");
    }

    #[test]
    fn init_hostname_optional() {
        let init = builtin_steps().into_iter().find(|s| s.id == "init").unwrap();
        let mut p: BTreeMap<String, String> = BTreeMap::new();
        p.insert("cidr".into(), "10.244.0.0/16".into());
        p.insert("disable_swap".into(), "true".into());
        let deb = command_for(&init, &p, Some(&distro(Some(Family::Deb), "ubuntu"))).unwrap();
        assert!(!deb.contains("--hostname"), "未填主机名时不应出现 flag: {deb}");
        p.insert("hostname".into(), "k8s-master".into());
        let rhel = command_for(&init, &p, Some(&distro(Some(Family::Rhel), "rocky"))).unwrap();
        assert!(rhel.contains("--hostname"), "{rhel}");
        assert!(rhel.contains("k8s-master"), "{rhel}");
    }

    #[test]
    fn cni_selects_plugin() {
        let cni = builtin_steps().into_iter().find(|s| s.id == "cni").unwrap();
        let pv = |v: &str| -> BTreeMap<String, String> {
            [("cni", v)].into_iter().map(|(k, s)| (k.to_string(), s.to_string())).collect()
        };
        let deb = command_for(&cni, &pv("flannel"), Some(&distro(Some(Family::Deb), "ubuntu"))).unwrap();
        assert!(deb.ends_with("cni flannel"), "{deb}");
        let rhel = command_for(&cni, &pv("calico"), Some(&distro(Some(Family::Rhel), "rocky"))).unwrap();
        assert!(rhel.ends_with("cni calico"), "{rhel}");
    }

    #[test]
    fn kops_app_ops_steps() {
        let step = |id: &str| builtin_steps().into_iter().find(|s| s.id == id).unwrap();
        let m = |kv: &[(&str, &str)]| -> BTreeMap<String, String> {
            kv.iter().map(|(k, v)| (k.to_string(), v.to_string())).collect()
        };
        // describe: 类型+名+ns 三段拼装
        let d = step("kops-describe");
        let cmd = command_for(&d, &m(&[("type", "pod"), ("name", "nginx-0"), ("ns", "web")]),
                              Some(&distro(None, "ubuntu"))).unwrap();
        assert!(cmd.contains("describe pod nginx-0 -n web"), "{cmd}");
        // logs: 可选项全空时塌缩，只剩 pod + --tail
        let l = step("kops-logs");
        let cmd2 = command_for(&l, &m(&[("pod", "nginx-0"), ("tail", "200"), ("previous", "false")]),
                               None).unwrap();
        assert!(cmd2.contains("logs nginx-0 --tail 200"), "{cmd2}");
        assert!(!cmd2.contains("-f"), "logs 步骤不得带 follow 模式: {cmd2}");
        // delete: 高危协议与 drain/restore 一致（PTY + 确认词）
        let del = step("kops-delete");
        assert_eq!(del.confirm_token.as_deref(), Some("delete"));
        assert!(del.pty);
        let cmd3 = command_for(&del, &m(&[("type", "deployment"), ("name", "nginx")]), None).unwrap();
        assert!(cmd3.contains("delete deployment nginx"), "{cmd3}");
        // pods: ns 留空 = 全部命名空间
        let p = step("kops-pods");
        let cmd4 = command_for(&p, &m(&[("ns", "")]), None).unwrap();
        assert!(cmd4.ends_with("pods"), "{cmd4}");
        // workload on/off: 无参数子命令，只读污点协议（skipped/changed 由脚本报）
        let won = step("kops-workload-on");
        let woff = step("kops-workload-off");
        let cmd5 = command_for(&won, &m(&[]), None).unwrap();
        assert!(cmd5.ends_with("workload-on"), "{cmd5}");
        let cmd6 = command_for(&woff, &m(&[]), None).unwrap();
        assert!(cmd6.ends_with("workload-off"), "{cmd6}");
        // 两者都是控制面动作（kops 闭包默认 roles），且进了 K8s 管理页清单
        assert!(won.roles.contains(&crate::model::Role::ControlPlane));
        assert!(is_k8s_mgmt_step("kops-workload-on"));
        assert!(is_k8s_mgmt_step("kops-workload-off"));
    }

    #[test]
    fn detect_and_health_parse() {
        let os = "ID=ubuntu\nVERSION_ID=24.04\nVERSION_CODENAME=noble\nPRETTY_NAME=\"Ubuntu 24.04 LTS\"\n";
        let out = format!("{os}\n---ARCH---\nx86_64\n---ROUTE---\ndefault via 192.168.40.1 dev enp2s0 src 192.168.40.91 metric 100");
        let info = parse_detect(&out, "x86_64");
        assert_eq!(info.family, Some(Family::Deb));
        assert_eq!(info.arch, "x86_64");

        let hout = "---DIRECT---\nHTTP/1.1 200 OK\n---PROXYTCP---\nOPEN\n---PROXY---\nHTTP/1.1 200 OK\n---END---";
        let h = parse_health(hout);
        assert!(h.direct_ok && h.proxy_ok);
        assert_eq!(h.proxy_needed(), Some(false));

        let hout2 = "---DIRECT---\n\n---PROXYTCP---\nOPEN\n---PROXY---\nHTTP/1.1 200 OK\n---END---";
        let h2 = parse_health(hout2);
        assert!(!h2.direct_ok && h2.proxy_ok);
        assert_eq!(h2.proxy_needed(), Some(true));

        let hout3 = "---DIRECT---\n\n---PROXYTCP---\nCLOSED\n---PROXY---\n\n---END---";
        assert_eq!(parse_health(hout3).proxy_needed(), None);

        // 91 场景回归：DIRECT 不带 --noproxy 时会拿到代理的 CONNECT 应答
        // （"HTTP/1.0 200 Connection established"）。GUI 采集端已强制 --noproxy，
        // 这里验证"机器代理配置探测"可识别、体检详情带配置标记。
        let h91 = parse_health(
            "---DIRECT---\n\n---PROXYTCP---\nOPEN\n---PROXY---\nHTTP/1.0 200 Connection established\n\
             ---PROXYENV---\nhttp_proxy=http://192.168.40.1:3128\nhttps_proxy=http://192.168.40.1:3128\n---END---",
        );
        assert!(h91.has_proxy_env, "机器代理配置应被识别");
        assert!(h91.detail.contains("机器代理配置: 有"));
        // 已配置代理且代理可用 → 无需重复执行（自动勾选也不该再勾）
        assert_eq!(h91.proxy_needed(), Some(false));

        // 代理可用但机器没配置过（无 PROXYENV）→ 建议执行
        let hnew = parse_health(
            "---DIRECT---\n\n---PROXYTCP---\nOPEN\n---PROXY---\nHTTP/1.1 200 OK\n---PROXYENV---\n\n---END---",
        );
        assert!(!hnew.has_proxy_env);
        assert_eq!(hnew.proxy_needed(), Some(true));

        // 配置了代理但验证失败（代理服务/凭据问题）→ 由用户判断
        let hbroken = parse_health(
            "---DIRECT---\n\n---PROXYTCP---\nCLOSED\n---PROXY---\n\n---PROXYENV---\nhttp_proxy=http://x:1\n---END---",
        );
        assert!(hbroken.has_proxy_env && !hbroken.proxy_ok);
        assert_eq!(hbroken.proxy_needed(), None);

        // 真直连可达 + 无代理配置 → 建议跳过
        let h4 = parse_health(
            "---DIRECT---\nHTTP/2 200\n---PROXYTCP---\nCLOSED\n---PROXY---\n\n---PROXYENV---\n\n---END---",
        );
        assert!(h4.direct_ok && !h4.has_proxy_env);
        assert!(h4.detail.contains("机器代理配置: 无"));
        assert_eq!(h4.proxy_needed(), Some(false));

        // daemon 代理 drop-in 探测：两个标记都要能识别；PROXYENV 窗口必须被
        // ---PROXYDROP--- 截断（drop-in 标记行非空，混进来会误判 has_proxy_env）
        let hdrop = parse_health(
            "---DIRECT---\n\n---PROXYTCP---\nOPEN\n---PROXY---\nHTTP/1.1 200 OK\n\
             ---PROXYENV---\nhttp_proxy=http://p:1\n\
             ---PROXYDROP---\nDOCKER_PROXY_DROPIN\nCONTAINERD_PROXY_DROPIN\n---END---",
        );
        assert!(hdrop.has_proxy_env);
        assert!(hdrop.docker_proxy_dropin && hdrop.containerd_proxy_dropin);
        assert!(hdrop.detail.contains("drop-in: docker 有/containerd 有"));

        // 只跑了 apply（有代理环境）但 drop-in 没写：drop-in 标志必须为 false——
        // 容器代理卡此时不能标「代理已配置·无需执行」
        let hnodrop = parse_health(
            "---DIRECT---\n\n---PROXYTCP---\nOPEN\n---PROXY---\nHTTP/1.1 200 OK\n\
             ---PROXYENV---\nhttp_proxy=http://p:1\n---PROXYDROP---\n\n---END---",
        );
        assert!(hnodrop.has_proxy_env);
        assert!(!hnodrop.docker_proxy_dropin && !hnodrop.containerd_proxy_dropin);
    }

    // 三段网络探测后台并发（顺序跑最坏 8+3+8≈19s，并发后总耗时=最慢一段），
    // 但输出标记仍按 parse_health 的消费顺序打印
    #[test]
    fn health_cmd_runs_network_probes_in_parallel_with_ordered_markers() {
        let cmd = health_cmd("https://mirrors.aliyun.com", &crate::settings::ProxyConfig::default());
        // 并发结构：三个后台作业 + wait + 临时文件清理
        assert_eq!(cmd.matches(" & ").count(), 3, "三段探测都要后台化: {cmd}");
        assert!(cmd.contains("mktemp -d"), "并发结果先落临时文件: {cmd}");
        assert!(cmd.contains("wait; "), "等全部后台作业: {cmd}");
        assert!(cmd.contains("rm -rf \"$t\""), "临时目录要清理: {cmd}");
        // 超时收紧：connect 3s / max 6s（原 5s/8s）
        assert_eq!(cmd.matches("--connect-timeout 3 --max-time 6").count(), 2);
        // 直连仍强制绕过机器自身代理环境变量（--noproxy '*'）
        assert!(cmd.contains("--noproxy '*'"));
        // 标记顺序不变（parse_health 顺序解析）
        let mut last = 0;
        for m in
            ["---DIRECT---", "---PROXYTCP---", "---PROXY---", "---PROXYENV---", "---PROXYDROP---", "---END---"]
        {
            let p = cmd.find(m).unwrap_or_else(|| panic!("missing marker {m}"));
            assert!(p > last, "marker {m} 出现顺序错乱");
            last = p;
        }
    }

    #[test]
    fn join_and_vm_pass_parse() {
        let j = parse_join_command(
            "Run this ON EACH WORKER node:\nkubeadm join 10.0.0.2:6443 --token abc.def --discovery-token-ca-cert-hash sha256:xyz",
        );
        assert!(j.unwrap().starts_with("kubeadm join 10.0.0.2:6443"));
        assert!(parse_join_command("nothing here").is_none());

        let out = "[ok] VM vm1 created and booting\n     login user : ubuntu\n     login pass : AbCdEf123456\n     find its IP: ...";
        assert_eq!(parse_vm_password(out).unwrap(), "AbCdEf123456");
        assert_eq!(parse_vm_login_user(out).unwrap(), "ubuntu");
        assert!(parse_vm_login_user("no login line").is_none());
    }

    // 连跑队列按全局 order 排（registry() 直接 sort_by_key(order)，组只是展示分组）：
    // 流水线位次必须由全局 order 表达，挪组不能按组内位次重编号——time-sync 曾因
    // 挪进「系统配置」组时重编成 10，排到换源之前先执行（现场翻车）
    #[test]
    fn install_pipeline_steps_ascending_by_global_order() {
        let reg = builtin_steps();
        let order_of = |id: &str| reg.iter().find(|s| s.id == id).map(|s| s.order).expect(id);
        let seq = [
            "detect", "static-ip", "proxy", "mirror", "time-sync", "docker", "k8s-node-prep",
            "init-precheck", "init", "cni",
        ];
        let wins: Vec<u32> = seq.iter().map(|id| order_of(id)).collect();
        assert!(
            wins.windows(2).all(|w| w[0] < w[1]),
            "install pipeline must ascend by global order (queue runs in this order): {wins:?}"
        );
    }

    // 换源卡参数联动：custom_host 仅在镜像下拉选「自定义域名」时显示。
    // specialize_params 只在 mirror=custom 时读 custom_host——UI 藏/显必须与执行语义一致，
    // 否则就是"选了阿里云、自定义框填了中科大、看不出谁生效"的误导
    #[test]
    fn mirror_custom_host_visibility_follows_mirror_select() {
        let step = builtin_steps().into_iter().find(|s| s.id == "mirror").expect("mirror registered");
        let ch = step.params.iter().find(|p| p.key == "custom_host").expect("custom_host param");
        assert_eq!(
            ch.visible_if,
            Some(("mirror".to_string(), "custom".to_string())),
            "linkage declared on the param"
        );
        let mirror_sel = step.params.iter().find(|p| p.key == "mirror").expect("mirror select");
        assert!(mirror_sel.visible_if.is_none(), "the select itself is always shown");

        use std::collections::BTreeMap;
        let mut p: BTreeMap<String, String> = BTreeMap::new();
        p.insert("mirror".to_string(), "1".to_string());
        assert!(!ch.is_visible(&p), "阿里云 selected: custom box hidden");
        p.insert("mirror".to_string(), "3".to_string());
        assert!(!ch.is_visible(&p), "中科大 selected: custom box hidden");
        p.insert("mirror".to_string(), "custom".to_string());
        assert!(ch.is_visible(&p), "custom selected: custom box shown");
        assert!(mirror_sel.is_visible(&p), "unconditional params always visible");
    }

    // 时间同步步骤: 命令拼装（空 servers 不出 -S）、与 setup-time.sh 的契约对得上
    #[test]
    fn time_sync_params_build_cleanly() {
        use std::collections::BTreeMap;
        let step = builtin_steps().into_iter().find(|s| s.id == "time-sync").expect("time-sync registered");
        assert_eq!(step.order, 35, "global sort key: registry()/run queue order by it — after 换源(30), before Docker(40), regardless of group");
        let mut p: BTreeMap<String, String> = BTreeMap::new();
        for param in &step.params {
            p.insert(param.key.clone(), param.default_value());
        }
        let cmd = command_for(&step, &p, None).unwrap();
        assert!(cmd.contains("apply -z Asia/Shanghai"), "tz goes through -z: {cmd}");
        assert!(cmd.contains("-y"), "non-interactive: -y always passed: {cmd}");
        assert!(!cmd.contains("-S"), "empty servers: no -S flag: {cmd}");

        p.insert("servers".into(), "ntp1.lan,10.0.0.1".into());
        let cmd = command_for(&step, &p, None).unwrap();
        assert!(cmd.contains("-S ntp1.lan,10.0.0.1"), "servers go through -S: {cmd}");

        // 内嵌的脚本确实支持这套参数（exe 与脚本一起发布，两边不能各走各的）
        assert!(crate::scripts::SETUP_TIME.contains("do_apply") && crate::scripts::SETUP_TIME.contains("do_status"));
        assert!(crate::scripts::SETUP_TIME.contains("getopts \":z:S:yh\""));
        assert!(crate::scripts::SETUP_TIME.contains("DEFAULT_SERVERS=\"ntp.aliyun.com,ntp.tencent.com\""));
    }

    // 探测的 ---TIME--- 段: 时区/是否同步/chronyc 摘要；旧版输出没有该段时保持默认
    #[test]
    fn parse_probe_reads_time_section() {
        let out = "---HOST---\nh1\n5.15.0\n---TIME---\nAsia/Shanghai\nyes\nStratum=3 Leap=Normal\n";
        let p = parse_probe(out);
        assert_eq!(p.timezone, "Asia/Shanghai");
        assert!(p.ntp_synced);
        assert_eq!(p.ntp_detail, "Stratum=3 Leap=Normal");
        assert!(p.time_summary().contains("已同步"));

        let p = parse_probe("---TIME---\nAsia/Shanghai\nno\n");
        assert!(!p.ntp_synced);
        assert!(p.ntp_detail.is_empty());
        assert!(p.time_summary().contains("未同步"));

        // 旧版输出（无 ---TIME--- 段）: 默认值，不影响其他字段
        let p = parse_probe("---HOST---\nh\n5.4.0\n");
        assert!(p.timezone.is_empty());
        assert!(!p.ntp_synced);
        assert_eq!(p.kernel, "5.4.0", "the host section must not swallow the time section");
        assert!(p.time_summary().contains("未采集"));
    }

    // VM 密码不进命令行: 命令里只出现 --pass-stdin，值由 stdin_secrets() 经 stdin 给出
    #[test]
    fn kvm_create_password_never_on_command_line() {
        use std::collections::BTreeMap;
        let create = builtin_steps().into_iter().find(|s| s.id == "kvm-create").unwrap();
        let mut p: BTreeMap<String, String> = BTreeMap::new();
        for (k, v) in [
            ("name", "vm1"),
            ("mem", "2048"),
            ("vcpu", "2"),
            ("disk", "20"),
            ("vmuser", "dev"),
            ("osvar", "ubuntu24.04"),
        ] {
            p.insert(k.into(), v.into());
        }
        p.insert("vmpass".into(), "Se cret'Pass".into());
        let cmd = command_for(&create, &p, None).unwrap();
        assert!(cmd.contains("--pass-stdin"), "filled password -> --pass-stdin: {cmd}");
        assert!(!cmd.contains("Se cret"), "password value must not be on the command line: {cmd}");

        let secrets = crate::steps::schema::stdin_secrets(&create, &p);
        assert_eq!(secrets, vec![("vmpass".to_string(), "Se cret'Pass".to_string())]);
        assert_eq!(
            crate::steps::schema::stdin_secret_line(&secrets[0].0, &secrets[0].1),
            "__SECRET__vmpass=Se cret'Pass\n"
        );

        // 留空（随机生成）: 既没有 --pass-stdin，也没有要喂的密钥
        p.insert("vmpass".into(), String::new());
        let cmd = command_for(&create, &p, None).unwrap();
        assert!(!cmd.contains("--pass-stdin"), "empty password -> no flag: {cmd}");
        assert!(crate::steps::schema::stdin_secrets(&create, &p).is_empty());
    }

    // 创建 VM 含云镜像下载，属于长作业：总超时至少 24h，不被全局 1h 掐断
    #[test]
    fn kvm_create_is_long_job_timeout() {
        let create = builtin_steps().into_iter().find(|s| s.id == "kvm-create").unwrap();
        assert!(create.caps.long_job, "kvm-create must be marked long_job");
        assert_eq!(create.exec_timeout(3600).as_secs(), 24 * 3600);
        assert_eq!(create.exec_timeout(48 * 3600).as_secs(), 48 * 3600);
        let other = builtin_steps().into_iter().find(|s| s.id == "kvm-list").unwrap();
        assert!(!other.caps.long_job);
        assert_eq!(other.exec_timeout(3600).as_secs(), 3600);
        assert_eq!(other.exec_timeout(5).as_secs(), 30, "minimum 30s kept");
    }

    // 大流量长作业名单（LONG_JOB_STEPS 唯一事实来源）：清单里的每一步都要真实存在、
    // 打上 long_job、吃到 24h 下限——慢链路（实测代理 28kB/s）下 1h 全局上限连正常
    // 下载都不够，安装 Docker CE 实测被总超时杀过；轻量步骤保持全局上限
    #[test]
    fn long_job_steps_all_marked_with_timeout_floor() {
        let reg = builtin_steps();
        for id in LONG_JOB_STEPS {
            let s = reg
                .iter()
                .find(|x| x.id == *id)
                .unwrap_or_else(|| panic!("{id} registered"));
            assert!(s.caps.long_job, "{id} must be long_job (multi-GB transfers)");
            assert_eq!(s.exec_timeout(3600).as_secs(), 24 * 3600, "{id} timeout floor");
        }
        assert_eq!(
            LONG_JOB_STEPS.len(),
            std::collections::BTreeSet::from(LONG_JOB_STEPS).len(),
            "no duplicates in the list"
        );
        // 对照组：轻量步骤不吃 24h（换源只写配置、清单生成是本地扫描、resize 是秒级 virsh）
        for id in ["mirror", "bk-gen", "bk-check", "kvm-resize", "kvm-list"] {
            let s = reg.iter().find(|x| x.id == id).unwrap_or_else(|| panic!("{id} registered"));
            assert!(!s.caps.long_job, "{id} stays at global timeout");
        }
    }

    // libvirt 判活：探测命令现在只输出一行归一状态；解析端对多状态行按"任一 active"处理，
    // 兼容旧版探测输出以及单体 / 模块化 daemon 并存的情况
    #[test]
    fn parse_probe_libvirt_any_daemon_active() {
        let kvm = |state: &str| format!("---KVM---\nHAS_QEMU\nHAS_DEVKVM\n{state}\n0\n");
        assert_eq!(parse_probe(&kvm("active")).libvirtd, "active");
        assert_eq!(
            parse_probe(&kvm("inactive\nactive")).libvirtd,
            "active",
            "modular: libvirtd down but virtqemud.socket up"
        );
        assert_eq!(parse_probe(&kvm("active\ninactive")).libvirtd, "active");
        assert_eq!(parse_probe(&kvm("inactive\ninactive")).libvirtd, "inactive");
        assert_eq!(parse_probe(&kvm("failed")).libvirtd, "failed");
        // 没有 qemu 二进制（按宿主机架构探测）→ 不算装了 KVM，哪怕 libvirt 在跑
        assert!(!parse_probe("---KVM---\nactive\n").kvm_installed);
    }

    #[test]
    fn parse_probe_full() {
        let out = concat!(
            "PRETTY_NAME=\"Ubuntu 24.04.4 LTS\"\n",
            "---ARCH---\nx86_64\n",
            "---ROUTE---\n1.1.1.1 via 192.168.40.1 dev enp2s0 src 192.168.40.241 uid 1000\n",
            "---NET---\n",
            "2: enp2s0    inet 192.168.40.241/24 brd 192.168.40.255 scope global enp2s0\\       valid_lft forever\n",
            "5: docker0    inet 172.17.0.1/16 brd 172.17.255.255 scope global docker0\n",
            "1: lo    inet 127.0.0.1/8 scope host lo\n",
            "---MIRROR---\ndeb http://mirrors.aliyun.com/ubuntu/ noble main restricted\n",
            "---DOCKER---\nDocker version 27.5.1, build 9f9e405\n",
            "{\"registry-mirrors\": [\"https://docker.m.daocloud.io\", \"https://registry.docker-cn.com\"]}\n",
            "---CONTAINERD---\ncontainerd github.com/containerd/containerd v2.2.1 8add1b2b62c6cba2e2e5e5e5\n",
            "---KVM---\nHAS_QEMU\nHAS_DEVKVM\nactive\n3\n",
            "---CPU---\nIntel(R) Core(TM) i7-10700 CPU @ 2.90GHz\n16\n",
            "---MEM---\n33733360896\n",
            "---DISK---\nsda 100G disk Samsung SSD 860 EVO Basic\nnvme0n1 1.8T disk\n",
            "---HOST---\nhost-241\n5.15.0-91-generic\n",
            "---HEALTH---\n---DIRECT---\nHTTP/2 301\n"
        );
        let p = parse_probe(out);
        assert_eq!(p.primary_iface, "enp2s0");
        assert_eq!(p.primary_gateway, "192.168.40.1");
        assert_eq!(p.primary_ip, "192.168.40.241");
        assert_eq!(p.nics.len(), 3);
        assert_eq!(p.nics[0].iface, "enp2s0");
        assert_eq!(p.nics[0].ipv4, "192.168.40.241/24");
        assert_eq!(p.mirror_kind, "domestic");
        assert_eq!(p.mirror_provider, "阿里云");
        assert_eq!(p.docker_version, "Docker version 27.5.1, build 9f9e405");
        assert_eq!(p.docker_mirrors.len(), 2);
        assert!(p.docker_mirrors[0].contains("daocloud"));
        assert_eq!(
            p.containerd_version,
            "containerd github.com/containerd/containerd v2.2.1 8add1b2b62c6cba2e2e5e5e5"
        );
        // docker + containerd 共存的摘要形态
        assert_eq!(
            p.container_summary(),
            "容器: docker 27.5.1 + containerd 2.2.1 · 加速器: 已配"
        );
        assert!(p.kvm_installed);
        assert!(p.kvm_dev);
        assert_eq!(p.libvirtd, "active");
        assert_eq!(p.vm_count, Some(3));
        // 硬件/系统属性（多为固定属性，属性窗口展示）
        assert_eq!(p.cpu_model, "Intel(R) Core(TM) i7-10700 CPU @ 2.90GHz");
        assert_eq!(p.cpu_cores, 16);
        assert_eq!(p.mem_total_display(), "31.4 GiB");
        assert_eq!(p.hostname, "host-241");
        assert_eq!(p.kernel, "5.15.0-91-generic");
        assert_eq!(p.disks.len(), 2);
        assert_eq!(p.disks[0].name, "sda");
        assert_eq!(p.disks[0].size, "100G");
        assert_eq!(p.disks[0].model, "Samsung SSD 860 EVO Basic");
        assert_eq!(p.disks[1].model, "", "无型号的虚拟盘 model 为空");
        assert!(p.cpu_summary().contains("16 核"));
    }

    #[test]
    fn parse_probe_official_and_absent_docker() {
        let out = concat!(
            "---ARCH---\nx86_64\n---ROUTE---\n",
            "---NET---\n3: eth0    inet 10.0.0.5/24 scope global eth0\n",
            "---MIRROR---\nURIs: http://deb.debian.org/debian\n",
            "---DOCKER---\n",
            "---HEALTH---\n"
        );
        let p = parse_probe(out);
        assert_eq!(p.mirror_kind, "official");
        assert_eq!(p.mirror_provider, "");
        assert_eq!(p.primary_ip, ""); // 无 route 行时容错
        assert_eq!(p.docker_version, "");
        assert!(p.docker_mirrors.is_empty());
        // docker / containerd 都未装：摘要为空（状态栏整项隐藏）
        assert_eq!(p.containerd_version, "");
        assert_eq!(p.container_summary(), "");
    }

    // 纯 containerd 节点（K8s 常见形态，不装 docker）：摘要只提 containerd
    #[test]
    fn container_summary_containerd_only() {
        let out = "---CONTAINERD---\ncontainerd github.com/containerd/containerd v2.2.1 8add1b2b\n";
        let p = parse_probe(out);
        assert_eq!(p.container_summary(), "容器: containerd 2.2.1");
        // 版本串格式不符时兜底只显示运行时名
        let out2 = "---CONTAINERD---\ncontainerd\n";
        let p2 = parse_probe(out2);
        assert_eq!(p2.container_summary(), "容器: containerd");
    }

    // docker 未装但 /etc/docker/daemon.json 残留（卸载 docker 留下配置的常见形态）：
    // 首行 "{" 曾被当成版本行，状态栏渲染出 "docker {"
    #[test]
    fn parse_probe_daemon_json_residue_without_docker() {
        let out = concat!(
            "---DOCKER---\n",
            "{\n",
            "  \"registry-mirrors\": [\"https://docker.m.daocloud.io\"]\n",
            "}\n",
            "---CONTAINERD---\ncontainerd github.com/containerd/containerd v2.2.1 8add1b2b\n"
        );
        let p = parse_probe(out);
        assert_eq!(p.docker_version, "", "daemon.json 首行不能当 docker 版本行");
        assert_eq!(p.docker_mirrors.len(), 1, "残留配置的加速器仍应提取");
        // 加速器后缀只在 docker 在装时有意义（daemon.json 对 kubelet 无效）
        assert_eq!(p.container_summary(), "容器: containerd 2.2.1");
    }

    // containerd 未装的真实探测输出：---CONTAINERD--- 段为空、紧跟着 ---KVM---。
    // 段窗口不截断时首个非空行是 "---KVM---"，曾让状态栏渲染出假的「容器: containerd」
    #[test]
    fn parse_probe_no_containerd_does_not_swallow_next_marker() {
        let out = concat!(
            "---ARCH---\nx86_64\n---ROUTE---\n",
            "---DOCKER---\n",
            "---CONTAINERD---\n",
            "---KVM---\ninactive\n0\n",
            "---CPU---\nIntel\n2\n",
            "---HEALTH---\n---DIRECT---\nHTTP/2 200\n"
        );
        let p = parse_probe(out);
        assert_eq!(p.containerd_version, "", "空段不能抓到下一个段标记当版本行");
        assert_eq!(p.container_summary(), "", "containerd 未装时容器摘要应为空（整项隐藏）");
        assert_eq!(p.libvirtd, "inactive", "后续段落解析不受影响");
        assert_eq!(p.vm_count, Some(0));
    }

    // containerd 版本门槛判定：kubeadm 要 CRI v1（≥1.7），低于门槛不得标「已安装」
    #[test]
    fn containerd_version_at_least_gate() {
        let mut p = crate::model::ProbeReport::default();
        p.containerd_version = "containerd github.com/containerd/containerd v2.2.1 8add1b2b".into();
        assert!(p.containerd_version_at_least(1, 7));
        assert!(p.containerd_version_at_least(2, 0), "2.2 ≥ 2.0");
        p.containerd_version = "containerd github.com/containerd/containerd v1.7.29 h".into();
        assert!(p.containerd_version_at_least(1, 7));
        p.containerd_version = "containerd github.com/containerd/containerd v1.5.12 h".into();
        assert!(!p.containerd_version_at_least(1, 7), "1.5 低于 1.7 门槛");
        p.containerd_version = "containerd".into();
        assert!(!p.containerd_version_at_least(1, 7), "格式不符兜底 false");
        p.containerd_version = "".into();
        assert!(!p.containerd_version_at_least(1, 7), "未装兜底 false");
    }

    #[test]
    fn parse_probe_mirror_mixed_weighted_vote() {
        // 换源后的典型 Fedora：主源已到国内，残留一个排在最前的次要官方仓库
        // （fedora-cisco-openh264，国内无镜像）——加权多数应判 domestic 而非 official
        let out = concat!(
            "---MIRROR---\n",
            "metalink=https://mirrors.fedoraproject.org/metalink?repo=fedora-cisco-openh264-44&arch=x86_64\n",
            "baseurl=https://mirrors.aliyun.com/fedora/releases/$releasever/Everything/x86_64/\n",
            "baseurl=https://mirrors.aliyun.com/fedora/updates/$releasever/Everything/x86_64/\n",
        );
        let p = parse_probe(out);
        assert_eq!(p.mirror_kind, "domestic", "第一个 host 是官方源也不该翻转整体判定");
        assert_eq!(p.mirror_provider, "阿里云");
        // 反例：domestic 不占多数（如仅 docker-ce 走国内镜像）仍判 official
        let out2 = concat!(
            "---MIRROR---\n",
            "metalink=https://mirrors.fedoraproject.org/metalink?repo=fedora-44&arch=x86_64\n",
            "baseurl=https://mirrors.aliyun.com/docker-ce/linux/fedora/44/x86_64/stable\n",
        );
        let p2 = parse_probe(out2);
        assert_eq!(p2.mirror_kind, "official");
        assert_eq!(p2.mirror_provider, "");
    }

    #[test]
    fn kvm_basic_steps_consistent() {
        let reg = builtin_steps();
        // 基础四步必须真实存在
        for id in KVM_WIZARD_STEPS {
            assert!(reg.iter().any(|s| s.id == *id), "缺 KVM 基础步骤 {id}");
            assert!(is_kvm_basic_step(id));
        }
        assert!(!is_kvm_basic_step("kvm-bridge"), "桥接仍归属 KVM 管理页");
        assert!(!is_kvm_basic_step("kvm-create"), "创建 VM 仍归属 KVM 管理页");
    }

    // kvm-resize：KVM 管理页「单台 VM 操作」组，order 65 落在 destroy(64)/autostart(66) 之间；
    // 针对单台 VM 的操作 → 会话级徽章；快速 virsh 调用不走长作业
    #[test]
    fn kvm_resize_step_membership_and_shape() {
        let step = builtin_steps().into_iter().find(|s| s.id == "kvm-resize").expect("kvm-resize registered");
        // 与其他 kvm 生命周期步骤同口径：group 保持 GROUP_CUSTOM（默认），
        // KVM 管理页可见性由 id 前缀 + KVM_STEP_GROUPS 决定，向导按 is_kvm_basic_step 过滤
        assert_eq!(step.group, GROUP_CUSTOM);
        assert_eq!(step.order, 65, "lifecycle slot: destroy(64) < resize(65) < autostart(66)");
        assert!(!is_kvm_basic_step("kvm-resize"), "not a wizard step");
        assert!(is_session_only_step("kvm-resize"), "per-VM op: badge stays in-session");
        assert!(!step.caps.long_job);
        assert_eq!(step.danger, Danger::Warn, "changes VM config: confirm dialog first");
        // 参数形状：name 必填 + 三个可选规格（前缀交给模板拼装）
        let keys: Vec<&str> = step.params.iter().map(|p| p.key.as_str()).collect();
        assert_eq!(keys, vec!["name", "mem", "vcpu", "disk"]);
        let name_def = step.params.iter().find(|p| p.key == "name").unwrap();
        match &name_def.ptype {
            ParamType::Text { required, .. } => assert!(*required, "name is required"),
            _ => panic!("name should be a text param"),
        }
        // 模板与脚本子命令对齐
        assert!(step.template.contains("resize {name} {mem} {vcpu} {disk}"));
    }

    #[test]
    fn kvm_reboot_step_matches_script() {
        let reg = builtin_steps();
        let s = reg.iter().find(|s| s.id == "kvm-reboot").expect("kvm-reboot 步骤存在");
        assert_eq!(s.template, "bash {script} reboot {name}");
        assert!(s.needs_root, "virsh reboot 需 root");
        assert!(crate::scripts::KVM_SETUP.contains("do_reboot()"));
        assert!(crate::scripts::KVM_SETUP.contains("reboot)   do_reboot"));
    }
}
