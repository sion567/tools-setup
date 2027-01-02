#!/usr/bin/env bash
# ============================================================
# contract-tests.sh — 契约测试（§9，2027-01-01 台账）：在真发行版上验证
# 「桩上常年绿、真机翻过车」的包管理器行为。不靠桩、只读、不改系统配置
# （--setup-repo 例外：往 /etc/yum.repos.d 写一个带 exclude= 的临时 repo，用完即删）。
#
# 背景（0101 真机抓到的三条，都在 dnf 上）：
#   C1 exclude 版本锁  repo 文件里 exclude=kubelet kubeadm kubectl 时，不绕过就一行都查不到；
#      绕过旗标按代际分派：dnf4 --disableexcludes=kubernetes / dnf5 --setopt=disable_excludes=...
#   C2 列表升序        repoquery 的版本列表按升序返回（apt 的 madison 才是新到旧）——
#      取「最新版」必须 sort -V | tail -1，不能 tail -1 或 head -1
#   C3 dnf5 代际差异   dnf5 的 repoquery 没有 --showduplicates（默认列全部版本）；
#      --disableexcludes 旗标没了。dnf4 反之
#
# 用法：
#   bash tools/contract-tests.sh [--setup-repo] [--series v1.37] [--pkg dnf|yum]
#   --setup-repo   没有带 exclude= 的 kubernetes repo 时，临时建一个（需要网络）；
#                  不给则在缺 repo 时跳过 C1/C2（C3 照跑）
# 退出码：0 = 无 FAIL（SKIP 允许）；1 = 至少一条 FAIL。
# 强制口径（2027-01-02 拍板：条件强制）：动 dnf 查询 / excl_flags / repo 文件生成的改动必跑
# （真发行版 root，验收矩阵三台 dnf 机各跑一遍）；其余改动只提醒。
set -Eeuo pipefail

PG="${PKG:-dnf}"
SERIES="1.37"
SETUP_REPO=0
while [ $# -gt 0 ]; do
    case $1 in
        --setup-repo) SETUP_REPO=1 ;;
        --series) SERIES="${2#v}"; shift ;;
        --pkg) PG=$2; shift ;;
        -h|--help) sed -n '2,21p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) echo "unknown option: $1" >&2; exit 2 ;;
    esac
    shift
done

PASS=0; FAIL=0; SKIP=0
note() { printf '  %s\n' "$*"; }
report() { # $1=PASS|FAIL|SKIP $2=契约名 $3=说明
    case $1 in
        PASS) PASS=$((PASS + 1)); printf '[PASS] %s - %s\n' "$2" "$3" ;;
        FAIL) FAIL=$((FAIL + 1)); printf '[FAIL] %s - %s\n' "$2" "$3" ;;
        SKIP) SKIP=$((SKIP + 1)); printf '[SKIP] %s - %s\n' "$2" "$3" ;;
    esac
}

# dnf 代际（与脚本侧 dnf_major 同口径：dnf4 首行裸版本号，dnf5 是 "dnf5 version x.y"）
# 注意：不能用 `|| line=""` —— pipefail 下 `dnf --version | head -n1` 偶发 SIGPIPE(141)
# 会把已取到的首行清掉，间歇误判成 dnf4（P2，Fedora 实测 60 次错 3 次）；照 rhel.sh 用 `|| true`
dnf_gen() {
    local line major=4
    line=$(LC_ALL=C "$PG" --version 2>/dev/null | head -n1) || true
    if [[ $line =~ [Vv]ersion[[:space:]]+([0-9]+) ]]; then
        major=${BASH_REMATCH[1]}
    elif [[ $line =~ ^[[:space:]]*([0-9]+) ]]; then
        major=${BASH_REMATCH[1]}
    fi
    echo "$major"
}

excl_flags() { # $1=repo id（缺省 kubernetes，与脚本侧 k8s_repo 的 repo id 同款）
    local id="${1:-kubernetes}"
    if [ "$(dnf_gen)" -ge 5 ]; then
        echo "--setopt=disable_excludes=$id"
    else
        echo "--disableexcludes=$id"
    fi
}

# 找一个 exclude= 里带 kubeadm 的 repo：输出 "文件路径|repo_id"
# （repo_id 取该 exclude= 所在 section；查询限定到这个 id，别的 repo 也提供 kubeadm 时不会误报）
find_excluded_repo() {
    local f id
    for f in /etc/yum.repos.d/*.repo; do
        [ -f "$f" ] || continue
        id=$(awk '
            /^\[/ { sec = $0; sub(/^\[/, "", sec); sub(/\].*$/, "", sec) }
            /^[[:space:]]*exclude[[:space:]]*=.*kubeadm/ { print sec; exit }
        ' "$f" || true)
        if [ -n "$id" ]; then
            printf '%s|%s\n' "$f" "$id"
            return 0
        fi
    done
    return 0
}

# 临时建一个带 exclude= 的 kubernetes repo（C1/C2 需要它；用完删除）。
# gpgcheck=0：这是一次性测试 repo（签名链路不是本契约的对象）；查询时用
# --disablerepo/--enablerepo 把它隔离出来，否则宿主机上现存的 kubernetes repo
# 会混进结果（0101 实测：v1.37 临时 repo 被 v1.38 现存 repo 的 1.38.0 盖掉）。
# exclude= 必须带上（C1 的测试对象）；repo id 用 contract-kubernetes，
# bypass 旗标按 SCOPE_REPO_ID 传同一个 id —— --disableexcludes= 的参数是 repo id，
# 写死 kubernetes 时对不上临时 repo 的 id，绕过会静默失效（实测踩过）。
setup_repo() {
    local base="https://pkgs.k8s.io/core:/stable:/v${SERIES}/rpm"
    local f=/etc/yum.repos.d/contract-tests-kubernetes.repo
    echo "[setup] writing $f (baseurl $base)"
    mkdir -p /etc/yum.repos.d
    cat > "$f" <<EOF
[contract-kubernetes]
name=Kubernetes contract-tests
baseurl=$base/
enabled=1
gpgcheck=0
exclude=kubelet kubeadm kubectl cri-tools
EOF
    "$PG" --quiet makecache || {
        echo "[setup] makecache failed - network reachable?" >&2
        return 1
    }
}

# repoquery kubeadm 的全部 evr（去重：dnf5 会把所有架构各列一行）。
# $1=repo scope（临时 repo 时隔离到它；用现存 repo 时空串） $2=额外旗标
query_versions() {
    # shellcheck disable=SC2086
    "$PG" --quiet repoquery $1 $2 --queryformat='%{evr}\n' kubeadm 2>&1 || true
}

TMP_REPO=""
cleanup() {
    if [ -n "$TMP_REPO" ] && [ -f "$TMP_REPO" ]; then
        rm -f "$TMP_REPO"
        echo "[cleanup] removed $TMP_REPO"
    fi
}
trap cleanup EXIT

echo "== contract-tests: $(dnf_gen) generation ($PG), $(grep -m1 PRETTY_NAME /etc/os-release 2>/dev/null || echo 'unknown os') =="

REPO=""
SCOPE=""
REPO_ID="kubernetes"
found=$(find_excluded_repo)
if [ -n "$found" ]; then
    REPO=${found%%|*}
    REPO_ID=${found#*|}
    # 只查这个 repo（别的 repo 也提供 kubeadm 时不会误报「repo no longer locks versions」）
    SCOPE="--disablerepo=* --enablerepo=$REPO_ID"
fi
if [ "$SETUP_REPO" -eq 1 ]; then
    # --setup-repo：不管现成 repo，强制建一个指定 --series 的临时 repo（C2 需要指定
    # 系列里的多个补丁版；现存 repo 可能只有一个版本或别的系列）。用完即删。
    if setup_repo; then
        REPO=/etc/yum.repos.d/contract-tests-kubernetes.repo
        TMP_REPO="$REPO"
        SCOPE="--disablerepo=* --enablerepo=contract-kubernetes"
        REPO_ID="contract-kubernetes"
    fi
fi

# ---------- C1: exclude 版本锁 + 按代际绕过 ----------
if [ -z "$REPO" ]; then
    report SKIP "C1 exclude-bypass" "no repo with exclude=kubeadm in /etc/yum.repos.d (run with --setup-repo)"
else
    # 只认版本行（^数字）：dnf 的报错文本（网络不通/旗标不认识）不能当查询结果
    raw_bypassed=$(query_versions "$SCOPE" "$(excl_flags "$REPO_ID")")
    bypassed=$(printf '%s\n' "$raw_bypassed" | awk '/^[0-9]/ {print; exit}')
    raw_blocked=$(query_versions "$SCOPE" "")
    blocked=$(printf '%s\n' "$raw_blocked" | awk '/^[0-9]/ {print; exit}')
    if [ -z "$bypassed" ]; then
        errline=$(printf '%s\n' "$raw_bypassed" | grep -m1 . || true)
        report FAIL "C1 exclude-bypass" "bypassed query returned nothing (${errline:-no output}; repo unreachable or exclude flag wrong for gen $(dnf_gen)?)"
    elif [ -n "$blocked" ]; then
        report FAIL "C1 exclude-bypass" "query WITHOUT bypass returned '$blocked' - repo no longer locks versions? C1 cannot be exercised"
    else
        report PASS "C1 exclude-bypass" "bypassed=$(printf '%s' "$bypassed" | cut -c1-40)... ; without bypass: 0 rows"
    fi
fi

# ---------- C2: 版本列表升序（取最新要 sort -V | tail -1） ----------
if [ -z "$REPO" ]; then
    report SKIP "C2 ascending-order" "needs the excluded kubernetes repo (see C1)"
else
    if [ "$(dnf_gen)" -ge 5 ]; then
        raw=$(query_versions "$SCOPE" "$(excl_flags "$REPO_ID")")          # dnf5 默认列全部版本
    else
        raw=$(query_versions "$SCOPE" "--showduplicates $(excl_flags "$REPO_ID")")  # dnf4 要显式要求全部
    fi
    # 按原始输出顺序去重（不 sort -u，否则把「顺序」丢了），只留版本行（^数字）
    listed=$(printf '%s\n' "$raw" | awk '/^[0-9]/ && !seen[$0]++')
    count=$(printf '%s\n' "$listed" | grep -c . || true)
    if [ "$count" -lt 2 ]; then
        report SKIP "C2 ascending-order" "repo only has $count distinct version(s) - cannot exercise ordering (raw: $(printf '%s\n' "$raw" | grep -m1 . || true))"
    else
        if [ "$listed" = "$(printf '%s\n' "$listed" | LC_ALL=C sort -V)" ]; then
            report PASS "C2 ascending-order" "$count distinct versions listed ascending; latest=$(printf '%s\n' "$listed" | tail -1)"
        else
            report FAIL "C2 ascending-order" "repoquery no longer lists ascending - resolve_series_version's sort -V | tail -1 keeps working, but update the documented fact"
        fi
    fi
fi

# ---------- C3: dnf5 代际差异（--showduplicates 与 --disableexcludes） ----------
gen=$(dnf_gen)
showdup_rc=0
"$PG" --quiet repoquery --showduplicates --queryformat='%{evr}\n' kubeadm >/dev/null 2>&1 || showdup_rc=$?
if [ "$gen" -ge 5 ]; then
    if [ "$showdup_rc" -ne 0 ]; then
        report PASS "C3 dnf5-generation" "repoquery --showduplicates rejected on dnf$gen (expected)"
    else
        report FAIL "C3 dnf5-generation" "repoquery --showduplicates SUCCEEDED on dnf$gen - generation fact changed, check k8s-ops.sh"
    fi
else
    if [ "$showdup_rc" -eq 0 ]; then
        report PASS "C3 dnf5-generation" "repoquery --showduplicates accepted on dnf$gen (expected)"
    else
        report FAIL "C3 dnf5-generation" "repoquery --showduplicates failed on dnf$gen (rc=$showdup_rc) - dnf4 fact changed?"
    fi
fi

echo "== summary: PASS=$PASS FAIL=$FAIL SKIP=$SKIP =="
[ "$FAIL" -eq 0 ]
