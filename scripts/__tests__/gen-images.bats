#!/usr/bin/env bats
# ============================================================
# gen-images.sh 的单元测试 —— 不碰系统、不联网：docker/kubectl/compose 全走桩。
# 重点：docker 可用性判定、dangling 排除与去重排序、compose/k8s 声明缺失提示、
#       本地空清单不误报失败（v2.1.0 回归）、已存在清单先备份、自定义输出路径。
# 注意：这些旧脚本本身不带 set -e，run_main 在子 shell 里还原真实运行环境。
# ============================================================

source "$BATS_TEST_DIRNAME/bats-helper.sh"
bats_load_script gen-images.sh

DOCKER_LOG="$TMP_DIR/docker.log"

run_main() { # 还原无 -e 的运行环境（Bats 默认开了 errexit）
    local rc=0
    OUT=$( ( set +e; "$@" ) 2>"$TMP_DIR/stderr" ) || rc=$?
    RC=$rc
# run_main 捕获的 stderr（由各用例按需读取）
# shellcheck disable=SC2034
    ERR=$(cat "$TMP_DIR/stderr")
    return 0
}

reset_work() {
    rm -rf "$TMP_DIR/work"
    mkdir -p "$TMP_DIR/work"
    cd "$TMP_DIR/work" || exit 1
    : > "$DOCKER_LOG"
    rm -f "$TMP_DIR/docker_fake_images" "$TMP_DIR/dangling.txt" \
        "$TMP_DIR/missing_images" "$TMP_DIR/compose_config.out"
}

write_docker_stub() {
    local info_rc="${1:-0}"
    cat > "$STUB_DIR/docker" <<EOF
#!/bin/bash
echo "docker \$*" >> "\$TMP_DIR/docker.log"
case "\$1" in
  info) exit $info_rc ;;
  images)
    case "\$*" in
      *dangling*)
        [ -f "\$TMP_DIR/dangling.txt" ] && cat "\$TMP_DIR/dangling.txt"
        exit 0 ;;
      *)
        [ -f "\$TMP_DIR/docker_fake_images" ] && cat "\$TMP_DIR/docker_fake_images"
        exit 0 ;;
    esac ;;
  image)
    if [ -f "\$TMP_DIR/missing_images" ] && grep -qxF "\$3" "\$TMP_DIR/missing_images"; then
      exit 1
    fi
    exit 0 ;;
  compose)
    if [ -f "\$TMP_DIR/compose_config.out" ]; then cat "\$TMP_DIR/compose_config.out"; exit 0; fi
    exit 1 ;;
esac
exit 0
EOF
    chmod +x "$STUB_DIR/docker"
    cat > "$STUB_DIR/docker-compose" <<'EOF'
#!/bin/bash
echo "docker-compose $*" >> "$TMP_DIR/docker.log"
if [ -f "$TMP_DIR/compose_config.out" ]; then cat "$TMP_DIR/compose_config.out"; exit 0; fi
exit 1
EOF
    chmod +x "$STUB_DIR/docker-compose"
}

write_kubectl_stub() {
    cat > "$STUB_DIR/kubectl" <<'EOF'
#!/bin/bash
case "$1" in
  cluster-info) exit 0 ;;
  get) echo "k8s/app:1"; exit 0 ;;
esac
exit 0
EOF
    chmod +x "$STUB_DIR/kubectl"
}

@test "t_no_docker_aborts" {
    reset_work
    FAKE_ONLY=1 FAKE_CMDS="" run_main main
    assert_eq 1 "$RC" "无 docker 退出码"
    assert_contains "未找到 docker 命令" "$OUT" "无 docker 报错"
}

@test "t_docker_daemon_unavailable_aborts" {
    reset_work
    write_docker_stub 1
    FAKE_ONLY=1 FAKE_CMDS="docker" run_main main
    assert_eq 1 "$RC" "daemon 不可用退出码"
    assert_contains "docker daemon 不可用" "$OUT" "daemon 报错"
    if [ -e "$TMP_DIR/work/images.txt" ]; then
        echo "  FAIL [$BATS_TEST_DESCRIPTION] 失败时不应生成清单" >&2
        return 1
    fi
}

@test "t_generates_sorted_unique_tagged_list" {
    reset_work
    write_docker_stub 0
    printf 'redis:7\nnginx:1.25\nredis:7\n<none>:<none>\napp/web:<none>\n' > "$TMP_DIR/docker_fake_images"
    printf 'sha256:dangling\n' > "$TMP_DIR/dangling.txt"
    FAKE_ONLY=1 FAKE_CMDS="docker" run_main main
    assert_eq 0 "$RC" "生成退出码"
    assert_contains "可备份 2 个" "$OUT" "tagged 计数"
    assert_contains "另有 dangling 1 个未纳入" "$OUT" "dangling 提示"
    assert_contains "已生成 images.txt" "$OUT" "完成提示"
    if [ ! -f "$TMP_DIR/work/images.txt" ]; then
        echo "  FAIL [$BATS_TEST_DESCRIPTION] 应生成默认输出 images.txt" >&2
        return 1
    fi
    local body
    body="$(grep -v '^#' "$TMP_DIR/work/images.txt" | sed '/^$/d')"
    assert_eq "$(printf 'nginx:1.25\nredis:7')" "$body" "清单去重排序且排除 dangling"
    assert_contains "另有 1 个无 tag 的悬空" "$(cat "$TMP_DIR/work/images.txt")" "dangling 注释"
}

@test "t_empty_local_images_not_reported_as_failure" {
    reset_work
    write_docker_stub 0
    : > "$TMP_DIR/docker_fake_images"
    FAKE_ONLY=1 FAKE_CMDS="docker" run_main main
    assert_eq 0 "$RC" "空清单退出码"
    assert_contains "本地没有可备份的带 tag 镜像" "$OUT" "空清单提示"
    case "$OUT" in
        *"执行失败"*) echo "  FAIL [$BATS_TEST_DESCRIPTION] 空结果不得误报执行失败" >&2; return 1 ;;
    esac
    assert_contains "共 0 个" "$(cat "$TMP_DIR/work/images.txt")" "清单仍生成且计数为 0"
}

@test "t_existing_output_backed_up" {
    reset_work
    write_docker_stub 0
    printf 'old:1\n' > "$TMP_DIR/docker_fake_images"
    printf 'legacy-line\n' > "$TMP_DIR/work/images.txt"
    FAKE_ONLY=1 FAKE_CMDS="docker" run_main main
    assert_eq 0 "$RC" "覆盖已有清单退出码"
    assert_contains "已备份到" "$OUT" "备份提示"
    local bak
    bak="$(ls "$TMP_DIR/work"/images.txt.bak.* 2>/dev/null | head -1)"
    assert_contains "legacy-line" "$(cat "$bak")" "备份内容为旧清单"
    assert_contains "old:1" "$(cat "$TMP_DIR/work/images.txt")" "新清单已写入"
}

@test "t_compose_declared_missing_listed" {
    reset_work
    write_docker_stub 0
    printf 'nginx:1.25\n' > "$TMP_DIR/docker_fake_images"
    printf 'missing/app:1.0\n' > "$TMP_DIR/missing_images"
    mkdir -p "$TMP_DIR/work"
    cat > "$TMP_DIR/work/docker-compose.yml" <<'EOF'
services:
  web:
    image: nginx:1.25
  job:
    image: "missing/app:1.0"  # 注释
EOF
    FAKE_ONLY=1 FAKE_CMDS="docker" run_main main
    assert_eq 0 "$RC" "compose 扫描退出码"
    assert_contains "compose 声明已扫描" "$OUT" "compose 扫描提示"
    assert_contains "本机缺失 1 个" "$OUT" "缺失计数"
    assert_contains "声明了但本机缺失" "$(cat "$TMP_DIR/work/images.txt")" "缺失段标题"
    assert_contains "missing/app:1.0" "$(cat "$TMP_DIR/work/images.txt")" "缺失镜像以注释列出"
    assert_contains "#   missing/app:1.0" "$(cat "$TMP_DIR/work/images.txt")" "缺失镜像被注释"
    local log
    log="$(cat "$DOCKER_LOG")"
    assert_contains "docker image inspect missing/app:1.0" "$log" "逐个 inspect 声明镜像"
}

@test "t_compose_config_output_preferred" {
    reset_work
    write_docker_stub 0
    cat > "$TMP_DIR/compose_config.out" <<'EOF'
services:
  svc:
    image: from-config/service:1
EOF
    printf 'from-config/service:1\n' > "$TMP_DIR/missing_images"
    printf 'existing:1\n' > "$TMP_DIR/docker_fake_images"
    cat > "$TMP_DIR/work/docker-compose.yml" <<'EOF'
services:
  x:
    image: from-file/fallback:1
EOF
    FAKE_ONLY=1 FAKE_CMDS="docker" run_main main
    assert_eq 0 "$RC" "compose config 退出码"
    local content
    content="$(cat "$TMP_DIR/work/images.txt")"
    assert_contains "#   from-config/service:1" "$content" "优先使用 compose config 输出"
    case "$content" in
        *from-file/fallback:1*) echo "  FAIL [$BATS_TEST_DESCRIPTION] config 成功时不应回退 grep 文件" >&2; return 1 ;;
    esac
}

@test "t_k8s_declared_missing_listed" {
    reset_work
    write_docker_stub 0
    write_kubectl_stub
    printf 'existing:1\n' > "$TMP_DIR/docker_fake_images"
    printf 'k8s/app:1\n' > "$TMP_DIR/missing_images"
    FAKE_ONLY=1 FAKE_CMDS="docker kubectl" run_main main
    assert_eq 0 "$RC" "k8s 扫描退出码"
    assert_contains "k8s 声明已扫描" "$OUT" "k8s 扫描提示"
    assert_contains "#   k8s/app:1" "$(cat "$TMP_DIR/work/images.txt")" "k8s 缺失镜像被注释"
}

@test "t_custom_output_path" {
    reset_work
    write_docker_stub 0
    printf 'redis:7\n' > "$TMP_DIR/docker_fake_images"
    FAKE_ONLY=1 FAKE_CMDS="docker" run_main main custom.txt
    assert_eq 0 "$RC" "自定义输出退出码"
    if [ -e "$TMP_DIR/work/images.txt" ]; then
        echo "  FAIL [$BATS_TEST_DESCRIPTION] 指定输出路径时不应写默认 images.txt" >&2
        return 1
    fi
    assert_contains "redis:7" "$(cat "$TMP_DIR/work/custom.txt")" "写入指定路径"
    assert_contains "已生成 custom.txt" "$OUT" "完成提示含输出名"
}
