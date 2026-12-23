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

    # --mirror 归 registry-mirrors 且补 http://（用 https 常量避免本用例顺带补 insecure）
    run_fn main registry.internal:5000 --mirror https://192.168.40.9:5001
    j="$(cat "$DAEMON_JSON")"
    assert_contains '"https://192.168.40.9:5001"' "$j" "mirror 写入并保留 scheme"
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

t_containerd_empty_config_path_warns() {
    # runtime 步骤会把 2.x 的 config_path 清成空串来给 registry.mirrors 让路——
    # 此前只 grep 行存在，空值会静默漏报，导致 certs.d 写了不生效
    CERTS_DIR="$TMP_DIR/etc3/containerd/certs.d"
    CTRD_CONFIG="$TMP_DIR/etc3/containerd/config.toml"
    mkdir -p "$(dirname "$CTRD_CONFIG")"
    printf 'config_path = ""\n' > "$CTRD_CONFIG"
    DAEMON_JSON="$TMP_DIR/d3b.json"
    run_fn main 192.168.122.1:5000
    assert_contains "config_path 为空" "$OUT" "空 config_path 警告"
    assert_contains "不会生效" "$OUT" "空值说明后果"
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

# ---- 先后/重复执行语义：私服地址累加，docker.io mirror 整份替换 ----

stub_client_apply() {
    stub id <<'IDEOF'
#!/bin/bash
printf '0'
IDEOF
    stub systemctl <<'SYSEOF'
#!/bin/bash
exit 0
SYSEOF
    stub sleep <<'SLEEPEOF'
#!/bin/bash
exit 0
SLEEPEOF
}

t_multi_addrs_split_and_remove_one() {
    stub_client_apply
    CERTS_DIR="$CONTAINERD_CERTS_DIR"; CTRD_CONFIG="$CONTAINERD_CONFIG"
    DAEMON_JSON="$TMP_DIR/d_multi.json"
    local save_bak="$BACKUP_DIR"
    BACKUP_DIR="$TMP_DIR/bak_multi"
    # GUI 卡片把多个地址整体 quote 成一个参数传进来（"a b"），脚本必须自己拆分
    run_fn main "192.168.40.9:5000 192.168.40.8:5000"
    assert_eq 0 "$RC" "空格分隔多地址退出码"
    local j; j="$(cat "$DAEMON_JSON")"
    assert_contains '"192.168.40.9:5000"' "$j" "地址 1 写入"
    assert_contains '"192.168.40.8:5000"' "$j" "地址 2 写入"
    if grep -q '192.168.40.8:5000 192.168' "$DAEMON_JSON"; then
        assert_eq "无整串地址" "出现带空格整串" "地址不得以整串写入"
    else
        assert_eq "无整串地址" "无整串地址" "地址已拆分写入"
    fi
    local f1="$CONTAINERD_CERTS_DIR/192.168.40.9:5000/hosts.toml"
    local f2="$CONTAINERD_CERTS_DIR/192.168.40.8:5000/hosts.toml"
    assert_eq "存在" "$([ -f "$f1" ] && echo 存在 || echo 缺失)" "地址 1 hosts.toml"
    assert_eq "存在" "$([ -f "$f2" ] && echo 存在 || echo 缺失)" "地址 2 hosts.toml"
    # remove 一个私服地址：另一个私服保留
    run_fn main remove 192.168.40.9:5000
    assert_eq 0 "$RC" "remove 单地址退出码"
    j="$(cat "$DAEMON_JSON")"
    assert_contains '"192.168.40.8:5000"' "$j" "另一私服保留"
    if grep -q '192.168.40.9:5000' "$DAEMON_JSON"; then
        assert_eq "已移除" "仍存在" "指定私服应从 daemon.json 移除"
    else
        assert_eq "已移除" "已移除" "指定私服已从 daemon.json 移除"
    fi
    assert_eq "已删" "$([ -f "$f1" ] && echo 未删 || echo 已删)" "被移除地址的 hosts.toml"
    assert_eq "保留" "$([ -f "$f2" ] && echo 保留 || echo 缺失)" "另一地址的 hosts.toml"
    BACKUP_DIR="$save_bak"
}

t_mirror_sequence_replaces_but_keeps_private_addrs() {
    stub_client_apply
    CERTS_DIR="$CONTAINERD_CERTS_DIR"; CTRD_CONFIG="$CONTAINERD_CONFIG"
    DAEMON_JSON="$TMP_DIR/d_seq.json"
    local save_bak="$BACKUP_DIR"
    BACKUP_DIR="$TMP_DIR/bak_seq"
    local hosts="$CONTAINERD_CERTS_DIR/docker.io/hosts.toml"
    # 第一次：私服地址 + 公共加速器 mirror
    run_fn main 192.168.40.91:5000 --mirror https://docker.1ms.run
    assert_eq 0 "$RC" "第一次接入退出码"
    local j; j="$(cat "$DAEMON_JSON")"
    assert_contains '"https://docker.1ms.run"' "$j" "首次 mirror 写入"
    assert_contains '"192.168.40.91:5000"' "$j" "首次私服地址写入"
    assert_contains '[host."https://docker.1ms.run"]' "$(cat "$hosts")" "首次 docker.io hosts.toml"
    # 第二次：同一私服地址 + 内网缓存 mirror（5000 同时当 mirror）→ mirror 整份替换
    run_fn main 192.168.40.91:5000 --mirror 192.168.40.91:5000
    assert_eq 0 "$RC" "第二次接入退出码"
    j="$(cat "$DAEMON_JSON")"
    assert_contains '"http://192.168.40.91:5000"' "$j" "新 mirror 生效"
    if grep -q 'docker.1ms.run' "$DAEMON_JSON" || grep -q 'docker.1ms.run' "$hosts"; then
        assert_eq "旧 mirror 已替换" "旧 mirror 残留" "registry-mirrors / hosts.toml 应整份替换"
    else
        assert_eq "旧 mirror 已替换" "旧 mirror 已替换" "旧 mirror 已从两处移除"
    fi
    assert_contains '[host."http://192.168.40.91:5000"]' "$(cat "$hosts")" "新 docker.io hosts.toml"
    assert_contains '"192.168.40.91:5000"' "$j" "私服地址仍在"
    assert_eq "存在" "$([ -f "$CONTAINERD_CERTS_DIR/192.168.40.91:5000/hosts.toml" ] && echo 存在 || echo 缺失)" "私服 hosts.toml 保留"
    # 第三次：只配另一个私服地址（不带 --mirror）→ mirror 配置完全不动
    run_fn main 192.168.40.8:5000
    assert_eq 0 "$RC" "不带 mirror 的接入退出码"
    j="$(cat "$DAEMON_JSON")"
    assert_contains '"http://192.168.40.91:5000"' "$j" "mirror 保持不变"
    assert_contains '[host."http://192.168.40.91:5000"]' "$(cat "$hosts")" "docker.io hosts.toml 不变"
    assert_contains '"192.168.40.8:5000"' "$j" "新私服地址追加"
    assert_contains '"192.168.40.91:5000"' "$j" "旧私服地址保留"
    BACKUP_DIR="$save_bak"
}

t_remove_one_mirror_keeps_other() {
    stub_client_apply
    CERTS_DIR="$CONTAINERD_CERTS_DIR"; CTRD_CONFIG="$CONTAINERD_CONFIG"
    DAEMON_JSON="$TMP_DIR/d_rmm.json"
    local save_bak="$BACKUP_DIR"
    BACKUP_DIR="$TMP_DIR/bak_rmm"
    local hosts="$CONTAINERD_CERTS_DIR/docker.io/hosts.toml"
    run_fn main 192.168.40.9:5000 --mirror "192.168.40.9:5001 https://b.example"
    assert_eq 0 "$RC" "双 mirror 配置退出码"
    assert_contains '[host."http://192.168.40.9:5001"]' "$(cat "$hosts")" "mirror1 写入 hosts.toml"
    assert_contains '[host."https://b.example"]' "$(cat "$hosts")" "mirror2 写入 hosts.toml"
    # 只移除第一个 mirror：daemon.json 与 hosts.toml 都只删它，其余保留
    run_fn main remove --mirror 192.168.40.9:5001
    assert_eq 0 "$RC" "remove 单 mirror 退出码"
    local j; j="$(cat "$DAEMON_JSON")"
    if grep -q '192.168.40.9:5001' "$DAEMON_JSON" || grep -q '192.168.40.9:5001' "$hosts"; then
        assert_eq "mirror1 已移除" "mirror1 残留" "指定 mirror 应从两处移除"
    else
        assert_eq "mirror1 已移除" "mirror1 已移除" "指定 mirror 已从两处移除"
    fi
    assert_contains '"https://b.example"' "$j" "daemon.json 其余 mirror 保留"
    assert_contains '[host."https://b.example"]' "$(cat "$hosts")" "hosts.toml 其余 mirror 保留"
    assert_contains '"192.168.40.9:5000"' "$j" "私服地址不受影响"
    # 再移除最后一个 mirror：hosts.toml 清理，daemon.json 的 registry-mirrors 键删除
    run_fn main remove --mirror https://b.example
    assert_eq 0 "$RC" "remove 最后一个 mirror 退出码"
    if grep -q 'registry-mirrors' "$DAEMON_JSON"; then
        assert_eq "键已删" "键残留" "registry-mirrors 删空后应移除键"
    else
        assert_eq "键已删" "键已删" "registry-mirrors 键已移除"
    fi
    assert_eq "已清理" "$([ -f "$hosts" ] && echo 残留 || echo 已清理)" "无 mirror 时 docker.io hosts.toml 应删除"
    BACKUP_DIR="$save_bak"
}

# ---- 0.1 设计：--target 拆开 Docker / containerd 两个配置面 ----

t_target_docker_does_not_touch_containerd() {
    stub_client_apply
    CERTS_DIR="$TMP_DIR/tgt_docker/certs.d"; CTRD_CONFIG="$TMP_DIR/tgt_docker/config.toml"
    DAEMON_JSON="$TMP_DIR/d_tgt_docker.json"
    local save_bak="$BACKUP_DIR"; BACKUP_DIR="$TMP_DIR/bak_tgt_docker"
    mkdir -p "$(dirname "$CTRD_CONFIG")"
    printf 'config_path = "%s"\n' "$CERTS_DIR" > "$CTRD_CONFIG"
    run_fn main --target docker 192.168.40.9:5000 --mirror 192.168.40.9:5001
    assert_eq 0 "$RC" "--target docker 退出码"
    local j; j="$(cat "$DAEMON_JSON")"
    assert_contains '"192.168.40.9:5000"' "$j" "私服地址写进 daemon.json"
    assert_contains '"192.168.40.9:5001"' "$j" "HTTP mirror 的 host 补进 insecure-registries"
    assert_contains '"http://192.168.40.9:5001"' "$j" "mirror 写进 registry-mirrors"
    assert_eq "无" "$([ -d "$CERTS_DIR" ] && echo 有 || echo 无)" "containerd certs.d 不被创建"
    BACKUP_DIR="$save_bak"
}

t_target_containerd_does_not_touch_daemon_json() {
    stub_client_apply
    CERTS_DIR="$TMP_DIR/tgt_ctrd/certs.d"; CTRD_CONFIG="$TMP_DIR/tgt_ctrd/config.toml"
    mkdir -p "$(dirname "$CTRD_CONFIG")"
    printf 'config_path = "%s"\n' "$CERTS_DIR" > "$CTRD_CONFIG"
    DAEMON_JSON="$TMP_DIR/d_tgt_ctrd.json"
    run_fn main --target containerd 192.168.40.9:5000 --mirror https://docker.1ms.run
    assert_eq 0 "$RC" "--target containerd 退出码"
    assert_eq "不存在" "$([ -f "$DAEMON_JSON" ] && echo 存在 || echo 不存在)" "daemon.json 未被创建"
    assert_contains 'server = "http://192.168.40.9:5000"' "$(cat "$CERTS_DIR/192.168.40.9:5000/hosts.toml")" "私服 hosts.toml"
    assert_contains '[host."https://docker.1ms.run"]' "$(cat "$CERTS_DIR/docker.io/hosts.toml")" "docker.io mirror hosts.toml"
    # 公共加速器同时负责 registry.k8s.io 阿里云兜底映射
    local k8s="$CERTS_DIR/registry.k8s.io/hosts.toml"
    assert_contains 'server = "https://registry.k8s.io"' "$(cat "$k8s")" "registry.k8s.io server"
    assert_contains '[host."https://registry.aliyuncs.com/google_containers"]' "$(cat "$k8s")" "registry.k8s.io aliyun endpoint"
    # remove 同样只动 containerd 侧
    run_fn main --target containerd remove 192.168.40.9:5000 --mirror https://docker.1ms.run
    assert_eq 0 "$RC" "--target containerd remove 退出码"
    assert_eq "不存在" "$([ -f "$DAEMON_JSON" ] && echo 存在 || echo 不存在)" "remove 也不碰 daemon.json"
    assert_eq "已删" "$([ -f "$CERTS_DIR/192.168.40.9:5000/hosts.toml" ] && echo 未删 || echo 已删)" "私服 hosts.toml 已删"
    assert_eq "已删" "$([ -f "$CERTS_DIR/docker.io/hosts.toml" ] && echo 未删 || echo 已删)" "docker.io hosts.toml 已删"
}

t_https_private_skips_insecure() {
    stub_client_apply
    CERTS_DIR="$TMP_DIR/https_priv/certs.d"; CTRD_CONFIG="$TMP_DIR/https_priv/config.toml"
    mkdir -p "$(dirname "$CTRD_CONFIG")"
    printf 'config_path = "%s"\n' "$CERTS_DIR" > "$CTRD_CONFIG"
    DAEMON_JSON="$TMP_DIR/d_https_priv.json"
    run_fn main --https registry.internal:5000
    assert_eq 0 "$RC" "可信 HTTPS 私服退出码"
    assert_eq "不存在" "$([ -f "$DAEMON_JSON" ] && echo 存在 || echo 不存在)" "可信 HTTPS 不写 insecure-registries"
    assert_contains 'server = "https://registry.internal:5000"' "$(cat "$CERTS_DIR/registry.internal:5000/hosts.toml")" "containerd 写 https 端点"
}

t_self_signed_private_adds_insecure_and_skip_verify() {
    stub_client_apply
    CERTS_DIR="$TMP_DIR/selfsign/certs.d"; CTRD_CONFIG="$TMP_DIR/selfsign/config.toml"
    mkdir -p "$(dirname "$CTRD_CONFIG")"
    printf 'config_path = "%s"\n' "$CERTS_DIR" > "$CTRD_CONFIG"
    DAEMON_JSON="$TMP_DIR/d_selfsign.json"
    run_fn main --self-signed registry.internal:5000
    assert_eq 0 "$RC" "自签 HTTPS 私服退出码"
    assert_contains '"registry.internal:5000"' "$(cat "$DAEMON_JSON")" "自签 HTTPS 仍需 insecure-registries"
    local f="$CERTS_DIR/registry.internal:5000/hosts.toml"
    assert_contains 'server = "https://registry.internal:5000"' "$(cat "$f")" "自签 HTTPS 端点"
    assert_contains 'skip_verify = true' "$(cat "$f")" "containerd 跳过证书校验"
}

t_http_mirror_insecure_removed_with_mirror() {
    stub_client_apply
    CERTS_DIR="$TMP_DIR/http_mirror/certs.d"; CTRD_CONFIG="$TMP_DIR/http_mirror/config.toml"
    mkdir -p "$(dirname "$CTRD_CONFIG")"
    printf 'config_path = "%s"\n' "$CERTS_DIR" > "$CTRD_CONFIG"
    DAEMON_JSON="$TMP_DIR/d_http_mirror.json"
    run_fn main --target docker --mirror http://m1.internal:5001
    assert_eq 0 "$RC" "HTTP mirror 退出码"
    local j; j="$(cat "$DAEMON_JSON")"
    assert_contains '"m1.internal:5001"' "$j" "HTTP mirror 自动补 insecure"
    run_fn main --target docker remove --mirror http://m1.internal:5001
    assert_eq 0 "$RC" "移除 HTTP mirror 退出码"
    j="$(cat "$DAEMON_JSON")"
    if grep -q 'm1.internal:5001' "$DAEMON_JSON"; then
        assert_eq "已清空" "有残留" "移除 mirror 同时清掉自动补的 insecure 条目"
    else
        assert_eq "已清空" "已清空" "移除 mirror 同时清掉自动补的 insecure 条目"
    fi
}

t_k8s_registry_mapping_keeps_existing() {
    stub_client_apply
    CERTS_DIR="$TMP_DIR/k8s_map/certs.d"; CTRD_CONFIG="$TMP_DIR/k8s_map/config.toml"
    mkdir -p "$(dirname "$CTRD_CONFIG")" "$CERTS_DIR/registry.k8s.io"
    printf 'config_path = "%s"\n' "$CERTS_DIR" > "$CTRD_CONFIG"
    printf 'server = "https://custom.k8s.io"\n' > "$CERTS_DIR/registry.k8s.io/hosts.toml"
    DAEMON_JSON="$TMP_DIR/d_k8s_map.json"
    run_fn main --target containerd --mirror https://docker.1ms.run
    assert_eq 0 "$RC" "registry.k8s.io 已存在时退出码"
    assert_eq 'server = "https://custom.k8s.io"' "$(cat "$CERTS_DIR/registry.k8s.io/hosts.toml")" "已有映射不覆盖"
}

t_legacy_migration_marker_is_rewritten_and_removable() {
    stub_client_apply
    CERTS_DIR="$TMP_DIR/legacy_marker/certs.d"; CTRD_CONFIG="$TMP_DIR/legacy_marker/config.toml"
    DAEMON_JSON="$TMP_DIR/d_legacy_marker.json"
    local save_bak="$BACKUP_DIR"; BACKUP_DIR="$TMP_DIR/bak_legacy_marker"
    mkdir -p "$(dirname "$CTRD_CONFIG")" "$CERTS_DIR/docker.io" "$CERTS_DIR/192.168.40.9:5000"
    printf 'config_path = "%s"\n' "$CERTS_DIR" > "$CTRD_CONFIG"
    # 模拟旧版 containerd-config 迁移生成的 hosts.toml（旧标记）
    printf '# generated by setup script\nserver = "https://registry-1.docker.io"\n\n[host."https://old.example"]\n  capabilities = ["pull", "resolve"]\n' \
        > "$CERTS_DIR/docker.io/hosts.toml"
    printf '# generated by setup script\nserver = "http://192.168.40.9:5000"\n\n[host."http://192.168.40.9:5000"]\n  capabilities = ["pull", "resolve"]\n' \
        > "$CERTS_DIR/192.168.40.9:5000/hosts.toml"
    run_fn main --target containerd 192.168.40.9:5000 --mirror https://new.example
    assert_eq 0 "$RC" "迁移标记文件可被加速器卡重写"
    assert_contains '[host."https://new.example"]' "$(cat "$CERTS_DIR/docker.io/hosts.toml")" "旧迁移镜像列表被新 mirror 替换"
    if grep -q 'old.example' "$CERTS_DIR/docker.io/hosts.toml"; then
        assert_eq "旧 mirror 已替换" "旧 mirror 残留" "迁移生成的 docker.io hosts.toml 应被整份替换"
    else
        assert_eq "旧 mirror 已替换" "旧 mirror 已替换" "迁移生成的 docker.io hosts.toml 应被整份替换"
    fi
    run_fn main --target containerd remove 192.168.40.9:5000 --mirror https://new.example
    assert_eq 0 "$RC" "迁移生成的 hosts.toml 可被 remove"
    assert_eq "已删" "$([ -f "$CERTS_DIR/192.168.40.9:5000/hosts.toml" ] && echo 未删 || echo 已删)" "迁移生成的私服 hosts.toml 可清理"
    assert_eq "已删" "$([ -f "$CERTS_DIR/docker.io/hosts.toml" ] && echo 未删 || echo 已删)" "迁移生成的 docker.io hosts.toml 可清理"
    BACKUP_DIR="$save_bak"
}

t_target_invalid_dies() {
    stub_client_apply
    DAEMON_JSON="$TMP_DIR/d_badtarget.json"
    run_fn main --target dockerfile 192.168.40.9:5000
    assert_eq 1 "$RC" "非法 --target 退出码"
    assert_contains "--target 只接受" "$OUT" "非法 target 报错"
}

finish
