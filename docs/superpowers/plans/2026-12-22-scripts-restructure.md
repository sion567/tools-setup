# scripts/ 目录整理与生成式脚本 Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

> 后续变更注记（2026-12）：本文各处引用的步骤 id `runtime` 后来全量改名为 `containerd-config`，
> 并拆出 `containerd-install`；现行口径见 `docs/私服与加速器配置设计.md`（版本:0.1）。以下保留 2026-12-22 成稿时的原文。
>

**Goal:** 拍平 `scripts/` 目录、补齐离线 README 与 LF 配置，并引入生成期源片段把 `setup-deb.sh` / `setup-rhel.sh` / `kvm-setup.sh` 改为可校验的生成物。

**Architecture:** 生成期源片段放在 `tools/script-src/`，`tools/gen-setup.sh` 用 Bash + `sed` 的 `r` 命令按模板占位符拼装，产出仍被 GUI `include_str!` 内嵌的自包含单文件；测试继续测生成后的脚本，另加 `gen-parity.bash` 做逐字节一致性与防呆校验。

**Tech Stack:** Bash 4+、GNU sed/awk、Rust/egui（仅路径同步）、现有桩测试框架 `scripts/__tests__/lib.sh`。

**Spec:** `docs/superpowers/specs/2026-12-22-scripts-restructure-design.md`（v0.4 定稿）

## Global Constraints

- 根 `.gitattributes` 第一行 `* text=auto eol=lf`；`*.sh` / `*.bash` / `*.tpl` / `*.md` / `images.txt.example` 显式 `text eol=lf`。
- 根 `.gitignore` 增加 `images.txt` 与 `.gen-setup.tmp/`；`images.txt` 不入库，仓库只留 `images.txt.example`。
- 根 `.editorconfig`：UTF-8、LF、末尾换行、去尾空格、4 空格缩进；`*.md` 缩进 2、不去尾空格。
- 不改任何脚本行为、子命令、参数与输出契约；`kvm-setup.sh` 版本号 `1.18`、82 个函数、11 个 net-guard 函数逐字不变；`setup-deb.sh` 版本 `1.1`，`setup-rhel.sh` 版本 `1.2`。
- 生成器：`tools/gen-setup.sh [deb rhel kvm] [--out DIR]`，无新依赖、不含业务逻辑；按目标工作，未启用的目标不生成、不校验、不触碰。
- 产物头注释在 shebang 之后，不含时间戳、绝对路径、用户名；`VERSION` 必须在前 100 行。
- 片段/模板去 `\r` 并强制补末尾换行（`awk 1`）；sed 前检查每个片段 `[[ -s ]]`；sed 后检查无残留 `@@` 且模板占位符全部替换。
- 产物先写 `$OUT/.gen-setup.tmp/` 并逐个 `bash -n`，全通过后 `chmod --reference` 沿用旧权限再统一 `mv`；`trap` 清理临时目录。
- 提交顺序固定：C0 → C1 → A1 → A2；C1 目录拍平与 GUI/测试路径同步同一次提交；A1、A2 分 commit。
- 不修改仓库根 `*-log.txt` 用户现场日志；不改 `docs/审查报告-20261217.md` 与 `.zcode/plans/`。

## Review Focus

- Windows  checkout 把离开子目录的脚本转成 CRLF，内嵌后 Linux shebang 失效 → C0 独立提交 + `git ls-files --eol` 验证 + `gen-parity` 检查 `\r`。
- 抽取时漏掉函数之间散落的顶层语句（`HEARTBEAT_INTERVAL`、`trap`、`DEBUG` 块、kvm 的 `NET_GUARD_*` 等） → 顶层语句固定名单 + `declare -p` / `trap -p ERR` / `DEBUG=1` xtrace 断言。
- 首次抽取切边界丢函数体行，函数名集合却仍相等 → 新旧脚本 `declare -f` 按名排序逐字节 `cmp` 的一次性检查。
- GNU sed `r` 对缺失片段静默当空文件、末尾缺换行导致粘连 → sed 前 `-s` 检查 + `awk 1` 补换行 + 负向用例。
- 目录拍平后 `include_str!` / `load_script` 路径遗漏，或旧 README 带入 CRLF → C1 原子提交 + `cargo test` + 全量桩测试 + README 无 `\r` 断言。

---

### Task 1: C0 — 根换行符与忽略配置

**Files:**
- Create: `.gitattributes`, `.editorconfig`
- Modify: `.gitignore`

**Interfaces:**
- Produces: 全仓 LF 保障；后续 C1 移动脚本前必须已生效。

- [ ] **Step 1: 写入根 `.gitattributes`、`.editorconfig`，更新 `.gitignore`**

按 Spec「换行符与格式」逐字写入；`.gitignore` 保留 `.zcode/` 并新增 `images.txt`、`.gen-setup.tmp/`。

- [ ] **Step 2: 验证没有重新归一化**

Run:
```bash
git status --short
git ls-files --eol | grep -E 'i/crlf|i/mixed' || echo 'no crlf/mixed in index'
```
Expected: 工作区干净；索引无 `i/crlf`、`i/mixed`。

- [ ] **Step 3: Commit**

```bash
git add .gitattributes .editorconfig .gitignore
git commit -m "chore: enforce LF and ignore generated temp files"
```

---

### Task 2: C1 — 拍平 scripts/ 目录与离线 README

**Files:**
- Move: `scripts/docker_bakcup_scripts/*.sh` → `scripts/`；`images.txt.example` → `scripts/`
- Delete: `scripts/docker_bakcup_scripts/images.txt`, `scripts/docker_bakcup_scripts/.gitattributes`
- Create: `scripts/README.md`
- Modify: `setup-gui/src/scripts.rs`, `setup-gui/src/steps/builtin.rs:1668`, `scripts/__tests__/{push-images,setup-registry,setup-registry-client,sync-images}.bash`, `docs/README.md`, `docs/私服镜像清单.md`, `AGENTS.md`

**Interfaces:**
- Consumes: C0 的 `.gitattributes` 已生效。
- Produces: `scripts/` 15 个脚本 + `README.md` + `images.txt.example` + `__tests__/`；GUI 与测试加载路径扁平化。

- [ ] **Step 1: 移动文件并合并 README**

`git mv` 8 个 `.sh` 与 `images.txt.example` 到 `scripts/`；`git rm` 旧 `images.txt` 与子目录 `.gitattributes`。新 `scripts/README.md` = Spec「scripts/README.md（离线手册）」全部条目 + 旧 `docker_bakcup_scripts/README.md` 全文（用 `tr -d '\r'` 归一化 CRLF；旧文中「仓库已配 `.gitattributes`」改指仓库根那份）。

- [ ] **Step 2: 同步调用路径**

`setup-gui/src/scripts.rs` 8 处 `include_str!` 改为 `../scripts/xxx.sh`；4 个测试文件的 `load_script docker_bakcup_scripts/xxx.sh` 改为 `load_script xxx.sh`；`setup-gui/src/steps/builtin.rs:1668` 注释、`docs/README.md`、`docs/私服镜像清单.md`、`AGENTS.md` 按 Spec「文档与注释同步」更新。

- [ ] **Step 3: 验证**

Run:
```bash
bash -n scripts/*.sh && bash scripts/__tests__/run.sh
cargo test --manifest-path setup-gui/Cargo.toml
```
Expected: 全绿；`grep -r docker_bakcup_scripts --exclude-dir=target --exclude-dir=.git --exclude='*-log.txt'` 只命中历史文档与设计文档。

- [ ] **Step 4: Commit（原子提交）**

```bash
git add -A
git commit -m "refactor: flatten scripts directory and add offline README"
```

---

### Task 3: A1 — 生成式 deb/rhel

**Files:**
- Create: `tools/gen-setup.sh`, `tools/script-src/{common,deb,rhel}.sh`, `tools/script-src/template-{deb,rhel}.tpl`, `scripts/__tests__/gen-parity.bash`
- Modify: `scripts/setup-deb.sh`, `scripts/setup-rhel.sh`（生成物）
- Test: `scripts/__tests__/gen-parity.bash`

**Interfaces:**
- Consumes: C1 扁平目录。
- Produces: `gen-setup.sh [deb rhel] [--out DIR]`；`gen-parity.bash` 覆盖已启用目标、防呆用例与 README 轻量检查；`kvm-setup.sh` 保持原样不触碰。

- [ ] **Step 1: 抽取源片段与模板**

按 Spec「生成器」的顶层语句清单，把 `setup-deb.sh` / `setup-rhel.sh` 的函数与顶层语句切到 `common.sh` / `deb.sh` / `rhel.sh` 与两份模板；模板保留原头部用法注释并给出 `VERSION`，头注释在 shebang 之后且不含会变内容。抽取前把旧两脚本复制到 `$TMP_DIR` 作一次性基线。

- [ ] **Step 2: 写生成器**

按 Spec「生成器」1–7 实现 `tools/gen-setup.sh`：按自身位置解析路径、按目标工作、去 `\r` + `awk 1` 补末尾换行、sed 前 `-s` 检查、sed `r`+`d` 替换、模板占位符格式检查、sed 后残留 `@@` 检查、`$OUT/.gen-setup.tmp/` 临时目录 + `bash -n` + `chmod --reference` + 统一 `mv`、`trap` 清理。

- [ ] **Step 3: 写 `gen-parity.bash` 失败用例**

按 Spec「测试分层」写断言：逐字节 `cmp`（含连跑两次结果相同）、`bash -n`、无 `\r`、无 `@@`、函数计数/查重按行首 `name()`、函数集合 `declare -F`、顶层语句固定名单 + `declare -p`（`TS`/`BACKUP_DIR` 时间戳归一化）、`trap -p ERR`、`DEBUG=1` xtrace、README 脚本名与文件存在性、生成器防呆负向用例（复制 `tools/` 到 `$TMP_DIR` 后破坏副本：删片段、去尾换行、改 CRLF、拼错占位符）。

- [ ] **Step 4: 运行生成器并做一次性等价性检查**

Run:
```bash
bash tools/gen-setup.sh
# 新旧脚本分别 source 后比较全量函数体
for f in setup-deb setup-rhel; do
  ( source "scripts/$f.sh"; declare -f | sort ) > "$TMP_DIR/new-$f"
  ( source "$TMP_DIR/old-$f.sh"; declare -f | sort ) > "$TMP_DIR/old-$f"
  cmp "$TMP_DIR/old-$f" "$TMP_DIR/new-$f"
done
bash scripts/__tests__/run.sh
```
Expected: 两个 `cmp` 静默通过；测试 13 套全绿（A1 阶段 parity 只覆盖 deb/rhel）。

- [ ] **Step 5: Commit**

```bash
git add -A
git commit -m "refactor: generate setup-deb and setup-rhel from source fragments"
```

---

### Task 4: A2 — 生成式 kvm-setup.sh

**Files:**
- Create: `tools/script-src/{kvm-image-os,kvm-common,kvm-netguard,kvm-inventory,kvm-actions}.sh`, `tools/script-src/template-kvm.tpl`
- Modify: `tools/gen-setup.sh`（启用 kvm 目标）, `scripts/__tests__/gen-parity.bash`（kvm 目标与顶层语句名单）, `scripts/kvm-setup.sh`（生成物）

**Interfaces:**
- Consumes: Task 3 的生成器与 parity 套件。
- Produces: `gen-setup.sh` 三目标全启用；kvm 产物 82 个函数、11 个 net-guard 函数与 `setup-ip.sh` 逐字一致、版本号 `1.18`。

- [ ] **Step 1: 抽取 kvm 5 段与模板**

按 Spec「生成器」中 kvm 顶层语句清单（含 `trap` 426 与 DEBUG 块 79–81、`NET_GUARD_*` 697–705、`TS`/`BACKUP_DIR` 403–404 同段）切分；模板取原文件 1–81 行，第一个占位符放在 83 行前；`kvm-netguard.sh` 整段保留“注释 + `NET_GUARD_*` + 11 个函数”。抽取前复制旧 `kvm-setup.sh` 到 `$TMP_DIR`。

- [ ] **Step 2: 启用 kvm 目标并扩展 parity**

生成器默认处理三个目标；`gen-parity.bash` 把 kvm 纳入逐字节 `cmp`、顶层语句固定名单、防呆用例；按 Spec「kvm 专项」做新旧 `declare -f` 按名排序逐字节 `cmp` 的一次性检查。

- [ ] **Step 3: 生成并全量验证**

Run:
```bash
bash tools/gen-setup.sh
bash scripts/__tests__/run.sh
bash -n scripts/*.sh
cargo test --manifest-path setup-gui/Cargo.toml
cargo build --release
```
Expected: 13 套全绿（含 `net-guard.bash` 与 `kvm-setup.bash` 208 条断言）；Rust 测试与 release 构建通过；连跑两次 `gen-setup.sh` 后 `git status` 干净。

- [ ] **Step 4: Commit**

```bash
git add -A
git commit -m "refactor: generate kvm-setup.sh from five source fragments"
```

---

### Task 5: 终态复核

**Files:** 无（只读验证）

- [ ] **Step 1: 文档引用与现场日志复核**

Run:
```bash
grep -r docker_bakcup_scripts --exclude-dir=target --exclude-dir=.git --exclude='*-log.txt' . || true
git ls-files --eol | grep -E 'i/crlf|i/mixed' || echo 'no crlf/mixed in index'
```
Expected: 命中仅限 `docs/审查报告-20261217.md`、`.zcode/plans/`、`docs/superpowers/`；索引无 CRLF/mixed。

- [ ] **Step 2: WSL 冒烟（如测试机可用）**

Run: 对 `127.0.0.1:2222` 跑 `k8s → runtime → init`，以及 `kvm-setup.sh check`、`kvm-setup.sh oslist`。
Expected: 与重构前行为一致；若失败则停下排查，不带病交付。
