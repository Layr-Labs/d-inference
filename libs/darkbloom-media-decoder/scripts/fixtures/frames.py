# Synthetic test pattern: four colored quadrants and a centered gray block whose
# level encodes the frame index (16 + 19 * index).
import sys
W, H, N = 128, 72, int(sys.argv[1]) if len(sys.argv) > 1 else 12
QUAD = [(220, 40, 40), (40, 200, 60), (40, 60, 210), (235, 235, 235)]
out = sys.stdout.buffer
for i in range(N):
    level = 16 + 19 * i
    rows = bytearray()
    for y in range(H):
        for x in range(W):
            if 56 <= x < 72 and 28 <= y < 44:
                rows += bytes((level, level, level))
            else:
                rows += bytes(QUAD[(1 if x >= W // 2 else 0) + (2 if y >= H // 2 else 0)])
    out.write(rows)
