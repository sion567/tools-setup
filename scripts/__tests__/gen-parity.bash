#!/usr/bin/env bash
# ============================================================
# gen-parity.bash —— 生成物一致性与生成器防呆测试
#
# 测的是交付物（scripts/ 下生成后的脚本）与生成器本身：
#   * 重新生成到临时目录，与仓库产物逐字节比对；连跑两次结果相同
#   * 语法、无 \r、无残留 @@ 占位符、函数计数/查重/集合、顶层语句清单
#   * README 轻量检查、片段静态检查、生成器负向用例（只操作临时副本）
# 模板存在即视为已启用目标，A1 覆盖 deb/rhel，A2 自动覆盖三个。
# ============================================================
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
SRC="$ROOT/tools/script-src"
GEN="$ROOT/tools/gen-setup.sh"
SCRIPTS="$ROOT/scripts"

PRODUCT_OF_DEB="setup-deb.sh"
PRODUCT_OF_RHEL="setup-rhel.sh"
PRODUCT_OF_KVM="kvm-setup.sh"
ALL_SCRIPTS="setup-ip.sh setup-time.sh setup-proxy.sh setup-deb.sh setup-rhel.sh kvm-setup.sh k8s-ops.sh gen-images.sh check-images.sh export.sh import.sh setup-registry.sh setup-registry-client.sh push-images.sh sync-images.sh"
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

# ------------------------------------------------------------
t_gen_parity() {
    local out1="$TMP_DIR/gen1" out2="$TMP_DIR/gen2" t prod
    bash "$GEN" --out "$out1" >/dev/null 2>"$TMP_DIR/gen.err"
    assert_eq 0 "$?" "generator succeeds (stderr: $(cat "$TMP_DIR/gen.err"))"
    bash "$GEN" --out "$out2" >/dev/null 2>"$TMP_DIR/gen2.err"
    assert_eq 0 "$?" "second generator run succeeds"
    for t in "${ENABLED[@]}"; do
        prod="$(product_of "$t")"
        cmp -s "$SCRIPTS/$prod" "$out1/$prod"
        assert_eq 0 "$?" "$prod matches committed product byte-for-byte"
        cmp -s "$out1/$prod" "$out2/$prod"
        assert_eq 0 "$?" "$prod is deterministic across two runs"
    done
    # 未启用的目标不生成、不触碰
    [ -f "$SRC/template-kvm.tpl" ] || {
        [ ! -e "$out1/$PRODUCT_OF_KVM" ]
        assert_eq 0 "$?" "disabled target kvm is not generated"
    }
}

t_syntax_and_clean_bytes() {
    local t prod f
    for t in "${ENABLED[@]}"; do
        prod="$(product_of "$t")"
        bash -n "$SCRIPTS/$prod" 2>/dev/null
        assert_eq 0 "$?" "$prod passes bash -n"
        ! grep -q '@@' "$SCRIPTS/$prod"
        assert_eq 0 "$?" "$prod has no leftover @@ marker"
    done
    for f in "$SRC"/* "$SCRIPTS"/*.sh "$SCRIPTS/README.md"; do
        [ -f "$f" ] || continue
        ! grep -q $'\r' "$f"
        assert_eq 0 "$?" "LF only: $(basename "$f")"
    done
}

t_functions() {
    local t prod expected_list actual_list frag_list dup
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
            frag_list="$SRC/common.sh $SRC/$t.sh"
        else
            frag_list="$SRC"/kvm-*.sh
        fi
        cat $frag_list | sed -nE 's/^([A-Za-z_][A-Za-z0-9_]*)\(\) \{.*/\1/p' | sort > "$TMP_DIR/frag-fn-$t.txt"
        cmp -s "$TMP_DIR/frag-fn-$t.txt" "$TMP_DIR/fn-$t.txt"
        assert_eq 0 "$?" "$prod function set == fragment function set"
    done
    # 三份脚本与 setup-ip.sh 的函数定义数基线（单行函数也计入）
    assert_eq 45 "$(func_names "$SCRIPTS/$PRODUCT_OF_DEB" | wc -l)" "setup-deb.sh has 45 functions"
    assert_eq 48 "$(func_names "$SCRIPTS/$PRODUCT_OF_RHEL" | wc -l)" "setup-rhel.sh has 48 functions"
    if [ -f "$SRC/template-kvm.tpl" ]; then
        assert_eq 84 "$(func_names "$SCRIPTS/$PRODUCT_OF_KVM" | wc -l)" "kvm-setup.sh has 84 functions"
    fi
}

t_top_level() {
    local t prod vars v state trap_out ts_val backup_ok var_ok
    for t in "${ENABLED[@]}"; do
        prod="$(product_of "$t")"
        if [ "$t" = deb ]; then
            vars="K8S_SERIES_DEFAULT PAUSE_IMAGE IMAGE_REPO ENV_PROXY_FILE CNI_URL CALICO_URL HEARTBEAT_INTERVAL DOCKER_APT_KEYRING DOCKER_APT_SOURCES"
        elif [ "$t" = rhel ]; then
            vars="K8S_SERIES_DEFAULT PAUSE_IMAGE IMAGE_REPO ENV_PROXY_FILE CNI_URL CALICO_URL"
        else
            vars="TS BACKUP_DIR APP_DIR DEFAULT_OS_VARIANT IMG_BASE_TUNA IMG_BASE_NJU IMG_BASE_ALIYUN KVM_ENV_PROXY_FILE VM_DIR OS_RELEASE_FILE STDIN_SECRET_PREFIX RESULT_BEGIN RESULT_END INV_BEGIN STORAGE_BEGIN BRIDGES_BEGIN OSIDS_BEGIN SECTIONS_END SYSFS_NET NET_GUARD_UNIT NET_GUARD_DIR NET_GUARD NET_GUARD_SECS NET_GUARD_EXPORT_FNS NET_GUARD_EXPORT_VARS OSLIST_FILTER OSDB_MIN_FEDORA OSDB_RELEASE"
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
        bash -c 'DEBUG=1 source "$1"; [[ $- == *x* ]]' _ "$SCRIPTS/$prod" 2>/dev/null
        assert_eq 0 "$?" "$prod DEBUG=1 enables xtrace"
        # TS / BACKUP_DIR 时间戳归一化：kvm 每次 source 都执行 date
        if [ "$t" = kvm ] && [ -f "$SRC/template-kvm.tpl" ]; then
            [[ "$ts_val" =~ ^[0-9]{8}-[0-9]{6}$ ]]
            assert_eq 0 "$?" "kvm TS is a normalized timestamp"
            assert_eq 1 "$backup_ok" "kvm BACKUP_DIR derives from TS"
        fi
    done
}

t_readme() {
    local md="$SCRIPTS/README.md" name f
    ! grep -q $'\r' "$md"
    assert_eq 0 "$?" "scripts/README.md has no CR"
    for name in $ALL_SCRIPTS; do
        grep -qF "$name" "$md"
        assert_eq 0 "$?" "README mentions $name"
        [ -f "$SCRIPTS/$name" ]
        assert_eq 0 "$?" "script file exists: $name"
    done
    [ -f "$SCRIPTS/images.txt.example" ]
    assert_eq 0 "$?" "images.txt.example exists"
    [ ! -e "$SCRIPTS/images.txt" ]
    assert_eq 0 "$?" "images.txt is not committed"
}

t_static_fragments() {
    local f count
    ! grep -qE '\b(apt|apt-get|dnf|yum)\b' "$SRC/common.sh"
    assert_eq 0 "$?" "common.sh has no apt/dnf/yum commands"
    for f in "$SRC"/template-*.tpl; do
        count="$(grep -c '^VERSION=' "$f" || true)"
        assert_eq 1 "$count" "VERSION defined once in $(basename "$f")"
    done
    for f in "$SRC"/*.sh; do
        count="$(grep -c '^VERSION=' "$f" || true)"
        assert_eq 0 "$count" "VERSION not defined in fragment $(basename "$f")"
    done
    local v
    for v in K8S_SERIES_DEFAULT PAUSE_IMAGE IMAGE_REPO ENV_PROXY_FILE CNI_URL CALICO_URL; do
        count="$(grep -rc "^$v=" "$SRC"/template-*.tpl "$SRC"/*.sh | awk -F: '{s+=$2} END{print s+0}')"
        assert_eq 1 "$count" "$v defined exactly once across templates and fragments"
    done
    if [ -f "$SRC/kvm-netguard.sh" ]; then
        func_names "$SRC/kvm-netguard.sh" | sort > "$TMP_DIR/ng-fn.txt"
        assert_eq 13 "$(wc -l < "$TMP_DIR/ng-fn.txt")" "kvm-netguard.sh has 13 functions (11 parity-checked + 2 kvm-specific)"
        cat "$SRC"/kvm-common.sh "$SRC"/kvm-image-os.sh "$SRC"/kvm-inventory.sh "$SRC"/kvm-actions.sh \
            | sed -nE 's/^([A-Za-z_][A-Za-z0-9_]*)\(\) \{.*/\1/p' | sort > "$TMP_DIR/other-fn.txt"
        [ "$(comm -12 "$TMP_DIR/ng-fn.txt" "$TMP_DIR/other-fn.txt")" = "" ]
        assert_eq 0 "$?" "kvm-netguard.sh shares no function name with other fragments"
    fi
}

t_generator_guards() {
    local work="$TMP_DIR/guard-tools" out="$TMP_DIR/guard-out"
    local rc prod
    cp -R "$ROOT/tools" "$work"
    mkdir -p "$out"
    prod="$(product_of deb)"
    echo 'PLACEHOLDER' > "$out/$prod"

    # 删掉片段：必须非零退出，且输出目录里的旧产物原样不动
    rm -f "$work/script-src/deb.sh"
    bash "$work/gen-setup.sh" deb --out "$out" >/dev/null 2>&1
    rc=$?
    [ "$rc" -ne 0 ]
    assert_eq 0 "$?" "missing fragment causes non-zero exit"
    assert_eq "PLACEHOLDER" "$(cat "$out/$prod")" "missing fragment does not write partial product"

    # 恢复副本，改坏 deb 尾换行 / rhel CRLF：一次生成两个目标，各自都补齐换行并去 \r
    cp "$SRC/deb.sh" "$work/script-src/deb.sh"
    printf '%s' "$(cat "$work/script-src/deb.sh")" > "$work/script-src/deb.sh.tmp"
    mv "$work/script-src/deb.sh.tmp" "$work/script-src/deb.sh"
    sed -i 's/$/\r/' "$work/script-src/rhel.sh"
    bash "$work/gen-setup.sh" deb rhel --out "$out" >/dev/null 2>&1
    assert_eq 0 "$?" "generator succeeds with missing trailing newline / CRLF fragments"
    cmp -s "$SCRIPTS/$prod" "$out/$prod"
    assert_eq 0 "$?" "missing trailing newline does not glue lines"
    cmp -s "$SCRIPTS/$PRODUCT_OF_RHEL" "$out/$PRODUCT_OF_RHEL"
    assert_eq 0 "$?" "CRLF fragment does not leak CR into product"

    # 占位符拼错：非零退出
    sed -i 's/^@@DEB@@$/@@DEB_TYPO@@/' "$work/script-src/template-deb.tpl"
    bash "$work/gen-setup.sh" deb --out "$out" >/dev/null 2>&1
    rc=$?
    [ "$rc" -ne 0 ]
    assert_eq 0 "$?" "misspelled placeholder causes non-zero exit"

    # 占位符不独占一行：非零退出
    cp "$SRC/template-deb.tpl" "$work/script-src/template-deb.tpl"
    sed -i 's/^@@DEB@@$/prefix @@DEB@@/' "$work/script-src/template-deb.tpl"
    bash "$work/gen-setup.sh" deb --out "$out" >/dev/null 2>&1
    rc=$?
    [ "$rc" -ne 0 ]
    assert_eq 0 "$?" "inline placeholder causes non-zero exit"
}

finish
