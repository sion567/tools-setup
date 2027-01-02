#!/usr/bin/env bats
# ============================================================
# gen-parity.bats —— 生成物一致性与生成器防呆测试
#
# 测的是交付物（scripts/ 下生成后的脚本）与生成器本身：
#   * 重新生成到临时目录，与仓库产物逐字节比对；连跑两次结果相同
#   * 语法、无 \r、无残留 @@ 占位符、函数计数/查重/集合、顶层语句清单
#   * README 轻量检查、片段静态检查、生成器负向用例（只操作临时副本）
# 模板存在即视为已启用目标，A1 覆盖 deb/rhel，A2 自动覆盖三个。
# ============================================================
source "$BATS_TEST_DIRNAME/bats-helper.sh"

# Bats 执行时 BASH_SOURCE[0] 不是本文件，用 BATS_TEST_DIRNAME 定位仓库根
ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
SRC="$ROOT/tools/script-src"
GEN="$ROOT/tools/gen-setup.sh"
SCRIPTS="$ROOT/scripts"

PRODUCT_OF_DEB="setup-deb.sh"
PRODUCT_OF_RHEL="setup-rhel.sh"
PRODUCT_OF_KVM="kvm-setup.sh"
ALL_SCRIPTS="setup-ip.sh setup-time.sh setup-proxy.sh setup-deb.sh setup-rhel.sh kvm-setup.sh k8s-ops.sh gen-images.sh check-images.sh export-images.sh import-images.sh setup-registry.sh setup-registry-client.sh push-images.sh sync-images.sh redact.sh"
EXPECTED_TRAP="trap -- 'on_error \$? \"\$BASH_COMMAND\" \"\$LINENO\"' ERR"

ENABLED=()
for t in deb rhel kvm; do
    [ -f "$SRC/template-$t.tpl" ] && ENABLED+=("$t")
done

product_of() { # deb|rhel|kvm -> 产物文件名
    case "$1" in
        deb) echo "$PRODUCT_OF_DEB" ;;
        rhel) echo "$PRODUCT_OF_RHEL" ;;
        kvm) echo "$PRODUCT_OF_KVM" ;;
    esac
}

func_names() { # 行首 name() { 形式；三份脚本及 setup-ip.sh 均为此形式
    sed -nE 's/^([A-Za-z_][A-Za-z0-9_]*)\(\) \{.*/\1/p' "$1"
}

count_new_funcs() { # 排除 shell 环境继承的导出函数（沙箱可能导出 rm/rmdir/unlink）
    bash -c 'before=$(declare -F | awk "{print \$3}" | sort); source "$1"; declare -F | awk "{print \$3}" | sort | comm -13 <(printf "%s\n" "$before") - | wc -l' _ "$1"
}

# 断言命令退出码为 0：用 || rc=$? 吞掉预期非零，避免触发 Bats 的 errexit
assert_rc0() { # $1=说明 其余=命令
    local msg="$1" rc=0
    shift
    "$@" || rc=$?
    assert_eq 0 "$rc" "$msg"
}

# ------------------------------------------------------------
@test "t_gen_parity" {
    local out1="$TMP_DIR/gen1" out2="$TMP_DIR/gen2" t prod rc=0
    bash "$GEN" --out "$out1" >/dev/null 2>"$TMP_DIR/gen.err" || rc=$?
    assert_eq 0 "$rc" "generator succeeds (stderr: $(cat "$TMP_DIR/gen.err"))"
    assert_rc0 "second generator run succeeds" bash "$GEN" --out "$out2"
    for t in "${ENABLED[@]}"; do
        prod="$(product_of "$t")"
        assert_rc0 "$prod matches committed product byte-for-byte" cmp -s "$SCRIPTS/$prod" "$out1/$prod"
        assert_rc0 "$prod is deterministic across two runs" cmp -s "$out1/$prod" "$out2/$prod"
    done
    # 未启用的目标不生成、不触碰
    [ -f "$SRC/template-kvm.tpl" ] || {
        assert_rc0 "disabled target kvm is not generated" test ! -e "$out1/$PRODUCT_OF_KVM"
    }
}

@test "t_syntax_and_clean_bytes" {
    local t prod f
    for t in "${ENABLED[@]}"; do
        prod="$(product_of "$t")"
        assert_rc0 "$prod passes bash -n" bash -n "$SCRIPTS/$prod"
        if grep -q '@@' "$SCRIPTS/$prod"; then
            echo "  FAIL [$BATS_TEST_DESCRIPTION] $prod has no leftover @@ marker" >&2
            return 1
        fi
    done
    for f in "$SRC"/* "$SCRIPTS"/*.sh "$SCRIPTS/README.md"; do
        [ -f "$f" ] || continue
        if grep -q $'\r' "$f"; then
            echo "  FAIL [$BATS_TEST_DESCRIPTION] LF only: $(basename "$f")" >&2
            return 1
        fi
    done
}

@test "t_functions" {
    local t prod expected_list actual_list frag_files dup
    for t in "${ENABLED[@]}"; do
        prod="$(product_of "$t")"
        func_names "$SCRIPTS/$prod" | sort > "$TMP_DIR/fn-$t.txt"
        expected_list="$(wc -l < "$TMP_DIR/fn-$t.txt")"
        actual_list="$(count_new_funcs "$SCRIPTS/$prod")"
        assert_eq "$expected_list" "$actual_list" "$prod definition count == declare -F count"
        dup="$(func_names "$SCRIPTS/$prod" | sort | uniq -d)"
        assert_eq "" "$dup" "$prod has no duplicate function definitions"
        # 片段里的函数集合完整出现在产物中，且产物函数全部来自片段
        if [ "$t" = deb ] || [ "$t" = rhel ]; then
            frag_files=("$SRC/retry.sh" "$SRC/log.sh" "$SRC/common.sh" "$SRC/$t.sh")
        else
            frag_files=("$SRC/log.sh" "$SRC"/kvm-*.sh)
        fi
        cat "${frag_files[@]}" | sed -nE 's/^([A-Za-z_][A-Za-z0-9_]*)\(\) \{.*/\1/p' | sort > "$TMP_DIR/frag-fn-$t.txt"
        assert_rc0 "$prod function set == fragment function set" cmp -s "$TMP_DIR/frag-fn-$t.txt" "$TMP_DIR/fn-$t.txt"
    done
    # 三份脚本与 setup-ip.sh 的函数定义数基线（单行函数也计入）
    assert_eq 102 "$(func_names "$SCRIPTS/$PRODUCT_OF_DEB" | wc -l)" "setup-deb.sh has 102 functions"
    assert_eq 102 "$(func_names "$SCRIPTS/$PRODUCT_OF_RHEL" | wc -l)" "setup-rhel.sh has 102 functions"
    if [ -f "$SRC/template-kvm.tpl" ]; then
        assert_eq 133 "$(func_names "$SCRIPTS/$PRODUCT_OF_KVM" | wc -l)" "kvm-setup.sh has 133 functions"
    fi
}

@test "t_top_level" {
    local t prod vars v state trap_out ts_val backup_ok var_ok
    for t in "${ENABLED[@]}"; do
        prod="$(product_of "$t")"
        if [ "$t" = deb ]; then
            vars="K8S_SERIES_DEFAULT PAUSE_IMAGE IMAGE_REPO ENV_PROXY_FILE CNI_URL CNI_FLANNEL_TAG CNI_FLANNEL_SHA256 CNI_CALICO_TAG CNI_CALICO_SHA256 CALICO_URL HEARTBEAT_INTERVAL APT_INDEX_STAMP APT_INDEX_TTL DOCKER_APT_KEYRING DOCKER_APT_SOURCES K8S_APT_KEYRING K8S_APT_SOURCES LOG_DIR LOG_NAME LOG_FILE LOG_EVT LOG_START LOG_PID LOG_HB_PID LOG_AT_EXIT LOG_DIAG_DOMAIN LOG_CMD_FAIL_PENDING LOG_CMD_FAIL_CMD LOG_CMD_FAIL_SITE LOG_CMD_FAIL_TRAPFN LOG_CMD_FAIL_TRAPLINE LOG_FAIL_CMD LOG_FAIL_LINE"
        elif [ "$t" = rhel ]; then
            vars="K8S_SERIES_DEFAULT PAUSE_IMAGE IMAGE_REPO ENV_PROXY_FILE CNI_URL CNI_FLANNEL_TAG CNI_FLANNEL_SHA256 CNI_CALICO_TAG CNI_CALICO_SHA256 CALICO_URL PKG_INDEX_STAMP PKG_INDEX_TTL K8S_YUM_REPO LOG_DIR LOG_NAME LOG_FILE LOG_EVT LOG_START LOG_PID LOG_HB_PID LOG_AT_EXIT LOG_DIAG_DOMAIN LOG_CMD_FAIL_PENDING LOG_CMD_FAIL_CMD LOG_CMD_FAIL_SITE LOG_CMD_FAIL_TRAPFN LOG_CMD_FAIL_TRAPLINE LOG_FAIL_CMD LOG_FAIL_LINE"
        else
            vars="TS BACKUP_DIR APP_DIR DEFAULT_OS_VARIANT IMG_BASE_TUNA IMG_BASE_NJU IMG_BASE_ALIYUN KVM_ENV_PROXY_FILE VM_DIR OS_RELEASE_FILE STDIN_SECRET_PREFIX RESULT_BEGIN RESULT_END INV_BEGIN STORAGE_BEGIN BRIDGES_BEGIN OSIDS_BEGIN SECTIONS_END SYSFS_NET NET_GUARD_UNIT NET_GUARD_DIR NET_GUARD NET_GUARD_SECS NET_GUARD_EXPORT_FNS NET_GUARD_EXPORT_VARS OSLIST_FILTER OSDB_MIN_FEDORA OSDB_RELEASE LOG_DIR LOG_NAME LOG_FILE LOG_EVT LOG_START LOG_PID LOG_HB_PID LOG_AT_EXIT LOG_DIAG_DOMAIN LOG_CMD_FAIL_PENDING LOG_CMD_FAIL_CMD LOG_CMD_FAIL_SITE LOG_CMD_FAIL_TRAPFN LOG_CMD_FAIL_TRAPLINE LOG_FAIL_CMD LOG_FAIL_LINE"
        fi
        # 每个产物只 source 一次，由子 bash 汇总输出；逐变量起 bash -c 在 Git Bash 下很贵
        # vars 为空格分隔名单
        # shellcheck disable=SC2086
        state="$(bash -c '
            source "$1"
            for v in "${@:2}"; do
                if declare -p "$v" >/dev/null 2>&1; then
                    echo "VAR_OK:$v"
                else
                    echo "VAR_MISSING:$v"
                fi
            done
            echo "TRAP:$(trap -p ERR)"
            echo "TS:${TS:-}"
            if [[ "${BACKUP_DIR:-}" == *"${TS:-}"* ]]; then
                echo "BACKUP_OK:1"
            else
                echo "BACKUP_OK:0"
            fi
        ' _ "$SCRIPTS/$prod" $vars 2>/dev/null)"
        for v in $vars; do
            case "$state" in
                *"VAR_OK:$v"$'\n'*) var_ok=0 ;;
                *) var_ok=1 ;;
            esac
            assert_eq 0 "$var_ok" "$prod keeps top-level variable $v"
        done
        trap_out=""; ts_val=""; backup_ok=0
        while IFS= read -r line; do
            case "$line" in
                TRAP:*) trap_out="${line#TRAP:}" ;;
                TS:*) ts_val="${line#TS:}" ;;
                BACKUP_OK:*) backup_ok="${line#BACKUP_OK:}" ;;
            esac
        done <<< "$state"
        assert_eq "$EXPECTED_TRAP" "$trap_out" "$prod keeps ERR trap"
        assert_rc0 "$prod DEBUG=1 enables xtrace" bash -c 'DEBUG=1 source "$1"; [[ $- == *x* ]]' _ "$SCRIPTS/$prod" 2>/dev/null
        # TS / BACKUP_DIR 时间戳归一化：kvm 每次 source 都执行 date
        if [ "$t" = kvm ] && [ -f "$SRC/template-kvm.tpl" ]; then
            assert_eq 0 "$([[ "$ts_val" =~ ^[0-9]{8}-[0-9]{6}$ ]] && echo 0 || echo 1)" "kvm TS is a normalized timestamp"
            assert_eq 1 "$backup_ok" "kvm BACKUP_DIR derives from TS"
        fi
    done
}

@test "t_readme" {
    local md="$SCRIPTS/README.md" name f
    if grep -q $'\r' "$md"; then
        echo "  FAIL [$BATS_TEST_DESCRIPTION] scripts/README.md has no CR" >&2
        return 1
    fi
    for name in $ALL_SCRIPTS; do
        assert_rc0 "README mentions $name" grep -qF "$name" "$md"
        assert_rc0 "script file exists: $name" test -f "$SCRIPTS/$name"
    done
    assert_rc0 "images.txt.example exists" test -f "$SCRIPTS/images.txt.example"
    assert_rc0 "images.txt is not committed" test ! -e "$SCRIPTS/images.txt"
}

@test "t_retry_module_parity" {
    local mod="$SRC/retry.sh" s out
    for s in setup-deb.sh setup-rhel.sh sync-images.sh setup-registry.sh export-images.sh; do
        out="$TMP_DIR/retry-$s"
        awk '/^# >>> RETRY-MODULE-BEGIN/ { on = 1; next } /^# <<< RETRY-MODULE-END/ { on = 0 } on' \
            "$SCRIPTS/$s" > "$out"
        assert_rc0 "$s embeds the canonical retry module byte-for-byte" cmp -s "$mod" "$out"
    done
}

@test "t_static_fragments" {
    local f count
    if grep -qE '\b(apt|apt-get|dnf|yum)\b' "$SRC/common.sh"; then
        echo "  FAIL [$BATS_TEST_DESCRIPTION] common.sh has no apt/dnf/yum commands" >&2
        return 1
    fi
    for f in "$SRC"/template-*.tpl; do
        count="$(grep -c '^VERSION=' "$f" || true)"
        assert_eq 1 "$count" "VERSION defined once in $(basename "$f")"
    done
    for f in "$SRC"/*.sh; do
        count="$(grep -c '^VERSION=' "$f" || true)"
        assert_eq 0 "$count" "VERSION not defined in fragment $(basename "$f")"
    done
    local v
    for v in K8S_SERIES_DEFAULT PAUSE_IMAGE IMAGE_REPO ENV_PROXY_FILE CNI_URL CNI_FLANNEL_TAG CNI_FLANNEL_SHA256 CNI_CALICO_TAG CNI_CALICO_SHA256 CALICO_URL LOG_DIR; do
        count="$(grep -rc "^$v=" "$SRC"/template-*.tpl "$SRC"/*.sh | awk -F: '{s+=$2} END{print s+0}')"
        assert_eq 1 "$count" "$v defined exactly once across templates and fragments"
    done
    if [ -f "$SRC/kvm-netguard.sh" ]; then
        func_names "$SRC/kvm-netguard.sh" | sort > "$TMP_DIR/ng-fn.txt"
        assert_eq 16 "$(wc -l < "$TMP_DIR/ng-fn.txt")" "kvm-netguard.sh has 16 functions (11 parity-checked + 5 helper/change-log)"
        cat "$SRC"/log.sh "$SRC"/kvm-common.sh "$SRC"/kvm-image-os.sh "$SRC"/kvm-inventory.sh "$SRC"/kvm-actions.sh \
            | sed -nE 's/^([A-Za-z_][A-Za-z0-9_]*)\(\) \{.*/\1/p' | sort > "$TMP_DIR/other-fn.txt"
        assert_rc0 "kvm-netguard.sh shares no function name with other fragments" test "$(comm -12 "$TMP_DIR/ng-fn.txt" "$TMP_DIR/other-fn.txt")" = ""
    fi
}

@test "t_generator_guards" {
    local work="$TMP_DIR/guard-tools" out="$TMP_DIR/guard-out"
    local rc prod
    cp -R "$ROOT/tools" "$work"
    mkdir -p "$out"
    prod="$(product_of deb)"
    echo 'PLACEHOLDER' > "$out/$prod"

    # 删掉片段：必须非零退出，且输出目录里的旧产物原样不动
    rm -f "$work/script-src/deb.sh"
    rc=0
    bash "$work/gen-setup.sh" deb --out "$out" >/dev/null 2>&1 || rc=$?
    if [ "$rc" -eq 0 ]; then
        echo "  FAIL [$BATS_TEST_DESCRIPTION] missing fragment causes non-zero exit" >&2
        return 1
    fi
    assert_eq "PLACEHOLDER" "$(cat "$out/$prod")" "missing fragment does not write partial product"

    # 恢复副本，改坏 deb 尾换行 / rhel CRLF：一次生成两个目标，各自都补齐换行并去 \r
    cp "$SRC/deb.sh" "$work/script-src/deb.sh"
    printf '%s' "$(cat "$work/script-src/deb.sh")" > "$work/script-src/deb.sh.tmp"
    mv "$work/script-src/deb.sh.tmp" "$work/script-src/deb.sh"
    sed -i 's/$/\r/' "$work/script-src/rhel.sh"
    assert_rc0 "generator succeeds with missing trailing newline / CRLF fragments" bash "$work/gen-setup.sh" deb rhel --out "$out"
    assert_rc0 "missing trailing newline does not glue lines" cmp -s "$SCRIPTS/$prod" "$out/$prod"
    assert_rc0 "CRLF fragment does not leak CR into product" cmp -s "$SCRIPTS/$PRODUCT_OF_RHEL" "$out/$PRODUCT_OF_RHEL"

    # 占位符拼错：非零退出
    sed -i 's/^@@DEB@@$/@@DEB_TYPO@@/' "$work/script-src/template-deb.tpl"
    rc=0
    bash "$work/gen-setup.sh" deb --out "$out" >/dev/null 2>&1 || rc=$?
    if [ "$rc" -eq 0 ]; then
        echo "  FAIL [$BATS_TEST_DESCRIPTION] misspelled placeholder causes non-zero exit" >&2
        return 1
    fi

    # 占位符不独占一行：非零退出
    cp "$SRC/template-deb.tpl" "$work/script-src/template-deb.tpl"
    sed -i 's/^@@DEB@@$/prefix @@DEB@@/' "$work/script-src/template-deb.tpl"
    rc=0
    bash "$work/gen-setup.sh" deb --out "$out" >/dev/null 2>&1 || rc=$?
    if [ "$rc" -eq 0 ]; then
        echo "  FAIL [$BATS_TEST_DESCRIPTION] inline placeholder causes non-zero exit" >&2
        return 1
    fi
}
