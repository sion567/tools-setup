# 生成应用图标 assets/app.ico（企鹅，多尺寸，纯标准库，无 PIL 依赖）
# 用法: python gen_icon.py  输出: app.ico（16/24/32/48/64/256 六档）
import struct, zlib, math, os

SS = 4                 # 超采样倍数（1024 画布 → 256 输出，边缘自然抗锯齿）
BASE = 256 * SS
SIZES = [16, 24, 32, 48, 64, 256]

# ---------- 画布与图元 ----------
class Canvas:
    def __init__(self, size):
        self.s = size
        self.px = [[(0, 0, 0, 0)] * size for _ in range(size)]

    def blend(self, x, y, c):
        if 0 <= x < self.s and 0 <= y < self.s:
            r, g, b, a = c
            pr, pg, pb, pa = self.px[y][x]
            if a >= 255:
                self.px[y][x] = (r, g, b, 255)
            else:
                na = a + pa * (255 - a) // 255
                if na:
                    cl = lambda v: min(255, v)
                    self.px[y][x] = (
                        cl((r * a + pr * pa * (255 - a) // 255) // na),
                        cl((g * a + pg * pa * (255 - a) // 255) // na),
                        cl((b * a + pb * pa * (255 - a) // 255) // na),
                        min(255, na),
                    )

    def ellipse(self, cx, cy, rx, ry, c):
        for y in range(int(cy - ry) - 1, int(cy + ry) + 2):
            dy = (y - cy) / ry
            if abs(dy) > 1.05:
                continue
            half = rx * math.sqrt(max(0.0, 1 - dy * dy))
            x0, x1 = int(cx - half), int(cx + half)
            for x in range(x0 - 1, x1 + 2):
                # 4 子采样软化椭圆边缘
                hit = sum(
                    1 for ox in (0.25, 0.75) for oy in (0.25, 0.75)
                    if ((x + ox - cx) / rx) ** 2 + ((y + oy - cy) / ry) ** 2 <= 1.0
                )
                if hit:
                    self.blend(x, y, (c[0], c[1], c[2], 255 * hit // 4))

    def polygon(self, pts, c):
        ys = [p[1] for p in pts]
        for y in range(int(min(ys)), int(max(ys)) + 1):
            xs = []
            n = len(pts)
            for i in range(n):
                x1, y1 = pts[i]
                x2, y2 = pts[(i + 1) % n]
                if (y1 <= y < y2) or (y2 <= y < y1):
                    xs.append(x1 + (y - y1) / (y2 - y1) * (x2 - x1))
            xs.sort()
            for i in range(0, len(xs) - 1, 2):
                for x in range(int(xs[i]), int(xs[i + 1]) + 1):
                    self.blend(x, y, c)

def circle(cs, cx, cy, r, c):
    cs.ellipse(cx, cy, r, r, c)

# ---------- 画企鹅（1024 超采样画布） ----------
BIG = Canvas(BASE)
INK = (24, 26, 34, 255)        # 近黑
BELLY = (240, 242, 248, 255)   # 白肚
ORANGE = (245, 158, 11, 255)   # 喙/脚

# 身体（大椭圆，居中偏下）
BIG.ellipse(128 * SS, 136 * SS, 86 * SS, 104 * SS, INK)
# 肚子
BIG.ellipse(128 * SS, 158 * SS, 54 * SS, 66 * SS, BELLY)
# 眼白 + 瞳孔
for ex in (102, 154):
    circle(BIG, ex * SS, 82 * SS, 11 * SS, BELLY)
    circle(BIG, ex * SS, 83 * SS, 5 * SS, INK)
# 喙（三角）
BIG.polygon([(114 * SS, 102 * SS), (142 * SS, 102 * SS), (128 * SS, 126 * SS)], ORANGE)
# 脚
BIG.ellipse(102 * SS, 236 * SS, 28 * SS, 11 * SS, ORANGE)
BIG.ellipse(154 * SS, 236 * SS, 28 * SS, 11 * SS, ORANGE)

# ---------- 盒式降采样 ----------
def downscale(cv, out):
    f = cv.s // out
    px = cv.px
    res = [[(0, 0, 0, 0)] * out for _ in range(out)]
    for y in range(out):
        for x in range(out):
            r = g = b = a = 0
            for dy in range(f):
                row = px[y * f + dy]
                for dx in range(f):
                    pr, pg, pb, pa = row[x * f + dx]
                    r += pr * pa; g += pg * pa; b += pb * pa; a += pa
            n = f * f
            if a:
                res[y][x] = (
                    min(255, r // a),
                    min(255, g // a),
                    min(255, b // a),
                    min(255, a // n),
                )
            else:
                res[y][x] = (0, 0, 0, 0)
    return res

# ---------- PNG（RGBA） ----------
def png_bytes(px, size):
    raw = b"".join(
        b"\x00" + b"".join(struct.pack("4B", *px[y][x]) for x in range(size))
        for y in range(size)
    )
    def chunk(tag, data):
        c = tag + data
        return struct.pack(">I", len(data)) + c + struct.pack(">I", zlib.crc32(c) & 0xFFFFFFFF)
    ihdr = struct.pack(">IIBBBBB", size, size, 8, 6, 0, 0, 0)
    return (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", ihdr)
            + chunk(b"IDAT", zlib.compress(raw, 9)) + chunk(b"IEND", b""))

# ---------- ICO（内嵌 PNG 格式，Vista+ 支持） ----------
imgs = []
for s in SIZES:
    small = downscale(BIG, s) if s * SS <= BASE else None
    if small is None:
        # 256 = 直接从超采样画布降一次
        small = downscale(BIG, 256)
    imgs.append((s, png_bytes(small, s)))

ico = struct.pack("<HHH", 0, 1, len(imgs))
offset = 6 + 16 * len(imgs)
entries = b""
for s, data in imgs:
    b = s if s < 256 else 0
    entries += struct.pack("<BBBBHHII", b, b, 0, 0, 1, 32, len(data), offset)
    offset += len(data)
ico += entries + b"".join(d for _, d in imgs)

out = os.path.join(os.path.dirname(os.path.abspath(__file__)), "app.ico")
with open(out, "wb") as f:
    f.write(ico)
print("written", out, len(ico), "bytes; sizes:", SIZES)
