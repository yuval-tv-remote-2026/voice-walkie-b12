import struct, zlib, math, os, json
N = 1024
def sd_round_box(px, py, cx, cy, hw, hh, r):
    qx = abs(px - cx) - (hw - r); qy = abs(py - cy) - (hh - r)
    return math.hypot(max(qx, 0), max(qy, 0)) + min(max(qx, qy), 0) - r
def sd_ring_arc(px, py, cx, cy, R, th):
    # lower half ring (U shape), py below cy
    d = abs(math.hypot(px - cx, py - cy) - R) - th
    if py < cy: 
        return min(d, math.hypot(px - (cx - R), py - cy) - th if False else d + 1e9) if False else (d if py >= cy else math.hypot(abs(px - cx) - R, py - cy) - th)
    return d
def cov(d): return max(0.0, min(1.0, 0.5 - d))
rows = []
for y in range(N):
    row = bytearray([0])
    for x in range(N):
        t = (x + y) / (2 * N)
        r = 40 + (20 - 40) * t; g = 70 + (190 - 70) * t; b = 190 + (170 - 190) * t
        # soft radial highlight
        h = max(0.0, 1 - math.hypot(x - 380, y - 300) / 700)
        r += 40 * h; g += 40 * h; b += 30 * h
        px, py = x + 0.5, y + 0.5
        # mic body (capsule), arc cradle, stem, base
        d_body = sd_round_box(px, py, 512, 430, 125, 215, 125)
        d_arc = sd_ring_arc(px, py, 512, 450, 215, 26)
        d_stem = sd_round_box(px, py, 512, 735, 26, 55, 4)
        d_base = sd_round_box(px, py, 512, 790, 110, 26, 26)
        c = max(cov(d_body), cov(d_arc), cov(d_stem), cov(d_base))
        r = r * (1 - c) + 255 * c; g = g * (1 - c) + 255 * c; b = b * (1 - c) + 255 * c
        row += bytes((min(255, int(r)), min(255, int(g)), min(255, int(b))))
    rows.append(bytes(row))
raw = b''.join(rows)
def chunk(t, d):
    c = struct.pack('>I', len(d)) + t + d
    return c + struct.pack('>I', zlib.crc32(t + d) & 0xffffffff)
png = b'\x89PNG\r\n\x1a\n' + chunk(b'IHDR', struct.pack('>IIBBBBB', N, N, 8, 2, 0, 0, 0)) + chunk(b'IDAT', zlib.compress(raw, 9)) + chunk(b'IEND', b'')
d = 'Assets.xcassets/AppIcon.appiconset'
os.makedirs(d, exist_ok=True)
open(d + '/icon-1024.png', 'wb').write(png)
json.dump({"images": [{"filename": "icon-1024.png", "idiom": "universal", "platform": "ios", "size": "1024x1024"}], "info": {"author": "xcode", "version": 1}}, open(d + '/Contents.json', 'w'))
json.dump({"info": {"author": "xcode", "version": 1}}, open('Assets.xcassets/Contents.json', 'w'))
