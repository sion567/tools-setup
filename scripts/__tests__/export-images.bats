#!/usr/bin/env bats
# ============================================================
# export-images.sh 的单元测试 —— 不碰系统、不联网：docker 全走桩。
# 重点：--version/--help/无参用法、images.txt 缺失与 docker 缺失中止、
#       导出成功产物（逐镜像 tar/CSV/checksum/full-export 包）与 checksum 自洽、
#       CRLF 清单、离线不 pull 记 FAILED、ALLOW_PULL 补拉成败、
#       save 输出偏小（缺 layer）判失败删坏包、WITH_MERGED 合并包、check 模式校验。
# 注意：被测脚本在 source 时捕获 RUN_DIR="$(pwd)"，先 cd 进临时工作目录；
#       脚本本身不带 set -e，run_main 在子 shell 里还原真实运行环境。
# ============================================================

source "$BATS_TEST_DIRNAME/bats-helper.sh"
mkdir -p "$TMP_DIR/work" && cd "$TMP_DIR/work" || exit 1
bats_load_script export-images.sh

DOCKER_LOG="$TMP_DIR/docker.log"

run_main() {
    local rc=0
    OUT=$( ( set +e +u +o pipefail; "$@" ) 2>"$TMP_DIR/stderr" ) || rc=$?
    RC=$rc
# run_main 捕获的 stderr（由各用例按需读取）
# shellcheck disable=SC2034
    ERR=$(cat "$TMP_DIR/stderr")
    return 0
}

has_glob() { # $1=pattern
    compgen -G "$1" >/dev/null
}

write_docker_stub() {
    cat > "$STUB_DIR/docker" <<'EOF'
#!/bin/bash
echo "docker $*" >> "$TMP_DIR/docker.log"
case "$1" in
  image)
    case "$2" in
      inspect)
        if [ -f "$TMP_DIR/docker_missing" ] && grep -qxF "$3" "$TMP_DIR/docker_missing"; then
          exit 1
        fi
        exit 0 ;;
    esac ;;
  pull)
    exit "$(cat "$TMP_DIR/pull_rc" 2>/dev/null || echo 0)" ;;
  inspect)
    case "$*" in
      *RepoDigests*) echo "redis@sha256:abc" ;;
      *Architecture*) echo "amd64" ;;
      *Size*) cat "$TMP_DIR/img_size" 2>/dev/null || echo 1000 ;;
    esac
    exit 0 ;;
  save)
    shift; img="$1"; shift
    out=""
    while [ $# -gt 0 ]; do
      case "$1" in
        -o) out="$2"; shift 2 ;;
        *) shift ;;
      esac
    done
    bytes="$(cat "$TMP_DIR/save_bytes" 2>/dev/null || echo 2000)"
    head -c "$bytes" /dev/zero > "$out"
    exit 0 ;;
esac
exit 0
EOF
    chmod +x "$STUB_DIR/docker"
}

@test "t_version_help_and_usage" {
    run_main main --version
    assert_eq 0 "$RC" "--version 退出码"
    assert_contains "export-images.sh v" "$OUT" "--version 输出新脚本名"

    run_main main --help
    assert_eq 0 "$RC" "--help 退出码"
    assert_contains "用法:" "$OUT" "--help 打印用法"
    assert_contains "导出:" "$OUT" "--help 列出导出模式"

    run_main main
    assert_eq 1 "$RC" "无参数退出码"
    assert_contains "用法:" "$OUT" "无参数打印用法"
    assert_contains "订单组" "$OUT" "无参数举例"
}

@test "t_missing_images_list_aborts" {
    write_docker_stub
    run_main main grp
    assert_eq 1 "$RC" "缺 images.txt 退出码"
    assert_contains "找不到 images.txt" "$OUT" "缺清单提示"
}

@test "t_no_docker_aborts" {
    write_docker_stub
    printf 'redis:7\n' > "$TMP_DIR/work/images.txt"
    FAKE_ONLY=1 FAKE_CMDS="" run_main main grp
    assert_eq 1 "$RC" "无 docker 退出码"
    assert_contains "docker 未安装" "$OUT" "无 docker 报错"
}

@test "t_export_happy_path_and_checksum" {
    write_docker_stub
    cat > "$TMP_DIR/work/images.txt" <<'EOF'
# 注释行
redis:7
nginx:1.25
EOF
    run_main main grp
    assert_eq 0 "$RC" "导出退出码"
    assert_contains "总计:     2" "$OUT" "总数"
    assert_contains "成功:     2" "$OUT" "成功数"
    assert_contains "失败:     0" "$OUT" "失败数"
    assert_contains "合并包/分片未生成" "$OUT" "默认不生成合并包"

    if ! has_glob "$TMP_DIR/work/grp-full-export-*.tar"; then
        echo "  FAIL [$BATS_TEST_DESCRIPTION] 应生成 full-export 包" >&2
        return 1
    fi
    assert_eq 2 "$(ls "$TMP_DIR/work/grp-exported"/[12]-*.tar 2>/dev/null | wc -l | tr -d ' ')" "逐镜像 tar 2 个"
    local csv
    csv="$(compgen -G "$TMP_DIR/work/grp-images-*.csv" | head -1)"
    assert_contains ",redis:7,redis:7,redis@sha256:abc,amd64,1-redis_7.tar," "$(cat "$csv")" "CSV 记录 redis digest/架构/文件名"
    assert_contains ",nginx:1.25,nginx:1.25,redis@sha256:abc,amd64,2-nginx_1.25.tar," "$(cat "$csv")" "CSV 记录 nginx"
    assert_eq 2 "$(grep -c ',OK,' "$csv")" "CSV 两行 OK"

    local cs rc=0
    cs="$(basename "$(compgen -G "$TMP_DIR/work/grp-checksum-*.txt" | head -1)")"
    ( cd "$TMP_DIR/work" && sha256sum -c "$cs" ) >/dev/null 2>&1 || rc=$?
    assert_eq 0 "$rc" "checksum 文件可校验通过"
}

@test "t_export_crlf_images_list" {
    write_docker_stub
    printf 'redis:7\r\n' > "$TMP_DIR/work/images.txt"
    run_main main grp
    assert_eq 0 "$RC" "CRLF 清单退出码"
    local csv
    csv="$(compgen -G "$TMP_DIR/work/grp-images-*.csv" | head -1)"
    assert_contains "1,grp,redis:7,redis:7," "$(cat "$csv")" "镜像名去掉行尾 CR"
    if grep -q $'\r' "$csv"; then
        echo "  FAIL [$BATS_TEST_DESCRIPTION] CSV 不应含 CR" >&2
        return 1
    fi
}

@test "t_missing_image_offline_records_failed" {
    write_docker_stub
    printf 'gone:1\nredis:7\n' > "$TMP_DIR/work/images.txt"
    printf 'gone:1\n' > "$TMP_DIR/docker_missing"
    : > "$DOCKER_LOG"
    run_main main grp
    assert_eq 0 "$RC" "离线失败不改变退出码（保持既有约定）"
    assert_contains "失败:     1" "$OUT" "失败计数"
    assert_contains "离线模式不 pull" "$OUT" "离线模式提示"
    local csv
    csv="$(compgen -G "$TMP_DIR/work/grp-images-*.csv" | head -1)"
    assert_contains ",FAILED,本地无镜像（离线模式未pull）" "$(cat "$csv")" "CSV 记 FAILED 备注"
    local log
    log="$(cat "$DOCKER_LOG")"
    case "$log" in
        *"docker pull"*) echo "  FAIL [$BATS_TEST_DESCRIPTION] 默认离线模式不应 pull" >&2; return 1 ;;
    esac
    assert_contains "1,grp,gone:1" "$(cat "$csv")" "缺失项仍占序号"
}

@test "t_allow_pull_failure_and_success" {
    write_docker_stub
    printf 'gone:1\n' > "$TMP_DIR/work/images.txt"
    printf 'gone:1\n' > "$TMP_DIR/docker_missing"
    printf '1' > "$TMP_DIR/pull_rc"
    ALLOW_PULL=1 run_main main grp
    assert_contains "pull 也失败" "$OUT" "补拉失败提示"
    local csv
    csv="$(compgen -G "$TMP_DIR/work/grp-images-*.csv" | head -1)"
    assert_contains ",FAILED,本地无镜像且拉取失败" "$(cat "$csv")" "补拉失败备注"
    assert_contains "docker pull gone:1" "$(cat "$DOCKER_LOG")" "已尝试 pull"

    rm -rf "$TMP_DIR/work/grp-exported" "$TMP_DIR/work"/grp-*.csv \
        "$TMP_DIR/work"/grp-*.txt "$TMP_DIR/work"/grp-*.log \
        "$TMP_DIR/work"/grp-*.tar 2>/dev/null || true
    printf '0' > "$TMP_DIR/pull_rc"
    ALLOW_PULL=1 run_main main grp
    assert_contains "本地缺失，已 pull 补齐" "$OUT" "补拉成功提示"
    csv="$(compgen -G "$TMP_DIR/work/grp-images-*.csv" | head -1)"
    assert_contains ",OK," "$(cat "$csv")" "补拉后导出成功"
}

@test "t_tiny_save_rejected_as_missing_layer" {
    write_docker_stub
    printf 'redis:7\n' > "$TMP_DIR/work/images.txt"
    printf '100000' > "$TMP_DIR/img_size"
    printf '100' > "$TMP_DIR/save_bytes"
    run_main main grp
    assert_eq 0 "$RC" "缺 layer 判定退出码"
    assert_contains "疑似 docker save 缺 layer" "$OUT" "缺 layer 报错"
    local csv
    csv="$(compgen -G "$TMP_DIR/work/grp-images-*.csv" | head -1)"
    assert_contains ",FAILED,save输出异常偏小疑似缺layer" "$(cat "$csv")" "CSV 记 FAILED"
    if has_glob "$TMP_DIR/work/grp-exported/*.tar"; then
        echo "  FAIL [$BATS_TEST_DESCRIPTION] 坏 tar 应删除" >&2
        return 1
    fi
    if has_glob "$TMP_DIR/work/grp-full-export-*.tar"; then
        echo "  FAIL [$BATS_TEST_DESCRIPTION] 无成功镜像不应打 full-export 包" >&2
        return 1
    fi
    assert_contains "跳过 full-export 打包" "$OUT" "跳过打包提示"
}

@test "t_with_merged_generates_merged_tar" {
    write_docker_stub
    cat > "$STUB_DIR/zstd" <<'EOF'
#!/bin/bash
exit 1
EOF
    chmod +x "$STUB_DIR/zstd"
    printf 'redis:7\n' > "$TMP_DIR/work/images.txt"
    WITH_MERGED=1 run_main main grp
    assert_eq 0 "$RC" "合并包导出退出码"
    if ! has_glob "$TMP_DIR/work/grp-images-*.tar"; then
        echo "  FAIL [$BATS_TEST_DESCRIPTION] WITH_MERGED=1 应生成合并包" >&2
        return 1
    fi
    assert_contains "合并完成" "$OUT" "合并完成提示"
    assert_contains "压缩失败，保留未压缩 tar" "$OUT" "zstd 失败保留原 tar"
}

@test "t_check_valid_checksum" {
    mkdir -p "$TMP_DIR/work/grp-exported"
    printf 'payload\n' > "$TMP_DIR/work/grp-exported/1-redis_7.tar"
    local h
    h="$(sha256sum "$TMP_DIR/work/grp-exported/1-redis_7.tar" | awk '{print $1}')"
    printf '%s  grp-exported/1-redis_7.tar\n' "$h" > "$TMP_DIR/work/grp-checksum-20261224.txt"
    run_main main check grp
    assert_eq 0 "$RC" "校验通过退出码"
    assert_contains "所有文件校验通过" "$OUT" "通过提示"
    assert_contains "通过:       1" "$OUT" "通过计数"
    local sum
    sum="$(compgen -G "$TMP_DIR/work/check-summary-*.csv" | head -1)"
    assert_contains "grp-exported/1-redis_7.tar,OK," "$(cat "$sum")" "汇总 CSV 记 OK"
}

@test "t_check_failed_checksum" {
    mkdir -p "$TMP_DIR/work/bad-exported"
    printf 'payload\n' > "$TMP_DIR/work/bad-exported/1-x.tar"
    printf '0000000000000000000000000000000000000000000000000000000000000000  bad-exported/1-x.tar\n' \
        > "$TMP_DIR/work/bad-checksum-20261224.txt"
    run_main main check bad
    assert_eq 0 "$RC" "校验失败退出码（保持既有约定）"
    assert_contains "有文件校验失败" "$OUT" "失败提示"
    assert_contains "失败:       1" "$OUT" "失败计数"
    local sum
    sum="$(compgen -G "$TMP_DIR/work/check-summary-*.csv" | head -1)"
    assert_contains ",FAILED," "$(cat "$sum")" "汇总 CSV 记 FAILED"
}

@test "t_check_missing_group_and_no_checksum_abort" {
    run_main main check nosuch
    assert_eq 1 "$RC" "找不到组退出码"
    assert_contains "找不到组 'nosuch' 的目录" "$OUT" "找不到组提示"

    run_main main check
    assert_eq 1 "$RC" "无 checksum 文件退出码"
    assert_contains "未找到任何 checksum 文件" "$OUT" "无 checksum 提示"
}
