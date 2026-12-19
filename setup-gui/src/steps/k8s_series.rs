//! K8s 版本窗口：内置兜底清单 + pkgs.k8s.io 在线探测（窗口 + 每系列最新补丁号）。
//!
//! pkgs.k8s.io 只维护最近三个 minor（约每 4 个月滑动一次：进一个新系列、退一个旧的）。
//! 下拉的兜底是编译时快照（BUILTIN_SERIES）；设置页可手动「探测最新窗口」把清单刷到
//! 当前真实状态，结果缓存进 state.json（AppState.k8s_series_cache），向导下拉经
//! param_dynamic_select_options 动态展示（ui/kvm.rs）。
//!
//! 探测姿势：
//! * 窗口——对候选系列的 rpm 仓库 repodata 清单发 GET，200 = 系列仍在维护；
//!   **不存在的系列返回 403 或 404**（实测 2026-12：v1.39→403、v1.38→200，
//!   不同网络/代理可能不同）——所以探测前先对一个必然不存在的远未来系列
//!   取"缺失签名"，等于签名即不存在，避免把"还没发布"误报成网络故障。
//! * 补丁号——同主机的 deb 仓库 Packages 清单（40KB 级文本，同一 CDN 同一可达性），
//!   解析 Version 行取该系列最大补丁；拿不到就降级为只显示 minor。
//!
//! 通道级联：直连 → 代理（不带凭据）→ 代理（带凭据）。代理凭据原文传递
//! （ureq 不解码 userinfo，编码反而会发错密码），先裸试代理再带凭据。

use crate::settings::ProxyConfig;

/// 编译时兜底窗口（升序）。探测失败/无缓存时，所有 series 下拉用它。
pub const BUILTIN_SERIES: [&str; 3] = ["1.36", "1.37", "1.38"];

const PROBE_URL: &str = "https://pkgs.k8s.io/core:/stable:/v1.{n}/rpm/repodata/repomd.xml";
const PACKAGES_URL: &str = "https://pkgs.k8s.io/core:/stable:/v1.{n}/deb/Packages";
/// 单次探测最多向上试几个候选（长期没探测也不会无限请求）
const MAX_PROBE_STEPS: u32 = 4;

/// 探测成功的结果（进 AppState.k8s_series_cache）
#[derive(Clone, Debug, Default)]
pub struct ProbeResult {
    /// 升序三个 minor（"1.37"）
    pub series: Vec<String>,
    /// 与 series 等长的最新补丁号（"1.37.4"）；拿不到的位为空串
    pub patches: Vec<String>,
}

/// 探测通道（按序尝试）
#[derive(Clone, Copy)]
enum Route {
    Direct,
    ProxyNoAuth,
    ProxyWithAuth,
}

impl Route {
    fn describe(&self) -> &'static str {
        match self {
            Route::Direct => "直连",
            Route::ProxyNoAuth => "代理（未带凭据）",
            Route::ProxyWithAuth => "代理（带凭据）",
        }
    }
}

const ALL_ROUTES: [Route; 3] = [Route::Direct, Route::ProxyNoAuth, Route::ProxyWithAuth];

/// 纯逻辑（可测）：从种子窗口最高位向上逐个探测，直到第一个不存在；
/// 返回升序三个 minor。exists = 该 minor 在 pkgs.k8s.io 上存在。
pub fn probe_window(seed_top: u32, exists: &dyn Fn(u32) -> bool) -> Vec<String> {
    let mut top = seed_top;
    let mut steps = 0;
    while steps < MAX_PROBE_STEPS && exists(top + 1) {
        top += 1;
        steps += 1;
    }
    (top - 2..=top).map(|n| format!("1.{n}")).collect()
}

/// 下拉选项 + 标签。标签优先用该系列的最新补丁号（比 minor 更具体），
/// 最后一个追加（最新）。不标「推荐·成熟」——按位置猜成熟度太抽象，
/// 选哪档交给用户（要钉版本用设置页的 K8s 大版本）。
pub fn window_options(series: &[String], patches: &[String]) -> Vec<(String, String)> {
    let n = series.len();
    series
        .iter()
        .enumerate()
        .map(|(i, v)| {
            let base = patches
                .get(i)
                .filter(|p| !p.is_empty())
                .cloned()
                .unwrap_or_else(|| v.clone());
            let label = if i + 1 == n { format!("{base}（最新）") } else { base };
            (v.clone(), label)
        })
        .collect()
}

/// 解析 series 的 minor 号（"1.38" -> 38）；解析失败回退内置最高位
pub fn seed_top(series: &[&str]) -> u32 {
    series
        .last()
        .and_then(|s| s.split('.').nth(1))
        .and_then(|m| m.parse().ok())
        .unwrap_or({
            let builtin_top = BUILTIN_SERIES.last().and_then(|s| s.split('.').nth(1));
            builtin_top.and_then(|m| m.parse().ok()).unwrap_or(38)
        })
}

/// 从 deb Packages 清单文本里解析该系列的最新补丁号（去掉发行版后缀）。
/// 版本行形如 "Version: 1.37.4-1.1"；按 patch 数值取最大。
pub(crate) fn parse_max_patch(body: &str, minor: u32) -> Option<String> {
    let mut best: Option<(u32, String)> = None;
    for line in body.lines() {
        let Some(v) = line.strip_prefix("Version: ") else { continue };
        let core = match v.find(['-', '+', '~']) {
            Some(i) => &v[..i],
            None => v,
        };
        let mut parts = core.split('.');
        let (Some(_maj), Some(m), Some(p)) = (parts.next(), parts.next(), parts.next())
        else {
            continue;
        };
        let (Ok(m), Ok(p)) = (m.parse::<u32>(), p.parse::<u32>()) else { continue };
        if m == minor && best.as_ref().map_or(true, |(bp, _)| p > *bp) {
            best = Some((p, core.to_string()));
        }
    }
    best.map(|(_, v)| v)
}

/// 真实探测：窗口 + 补丁号。窗口探测失败时整体报错（保守回退既有缓存）；
/// 补丁号逐系列尽力而为，拿不到就是空串（标签降级为 minor）。
pub fn probe_window_live(
    seed_top: u32,
    proxy: Option<&ProxyConfig>,
) -> Result<ProbeResult, String> {
    // 先校准缺失签名，再确认种子窗口顶端本身可达（整体不可用的环境在此明确报错）
    let miss_sig = missing_signature(seed_top, proxy)?;
    if miss_sig == 200 {
        return Err("探测通道对不存在的系列也返回 200，无法判定窗口边界".to_string());
    }
    let seed_url = PROBE_URL.replace("{n}", &seed_top.to_string());
    match exists_via_routes(&seed_url, miss_sig, proxy) {
        Ok(true) => {}
        Ok(false) => {
            return Err(format!(
                "内置窗口顶 v1.{seed_top} 在当前网络呈缺失签名（HTTP {miss_sig}）——pkgs.k8s.io 在当前环境整体不可用？"
            ));
        }
        Err(e) => return Err(e),
    }
    // 向上探顶：候选等于缺失签名（403/404）= 窗口顶端，正常收尾而非错误
    let mut top = seed_top;
    let mut steps = 0;
    loop {
        if steps >= MAX_PROBE_STEPS {
            break;
        }
        let url = PROBE_URL.replace("{n}", &(top + 1).to_string());
        match exists_via_routes(&url, miss_sig, proxy) {
            Ok(true) => {
                top += 1;
                steps += 1;
            }
            Ok(false) => break,
            Err(e) => return Err(e),
        }
    }
    let series: Vec<String> = probe_window(top, &|_| false);
    let patches: Vec<String> = series
        .iter()
        .filter_map(|s| s.split('.').nth(1).and_then(|m| m.parse::<u32>().ok()))
        .map(|m| patch_via_routes(m, proxy).unwrap_or_default())
        .collect();
    Ok(ProbeResult { series, patches })
}

/// 校准"缺失签名"：对一个必然不存在的远未来系列（seed+10，按 4 个月一档的节奏
/// 十年内不会存在）探测一次，拿到的状态码（403/404…）就是当前网络环境下
/// "系列不存在"的返回特征。
fn missing_signature(seed_top: u32, proxy: Option<&ProxyConfig>) -> Result<u16, String> {
    let url = PROBE_URL.replace("{n}", &(seed_top + 10).to_string());
    let mut errs: Vec<String> = Vec::new();
    for route in ALL_ROUTES {
        if !matches!(route, Route::Direct) && proxy.is_none() {
            continue;
        }
        match fetch_status(route, proxy, &url) {
            Ok(code) => return Ok(code),
            Err(e) => errs.push(e),
        }
    }
    Err(format!(
        "所有通道均失败 —— {}（探测需要能访问 pkgs.k8s.io；走代理时检查设置页代理的用户名/密码）",
        errs.join("；")
    ))
}

/// 按通道级联判定"系列是否存在"：200 = 存在；等于缺失签名（403/404…）= 不存在；
/// 其余状态不可靠，换下一通道。全部通道无定论时聚合失败原因。
fn exists_via_routes(
    url: &str,
    miss_sig: u16,
    proxy: Option<&ProxyConfig>,
) -> Result<bool, String> {
    let mut errs: Vec<String> = Vec::new();
    for route in ALL_ROUTES {
        if !matches!(route, Route::Direct) && proxy.is_none() {
            continue; // 没配代理时代理通道无意义
        }
        match fetch_status(route, proxy, url) {
            Ok(200) => return Ok(true),
            Ok(code) if code == miss_sig => return Ok(false),
            Ok(code) => errs.push(format!("{}: HTTP {code}（非 200、非缺失签名）", route.describe())),
            Err(e) => errs.push(e),
        }
    }
    Err(format!(
        "所有通道均无定论 —— {}",
        errs.join("；")
    ))
}

fn patch_via_routes(minor: u32, proxy: Option<&ProxyConfig>) -> Option<String> {
    let url = PACKAGES_URL.replace("{n}", &minor.to_string());
    for route in ALL_ROUTES {
        if !matches!(route, Route::Direct) && proxy.is_none() {
            continue;
        }
        if let Ok(body) = fetch_body(route, proxy, &url) {
            if let Some(p) = parse_max_patch(&body, minor) {
                return Some(p);
            }
        }
    }
    None
}

fn fetch_status(
    route: Route,
    proxy: Option<&ProxyConfig>,
    url: &str,
) -> Result<u16, String> {
    let agent = build_agent(route, proxy)?;
    match agent.get(url).call() {
        Ok(resp) => Ok(resp.status()),
        Err(ureq::Error::Status(code, _)) => Ok(code),
        Err(e) => Err(format!("{}: {e}", route.describe())),
    }
}

fn fetch_body(route: Route, proxy: Option<&ProxyConfig>, url: &str) -> Result<String, String> {
    let agent = build_agent(route, proxy)?;
    match agent.get(url).call() {
        Ok(resp) => resp
            .into_string()
            .map_err(|e| format!("{}: 读取响应失败: {e}", route.describe())),
        Err(ureq::Error::Status(code, _)) => Err(format!("{}: HTTP {code}", route.describe())),
        Err(e) => Err(format!("{}: {e}", route.describe())),
    }
}

fn build_agent(route: Route, proxy: Option<&ProxyConfig>) -> Result<ureq::Agent, String> {
    let builder = ureq::AgentBuilder::new().timeout(std::time::Duration::from_secs(15));
    if let Route::Direct = route {
        return Ok(builder.build());
    }
    let p = proxy.ok_or_else(|| "代理未配置".to_string())?;
    let purl = proxy_url(p, matches!(route, Route::ProxyWithAuth))
        .ok_or_else(|| "代理未配置端口".to_string())?;
    let px = ureq::Proxy::new(&purl).map_err(|e| format!("代理配置无效: {e}"))?;
    Ok(builder.proxy(px).build())
}

/// ProxyConfig → 代理 URL（http://user:pass@host:port 或 socks5://...）。
/// 端口口径与 setup-proxy.sh 注入一致：http_port 为 HTTP 代理，socks_port 为 SOCKS5。
///
/// 凭据**原文传递、不做 percent 编码**——ureq 的 Proxy::new 对 userinfo 逐字使用
/// （rsplitn('@') 拆分后直接 BASE64），编码过的 %21 会被代理当字面字符收，
/// "Password123!" 就会变成错误的 "Password123%21"。
/// 已知限制（ureq 解析规则决定）：用户名不能含 `:` 或 `@`；密码可含 `@`（从右拆分）。
pub(crate) fn proxy_url(p: &ProxyConfig, with_auth: bool) -> Option<String> {
    let (scheme, port) = if p.http_port > 0 {
        ("http", p.http_port)
    } else if p.socks_port > 0 {
        ("socks5", p.socks_port)
    } else {
        return None;
    };
    let auth = if with_auth && !p.user.is_empty() {
        format!("{}:{}@", p.user, p.password_plain)
    } else {
        String::new()
    };
    Some(format!("{scheme}://{auth}{}:{port}", p.host))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn probe_window_extends_until_first_missing() {
        // 39 存在、40 不存在 → 窗口前进一格
        assert_eq!(probe_window(38, &|n| n <= 39), vec!["1.37", "1.38", "1.39"]);
        // 无更新 → 保持内置窗口
        assert_eq!(probe_window(38, &|_| false), vec!["1.36", "1.37", "1.38"]);
        // 长期没探测，跨两个系列
        assert_eq!(probe_window(38, &|n| n <= 40), vec!["1.38", "1.39", "1.40"]);
        // 全部存在 → 步数上限封顶，不无限请求
        assert_eq!(probe_window(38, &|_| true), vec!["1.40", "1.41", "1.42"]);
    }

    #[test]
    fn window_options_use_patch_and_newest_tag() {
        let v: Vec<String> = ["1.36", "1.37", "1.38"].iter().map(|s| s.to_string()).collect();
        // 无补丁号 → 降级为 minor
        let o = window_options(&v, &[]);
        assert_eq!(o[0], ("1.36".to_string(), "1.36".to_string()));
        assert_eq!(o[2], ("1.38".to_string(), "1.38（最新）".to_string()));
        // 有补丁号 → 标签用补丁号，最后一档仍带（最新）
        let p: Vec<String> = ["1.36.3", "1.37.4", "1.38.0"].iter().map(|s| s.to_string()).collect();
        let o = window_options(&v, &p);
        assert_eq!(o[0], ("1.36".to_string(), "1.36.3".to_string()));
        assert_eq!(o[1], ("1.37".to_string(), "1.37.4".to_string()));
        assert_eq!(o[2], ("1.38".to_string(), "1.38.0（最新）".to_string()));
        // 补丁号与窗口长度不一致时按位取、越界忽略
        let o = window_options(&v, &["1.36.3".to_string()]);
        assert_eq!(o[0], ("1.36".to_string(), "1.36.3".to_string()));
        assert_eq!(o[1], ("1.37".to_string(), "1.37".to_string()));
    }

    #[test]
    fn parse_max_patch_from_packages_text() {
        let body = "\
Package: kubeadm
Version: 1.37.2-1.1

Package: kubelet
Version: 1.37.4-1.1

Package: kubectl
Version: 1.37.3-1.1

Package: kubeadm
Version: 1.36.9-1.1
";
        assert_eq!(parse_max_patch(body, 37).as_deref(), Some("1.37.4"));
        assert_eq!(parse_max_patch(body, 36).as_deref(), Some("1.36.9"));
        assert_eq!(parse_max_patch(body, 38), None);
        // 补丁号数值比较（1.37.10 > 1.37.9）
        let body2 = "Version: 1.37.9-1.1\nVersion: 1.37.10-1.1\n";
        assert_eq!(parse_max_patch(body2, 37).as_deref(), Some("1.37.10"));
    }

    #[test]
    fn seed_top_parses_minor() {
        assert_eq!(seed_top(&["1.36", "1.37", "1.38"]), 38);
        // 解析失败回退内置最高位
        assert_eq!(seed_top(&["bogus"]), 38);
    }

    #[test]
    fn proxy_url_forms() {
        use crate::settings::ProxyConfig;
        let mut p = ProxyConfig::default();
        p.host = "10.0.0.9".into();
        p.http_port = 8080;
        p.user = String::new();
        p.password_plain = String::new();
        assert_eq!(proxy_url(&p, false).as_deref(), Some("http://10.0.0.9:8080"));
        assert_eq!(proxy_url(&p, true).as_deref(), Some("http://10.0.0.9:8080"));
        p.user = "dev".into();
        p.password_plain = "p@ss w".into();
        // 凭据原文传递（ureq 不解码 userinfo）；密码含 @ 靠从右拆分容忍
        assert_eq!(
            proxy_url(&p, true).as_deref(),
            Some("http://dev:p@ss w@10.0.0.9:8080")
        );
        assert_eq!(proxy_url(&p, false).as_deref(), Some("http://10.0.0.9:8080"));
        p.http_port = 0;
        p.socks_port = 1080;
        assert_eq!(
            proxy_url(&p, true).as_deref(),
            Some("socks5://dev:p@ss w@10.0.0.9:1080")
        );
        p.socks_port = 0;
        assert_eq!(proxy_url(&p, true), None);
    }
}
