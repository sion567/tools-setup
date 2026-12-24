#!/usr/bin/env bats
# ============================================================
# sync-images.sh 的单元测试 —— 不碰系统、不联网：skopeo/docker/curl/ssh/apt-get 全走桩。
# 重点：skopeo copy 命令拼装（--tls-verify=false / docker-daemon / docker:// 目标）、
#       --namespace 前缀与非法值拒绝、镜像来源（参数拆分/images.txt/--all/远端列表）、
#       跳过规则、--pull-missing 仓到仓直拷、skopeo 自动安装编排、pull 的 ssh save|load 流。
# 注意：被测脚本在 source 时捕获 RUN_DIR="$(pwd)"，先 cd 进临时工作目录。
# ============================================================

source "$BATS_TEST_DIRNAME/bats-helper.sh"
mkdir -p "$TMP_DIR/work" && cd "$TMP_DIR/work" || exit 1
bats_load_script sync-images.sh

DOCKER_LOG="$TMP_DIR/docker.log"
SKOPEO_LOG="$TMP_DIR/skopeo.log"
SSH_LOG="$TMP_DIR/ssh.log"
APT_LOG="$TMP_DIR/apt.log"

# docker 桩：$1=inspect 失败的镜像名子串（空=全成功）
# 覆盖子命令: info / image inspect / images --format（读 $TMP_DIR/docker_fake_images）/ load
write_docker_stub() {
    cat > "$STUB_DIR/docker" <<EOF
#!/bin/bash
echo "docker \$*" >> "\${TMP_DIR}/docker.log"
INSPECT_FAIL="$1"
case "\$1" in
  info) exit 0 ;;
  image)
    if [ -n "\$INSPECT_FAIL" ]; then
      case "\$3" in *\$INSPECT_FAIL*) exit 1 ;; esac
    fi
    exit 0 ;;
  images) [ -f "\${TMP_DIR}/docker_fake_images" ] && cat "\${TMP_DIR}/docker_fake_images"; exit 0 ;;
  load) cat >/dev/null; echo "Loaded image: fake"; exit \${DOCKER_LOAD_RC:-0} ;;
  version) [ "\${DOCKER_VERSION_FAIL:-0}" = "1" ] && exit 1
    printf '%s' "\${DOCKER_API_FAKE:-1.51}" ;;
esac
exit 0
EOF
    chmod +x "$STUB_DIR/docker"
}

# skopeo 桩：只记命令行，退出码走 SKOPEO_RC
write_skopeo_stub() {
    cat > "$STUB_DIR/skopeo" <<'EOF'
#!/bin/bash
echo "skopeo $* DOCKER_API_VERSION=${DOCKER_API_VERSION:-}" >> "${TMP_DIR}/skopeo.log"
exit "${SKOPEO_RC:-0}"
EOF
    chmod +x "$STUB_DIR/skopeo"
}

# ssh 桩：true=连通性检查（SSH_TRUE_RC）；docker images=远端列表（$TMP_DIR/ssh_fake_list）；
#        docker save=流式输出假 tar
write_ssh_stub() {
    cat > "$STUB_DIR/ssh" <<'EOF'
#!/bin/bash
echo "ssh $*" >> "${TMP_DIR}/ssh.log"
case "$*" in
  *" docker save"*) echo "fake-tar"; exit "${SSH_SAVE_RC:-0}" ;;
  *" docker images"*) [ -f "${TMP_DIR}/ssh_fake_list" ] && cat "${TMP_DIR}/ssh_fake_list"; exit 0 ;;
  *) exit "${SSH_TRUE_RC:-0}" ;;
esac
EOF
    chmod +x "$STUB_DIR/ssh"
}

stub_curl() { # $1=退出码
    printf '#!/bin/bash\nexit %s\n' "${1:-0}" > "$STUB_DIR/curl"
    chmod +x "$STUB_DIR/curl"
}

# apt-get 桩：记日志并"装出"一个可用的 skopeo 桩（模拟安装成功）
write_apt_stub() {
    cat > "$STUB_DIR/apt-get" <<'EOF'
#!/bin/bash
echo "apt-get $*" >> "${TMP_DIR}/apt.log"
cat > "${TMP_DIR}/stubs/skopeo" <<'EOS'
#!/bin/bash
echo "skopeo $*" >> "${TMP_DIR}/skopeo.log"
exit 0
EOS
chmod +x "${TMP_DIR}/stubs/skopeo"
exit 0
EOF
    chmod +x "$STUB_DIR/apt-get"
}

# apt-get 桩（安装失败版）：只记日志，exit 1
write_apt_fail_stub() {
    cat > "$STUB_DIR/apt-get" <<'EOF'
#!/bin/bash
echo "apt-get $*" >> "${TMP_DIR}/apt.log"
exit 1
EOF
    chmod +x "$STUB_DIR/apt-get"
}

write_images_txt() { # stdin = 清单内容
    cat > "$TMP_DIR/work/images.txt"
}

# 桩日志跨用例累积，断言前先清空，避免被上一个用例的命令污染
reset_logs() {
    : > "$SKOPEO_LOG"; : > "$DOCKER_LOG"; : > "$SSH_LOG"; : > "$APT_LOG"
}

@test "t_version_and_usage" {
    run_fn main --help
    assert_eq 0 "$RC" "--help 退出码"
    assert_contains "用法" "$OUT" "--help 打印用法"
    run_fn main --version
    assert_eq 0 "$RC" "--version 退出码"
    assert_contains "sync-images.sh v" "$OUT" "--version 输出版本"
    run_fn main badcmd
    assert_eq 1 "$RC" "未知子命令退出码"
    assert_contains "未知子命令" "$OUT" "未知子命令报错"
    assert_contains "用法" "$OUT" "未知子命令同时打印用法"
}

@test "t_push_requires_addr" {
    run_fn main push
    assert_eq 1 "$RC" "缺私服地址退出码"
    assert_contains "缺少私服地址" "$OUT" "缺私服地址报错"
}

@test "t_push_uses_skopeo" {
    write_docker_stub ""
    stub_curl 0
    write_skopeo_stub
    reset_logs
    write_images_txt <<'EOF'
redis:7-alpine
EOF
    run_fn main push 10.0.0.1:5000
    assert_eq 0 "$RC" "清单直推退出码"
    assert_contains "成功 1 / 失败 0 / 跳过 0" "$OUT" "计数"
    local log; log="$(cat "$SKOPEO_LOG")"
    assert_contains "--tls-verify=false" "$log" "内网私服免 insecure 配置的参数"
    assert_contains "docker-daemon:redis:7-alpine docker://10.0.0.1:5000/redis:7-alpine" "$log" "docker-daemon 源 + 私服目标"
    assert_contains "docker image inspect redis:7-alpine" "$(cat "$DOCKER_LOG")" "先查本机有没有"
}

@test "t_push_args_whitespace_split" {
    write_docker_stub ""
    stub_curl 0
    write_skopeo_stub
    reset_logs
    rm -f "$TMP_DIR/work/images.txt"
    # GUI 模板把多镜像 shell_quote 成单个参数——脚本侧要拆开
    run_fn main push 10.0.0.1:5000 'redis:7-a postgres:15-a'
    assert_eq 0 "$RC" "单参数多镜像退出码"
    assert_contains "成功 2 / 失败 0 / 跳过 0" "$OUT" "两个镜像都被拆出"
    local log; log="$(cat "$SKOPEO_LOG")"
    assert_contains "docker-daemon:redis:7-a docker://10.0.0.1:5000/redis:7-a" "$log" "redis 已推"
    assert_contains "docker-daemon:postgres:15-a docker://10.0.0.1:5000/postgres:15-a" "$log" "postgres 已推"
}

@test "t_push_skip_rules" {
    write_docker_stub ""
    stub_curl 0
    write_skopeo_stub
    reset_logs
    write_images_txt <<'EOF'
registry:2
notag
<none>:<none>
busybox:1.36
redis:7-alpine
EOF
    SKIP='busybox:1.36' run_fn main push 10.0.0.1:5000
    assert_eq 0 "$RC" "跳过规则退出码"
    assert_contains "成功 1 / 失败 0 / 跳过 4" "$OUT" "计数（registry:2/notag/dangling/SKIP 各跳 1）"
    local log; log="$(cat "$SKOPEO_LOG")"
    assert_contains "docker-daemon:redis:7-alpine" "$log" "只有 redis 入推"
    case "$log" in
        *busybox*|*"registry:2"*|notag*)
            echo "  FAIL [$BATS_TEST_DESCRIPTION] 被跳镜像不应出现在 skopeo 日志" >&2
            return 1 ;;
    esac
}

@test "t_push_all_lists_via_docker_images" {
    write_docker_stub ""
    stub_curl 0
    write_skopeo_stub
    reset_logs
    rm -f "$TMP_DIR/work/images.txt"
    printf 'redis:7\nregistry:3.1.4\n<none>:<none>\npostgres:15\n' > "$TMP_DIR/docker_fake_images"
    run_fn main push 10.0.0.1:5000 --all
    assert_eq 0 "$RC" "--all 全量退出码"
    assert_contains "成功 3 / 失败 0 / 跳过 1" "$OUT" "计数（dangling 跳过）"
    local log; log="$(cat "$SKOPEO_LOG")"
    assert_contains "docker-daemon:redis:7 docker://10.0.0.1:5000/redis:7" "$log" "redis 已推"
    assert_contains "docker-daemon:postgres:15 docker://10.0.0.1:5000/postgres:15" "$log" "postgres 已推"
    assert_contains "docker images --format" "$(cat "$DOCKER_LOG")" "全量来源是 docker images"
}

@test "t_push_namespace" {
    stub_curl 0
    # 非法值：大写/空格直接拒绝（在 ensure_skopeo 之前就挡掉）
    run_fn main push 10.0.0.1:5000 redis:7 --namespace GroupA
    assert_eq 1 "$RC" "非法命名空间退出码"
    assert_contains "命名空间不合法" "$OUT" "非法命名空间报错"
    write_docker_stub ""
    write_skopeo_stub
    reset_logs
    run_fn main push 10.0.0.1:5000 redis:7 --namespace group-a
    assert_eq 0 "$RC" "合法命名空间退出码"
    assert_contains "docker-daemon:redis:7 docker://10.0.0.1:5000/group-a/redis:7" "$(cat "$SKOPEO_LOG")" "前缀落进目标引用"
    NAMESPACE=env-ns run_fn main push 10.0.0.1:5000 redis:7
    assert_eq 0 "$RC" "NAMESPACE 环境变量退出码"
    assert_contains "docker://10.0.0.1:5000/env-ns/redis:7" "$(cat "$SKOPEO_LOG")" "NAMESPACE env 等价 --namespace"
}

@test "t_push_missing_fails_without_flag" {
    write_docker_stub "missing"     # missing:1 本机没有
    stub_curl 0
    write_skopeo_stub
    reset_logs
    run_fn main push 10.0.0.1:5000 'missing:1 redis:7'
    assert_eq 1 "$RC" "有缺失且未开补拉时退出码非 0"
    assert_contains "本机没有该镜像" "$OUT" "本地缺失提示"
    assert_contains "成功 1 / 失败 1 / 跳过 0" "$OUT" "计数"
    local log; log="$(cat "$SKOPEO_LOG")"
    case "$log" in
        *docker.io*)
            echo "  FAIL [$BATS_TEST_DESCRIPTION] 未加 --pull-missing 不应碰 docker.io" >&2
            return 1 ;;
    esac
}

@test "t_push_missing_direct_copy_with_flag" {
    write_docker_stub "missing"
    stub_curl 0
    write_skopeo_stub
    reset_logs
    run_fn main push 10.0.0.1:5000 'missing:1 redis:7' --pull-missing
    assert_eq 0 "$RC" "--pull-missing 退出码"
    assert_contains "成功 2 / 失败 0 / 跳过 0" "$OUT" "缺失已补齐"
    assert_contains "docker://docker.io/missing:1 docker://10.0.0.1:5000/missing:1" "$(cat "$SKOPEO_LOG")" "仓到仓直拷，不落本机"
    # PULL_MISSING=1 环境变量等价
    PULL_MISSING=1 run_fn main push 10.0.0.1:5000 'missing:1'
    assert_eq 0 "$RC" "PULL_MISSING env 退出码"
    assert_contains "docker://docker.io/missing:1" "$(cat "$SKOPEO_LOG")" "env 开关等价"
}

@test "t_pull_missing_uses_env_file_proxy" {
    # skopeo 的 HTTP 请求走它自己的进程环境（客户端出网，不吃任何 daemon 配置）：
    # 会话没有代理变量（GUI 旧会话快照，apply 之后不刷新）时，公网补拉必须从
    # /etc/environment 现读注入
    write_docker_stub "missing"
    stub_curl 0
    printf 'http_proxy="http://puser:secret@192.168.40.198:8888"\nhttps_proxy="http://puser:secret@192.168.40.198:8888"\n' \
        > "$TMP_DIR/environment"
    stub skopeo <<'EOF'
#!/usr/bin/env bash
echo "skopeo $* https_proxy=[${https_proxy:-none}]" >> "${TMP_DIR}/skopeo.log"
exit 0
EOF
    reset_logs
    ENV_PROXY_FILE="$TMP_DIR/environment" PULL_MISSING=1 \
        run_fn main push 10.0.0.1:5000 'missing:1'
    assert_eq 0 "$RC" "文件代理注入后补拉成功"
    assert_contains "公网补拉走 /etc/environment 里的代理" "$OUT" "提示代理来源"
    assert_contains "https_proxy=[http://puser:secret@192.168.40.198:8888]" "$(cat "$SKOPEO_LOG")" \
        "skopeo 收到注入的代理（引号已剥）"

    # 无代理文件：保持直连原路径，不注入
    rm -f "$TMP_DIR/environment"
    write_docker_stub "missing"
    reset_logs
    ENV_PROXY_FILE="$TMP_DIR/environment" PULL_MISSING=1 \
        run_fn main push 10.0.0.1:5000 'missing:1'
    assert_eq 0 "$RC" "无文件代理时按原路径补拉"
    assert_contains "https_proxy=[none]" "$(cat "$SKOPEO_LOG")" "skopeo 未被注入代理"
}

@test "t_skopeo_missing_triggers_install_and_hint" {
    # 模拟"只有 apt-get、没有 skopeo"的机器：假 command 表把 skopeo 判成不存在
    FAKE_CMDS="docker curl apt-get"
    FAKE_ONLY="zzz"
    write_docker_stub ""
    stub_curl 0
    write_apt_stub
    reset_logs
    write_images_txt <<'EOF'
redis:7-alpine
EOF
    run_fn main push 10.0.0.1:5000
    FAKE_CMDS=""
    FAKE_ONLY=""
    assert_contains "apt-get install -y skopeo" "$(cat "$APT_LOG")" "先尝试自动安装"
    # 假 command 表里 skopeo 始终"不存在"，走的是安装失败后的兜底提示分支
    assert_eq 1 "$RC" "兜底提示分支退出码"
    assert_contains "手工安装" "$OUT" "给出手工安装指引"
}

@test "t_skopeo_install_fail_aborts" {
# 假 command -v 查询表，模拟机器缺 skopeo
# shellcheck disable=SC2034
    FAKE_CMDS="docker curl apt-get"
# 假 command -v 查询表，模拟机器缺 skopeo
# shellcheck disable=SC2034
    FAKE_ONLY="zzz"
    write_docker_stub ""
    stub_curl 0
    write_apt_fail_stub
    reset_logs
    write_images_txt <<'EOF'
redis:7-alpine
EOF
    run_fn main push 10.0.0.1:5000
    assert_eq 1 "$RC" "安装失败退出码"
    assert_contains "手工安装" "$OUT" "安装失败给出手工指引"
    assert_contains "apt-get install -y skopeo" "$(cat "$APT_LOG")" "确实尝试过安装"
}

@test "t_pull_ssh_save_load_push" {
    write_docker_stub ""
    stub_curl 0
    write_skopeo_stub
    write_ssh_stub
    reset_logs
    run_fn main pull root@10.0.0.21 redis:7
    assert_eq 0 "$RC" "反向收集退出码"
    assert_contains "成功 1 / 失败 0 / 跳过 0" "$OUT" "计数"
    local log; log="$(cat "$SSH_LOG")"
    assert_contains " true" "$log" "先做免密连通性检查"
    assert_contains "docker save 'redis:7'" "$log" "远端只跑 docker save"
    assert_contains "docker-daemon:redis:7 docker://127.0.0.1:5000/redis:7" "$(cat "$SKOPEO_LOG")" "回本机后推入默认私服"
    assert_contains "Loaded image" "$OUT" "docker load 结果回显"
}

@test "t_pull_namespace" {
    write_docker_stub ""
    stub_curl 0
    write_skopeo_stub
    write_ssh_stub
    reset_logs
    REGISTRY_ADDR=10.9.8.7:5000 run_fn main pull root@10.0.0.21 redis:7 --namespace group-a
    assert_eq 0 "$RC" "REGISTRY_ADDR+命名空间退出码"
    assert_contains "docker-daemon:redis:7 docker://10.9.8.7:5000/group-a/redis:7" "$(cat "$SKOPEO_LOG")" "目标私服与前缀同时生效"
}

@test "t_pull_remote_list_filters" {
    write_docker_stub ""
    stub_curl 0
    write_skopeo_stub
    write_ssh_stub
    reset_logs
    printf 'redis:7\nregistry:3\n<none>:<none>\n' > "$TMP_DIR/ssh_fake_list"
    run_fn main pull root@10.0.0.21
    assert_eq 0 "$RC" "远端全量收集退出码"
    assert_contains "成功 1 / 失败 0 / 跳过 2" "$OUT" "计数（registry:3 与 dangling 跳过）"
    assert_contains "docker images --format" "$(cat "$SSH_LOG")" "远端列表命令"
    assert_contains "docker-daemon:redis:7 docker://127.0.0.1:5000/redis:7" "$(cat "$SKOPEO_LOG")" "只有 redis 入库"
}

@test "t_pull_ssh_unreachable" {
    write_docker_stub ""
    stub_curl 0
    write_skopeo_stub
    write_ssh_stub
    export SSH_TRUE_RC=255
    run_fn main pull root@10.0.0.21 redis:7
    unset SSH_TRUE_RC
    assert_eq 1 "$RC" "免密不通退出码"
    assert_contains "ssh-copy-id" "$OUT" "给出免密配置指引"
}

# push 前探出 daemon API 版本并导出（Docker 28+ 最低 1.44，老 skopeo 固定发 1.41 会被拒）
@test "t_push_exports_daemon_api_version" {
    write_docker_stub ""
    stub_curl 0
    write_skopeo_stub
    reset_logs
    run_fn main push 192.168.40.9:5000 nginx:1.25
    assert_eq 0 "$RC" "push 退出码"
    assert_contains "DOCKER_API_VERSION=1.51" "$(cat "$SKOPEO_LOG")" "skopeo 收到导出的 API 版本"
    assert_contains "docker-daemon 传输使用 API 1.51" "$OUT" "协商提示"
    # daemon 不回 API 版本时不误伤：只是警告，继续走
    export DOCKER_VERSION_FAIL=1
    run_fn main push 192.168.40.9:5000 redis:7
    assert_eq 0 "$RC" "读不到 API 版本仍继续"
    assert_contains "未能读取 daemon API 版本" "$OUT" "降级警告"
    unset DOCKER_VERSION_FAIL
}
