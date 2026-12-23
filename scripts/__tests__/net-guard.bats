#!/usr/bin/env bats
# setup-ip.sh 与 kvm-setup.sh 里的"确认或回滚"兜底原语是两份拷贝（脚本按单文件分发，
# 不引共享库）。这里保证它们逐字一致——改了一边忘另一边，测试当场红。
# 运行: bash scripts/__tests__/run.sh net-guard（WSL 下需已装 bats）

source "$BATS_TEST_DIRNAME/bats-helper.sh"

@test "t_net_guard_parity" {
    local GUARD_FNS="net_guard_on net_guard_schedule net_guard_pending net_guard_cancel net_guard_arm \
net_guard_applied net_guard_apply net_confirm_cmd net_rollback_cmd _net_guard_int net_guard_wait"

    bats_load_script setup-ip.sh
    # 名单按词拆开
    # shellcheck disable=SC2086
    declare -f $GUARD_FNS > "$TMP_DIR/guard-in-setup-ip.txt"
    bats_load_script kvm-setup.sh
    # 名单按词拆开
    # shellcheck disable=SC2086
    declare -f $GUARD_FNS > "$TMP_DIR/guard-in-kvm-setup.txt"

    assert_eq 11 "$(grep -c '^[a-z_]* ()' "$TMP_DIR/guard-in-kvm-setup.txt")" \
        "every guard function was found in kvm-setup.sh"
    assert_eq "$(cat "$TMP_DIR/guard-in-setup-ip.txt")" "$(cat "$TMP_DIR/guard-in-kvm-setup.txt")" \
        "the guard primitives are identical in setup-ip.sh and kvm-setup.sh (edit both or neither)"
}
