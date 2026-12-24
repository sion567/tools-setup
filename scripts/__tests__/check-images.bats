#!/usr/bin/env bats
# ============================================================
# check-images.sh 的单元测试 —— 不碰系统、不联网：docker 全走桩。
# 重点：环境检查、经典 overlay2 直接跳过、无 tag 镜像提示、健康判定、
#       可疑镜像退出码 2 + CSV 明细、阈值参数、docker images 失败。
# 注意：被测脚本在 source 时捕获 RUN_DIR="$(pwd)"，先 cd 进临时工作目录。
# ============================================================

source "$BATS_TEST_DIRNAME/bats-helper.sh"
mkdir -p "$TMP_DIR/work" && cd "$TMP_DIR/work" || exit 1
bats_load_script check-images.sh

run_main() { # 还原无 -e 的运行环境（Bats 默认开了 errexit）
    local rc=0
    OUT=$( ( set +e +u +o pipefail; "$@" ) 2>"$TMP_DIR/stderr" ) || rc=$?
    RC=$rc
# run_main 捕获的 stderr（由各用例按需读取）
# shellcheck disable=SC2034
    ERR=$(cat "$TMP_DIR/stderr")
    return 0
}

write_docker_stub() {
    cat > "$STUB_DIR/docker" <<'EOF'
#!/bin/bash
echo "docker $*" >> "$TMP_DIR/docker.log"
case "$1" in
  info) exit "$(cat "$TMP_DIR/info_rc" 2>/dev/null || echo 0)" ;;
  images)
    rc="$(cat "$TMP_DIR/images_rc" 2>/dev/null || echo 0)"
    [ "$rc" = 0 ] && cat "$TMP_DIR/docker_table"
    exit "$rc" ;;
esac
exit 0
EOF
    chmod +x "$STUB_DIR/docker"
    printf '0' > "$TMP_DIR/info_rc"
    printf '0' > "$TMP_DIR/images_rc"
}

report_file() {
    ls "$TMP_DIR/work"/image-health-*.csv 2>/dev/null | head -1
}

@test "t_no_docker_aborts" {
    FAKE_ONLY=1 FAKE_CMDS="" run_main main
    assert_eq 1 "$RC" "无 docker 退出码"
    assert_contains "docker 未安装" "$OUT" "无 docker 报错"
}

@test "t_docker_daemon_down_aborts" {
    write_docker_stub
    printf '1' > "$TMP_DIR/info_rc"
    run_main main
    assert_eq 1 "$RC" "daemon 不可用退出码"
    assert_contains "docker daemon 不可用" "$OUT" "daemon 报错"
}

@test "t_classic_overlay2_skips_without_report" {
    write_docker_stub
    cat > "$TMP_DIR/docker_table" <<'EOF'
REPOSITORY   TAG       IMAGE ID   CREATED   SIZE
redis        7         abc123     1 day     100MB
EOF
    run_main main
    assert_eq 0 "$RC" "非 containerd image store 退出码"
    assert_contains "不是 containerd image store" "$OUT" "跳过提示"
    assert_eq "" "$(report_file)" "不应生成报告文件"
}

@test "t_docker_images_failure_aborts" {
    write_docker_stub
    printf '1' > "$TMP_DIR/images_rc"
    run_main main
    assert_eq 1 "$RC" "docker images 失败退出码"
    assert_contains "docker images 执行失败" "$OUT" "失败提示"
}

@test "t_no_tagged_images_warns" {
    write_docker_stub
    cat > "$TMP_DIR/docker_table" <<'EOF'
REPOSITORY   IMAGE ID     DISK USAGE   CONTENT SIZE
EOF
    run_main main
    assert_eq 0 "$RC" "无带 tag 镜像退出码"
    assert_contains "本机没有带 tag 镜像" "$OUT" "无镜像提示"
}

@test "t_all_healthy" {
    write_docker_stub
    cat > "$TMP_DIR/docker_table" <<'EOF'
REPOSITORY   IMAGE ID   DISK USAGE   CONTENT SIZE
redis:7      abc123     150MB        120MB
nginx:1.25   def456     60MB         50MB
EOF
    run_main main
    assert_eq 0 "$RC" "全部健康退出码"
    assert_contains "全部 2 个镜像 CONTENT 正常" "$OUT" "健康汇总"
    local rep
    rep="$(report_file)"
    assert_contains "镜像,DISK USAGE,CONTENT SIZE,结论" "$(cat "$rep")" "报告有表头"
    if grep -q "缺blob" "$rep"; then
        echo "  FAIL [$BATS_TEST_DESCRIPTION] 健康场景不应写可疑行" >&2
        return 1
    fi
}

@test "t_suspect_detected_exit_2" {
    write_docker_stub
    cat > "$TMP_DIR/docker_table" <<'EOF'
REPOSITORY   IMAGE ID   DISK USAGE   CONTENT SIZE
redis:7      abc123     150MB        120MB
bad/image:1  def456     500MB        1.2MB
EOF
    run_main main
    assert_eq 2 "$RC" "发现可疑退出码 2"
    assert_contains "发现 1 / 2 个镜像 blob 缺失" "$OUT" "可疑计数"
    assert_contains "缺blob: bad/image:1" "$OUT" "可疑镜像输出"
    assert_contains "skopeo" "$OUT" "处置建议"
    local rep
    rep="$(report_file)"
    assert_contains "bad/image:1,500MB,1.2MB,缺blob-save必坏" "$(cat "$rep")" "报告含可疑明细"
    if grep -q "redis:7" "$rep"; then
        echo "  FAIL [$BATS_TEST_DESCRIPTION] 健康镜像不应写进可疑报告" >&2
        return 1
    fi
}

@test "t_threshold_argument" {
    write_docker_stub
    cat > "$TMP_DIR/docker_table" <<'EOF'
REPOSITORY   IMAGE ID   DISK USAGE   CONTENT SIZE
mid/image:1  abc123     100MB        30MB
EOF
    run_main main 50
    assert_eq 2 "$RC" "阈值 50% 判可疑"
    assert_contains "CONTENT < DISK*50%" "$OUT" "阈值提示"
    assert_contains "发现 1 / 1 个镜像 blob 缺失" "$OUT" "可疑计数"
}
