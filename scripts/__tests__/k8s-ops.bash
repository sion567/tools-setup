#!/usr/bin/env bash
# k8s-ops.sh 的单元测试：dnf/yum 代际识别与 exclude 绕过旗标。
# 全部走桩，不碰系统、不联网。运行: bash scripts/__tests__/run.sh k8s-ops
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
load_script k8s-ops.sh

export FAKE_DNF_VERSION
FAKE_CMDS="dnf"
PKG=dnf

stub dnf <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "${FAKE_DNF_VERSION:-4.20.0}"
EOF
# Fedora 41+ 的 yum 是 dnf5 的兼容别名，同样要有版本输出
stub yum <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "${FAKE_DNF_VERSION:-4.20.0}"
EOF

t_dnf_excl_dnf4() {
    PKG=dnf
    FAKE_DNF_VERSION="4.20.0"
    run_fn dnf_excl
    assert_eq "--disableexcludes=kubernetes" "$OUT" "dnf4 uses disableexcludes"
}

t_dnf_excl_dnf5() {
    PKG=dnf
    FAKE_DNF_VERSION="dnf5 version 5.4.3.0"
    run_fn dnf_excl
    assert_eq "--setopt=disable_excludes=kubernetes" "$OUT" "dnf5 uses setopt"
}

t_dnf_excl_yum_on_dnf5() {
    PKG=yum
    FAKE_DNF_VERSION="dnf5 version 5.4.3.0"
    run_fn dnf_excl
    assert_eq "--setopt=disable_excludes=kubernetes" "$OUT" "yum alias on dnf5 uses setopt"
    PKG=dnf
}

t_dnf_excl_yum_on_dnf4() {
    PKG=yum
    FAKE_DNF_VERSION="4.20.0"
    run_fn dnf_excl
    assert_eq "--disableexcludes=kubernetes" "$OUT" "yum alias on dnf4 keeps dnf4 flag"
    PKG=dnf
}

finish
