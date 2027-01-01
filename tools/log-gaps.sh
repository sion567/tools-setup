#!/usr/bin/env bash
# ============================================================
# log-gaps.sh —— 日志缺口盘点与棘轮
#
# 用法: bash tools/log-gaps.sh                  打印每个脚本的缺口表
#       bash tools/log-gaps.sh --list-unwrapped  另列出到现在还没有计时 / 心跳包装的出网命令（文件:行）
#       bash tools/log-gaps.sh --check          与 scripts/__tests__/log-gaps.baseline 比较：
#                                               「坏」指标只许下降，「好」指标只许上升，否则非零退出
#       bash tools/log-gaps.sh --update         用当前结果覆盖基线（修好一批后跑一次并一起提交）
#
# 指标都是按行扫描得到的量级数据（不看语义），回答「接入到哪了、有没有回退」：
#   swallow      函数体内把输出丢给 /dev/null 的行
#   full         其中 stdout / stderr 都丢掉的行
#   ortrue       「|| true」的行
#   unlogged     改了系统却一条输出都没有的函数（改系统的命令清单见 MUT_RE，是启发式）
#   outbound     出网命令所在的行
#   unwrapped    出网行里，既不在包装器调用行上、所在函数也没被 log_cmd / log_net / log_try /
#                run_with_heartbeat / retry_run 包住的（目标是 0：每个出网动作都有起止与耗时）
#   logcalls     用了日志模块的行（只许涨）
#   init/die/err main() 里有 log_init；die / on_error 接了钩子（1 = 是）
# 生成物（setup-deb / setup-rhel / kvm-setup）按 scripts/ 下的产物统计，和分发出去的一致。
# 扫描会跳过注释和 heredoc 正文。
# ============================================================
set -Eeuo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BASE="$ROOT/scripts/__tests__/log-gaps.baseline"
# shellcheck disable=SC2016
FILES="$(ls "$ROOT"/scripts/*.sh | LC_ALL=C sort)"

mode="${1:-}"
LIST=0
case "$mode" in
    --list-unwrapped) LIST=1 ;;
    ''|--check|--update) ;;
    *) echo "usage: bash tools/log-gaps.sh [--list-unwrapped|--check|--update]" >&2; exit 2 ;;
esac

# 被包装器调用的函数名（包装行上的每个词，只要是本仓库定义过的函数，都算）
# 词尾的 ; ) | & 一并剥掉：`if ! log_cmd "…" wait_xxx; then` 这种写在条件位置上的包装调用，
# 末尾带分号的函数名此前认不出来，被包的函数照样算「未包装」（2027-01-01 wait_k8s_apiserver_back 撞上）
WRAPPED="$(awk -v q="'" '
    FNR == 1 { n = split(files, fl, "\n"); for (i = 1; i <= n; i++) while ((getline l < fl[i]) > 0) if (match(l, /^[A-Za-z_][A-Za-z0-9_]*\(\) *\{/)) { f = substr(l, 1, RLENGTH); sub(/\(\).*/, "", f); known[f] = 1 } }
    /log_(cmd|net|try)[[:space:]]|run_with_heartbeat[[:space:]]|retry_run(_to)?[[:space:]]/ {
        for (i = 1; i <= NF; i++) { t = $i; gsub(/["\\;)|&]/, "", t); gsub(q, "", t); if (t in known) hit[t] = 1 }
    }
    END { for (t in hit) printf "%s ", t }
' files="$FILES" $FILES)"

scan() { # $1=1 时把未包装的出网行按「文件:行」列出来
    awk -v wrapped="$WRAPPED" -v list="$1" -v q="'" '
        function flush_fn() {
            if (fn != "" && f_mut > 0 && f_log == 0) unlogged++
            f_mut = 0; f_log = 0
        }
        function flush() {
            flush_fn()
            printf "%-24s %8d %6d %7d %9d %9d %11d %10d %5d %5d %5d\n", file, swallow, full, ortrue, unlogged, outbound, unwrapped, logcalls, init, dieh, errh
            ts += swallow; tf += full; to += ortrue; tu += unlogged; tb += outbound; tw += unwrapped; tl += logcalls
            ti += init; td += dieh; te += errh; tn++
        }
        function heredoc_name(line,    rest, i, m) {   # 一行里最后一个 << 名称（没有则空串）；忽略 <<< 和位移
            rest = line; m = ""
            while ((i = index(rest, "<<")) > 0) {
                rest = substr(rest, i + 2)
                if (substr(rest, 1, 1) == "<") { rest = substr(rest, 2); continue }
                if (match(rest, hd_re)) { m = substr(rest, 1, RLENGTH); gsub(/^-/, "", m); gsub(q, "", m) }
            }
            return m
        }
        BEGIN {
            n = split(wrapped, w, " "); for (i = 1; i <= n; i++) if (w[i] != "") isw[w[i]] = 1
            hd_re = "^-?" q "?[A-Za-z_][A-Za-z0-9_]*" q "?"
            MUT_RE = "nmcli|virsh|systemctl[[:space:]]+(restart|start|stop|enable|disable|daemon-reload|mask|unmask|reload)|\
^(apt-get|apt)[[:space:]]+install|(apt-get|apt)[[:space:]]+install|(dnf|yum)[[:space:]].*install|\
(^|[^[:alnum:]_])(rm|mv|cp|mkdir|chmod|chown|ln|tee|truncate)[[:space:]]+-|write_file|cat[[:space:]]+[24&]?[>]|\
>[[:space:]]*\"?\\$?[A-Za-z_{]*(/etc/|/usr/|/var/)|sysctl[[:space:]]+-w|timedatectl[[:space:]]+set|useradd|groupadd|\
kubectl[[:space:]]+(apply|create|delete|patch|edit|label|annotate|taint|cordon|uncordon|drain)|\
kubeadm[[:space:]]+(init|reset|join|upgrade)|crictl[[:space:]]+(rmi|pullo)"
            LOG_RE = "echo[[:space:]]|printf[[:space:]]|log_(cmd|net|try|probe|swallow|chg|info|ok|warn|error|diag)|\
(^|[^[:alnum:]_])(ok|warn|err|info|log|die)[[:space:]]|\\\$\{?(GREEN|RED|YELLOW|NC)"
            OUT_RE = "curl[[:space:]]|wget[[:space:]]|wget_for_url|proxy_route_wget|ctr[[:space:]].*[[:space:]]pull|\
crictl[[:space:]].*[[:space:]]pull|docker[[:space:]].*[[:space:]]pull|skopeo[[:space:]]|\
apt-get[[:space:]]+(install|update)|apt[[:space:]]+(install|update)|(dnf|yum)[[:space:]]+-y[[:space:]]+(install|upgrade)|\
kubeadm[[:space:]]+(init|upgrade apply)"
            # 只是提到命令、并没有执行它的行：echo/printf 文案、need_cmd、command -v、字符串赋值
            NOTCMD_RE = "^[[:space:]]*(echo|printf)[[:space:]]|need_cmd[[:space:]]|command[[:space:]]+-v[[:space:]]|^[[:space:]]*[A-Za-z_][A-Za-z0-9_]*=[" q "]"
            WRAP_RE = "log_(cmd|net|try)[[:space:]]|run_with_heartbeat[[:space:]]|retry_run(_to)?[[:space:]]"
            printf "%-24s %8s %6s %7s %9s %9s %11s %10s %5s %5s %5s\n", "script", "swallow", "full", "||true", "unlogged", "outbound", "unwrapped", "logcalls", "init", "die", "err"
        }
        FNR == 1 { if (NR > 1) flush(); file = FILENAME; sub(/.*\//, "", file); sub(/\.sh$/, "", file); fn = ""; infn = 0; hd = ""
                    swallow = 0; full = 0; ortrue = 0; unlogged = 0; outbound = 0; unwrapped = 0; logcalls = 0; init = 0; dieh = 0; errh = 0; f_mut = 0; f_log = 0 }
        hd != "" { if ($0 == hd) hd = ""; next }          # heredoc 正文：跳过
        /^[[:space:]]*#/ { next }                           # 注释：跳过（heredoc 起始行不能是注释，先判 heredoc）
        {
            code = $0
            h = heredoc_name(code)
            if (h != "") hd = h
        }
        /^[A-Za-z_][A-Za-z0-9_]*\(\) *\{/ {
            if ($0 ~ /\}[[:space:]]*$/) next                  # 单行函数（ok() { echo …; }）：同一行就闭合了
            if (!infn) { fn = $0; sub(/\(\).*/, "", fn); infn = 1 }
            next
        }
        infn && /^}/ { flush_fn(); fn = ""; infn = 0; next }
        infn {
            if (fn ~ /^_?log_/) next                       # 日志模块自身（内嵌的 log_* / _log_*）不计
            if (code ~ />[[:space:]]*\/dev\/null/) { swallow++; if (code ~ />[[:space:]]*\/dev\/null[[:space:]]+2>&1|&>[[:space:]]*\/dev\/null/) full++ }
            if (code ~ /\|\|[[:space:]]*true/) ortrue++
            if (code ~ MUT_RE) f_mut++
            if (code ~ LOG_RE) f_log++
            if (code ~ /log_(cmd|net|try|probe|swallow|chg|info|ok|warn|error|diag)[[:space:]]|run_with_heartbeat[[:space:]]/) logcalls++
            if (code ~ OUT_RE && code !~ NOTCMD_RE) {
                outbound++
                if (code !~ WRAP_RE && !(fn in isw)) { unwrapped++; if (list == "1") lst[++nl] = sprintf("  %-20s %5d  %-28s %s", file, FNR, fn, code) }
            }
            if (fn == "main" && code ~ /^[[:space:]]+log_init[[:space:]]/) init = 1
            if (fn == "die" && code ~ /log_on_die[[:space:]]/) dieh = 1
            if (fn == "on_error" && code ~ /log_on_error[[:space:]]/) errh = 1
        }
        END {
            if (NR > 0) flush()
            printf "%-24s %8d %6d %7d %9d %9d %11d %10d %5d %5d %5d\n", "TOTAL (" tn ")", ts, tf, to, tu, tb, tw, tl, ti, td, te
            if (list == "1" && nl > 0) {
                printf "\n%-22s %5s  %-28s %s\n", "unwrapped outbound", "line", "function", "command"
                for (i = 1; i <= nl; i++) printf "%s\n", lst[i]
            }
        }
    ' $FILES
}

raw="$(scan "${LIST:-0}")"

case "$mode" in
    --check)
        [ -f "$BASE" ] || { echo "[ERROR] baseline missing: $BASE (run: bash tools/log-gaps.sh --update)" >&2; exit 2; }
        printf '%s\n' "$raw" | awk -v base="$BASE" '
            NR == 1 || /^TOTAL/ { next }
            function bad(m) { return m == "swallow" || m == "full" || m == "ortrue" || m == "unlogged" || m == "unwrapped" }
            { cur[$1, "swallow"] = $2; cur[$1, "full"] = $3; cur[$1, "ortrue"] = $4; cur[$1, "unlogged"] = $5; cur[$1, "outbound"] = $6
              cur[$1, "unwrapped"] = $7; cur[$1, "logcalls"] = $8; cur[$1, "init"] = $9; cur[$1, "die"] = $10; cur[$1, "err"] = $11; seen[$1] = 1 }
            END {
                while ((getline line < base) > 0) {
                    if (line == "" || line ~ /^#/) continue
                    split(line, f, /[[:space:]]+/); key = f[1] SUBSEP f[2]; basev[key] = f[3] + 0; metric[f[2]] = 1; anybase = 1
                }
                if (!anybase) { print "[ERROR] baseline is empty"; exit 2 }
                n = 0
                for (k in cur) {
                    split(k, p, SUBSEP); m = p[2]
                    if (!((p[1] SUBSEP m) in basev)) continue          # 新指标 / 新脚本：只提示，不判失败
                    v = cur[k] + 0; b = basev[k]
                    if (bad(m) ? v > b : v < b) { printf "[FAIL] %-22s %-10s %d -> %d (%s)\n", p[1], m, b, v, bad(m) ? "got worse" : "regressed"; n++ }
                }
                if (n > 0) { printf "%d metric(s) worse than %s — fix them, or if the change is intended run: bash tools/log-gaps.sh --update\n", n, base; exit 1 }
                print "[ok] log gaps: no metric is worse than the baseline"
            }'
        ;;
    --update)
        mkdir -p "$(dirname "$BASE")"
        { echo "# log-gaps.sh 的基线：bash tools/log-gaps.sh --update 生成，--check 用来卡「只降不升」。"
          echo "# 格式：<脚本> <指标> <值>。改好一批后重新生成并一起提交。"
          printf '%s\n' "$raw" | awk 'NR > 1 && !/^TOTAL/ {
              n = split("swallow full ortrue unlogged outbound unwrapped logcalls init die err", m, " ")
              for (i = 1; i <= n; i++) printf "%s %s %s\n", $1, m[i], $(i + 1) }'
        } > "$BASE"
        echo "[ok] baseline written: ${BASE#$ROOT/} ($(grep -vc '^#' "$BASE") lines)"
        ;;
    *)
        printf '%s\n' "$raw"
        ;;
esac
