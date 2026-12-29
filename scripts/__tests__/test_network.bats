#!/usr/bin/env bats
# 代理 / NO_PROXY / 出网路线的用例（docs/脚本改进计划-POSIX日志与测试.md §4.3）。
# 背景：冒烟测试的 no_proxy 一直零覆盖——手工导出过 KUBECONFIG 时豁免被跳过、smoke_prepull 失败完全静默，
# 都是加了日志才发现的。这里从桩那一侧把「谁出网、带什么代理、豁免了什么」断言住。
# 全部走桩，不碰系统、不联网。运行: bash scripts/__tests__/run.sh test_network

source "$BATS_TEST_DIRNAME/bats-helper.sh"
ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
bats_load_script k8s-ops.sh
# command -v 只看桩目录
# shellcheck disable=SC2034
FAKE_STUBS_ONLY=1

NP_BASE="localhost,127.0.0.1,::1,10.0.0.0/8,172.16.0.0/12,192.168.0.0/16,.svc,.cluster.local"

mk_env_stub kubectl <<'EOF'
exit 0
EOF

# 在 setup_kube 之后调一次 kubectl：桩会把当时的环境记到 $TMP_DIR/kubectl.env
_kubectl_after_setup() {
    setup_kube
    kubectl get node >/dev/null
}

# ---------------------------------------------------------------- NO_PROXY
@test "t_net_setup_kube_exports_noproxy" {
    unset KUBECONFIG
    export K8S_ADMIN_CONF="$TMP_DIR/admin.conf"
    : > "$K8S_ADMIN_CONF"
    run_fn _kubectl_after_setup
    assert_eq 0 "$RC" "rc"
    assert_contains "NO_PROXY=$NP_BASE" "$(cat "$TMP_DIR/kubectl.env")" "kubectl sees the full NO_PROXY baseline"
    assert_contains "no_proxy=$NP_BASE" "$(cat "$TMP_DIR/kubectl.env")" "lower-case variant too"
}

@test "t_net_setup_kube_keeps_noproxy_with_kubeconfig" {
    # 回归：KUBECONFIG 已设时曾在 export 之前就 return（§6-1）
    export KUBECONFIG="$TMP_DIR/kubeconfig"
    : > "$KUBECONFIG"
    run_fn _kubectl_after_setup
    assert_eq 0 "$RC" "rc"
    assert_contains "NO_PROXY=$NP_BASE" "$(cat "$TMP_DIR/kubectl.env")" "NO_PROXY exported even when KUBECONFIG is preset"
    assert_contains "no_proxy=$NP_BASE" "$(cat "$TMP_DIR/kubectl.env")" "lower-case variant too"
}

@test "t_net_setup_kube_overrides_stale_session_noproxy" {
    # 模拟旧 GUI 会话：只有 localhost 的豁免
    unset KUBECONFIG
    export K8S_ADMIN_CONF="$TMP_DIR/admin.conf" no_proxy=localhost NO_PROXY=localhost
    : > "$K8S_ADMIN_CONF"
    run_fn _kubectl_after_setup
    assert_contains "NO_PROXY=$NP_BASE" "$(cat "$TMP_DIR/kubectl.env")" "stale session value replaced by the baseline"
    assert_contains "no_proxy=$NP_BASE" "$(cat "$TMP_DIR/kubectl.env")" "lower-case variant too"
}

@test "t_net_setup_kube_without_credentials_fails" {
    unset KUBECONFIG
    export K8S_ADMIN_CONF="$TMP_DIR/missing.conf"
    run_fn setup_kube
    assert_eq 1 "$RC" "rc"
    assert_contains "kubectl credentials not found" "$ERR" "explains what is missing"
}

@test "t_net_noproxy_parity" {
    local re='localhost,127\.0\.0\.1,::1,10\.0\.0\.0/8,172\.16\.0\.0/12,192\.168\.0\.0/16,\.svc,\.cluster\.local'
    # 脚本侧的字面量：k8s-ops 三处、setup-proxy 一处、两家族各两处（export_kube_noproxy + prepull_pause_image）
    assert_grep_count "np=\"$re\"" "$SCRIPTS_DIR/k8s-ops.sh" 3 "k8s-ops.sh has the baseline in setup_kube / smoke_image_source / smoke_prepull"
    assert_grep_count "NO_PROXY_LIST=\"$re\"" "$SCRIPTS_DIR/setup-proxy.sh" 1 "setup-proxy.sh NO_PROXY_LIST"
    bats_load_script setup-deb.sh
    assert_grep_count "np=\"$re\"" "$SCRIPTS_DIR/setup-deb.sh" 2 "setup-deb.sh baseline literals"
    declare -f export_kube_noproxy > "$TMP_DIR/np-deb.txt"
    bats_load_script setup-rhel.sh
    assert_grep_count "np=\"$re\"" "$SCRIPTS_DIR/setup-rhel.sh" 2 "setup-rhel.sh baseline literals"
    declare -f export_kube_noproxy > "$TMP_DIR/np-rhel.txt"
    assert_eq "$(cat "$TMP_DIR/np-deb.txt")" "$(cat "$TMP_DIR/np-rhel.txt")" "export_kube_noproxy is identical in both families"
    # 全部字面量逐字相同（grep -o 取出来只剩一种）
    local lits
    lits="$(cat "$SCRIPTS_DIR"/k8s-ops.sh "$SCRIPTS_DIR"/setup-proxy.sh "$SCRIPTS_DIR"/setup-deb.sh "$SCRIPTS_DIR"/setup-rhel.sh \
        | grep -oE "$re" | sort -u)"
    assert_eq "$NP_BASE" "$lits" "every script-side baseline is byte-identical"
    # GUI 侧两个常量（仓库里有 Rust 源码才比）：BASE_NO_PROXY（scripts.rs）、OPS_NO_PROXY（ui/ops.rs）
    if [ -f "$ROOT/setup-gui/src/scripts.rs" ] && [ -f "$ROOT/setup-gui/src/ui/ops.rs" ]; then
        lits="$(sed -n 's/.*"\(localhost,127\.0\.0\.1,::1,10\.0\.0\.0\/8[^"]*\)".*/\1/p' \
            "$ROOT/setup-gui/src/scripts.rs" "$ROOT/setup-gui/src/ui/ops.rs" | sort -u)"
        assert_eq "$NP_BASE" "$lits" "GUI BASE_NO_PROXY / OPS_NO_PROXY match the scripts"
        assert_eq 2 "$(sed -n 's/.*"\(localhost,127\.0\.0\.1,::1,10\.0\.0\.0\/8[^"]*\)".*/\1/p' \
            "$ROOT/setup-gui/src/scripts.rs" "$ROOT/setup-gui/src/ui/ops.rs" | wc -l)" "one baseline constant in each GUI file"
    fi
}

# ---------------------------------------------------------------- smoke_image_source / smoke_prepull
_prep_smoke_src() { # config.toml 带 config_path；$1 = docker.io 的 mirror（可空 = 不配 mirror）
    local certs="$TMP_DIR/certs.d"
    export CONTAINERD_CONFIG="$TMP_DIR/config.toml" CONTAINERD_CERTS_DIR="$certs"
    printf 'version = 3\n[plugins."io.containerd.cri.v1.images".registry]\n  config_path = "%s"\n' "$certs" > "$CONTAINERD_CONFIG"
    rm -rf "$certs"
    if [ -n "${1:-}" ]; then
        mkdir -p "$certs/docker.io"
        printf 'server = "https://registry-1.docker.io"\n\n[host."%s"]\n  capabilities = ["pull", "resolve"]\n' "$1" \
            > "$certs/docker.io/hosts.toml"
    fi
}
_stub_curl_log() {   # curl 桩：记参数，返回 FAKE_CURL_CODE
    stub curl <<'EOF'
#!/usr/bin/env bash
echo "curl $*" >> "$TMP_DIR/curl.log"
printf '%s' "${FAKE_CURL_CODE:-200}"
EOF
}
_stub_ctr_env() {    # ctr 桩：记参数和环境；FAKE_CTR_NO_HOSTS_DIR=1 模拟 ctr 1.x，FAKE_CTR_FAIL=1 模拟拉取失败
    mk_env_stub ctr <<'EOF'
echo "ctr $*" >> "$TMP_DIR/ctr.log"
case "$*" in
    *" --hosts-dir "*) [ -z "${FAKE_CTR_NO_HOSTS_DIR:-}" ] || { echo "ctr: unknown flag: --hosts-dir" >&2; exit 1; } ;;
esac
if [ -n "${FAKE_CTR_FAIL:-}" ]; then echo "ctr: failed to resolve reference \"docker.io/library/busybox:1.36\"" >&2; exit 1; fi
exit 0
EOF
}

@test "t_net_smoke_image_source_injects_env_file_proxy" {
    export ENV_PROXY_FILE="$TMP_DIR/env"
    printf '%s\n' 'http_proxy="http://puser:ppass@192.168.40.198:8888"' 'no_proxy="localhost,10.0.0.0/8"' > "$ENV_PROXY_FILE"
    _prep_smoke_src "http://192.168.40.9:5001"
    _stub_curl_log
    _stub_ctr_env
    run_fn smoke_image_source
    assert_eq 0 "$RC" "rc"
    assert_contains "http_proxy=http://puser:ppass@192.168.40.198:8888" "$(cat "$TMP_DIR/ctr.env")" "ctr gets the proxy read from the env file"
    assert_contains "no_proxy=$NP_BASE,localhost,10.0.0.0/8" "$(cat "$TMP_DIR/ctr.env")" "no_proxy = baseline + env file"
    assert_contains "NO_PROXY=$NP_BASE,localhost,10.0.0.0/8" "$(cat "$TMP_DIR/ctr.env")" "upper-case variant too"
    assert_contains "[ok] mirror http://192.168.40.9:5001 serves" "$OUT" "mirror probe reported"
}

@test "t_net_smoke_image_source_warns_when_env_lacks_rfc1918" {
    export ENV_PROXY_FILE="$TMP_DIR/env"
    printf '%s\n' 'http_proxy="http://192.168.40.198:8888"' 'no_proxy="localhost"' > "$ENV_PROXY_FILE"
    _prep_smoke_src "http://192.168.40.9:5001"
    _stub_curl_log
    _stub_ctr_env
    run_fn smoke_image_source
    assert_contains "no_proxy lacks RFC1918 CIDRs" "$OUT" "warns that private registries may hit the proxy"
}

@test "t_net_smoke_image_source_no_warn_with_rfc1918" {
    export ENV_PROXY_FILE="$TMP_DIR/env"
    printf '%s\n' 'http_proxy="http://192.168.40.198:8888"' 'no_proxy="localhost,192.168.0.0/16"' > "$ENV_PROXY_FILE"
    _prep_smoke_src "http://192.168.40.9:5001"
    _stub_curl_log
    _stub_ctr_env
    run_fn smoke_image_source
    assert_eq 0 "$(printf '%s\n' "$OUT" | grep -c 'lacks RFC1918')" "no warning when the env file exempts RFC1918"
}

@test "t_net_smoke_image_source_curl_noproxy_for_private_mirror" {
    export ENV_PROXY_FILE="$TMP_DIR/no-env"
    _prep_smoke_src "http://192.168.40.9:5001"
    _stub_curl_log
    _stub_ctr_env
    run_fn smoke_image_source
    assert_eq 1 "$(grep -c -- "--noproxy \*" "$TMP_DIR/curl.log")" "private mirror is probed with --noproxy '*'"
    rm -f "$TMP_DIR/curl.log"
    _prep_smoke_src "https://docker.1ms.run"
    run_fn smoke_image_source
    assert_eq 0 "$(grep -c -- "--noproxy" "$TMP_DIR/curl.log")" "public mirror is probed through the ambient proxy"
}

@test "t_net_smoke_image_source_ctr_flag_fallback" {
    export ENV_PROXY_FILE="$TMP_DIR/no-env" FAKE_CTR_NO_HOSTS_DIR=1
    _prep_smoke_src "http://192.168.40.9:5001"
    _stub_curl_log
    _stub_ctr_env
    run_fn smoke_image_source
    assert_eq 0 "$RC" "rc"
    assert_eq 2 "$(wc -l < "$TMP_DIR/ctr.log")" "ctr called twice"
    assert_contains -- "--hosts-dir" "$(sed -n '1p' "$TMP_DIR/ctr.log")" "first try carries --hosts-dir (ctr 2.x)"
    assert_eq "" "$(sed -n '2p' "$TMP_DIR/ctr.log" | grep -- '--hosts-dir')" "fallback call drops --hosts-dir (ctr 1.x)"
}

@test "t_net_smoke_prepull_injects_env_file_proxy" {
    export ENV_PROXY_FILE="$TMP_DIR/env"
    printf '%s\n' 'http_proxy="http://192.168.40.198:8888"' 'no_proxy="localhost,10.0.0.0/8"' > "$ENV_PROXY_FILE"
    _stub_ctr_env
    run_fn smoke_prepull docker.io/library/busybox:1.36
    assert_eq 0 "$RC" "rc"
    assert_contains "http_proxy=http://192.168.40.198:8888" "$(cat "$TMP_DIR/ctr.env")" "ctr gets the proxy from the env file"
    assert_contains "no_proxy=$NP_BASE,localhost,10.0.0.0/8" "$(cat "$TMP_DIR/ctr.env")" "no_proxy = baseline + env file"
    assert_contains "--hosts-dir /etc/containerd/certs.d" "$(cat "$TMP_DIR/ctr.log")" "prepull honors containerd hosts.toml"
    assert_eq "" "$OUT" "successful prepull is silent on the terminal"
}

@test "t_net_smoke_prepull_falls_back_when_ctr_lacks_hosts_dir" {
    export ENV_PROXY_FILE="$TMP_DIR/env" FAKE_CTR_NO_HOSTS_DIR=1
    printf '%s\n' 'http_proxy="http://192.168.40.198:8888"' > "$ENV_PROXY_FILE"
    _stub_ctr_env
    run_fn smoke_prepull docker.io/library/busybox:1.36
    assert_eq 0 "$RC" "rc"
    assert_eq 2 "$(wc -l < "$TMP_DIR/ctr.log")" "ctr called twice"
    assert_contains -- "--hosts-dir" "$(sed -n '1p' "$TMP_DIR/ctr.log")" "first try carries --hosts-dir (ctr 2.x)"
    assert_eq "" "$(sed -n '2p' "$TMP_DIR/ctr.log" | grep -- '--hosts-dir')" "fallback drops --hosts-dir (ctr 1.x)"
    assert_eq "" "$OUT" "fallback success is silent"
}

@test "t_net_smoke_prepull_failure_is_logged" {
    # 回归：预拉失败曾完全静默（§6-5）
    export ENV_PROXY_FILE="$TMP_DIR/no-env" FAKE_CTR_FAIL=1
    _stub_ctr_env
    run_fn smoke_prepull docker.io/library/busybox:1.36
    assert_eq 0 "$RC" "prepull failure does not abort"
    assert_contains "[warn] prepull docker.io/library/busybox:1.36 failed" "$OUT" "terminal gets a warning naming the image"
    assert_contains "failed to resolve reference" "$OUT" "warning carries the reason from ctr"
}

# ---------------------------------------------------------------- pause 预拉（两家族共用的 common 片段）
# ---------------------------------------------------------------- pause 预拉（两家族共用的 common 片段）
@test "t_net_ctr_pull_with_hosts_honors_hosts_toml_and_falls_back" {
    bats_load_script setup-deb.sh
    _stub_ctr_env
    run_fn ctr_pull_with_hosts "registry.aliyuncs.com/google_containers/pause:3.10.2" "" "$NP_BASE"
    assert_eq 0 "$RC" "rc"
    assert_contains "--hosts-dir /etc/containerd/certs.d" "$(cat "$TMP_DIR/ctr.log")" "pause pull passes hosts-dir to ctr"

    : > "$TMP_DIR/ctr.log"
    export FAKE_CTR_NO_HOSTS_DIR=1
    run_fn ctr_pull_with_hosts "registry.aliyuncs.com/google_containers/pause:3.10.2" "" "$NP_BASE"
    assert_eq 0 "$RC" "old ctr fallback rc 0"
    assert_eq 2 "$(wc -l < "$TMP_DIR/ctr.log")" "ctr called twice"
    assert_contains -- "--hosts-dir" "$(sed -n '1p' "$TMP_DIR/ctr.log")" "first try carries --hosts-dir"
    assert_eq "" "$(sed -n '2p' "$TMP_DIR/ctr.log" | grep -- '--hosts-dir')" "fallback drops --hosts-dir"
    unset FAKE_CTR_NO_HOSTS_DIR
}

@test "t_net_prepull_pause_image_gets_noproxy" {
    # 回归：只注入了代理、没注入 no_proxy，pause 指向内网私服时会被送进代理（§6-2）
    export ENV_PROXY_FILE="$TMP_DIR/env"
    printf '%s\n' 'http_proxy="http://192.168.40.198:8888"' 'no_proxy="localhost,10.0.0.0/8"' > "$ENV_PROXY_FILE"
    stub ctr <<'EOF'
#!/usr/bin/env bash
case "$1 $2 $3 $4" in
    "-n k8s.io images inspect") exit 1 ;;      # 本地没有 → 触发拉取
    "-n k8s.io images pull") env | grep -iE '^(https?|no|all)_proxy=' | sort > "$TMP_DIR/ctr.env" ;;
esac
exit 0
EOF
    bats_load_script setup-deb.sh
    run_fn prepull_pause_image "registry.aliyuncs.com/google_containers/pause:3.10" "registry.aliyuncs.com/google_containers/pause:3.10"
    assert_eq 0 "$RC" "rc"
    assert_contains "http_proxy=http://192.168.40.198:8888" "$(cat "$TMP_DIR/ctr.env")" "ctr gets the proxy"
    assert_contains "no_proxy=$NP_BASE,localhost,10.0.0.0/8" "$(cat "$TMP_DIR/ctr.env")" "and the no_proxy baseline + env file"
    assert_contains "NO_PROXY=$NP_BASE,localhost,10.0.0.0/8" "$(cat "$TMP_DIR/ctr.env")" "upper-case variant too"
}

# ---------------------------------------------------------------- precheck 的私服探测
_stub_curl_token_flow() {   # /v2/ 回 401 + Bearer；token 端点发 tok123；manifest 带 Bearer 才 200
    stub curl <<'EOF'
#!/usr/bin/env bash
echo "curl $*" >> "$TMP_DIR/curl.log"
case "$*" in
    *"-D -"*)
        printf 'HTTP/1.1 401 Unauthorized\r\nWww-Authenticate: Bearer realm="https://auth.example/token",service="registry.example",scope="repository:*:pull"\r\n\r\n' ;;
    *"auth.example/token?service="*) printf '{"token":"tok123"}' ;;
    *"/manifests/"*)
        case "$*" in *"Authorization: Bearer tok123"*) printf '200' ;; *) printf '401' ;; esac ;;
esac
exit 0
EOF
}

@test "t_net_precheck_registry_token_flow" {
    stub_precheck_tools
    write_precheck_config
    printf 'registry.k8s.io/pause:3.10.2\n' > "$TMP_DIR/ctr-images"     # 本地已有 pause：只让私服探测这一项说话
    _stub_curl_token_flow
    # shellcheck disable=SC2034
    FAKE_ONLY=1
    # shellcheck disable=SC2034
    FAKE_CMDS="$PRECHECK_FAKE_CMDS"
    bats_load_script setup-deb.sh
    run_fn do_precheck
    assert_eq 0 "$RC" "precheck rc"
    assert_contains "[ok] registry reachable: https://registry.aliyuncs.com/v2/ (HTTP 401)" "$OUT" "401 counts as reachable"
    assert_contains "[ok] all 2 kubeadm images reachable" "$OUT" "both images verified with the token"
    assert_eq 2 "$(grep -c -- 'Authorization: Bearer tok123' "$TMP_DIR/curl.log")" "one bearer-authenticated manifest request per image"
    assert_contains "scope=repository:google_containers/kube-apiserver:pull" "$(cat "$TMP_DIR/curl.log")" "token is requested with the image scope"
}

@test "t_net_precheck_registry_token_timeout_retries" {
    # 回归（2026-12-29 现场）：代理握手慢 → 第一次 token 抓取超时 → 裸请求必 401，
    # 被误判成「镜像不可用」挡住 init；第一次失败要重取 token 重试，不该直接判死
    stub_precheck_tools
    write_precheck_config
    printf 'registry.k8s.io/pause:3.10.2\n' > "$TMP_DIR/ctr-images"     # 本地已有 pause：只让私服探测这一项说话
    stub curl <<'EOF'
#!/usr/bin/env bash
echo "curl $*" >> "$TMP_DIR/curl.log"
case "$*" in
    *"-D -"*)
        printf 'HTTP/1.1 401 Unauthorized\r\nWww-Authenticate: Bearer realm="https://auth.example/token",service="registry.example"\r\n\r\n' ;;
    *"auth.example/token?service="*)
        n=$(($(cat "$TMP_DIR/token-n" 2>/dev/null || echo 0) + 1)); echo "$n" > "$TMP_DIR/token-n"
        if [ "$n" -le 1 ]; then exit 28; fi        # 第一次 token 抓取超时
        printf '{"token":"tok123"}' ;;
    *"/manifests/"*)
        case "$*" in *"Authorization: Bearer tok123"*) printf '200' ;; *) printf '401' ;; esac ;;
esac
exit 0
EOF
    # shellcheck disable=SC2034
    FAKE_ONLY=1
    # shellcheck disable=SC2034
    FAKE_CMDS="$PRECHECK_FAKE_CMDS"
    bats_load_script setup-deb.sh
    run_fn do_precheck
    assert_eq 0 "$RC" "token timeout on the first image -> retry succeeds, precheck passes"
    assert_contains "[ok] all 2 kubeadm images reachable" "$OUT" "both images verified after the retry"
    assert_eq 1 "$(grep -c 'first check failed' <<< "$OUT")" "one retry announcement"
    assert_eq 3 "$(grep -c 'auth.example/token' "$TMP_DIR/curl.log")" "3 token requests: fail, retry-ok, next image"
    assert_eq 2 "$(grep -c '/manifests/' "$TMP_DIR/curl.log")" "manifest only requested with the token (no doomed bare request)"
}

@test "t_net_precheck_registry_token_always_fails_reports_token" {
    # token 端点持续不通：不再裸跑 manifest（旧逻辑会报误导性的 manifest HTTP 000/401），
    # 报错要说「token 抓取失败」，且 404 之外不放弃
    stub_precheck_tools
    write_precheck_config
    printf 'registry.k8s.io/pause:3.10.2\n' > "$TMP_DIR/ctr-images"     # 本地已有 pause：只让私服探测这一项说话
    stub curl <<'EOF'
#!/usr/bin/env bash
echo "curl $*" >> "$TMP_DIR/curl.log"
case "$*" in
    *"-D -"*)
        printf 'HTTP/1.1 401 Unauthorized\r\nWww-Authenticate: Bearer realm="https://auth.example/token",service="registry.example"\r\n\r\n' ;;
    *"auth.example/token?service="*) exit 28 ;;        # token 端点一直不通
    *"/manifests/"*) printf '200' ;;
esac
exit 0
EOF
    # shellcheck disable=SC2034
    FAKE_ONLY=1
    # shellcheck disable=SC2034
    FAKE_CMDS="$PRECHECK_FAKE_CMDS"
    bats_load_script setup-deb.sh
    run_fn do_precheck
    assert_eq 1 "$RC" "still fails when the token endpoint stays down"
    assert_contains "(bearer token fetch failed after retry; transient proxy/registry issue" "$OUT" "says the token fetch failed instead of a bogus HTTP code"
    assert_contains "[fail] 2 of 2 kubeadm images unreachable" "$OUT" "both images counted"
    assert_eq 4 "$(grep -c 'auth.example/token' "$TMP_DIR/curl.log")" "each image retried once (2 images x 2 attempts)"
    assert_eq 0 "$(grep -c '/manifests/' "$TMP_DIR/curl.log")" "never bare-runs the manifest request without a token"
}

@test "t_net_precheck_registry_unreachable" {
    stub_precheck_tools
    write_precheck_config
    printf 'registry.k8s.io/pause:3.10.2\n' > "$TMP_DIR/ctr-images"     # 本地已有 pause：只让私服探测这一项说话
    stub curl <<'EOF'
#!/usr/bin/env bash
case "$*" in *"-D -"*) exit 7 ;; esac      # 直连丢包：curl 自己失败
esac
exit 0
EOF
    # shellcheck disable=SC2034
    FAKE_ONLY=1
    # shellcheck disable=SC2034
    FAKE_CMDS="$PRECHECK_FAKE_CMDS"
    bats_load_script setup-deb.sh
    run_fn do_precheck
    assert_eq 1 "$RC" "precheck fails"
    assert_contains "[fail] registry unreachable: https://registry.aliyuncs.com/v2/ (HTTP 000" "$OUT" "reports HTTP 000 with the registry host"
}

@test "t_net_precheck_registry_502" {
    stub_precheck_tools
    write_precheck_config
    printf 'registry.k8s.io/pause:3.10.2\n' > "$TMP_DIR/ctr-images"     # 本地已有 pause：只让私服探测这一项说话
    stub curl <<'EOF'
#!/usr/bin/env bash
case "$*" in *"-D -"*) printf 'HTTP/1.1 502 Bad Gateway\r\n\r\n' ;; esac
exit 0
EOF
    # shellcheck disable=SC2034
    FAKE_ONLY=1
    # shellcheck disable=SC2034
    FAKE_CMDS="$PRECHECK_FAKE_CMDS"
    bats_load_script setup-deb.sh
    run_fn do_precheck
    assert_eq 1 "$RC" "precheck fails"
    assert_contains "[fail] registry unreachable: https://registry.aliyuncs.com/v2/ (HTTP 502" "$OUT" "502 from an outbound proxy is reported"
}

@test "t_net_precheck_kubeadm_images_partial" {
    stub_precheck_tools
    write_precheck_config
    printf 'registry.k8s.io/pause:3.10.2\n' > "$TMP_DIR/ctr-images"     # 本地已有 pause：只让私服探测这一项说话
    stub curl <<'EOF'
#!/usr/bin/env bash
case "$*" in
    *"-D -"*) printf 'HTTP/1.1 200 OK\r\n\r\n' ;;
    *"/manifests/"*)
        case "$*" in *coredns*) printf '404' ;; *) printf '200' ;; esac ;;
esac
exit 0
EOF
    # shellcheck disable=SC2034
    FAKE_ONLY=1
    # shellcheck disable=SC2034
    FAKE_CMDS="$PRECHECK_FAKE_CMDS"
    bats_load_script setup-deb.sh
    run_fn do_precheck
    assert_eq 1 "$RC" "precheck fails"
    assert_contains "[fail] registry image unavailable: registry.aliyuncs.com/google_containers/coredns:v1.15.0 (manifest HTTP 404)" "$OUT" "names the missing image and the code"
    assert_contains "[fail] 1 of 2 kubeadm images unreachable" "$OUT" "summarizes how many are unreachable"
}
