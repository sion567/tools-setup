#!/usr/bin/env bats
# setup-registry.sh 的单元测试 —— 不碰系统、不联网：docker/curl 全走桩。
# 重点：子命令分派与报错、docker run 参数拼装（端口/数据目录/上游）、
#       remove 的容器清理与数据保留提示、连通性自检的退出码。

source "$BATS_TEST_DIRNAME/bats-helper.sh"
# 数据目录指到临时区：断言不依赖真实 /data，脚本在 source 时读取这些默认值
REGISTRY_DATA_DIR="$TMP_DIR/data/registry"
CACHE_DATA_DIR="$TMP_DIR/data/cache"
mkdir -p "$REGISTRY_DATA_DIR" "$CACHE_DATA_DIR"
bats_load_script setup-registry.sh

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

@test "t_version_and_usage" {
    run_fn main --version
    assert_eq 0 "$RC" "--version 退出码"
    assert_contains "setup-registry.sh v" "$OUT" "版本输出"
    run_fn main badcmd
    assert_eq 1 "$RC" "未知子命令退出码"
    assert_contains "未知子命令" "$OUT" "未知子命令报错"
    assert_contains "用法" "$OUT" "未知子命令打印用法"
}

@test "t_remove_requires_instance" {
    write_docker_stub 0 0 0 ""
    run_fn main remove
    assert_eq 1 "$RC" "remove 缺实例名退出码"
    assert_contains "host|cache|harbor" "$OUT" "remove 提示可选实例"
    run_fn main remove foo
    assert_eq 1 "$RC" "remove 未知实例退出码"
    assert_contains "未知实例" "$OUT" "remove 未知实例报错"
}

@test "t_remove_host_keeps_data" {
    write_docker_stub 0 0 0 "registry"
    run_fn main remove host
    assert_eq 0 "$RC" "remove host 退出码"
    assert_contains "docker rm -f registry" "$(cat "$DOCKER_LOG")" "删除了容器"
    assert_contains "数据目录保留" "$OUT" "数据目录保留提示"
}

@test "t_deploy_host_needs_docker" {
    # FAKE_ONLY 让 command -v docker 假装找不到（不受开发机真装 docker 影响）
    FAKE_ONLY="zzz" run_fn main host
    assert_eq 1 "$RC" "无 docker 退出码"
    assert_contains "docker" "$OUT" "无 docker 报错"
}

@test "t_deploy_host_ok" {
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

@test "t_deploy_host_run_fail" {
    write_docker_stub 0 1 0 ""
    stub_curl_200
    run_fn main host
    assert_eq 1 "$RC" "容器启动失败退出码"
    assert_contains "启动失败" "$OUT" "启动失败报错"
}

@test "t_deploy_cache_ok" {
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

@test "t_deploy_cache_proxy_inherited" {
    write_docker_stub 0 0 0 ""
    stub_curl_200
    # cache 进程拉上游需要代理：显式 REG_CACHE_PROXY 优先（也可继承当前 shell 代理变量）
    REG_CACHE_PROXY=http://192.168.40.198:8888 run_fn main cache 6002
    assert_eq 0 "$RC" "带代理部署 cache 退出码"
    assert_contains "-e HTTPS_PROXY=http://192.168.40.198:8888" "$(cat "$DOCKER_LOG")" "代理 env 注入 cache 容器"
    assert_contains "-e NO_PROXY=localhost,127.0.0.1,::1" "$(cat "$DOCKER_LOG")" "NO_PROXY 豁免本机"
}

@test "t_deploy_harbor_checks" {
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

@test "t_test_cmd_reachable" {
    stub_curl_200
    run_fn main test 10.0.0.9:5000
    assert_eq 0 "$RC" "test 可达退出码"
    assert_contains "/v2/ 正常" "$OUT" "test 可达提示"
}

@test "t_test_cmd_unreachable" {
    stub curl <<'EOF'
#!/bin/bash
exit 1
EOF
    run_fn main test 10.0.0.9:5000
    assert_eq 1 "$RC" "test 不可达退出码"
    assert_contains "无响应" "$OUT" "test 不可达报错"
}

# ---- harbor 部署：SC2155 拆分后的 gen_random 失败传播与安装目录 cd 兜底 ----

stub_harbor_env() { # $1=openssl_rc
    mkdir -p "$TMP_DIR/work" && cd "$TMP_DIR/work" || exit 1
    write_docker_stub 0 0 0 ""
    : > "harbor-offline-installer-test.tgz"
    stub tar <<'EOF'
#!/bin/bash
mkdir -p harbor-installer/harbor
printf '#!/bin/bash\necho "install.sh ran" >> "${TMP_DIR}/harbor-install.log"\nexit 0\n' \
    > harbor-installer/harbor/install.sh
chmod +x harbor-installer/harbor/install.sh
exit 0
EOF
    stub openssl <<EOF
#!/bin/bash
echo "generated-random-hex"
exit $1
EOF
    FAKE_ONLY=1
    FAKE_CMDS="docker openssl"
}

@test "t_deploy_harbor_success_writes_config_and_returns" {
    stub_harbor_env 0
    rm -f "$TMP_DIR/harbor-install.log"
    run_fn main harbor
    assert_eq 0 "$RC" "harbor 部署退出码"
    local cfg="$TMP_DIR/work/harbor-installer/harbor/harbor.yml"
    assert_contains "harbor_admin_password: generated-random-hex" "$(cat "$cfg")" "随机 admin 密码写进配置"
    assert_contains "password: generated-random-hex" "$(cat "$cfg")" "随机 db 密码写进配置"
    assert_contains "install.sh ran" "$(cat "$TMP_DIR/harbor-install.log")" "进入安装目录后调用了 install.sh"
    assert_contains "Harbor 安装完成" "$OUT" "完成提示"
}

@test "t_deploy_harbor_gen_random_failure_aborts" {
    stub_harbor_env 1
    # run_fn 的命令替换默认禁用 errexit；用真实 bash -c 验证 SC2155 拆分后的失败传播
    export FAKE_ONLY FAKE_CMDS
    local rc=0
    bash -c 'set -Eeuo pipefail; source "$1"; main harbor' _ "$SCRIPTS_DIR/setup-registry.sh" \
        >"$TMP_DIR/harbor.out" 2>"$TMP_DIR/harbor.err" || rc=$?
    assert_eq 1 "$rc" "gen_random 失败时 set -e 中止（不再被 local 掩盖）"
    [ ! -f "$TMP_DIR/work/harbor-installer/harbor/harbor.yml" ] || {
        echo "  FAIL [$BATS_TEST_DESCRIPTION] 不应写出空密码配置" >&2
        return 1
    }
}
