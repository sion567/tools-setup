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
    echo "$(echo "$name" | tr '[:upper:]' '[:lower:]' | tr '_' '-').sh"
}

products=()
for target in "${targets[@]}"; do
    tpl="template-$target.tpl"
    [ -f "$tpl" ] || die "target '$target' is not enabled (missing $tpl)"

    # 去 \r 并强制补末尾换行；awk 1 保证末尾有换行，防止 sed r 把片段与下一行粘起来
    sed 's/\r$//' "$tpl" | awk 1 > "$TMP_GEN/$target.tpl"

    # 模板里含 @@ 的行必须独占一个占位符，否则 sed r 会把原行文字留下
    ph_names=()
    while IFS= read -r line; do
        case "$line" in
            *'@@'*)
                [[ "$line" =~ ^@@[A-Za-z0-9_]+@@$ ]] \
                    || die "$tpl: placeholder line must be exactly @@NAME@@: $line"
                ph="${line#@@}"; ph_names+=("${ph%@@}") ;;
        esac
    done < "$TMP_GEN/$target.tpl"

    # 跑 sed 前逐个检查片段存在且非空（GNU sed r 对缺失文件静默当空文件、退出码仍为 0）
    sed_script="$TMP_GEN/$target.sed"
    : > "$sed_script"
    idx=0
    for ph in "${ph_names[@]}"; do
        frag="$(frag_of "@@$ph@@")"
        [ -s "$frag" ] || die "$tpl: missing or empty fragment: $frag"
        norm="$TMP_GEN/frag_${target}_${idx}"
        sed 's/\r$//' "$frag" | awk 1 > "$norm"
        printf '/^@@%s@@$/r %s\n/^@@%s@@$/d\n' "$ph" "$norm" "$ph" >> "$sed_script"
        idx=$((idx + 1))
    done

    product="$(product_name "$target")"
    (cd "$TMP_GEN" && sed -f "$target.sed" "$target.tpl" > "$product")
    if grep -q '@@' "$TMP_GEN/$product"; then
        die "$product: unresolved placeholder marker '@@' in generated output"
    fi
    bash -n "$TMP_GEN/$product" || die "$product: bash -n failed"
    products+=("$product")
done

# 本次目标的产物全部通过语法检查后，沿用旧权限再统一原子替换
for product in "${products[@]}"; do
    if [ -f "$OUT_DIR/$product" ]; then
        chmod --reference="$OUT_DIR/$product" "$TMP_GEN/$product"
    fi
    mv -f "$TMP_GEN/$product" "$OUT_DIR/$product"
done
