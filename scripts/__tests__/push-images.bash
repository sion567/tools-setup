#!/usr/bin/env bash
# ============================================================
# push-images.sh 单元测试 —— 不碰系统、不联网：docker/curl 全走桩。
# 重点：images.txt 解析（注释/空行/行内注释/CRLF/registry:2 与无 tag 跳过）、
#       GUI 单参数多镜像的空白拆分、push 失败的汇总与退出码、--help 前置。
# 注意：被测脚本在 source 时捕获 RUN_DIR="$(pwd)"，先 cd 进临时工作目录。
# ============================================================
source "$(dirname "$0")/lib.sh"

mkdir -p "$TMP_DIR/work" && cd "$TMP_DIR/work"
load_script push-images.sh

DOCKER_LOG="$TMP_DIR/docker.log"

# docker 桩：$1=push 失败的镜像名子串 $2=inspect 失败的镜像名子串（空=全成功）
write_docker_stub() {
    {
        echo '#!/bin/bash'
        echo 'echo "docker $*" >> "${TMP_DIR}/docker.log"'
        echo 'case "$1" in'
        echo '  info) exit 0;;'
        if [ -n "$2" ]; then
            echo '  image) case "$3" in *'"$2"'*) exit 1;; esac; exit 0;;'
        else
            echo '  image) exit 0;;'
        fi
        echo '  tag) exit 0;;'
        echo '  images) [ -f "${TMP_DIR}/docker_fake_images" ] && cat "${TMP_DIR}/docker_fake_images"; exit 0;;'
        if [ -n "$1" ]; then
            echo '  push) case "$2" in *'"$1"'*) echo "Error response from daemon: server gave HTTP response to HTTPS client" >&2; exit 1;; esac; exit 0;;'
        else
            echo '  push) exit 0;;'
        fi
        echo 'esac'
        echo 'exit 0'
    } > "$STUB_DIR/docker"
    chmod +x "$STUB_DIR/docker"
}

stub_curl() { # $1=退出码
    {
        echo '#!/bin/bash'
        echo "exit $1"
    } > "$STUB_DIR/curl"
    chmod +x "$STUB_DIR/curl"
}

write_images_txt() { # stdin = 清单内容
    cat > "$TMP_DIR/work/images.txt"
}

t_help_and_version_first() {
    write_docker_stub "" ""
    run_fn main --help
    assert_eq 0 "$RC" "--help 退出码"
    assert_contains "用法" "$OUT" "--help 打印用法"
    run_fn main --version
    assert_contains "push-images.sh v" "$OUT" "--version 输出"
}

t_no_docker_aborts() {
    FAKE_ONLY="zzz"
    run_fn main 10.0.0.1:5000 redis:7
    FAKE_ONLY=""
    assert_eq 1 "$RC" "无 docker 退出码"
    assert_contains "docker 不可用" "$OUT" "无 docker 报错"
}

t_push_from_images_txt() {
    write_docker_stub "" ""
    stub_curl 0
    write_images_txt <<'EOF'
# 注释行
redis:7-alpine
postgres:15-alpine   # 行内注释
registry:2
notag

nginx:1.25-alpine
EOF
    run_fn main 10.0.0.1:5000
    assert_eq 0 "$RC" "清单推送退出码"
    assert_contains "成功 3 / 失败 0 / 跳过 2" "$OUT" "计数（registry:2 与 notag 跳过）"
    local log; log="$(cat "$DOCKER_LOG")"
    assert_contains "docker push 10.0.0.1:5000/redis:7-alpine" "$log" "redis 已推"
    assert_contains "docker push 10.0.0.1:5000/postgres:15-alpine" "$log" "postgres 行内注释已剥"
    assert_contains "docker push 10.0.0.1:5000/nginx:1.25-alpine" "$log" "空行后条目已推"
    case "$log" in
        *registry:2*) assert_eq "未推 registry:2" "推了 registry:2" "私服自身不应入清单" ;;
        *) assert_eq "未推 registry:2" "未推 registry:2" "私服自身跳过" ;;
    esac
}

t_push_crlf_list() {
    write_docker_stub "" ""
    stub_curl 0
    printf 'redis:7-alpine\r\n\r\npostgres:15-alpine\r\n' > "$TMP_DIR/work/images.txt"
    run_fn main 10.0.0.1:5000
    assert_eq 0 "$RC" "CRLF 清单退出码"
    assert_contains "成功 2 / 失败 0 / 跳过 0" "$OUT" "CRLF 行尾被剥掉"
}

t_push_args_whitespace_split() {
    write_docker_stub "" ""
    stub_curl 0
    rm -f "$TMP_DIR/work/images.txt"
    # GUI 模板把多镜像 shell_quote 成单个参数——脚本侧要拆开
    run_fn main 10.0.0.1:5000 'redis:7-a postgres:15-a'
    assert_eq 0 "$RC" "单参数多镜像退出码"
    assert_contains "成功 2 / 失败 0 / 跳过 0" "$OUT" "两个镜像都被拆出"
    local log; log="$(cat "$DOCKER_LOG")"
    assert_contains "docker push 10.0.0.1:5000/redis:7-a" "$log" "redis 已推"
    assert_contains "docker push 10.0.0.1:5000/postgres:15-a" "$log" "postgres 已推"
}

t_push_failures_aggregated() {
    # failme 推送失败；missing 本机没有（inspect 失败）；redis 正常
    write_docker_stub "failme" "missing:1"
    stub_curl 0
    run_fn main 10.0.0.1:5000 'failme:1 missing:1 redis:7'
    assert_eq 1 "$RC" "有失败时退出码非 0"
    assert_contains "成功 1 / 失败 2 / 跳过 0" "$OUT" "失败计数"
    assert_contains "本机没有该镜像" "$OUT" "本地缺失提示"
    assert_contains "docker login 10.0.0.1:5000" "$OUT" "认证失败提示"
}

t_registry_unreachable_warns_but_continues() {
    write_docker_stub "" ""
    stub_curl 1
    run_fn main 10.0.0.9:5000 redis:7
    assert_eq 0 "$RC" "私服不可达不阻断"
    assert_contains "暂不可达" "$OUT" "不可达警告"
}

# ---- --all 全量模式（v1.2.0：来源优先级 镜像参数 > --all > images.txt）----

t_push_all_flag() {
    write_docker_stub "" ""
    stub_curl 0
    : > "$DOCKER_LOG"
    # 无 images.txt、无镜像参数，仅 --all：推 docker images 全量
    printf 'app/web:1.0
app/api:2.0
' > "$TMP_DIR/docker_fake_images"
    run_fn main 10.0.0.1:5000 --all
    assert_eq 0 "$RC" "--all 退出码"
    assert_contains "成功 2 / 失败 0 / 跳过 0" "$OUT" "全量两台都推"
    local log; log="$(cat "$DOCKER_LOG")"
    assert_contains "docker push 10.0.0.1:5000/app/web:1.0" "$log" "web 已推"
    assert_contains "docker push 10.0.0.1:5000/app/api:2.0" "$log" "api 已推"
}

t_push_images_beats_all() {
    write_docker_stub "" ""
    stub_curl 0
    : > "$DOCKER_LOG"
    # 镜像参数与 --all 同时给出：按参数推送（--all 忽略）
    printf 'app/web:1.0
app/api:2.0
' > "$TMP_DIR/docker_fake_images"
    run_fn main 10.0.0.1:5000 --all redis:7
    assert_eq 0 "$RC" "参数优先退出码"
    assert_contains "成功 1 / 失败 0 / 跳过 0" "$OUT" "只推参数镜像"
    assert_contains "按参数推送" "$OUT" "--all 同传提示"
    local log; log="$(cat "$DOCKER_LOG")"
    case "$log" in
        *app/web:1.0*) assert_eq "未推全量" "推了全量" "参数优先于 --all" ;;
        *) assert_eq "未推全量" "未推全量" "参数优先于 --all" ;;
    esac
}

# push 失败识别 http 私服未加 insecure-registries 的特征报错并给出解法
t_push_https_hint() {
    # failme 的 push 失败且带 HTTPS 特征报错；redis 正常成功
    write_docker_stub "failme" ""
    stub_curl 0
    : > "$DOCKER_LOG"
    run_fn main 10.0.0.1:5000 failme:1 redis:7
    assert_eq 1 "$RC" "失败退出码"
    assert_contains "HTTP/HTTPS 不匹配" "$OUT" "特征报错识别"
    assert_contains "insecure-registries" "$OUT" "解法提示"
    assert_contains "setup-registry-client.sh 10.0.0.1:5000 --restart" "$OUT" "给出接入命令"
    # 正常成功的用例不应出现误报（前面 redis:7 成功；本用例日志含特征串但无失败时不触发——单测里失败场景已覆盖）
}

# 私服别名标签：跳过不重复推（否则叠成非法 addr/addr/名字）；成功后清理本机别名
t_push_skips_and_cleans_aliases() {
    write_docker_stub "" ""
    stub_curl 0
    : > "$DOCKER_LOG"
    # 本机同时存在原名与上一轮 push 留下的别名标签（同一镜像 ID 两个名字）
    printf 'apache/kafka:4.4.0
192.168.40.9:5000/apache/kafka:4.4.0
' > "$TMP_DIR/docker_fake_images"
    run_fn main 192.168.40.9:5000 --all
    assert_eq 0 "$RC" "含别名场景退出码"
    assert_contains "成功 1 / 失败 0 / 跳过 1" "$OUT" "别名计为跳过"
    assert_contains "跳过（私服别名标签，原名镜像另在列表）" "$OUT" "别名跳过提示"
    local log; log="$(cat "$DOCKER_LOG")"
    assert_contains "docker push 192.168.40.9:5000/apache/kafka:4.4.0" "$log" "原名正常推"
    case "$log" in
        *"5000/192.168.40.9:5000/"*) assert_eq "无双重前缀" "出现双重前缀" "不得推 addr/addr/名字" ;;
        *) assert_eq "无双重前缀" "无双重前缀" "别名不重复推" ;;
    esac
    assert_contains "docker rmi 192.168.40.9:5000/apache/kafka:4.4.0" "$log" "成功后清理本机别名"
}

finish
