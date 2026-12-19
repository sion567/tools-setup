# 扫描 Rust 源码里的"方框字符"（微软雅黑没有字形的符号）。
# 原理：YaHei 覆盖 GBK 全集；字符编不进 GBK = 大概率渲染成方框（如 ✓✗▶⏹↻）。
# GB2312 内的 √ × · … → ← ≈ ≡ 等是安全的。
# 用法: python scripts/__tests__/check_glyphs.py [源码目录]   无输出 + 退出 0 = 干净
import glob, sys, os

root = sys.argv[1] if len(sys.argv) > 1 else os.path.join(os.path.dirname(__file__), "..", "..", "setup-gui", "src")
bad = {}
for f in glob.glob(os.path.join(root, "**", "*.rs"), recursive=True):
    for i, line in enumerate(open(f, encoding="utf-8"), 1):
        for ch in line:
            if ord(ch) < 128:
                continue
            try:
                ch.encode("gbk")
            except UnicodeEncodeError:
                bad.setdefault(ch, []).append(f"{f}:{i}")

for ch, locs in sorted(bad.items(), key=lambda x: -len(x[1])):
    print(f"U+{ord(ch):04X} x{len(locs)}")
    for l in locs[:10]:
        print("   ", l)
print(f"total: {sum(len(v) for v in bad.values())} chars, {len(bad)} kinds")
sys.exit(1 if bad else 0)
