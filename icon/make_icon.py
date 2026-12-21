import math, random
from PIL import Image, ImageDraw, ImageFilter

S = 4096            # supersampled canvas (4x of 1024)
k = S / 1024
img = Image.new("RGBA", (S, S), (0, 0, 0, 0))

# --- macOS-style rounded tile (824px body on 1024 grid) with soft shadow
pad, rad = 100 * k, 185 * k
box = [pad, pad, S - pad, S - pad]
shadow = Image.new("RGBA", (S, S), (0, 0, 0, 0))
ImageDraw.Draw(shadow).rounded_rectangle([box[0], box[1] + 12 * k, box[2], box[3] + 12 * k], rad, fill=(0, 0, 0, 90))
shadow = shadow.filter(ImageFilter.GaussianBlur(18 * k))
img.alpha_composite(shadow)

# terracotta vertical gradient
top, bot = (226, 132, 98), (196, 96, 66)
grad = Image.new("RGBA", (S, S))
gd = ImageDraw.Draw(grad)
for y in range(S):
    t = y / S
    gd.line([(0, y), (S, y)], fill=tuple(int(top[i] + (bot[i] - top[i]) * t) for i in range(3)) + (255,))
mask = Image.new("L", (S, S), 0)
ImageDraw.Draw(mask).rounded_rectangle(box, rad, fill=255)
img.paste(grad, (0, 0), mask)

d = ImageDraw.Draw(img)
cx = cy = S / 2
cream = (250, 240, 228, 255)

# --- usage ring: faint track + ~72% filled arc with round caps
R, w = 290 * k, 46 * k
track = Image.new("RGBA", (S, S), (0, 0, 0, 0))
ImageDraw.Draw(track).ellipse([cx - R - w/2, cy - R - w/2, cx + R + w/2, cy + R + w/2], outline=(120, 45, 25, 70), width=int(w))
img.alpha_composite(track)
d = ImageDraw.Draw(img)
start, sweep = -90, 0.72 * 360
steps = 2000
for j in range(steps + 1):
    r = math.radians(start + sweep * j / steps)
    x, y = cx + R * math.cos(r), cy + R * math.sin(r)
    d.ellipse([x - w / 2, y - w / 2, x + w / 2, y + w / 2], fill=cream)

# --- spark: tapered rays of varied length, organic like a hand-cut burst
random.seed(7)
n = 11
for i in range(n):
    a = math.radians(i * 360 / n + random.uniform(-6, 6))
    L = (175 + random.uniform(-22, 22)) * k
    base = (36 + random.uniform(-5, 5)) * k
    tip = 15 * k
    inner = 30 * k
    px, py = -math.sin(a), math.cos(a)
    ox, oy = cx + inner * math.cos(a), cy + inner * math.sin(a)
    ex, ey = cx + L * math.cos(a), cy + L * math.sin(a)
    d.polygon([(ox + px * base, oy + py * base), (ex + px * tip, ey + py * tip),
               (ex - px * tip, ey - py * tip), (ox - px * base, oy - py * base)], fill=cream)
    d.ellipse([ex - tip, ey - tip, ex + tip, ey + tip], fill=cream)
d.ellipse([cx - 62 * k, cy - 62 * k, cx + 62 * k, cy + 62 * k], fill=cream)

import os
img.resize((1024, 1024), Image.LANCZOS).save(os.path.join(os.path.dirname(os.path.abspath(__file__)), "icon_1024.png"))
