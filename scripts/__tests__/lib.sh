#!/usr/bin/env bash
# ============================================================
# 脚本单元测试的公共部分——由 scripts/__tests__/bats-helper.sh source
# （旧 harness 的 load_script / finish 保留兼容，当前套件全部为 .bats）。
#
# 测的是"不碰系统、不联网"的纯逻辑与命令拼装：家族判定、包名、架构映射、
# 镜像 URL、libvirt 判活……系统命令一律用桩替代：
#   * command -v 走假的查询表（FAKE_CMDS / FAKE_ONLY），不受开发机装了什么影响
#   * uname / systemctl / curl 等走 PATH 里最前面的桩目录
# 这些脚本都以 root 跑、会改网络和删虚拟机，bash -n 查不出逻辑错误；
# 每个函数的踩坑修复都应该在这里留下一条用例。
#
# 约定（Bats 套件已改用 @test "t_<name>"，见 bats-helper.sh；旧 load_script/finish 仅兼容）。
# ============================================================

SCRIPTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP_DIR="$(mktemp -d)"
# Git Bash 下 mktemp 返回 C:\... 形式的路径，冒号会把 PATH 切开、桩命令找不到；
# 转成 /c/... 的 POSIX 路径（真 Linux 上没有 cygpath，保持原样）。
# builtin：此时下文的假 command() 还没定义，显式走内置（shellcheck 0.11 的 SC2218 也因此闭嘴）
if builtin command -v cygpath >/dev/null 2>&1; then
    TMP_DIR="$(cygpath -u "$TMP_DIR")"
fi
# 桩命令是独立进程，要通过环境变量才能拿到桩目录与日志位置
export TMP_DIR
STUB_DIR="$TMP_DIR/stubs"
mkdir -p "$STUB_DIR"
export PATH="$STUB_DIR:$PATH"

# 包索引刷新 stamp 指到本用例的临时目录：套件跑在真机上，不隔离的话真 /var/tmp 里
# 残留的新鲜 stamp 会让「期待刷新先行」的断言变 flaky，还会污染开发机
# （deb: APT_INDEX_STAMP / rhel: PKG_INDEX_STAMP；产品脚本顶层默认 /var/tmp）
export APT_INDEX_STAMP="$TMP_DIR/apt-index.stamp"
export PKG_INDEX_STAMP="$TMP_DIR/pkg-index.stamp"
# 日志根目录同理：16 个脚本的 log_init 默认落 /var/log/linux-setup，套件以 root 跑时
# 会往开发机写测试日志（changes.log 台账里混进假记录）。注意目录一旦可写，log_init 就走
# exec > >(tee) 2>&1——stderr 并入 stdout，断言 stderr 的用例要按这个前提写，
# 别靠「跑测试的账号碰巧不是 root、建不出目录」才绿。test_log.bats 自己覆盖这个值。
export LOG_DIR="$TMP_DIR/log"
# 等包管理器空闲默认关闭：测试不碰宿主机上碰巧在跑的 apt/dpkg 进程（行为用例自己覆盖）
export APT_IDLE_WAIT=0
# Kubernetes 的落盘路径同理指到用例临时目录：向导的 do_init 收尾会调 apply_k8s_hardening，
# 装了集群的开发机上以 root 跑套件会改到真实的 kube-apiserver 清单、审计策略和 kubelet 配置
# （2027-01-01 这几项刚加进向导，套件此前靠「碰巧没装集群」才没出事）。需要这些路径的用例自己覆盖
export K8S_ETC_DIR="$TMP_DIR/k8s-etc"
export KUBELET_CONFIG="$TMP_DIR/kubelet-config.yaml"
export K8S_MANIFEST_BACKUP_DIR="$TMP_DIR/k8s-manifest-backup"
# 清单变更后等 apiserver 回来的校验默认关闭（0 = 不等）：等的话要真 curl 127.0.0.1:6443，
# 行为用例自己用 curl 桩 + 短超时覆盖回滚路径
export K8S_HARDEN_WAIT=0

# 全局 no-op sleep：被测脚本里的 sleep（verify_containerd_cri 失败重试 ×10、
# restart_services 的 sleep 2 等）在测试里没有等待价值——真 sleep 会让失败路径
# 的用例每条白烧 10~20 秒，是全量套件在 Git Bash 上要跑几分钟的大头之一。
# 个别测试需要定制 sleep 行为时，再用自己的 stub 覆盖（同目录，后写的生效）。
cat > "$STUB_DIR/sleep" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
chmod +x "$STUB_DIR/sleep"

PASS=0
FAIL=0
CURRENT=""
# run_fn 的结果：标准输出 / 标准错误 / 退出码
OUT=""
ERR=""
RC=0

# 假的 command -v：FAKE_CMDS 里列出的命令视为存在；FAKE_ONLY 非空时，
# 没列出的命令一律视为不存在（模拟"这台机器只装了 apt-get"）。
# FAKE_STUBS_ONLY=1（且 FAKE_ONLY 为空）时只看桩目录里当前有哪些可执行桩，
# 不暴露宿主机真实命令（避免 WSL 等机器上装了 containerd 干扰测试）。
# 用函数覆盖内置 command，被测脚本里的 command -v 会经过这里。
FAKE_CMDS=""
FAKE_ONLY=""
FAKE_STUBS_ONLY=0
command() {
    if [ "$1" = "-v" ]; then
        if [ -n "$FAKE_ONLY" ]; then
            case " $FAKE_CMDS " in
                *" $2 "*) echo "$STUB_DIR/$2"; return 0 ;;
            esac
            return 1
        fi
        if [ "$FAKE_STUBS_ONLY" = "1" ]; then
            if [ -x "$STUB_DIR/$2" ]; then echo "$STUB_DIR/$2"; return 0; fi
            return 1
        fi
    fi
    builtin command "$@"
}

# 在 PATH 最前面的桩目录里放一个假命令；stdin 为脚本正文
stub() { # $1=命令名
    cat > "$STUB_DIR/$1"
    chmod +x "$STUB_DIR/$1"
}

# 加载被测脚本：只取函数，不执行 main（脚本末尾有执行守卫）。
# 脚本顶部的 set -e 与 ERR trap 会一并生效——这里关掉 -e、摘掉 trap，
# 保留 -u 与 pipefail：被测函数就是在这两个选项下写的，测试也要在同一环境下跑。
load_script() { # $1=scripts/ 下的文件名
    unset DEBUG
    # shellcheck disable=SC1090
    source "$SCRIPTS_DIR/$1"
    trap - ERR
    set +e
    set -u
    set -o pipefail
}

# 在子进程里调用被测函数并收集结果：函数里的 die/exit 只会结束子进程
run_fn() { # 其余参数=函数名与参数；结果写入 OUT / ERR / RC
# run_fn 的输出全局变量，由各测试套件读取
# shellcheck disable=SC2034
    OUT=$( ("$@") 2>"$TMP_DIR/stderr" )
# run_fn 的输出全局变量，由各测试套件读取
# shellcheck disable=SC2034
    RC=$?
# run_fn 的输出全局变量，由各测试套件读取
# shellcheck disable=SC2034
    ERR=$(cat "$TMP_DIR/stderr")
}

assert_eq() { # $1=期望值 $2=实际值 $3=说明
    if [ "$1" = "$2" ]; then
        PASS=$((PASS + 1))
    else
        FAIL=$((FAIL + 1))
        echo "  FAIL [$CURRENT] $3" >&2
        echo "       expected: [$1]" >&2
        echo "       actual  : [$2]" >&2
    fi
}

# 断言 $2（文本）包含 $1（子串）
assert_contains() { # $1=子串 $2=文本 $3=说明
    case "$2" in
        *"$1"*) PASS=$((PASS + 1)) ;;
        *)
            FAIL=$((FAIL + 1))
            echo "  FAIL [$CURRENT] $3" >&2
            echo "       missing  : [$1]" >&2
            echo "       in       : [$2]" >&2 ;;
    esac
}

# 逐个运行本文件里定义的 t_* 函数，输出用例级（TAP 风格）结果并汇总；失败时退出码非 0。
# 用例级判定：该用例执行期间 FAIL 增长、返回非零、或一条断言都没跑（PASS 未增长），
# 都算失败。没有 t_* 的套件（如当时的 net-guard.bash，现为 net-guard.bats）
# 整体算一个隐式用例。
finish() {
    local names=()
    local name p0 f0 rc i total list
    list="$(declare -F | awk '{print $3}' | grep '^t_' | sort || true)"
    while IFS= read -r name; do
        [ -n "$name" ] && names+=("$name")
    done <<< "$list"
    total=${#names[@]}
    if [ "$total" -eq 0 ]; then
        echo "1..1"
        if [ "$FAIL" -gt 0 ]; then
            echo "not ok 1 - file-level assertions"
        else
            echo "ok 1 - file-level assertions"
        fi
    else
        echo "1..$total"
        for i in "${!names[@]}"; do
            name="${names[$i]}"
            CURRENT="$name"
            p0=$PASS
            f0=$FAIL
            rc=0
            "$name" || rc=$?
            if [ "$FAIL" -gt "$f0" ] || [ "$rc" -ne 0 ]; then
                echo "not ok $((i + 1)) - $name"
            elif [ "$PASS" -eq "$p0" ]; then
                FAIL=$((FAIL + 1))
                echo "  FAIL [$name] no assertions executed" >&2
                echo "not ok $((i + 1)) - $name"
            else
                echo "ok $((i + 1)) - $name"
            fi
        done
        CURRENT=""
    fi
    rm -rf "$TMP_DIR"
    if [ "$FAIL" -gt 0 ]; then
        echo "FAILED: $FAIL assertion(s) failed, $PASS passed ($(basename "$0"))" >&2
        exit 1
    fi
    echo "ok: $(basename "$0") - $PASS assertion(s) passed"
}
