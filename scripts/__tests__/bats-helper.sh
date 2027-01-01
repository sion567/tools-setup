#!/usr/bin/env bash
# ============================================================
# Bats 公共辅助：复用 lib.sh 的桩目录 / command -v 假查询表 /
# 脚本加载，但断言改为返回非零让 Bats 判红；run_fn 保持 OUT/ERR/RC 三分口径。
# 每个 @test 由 Bats 在独立进程里跑，lib.sh 会为它创建独立 TMP_DIR；
# teardown() 统一清理，桩与临时文件不会跨用例泄漏。
# 脱离会话的后台桩（如 setsid）必须关 fd 3（exec "$@" 3>&-），否则继承 Bats 的
# TAP 输出 fd，会让用例白等后台进程结束。
# ============================================================

# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

# 与旧 load_script 相同，但源码加载完后恢复 -e：Bats 靠测试命令非零判失败，
# 断言返回非零后必须让用例立即结束。
bats_load_script() { # $1=scripts/ 下的文件名
    unset DEBUG
    # shellcheck disable=SC1090
    source "$SCRIPTS_DIR/$1"
    trap - ERR
    set -u
    set -o pipefail
    set -e
}

# 断言失败返回非零（不再累计 PASS/FAIL 计数，Bats 按用例计结果）
assert_eq() { # $1=期望值 $2=实际值 $3=说明
    if [ "$1" != "$2" ]; then
        echo "  FAIL [${BATS_TEST_DESCRIPTION:-}] $3" >&2
        echo "       expected: [$1]" >&2
        echo "       actual  : [$2]" >&2
        return 1
    fi
}

# 断言 $2（文本）包含 $1（子串）。子串以 - 开头时可以写成 assert_contains -- "--flag" "$text"：
# 开头的 -- 会被摘掉（2027-01-01 前这里不认 --，写成那样的断言实际在查「needle 里有没有 --」，常年绿）
assert_contains() { # $1=子串 $2=文本 $3=说明
    [ "${1:-}" != "--" ] || shift
    case "$2" in
        *"$1"*) ;;
        *)
            echo "  FAIL [${BATS_TEST_DESCRIPTION:-}] $3" >&2
            echo "       missing  : [$1]" >&2
            echo "       in       : [$2]" >&2
            return 1
            ;;
    esac
}

# 断言 $2（文本）不包含 $1（子串）——「拒绝路径没动东西」这类反向断言用
assert_not_contains() { # $1=子串 $2=文本 $3=说明
    [ "${1:-}" != "--" ] || shift
    case "$2" in
        *"$1"*)
            echo "  FAIL [${BATS_TEST_DESCRIPTION:-}] $3" >&2
            echo "       found    : [$1]" >&2
            return 1
            ;;
    esac
}

# 等价于旧 run_fn：分别收集 stdout / stderr / 退出码；
# 内部用 || 吞掉被测函数的预期非零退出码，避免触发 Bats 的 errexit。
run_fn() { # 其余参数=函数名与参数；结果写入 OUT / ERR / RC
    local rc=0
# run_fn 的输出全局变量，由各测试套件读取
# shellcheck disable=SC2034
    OUT=$( ("$@") 2>"$TMP_DIR/bats-stderr" ) || rc=$?
# run_fn 的输出全局变量，由各测试套件读取
# shellcheck disable=SC2034
    RC=$rc
# run_fn 的输出全局变量，由各测试套件读取
# shellcheck disable=SC2034
    ERR=$(cat "$TMP_DIR/bats-stderr")
    return 0
}

teardown() {
    rm -rf "$TMP_DIR"
}

# ============================================================
# 增补（docs/脚本改进计划-POSIX日志与测试.md §4.2）：跨脚本套件、幂等套件、环境断言要用到的助手
# ============================================================

# 断言命令退出码为 0：内部吞掉预期非零，避免触发 Bats 的 errexit
assert_rc0() { # $1=说明 其余=命令
    local msg="$1" rc=0
    shift
    "$@" || rc=$?
    assert_eq 0 "$rc" "$msg"
}

# 断言命令退出码非零
assert_fails() { # $1=说明 其余=命令
    local msg="$1" rc=0
    shift
    "$@" || rc=$?
    if [ "$rc" -eq 0 ]; then
        echo "  FAIL [${BATS_TEST_DESCRIPTION:-}] $msg (expected a non-zero exit)" >&2
        return 1
    fi
}

# 断言 $2（文件）里匹配 $1（正则）的行数等于 $3
assert_grep_count() { # $1=正则 $2=文件 $3=期望行数 $4=说明
    local n
    n="$(grep -cE "$1" "$2" || true)"
    assert_eq "$3" "${n:-0}" "${4:-grep count of $1 in $2}"
}

# 被测函数在子 shell 里跑，export 不会外泄——NO_PROXY 之类只能从桩这一侧观察。
# 生成的桩先把自己看到的代理变量记到 $TMP_DIR/<命令名>.env，再执行 stdin 给的正文
mk_env_stub() { # $1=命令名；stdin=桩正文
    { echo '#!/usr/bin/env bash'
      echo 'env | grep -iE "^(https?|no|all)_proxy=" | sort > "$TMP_DIR/'"$1"'.env"'
      cat ; } > "$STUB_DIR/$1"
    chmod +x "$STUB_DIR/$1"
}

# 同一 $TMP_DIR 上把被测函数连跑两次；结果在 FIRST_RC/OUT/ERR 与 SECOND_RC/OUT/ERR
# shellcheck disable=SC2034
run_twice() { # 参数=函数与参数
    FIRST_RC=0; SECOND_RC=0
    FIRST_OUT=$( ("$@") 2>"$TMP_DIR/first.err" ) || FIRST_RC=$?
    FIRST_ERR=$(cat "$TMP_DIR/first.err")
    SECOND_OUT=$( ("$@") 2>"$TMP_DIR/second.err" ) || SECOND_RC=$?
    SECOND_ERR=$(cat "$TMP_DIR/second.err")
    return 0
}

# deb/rhel 对称：每个家族在独立子 shell 里各自加载脚本、执行同名检查函数
#   用法：foreach_family check_fn  →  依次执行  check_fn setup-deb.sh、check_fn setup-rhel.sh
#   检查函数用 $1 区分家族；写桩日志时带上 $1，两边的记录才不会混在一起
# 注意：这个子 shell 是 if 的条件，errexit 在里面不生效（实测），所以断言函数在子 shell 里被包了一层：
# 一失败就 exit，否则失败会被后面语句的退出码盖掉、用例假绿。
foreach_family() { # $1=检查函数名
    local s a rc=0
    for s in setup-deb.sh setup-rhel.sh; do
        if ! (
            bats_load_script "$s"
            # rhel 家族的 init/join 开头 detect_distro（openEuler 要在动包之前拒绝）：默认给一份 Rocky 夹具，
            # 用例不依赖跑测试的机器碰巧是什么发行版；用例自己 mk_os_release 过就不覆盖
            if [ "$s" = setup-rhel.sh ] && [ -z "${OS_RELEASE_FILE:-}" ]; then
                mk_os_release name="Rocky Linux" version_id=9.5 id=rocky like="rhel centos fedora" pretty="Rocky Linux 9.5"
            fi
            for a in assert_eq assert_contains assert_rc0 assert_fails assert_grep_count; do
                eval "_fam_$a() $(declare -f "$a" | sed '1d')"
                eval "$a() { local q=0; _fam_$a \"\$@\" || q=\$?; [ \"\$q\" -eq 0 ] || exit \"\$q\"; }"
            done
            "$1" "$s"
        ); then
            echo "  FAIL [$BATS_TEST_DESCRIPTION] ($s)" >&2
            rc=1
        fi
    done
    return "$rc"
}

# 在子进程 bash 里跑被测函数：保留脚本自己的 set -e / ERR trap 语义。
# run_fn 的子 shell 处在「|| rc=$?」里，errexit 是关着的，测不了「失败即中止」；要测中止用这个。
# 假的 command -v 查询表靠 export -f 带进子进程；其余与 run_fn 相同：OUT / ERR / RC
run_sh() { # $1=scripts/ 下的文件名；其余=函数与参数
    local s="$1"; shift
    export -f command
    export FAKE_CMDS FAKE_ONLY FAKE_STUBS_ONLY
    run_fn bash -c 'unset DEBUG; set -Eeuo pipefail; source "$1"; shift; "$@"' _ "$SCRIPTS_DIR/$s" "$@"
}

# ---------- precheck：init 前的只读环境预检（原在 setup-deb.bats，挪到这里给 test_network.bats 共用） ----------
# 桩的输出由 $TMP_DIR 下的文件控制：ctr-images（本地镜像）、curl-v2-status、curl-manifest-code、
# swapon-show、df-free。需要别的 curl 行为时，在调用之后重新 stub curl（同目录后写的生效）。
stub_precheck_tools() {
    stub id <<'EOF'
#!/usr/bin/env bash
echo 0
EOF
    stub containerd <<'EOF'
#!/usr/bin/env bash
echo "containerd github.com/containerd/containerd/v2 v2.2.1 abc"
EOF
    stub kubeadm <<'EOF'
#!/usr/bin/env bash
if [ "$1" = "version" ]; then echo "v1.38.0"; exit 0; fi
if [ "$1" = "config" ] && [ "$2" = "images" ] && [ "$3" = "list" ]; then
    echo "registry.aliyuncs.com/google_containers/kube-apiserver:v1.38.0"
    echo "registry.aliyuncs.com/google_containers/coredns:v1.15.0"
    exit 0
fi
exit 0
EOF
    stub kubectl <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
    stub crictl <<'EOF'
#!/usr/bin/env bash
if [ "$1" = "images" ]; then
    printf 'REPOSITORY TAG IMAGE ID SIZE\n'
    exit 0
fi
for a in "$@"; do
    if [ "$a" = "info" ]; then echo "runtime ok"; exit 0; fi
done
exit 0
EOF
    stub ctr <<'EOF'
#!/usr/bin/env bash
if [ "$1" = "-n" ] && [ "$2" = "k8s.io" ] && [ "$3" = "images" ] && [ "$4" = "ls" ]; then
    [ -f "$TMP_DIR/ctr-images" ] && cat "$TMP_DIR/ctr-images"
    exit 0
fi
exit 0
EOF
    stub curl <<'EOF'
#!/usr/bin/env bash
args="$*"
case "$args" in
    *"/manifests/"*)
        cat "$TMP_DIR/curl-manifest-code" 2>/dev/null || printf '200'
        ;;
    *"%{http_code}"*)
        printf '200'
        ;;
    *"-D -"*)
        stat="$(cat "$TMP_DIR/curl-v2-status" 2>/dev/null || echo '200 OK')"
        printf 'HTTP/1.1 %s\r\n\r\n' "$stat"
        ;;
esac
exit 0
EOF
    stub df <<'EOF'
#!/usr/bin/env bash
printf 'Filesystem 1048576-blocks Used Available Capacity Mounted on\n'
printf '/dev/vda1 100000 10000 %s 10%% /var/lib/containerd\n' "$(cat "$TMP_DIR/df-free" 2>/dev/null || echo 90000)"
EOF
    stub swapon <<'EOF'
#!/usr/bin/env bash
cat "$TMP_DIR/swapon-show" 2>/dev/null || true
EOF
    stub systemctl <<'EOF'
#!/usr/bin/env bash
exit 1
EOF
    stub getenforce <<'EOF'
#!/usr/bin/env bash
echo "Permissive"
EOF
    stub timedatectl <<'EOF'
#!/usr/bin/env bash
echo "yes"
EOF
    stub sysctl <<'EOF'
#!/usr/bin/env bash
echo "1"
EOF
}

write_precheck_config() {
    local certs="$TMP_DIR/containerd-certs.d"
    cat > "$TMP_DIR/containerd-config.toml" <<EOF
version = 3
[plugins.'io.containerd.cri.v1.images'.pinned_images]
  sandbox = 'registry.k8s.io/pause:3.10.2'
[plugins."io.containerd.cri.v1.images".registry]
  config_path = "$certs"
EOF
    mkdir -p "$certs/docker.io"
    printf '# generated by setup script\nserver = "https://registry-1.docker.io"\n\n[host."https://docker.1ms.run"]\n  capabilities = ["pull", "resolve"]\n' \
        > "$certs/docker.io/hosts.toml"
    export CONTAINERD_CERTS_DIR="$certs"
    export CONTAINERD_CONFIG="$TMP_DIR/containerd-config.toml"
    export CONTAINERD_PROXY_DROPIN="$TMP_DIR/containerd-proxy.conf"
    export K8S_ETC_DIR="$TMP_DIR/k8s-etc"
    rm -f "$CONTAINERD_PROXY_DROPIN"
    rm -f "$TMP_DIR/swapon-show" "$TMP_DIR/curl-v2-status" "$TMP_DIR/curl-manifest-code"
}

# command -v 假查询表：precheck 会用到这些命令（都是桩）
# shellcheck disable=SC2034
PRECHECK_FAKE_CMDS="kubeadm kubectl containerd crictl ctr systemctl getenforce timedatectl sysctl swapon"

# ---------- 发行版套件（§4.7）：/etc/os-release 夹具 ----------
# 按关键字参数生成一份 os-release 到 $TMP_DIR/os-release，并把 OS_RELEASE_FILE 指过去
# （两家族的 detect_distro 都读 ${OS_RELEASE_FILE:-/etc/os-release}；rhel 这一侧是 T2 改造）。
#   mk_os_release id=debian version_id=13 codename=trixie like="rhel fedora centos" pretty="Debian GNU/Linux 13 (trixie)"
# 值为空的关键字不写这一行（用来模拟「没有 VERSION_CODENAME」的发行版）。
mk_os_release() {
    local f="$TMP_DIR/os-release" kv v
    : > "$f"
    for kv in "$@"; do
        v="${kv#*=}"
        case "$kv" in
            id=*)        printf 'ID=%s\n' "$v" >> "$f" ;;
            version_id=*) if [ -n "$v" ]; then printf 'VERSION_ID="%s"\n' "$v" >> "$f"; fi ;;
            codename=*)   if [ -n "$v" ]; then printf 'VERSION_CODENAME=%s\n' "$v" >> "$f"; fi ;;
            like=*)       if [ -n "$v" ]; then printf 'ID_LIKE="%s"\n' "$v" >> "$f"; fi ;;
            pretty=*)     if [ -n "$v" ]; then printf 'PRETTY_NAME="%s"\n' "$v" >> "$f"; fi ;;
            name=*)       if [ -n "$v" ]; then printf 'NAME="%s"\n' "$v" >> "$f"; fi ;;
        esac
    done
    # shellcheck disable=SC2034
    OS_RELEASE_FILE="$f"
}

# detect_distro 只设全局变量，run_fn 的子 shell 里带不出来；这个包装把结果打成一行 "DIST|MAJOR|CODENAME"
peek_distro() { detect_distro && echo "$DIST|${MAJOR:-}|${CODENAME:-}"; }
