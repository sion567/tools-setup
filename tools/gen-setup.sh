#!/usr/bin/env bash
# ============================================================
# gen-setup.sh —— 从 tools/script-src/ 生成自包含装机脚本
#
# 用法:
#   bash tools/gen-setup.sh [deb rhel kvm] [--out DIR]
#
# 不带目标时处理所有存在模板的目标；未启用（无模板）的目标不生成、不校验、
# 不触碰产物。--out DIR 用于测试，把产物写到临时目录而不污染 scripts/。
# 纯文本替换，无业务逻辑；产物头注释写明自动生成、请勿手改。
# ============================================================
set -Eeuo pipefail

die() { echo "[ERROR] gen-setup.sh: $*" >&2; exit 1; }

TOOL_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SRC_DIR="$TOOL_DIR/script-src"
OUT_DEFAULT="$(cd "$TOOL_DIR/.." && pwd)/scripts"

targets=()
out_dir=""
while [ $# -gt 0 ]; do
    case "$1" in
        --out)
            [ $# -ge 2 ] || die "--out requires DIR"
            out_dir="$2"; shift 2 ;;
        --out=*)
            out_dir="${1#--out=}"; shift ;;
        deb|rhel|kvm)
            targets+=("$1"); shift ;;
        *)
            die "unknown argument: $1" ;;
    esac
done

[ -n "$out_dir" ] || out_dir="$OUT_DEFAULT"
mkdir -p "$out_dir"
OUT_DIR="$(cd "$out_dir" && pwd)"
cd "$SRC_DIR"

# 模板存在即视为已启用目标
if [ ${#targets[@]} -eq 0 ]; then
    for t in deb rhel kvm; do
        [ -f "template-$t.tpl" ] && targets+=("$t")
    done
fi
[ ${#targets[@]} -gt 0 ] || die "no enabled target template found in $SRC_DIR"

TMP_GEN="$OUT_DIR/.gen-setup.tmp"
trap 'rm -rf "$TMP_GEN"' EXIT
mkdir -p "$TMP_GEN"

product_name() { # deb|rhel|kvm -> 产物文件名
    case "$1" in
        deb) echo "setup-deb.sh" ;;
        rhel) echo "setup-rhel.sh" ;;
        kvm) echo "kvm-setup.sh" ;;
        *) die "unknown target: $1" ;;
    esac
}

frag_of() { # @@KVM_IMAGE_OS@@ -> kvm-image-os.sh
    local name="${1#@@}"; name="${name%@@}"
    name="${name,,}"          # bash 4+ 内置改小写，避免 fork tr
    echo "${name//_/-}.sh"
}

# 一次 awk 批量去行尾 \r 并强制补末尾换行（print 保证末尾换行，防 sed r 粘连；
# Git Bash 下逐文件起 sed/awk 的进程启动开销远大于 awk 本身，勿改回 Bash 逐行循环）
normalize_lf_files() { # $1=输出名前缀（空=原文件名），其余=待规范化文件（相对 SRC_DIR）
    local prefix="$1"; shift
    [ $# -gt 0 ] || return 0
    awk -v tmp="$TMP_GEN" -v prefix="$prefix" '
        FNR == 1 {
            n = split(FILENAME, p, "/")
            out = tmp "/" prefix p[n]
            printf "" > out
        }
        { sub(/\r$/, ""); print > out }
    ' "$@"
}

tpls=()
for target in "${targets[@]}"; do
    tpl="template-$target.tpl"
    [ -f "$tpl" ] || die "target '$target' is not enabled (missing $tpl)"
    tpls+=("$tpl")
    : > "$TMP_GEN/$tpl"   # 空模板时 awk 不会触发 FNR==1，先建空产物
done
normalize_lf_files "" "${tpls[@]}"

# 先盘点所有目标的占位符与片段，再一次性规范化片段（同一片段只处理一次）
frags=()
seen_frags=" "
for target in "${targets[@]}"; do
    tpl="template-$target.tpl"
    # 模板里含 @@ 的行必须独占一个占位符，否则 sed r 会把原行文字留下
    ph_names=()
    while IFS= read -r line; do
        case "$line" in
            *'@@'*)
                [[ "$line" =~ ^@@[A-Za-z0-9_]+@@$ ]] \
                    || die "$tpl: placeholder line must be exactly @@NAME@@: $line"
                ph="${line#@@}"; ph_names+=("${ph%@@}") ;;
        esac
    done < "$TMP_GEN/$tpl"

    # 跑 sed 前逐个检查片段存在且非空（GNU sed r 对缺失文件静默当空文件、退出码仍为 0）
    sed_script="$TMP_GEN/$target.sed"
    : > "$sed_script"
    for ph in "${ph_names[@]}"; do
        frag="$(frag_of "@@$ph@@")"
        [ -s "$frag" ] || die "$tpl: missing or empty fragment: $frag"
        case "$seen_frags" in
            *" $frag "*) ;;
            *) seen_frags+="$frag "; frags+=("$frag") ;;
        esac
        printf '/^@@%s@@$/r %s\n/^@@%s@@$/d\n' "$ph" "$TMP_GEN/norm-$frag" "$ph" >> "$sed_script"
    done
done
normalize_lf_files "norm-" "${frags[@]}"

products=()
product_paths=()
for target in "${targets[@]}"; do
    tpl="template-$target.tpl"
    product="$(product_name "$target")"
    (cd "$TMP_GEN" && sed -f "$target.sed" "$tpl" > "$product")
    products+=("$product")
    product_paths+=("$TMP_GEN/$product")
done

# 产物不得残留 @@ 占位符（一次 grep 查全部，命中才报错）
marker_hits="$(grep -l '@@' "${product_paths[@]}" 2>/dev/null || true)"
if [ -n "$marker_hits" ]; then
    hit="${marker_hits%%$'\n'*}"
    die "${hit##*/}: unresolved placeholder marker '@@' in generated output"
fi
for product in "${products[@]}"; do
    bash -n "$TMP_GEN/$product" || die "$product: bash -n failed"
done

# 本次目标的产物全部通过语法检查后，沿用旧权限再统一原子替换
# 内容未变时不覆盖，避免无谓的 mtime 变化（也让 cargo build.rs 不会反复重跑）
for product in "${products[@]}"; do
    if [ -f "$OUT_DIR/$product" ] && cmp -s "$TMP_GEN/$product" "$OUT_DIR/$product"; then
        continue
    fi
    if [ -f "$OUT_DIR/$product" ]; then
        chmod --reference="$OUT_DIR/$product" "$TMP_GEN/$product"
    fi
    mv -f "$TMP_GEN/$product" "$OUT_DIR/$product"
done
