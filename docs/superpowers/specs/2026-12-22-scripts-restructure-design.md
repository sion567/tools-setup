# scripts/ 目录整理与生成式脚本 — 设计文档

日期：2026-12-22　版本：0.4

0.4 相对 0.3 的改动：生成器补上“片段缺失、末尾换行”两处防呆，并改为按目标生成；kvm 顶层语句清单补上漏掉的 `trap` 与 DEBUG 块；等价性比对从函数名升级为全量函数体；根 `.gitattributes` 改为先行的独立提交。

## 意图 / why

`scripts/` 现在混着三类东西：7 个主脚本、8 个藏在 `docker_bakcup_scripts/` 里的镜像/私服脚本、12 套桩测试。三个痛点：

1. `setup-deb.sh` / `setup-rhel.sh` 是同一套装机逻辑的两份拷贝：35 个同名函数里 13 个逐字相同、22 个已有差异，而且**没有任何逐字一致性检查盯着这对**——仓库里唯一的一致性防线 `net-guard.bash` 盯的是另一对拷贝（`setup-ip.sh` 与 `kvm-setup.sh` 的 11 个回滚原语）。改一处忘另一处是真实风险。
2. 文件越来越大：`kvm-setup.sh` 2515 行、`setup-deb.sh` 1240 行、`setup-rhel.sh` 1138 行。deb/rhel 的病根是“同一逻辑两份”，kvm 的病根是“单文件过大、82 个函数混在一起”。
3. 没有 GUI 时没法把 `scripts/` 直接拷到机器上照着装：缺一份自包含的离线手册；目录名 `docker_bakcup_scripts` 还有拼写错误。

目标是用**生成期的源片段**同时解决这两件事：消灭人工双份同步，并把大文件按职责拆开；同时把目录拍平、补齐离线 README 和换行符配置。远端仍然只拿到自包含单文件，离线拷贝习惯不变。

## 目标

- `scripts/` 下只有一个子目录 `__tests__/`；其余都是脚本文件，外加 `README.md` 和数据模板 `images.txt.example`。
- 删除 `docker_bakcup_scripts/`（bakcup 拼写错误顺手解决），其中 8 个脚本移到 `scripts/` 根。
- 删除仓库里的 `images.txt`，只保留 `images.txt.example`；脚本运行时读的是**当前工作目录**下的 `images.txt`，由 `gen-images.sh` 或 GUI 现场生成。
- 新增 `scripts/README.md`：没有 GUI 时，拷走整个 `scripts/` 目录就能按文档完成安装。
- `setup-deb.sh` / `setup-rhel.sh` 改为生成物：人只改源片段，生成器产出两个自包含单文件；新增 parity 测试保证“生成物 == 生成结果”，手改产物当场红。
- `kvm-setup.sh` 也改为生成物：同一生成器按 5 段源片段产出**单个**自包含脚本，保留 82 个函数、子命令、版本号 `1.18` 与现有输出契约；作为本期第二阶段落地。
- 根 `.gitattributes` + `.editorconfig` 保证 LF / UTF-8 / 4 空格缩进，消除 Windows `core.autocrlf=true` 带来的 CRLF 隐患。根 `.gitattributes` 第一行用 `* text=auto eol=lf` 覦盖全仓文本文件（含 `.rs`，与 `.editorconfig` 一致），脚本类型再显式钉一遍；它作为第一个独立提交落地（见“落地顺序”）。
- 根 `.gitignore` 增加 `images.txt`（不入库，避免 `gen-images.sh` / GUI 现场生成的清单被误提交）和生成器的临时目录 `.gen-setup.tmp/`（中断残留也不会被提交；`.gitattributes` 不能阻止跟踪）。
- 所有现有测试继续测**生成后的脚本**（真正交付、真正被 GUI 内嵌的东西），不测片段本身。

## 非目标

- 不改任何脚本行为、子命令、参数和输出契约；本次是整理与防呆，不是功能升级。
- 不引入运行时公共库：远端不能因为漏拷 `common.sh` 而崩。
- 不改 `kvm-setup.sh` 的子命令、参数、输出契约、版本号 `1.18` 和 11 个 net-guard 函数的逐字内容；只改源码组织方式。
- 不改 GUI 步骤语义、步骤顺序或 `ScriptName` 枚举；只改 8 处 `include_str!` 路径。

## 约束

- 脚本以 root 在真实机器改网络、装包、配 containerd、初始化/重装 K8s；`bash -n` 查不出逻辑错误，必须靠桩测试。
- GUI 用 `include_str!` 内嵌脚本（`setup-gui/src/scripts.rs:9`），改脚本后必须重建 GUI 才算交付。
- GUI 版本探测 `ScriptName::version_of()` 只扫前 100 行找 `VERSION="x"`（`setup-gui/src/scripts.rs:117`）；`setup-gui/src/scripts.rs:374` 硬编码了 5 个版本断言，改版本时两处要同步。
- `setup-proxy.sh` 头部代理常量会被 GUI 在上传前做文本替换（`setup-gui/src/scripts.rs:203`），不在本次改造范围。
- 当前测试 12 套、654 条断言，在 Git Bash 下全量约 5 分 18 秒；新增的 parity 测试必须很轻（毫秒级）。
- 现状 `core.autocrlf=true`，仓库根没有 `.gitattributes`，只有即将删除的子目录里有一份；`scripts/*.sh` 实测均为 LF——只是没被重新 checkout 过：被 checkout 过的 `setup-gui/src/*.rs` 在工作区就是 CRLF，同样的事随时会落到脚本上。索引里全部是 LF，加根 `.gitattributes` 后不需要 `git add --renormalize`。
- 两份装机脚本的公共函数顺序并不完全一致（例如 `k8s_kernel_sysctl` 与 `disable_swap_permanent` 的先后不同），所以生成器不能靠无脑 `cat` 单份 `common.sh` 同时复刻两份旧文件。
- `kvm-setup.sh` 现有 82 个函数、208 条断言；其中 11 个 net-guard 函数与 `setup-ip.sh` 有逐字一致测试（`scripts/__tests__/net-guard.bash`），拆分时必须原样保留，不能顺手改名或改格式。
- GNU sed 的 `r` 命令打不开片段文件时按空文件处理，退出码仍是 0（Git Bash 自带的 4.9 实测）；片段末尾没有换行时，`r` 会把片段最后一行和模板下一行粘成一行。生成器不能指望 sed 替它报错。

## 方案（已选 A：生成式源片段）

### 目录形态

```
# 仓库根（tools-setup/）下：
tools/
  script-src/
    common.sh          # deb/rhel 两边逐字相同的逻辑
    deb.sh             # apt 换源、docker apt repo、家族判定等
    rhel.sh            # dnf 换源、dnf5、firewalld/SELinux 等
    kvm-image-os.sh    # 云镜像 URL、代号表、oslist/osdb
    kvm-common.sh      # 日志、家族判定、包管理、凭据/结果输出
    kvm-netguard.sh    # 11 个回滚函数，整段保持逐字不变
    kvm-inventory.sh   # inventory / 磁盘占用 / usage
    kvm-actions.sh     # install/bridge/create/snapshot/clone 等动作
    template-deb.tpl   # shebang + VERSION + @@COMMON@@ + @@DEB@@
    template-rhel.tpl  # 同上，@@COMMON@@ + @@RHEL@@
    template-kvm.tpl   # shebang + VERSION + @@KVM_IMAGE_OS@@ + @@KVM_COMMON@@ + @@KVM_NETGUARD@@ + @@KVM_INVENTORY@@ + @@KVM_ACTIONS@@
  gen-setup.sh         # 纯文本替换，按目标生成，支持 --out DIR，写临时文件后原子替换

scripts/
  setup-deb.sh         # 生成物，入 git，GUI 内嵌，用户拷贝
  setup-rhel.sh        # 生成物
  kvm-setup.sh         # 生成物（第二阶段）
  README.md            # 离线安装手册
  images.txt.example   # 数据模板（唯一数据文件）
  __tests__/           # 唯一子目录
  …其余 12 个脚本

.editorconfig          # 新增（仓库根）
.gitattributes         # 新增（仓库根，替换子目录那份）
```

### 生成器

`tools/gen-setup.sh` 用 Bash + `sed` 实现，无新依赖、不含业务逻辑。多行替换用 `sed -e '/@@X@@/{r 片段文件' -e 'd}'`（`r` 把片段排在当前行之后输出，`d` 丢掉占位行本身，产物不会多出空行；写成 `r` + `s/@@X@@//` 会在每个片段前留一个空行）；不要用 `s/@@X@@/$(cat 片段)/` 这类替换式写法——多行内容与 `&`、`\`、`/` 会炸：

1. 所有路径按脚本自身位置解析（先 `cd` 到 `tools/script-src/`），不依赖调用方 cwd（从仓库根、`tools/` 或 `setup-gui/` 跑结果一致）；默认输出目录与 `--out` 都先解析成绝对路径再 `cd`。
2. 按目标工作：`gen-setup.sh [deb rhel kvm] [--out DIR]`，不带目标时处理所有存在模板的目标；未启用的目标（A1 阶段的 kvm）不生成、不校验，也不触碰 `scripts/kvm-setup.sh`。支持输出目录参数（默认仓库 `scripts/`）；parity 测试用 `--out "$TMP_DIR"` 重新生成，不污染仓库产物。
3. 读模板与全部片段时统一去掉行尾 `\r`（`sed 's/\r$//'`），写出固定 LF；片段与模板都必须以换行结尾，并由生成器在这一步强制补上（如 `awk 1`）——GNU sed 不会替缺失的末尾换行补齐，`r` 会把片段最后一行和模板下一行粘成一行（实测得到 `x2VERSION="1.1"`；粘上的是注释行时 `bash -n` 照样通过，运行时才炸）。`.editorconfig` 的 `insert_final_newline` 只管编辑器保存，不能当兜底。
4. 把 `@@COMMON@@` 替换为 `common.sh` 内容，把 `@@DEB@@` / `@@RHEL@@` 替换为家族片段；kvm 模板同理替换 5 个 `@@KVM_*@@` 占位符。占位符必须独占一行，生成器先检查模板里每个含 `@@` 的行都形如 `@@NAME@@`，不是就报错（`r` 是在匹配行之后追加，占位符前面还带着文字时那一行会被原样留下）。
5. 自检分两段。**跑 sed 之前**：模板用到的每个片段文件都必须存在且非空（`[[ -s ]]`），否则直接报错退出。这一步不能省，也不能指望 sed 报错——GNU sed 的 `r` 打不开文件时按空文件处理、退出码仍是 0，占位符又被清掉了，事后的“残留 `@@`”检查不会红；parity 用同一个生成器重新生成，照样逐字节一致，产物缺一整段却全绿。**生成之后**：产物中不得残留 `@@` 占位符、模板里每个占位符都必须被替换到；拼错占位符直接报错退出（残留占位符在注释里 `bash -n` 查不出）。
6. 本次目标的产物先全部写到临时目录并逐个 `bash -n`，全通过后再逐个 `mv` 原子覆盖 `scripts/` 下的同名文件，避免只更新一半。临时目录放在输出目录内部（如 `$OUT/.gen-setup.tmp/`，目录名已进 `.gitignore`）并用 `trap` 清理：Windows 上 `/tmp` 和仓库不在同一个盘时，`mv` 是“复制 + 删除”，不是原子重命名。替换前用 `chmod --reference=<旧产物>` 沿用权限位（旧产物不存在就不动）——索引里这些脚本是 `100644`，Windows 工作区是 755，写死 `chmod 755` 会让 Linux 上重新生成后多出一条 mode 变更。
7. 产物头部写“自动生成，请勿手改；修改请改 `tools/script-src/`”以及重新生成命令；头注释必须放在 shebang **之后**，且不能把 `VERSION` 挤出前 100 行（`ScriptName::version_of()` 只扫前 100 行；当前 `VERSION` 在 kvm 第 61 行，加几行无碍但格式要固定）。头注释里不写生成时间、绝对路径、用户名这类会变的内容——parity 是逐字节比对，写了就永远红。

首次抽取时把现有三份脚本切到片段里，保留旧脚本到临时目录作一次性基线。切片不止函数——**函数定义之间散落的顶层语句必须逐条盘点归属**（deb/rhel 实测清单如下；kvm 已先行盘点，A2 开工时再复核）：

- 两边同值，进 `common.sh`：`K8S_SERIES_DEFAULT` / `PAUSE_IMAGE` / `IMAGE_REPO` / `CNI_URL` / `CALICO_URL`、DEBUG if 块、`trap 'on_error …' ERR`（deb:56 / rhel:61）。
- 进模板：三份脚本开头的完整用法/支持范围头注释（deb 1–26 行、rhel 1–31 行、kvm 1–58 行的说明块）原样保留在模板里，不丢维护信息；`VERSION`（deb 1.1 / rhel 1.2 / kvm 1.18）由模板给出。kvm 的模板取原文件 1–81 行整体（说明块 + `set -Eeuo pipefail` + `VERSION` + 62–77 行的版本变更注释 + 79–81 行的 DEBUG if 块），第一个占位符放在 83 行“默认参数”注释之前；deb/rhel 的 DEBUG if 块两边逐字相同，归 `common.sh`。
- 家族专属，进家族片段：deb 的 `HEARTBEAT_INTERVAL`（deb:112，位于函数之间）、`DOCKER_APT_KEYRING` / `DOCKER_APT_SOURCES`（deb:253-254，同样在函数之间）。注意 rhel **没有** `HEARTBEAT_INTERVAL` 顶层定义，不得抽进 common.sh 顺手统一，否则违反"不改行为"非目标。
- kvm 顶层语句（A2 开工盘点结果）：除进模板的 1–81 行外，还有 `APP_DIR` / `DEFAULT_OS_VARIANT` / `IMG_BASE_*`(85–103)、`VM_DIR`(366)、`TS=$(date +%Y%m%d-%H%M%S)` 与 `BACKUP_DIR`(403–404，source 时即执行 `date`)、`OS_RELEASE_FILE`(442)、`STDIN_SECRET_PREFIX`(635)、`RESULT_*/INV_*/STORAGE_*/BRIDGES_*/OSIDS_BEGIN/SECTIONS_END`(638–651)、`SYSFS_NET`(654)、`NET_GUARD_*`(697–705，含 `NET_GUARD_EXPORT_VARS="BACKUP_DIR"`)、`OSLIST_FILTER`(1266)、`OSDB_MIN_FEDORA` / `OSDB_RELEASE`(1341–1342)。另有两条容易漏的非赋值语句：`trap 'on_error …' ERR`（426，紧跟 `on_error` 定义，随它进 `kvm-common.sh`）和 DEBUG if 块（79–81，进模板，见上一条）。5 段片段不是纯函数桶，这些语句要逐条归段（net-guard 原生连续块实为“注释 + `NET_GUARD_*` + 11 个函数”）；顶层赋值之间有引用关系的必须同段且保持先后（`BACKUP_DIR` 引用 `$TS`，403–404 两行一起走；它们紧挨 `die` / `on_error`，归 `kvm-common.sh`）；重排后 `VERSION` 仍须在前 100 行。
- 除 trap 以字符串引用 `on_error` 外，没有源生期函数调用（`need_root` / `detect_distro` 都在函数体内被调用；三份脚本的行首顶层语句已逐条核过，只有赋值、`trap` 和 DEBUG 块），函数重排本身安全。

deb/rhel 因为函数顺序不同，**不要求产物与旧脚本逐字节相同**；等价性由新旧脚本的全量函数体比对（两边分别 source 后 `declare -f`，按函数名排序后逐字节 `cmp`）+ 顶层语句清单核对 + 现有断言 + 人工 diff 复核保证。只比“函数名集合相等”抓不到切边界丢了几行函数体的情况；kvm 也按这个口径做（见“测试分层”）。抽取完成后删除临时基线。

落地顺序与提交拆分：**C0** 根 `.gitattributes` + `.gitignore`（`images.txt`、`.gen-setup.tmp/`）作为第一个独立提交先落地——8 个脚本一旦离开带 `.gitattributes` 的子目录，`core.autocrlf=true` 下任何一次 checkout 都会把它们悄悄转成 CRLF（`git status` 看不出来），随后被 `include_str!` 内嵌；**C1** 目录拍平（移 8 个脚本 + GUI 8 处 `include_str!` 路径 + 4 套测试 `load_script` 路径 + 删除子目录那份 `.gitattributes`）必须**原子落地**在同一次提交，否则 `cargo test` 与测试立刻红；之后再拆生成式脚本，分两次提交：**A1** 完成 deb/rhel（生成器只启用 deb/rhel 两个目标），parity 绿、654 条断言全过；**A2** 用同一生成器拆 `kvm-setup.sh`，按上述 5 段抽取、保留 82 个函数和 net-guard 逐字内容，208 条断言 + 函数集合检查兜底。A1、A2 分 commit，A2 出问题只回退 A2 那个提交，不影响 A1。

> **落地记录（2026-12-22 补记）**：实际已以单个提交 `35be947` 一次落地，C0/C1/A1/A2 合并，未按上述顺序拆分。落地后核对索引全部为 LF，13 套脚本测试（基线 654 条 + `gen-parity`）全绿，GUI `cargo test` 通过；代价是无法单独回退 A2。后续重构仍按阶段独立提交。

### 测试分层

- 行为测试：现有 12 套继续测**生成后的脚本**。deb/rhel/kvm 三个套件 `load_script` 路径不变，断言几乎不用改；另 **4 个套件要同步改路径**——`push-images.bash:11`、`setup-registry.bash:13`、`setup-registry-client.bash:19`、`sync-images.bash:12` 的 `load_script docker_bakcup_scripts/xxx.sh` 改为 `load_script xxx.sh`。测的是真正交付的东西。
- 生成一致性测试（新增 `scripts/__tests__/gen-parity.bash`）：
  - 重新生成到临时目录（`gen-setup.sh --out "$TMP_DIR"`），与仓库产物逐字节 `cmp`；只检查已启用的目标（A1 阶段是 deb/rhel，A2 之后是三个），连生成两次结果相同（证明产物头没带时间戳之类会变的内容）；
  - 已启用目标的产物 `bash -n`；
  - 片段、模板、产物、新 `scripts/README.md` 都不允许出现 `\r`；
  - 产物中不得残留 `@@` 占位符；
  - 每个函数在每个产物中只定义一次，且片段里的函数集合完整出现在对应产物里；两件事用两种手段：**计数与查重走文本**——三份脚本（连同 `setup-ip.sh`）的全部函数定义都在行首、`name() {` 形式，行首定义数与 `declare -F` 的数量完全一致（40/43/82/37），匹配行首的 `name()` 即可统计；**集合用 `declare -F`**（source 之后取函数名）。不能用 `declare -F` 查重：后定义的会覆盖先定义的，只剩一个。也不要靠切函数体来数函数：`kvm-setup.sh` 有 3 个单行函数 `host_arch()`(445)、`net_guard_on()`(708)、`net_guard_applied()`(786)，按“行首 `}` 收尾”提取会误判；
  - 三个产物都保留顶层语句——函数集合检查抓不到顶层语句丢失，而这正是首次抽取最容易出错的地方（kvm 的 `trap` 与 DEBUG 块就曾漏在盘点清单外）。每个产物一份顶层变量名清单，写成固定名单（deb：`K8S_SERIES_DEFAULT` `PAUSE_IMAGE` `IMAGE_REPO` `CNI_URL` `CALICO_URL` `HEARTBEAT_INTERVAL` `DOCKER_APT_KEYRING` `DOCKER_APT_SOURCES`；rhel 是前五个；kvm 是上面清单里的全部常量），source 后用 `declare -p` 取实际集合比对，`TS` / `BACKUP_DIR` 里的时间戳归一化后再比。另有两条专项：`trap -p ERR` 的输出与预期一致；以 `DEBUG=1` source 后 xtrace 处于开启状态（在子进程里判断 `[[ $- == *x* ]]`）；
  - README 轻量检查并入本文件（不新增独立 `.bash`，套件数保持 12+1=13）：15 个脚本名都能在 README 中匹配到、清单里的脚本文件都存在。
- kvm 专项：产物函数集合等于旧脚本的 82 个函数；11 个 net-guard 函数与 `setup-ip.sh` 的逐字一致测试继续通过；`kvm-setup.bash` 的 208 条断言不降级。首次抽取另有一次性检查，趁临时基线还在时做：新旧脚本分别 source 后的全量 `declare -f` 输出按函数名排序逐字节 `cmp`，保证 82 个函数的函数体一个字都没变（`declare -f` 不含函数内注释，比“逐字”弱一档，对行为等价足够）。
- 片段静态检查并进同一套件：`common.sh` 不出现 apt/dnf 专有命令（按命令词匹配；这 13 个函数目前不含 apt/dnf/yum 字样）；`VERSION`（在模板里）与 `K8S_SERIES_DEFAULT` / `PAUSE_IMAGE` / `IMAGE_REPO` / `CNI_URL` / `CALICO_URL`（在 `common.sh` 里）在模板加片段的全部源文件里各只定义一次；`kvm-netguard.sh` 不与其它片段共享定义；模板用到的片段文件都存在且非空；
- 生成器防呆（同一套件，数据放 `$TMP_DIR`）：把 `tools/` 整个复制到 `$TMP_DIR`，只对副本做破坏性用例，不碰仓库里的片段和产物（生成器按自身位置解析路径，副本用的就是副本里的片段）。删掉任一片段 → 必须非零退出，且预先放在输出目录里的同名占位文件原样不动（证明没有写出半成品）；把某片段末尾换行去掉、或改成 CRLF → 产物仍与仓库产物逐字节一致（证明生成器自己补了换行、去了 `\r`）；模板里放一个拼错的占位符 → 非零退出。
- 不把片段当独立脚本跑行为测试：片段没有完整 shebang、`set -Eeuo pipefail`、`main` 守卫；测片段会测到不上线的代码，且片段改了忘生成时行为测试仍全绿，反而危险。

### scripts/README.md（离线手册）

内容自包含，不依赖 `docs/` 是否存在：

- 文件清单：15 个脚本一句话用途 + `images.txt.example`。
- 典型顺序：静态 IP → 时间 → 代理 → 换源 → Docker/K8s → KVM/K8s day-2。
- 镜像备份/私服单独成章：**把现有 `scripts/docker_bakcup_scripts/README.md`（约 15 KB）的内容并进来**，保留 zstd/分片、blob 缺失预检、registry/Harbor 部署、skopeo 直推等全部操作细节，不丢弃。它正是离线手册的后半本；上面的 15 行清单是速查表，详细章节是操作手册，两者并存不冲突。注意该旧 README 189 行全是 CRLF，并入时用 `tr -d '\r'` 归一化，避免混合换行；文中“仓库已配 `.gitattributes`”一处改指仓库根那份。新增的 README 测试只做轻量检查：“15 个脚本名在 README 中任意位置出现即可”，不按“一段一条”解析。
- 前置条件：bash、root/sudo、curl、代理环境；`chmod +x`。
- 远端放置路径：`~/.config/linux-setup-gui/`（与 GUI 的 `remote_path` 一致）。
- 输出契约：`[STATUS] ok|changed|skipped|failed`、`---END---` / `---OSIDS---` 定界块。
- 最小版本兼容表（K8s 窗口、containerd 门槛、pause tag），并说明完整台账在 `docs/脚本升级日程与版本兼容台账.md`（若只拷了 `scripts/`，以本表为准）。
- 明确写：`setup-deb.sh` / `setup-rhel.sh` / `kvm-setup.sh` 是生成物，离线使用直接拷产物即可，不要手改。
- 测试入口：`bash scripts/__tests__/run.sh`。
- 换行符警告：脚本必须 LF，不要用记事本另存为 CRLF。

README 的轻量检查并入 `gen-parity.bash`（见“测试分层”）：README 列出的脚本文件都存在、每个脚本名都能在 README 中匹配到、README 无 `\r`。

### GUI 同步

- `setup-gui/src/scripts.rs`：8 处 `include_str!` 路径从 `../scripts/docker_bakcup_scripts/xxx.sh` 改成 `../scripts/xxx.sh`；`ScriptName::` 名字映射不变。
- `ScriptName::KvmSetup` 名字映射不变，版本号 `1.18` 不变；版本断言若因抽取发生变化，同步 `setup-gui/src/scripts.rs:374`；否则不动。
- 改完执行 `cargo test --manifest-path setup-gui/Cargo.toml` 与 `cargo build --release`，确认内嵌路径和版本解析正常。

### 文档与注释同步

- 更新活文档：`docs/README.md`、`docs/私服镜像清单.md` 里指向 `docker_bakcup_scripts/` 的路径改为 `scripts/`。
- 更新代码注释：`setup-gui/src/steps/builtin.rs:1668` 的“详见 docker_bakcup_scripts/README 第五节”改成“详见 scripts/README.md 的镜像备份/私服章节”。
- 更新 `AGENTS.md`：目录与职责补 `tools/script-src/` 与 `tools/gen-setup.sh` 的生成流程，加“生成物勿手改、改片段后先跑生成器再重建 GUI”的约定；net-guard 归属与测试套件数已先行修正（2026-12-22），落地时按新目录形态再核对一遍即可。
- **不改** `docs/审查报告-20261217.md`：那是带日期的历史审查记录，P3-1 条目存在的意义就是记录当时发现的问题；改写历史会丢审计信息。验证口径相应收窄（见验证步骤 7）。

### 换行符与格式

根 `.gitattributes`（替换子目录那份）。第一行 `* text=auto eol=lf` 让全仓文本文件在工作区都是 LF，把 `.rs` 等其余类型也管起来，和 `.editorconfig` 的要求一致（现在 `setup-gui/src/*.rs` 在工作区就是 CRLF）。索引里全部是 LF，所以加上后不需要 `git add --renormalize`，也不会产生内容 diff；工作区已是 CRLF 的文件等下次被 git 重写时自然变回 LF：

```gitattributes
# 全仓文本文件一律 LF（eol=lf 优先于 core.autocrlf，与 .editorconfig 一致）；二进制由 git 自动识别、不转换
*                  text=auto eol=lf
# 要在 Linux 上执行的脚本与数据模板，显式再钉一遍
*.sh               text eol=lf
*.bash              text eol=lf
*.tpl               text eol=lf
*.md                text eol=lf
# images.txt 不入库（见 .gitignore），不经过 git，属性管不到它，这里不列
images.txt.example  text eol=lf
```

根 `.editorconfig`：

```ini
root = true

[*]
charset = utf-8
end_of_line = lf
insert_final_newline = true
trim_trailing_whitespace = true
indent_style = space
indent_size = 4

[*.md]
trim_trailing_whitespace = false
indent_size = 2
```

脚本既有格式约定（不是新发明）：4 空格缩进；中文注释、运行时英文输出；`set -Eeuo pipefail`（docker 备份类历史用 `set -uo`、`export.sh` 故意无 `-e`，均已记录在 `docs/审查报告-20261217.md:55`）；长耗时命令用 `run_with_heartbeat` / `apt_install` 打进度；文件末尾保留 `if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then main "$@"; fi` 守卫；输出 `[STATUS]` 与定界块契约；测试用 `t_<name>` + `stub` + `$TMP_DIR`。不新增 `.shellcheckrc`，保持现有带理由的局部 `# shellcheck disable=` 写法。

## 取舍

- **A 生成式源片段（已选）**：人只改 1 份源，生成 2/3 份自包含单文件；远端不用公共库，离线拷贝习惯不变；`kvm-setup.sh` 后续按职责拆段（A2），直接解决最大文件不好维护的问题。代价：首次抽取的一次性工作、生成器必须极简、团队约定“不许手改产物”。
- **B 合并成单脚本、运行时探测家族**：像 `setup-ip.sh` 那样一个文件走天下，无生成步骤。但单文件反而更大（约 1800 行），两个家族分支堆一起，且与“文件太大”的初衷相悖。放弃。
- **C 保持双文件、只加强 parity 测试**：零架构改动，把 13 个逐字相同函数和所有版本常量纳入比对。但人工双份维护税还在，文件继续大。放弃。

## 验证

以下按 A2 完成后的终态写；A1 阶段生成器与 gen-parity 只覆盖 deb/rhel 两个目标，其余步骤相同。C0 提交后先单独确认一次：`git status` 干净，`git ls-files --eol` 里没有 `i/crlf`、`i/mixed`（证明加根 `.gitattributes` 没有引发重新归一化）。

1. `bash tools/gen-setup.sh` → 生成物与仓库文件逐字节一致（parity 测试绿）；连跑两次后 `git status` 仍然干净。
2. `bash scripts/__tests__/run.sh` → 13 套（12 套基线 + 新增 `gen-parity`）全绿（当前基线 654 条断言，其中 kvm 套 208 条）。
3. `bash -n scripts/*.sh` → 全部通过。
4. `cargo test --manifest-path setup-gui/Cargo.toml` → 内嵌路径与版本断言通过。
5. `cargo build --release` → exe 构建成功；确认脚本中心能导出新路径下的脚本。
6. WSL 测试机（127.0.0.1:2222）跑一次 `k8s → runtime → init`，并跑 `kvm-setup.sh check` / `kvm-setup.sh oslist` 冒烟；本期不改行为，若失败必须停下排查而不是带病合并。
7. 人工复核：无 `docker_bakcup_scripts/` 目录；`grep -r docker_bakcup_scripts --exclude-dir=target --exclude-dir=.git --exclude='*-log.txt'`（仓库根的 `*-log.txt` 是用户现场日志，不许改，排除掉）只允许命中 `docs/审查报告-20261217.md`（历史记录，刻意保留）、`.zcode/plans/`（一次性计划文件，非交付物）和 `docs/superpowers/`（本设计文档及其后续 plan，按 docs/superpowers/ 入库惯例保留）；代码、测试、`scripts/`、`docs/README.md`、`docs/私服镜像清单.md` 中必须零命中。

## 风险与对策

| 风险 | 对策 |
|---|---|
| Windows CRLF 渗进产物，Linux shebang 变 `#!/usr/bin/env bash\r` | 根 `.gitattributes` 强制 LF；生成器读片段与模板都去 `\r`；parity 测试检查无 `\r` |
| 首次抽取把函数放错家族、漏函数或漏顶层语句（trap/DEBUG 块/家族常量） | 三份顶层语句清单（kvm 含 `trap` 426 与 DEBUG 块）+ gen-parity 顶层语句断言 + 新旧全量函数体比对 + 654 条断言 + 人工 diff 复核 |
| 抽取把原头部用法/支持范围注释丢掉 | 原头部说明块整体进模板；人工 diff 复核 |
| kvm 抽取漏函数或破坏 net-guard 逐字一致 | 82 函数集合检查 + 208 条断言 + `net-guard.bash` 逐字比对；A2 可单独回退 |
| 函数集合解析漏掉单行函数（`host_arch` / `net_guard_on` / `net_guard_applied`），或用 `declare -F` 查不出重复定义 | 计数与查重按行首 `name()` 文本匹配，集合用 `declare -F`；不按“行首 `}`”切函数体 |
| 生成器只替换了一半产物，或重新生成后产物权限位变了 | 本次目标的产物全部写临时目录（放在输出目录内）并 `bash -n` 通过后再统一 `mv`；替换前 `chmod --reference` 沿用旧产物权限 |
| 占位符拼错/遗漏、模板残留 `\r` | 生成器自检残留 `@@` 与未替换占位符并报错；片段与模板都去 `\r` |
| 片段文件缺失或为空（GNU sed `r` 静默当空文件、退出码 0，事后自检不会红） | 生成器在 sed 前逐个检查片段存在且非空；gen-parity 负向用例：删掉片段必须非零退出且不写产物 |
| 片段末尾缺换行，与模板下一行粘连（粘上的是注释时 `bash -n` 查不出） | 生成器去 `\r` 的同一步强制补末尾换行；gen-parity 用去掉尾换行的副本验证产物不变 |
| kvm 抽取时丢了顶层 `trap` / DEBUG 块（0.3 的盘点清单曾漏掉） | 清单已补全；gen-parity 断言 `trap -p ERR` 与 `DEBUG=1` 加载后 xtrace 开启 |
| 目录拍平后、根 `.gitattributes` 落地前被 checkout 成 CRLF | `.gitattributes` 作为 C0 第一个提交先落地 |
| A1 阶段生成器误动尚未拆分的 `kvm-setup.sh` | 生成器按目标工作，未启用的目标不生成、不校验、不触碰 |
| 现场生成的 `images.txt` 被误提交 | `.gitignore` 增加 `images.txt` |
| 并入旧 README 带入 CRLF | 并入时 `tr -d '\r'`；gen-parity 检查新 README 无 `\r` |
| 有人手改生成物 | 产物头注释 + parity 测试逐字节比对，当场红 |
| 生成器有 bug 写坏文件 | 只做占位符替换、无逻辑；先写临时文件、`bash -n` 通过再原子替换 |
| 改完产物忘了重建 GUI | 文档和验证清单里显式列出；GUI 内嵌机制不变 |

## 留给 builder 的决定

- 片段的具体切分粒度按函数职责组确定（`common.sh` 可再拆 `common-containerd.sh` / `common-k8s.sh`），只要 parity 测试通过、产物函数集合完整即可。
- 首次抽取后是否保留旧脚本的一个只读快照到 `docs/` 作为追溯材料——默认不保留，避免仓库里再出现“两份”。
- kvm 的 5 段划分是建议，builder 可按函数职责微调，但必须保留 net-guard 11 个函数逐字不变、产物函数集合等于旧脚本 82 个函数、全量函数体与旧脚本一致（`declare -f` 按名排序比对）、208 条断言不降级；A2 可独立回退，不影响 A1。
