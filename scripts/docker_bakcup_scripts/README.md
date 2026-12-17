# Docker 镜像备份 / 导入工具集

镜像站被封锁、国内源关闭后拉不到镜像。本工具集用于把**本机已有的全部镜像**全量导出备份、统一汇总管理；将来上了 registry / Harbor，汇总机上的包可以直接 load + push，无需各组重弄。

## 一、三个脚本分别干什么、在哪台机器跑

| 脚本 | 作用 | 在哪跑 |
|------|------|--------|
| `gen-images.sh` | 生成本机**全量镜像清单** `images.txt`（含 compose/k8s 里声明但本机缺失的镜像提示） | 源机（有 docker 的各组机器） |
| `check-images.sh` | 预筛 **blob 缺失**的镜像（CONTENT SIZE 异常小，`docker save` 必产出坏包，详见注意事项） | 源机，导出前先跑一遍 |
| `export.sh` | 按清单导出镜像 tar → 生成校验文件 → 打成完整包 | 源机 |
| `import.sh` | 校验各组交来的包 → `docker load` →（可选）push 到 registry/Harbor | 汇总机 |

**执行方式**：`./xxx.sh` 或 `bash xxx.sh` 均可（脚本已做保护，误用 `sh xxx.sh` 也会自动切回 bash）。

**环境要求**：bash、docker（gen/export 需要）、sha256sum；`zstd` 可选（没装则不压缩，文件偏大）。

---

## 二、源机：备份流程（每台机器 / 每组都这么跑一遍）

```bash
# 1. 生成清单：本机全部带 tag 镜像，自动去重、排除 dangling
./gen-images.sh

# 2. 检查清单，按需删减（缺失的镜像以 # 注释列出，不会被导出）
vim images.txt

# 3. 导出。<组名> 用来区分来源，如 测试组、订单组、机器名
./export.sh 测试组          # 第一次先挑 1~2 个小镜像试跑，确认流程通
```

跑完在当前目录生成（带日期后缀）：

| 文件 | 说明 |
|------|------|
| `<组名>-full-export-日期.tar` | **⭐ 交给汇总机的包**（逐镜像 tar + CSV 清单 + checksum + 日志 + images.txt） |
| `<组名>-checksum-日期.txt` | 包内文件校验（已含在 full-export 包里） |
| `<组名>-exported/` | 逐镜像 tar 原始文件（full-export 就是打的它，确认无误后可删） |
| `<组名>-images-日期.csv` | 每个镜像的导出结果（状态 OK/FAILED） |
| `<组名>-export-日期.log` | 导出过程日志，失败看这里 |
| `<组名>-part-*` + `-part-checksum.txt` + `-part-restore.txt` | **默认不生成**；`WITH_MERGED=1` 导出且合并包超 2G 时才有（见方式 B） |

复查已有导出是否完好：

```bash
./export.sh check 测试组    # 校验指定组；不带组名则校验当前目录下所有组
```

---

## 三、传包到汇总机

**方式 A（推荐）**：直接传 `<组名>-full-export-日期.tar`。

**方式 B（传输介质有单文件大小限制时才用）**：默认**不生成**合并包/分片（full-export 已含全部镜像，够用）；确需分片时导出命令加 `WITH_MERGED=1`，交付时把全部分片 + `<组名>-part-checksum.txt` + `<组名>-part-restore.txt` 一起传给汇总机：

```bash
sha256sum -c 测试组-part-checksum.txt                 # 先校验分片
cat 测试组-part-* | tar -xf -                         # 未压缩（源机没装 zstd）
cat 测试组-part-* | zstd -d | tar -xf -               # 压缩过（源机装了 zstd）
```

> **要不要加 `zstd -d` 怎么判断**：`.tar` 和 `.tar.zst` 切出来的分片文件名相同（都是 `组名-part-aa/ab/...`），文件名本身区分不了。三个途径：
> 1. 同目录的 `组名-part-restore.txt`（导出时自动生成，写明来源文件和确切还原命令）——**优先看这个**
> 2. 手动判别：`head -c 4 测试组-part-aa | od -An -t x1`，输出 `28 b5 2f fd` 就是 zstd 压缩流
> 3. 源机导出完成时的控制台输出会打印对应还原命令
>
> 注意：import.sh 只认逐镜像 tar 和完整包，**裸分片不能直接丢进组目录**，必须先还原。

---

## 四、汇总机：导入流程

收到的 full-export 包解压到 `submissions/<组名>/` 下：

```bash
mkdir -p submissions/测试组
tar -xf 测试组-full-export-*.tar -C submissions/测试组

# 1. 只校验，不动 docker
./import.sh check submissions

# 2. 校验 + docker load（load 后镜像名/tag 与源机一致）
./import.sh load-only submissions
```

两个模式都支持不传目录参数，默认 `./submissions`；都会在当前目录生成 `*-summary-*.csv` 结果表。

---

## 五、（将来）推到 registry / Harbor

包 load 进来之后，一条命令打 tag + push：

```bash
# 推到本地/内网 registry:2
./import.sh registry submissions localhost:5000

# 推到 Harbor（host/项目名，自动剥掉 http(s):// 前缀；需先 docker login）
./import.sh harbor submissions registry.internal:443/base
```

优先按组目录里的 CSV 清单逐个推（只推状态 OK 的）；找不到 CSV 时会退化成推本机全部镜像（影响大，注意确认）。

---

## 六、常用命令速查

```bash
./gen-images.sh                    # 生成 images.txt（已存在会先备份成 .bak）
./check-images.sh [阈值%]          # 预筛 blob 缺失镜像（默认 CONTENT<DISK*10% 判可疑，exit 2=有可疑）
./export.sh <组名>                 # 按清单导出（默认只出 full-export，不生成合并包/分片）
./export.sh check [组名]           # 校验已有导出
./import.sh check [目录]           # 校验各组包
./import.sh load-only [目录]       # 校验 + load
./import.sh registry [目录] [URL]  # load + push 到 registry:2
./import.sh harbor [目录] [URL/项目] # load + push 到 Harbor
./export.sh --help / --version     # 各脚本同支持
```

## 七、注意事项

- `images.txt` 每行一个 `镜像名:标签`，`#` 开头为注释；模板见 `images.txt.example`。
- `gen-images.sh` 只扫描**当前目录**的 `docker-compose*.yml` / `compose.yml` 声明；k8s 需本机 `kubectl` 可连通集群。
- 同一天重跑同名组：CSV / checksum / 日志会覆盖，`<组名>-exported/` 里上次的多余 tar 不会被清理（打包不受影响，但手工拷目录时注意）。
- 全程离线：本地已有的镜像直接 `docker save`；**本地缺失的默认不联网 pull**（当前环境拉不通，避免卡超时），直接记 FAILED 跳过。个别机器能访问内网源想顺带补拉时：`ALLOW_PULL=1 ./export.sh 组名`。
- 合并包/分片默认不生成（full-export 交付已足够，避免同一批数据重复占一倍磁盘）；确需分片传输时 `WITH_MERGED=1 ./export.sh 组名`。实测 zstd 对镜像 tar 仅省约 1%，装不装均可。
- **containerd image store 的 docker save 缺层 bug**（moby#49473）：新版 Docker 默认用 containerd 管理镜像，镜像间共享 layer 时 `docker save` 可能只导出元数据（tar 仅几百 KB，真实内容丢失，且这种坏包能通过 sha256 校验）。**各组机器导出前先跑 `./check-images.sh` 提前筛查**；export.sh 导出时还有体积自检兜底（输出 < 镜像本体 10% 判 FAILED 并删坏包，v1.4.5 起）；import.sh 已兼容 OCI 格式识别。中招镜像本机无法自愈（blob 已缺失/被 GC，删了重下若仍走去重路径还会复发），处置：①其他机器找 CONTENT SIZE 正常的同名镜像导出传过来 ②在用容器 `docker export` 保底（单层扁平镜像，丢元数据）③**首选 skopeo 拷成 tar 再 docker load**（绕过 pull 去重路径，最稳）：`skopeo copy --override-os linux --override-arch amd64 docker://docker.1ms.run/library/<名>:<tag> docker-archive:<名>.tar:<名>:<tag>` 然后 `docker load` 并验收 CONTENT SIZE。引擎升级只防新 pull 的坑，救不了存量。
- 脚本和 `images.txt` 必须保持 LF 换行（仓库已配 `.gitattributes`；export.sh 对行尾 `\r` 有防御，但别用记事本改完直接存）。
