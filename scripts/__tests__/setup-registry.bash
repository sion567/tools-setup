#!/usr/bin/env bash
# ============================================================
# setup-registry.sh 单元测试 —— 不碰系统、不联网：docker/curl 全走桩。
# 重点：子命令分派与报错、docker run 参数拼装（端口/数据目录/上游）、
#       remove 的容器清理与数据保留提示、连通性自检的退出码。
# ============================================================
source "$(dirname "$0")/lib.sh"

# 数据目录指到临时区：断言不依赖真实 /data，脚本在 source 时读取这些默认值
REGISTRY_DATA_DIR="$TMP_DIR/data/registry"
CACHE_DATA_DIR="$TMP_DIR/data/cache"
mkdir -p "$REGISTRY_DATA_DIR" "$CACHE_DATA_DIR"
load_script docker_bakcup_scripts/setup-registry.sh

DOCKER_LOG="$TMP_DIR/docker.log"

# 参数化 docker 桩：按用例需要重写；ps_names 用逗号分隔容器名
write_docker_stub() { # $1=inspect_rc $2=run_rc $3=compose_version_rc $4=ps输出容器名(逗号分隔)
    {
        echo '#!/bin/bash'
        echo 'echo "docker $*" >> "${TMP_DIR}/docker.log"'
        echo 'case "$1 $2" in'
        echo "  \"image inspect\") exit $1;;"
        echo '  "ps -a") IFS=,; for n in '"$4"'; do [ -n "$n" ] && echo "$n"; done; exit 0;;'
        echo "  \"compose version\") exit $3;;"
        echo "  \"run -d\") echo cid123; exit $2;;"
        echo '  "info") exit 0;;'
        echo '  "rm -f") exit 0;;'
        echo '  "pull") exit 0;;'
        echo 'esac'
        echo 'exit 0'
    } > "$STUB_DIR/docker"
    chmod +x "$STUB_DIR/docker"
}

stub_curl_200() {
    stub curl <<'EOF'
#!/bin/bash
echo "curl $*" >> "${TMP_DIR}/curl.log"
printf '200'
EOF
}

t_version_and_usage() {
    run_fn main --version
    assert_eq 0 "$RC" "--version 退出码"
    assert_contains "setup-registry.sh v" "$OUT" "版本输出"
    run_fn main badcmd
    assert_eq 1 "$RC" "未知子命令退出码"
    assert_contains "未知子命令" "$OUT" "未知子命令报错"
    assert_contains "用法" "$OUT" "未知子命令打印用法"
}

t_remove_requires_instance() {
    write_docker_stub 0 0 0 ""
    run_fn main remove
    assert_eq 1 "$RC" "remove 缺实例名退出码"
    assert_contains "host|cache|harbor" "$OUT" "remove 提示可选实例"
    run_fn main remove foo
    assert_eq 1 "$RC" "remove 未知实例退出码"
    assert_contains "未知实例" "$OUT" "remove 未知实例报错"
}

t_remove_host_keeps_data() {
    write_docker_stub 0 0 0 "registry"
    run_fn main remove host
    assert_eq 0 "$RC" "remove host 退出码"
    assert_contains "docker rm -f registry" "$(cat "$DOCKER_LOG")" "删除了容器"
    assert_contains "数据目录保留" "$OUT" "数据目录保留提示"
}

t_deploy_host_needs_docker() {
    # FAKE_ONLY 让 command -v docker 假装找不到（不受开发机真装 docker 影响）
    FAKE_ONLY="zzz"
    run_fn main host
    FAKE_ONLY=""
    assert_eq 1 "$RC" "无 docker 退出码"
    assert_contains "docker" "$OUT" "无 docker 报错"
}

t_deploy_host_ok() {
    write_docker_stub 0 0 0 ""
    stub_curl_200
    run_fn main host 6000
    assert_eq 0 "$RC" "host 部署退出码"
    assert_contains "私服已就绪" "$OUT" "就绪提示"
    local log; log="$(cat "$DOCKER_LOG")"
    assert_contains "run -d --restart=always -p 6000:5000" "$log" "端口映射"
    assert_contains "$REGISTRY_DATA_DIR:/var/lib/registry" "$log" "数据目录挂载"
    assert_contains "-e REGISTRY_STORAGE_DELETE_ENABLED=true" "$log" "DELETE 开关（删 tag 必需）"
    assert_contains "--name registry registry:3.1.4" "$log" "默认镜像版本"
    assert_contains "setup-registry-client.sh" "$OUT" "客户端接入提示"
    # 探活 curl 必须显式绕开代理：机器配了 http_proxy 时 localhost 也可能被劫持成 502
    assert_contains "--noproxy" "$(cat "$TMP_DIR/curl.log")" "探活 curl 绕开代理"
}

t_deploy_host_run_fail() {
    write_docker_stub 0 1 0 ""
    stub_curl_200
    run_fn main host
    assert_eq 1 "$RC" "容器启动失败退出码"
    assert_contains "启动失败" "$OUT" "启动失败报错"
}

t_deploy_cache_ok() {
    write_docker_stub 0 0 0 ""
    stub_curl_200
    run_fn main cache 6001
    assert_eq 0 "$RC" "cache 部署退出码"
    assert_contains "缓存实例已就绪" "$OUT" "缓存就绪提示"
    local log; log="$(cat "$DOCKER_LOG")"
    assert_contains "REGISTRY_PROXY_REMOTEURL=https://docker.1ms.run" "$log" "代理上游默认值"
    assert_contains "$CACHE_DATA_DIR:/var/lib/registry" "$log" "缓存数据目录挂载"
    assert_contains "--name registry-cache registry:3.1.4" "$log" "缓存默认镜像版本"
    assert_contains "registry-mirrors" "$OUT" "客户端 mirrors 提示"
}

t_deploy_cache_proxy_inherited() {
    write_docker_stub 0 0 0 ""
    stub_curl_200
    # cache 进程拉上游需要代理：显式 REG_CACHE_PROXY 优先（也可继承当前 shell 代理变量）
    REG_CACHE_PROXY=http://192.168.40.198:8888 run_fn main cache 6002
    assert_eq 0 "$RC" "带代理部署 cache 退出码"
    assert_contains "-e HTTPS_PROXY=http://192.168.40.198:8888" "$(cat "$DOCKER_LOG")" "代理 env 注入 cache 容器"
    assert_contains "-e NO_PROXY=localhost,127.0.0.1,::1" "$(cat "$DOCKER_LOG")" "NO_PROXY 豁免本机"
}

t_deploy_harbor_checks() {
    # compose 插件缺失
    write_docker_stub 0 0 1 ""
    run_fn main harbor
    assert_eq 1 "$RC" "缺 compose 插件退出码"
    assert_contains "docker compose" "$OUT" "缺 compose 插件报错"
    # compose 可用但没找到离线安装包
    write_docker_stub 0 0 0 ""
    run_fn main harbor
    assert_eq 1 "$RC" "缺安装包退出码"
    assert_contains "harbor-offline-installer" "$OUT" "缺安装包报错"
}

t_test_cmd_reachable() {
    stub_curl_200
    run_fn main test 10.0.0.9:5000
    assert_eq 0 "$RC" "test 可达退出码"
    assert_contains "/v2/ 正常" "$OUT" "test 可达提示"
}

t_test_cmd_unreachable() {
    stub curl <<'EOF'
#!/bin/bash
exit 1
EOF
    run_fn main test 10.0.0.9:5000
    assert_eq 1 "$RC" "test 不可达退出码"
    assert_contains "无响应" "$OUT" "test 不可达报错"
}

finish
