# 测试基线升级与 Bats 迁移计划

本文记录测试基础设施的升级顺序、Bats 重写的启动时机与节奏，以及可逐项勾选的 TODO。
原则：**先补低成本护栏，再按需增量迁移；不一次性重写 863 条断言。**

## 0. 现状与目标

- 现状：自研 harness（`scripts/__tests__/lib.sh` + `run.sh`），13 套桩测试、204 个用例
  （203 个 `t_*` + 1 个隐式）、1027 条断言（12 套基线 863 条 + `gen-parity` 164 条）；
  已支持用例级 TAP 输出，零外部依赖，Git Bash 并行全量约 3 分钟。
- 目标：
  1. ShellCheck 接入并全量跑通（静态检查，不涉及测试框架）；
  2. 测试基线统一到 WSL（贴近目标机的 bash/coreutils）；
  3. 现有 harness 输出升级为「用例级」（TAP 风格），暴露隐性顺序依赖；
  4. Bats 按触发条件启动试点，再按 on-touch 增量迁移，最后收尾。

> 2026-12-23 进度：第 1 阶段的 1.1（error 门禁）/1.2/1.3 已完成；剩余 1.1 的 warning 基线收敛为后续工作。
> 同日完成 Bats 试点：`setup-time.bats`、`k8s-ops.bats`、`net-guard.bats` 三套（19 用例 / 60 断言）迁到
> Bats（WSL bats 1.11.1），其余 10 套仍走旧 harness；`run.sh` 按后缀分派、混合全量 204 用例全绿（约 6 秒）。
> 本轮改了脚本（`k8s-ops.sh`、`setup-ip.sh`、`tools/script-src/kvm-netguard.sh` 及重新生成的 `kvm-setup.sh`），
> 交付前需按 AGENTS 重建 GUI。

## 1. 第一阶段：ShellCheck + WSL 基线 + 用例级输出

### 1.1 ShellCheck 基线

- [x] 准备固定版本的 shellcheck（WSL Debian 13：shellcheck 0.10.0），记录版本。
- [x] 跑全量：`tools/*.sh`、`tools/script-src/*.sh`、`scripts/*.sh`（含 3 份生成物）、`scripts/__tests__/*.bash`（含 `lib.sh`、`run.sh`）。
- [x] 修复真实 error 级告警：5 处 `# shellcheck disable=...  -- 说明` 语法不被 ShellCheck 识别（SC1073/SC1072），改为上一行写中文说明、指令行只保留 `# shellcheck disable=SC2086`；源片段与 `scripts/setup-ip.sh` 同步并重新生成 `kvm-setup.sh`。
- [x] 固化入口：`tools/shellcheck.sh`（默认门禁：`-s bash --severity=error`，当前 0 error / rc 0；`--full` 输出全量报告），已写入 `AGENTS.md` 与 `scripts/README.md`。
- [x] 记录首轮基线（含生成物、工具脚本与测试辅助）：**0 error / 131 warning / 135 info / 2 style**（`--full` 共 1374 行），后续新增告警视为回归。
- [ ] 逐步收敛 warning 基线：优先修 SC2164（cd 未兜底）、SC2046/SC2086 误伤、SC2319 等；片段里跨文件使用的变量（SC2034）、故意的 A&&B||C（SC2015）按现有约定局部补带理由的 disable，不新增全局 `.shellcheckrc`。

### 1.2 WSL 基线

- [x] 在 WSL（Debian 13 trixie，bash 5.2.37）内跑全量：`bash scripts/__tests__/run.sh`，13 套 / 204 用例 / 1027 断言全绿，连续 5 次通过。
- [x] 记录 WSL 全量耗时：在 `/mnt/e` 上约 6 秒（Git Bash 约 3 分钟）；暂无需迁到 Linux 文件系统，后续需要更快可 clone 到 `$HOME`。
- [x] 修正 WSL 暴露的宿主依赖（原测试只在 Git Bash「干净机」上成立）：
  - `lib.sh` 新增 `FAKE_STUBS_ONLY=1`：`command -v` 只看桩目录，不暴露宿主机真实命令；
  - `setup-deb.bash` / `setup-rhel.bash` 启用 `FAKE_STUBS_ONLY=1`，修复 WSL 预装 containerd 导致的 `ensure_containerd` 假通过/误写 `/etc/containerd`；
  - `k8s-ops.sh` 的 `admin.conf` 路径支持 `K8S_ADMIN_CONF` 覆盖，`k8s-ops.bats` 用不存在路径，避免 WSL 真实集群凭据干扰；
  - 修复 `sync-images.bash` 的 `docker load` 桩不消费 stdin 导致的偶发失败：桩提前退出时上游 `ssh` 写管道收 SIGPIPE，`pipefail` 下整条流水线偶发为 1（并行高负载时更明显）；桩内加 `cat >/dev/null` 后全量连跑 15 次全绿。
- [x] 文档/约定明确：全量回归与交付验证以 WSL 结果为准；Git Bash 仅作单套件快速反馈。
- [x] 在 `AGENTS.md` 的测试流程里补上 WSL 全量命令与 ShellCheck 命令。

### 1.3 现有 harness 用例级输出

- [x] `lib.sh` 的 `finish()` 按 `t_*` 逐个执行，输出 TAP 风格 `ok N - t_xxx` / `not ok N - t_xxx` 与 `1..N`。
- [x] 判定规则：该用例期间 `FAIL` 增长、返回非零、或零断言（`PASS` 未增长）均判失败并计入 `FAIL`。
- [x] 无 `t_*` 的套件（当时的 `net-guard.bash`，已迁为 `net-guard.bats`）整体作为一个隐式用例输出。
- [x] 保留原有失败明细与末尾 `ok:` / `FAILED:` 汇总行，`run.sh` 并行/过滤行为不变。
- [x] Git Bash 全量跑通，核对套件数、用例数、断言数并更新 `AGENTS.md` / `scripts/README.md`（204 用例、1027 断言，13 套全绿，本机约 3 分钟）。

## 2. Bats 重写：何时启动

**2026-12-23 已按试点启动（见第 3 节）；后续继续铺开前仍按以下触发条件评估：**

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
- [ ] 试点通过后：新套件一律 Bats；旧套件按「改到哪个迁哪个」增量迁移，不设 deadline。
- [x] 特殊套件适配：`net-guard` 已迁为 `.bats`（单个 `@test` 包住原顶层断言）；`gen-parity.bash` 暂留旧 harness（含生成器负向用例/退出码断言），后续按 on-touch 处理。
- [x] 保留 `scripts/__tests__/run.sh` 作为统一入口：按后缀分派 `bash` / `bats --formatter tap`，关键字过滤同时匹配 `.bash`/`.bats`；无 bats 时对 `.bats` 给出明确报错。`AGENTS.md`、`scripts/README.md` 已同步。
- [ ] 全量收尾条件：已迁移套件过半（当前 3/13）后，一次性迁完剩余套件并统一文档/命令。
- [ ] 若 on-touch 长期推不动则不做收尾，两套并存可接受（当前两套并存，混合入口已打通）。
