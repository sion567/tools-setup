# 测试基线升级与 Bats 迁移计划

本文记录测试基础设施的升级顺序、Bats 重写的启动时机与节奏，以及可逐项勾选的 TODO。
原则：**先补低成本护栏，再按需增量迁移；不一次性重写 863 条断言。**

## 0. 现状与目标

- 迁移前现状（2026-12-23）：自研 harness（`scripts/__tests__/lib.sh` + `run.sh`），13 套桩测试、204 个用例
  （203 个 `t_*` + 1 个隐式）、1027 条断言（12 套基线 863 条 + `gen-parity` 164 条）；
  已支持用例级 TAP 输出，零外部依赖，Git Bash 并行全量约 3 分钟。
- 目标：
  1. ShellCheck 接入并全量跑通（静态检查，不涉及测试框架）；
  2. 测试基线统一到 WSL（贴近目标机的 bash/coreutils）；
  3. 现有 harness 输出升级为「用例级」（TAP 风格），暴露隐性顺序依赖；
  4. Bats 按触发条件启动试点，再按 on-touch 增量迁移，最后收尾。

> 2026-12-23 进度：第 1 阶段的 1.1（error 门禁）/1.2/1.3 已完成；warning 收敛当时留作后续工作（2026-12-24 已完成）。
> 同日完成 Bats 试点：`setup-time.bats`、`k8s-ops.bats`、`net-guard.bats` 三套（19 用例 / 60 断言）迁到
> Bats（WSL bats 1.11.1），其余 10 套仍走旧 harness；`run.sh` 按后缀分派、混合全量 204 用例全绿（约 6 秒）。
> 本轮改了脚本（`k8s-ops.sh`、`setup-ip.sh`、`tools/script-src/kvm-netguard.sh` 及重新生成的 `kvm-setup.sh`），
> 交付前需按 AGENTS 重建 GUI。
>
> 2026-12-24 进度：按 3/3/2/2 四批把剩余 10 套全部迁完，13 套 / 210 用例全为 Bats（`.bats`），
> 随后针对 warning 收敛中的行为改动补了 4 条回归用例（现 214 用例）；
> WSL 全量约 20 秒全绿；`AGENTS.md`、`scripts/README.md`、`bats-helper.sh`、`run.sh` 已同步清理「试点」措辞。
> 同日完成 warning 收敛（0 warning）并修掉两处真实小 bug：`setup-ip.sh` 的 `getopts` 遗留 `-d`（SC2213）
> 与 `kvm-setup.bats` 的 `$?` 死断言（SC2319）。本轮改了 `scripts/setup-ip.sh`、`tools/script-src/` 与重新生成的
> `setup-deb.sh` / `setup-rhel.sh` / `kvm-setup.sh`，交付前需按 AGENTS 重建 GUI。

## 1. 第一阶段：ShellCheck + WSL 基线 + 用例级输出

### 1.1 ShellCheck 基线

- [x] 准备固定版本的 shellcheck（WSL Debian 13：shellcheck 0.10.0），记录版本。
- [x] 跑全量：`tools/*.sh`、`tools/script-src/*.sh`、`scripts/*.sh`（含 3 份生成物）、`scripts/__tests__/*.sh`（含 `lib.sh`、`run.sh`）、`*.bash`、`*.bats`（工具 `tools/shellcheck.sh` 已覆盖三类后缀）。
- [x] 修复真实 error 级告警：5 处 `# shellcheck disable=...  -- 说明` 语法不被 ShellCheck 识别（SC1073/SC1072），改为上一行写中文说明、指令行只保留 `# shellcheck disable=SC2086`；源片段与 `scripts/setup-ip.sh` 同步并重新生成 `kvm-setup.sh`。
- [x] 固化入口：`tools/shellcheck.sh`（默认门禁：`-s bash --severity=error`，当前 0 error / rc 0；`--full` 输出全量报告），已写入 `AGENTS.md` 与 `scripts/README.md`。
- [x] 记录首轮基线（含生成物、工具脚本与测试辅助）：**0 error / 131 warning / 135 info / 2 style**（`--full` 共 1374 行），后续新增告警视为回归。
      2026-12-24 全量迁到 Bats 后曾到 **0 error / 128 warning / 210 info / 2 style**（343 条）；
      warning 收敛后当前 `--full`：**0 error / 0 warning / 196 info / 2 style**（950 行）。
- [x] 逐步收敛 warning 基线（2026-12-24 完成，128 → 0）：
      - SC2155(34)：`local x=$(...)` 全部拆成 `local x` + `x=$(...)`，不再掩盖命令退出码；
      - SC2164(13)：`cd` 全部补 `|| return 1` / `|| exit 1`（错误路径 `cd - || true`）；
      - SC2046(6)：`$(excl_flags)` / `$(dnf_excl)` 加引号，`kubectl drain` 的可选 `--force` 改数组；
      - SC2120(14)：49 处 `need_root "$@"` 简化为 `need_root`（调用方本就不传参），`need_root`/`do_cni` 保留可选参数处局部 disable；
      - SC2034(58)：未用循环变量改 `_`、死常量/过时清理删除，跨片段常量与桩全局变量按现有约定局部补带理由的 disable（无全局 `.shellcheckrc`）；
      - SC2213(1) / SC2319(1) / SC2125(1)：`-d` 遗留选项移除、`$?` 改显式 `order_ok`、`frag_list` 改数组。

### 1.2 WSL 基线

- [x] 在 WSL（Debian 13 trixie，bash 5.2.37）内跑全量：`bash scripts/__tests__/run.sh`，13 套 / 204 用例 / 1027 断言全绿，连续 5 次通过。
- [x] 记录 WSL 全量耗时：在 `/mnt/e` 上约 6 秒（Git Bash 约 3 分钟）；暂无需迁到 Linux 文件系统，后续需要更快可 clone 到 `$HOME`。
- [x] 修正 WSL 暴露的宿主依赖（原测试只在 Git Bash「干净机」上成立）：
  - `lib.sh` 新增 `FAKE_STUBS_ONLY=1`：`command -v` 只看桩目录，不暴露宿主机真实命令；
  - `setup-deb.bash` / `setup-rhel.bash`（现为对应 `.bats`）启用 `FAKE_STUBS_ONLY=1`，修复 WSL 预装 containerd 导致的 `ensure_containerd` 假通过/误写 `/etc/containerd`；
  - `k8s-ops.sh` 的 `admin.conf` 路径支持 `K8S_ADMIN_CONF` 覆盖，`k8s-ops.bats` 用不存在路径，避免 WSL 真实集群凭据干扰；
  - 修复 `sync-images.bash`（现为 `sync-images.bats`）的 `docker load` 桩不消费 stdin 导致的偶发失败：桩提前退出时上游 `ssh` 写管道收 SIGPIPE，`pipefail` 下整条流水线偶发为 1（并行高负载时更明显）；桩内加 `cat >/dev/null` 后全量连跑 15 次全绿。
- [x] 文档/约定明确：全量回归与交付验证以 WSL 结果为准；Git Bash 仅作单套件快速反馈。
- [x] 在 `AGENTS.md` 的测试流程里补上 WSL 全量命令与 ShellCheck 命令。

### 1.3 现有 harness 用例级输出

- [x] `lib.sh` 的 `finish()` 按 `t_*` 逐个执行，输出 TAP 风格 `ok N - t_xxx` / `not ok N - t_xxx` 与 `1..N`。
- [x] 判定规则：该用例期间 `FAIL` 增长、返回非零、或零断言（`PASS` 未增长）均判失败并计入 `FAIL`。
- [x] 无 `t_*` 的套件（当时的 `net-guard.bash`，已迁为 `net-guard.bats`）整体作为一个隐式用例输出。
- [x] 保留原有失败明细与末尾 `ok:` / `FAILED:` 汇总行，`run.sh` 并行/过滤行为不变。
- [x] Git Bash 全量跑通，核对套件数、用例数、断言数并更新 `AGENTS.md` / `scripts/README.md`（204 用例、1027 断言，13 套全绿，本机约 3 分钟）。

## 2. Bats 重写：何时启动

**2026-12-23 按试点启动、2026-12-24 已全部迁完（见第 3 节）；下列触发条件仅作当时的决策依据留存。**

- 首次碰到现有 harness 的能力上限：需要单用例隔离、JUnit/CI 报告、按用例并行，或暴露顺序依赖且改 `lib.sh` 不划算；
- 新写/大改套件出现（如 `kvm-setup.sh` 加功能、新增运维脚本），新增套件直接用 Bats；
- 第 1 阶段稳定运行约 1~2 周且确认测试规模会持续增长。

若长期只是维护现有用例、用例数不涨，则保持现状，不启动重写。

## 3. 启动后的节奏（不要一次性铺开）

- [x] **试点 1 个套件**：实际一次迁了 3 套做样：`setup-time`（9 用例）、`k8s-ops`（9 用例）、`net-guard`（1 用例/2 断言），共 19 用例 / 60 断言；WSL 安装 bats 1.11.1（`apt` 安装版本即固定记录）。
- [x] 试点中逐项验证 5 个已知坑：
  - [x] 断言必须能返回非零：`bats-helper.sh` 覆盖 `assert_eq`/`assert_contains` 失败即 `return 1`，加载脚本后恢复 `set -e`；用故意失败的临时 `.bats` 验证过 `not ok` 判红，不假绿。
  - [x] stdout/stderr 分离语义：不依赖 `run --separate-stderr`，`bats-helper.sh` 的 `run_fn` 继续分别捕获 `OUT`/`ERR`/`RC`（并用 `|| rc=$?` 吞掉预期非零，避免触发 Bats errexit），三套迁移零改动复用原有断言。
  - [x] `command()` 函数覆盖与 `FAKE_ONLY=1`：bats 1.11.1 下工作正常，`lib.sh` 的假查询表未干扰 Bats 自身/teardown。
  - [x] `FAKE_CMDS=x run_fn fn` 这类前置赋值：`run_fn` 包装层保持原语义，`k8s-ops.bats` 的 `FAKE_TAINTS=... run_fn` 与 `ZONEINFO_DIR=... run_fn` 均通过。
  - [x] 夹具与隔离：Bats 每个 `@test` 独立进程会重新加载文件，顶层桩/变量天然按用例重建；`teardown()` 清理各自的 `TMP_DIR`，不需要 `setup_file`/`setup` 拆分（后续若出现重夹具再引入）。
  - [x] WSL 下耗时与并行：混合全量（10 套旧 harness + 3 套 Bats，204 用例）约 6 秒，与迁移前持平。
- [x] 试点通过后：新套件一律 Bats；旧套件按「改到哪个迁哪个」增量迁移，不设 deadline（见 3.1 批次进度）。
- [x] 特殊套件适配：`net-guard` 已迁为 `.bats`（单个 `@test` 包住原顶层断言）；`gen-parity` 已迁为 `.bats`
      （新增 `assert_rc0` 包住原 `assert_eq 0 "$?"` 断言，生成器负向用例用 `|| rc=$?` 避免 Bats errexit）。
- [x] 保留 `scripts/__tests__/run.sh` 作为统一入口：按后缀分派 `bash` / `bats --formatter tap`，关键字过滤同时匹配 `.bash`/`.bats`；无 bats 时对 `.bats` 给出明确报错。`AGENTS.md`、`scripts/README.md` 已同步。
- [x] 全量收尾条件：13/13 全部迁移完成，已统一文档/命令，`lib.sh` 保留为 `bats-helper.sh` 的桩底座。
- [x] 两套并存阶段已结束（仓库内无 `.bash` 套件；`run.sh` 仍保留 `.bash` 分派兼容）。

### 3.1 增量迁移批次（2026-12-24 起：每批迁移 → WSL 全量回归 → 回填文档）

迁移口径：旧 `t_<name>` 一对一改为 `@test "t_<name>"`；`bats-helper.sh` 复用 `lib.sh` 的桩/`command -v` 假查询表/`run_fn`；
原 harness 直接累加 `PASS`/`FAIL` 的负向断言改为 `case ... return 1` 或 `[ ! -f ... ] || return 1`，确保 Bats 判红；
`FAKE_ONLY=... run_fn` 前置赋值、`TMP_DIR` 临时路径覆盖保持原语义。每批删掉对应 `.bash`，用例数不减。

- [x] 第 1 批（3 套）：`setup-proxy.bats`（9 用例）、`setup-registry.bats`（11 用例）、`push-images.bats`（11 用例）。
      WSL 全量 210 用例全绿，与迁移前用例数一致。
- [x] 第 2 批（3 套）：`setup-ip.bats`（14 用例）、`setup-rhel.bats`（21 用例）、`sync-images.bats`（17 用例）。
      WSL 全量 210 用例全绿，约 9 秒。Bats 单用例隔离暴露了旧 harness 的两处隐性顺序依赖并已显式修复：
      `setup-ip` 两个用例原本依赖前面用例建好的 `$NET_GUARD_DIR`（补 `mkdir -p`）；
      `setup-rhel` 的 `t_prepull_pause_reports_real_pull_error` 原本依赖前面用例泄漏的 `FAKE_ONLY=""`（本用例显式置空）。
      另一处 Bats 特性：`setsid` 桩需 `exec "$@" 3>&-`，否则脱离会话的后台回滚进程继承 Bats 的 fd 3，
      令该用例白等 30 秒（真实 sleep 桩封顶值）。
- [x] 第 3 批（2 套）：`setup-deb.bats`（27 用例）、`setup-registry-client.bats`（31 用例）。
      WSL 全量 210 用例全绿，约 18 秒（Bats 每用例独立进程在 `/mnt/e` 上进程创建较贵）。
      又暴露一处隐性顺序依赖：`setup-registry-client` 的 4 个用例原本依赖前面用例留下的 `stub id`/`stub systemctl`，
      Bats 隔离后改为文件级显式声明；负向断言统一改成 `if <cond>; then echo FAIL; return 1; fi`。
- [x] 第 4 批（2 套）：`kvm-setup.bats`（41 用例）、`gen-parity.bats`（7 用例）。
      WSL 全量 210 用例全绿，约 20 秒。Bats 隔离暴露的收尾细节：`ROOT` 用 `$BATS_TEST_DIRNAME` 定位
      （`BASH_SOURCE[0]` 在 Bats 执行时不是 .bats 文件本身）；预期非零的赋值/生成器调用改 `|| rc=$?`；
      `assert_rc0` 统一包住 `assert_eq 0 "$?"` 避免 errexit 抢先中止。
      之后统一清理 `AGENTS.md`、`scripts/README.md`、`bats-helper.sh`、`run.sh` 与本文的「试点」措辞。
- [x] warning 收敛后的行为回归补测（+4 用例 → 214）：`k8s-ops.bats` 覆盖 `install_k8s_pkgs` 的 `dnf_excl`
      单参数传参与 `do_drain` 的 `--force` 数组拼装（有/无 `--force`、无空参数残留）；
      `setup-registry.bats` 覆盖 `deploy_harbor` 的正常路径与 `gen_random` 失败传播（用 `bash -c set -e`
      验证，因 `run_fn` 的命令替换默认禁用 errexit）。`setup-ip.bats` 已补 `-d` 拒绝断言。
      原覆盖空白已补齐：`gen-images.sh` / `check-images.sh` / `export.sh` / `import.sh`
      均包进 main() 并加 `BASH_SOURCE` 守卫（`export.sh` / `import.sh` 同时改名
      `export-images.sh` / `import-images.sh`），新增 gen-images/check-images/export-images/import-images
      四套 Bats（+40 用例 → 17 套 / 254 用例）。

### 3.2 日常编写注意（供 `AGENTS.md` 收敛详情）

- 断言函数失败必须返回非零（Bats 据此判红）；负向检查用 `if <cond>; then echo "  FAIL [...]" >&2; return 1; fi`，不累加 `PASS`/`FAIL`。
- 每个 `@test` 独立进程 + 独立 `TMP_DIR`：不要依赖其他用例留下的变量/桩/文件；共享夹具在文件级显式声明。
- 预期非零的命令用 `|| rc=$?` 吞掉（如 `run_fn`、生成器负向用例），避免 Bats 的 errexit 抢先中止。
- 定位仓库根用 `$BATS_TEST_DIRNAME`（`BASH_SOURCE[0]` 在 Bats 里不是 `.bats` 文件本身）。
- 后台脱离会话的桩（如 `setsid`）要关 fd 3（`exec "$@" 3>&-`），否则继承 Bats 的 TAP 输出 fd，用例会白等后台进程结束。
- `lib.sh` 的全局 `sleep` 桩是 no-op；个别用例要真实等待时在用例内覆盖，且用绝对路径（桩目录在 PATH 首位，裸 `sleep` 会递归回桩自己）。
- `run.sh` 无参数并行跑全部套件、按文件名排序汇总；带关键字串行过滤。`*.bash` 分派仅为兼容保留。
