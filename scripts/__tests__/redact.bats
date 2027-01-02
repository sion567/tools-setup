#!/usr/bin/env bats
# redact.sh 的单元测试：脱敏规则（URL 口令 / password|token|secret 等键值 /
# Authorization Bearer / IP 稳定占位）与文件输出行为，全部走临时目录，不碰系统。
# 运行: bash scripts/__tests__/run.sh redact
source "$BATS_TEST_DIRNAME/bats-helper.sh"
bats_load_script redact.sh

# ---------- 脱敏规则（stdin -> stdout，经 run_fn 捕获） ----------

@test "t_redact_masks_proxy_url_credentials" {
    OUT=$(printf 'Using proxy from /etc/environment: http://svc-user:S3cret!pass@10.0.0.5:3128\n' | redact_stream)
    assert_contains "http://REDACTED" "$OUT" "URL 里的用户名口令被打码"
    assert_eq 0 "$(printf '%s\n' "$OUT" | grep -ci 'svc-user\|S3cret')" "原始凭据不残留"
}

@test "t_redact_masks_secret_key_values" {
    OUT=$(printf 'password=hunter2\nlogin pass : hunter2\ntoken: eyJhbGciOiJIUzI1\nsecret = "top-secret"\napi_key=abc123\nprivate-key: MIIEvQ\n' | redact_stream)
    assert_eq 0 "$(printf '%s\n' "$OUT" | grep -ci 'hunter2\|eyJhbGciOiJIUzI1\|top-secret\|abc123\|MIIEvQ')" "值全部打码"
    assert_contains "password=REDACTED" "$OUT" "password= 形态"
    assert_contains "pass : REDACTED" "$OUT" "login pass : 形态（脚本日志同款）"
    assert_contains "token: REDACTED" "$OUT" "token: 形态"
    assert_contains "secret = REDACTED" "$OUT" "secret = \"...\" 形态（值打码）"
    assert_contains "api_key=REDACTED" "$OUT" "api_key= 形态"
    assert_contains "private-key: REDACTED" "$OUT" "private-key: 形态"
}

@test "t_redact_masks_bearer_tokens" {
    OUT=$(printf 'Authorization: Bearer eyJhbGciOiJIUzI1NiJ9.abc.def\n' | redact_stream)
    assert_contains "Bearer REDACTED" "$OUT" "Bearer 后的 token 打码"
    assert_eq 0 "$(printf '%s\n' "$OUT" | grep -c 'eyJhbGciOiJIUzI1NiJ9')" "token 不残留"
}

@test "t_redact_masks_review_gap_patterns" {
    OUT=$(printf 'password = "Correct Horse Battery Staple"\nkubeadm join --token abcdef.0123456789abcdef --password S3cret\nsshpass -p S3cret ssh root@h\nAuthorization: Basic dXNlcjpwYXNz\nProxy-Authorization: Basic cHJveHk=\n    client-key-data: LS0tLS1CRUdJTiBSU0E=\npassphrase: id_rsa_phrase\n' | redact_stream)
    assert_eq 0 "$(printf '%s\n' "$OUT" | grep -ci 'Correct\|Battery\|Staple\|abcdef\.\|S3cret\|dXNlcjpwYXNz\|cHJveHk=\|LS0tLS1CRUdJTiBSU0E\|id_rsa_phrase')" "值全部打码"
    assert_contains "password = REDACTED" "$OUT" "带引号的多词口令整段打码"
    assert_contains -- "--token REDACTED" "$OUT" "空格分隔的 --token"
    assert_contains -- "--password REDACTED" "$OUT" "空格分隔的 --password"
    assert_contains "sshpass -p REDACTED" "$OUT" "sshpass -p"
    assert_contains "Authorization: Basic REDACTED" "$OUT" "Basic 认证"
    assert_contains "Proxy-Authorization: Basic REDACTED" "$OUT" "Proxy-Authorization"
    assert_contains "client-key-data: REDACTED" "$OUT" "kubeconfig client-key-data"
    assert_contains "passphrase: REDACTED" "$OUT" "passphrase"
}

@test "t_redact_json_auth_quoted_value_and_word_boundary" {
    OUT=$(printf '{"Authorization": "Bearer eyJabc", "url": "https://api.example/x"}\nAuthorization: Bearer "quotedtok"\nbypass=1 compass=2 db_password=xyz\n' | redact_stream)
    assert_eq 0 "$(printf '%s\n' "$OUT" | grep -c 'eyJabc\|quotedtok\|xyz')" "token 全部打码"
    assert_contains '"Authorization": "Bearer REDACTED"' "$OUT" "JSON 形态（闭合引号保留）"
    assert_contains '"url": "https://api.example/x"' "$OUT" "JSON 其余字段的引号不被吞"
    assert_contains 'Bearer "REDACTED"' "$OUT" "值自带引号连引号打码"
    assert_contains "bypass=1 compass=2" "$OUT" "bypass/compass 不是口令键"
    assert_contains "db_password=REDACTED" "$OUT" "下划线边界仍算口令键"
}

@test "t_redact_uppercase_and_prefixed_keys_are_masked" {
    OUT=$(printf 'PASSWORD=Secret1\nTOKEN=Secret4\nSECRET=Secret5\nAPI_KEY=Secret6\nPASSPHRASE=Secret7\nKUBE_TOKEN=Secret13\nBEARER_TOKEN=Secret10\nMY_SECRET=Secret12\nAuthToken=Secret8\nX-API-Key: Secret11\nssl_key=Secret15\nbypass=1 compass=2\n' | redact_stream)
    for s in Secret1 Secret4 Secret5 Secret6 Secret7 Secret13 Secret10 Secret12 Secret8 Secret11 Secret15; do
        assert_eq 0 "$(printf '%s\n' "$OUT" | grep -c "$s")" "泄露 $s"
    done
    assert_contains "PASSWORD=REDACTED" "$OUT" "全大写 PASSWORD"
    assert_contains "KUBE_TOKEN=REDACTED" "$OUT" "下划线前缀 KUBE_TOKEN"
    assert_contains "AuthToken=REDACTED" "$OUT" "CamelCase AuthToken"
    assert_contains "X-API-Key: REDACTED" "$OUT" "X-API-Key"
    assert_contains "ssl_key=REDACTED" "$OUT" "ssl_key"
    assert_contains "bypass=1 compass=2" "$OUT" "bypass/compass 仍不误打码"
}

@test "t_redact_remaining_key_forms" {
    OUT=$(printf 'SECRET_KEY=Secret16\nUSER_PW=Secret17\nSSHPASS=Secret18\nauthtoken=Secret19\n' | redact_stream)
    for s in Secret16 Secret17 Secret18 Secret19; do
        assert_eq 0 "$(printf '%s\n' "$OUT" | grep -c "$s")" "泄露 $s"
    done
    assert_contains "SECRET_KEY=REDACTED" "$OUT" "SECRET_KEY"
    assert_contains "USER_PW=REDACTED" "$OUT" "USER_PW"
    assert_contains "SSHPASS=REDACTED" "$OUT" "SSHPASS"
    assert_contains "authtoken=REDACTED" "$OUT" "全小写 authtoken"
}

@test "t_redact_masks_ips_with_stable_placeholders" {
    OUT=$(printf 'node1 192.168.1.5 node2 192.168.1.5 gw 10.244.0.1 loop 127.0.0.1 any 0.0.0.0 cidr 10.244.0.0/16\n' | redact_stream)
    assert_eq 2 "$(printf '%s\n' "$OUT" | grep -o '<ip1>' | wc -l)" "同一 IP 映射到同一占位"
    assert_eq 1 "$(printf '%s\n' "$OUT" | grep -o '<ip2>' | wc -l)" "不同 IP 各自编号"
    assert_contains " 127.0.0.1 " "$OUT" "回环地址保留（排查要用）"
    assert_contains " 0.0.0.0 " "$OUT" "通配地址保留"
    assert_contains "cidr <ip3>/16" "$OUT" "CIDR 网络地址（10.244.0.0≠10.244.0.1）单独编号"
    assert_eq 0 "$(printf '%s\n' "$OUT" | grep -c '192\.168\.1\.5\|10\.244\.0\.1')" "原始 IP 不残留"
}

@test "t_redact_normal_lines_unchanged" {
    OUT=$(printf 'kubeadm version: v1.37.4\ncontainerd github.com/containerd/containerd 1.7.29\nnode Ready\n' | redact_stream)
    assert_contains "kubeadm version: v1.37.4" "$OUT" "版本号不是 IP 不动"
    assert_contains "1.7.29" "$OUT" "三段版本号不动"
    assert_contains "node Ready" "$OUT" "普通行原样"
}

# ---------- 文件与目录行为 ----------

@test "t_redact_file_writes_sibling_and_keeps_original" {
    local src="$TMP_DIR/app-ops-20270101.log"
    printf 'password=hunter2\nconnect 192.168.1.9\n' > "$src"
    run_fn redact_file "$src"
    assert_eq 0 "$RC" "rc 0"
    assert_eq 1 "$(test -f "$src.redacted" && echo 1 || echo 0)" "落盘 <file>.redacted"
    assert_contains "password=REDACTED" "$(cat "$src.redacted")" "内容已脱敏"
    assert_contains "<ip1>" "$(cat "$src.redacted")" "IP 已占位"
    assert_eq "password=hunter2
connect 192.168.1.9" "$(cat "$src")" "原文件一个字节都没动"
}

@test "t_redact_output_dir_option" {
    local src="$TMP_DIR/a.log" out="$TMP_DIR/clean"
    printf 'token: t1\n' > "$src"
    mkdir -p "$out"
    run_fn redact_file "$src" "$out"
    assert_eq 0 "$RC" "rc 0"
    assert_eq 1 "$(test -f "$out/a.log" && echo 1 || echo 0)" "输出到 -o 目录（保留原名）"
    assert_contains "token: REDACTED" "$(cat "$out/a.log")" "内容已脱敏"
}

@test "t_redact_dir_recurses_and_skips_redacted" {
    local d="$TMP_DIR/logs"
    mkdir -p "$d/sub"
    printf 'pass: abc\n' > "$d/x.log"
    printf 'token: t\n' > "$d/sub/y.log"
    printf 'already\n' > "$d/old.log.redacted"
    run_fn redact_dir "$d"
    assert_eq 0 "$RC" "rc 0"
    assert_contains "pass: REDACTED" "$(cat "$d/x.log.redacted")" "顶层文件脱敏"
    assert_contains "token: REDACTED" "$(cat "$d/sub/y.log.redacted")" "子目录递归"
    assert_eq "already" "$(cat "$d/old.log.redacted")" "已有的 .redacted 不再被二次处理"
}

@test "t_redact_output_dir_same_as_input_refuses" {
    local d="$TMP_DIR/same" src="$TMP_DIR/same/log.txt"
    mkdir -p "$d"; printf 'password=hunter2\n' > "$src"
    run_fn redact_file "$src" "$d"
    assert_eq 1 "$RC" "file -o 同目录拒绝"
    assert_contains "would overwrite input" "$ERR" "说明原因"
    assert_eq "password=hunter2" "$(cat "$src")" "输入未被截断"
    run_fn redact_dir "$d" "$d"
    assert_eq 1 "$RC" "dir -o 同目录拒绝"
    assert_contains "input dir itself" "$ERR" "说明原因"
    assert_eq "password=hunter2" "$(cat "$src")" "目录模式也没动输入"
}

@test "t_redact_output_dir_preserves_subdirs_and_skips_binaries" {
    local d="$TMP_DIR/logs" out="$TMP_DIR/out"
    mkdir -p "$d/a" "$d/b" "$out"
    printf 'token: ta\n' > "$d/a/x.log"
    printf 'token: tb\n' > "$d/b/x.log"
    printf 'gzip\0binary\001data' > "$d/archive.gz"
    run_fn redact_dir "$d" "$out"
    assert_eq 0 "$RC" "rc 0"
    assert_contains "token: REDACTED" "$(cat "$out/a/x.log")" "子目录 a 保留"
    assert_contains "token: REDACTED" "$(cat "$out/b/x.log")" "子目录 b 保留（不互相覆盖）"
    assert_eq 0 "$(test -f "$out/archive.gz" && echo 1 || echo 0)" "二进制不产出损坏副本"
    assert_eq 1 "$(test -f "$d/archive.gz" && echo 1 || echo 0)" "二进制原文件在"
    assert_contains "binary" "$ERR" "二进制跳过有告警"
}

@test "t_redact_rejects_missing_input" {
    run_fn redact_file "$TMP_DIR/nope.log"
    assert_eq 1 "$RC" "输入不存在 -> 非零"
    assert_contains "not found" "$ERR" "说明原因"
}
