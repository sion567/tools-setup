# 图标文本化清扫：emoji/特殊符号 → 雅黑可渲染的中文/ASCII
import io, glob, re

REPL = [
    # 顶栏/通用
    ('"🐧 Linux 装机助手"', '"Linux 装机助手"'),
    ('"Linux 装机助手"', '"Linux 装机助手"'),
    ('"🐧 Linux 装机助手"', '"Linux 装机助手"'),
    ('"➕ 添加"', '"+ 添加"'),
    ('"+ 新组"', '"+ 新组"'),
    ('"🔎 重新探测/体检"', '"重新探测/体检"'),
    ('"🔎 探测/体检"', '"探测/体检"'),
    ('"🔎 硬件检查"', '"硬件检查"'),
    ('"🧹 清理 netplan 残留"', '"清理 netplan 残留"'),
    ('"🧹 清理 netplan 残留"', '"清理 netplan 残留"'),
    ('"🧹 system prune"', '"清理 system prune"'),
    ('"🧹 镜像全清"', '"清理镜像"'),
    ('"🧹', '"清理'),
    ('"🔌 断开并重连"', '"断开并重连"'),
    ('"🖥 {}", m.name', '"{}", m.name'),
    ('"📁 {}"', '"[组] {}"'),
    ('"✎"', '"编辑"'),
    ('"🗑"', '"删除"'),
    ('"⏹ 停止"', '"停止"'),
    ('"⏹ 关机"', '"关机"'),
    ('"⏹"', '"停止"'),
    ('"▶ 启动"', '"启动"'),
    ('"▶"', '"启动"'),
    ('"↻ 重启"', '"重启"'),
    ('"↻ 重建"', '"重建"'),
    ('"↻"', '"重启"'),
    ('"📄 日志"', '"日志"'),
    ('"📄"', '"日志"'),
    ('"📋"', '"复制"'),
    ('"🔗-J"', '"跳板-J"'),
    ('"🔗 跳板-J"', '"跳板-J"'),
    ('"⬆ 分发到勾选机器"', '"分发到勾选机器"'),
    ('"⬇ 拉取并保存…"', '"拉取并保存…"'),
    ('"🔄 重新加载注册表（含自定义步骤）"', '"重新加载注册表（含自定义步骤）"'),
    ('"🔄 容器"', '"拉取容器"'),
    ('"🔄 镜像"', '"拉取镜像"'),
    ('"🔄 刷新"', '"刷新"'),
    ('"✖ 清空队列"', '"× 清空队列"'),
    ('"⊘"', '"跳过"'),
    ('"⚠ 执行此步骤"', '"! 执行此步骤（有风险）"'),
    ('"⚠ {}", step.title', '"! {}", step.title'),
    ('"⚠ netplan try 确认"', '"! netplan try 确认"'),
    ('"⚠ 删除机器"', '"! 删除机器"'),
    ('"⚠ 删除虚拟机"', '"! 删除虚拟机"'),
    ('"⏹ 取消作业({running})"', '"停止作业({running})"'),
    ('"⏹ 取消全部作业({running})"', '"停止全部作业({running})"'),
    ('"⏹ 停止全部作业({running})"', '"停止全部作业({running})"'),
    # 运行中徽标
    ('format!("⟳{running}")', 'format!("运行中×{running}")'),
    ('format!("⟳{running}")', 'format!("运行中×{running}")'),
    ('format!("⟳ {name}")', 'format!("运行中 {name}")'),
    ('format!("⟳{n}")', 'format!("运行中×{n}")'),
    # 日志/事件标记
    ('format!("▶ {title}\\n")', 'format!("[开始] {title}\\n")'),
    ('"▶ {title}\\n"', '"[开始] {title}\\n"'),
    ('format!("⏹ {title}: 执行异常（连接中断？）\\n")', 'format!("[完成] {title}: 执行异常（连接中断？）\\n")'),
    ('format!("⏹ {title}: 总超时（日志可见进度）\\n")', 'format!("[完成] {title}: 总超时（日志可见进度）\\n")'),
    ('format!("⏹ {title}: 无输出超时（疑似卡住；可试「维护操作」清理 netplan 残留）\\n")',
     'format!("[完成] {title}: 无输出超时（疑似卡住；可试「维护操作」清理 netplan 残留）\\n")'),
    ('format!("⏹ {title}: {}\\n")', 'format!("[完成] {title}: {}\\n")'),
    ('"⏹ {title}: {}\\n"', '"[完成] {title}: {}\\n"'),
    ('"📤 分发', '"[分发] '),
    ('"📤', '"[分发]'),
    # 跳板 hover
    ('"\\n⤴ 经跳板机「{}」"', '"\\n[跳板] 经跳板机「{}」"'),
    # k8s/docker 拉取按钮 loading
    ('egui::Button::new("⟳ …")', 'egui::Button::new("拉取中…")'),
    # spinner 之外的 ⟳
    ('"⟳ …"', '"拉取中…"'),
    # "▶ 在单机执行" 等
    ('"▶ 在单机执行"', '"在单机执行"'),
    ('"▶ 并行执行"', '"并行执行"'),
    ('"▶ 连跑勾选步骤"', '"连跑勾选步骤"'),
    ('"▶ 并行执行勾选机器的步骤"', '"并行执行勾选机器的步骤"'),
    # 生成首配命令按钮
    ('"首配命令"', '"首配命令"'),
    # 采集分发文件事件文本
    ('"📄 images.txt 已加载到编辑器\\n"', '"[ok] images.txt 已加载到编辑器\\n"'),
    ('"📄 images.txt 拉取{}\\n"', '"[拉取] images.txt {}\\n"'),
    ('"📄 images.txt 上传{}\\n"', '"[上传] images.txt {}\\n"'),
]

files = glob.glob('src/ui/*.rs') + ['src/app.rs', 'src/jobs.rs', 'src/ssh/mock.rs']
changed = {}
for f in files:
    s = io.open(f, encoding='utf-8').read()
    orig = s
    for a, b in REPL:
        if a in s:
            s = s.replace(a, b)
    if s != orig:
        io.open(f, 'w', encoding='utf-8', newline='').write(s)
        changed[f] = True
        print(f, 'patched')
print('sweep pass1 done')

# 残留 emoji 扫描（常见 pictograph 区段）
import unicodedata
pat = re.compile(r'[\U0001F000-\U0001FAFF\u2600-\u26FF\u2700-\u27BF\u2B00-\u2BFF\u2900-\u297F\u2300-\u23FF]')
for f in files:
    s = io.open(f, encoding='utf-8').read()
    for i, line in enumerate(s.splitlines(), 1):
        hits = pat.findall(line)
        if hits:
            # 白名单：✓✗·（这些在雅黑里有）
            keep = {'✓', '✗', '·', '×'}
            bad = [h for h in hits if h not in keep]
            if bad:
                print(f'{f}:{i} 残留: {bad} | {line.strip()[:60]}')
print('sweep pass2 scanned')
