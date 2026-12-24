#!/usr/bin/env bats
# ============================================================
# import-images.sh 的单元测试 —— 不碰系统、不联网：docker/curl 全走桩。
# 重点：--version/--help/未知模式、check 校验通过/失败/无 checksum 扫描、
#       load-only 直接 tar / 从 full-export 解压后再找、load 失败记录、
#       registry 只推 CSV 中 OK 项 / 不可达告警 / 无 CSV 回退 / push 失败记录、
#       harbor URL 去 scheme 与尾斜杠 + 日期 tag、未登录非交互中止。
# 注意：被测脚本在 source 时捕获 RUN_DIR="$(pwd)"，先 cd 进临时工作目录；
#       脚本本身不带 set -e/-u/pipefail，run_main 在子 shell 里还原真实环境。
# ============================================================

source "$BATS_TEST_DIRNAME/bats-helper.sh"
mkdir -p "$TMP_DIR/work" && cd "$TMP_DIR/work" || exit 1
bats_load_script import-images.sh

DOCKER_LOG="$TMP_DIR/docker.log"

run_main() {
    local rc=0
    OUT=$( ( set +e +u +o pipefail; "$@" ) 2>"$TMP_DIR/stderr" </dev/null ) || rc=$?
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
  images)
    [ -f "$TMP_DIR/docker_fake_images" ] && cat "$TMP_DIR/docker_fake_images"
    exit 0 ;;
  load)
    if [ -f "$TMP_DIR/docker_load_fail" ]; then
      echo "Error: invalid tar" >&2
      exit 1
    fi
    img="redis:7"
    [ -f "$TMP_DIR/loaded_image" ] && img="$(cat "$TMP_DIR/loaded_image")"
    echo "Loaded image: $img"
    exit 0 ;;
  tag)
    exit 0 ;;
  push)
    if [ -f "$TMP_DIR/docker_push_fail" ] && grep -qxF "$2" "$TMP_DIR/docker_push_fail"; then
      echo "push denied" >&2
      exit 1
    fi
    exit 0 ;;
esac
exit 0
EOF
    chmod +x "$STUB_DIR/docker"
}

stub_curl() { # $1=退出码
    printf '#!/bin/bash\nexit %s\n' "$1" > "$STUB_DIR/curl"
    chmod +x "$STUB_DIR/curl"
}

# 造一个 docker save / OCI 格式的假镜像 tar（含 manifest.json 即可被识别）
make_image_tar() {
    local dest="$1" d
    d="$(mktemp -d "$TMP_DIR/tb.XXXXXX")"
    printf '{"manifest":true}\n' > "$d/manifest.json"
    tar -cf "$dest" -C "$d" manifest.json
    rm -rf "$d"
}

@test "t_version_help_and_unknown_mode" {
    run_main main --version
    assert_eq 0 "$RC" "--version 退出码"
    assert_contains "import-images.sh v" "$OUT" "--version 输出新脚本名"

    run_main main --help
    assert_eq 0 "$RC" "--help 退出码"
    assert_contains "用法:" "$OUT" "--help 打印用法"
    assert_contains "load-only" "$OUT" "--help 列出模式"

    run_main main bogus
    assert_eq 1 "$RC" "未知模式退出码"
    assert_contains "未知模式: bogus" "$OUT" "未知模式报错"
}

@test "t_check_missing_dir_aborts" {
    write_docker_stub
    run_main main check "$TMP_DIR/nope"
    assert_eq 1 "$RC" "目录不存在退出码"
    assert_contains "目录不存在" "$OUT" "缺目录提示"
}

@test "t_check_mixed_valid_and_failed_groups" {
    write_docker_stub
    mkdir -p "$TMP_DIR/work/submissions/good" "$TMP_DIR/work/submissions/bad"
    printf 'aaa\n' > "$TMP_DIR/work/submissions/good/a.tar"
    ( cd "$TMP_DIR/work/submissions/good" && sha256sum a.tar > checksum.txt )
    printf 'bbb\n' > "$TMP_DIR/work/submissions/bad/b.tar"
    printf '0000000000000000000000000000000000000000000000000000000000000000  b.tar\n' \
        > "$TMP_DIR/work/submissions/bad/checksum.txt"
    run_main main check submissions
    assert_eq 0 "$RC" "混合校验退出码"
    assert_contains "扫描组数: 2" "$OUT" "组数"
    assert_contains "通过:     1" "$OUT" "通过计数"
    assert_contains "失败:     1" "$OUT" "失败计数"
    assert_contains "有文件校验失败" "$OUT" "失败汇总"
    local sum
    sum="$(compgen -G "$TMP_DIR/work/check-summary-*.csv" | head -1)"
    assert_contains "good,a.tar,OK," "$(cat "$sum")" "CSV 记 good OK"
    assert_contains "bad,b.tar,FAILED,文件可能损坏" "$(cat "$sum")" "CSV 记 bad FAILED"
}

@test "t_check_no_checksum_scans_tars" {
    write_docker_stub
    mkdir -p "$TMP_DIR/work/submissions/raw"
    make_image_tar "$TMP_DIR/work/submissions/raw/1-redis.tar"
    run_main main check submissions
    assert_eq 0 "$RC" "无 checksum 校验退出码"
    assert_contains "未校验:   1" "$OUT" "未校验计数"
    assert_contains "有 1 个文件缺 checksum 未校验" "$OUT" "未校验告警"
    local sum
    sum="$(compgen -G "$TMP_DIR/work/check-summary-*.csv" | head -1)"
    assert_contains "raw,1-redis.tar,NO_CHECKSUM,无校验文件，已计算hash" "$(cat "$sum")" "CSV 记 NO_CHECKSUM"
}

@test "t_load_only_direct_tar" {
    write_docker_stub
    mkdir -p "$TMP_DIR/work/submissions/grp"
    make_image_tar "$TMP_DIR/work/submissions/grp/1-redis.tar"
    run_main main load-only submissions
    assert_eq 0 "$RC" "load-only 退出码"
    assert_contains "总文件: 1" "$OUT" "总文件数"
    assert_contains "成功:   1" "$OUT" "成功数"
    assert_contains "docker load -i submissions/grp/1-redis.tar" "$(cat "$DOCKER_LOG")" "调用 docker load"
    local sum
    sum="$(compgen -G "$TMP_DIR/work/load-summary-*.csv" | head -1)"
    assert_contains "grp,1-redis.tar,OK,redis:7," "$(cat "$sum")" "汇总记 OK 与镜像名"
}

@test "t_load_only_extracts_full_package" {
    write_docker_stub
    mkdir -p "$TMP_DIR/work/submissions/grp" "$TMP_DIR/work/pkg"
    make_image_tar "$TMP_DIR/work/pkg/1-redis.tar"
    tar -cf "$TMP_DIR/work/submissions/grp/grp-full-export-20261224.tar" -C "$TMP_DIR/work/pkg" 1-redis.tar
    rm -rf "$TMP_DIR/work/pkg"
    run_main main load-only submissions
    assert_eq 0 "$RC" "解压完整包退出码"
    assert_contains "成功:   1" "$OUT" "解压后成功加载"
    if [ ! -f "$TMP_DIR/work/submissions/grp/extracted/1-redis.tar" ]; then
        echo "  FAIL [$BATS_TEST_DESCRIPTION] 应解压到 extracted/ 下" >&2
        return 1
    fi
    assert_contains "/extracted/1-redis.tar" "$(cat "$DOCKER_LOG")" "加载解压出的 tar"
}

@test "t_load_only_failure_and_env_checks" {
    write_docker_stub
    mkdir -p "$TMP_DIR/work/submissions/grp"
    make_image_tar "$TMP_DIR/work/submissions/grp/1-redis.tar"
    : > "$TMP_DIR/docker_load_fail"
    run_main main load-only submissions
    assert_eq 0 "$RC" "load 失败退出码（保持既有约定）"
    assert_contains "失败:   1" "$OUT" "失败计数"
    local sum
    sum="$(compgen -G "$TMP_DIR/work/load-summary-*.csv" | head -1)"
    assert_contains ",FAILED,,Error: invalid tar" "$(cat "$sum")" "汇总记 load 失败原因"

    run_main main load-only "$TMP_DIR/nope"
    assert_eq 1 "$RC" "load-only 目录不存在退出码"
    assert_contains "目录不存在" "$OUT" "缺目录提示"

    FAKE_ONLY=1 FAKE_CMDS="sha256sum" run_main main load-only submissions
    assert_eq 1 "$RC" "无 docker 退出码"
    assert_contains "docker 未安装" "$OUT" "无 docker 报错"
}

@test "t_registry_pushes_csv_ok_only" {
    write_docker_stub
    stub_curl 0
    mkdir -p "$TMP_DIR/work/submissions/grp"
    make_image_tar "$TMP_DIR/work/submissions/grp/1-redis.tar"
    cat > "$TMP_DIR/work/submissions/grp/grp-images-20261224.csv" <<'EOF'
序号,组名,镜像名,标签,digest,架构,导出文件,文件大小,状态,备注
1,grp,redis:7,redis:7,d,amd64,1-redis.tar,1K,OK,
2,grp,bad:1,bad:1,d,amd64,2-b.tar,1K,FAILED,save失败
EOF
    run_main main registry submissions 10.0.0.9:5000
    assert_eq 0 "$RC" "registry 模式退出码"
    assert_contains "加载完成: 1/1" "$OUT" "加载计数"
    local log
    log="$(cat "$DOCKER_LOG")"
    assert_contains "docker tag redis:7 10.0.0.9:5000/redis:7" "$log" "按清单打 tag"
    assert_contains "docker push 10.0.0.9:5000/redis:7" "$log" "按清单 push"
    case "$log" in
        *"bad:1"*) echo "  FAIL [$BATS_TEST_DESCRIPTION] FAILED 清单项不应 push" >&2; return 1 ;;
    esac
    local sum
    sum="$(compgen -G "$TMP_DIR/work/registry-push-summary-*.csv" | head -1)"
    assert_contains "grp,redis:7,10.0.0.9:5000/redis:7,OK,OK," "$(cat "$sum")" "汇总记 OK"
}

@test "t_registry_unreachable_fallback_and_push_fail" {
    write_docker_stub
    stub_curl 1
    mkdir -p "$TMP_DIR/work/submissions/grp"
    make_image_tar "$TMP_DIR/work/submissions/grp/1-redis.tar"
    printf 'redis:7\nregistry:3\nbad:1\n' > "$TMP_DIR/docker_fake_images"
    printf '10.0.0.9:5000/bad:1\n' > "$TMP_DIR/docker_push_fail"
    run_main main registry submissions 10.0.0.9:5000
    assert_eq 0 "$RC" "registry 回退退出码"
    assert_contains "不可达" "$OUT" "私服不可达告警"
    assert_contains "push failed: 10.0.0.9:5000/bad:1" "$OUT" "push 失败告警"
    local log
    log="$(cat "$DOCKER_LOG")"
    assert_contains "docker push 10.0.0.9:5000/redis:7" "$log" "无 CSV 回退也推 redis"
    if grep -q "push 10.0.0.9:5000/registry:3" "$log"; then
        echo "  FAIL [$BATS_TEST_DESCRIPTION] 私服自身 registry:3 应跳过" >&2
        return 1
    fi
    local sum
    sum="$(compgen -G "$TMP_DIR/work/registry-push-summary-*.csv" | head -1)"
    assert_contains "unknown,redis:7,10.0.0.9:5000/redis:7,OK,OK," "$(cat "$sum")" "redis 成功记录"
    assert_contains "unknown,bad:1,10.0.0.9:5000/bad:1,OK,FAILED,push失败" "$(cat "$sum")" "push 失败记录"
}

@test "t_harbor_url_trim_and_push" {
    write_docker_stub
    mkdir -p "$TMP_DIR/home/.docker" "$TMP_DIR/work/submissions/grp"
    printf '{"auths":{"harbor.local:80":{"auth":"eA=="}}}\n' > "$TMP_DIR/home/.docker/config.json"
    make_image_tar "$TMP_DIR/work/submissions/grp/1-redis.tar"
    cat > "$TMP_DIR/work/submissions/grp/grp-images-20261224.csv" <<'EOF'
序号,组名,镜像名,标签,digest,架构,导出文件,文件大小,状态,备注
1,grp,redis:7,redis:7,d,amd64,1-redis.tar,1K,OK,
EOF
    HOME="$TMP_DIR/home" run_main main harbor submissions "http://harbor.local:80/myproj/"
    assert_eq 0 "$RC" "harbor 模式退出码"
    assert_contains "Registry: harbor.local:80" "$OUT" "scheme 与尾斜杠被剥离"
    assert_contains "Project:  myproj" "$OUT" "项目解析"
    local log
    log="$(cat "$DOCKER_LOG")"
    assert_contains "docker tag redis:7 harbor.local:80/myproj/redis_7" "$log" "安全镜像名打 tag"
    assert_contains "docker push harbor.local:80/myproj/redis_7" "$log" "push 主 tag"
    assert_contains "docker push harbor.local:80/myproj/redis_7-" "$log" "push 日期 tag"
    local sum
    sum="$(compgen -G "$TMP_DIR/work/harbor-push-summary-*.csv" | head -1)"
    assert_contains "grp,redis:7,harbor.local:80/myproj/redis_7,OK,OK," "$(cat "$sum")" "汇总记 OK"
}

@test "t_harbor_not_logged_in_aborts" {
    write_docker_stub
    mkdir -p "$TMP_DIR/home" "$TMP_DIR/work/submissions"
    HOME="$TMP_DIR/home" run_main main harbor submissions harbor.local:80/proj
    assert_eq 1 "$RC" "未登录非交互退出码"
    assert_contains "非交互环境未登录 harbor.local:80" "$OUT" "未登录提示"
}
