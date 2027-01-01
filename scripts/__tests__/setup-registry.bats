#!/usr/bin/env bats
# setup-registry.sh 的单元测试 —— 不碰系统、不联网：docker/curl 全走桩。
# 重点：子命令分派与报错、docker run 参数拼装（端口/数据目录/上游）、
#       remove 的容器清理与数据保留提示、连通性自检的退出码。

source "$BATS_TEST_DIRNAME/bats-helper.sh"
# 数据目录指到临时区：断言不依赖真实 /data，脚本在 source 时读取这些默认值
REGISTRY_DATA_DIR="$TMP_DIR/data/registry"
CACHE_DATA_DIR="$TMP_DIR/data/cache"
mkdir -p "$REGISTRY_DATA_DIR" "$CACHE_DATA_DIR"
bats_load_script setup-registry.sh

DOCKER_LOG="$TMP_DIR/docker.log"

# 参数化 docker 桩：按用例需要重写；ps_names 用逗号分隔容器名；
# role=$5 模拟 org.linux-setup.role 标签值（host/cache；空串=无标签的外来容器）；
# running=$6 模拟 State.Running（探测健康判定用）。
# inspect 的 format 是 $3、容器名是 $4（docker inspect -f '<fmt>' <name>）
write_docker_stub() { # $1=inspect_rc $2=run_rc $3=compose_version_rc $4=ps输出容器名(逗号分隔) $5=role标签(默认host；显式传空串=无标签外来容器) $6=running(默认true)
    local env_json='["REGISTRY_PROXY_REMOTEURL=https://docker.1ms.run"]'
    # $5 要区分「没传(默认host)」和「显式空串(外来容器)」，所以不能用 ${5:-host}
    local role_val="host"
    [ "${5+set}" = "set" ] && role_val="$5"
    {
        echo '#!/bin/bash'
        echo 'echo "docker $*" >> "${TMP_DIR}/docker.log"'
        echo 'case "$1 $2" in'
        echo "  \"image inspect\") exit $1;;"
        echo '  "ps -a") IFS=,; for n in '"$4"'; do [ -n "$n" ] && echo "$n"; done; exit 0;;'
        echo "  \"compose version\") exit $3;;"
        echo "  \"run -d\") echo cid123; exit $2;;"
        echo '  "info") exit 0;;'
        echo '  "rm -f") exit 0;;'
        echo '  "pull") exit 0;;'
        echo '  inspect*)'
        echo '    name="${@: -1}"'
        echo '    found=0'
        echo "    names=\"$4\""
        # 变量展开才吃 IFS 分词：字面量 for n in a,b 不会按逗号拆
        echo '    IFS=,; for n in $names; do [ "$n" = "$name" ] && found=1; done'
        echo '    if [ "$found" != 1 ]; then echo "Error: No such object: $name"; exit 1; fi'
        echo '    case "$3" in'
        echo '      *.Id*) echo "cid123";;'
        echo '      *Config.Labels*) case "$4" in'
        echo "        registry) echo \"$role_val\";;"
        echo '        registry-cache) echo cache;;'
        echo '      esac;;'
        echo "      *State.Running*) echo \"${6:-true}\";;"
        echo "      *Config.Image*) echo 'registry:3.1.4';;"
        echo "      *Config.Env*) echo '$env_json';;"
        echo '      *PortBindings*) case "$4" in'
        echo '        registry) echo 5000;;'
        echo '        registry-cache) echo 5001;;'
        echo '      esac;;'
        echo '      *Mounts*) case "$4" in'
        echo "        registry) echo $REGISTRY_DATA_DIR;;"
        echo "        registry-cache) echo $CACHE_DATA_DIR;;"
        echo '      esac;;'
        echo '    esac'
        echo '    exit 0;;'
        echo 'esac'
        echo 'exit 0'
    } > "$STUB_DIR/docker"
    chmod +x "$STUB_DIR/docker"
}

# ss 桩：$1=ss -ltn 的输出（空=全空闲）。不桩的话 command -v ss 摸到开发机真实端口，
# 端口顺延判定就不确定性了，部署类用例一律显式桩掉
stub_ss() { # $1=监听行（如 "LISTEN 0 128 0.0.0.0:6000 0.0.0.0:*"）
    {
        echo '#!/bin/bash'
        echo "cat <<'__SS__'"
        echo "${1:-}"
        echo '__SS__'
    } > "$STUB_DIR/ss"
    chmod +x "$STUB_DIR/ss"
}

stub_curl_200() {
    stub curl <<'EOF'
#!/bin/bash
echo "curl $*" >> "${TMP_DIR}/curl.log"
printf '200'
EOF
}

stub_curl_fail() {
    stub curl <<'EOF'
#!/bin/bash
echo "curl $*" >> "${TMP_DIR}/curl.log"
printf '000'
exit 7
EOF
}

@test "t_version_and_usage" {
    run_fn main --version
    assert_eq 0 "$RC" "--version 退出码"
    assert_contains "setup-registry.sh v" "$OUT" "版本输出"
    run_fn main badcmd
    assert_eq 1 "$RC" "未知子命令退出码"
    assert_contains "未知子命令" "$OUT" "未知子命令报错"
    assert_contains "用法" "$OUT" "未知子命令打印用法"
}

@test "t_remove_requires_instance" {
    write_docker_stub 0 0 0 ""
    run_fn main remove
    assert_eq 1 "$RC" "remove 缺实例名退出码"
    assert_contains "host|cache|harbor" "$OUT" "remove 提示可选实例"
    run_fn main remove foo
    assert_eq 1 "$RC" "remove 未知实例退出码"
    assert_contains "未知实例" "$OUT" "remove 未知实例报错"
}

@test "t_remove_host_keeps_data" {
    write_docker_stub 0 0 0 "registry"
    run_fn main remove host
    assert_eq 0 "$RC" "remove host 退出码"
    assert_contains "docker rm -f registry" "$(cat "$DOCKER_LOG")" "删除了容器"
    assert_contains "数据目录保留" "$OUT" "数据目录保留提示"
}

@test "t_deploy_host_needs_docker" {
    # FAKE_ONLY 让 command -v docker 假装找不到（不受开发机真装 docker 影响）
    FAKE_ONLY="zzz" run_fn main host
    assert_eq 1 "$RC" "无 docker 退出码"
    assert_contains "docker" "$OUT" "无 docker 报错"
}

@test "t_deploy_host_ok" {
    write_docker_stub 0 0 0 ""
    stub_ss ""
    stub_curl_200
    run_fn main host 6000
    assert_eq 0 "$RC" "host 部署退出码"
    assert_contains "部署成功，私服已就绪" "$OUT" "就绪提示"
    assert_contains "REGFACT role=host state=healthy label=host image=registry:3.1.4 port=6000 dir=$REGISTRY_DATA_DIR" "$OUT" "新装成功 REGFACT 行"
    local log; log="$(cat "$DOCKER_LOG")"
    assert_contains "run -d --restart=always -p 6000:5000" "$log" "端口映射"
    assert_contains "$REGISTRY_DATA_DIR:/var/lib/registry" "$log" "数据目录挂载"
    assert_contains "-e REGISTRY_STORAGE_DELETE_ENABLED=true" "$log" "DELETE 开关（删 tag 必需）"
    assert_contains "--label org.linux-setup.role=host" "$log" "归属标签（探测幂等靠它）"
    assert_contains "--name registry registry:3.1.4" "$log" "默认镜像版本"
    assert_contains "setup-registry-client.sh" "$OUT" "客户端接入提示"
    # 探活 curl 必须显式绕开代理：机器配了 http_proxy 时 localhost 也可能被劫持成 502
    assert_contains "--noproxy" "$(cat "$TMP_DIR/curl.log")" "探活 curl 绕开代理"
}

@test "t_deploy_host_run_fail" {
    write_docker_stub 0 1 0 ""
    stub_ss ""
    stub_curl_200
    run_fn main host
    assert_eq 1 "$RC" "容器启动失败退出码"
    assert_contains "启动失败" "$OUT" "启动失败报错"
}

# ---- v1.2.0 部署幂等（防覆盖）：已装健康跳过沿用、不健康拒绝重建、外来容器拒碰 ----

@test "t_deploy_host_skip_when_healthy" {
    write_docker_stub 0 0 0 "registry" host true
    stub_ss ""
    stub_curl_200
    run_fn main host 5000
    assert_eq 0 "$RC" "健康已装退出码"
    assert_contains "已安装，沿用现网" "$OUT" "幂等跳过提示"
    assert_contains "本工具部署" "$OUT" "有标签时来源标注"
    assert_contains "镜像 registry:3.1.4" "$OUT" "现网镜像提示"
    # 机器可读行：GUI 部署卡收尾靠它回填输入框
    assert_contains "REGFACT role=host state=healthy label=host image=registry:3.1.4 port=5000 dir=$REGISTRY_DATA_DIR" "$OUT" "回填用 REGFACT 行"
    assert_contains "现网端口 5000" "$OUT" "现网端口提示"
    assert_contains "数据目录 $REGISTRY_DATA_DIR" "$OUT" "现网目录提示"
    assert_not_contains "run -d" "$(cat "$DOCKER_LOG")" "健康实例绝不能重建（防覆盖）"
}

@test "t_deploy_host_image_mismatch_warns_and_adopts" {
    # 现网镜像版本旧于本次指定：沿用不自动升级，[warn] 指路显式 remove 重建
    write_docker_stub 0 0 0 "registry" host true
    stub_ss ""
    stub_curl_200
    REGISTRY_IMAGE=registry:9.9 run_fn main host 5000
    assert_eq 0 "$RC" "镜像不一致仍沿用退出码"
    assert_contains "现网镜像 registry:3.1.4" "$OUT" "现网镜像提示"
    assert_contains "registry:9.9 不一致" "$OUT" "未自动升级警告"
    assert_not_contains "run -d" "$(cat "$DOCKER_LOG")" "镜像不一致也不自动升级重建"
}

@test "t_deploy_host_param_mismatch_adopts_existing" {
    # 传入参数与现网不一致：以现网为准、忽略本次参数——「换个端口/目录重跑」不会覆盖现网
    write_docker_stub 0 0 0 "registry" host true
    stub_ss ""
    stub_curl_200
    run_fn main host 6000
    assert_eq 0 "$RC" "参数不一致仍沿用现网退出码"
    assert_contains "本次传入端口 6000 与现网 5000 不一致" "$OUT" "参数不一致警告"
    assert_not_contains "run -d" "$(cat "$DOCKER_LOG")" "参数不一致也不重建"
}

@test "t_deploy_host_unhealthy_refuses_rebuild" {
    # 存在但不健康：报错退出要求显式 remove（数据目录保留），绝不静默重建/并行部署
    write_docker_stub 0 0 0 "registry" host false
    stub_ss ""
    stub_curl_fail
    run_fn main host
    assert_eq 1 "$RC" "不健康退出码"
    assert_contains "不健康" "$OUT" "不健康报错"
    assert_contains "remove host" "$OUT" "提示显式重建路径"
    assert_not_contains "run -d" "$(cat "$DOCKER_LOG")" "不健康也不自动重建"
}

@test "t_deploy_foreign_healthy_adopts" {
    # 同名容器健康但无本工具标签（v1.1.0 老部署/自建）：沿用现网、不重建——
    # label 只标注来源，不作为跳过的门槛（老机器升级后重跑必须能安全跳过）
    write_docker_stub 0 0 0 "registry" "" true
    stub_ss ""
    stub_curl_200
    run_fn main host 5000
    assert_eq 0 "$RC" "无标签健康容器沿用退出码"
    assert_contains "旧版本部署或手工" "$OUT" "无标签来源标注"
    assert_contains "已安装，沿用现网" "$OUT" "健康跳过提示"
    assert_not_contains "run -d" "$(cat "$DOCKER_LOG")" "健康的同名容器不重建"
    assert_not_contains "rm -f" "$(cat "$DOCKER_LOG")" "任何路径都不删容器"
}

@test "t_deploy_cache_ok" {
    write_docker_stub 0 0 0 ""
    stub_ss ""
    stub_curl_200
    run_fn main cache 6001
    assert_eq 0 "$RC" "cache 部署退出码"
    assert_contains "缓存实例已就绪" "$OUT" "缓存就绪提示"
    local log; log="$(cat "$DOCKER_LOG")"
    assert_contains "REGISTRY_PROXY_REMOTEURL=https://docker.1ms.run" "$log" "代理上游默认值"
    assert_contains "--label org.linux-setup.role=cache" "$log" "归属标签（探测幂等靠它）"
    assert_contains "$CACHE_DATA_DIR:/var/lib/registry" "$log" "缓存数据目录挂载"
    assert_contains "--name registry-cache registry:3.1.4" "$log" "缓存默认镜像版本"
    assert_contains "registry-mirrors" "$OUT" "客户端 mirrors 提示"
}

@test "t_deploy_cache_proxy_inherited" {
    write_docker_stub 0 0 0 ""
    stub_ss ""
    stub_curl_200
    # cache 进程拉上游需要代理：显式 REG_CACHE_PROXY 优先（也可继承当前 shell 代理变量）
    REG_CACHE_PROXY=http://192.168.40.198:8888 run_fn main cache 6002
    assert_eq 0 "$RC" "带代理部署 cache 退出码"
    assert_contains "-e HTTPS_PROXY=http://192.168.40.198:8888" "$(cat "$DOCKER_LOG")" "代理 env 注入 cache 容器"
    assert_contains "-e NO_PROXY=localhost,127.0.0.1,::1" "$(cat "$DOCKER_LOG")" "NO_PROXY 豁免本机"
}

@test "t_deploy_cache_skip_when_healthy" {
    write_docker_stub 0 0 0 "registry-cache" cache true
    stub_ss ""
    stub_curl_200
    run_fn main cache 5001
    assert_eq 0 "$RC" "缓存健康已装退出码"
    assert_contains "registry-cache 已安装" "$OUT" "缓存幂等跳过提示"
    assert_contains "现网端口 5001" "$OUT" "缓存现网端口提示"
    assert_contains "上游 https://docker.1ms.run" "$OUT" "现网上游提示（inspect 实读，不猜参数）"
    assert_contains "REGFACT role=cache state=healthy label=cache image=registry:3.1.4 port=5001 dir=$CACHE_DATA_DIR upstream=https://docker.1ms.run" "$OUT" "cache 回填用 REGFACT 行"
    assert_not_contains "run -d" "$(cat "$DOCKER_LOG")" "健康缓存绝不能重建"
}

# ---- facts：现网实例机器可读清单（GUI 探测预填的数据源，同款语义） ----

@test "t_facts_lists_instances" {
    write_docker_stub 0 0 0 "registry,registry-cache" host true
    stub_ss ""
    stub_curl_200
    run_fn main facts
    assert_eq 0 "$RC" "facts 退出码"
    assert_contains "REGFACT role=host state=healthy label=host image=registry:3.1.4 port=5000 dir=$REGISTRY_DATA_DIR" "$OUT" "host 事实行"
    assert_contains "REGFACT role=cache state=healthy label=cache image=registry:3.1.4 port=5001 dir=$CACHE_DATA_DIR upstream=https://docker.1ms.run" "$OUT" "cache 事实行（含上游）"
}

@test "t_facts_absent" {
    write_docker_stub 0 0 0 ""
    run_fn main facts
    assert_eq 0 "$RC" "facts 未装退出码"
    assert_contains "REGFACT role=host state=absent" "$OUT" "host 未装"
    assert_contains "REGFACT role=cache state=absent" "$OUT" "cache 未装"
}

@test "t_facts_unhealthy_marks_state" {
    write_docker_stub 0 0 0 "registry" host false
    stub_curl_fail
    run_fn main facts
    assert_eq 0 "$RC" "facts 不健康退出码"
    assert_contains "REGFACT role=host state=unhealthy" "$OUT" "不健康状态标注"
}

# ---- pair：一键部署私服+缓存（容器必须两个：REGISTRY_PROXY_REMOTEURL 一设即只读） ----

@test "t_deploy_pair_fresh_installs_both" {
    write_docker_stub 0 0 0 ""
    stub_ss ""
    stub_curl_200
    run_fn main pair
    assert_eq 0 "$RC" "pair 全新部署退出码"
    local log; log="$(cat "$DOCKER_LOG")"
    assert_contains "--name registry registry:3.1.4" "$log" "pair 装了私服"
    assert_contains "--name registry-cache registry:3.1.4" "$log" "pair 装了缓存"
}

@test "t_deploy_pair_cache_disabled" {
    write_docker_stub 0 0 0 ""
    stub_ss ""
    stub_curl_200
    rm -f "$DOCKER_LOG"
    CACHE_ENABLED=0 run_fn main pair
    assert_eq 0 "$RC" "pair 关缓存退出码"
    local log; log="$(cat "$DOCKER_LOG")"
    assert_contains "--name registry registry:3.1.4" "$log" "关缓存仍装私服"
    assert_not_contains "name registry-cache" "$log" "CACHE_ENABLED=0 不部署缓存"
    assert_contains "跳过缓存实例" "$OUT" "关缓存提示"
}

@test "t_deploy_pair_partial_adopts_existing_host" {
    # host 已健康 + cache 未装 → 只补装 cache：缺哪个补哪个，重复执行安全
    write_docker_stub 0 0 0 "registry" host true
    stub_ss ""
    stub_curl_200
    run_fn main pair
    assert_eq 0 "$RC" "pair 部分已装退出码"
    local log; log="$(cat "$DOCKER_LOG")"
    assert_contains "--name registry-cache registry:3.1.4" "$log" "补装了缓存"
    assert_not_contains "--name registry registry:3.1.4" "$log" "健康的 host 不重建"
    assert_contains "已安装，沿用现网" "$OUT" "host 幂等跳过提示"
}

@test "t_deploy_port_shift_when_busy" {
    # 全新部署遇端口占用自动顺延（+1 起找空闲）
    write_docker_stub 0 0 0 ""
    stub_ss "LISTEN 0 128 0.0.0.0:6000 0.0.0.0:*"
    stub_curl_200
    run_fn main host 6000
    assert_eq 0 "$RC" "端口顺延部署退出码"
    assert_contains "-p 6001:5000" "$(cat "$DOCKER_LOG")" "顺延后的端口映射"
    # pick_free_port 在 port="$(...)" 里跑，stdout 只能是端口号（告警若漏进 stdout，上面的 -p 就不对了）；
    # 告警本身写 stderr，但 root 下 log_init 会 exec > >(tee) 2>&1 把两个流并在一起，
    # 所以按合并后的流断言，不依赖「落盘降级」这个前提
    assert_contains "自动顺延到 6001" "$OUT$ERR" "顺延提示"
}


@test "t_deploy_harbor_checks" {
    # compose 插件缺失
    write_docker_stub 0 0 1 ""
    run_fn main harbor
    assert_eq 1 "$RC" "缺 compose 插件退出码"
    assert_contains "docker compose" "$OUT" "缺 compose 插件报错"
    # compose 可用但没找到离线安装包
    write_docker_stub 0 0 0 ""
    run_fn main harbor
    assert_eq 1 "$RC" "缺安装包退出码"
    assert_contains "harbor-offline-installer" "$OUT" "缺安装包报错"
}

@test "t_test_cmd_reachable" {
    stub_curl_200
    run_fn main test 10.0.0.9:5000
    assert_eq 0 "$RC" "test 可达退出码"
    assert_contains "/v2/ 正常" "$OUT" "test 可达提示"
}

@test "t_test_cmd_unreachable" {
    stub curl <<'EOF'
#!/bin/bash
exit 1
EOF
    run_fn main test 10.0.0.9:5000
    assert_eq 1 "$RC" "test 不可达退出码"
    assert_contains "无响应" "$OUT" "test 不可达报错"
}

# ---- harbor 部署：SC2155 拆分后的 gen_random 失败传播与安装目录 cd 兜底 ----

stub_harbor_env() { # $1=openssl_rc
    mkdir -p "$TMP_DIR/work" && cd "$TMP_DIR/work" || exit 1
    write_docker_stub 0 0 0 ""
    : > "harbor-offline-installer-test.tgz"
    stub tar <<'EOF'
#!/bin/bash
mkdir -p harbor-installer/harbor
printf '#!/bin/bash\necho "install.sh ran" >> "${TMP_DIR}/harbor-install.log"\nexit 0\n' \
    > harbor-installer/harbor/install.sh
chmod +x harbor-installer/harbor/install.sh
exit 0
EOF
    stub openssl <<EOF
#!/bin/bash
echo "generated-random-hex"
exit $1
EOF
    FAKE_ONLY=1
    FAKE_CMDS="docker openssl"
}

@test "t_deploy_harbor_success_writes_config_and_returns" {
    stub_harbor_env 0
    rm -f "$TMP_DIR/harbor-install.log"
    run_fn main harbor
    assert_eq 0 "$RC" "harbor 部署退出码"
    local cfg="$TMP_DIR/work/harbor-installer/harbor/harbor.yml"
    assert_contains "harbor_admin_password: generated-random-hex" "$(cat "$cfg")" "随机 admin 密码写进配置"
    assert_contains "password: generated-random-hex" "$(cat "$cfg")" "随机 db 密码写进配置"
    assert_contains "install.sh ran" "$(cat "$TMP_DIR/harbor-install.log")" "进入安装目录后调用了 install.sh"
    assert_contains "Harbor 安装完成" "$OUT" "完成提示"
}

@test "t_deploy_harbor_gen_random_failure_aborts" {
    stub_harbor_env 1
    # run_fn 的命令替换默认禁用 errexit；用真实 bash -c 验证 SC2155 拆分后的失败传播
    export FAKE_ONLY FAKE_CMDS
    local rc=0
    bash -c 'set -Eeuo pipefail; source "$1"; main harbor' _ "$SCRIPTS_DIR/setup-registry.sh" \
        >"$TMP_DIR/harbor.out" 2>"$TMP_DIR/harbor.err" || rc=$?
    assert_eq 1 "$rc" "gen_random 失败时 set -e 中止（不再被 local 掩盖）"
    [ ! -f "$TMP_DIR/work/harbor-installer/harbor/harbor.yml" ] || {
        echo "  FAIL [$BATS_TEST_DESCRIPTION] 不应写出空密码配置" >&2
        return 1
    }
}
