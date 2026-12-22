#!/usr/bin/env bash
# ============================================================
# setup-registry-client.sh 单元测试 —— 不碰系统：/etc/docker/daemon.json
# 通过覆盖 DAEMON_JSON 指到临时文件，root 检查用 id 桩绕过。
# 重点：地址清洗（scheme 剥离 / mirror 补 http://）、参数校验、
#       daemon.json 合并幂等（python3/python/jq 兜底链，解释器缺失走手工指引）、
#       probe 探测（网关命中/候选去重/桥接直连/全不可达/空仓提示/缓存建议）。
# ============================================================
source "$(dirname "$0")/lib.sh"

# containerd 路径整体指到临时区：无论开发机有没有真实 /etc/containerd 都不影响。
# 注意必须在 load_script 之前 export——脚本顶部的 CERTS_DIR="${CONTAINERD_CERTS_DIR:-...}"
# 在 source 时就展开定值，之后改环境变量不会影响已加载的脚本
export CONTAINERD_CERTS_DIR="$TMP_DIR/etc/containerd/certs.d"
export CONTAINERD_CONFIG="$TMP_DIR/etc/containerd/config.toml"
mkdir -p "$(dirname "$CONTAINERD_CONFIG")"
printf 'version = 3\nconfig_path = "%s"\n' "$CONTAINERD_CERTS_DIR" > "$CONTAINERD_CONFIG"

load_script setup-registry-client.sh

# 合并逻辑依赖真实解释器（python3/python/jq 至少其一）；都没有的环境只测手工指引兜底
have_json_interpreter() {
    builtin command -v python3 >/dev/null 2>&1 \
        || builtin command -v python >/dev/null 2>&1 \
        || builtin command -v jq >/dev/null 2>&1
}

t_strip_scheme() {
    run_fn strip_scheme "http://host:5000/"
    assert_eq "host:5000" "$OUT" "剥 http 前缀与尾斜杠"
    run_fn strip_scheme "https://registry.internal:443"
    assert_eq "registry.internal:443" "$OUT" "剥 https 前缀"
    run_fn strip_scheme "192.168.40.9:5000"
    assert_eq "192.168.40.9:5000" "$OUT" "无前缀原样保留"
}

t_normalize_mirror() {
    run_fn normalize_mirror "host:5001"
    assert_eq "http://host:5001" "$OUT" "无 scheme 补 http://"
    run_fn normalize_mirror "http://host:5001/"
    assert_eq "http://host:5001" "$OUT" "已有 scheme 保留、去尾斜杠"
}

t_check_addr_rejects_scheme() {
    run_fn check_addr "http://host:5000"
    assert_eq 1 "$RC" "带 scheme 的地址报错"
    assert_contains "不要带" "$OUT" "报错文案"
}

t_missing_mirror_value_dies() {
    # --mirror 后面没跟地址：在参数解析阶段就该死掉（不到 need_root）
    run_fn main 192.168.40.9:5000 --mirror
    assert_eq 1 "$RC" "--mirror 缺参数退出码"
    assert_contains "--mirror" "$OUT" "--mirror 缺参数报错"
}

t_usage_without_args() {
    run_fn main
    assert_eq 1 "$RC" "无参数退出码"
    assert_contains "用法" "$OUT" "无参数打印用法"
}

t_apply_full_and_idempotent() {
    if ! have_json_interpreter; then
        assert_eq "skip" "skip" "本机无 python3/python/jq，跳过合并用例"
        return
    fi
    # id 桩伪装 root；daemon.json 指向临时文件；systemctl 不真重启
    stub id <<'EOF'
#!/bin/bash
printf '0'
EOF
    stub systemctl <<'EOF'
#!/bin/bash
exit 0
EOF
    DAEMON_JSON="$TMP_DIR/daemon.json"

    # 首次写入
    run_fn main 192.168.40.9:5000
    assert_eq 0 "$RC" "首次写入退出码"
    local j; j="$(cat "$DAEMON_JSON")"
    assert_contains '"192.168.40.9:5000"' "$j" "地址已写入"
    assert_contains "insecure-registries" "$j" "键名正确"

    # 幂等：重复运行不产生重复条目
    run_fn main 192.168.40.9:5000
    assert_eq 0 "$RC" "重复运行退出码"
    assert_eq 1 "$(grep -c '192.168.40.9:5000' "$DAEMON_JSON")" "地址去重"

    # 已有其他配置不被覆盖
    printf '{"data-root":"/data/docker"}' > "$DAEMON_JSON"
    run_fn main registry.internal:5000
    j="$(cat "$DAEMON_JSON")"
    assert_contains '"data-root"' "$j" "已有键保留"
    assert_contains '"registry.internal:5000"' "$j" "新键合并"

    # --mirror 归 registry-mirrors 且补 http://
    run_fn main registry.internal:5000 --mirror 192.168.40.9:5001
    j="$(cat "$DAEMON_JSON")"
    assert_contains '"http://192.168.40.9:5001"' "$j" "mirror 写入并补 scheme"
    assert_contains "registry-mirrors" "$j" "mirror 键名"

    # remove：删空 insecure-registries 后键整个消失，mirror 保留
    run_fn main remove registry.internal:5000
    assert_eq 0 "$RC" "remove 退出码"
    j="$(cat "$DAEMON_JSON")"
    assert_contains "192.168.40.9:5001" "$j" "mirror 不受 remove 影响"
    if grep -q '"insecure-registries"' "$DAEMON_JSON"; then
        assert_eq "键已删" "键未删净" "insecure-registries 删空后应移除键"
    else
        assert_eq "键已删" "键已删" "insecure-registries 删空后移除键"
    fi
}

t_merge_rejects_non_object_root() {
    if ! have_json_interpreter; then
        assert_eq "skip" "skip" "本机无 python3/python/jq，跳过合并用例"
        return
    fi
    DAEMON_JSON="$TMP_DIR/bad.json"
    printf '[1,2]' > "$DAEMON_JSON"
    run_fn merge_daemon_json "$DAEMON_JSON" insecure-registries add x:5000
    assert_eq 2 "$RC" "根非对象拒绝修改"
    assert_contains "不敢自动改" "$ERR" "拒绝修改提示"
    assert_eq "[1,2]" "$(cat "$DAEMON_JSON")" "原文件未被破坏"
}

t_merge_manual_instructions_when_no_interpreter() {
    # FAKE_ONLY 让 command -v 对 python3/python/jq 全部假装不存在
    if ! have_json_interpreter; then
        assert_eq "skip" "skip" "本机本就无解释器，无法模拟缺失场景"
        return
    fi
    DAEMON_JSON="$TMP_DIR/manual.json"
    FAKE_ONLY="zzz"
    run_fn merge_daemon_json "$DAEMON_JSON" insecure-registries add x:5000
    FAKE_ONLY=""
    assert_eq 3 "$RC" "无解释器走手工指引退出码"
    assert_contains "手工编辑" "$ERR" "手工编辑指引"
}

# ---- probe 探测 ----

# ip 桩：$1=默认网关 IP（空=无默认路由输出）
stub_ip() {
    if [ -n "$1" ]; then
        printf '#!/bin/bash\nprintf "default via %%s dev eth0\\n" "%s"\n' "$1" > "$STUB_DIR/ip"
    else
        printf '#!/bin/bash\nexit 0\n' > "$STUB_DIR/ip"
    fi
    chmod +x "$STUB_DIR/ip"
}

# curl 桩：$1=可达的主机子串（其余主机模拟无响应，空=全部可达）；$2=_catalog 返回体（空=默认有货）
# 调用参数记录到 curl.log：断言探测必须带 --noproxy（机器配了 http_proxy 时内网地址会被代理劫持）
stub_probe_curl() {
    local cat_body="${2:-}"
    [ -n "$cat_body" ] || cat_body='{"repositories":["redis","nginx"]}'
    {
        echo '#!/bin/bash'
        echo 'echo "curl $*" >> "${TMP_DIR}/curl.log"'
        echo 'url="${@: -1}"'
        if [ -n "$1" ]; then
            echo 'if ! printf %s "$url" | grep -q "'"$1"'"; then exit 1; fi'
        fi
        echo 'case "$url" in'
        echo "  *_catalog*) printf '%s\\n' '$cat_body';;"
        echo '  *) printf "200";; '
        echo 'esac'
    } > "$STUB_DIR/curl"
    chmod +x "$STUB_DIR/curl"
}

t_probe_gateway_hit_with_cache() {
    stub_ip "192.168.122.1"
    stub_probe_curl ""
    run_fn main probe
    assert_eq 0 "$RC" "probe 网关命中退出码"
    assert_contains "可达: http://192.168.122.1:5000" "$OUT" "网关候选可达"
    assert_contains "私服里已有镜像" "$OUT" "仓库存货提示"
    assert_contains "缓存实例也在跑" "$OUT" "5001 缓存探测"
    assert_contains "setup-registry-client.sh 192.168.122.1:5000 --mirror 192.168.122.1:5001 --restart" "$OUT" "下一步命令含 mirror"
    # 探测必须显式绕开代理：机器配了 http_proxy 时内网地址走代理必 502
    assert_contains "--noproxy" "$(cat "$TMP_DIR/curl.log")" "curl 带 --noproxy"
}

t_probe_dedup_same_candidate() {
    stub_ip "192.168.122.1"
    stub_probe_curl ""
    run_fn main probe 5000 192.168.122.1
    assert_eq 0 "$RC" "probe 去重退出码"
    assert_eq 1 "$(printf '%s' "$OUT" | grep -c '可达: http://192.168.122.1:5000')" "网关与直连同址只测一次"
}

t_probe_bridged_extra_addr() {
    # NAT 网关上没有私服（模拟无响应），桥接直连地址 40.91 才是私服
    stub_ip "192.168.122.1"
    stub_probe_curl "192.168.40.91"
    run_fn main probe 5000 192.168.40.91
    assert_eq 0 "$RC" "probe 桥接场景退出码"
    assert_contains "不通: 192.168.122.1:5000" "$OUT" "网关候选报告不通"
    assert_contains "可达: http://192.168.40.91:5000" "$OUT" "直连地址可达"
    assert_contains "setup-registry-client.sh 192.168.40.91:5000" "$OUT" "下一步命令用直连地址"
}

t_probe_all_unreachable() {
    stub_ip "192.168.122.1"
    # 全部主机模拟无响应（match 串取一个必然不在候选里的）
    stub_probe_curl "0.0.0.0"
    run_fn main probe
    assert_eq 1 "$RC" "全部不可达退出码"
    assert_contains "所有候选地址都不可达" "$OUT" "全不可达提示"
    assert_contains "防火墙" "$OUT" "排查建议"
}

t_probe_empty_catalog() {
    stub_ip "192.168.122.1"
    stub_probe_curl "" '{"repositories":[]}'
    run_fn main probe
    assert_eq 0 "$RC" "空仓退出码"
    assert_contains "仓库是空的" "$OUT" "空仓提示"
    assert_contains "push-images.sh" "$OUT" "空仓提示推送命令"
}

# ---- containerd（K8s 节点）侧配置 ----

t_containerd_hosts_written() {
    # 显式指回临时 certs.d（前面的用例可能改过这两个全局变量）
    CERTS_DIR="$CONTAINERD_CERTS_DIR"
    CTRD_CONFIG="$CONTAINERD_CONFIG"
    stub id <<'EOF'
#!/bin/bash
printf '0'
EOF
    stub systemctl <<'EOF'
#!/bin/bash
exit 0
EOF
    DAEMON_JSON="$TMP_DIR/d2.json"
    run_fn main 192.168.122.1:5000 --mirror 192.168.122.1:5001
    assert_eq 0 "$RC" "containerd 接入退出码"
    # 私服地址：containerd 拉 http 私服不再按 https 处理
    local f1="$CONTAINERD_CERTS_DIR/192.168.122.1:5000/hosts.toml"
    assert_contains 'server = "http://192.168.122.1:5000"' "$(cat "$f1")" "私服 hosts.toml server"
    assert_contains 'capabilities = ["pull", "resolve"]' "$(cat "$f1")" "私服 hosts.toml capabilities"
    # docker.io mirror：kubelet 拉 docker.io 透明走私服
    local f2="$CONTAINERD_CERTS_DIR/docker.io/hosts.toml"
    assert_contains 'server = "https://registry-1.docker.io"' "$(cat "$f2")" "mirror server 上游"
    assert_contains '[host."http://192.168.122.1:5001"]' "$(cat "$f2")" "mirror 端点"
    # 幂等重跑：生成文件有标记，会备份后重写而不是拒绝
    run_fn main 192.168.122.1:5000 --mirror 192.168.122.1:5001
    assert_eq 0 "$RC" "containerd 重复接入退出码"
    assert_contains "已配置" "$OUT" "重跑仍成功"
    # remove：只删带生成标记的 hosts.toml
    run_fn main remove 192.168.122.1:5000
    assert_eq 0 "$RC" "remove 退出码"
    if [ -f "$f1" ]; then
        assert_eq "hosts.toml 已删" "hosts.toml 未删" "remove 应清理生成的私服 hosts.toml"
    else
        assert_eq "hosts.toml 已删" "hosts.toml 已删" "remove 应清理生成的私服 hosts.toml"
    fi
}

t_containerd_no_config_path_warns() {
    # config.toml 没启用 config_path：hosts.toml 写了也不生效，必须警告
    CERTS_DIR="$TMP_DIR/etc2/containerd/certs.d"
    CTRD_CONFIG="$TMP_DIR/etc2/containerd/config.toml"
    mkdir -p "$(dirname "$CTRD_CONFIG")"
    printf 'root = "/var/lib/containerd"\n' > "$CTRD_CONFIG"
    DAEMON_JSON="$TMP_DIR/d3.json"
    run_fn main 192.168.122.1:5000
    assert_contains "config_path" "$OUT" "缺 config_path 警告"
    assert_contains "不会生效" "$OUT" "警告说明后果"
}

t_containerd_absent_skips() {
    # 纯 docker 机器：没有 containerd 就静默跳过，不报错。
    # 注意 dirname(CERTS_DIR) 必须不存在才算"没装"（have_containerd 按它判断）；
    # 用完恢复全局值，避免泄漏给按字母序后跑的用例
    local save_certs="$CERTS_DIR" save_cfg="$CTRD_CONFIG"
    CERTS_DIR="$TMP_DIR/no-such/containerd/certs.d"
    CTRD_CONFIG="$TMP_DIR/no-such/containerd/config.toml"
    DAEMON_JSON="$TMP_DIR/d4.json"
    run_fn main 192.168.122.1:5000
    CERTS_DIR="$save_certs"; CTRD_CONFIG="$save_cfg"
    assert_eq 0 "$RC" "无 containerd 退出码"
    assert_contains "未检测到 containerd" "$OUT" "跳过提示"
}

# ---- 公共加速器模式（--mirror 无值取 ACCELERATOR_DEFAULT 常量；多 mirror 合并写入）----

t_accelerator_default_multi() {
    stub id <<'IDEOF'
#!/bin/bash
printf '0'
IDEOF
    stub systemctl <<'SYSEOF'
#!/bin/bash
exit 0
SYSEOF
    CERTS_DIR="$CONTAINERD_CERTS_DIR"; CTRD_CONFIG="$CONTAINERD_CONFIG"
    # 常量支持逗号/空格分隔多个加速器，按序回退；只给 --mirror 不给私服地址也合法
    ACCELERATOR_DEFAULT="https://a.example,https://b.example"
    DAEMON_JSON="$TMP_DIR/d5.json"
    run_fn main --mirror --restart
    assert_eq 0 "$RC" "accelerator-only 退出码"
    local j; j="$(cat "$DAEMON_JSON")"
    assert_contains '"https://a.example"' "$j" "加速器 1 写入 registry-mirrors"
    assert_contains '"https://b.example"' "$j" "加速器 2 写入 registry-mirrors"
    assert_contains "docker.io 镜像自动走加速器" "$OUT" "accelerator-only 拉取提示"
    # docker.io hosts.toml 一次合并写入全部 mirror（此前逐个写互相覆盖）
    local f="$CONTAINERD_CERTS_DIR/docker.io/hosts.toml"
    assert_contains '[host."https://a.example"]' "$(cat "$f")" "hosts.toml 加速器 1"
    assert_contains '[host."https://b.example"]' "$(cat "$f")" "hosts.toml 加速器 2"
    # 不碰 insecure-registries（accelerator-only 机器不需要）
    if grep -q '"insecure-registries"' "$DAEMON_JSON"; then
        assert_eq "有 insecure" "无 insecure" "accelerator-only 不应写 insecure-registries"
    else
        assert_eq "无 insecure" "无 insecure" "accelerator-only 不写 insecure-registries"
    fi
}

t_accelerator_multi_flag_merge() {
    CERTS_DIR="$CONTAINERD_CERTS_DIR"; CTRD_CONFIG="$CONTAINERD_CONFIG"
    ACCELERATOR_DEFAULT=""
    DAEMON_JSON="$TMP_DIR/d6.json"
    run_fn main --mirror http://m1:5001 --mirror http://m2:5001
    assert_eq 0 "$RC" "多 --mirror 退出码"
    local f="$CONTAINERD_CERTS_DIR/docker.io/hosts.toml"
    assert_contains '[host."http://m1:5001"]' "$(cat "$f")" "mirror 1"
    assert_contains '[host."http://m2:5001"]' "$(cat "$f")" "mirror 2"
    assert_eq 1 "$(grep -c 'server = ' "$f")" "server 上游只出现一次"
}

t_accelerator_unconfigured_dies() {
    ACCELERATOR_DEFAULT=""
    DAEMON_JSON="$TMP_DIR/d7.json"
    run_fn main --mirror
    assert_eq 1 "$RC" "加速器未配置退出码"
    assert_contains "未配置公共加速器" "$OUT" "未配置报错"
}

finish
