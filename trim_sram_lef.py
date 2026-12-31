"""Trimmed copies of the IHP SRAM outlines (LEF) for the power-grid check:  python trim_sram_lef.py <sram folder> <out folder>
The outlines mark Metal4 keep-outs around each power column, and across the gap between its VDD! and VDDARRAY! pins. The
layout (GDS) has no metal there, but OpenROAD 26Q4 (LibreLane 3.1.0) reports a power stripe crossing one as a short.
Cut from the Metal4 keep-outs: each power column with 0.7 um to either side, and the strip
outside the outermost columns. Every cut is checked against the GDS first: any
metal of another net in it stops the script. Pins and every other layer are unchanged. Needs the klayout Python module.
The idea is from trim_sram_lef.py in github.com/kdp1965/ihp-um-janestreet-prism (Apache-2.0)."""
import os, re, sys
import klayout.db as k

SIDE, DBU, M4 = 0.7, 0.001, (50, 0)
MACROS = ("RM_IHPSG13_1P_64x16_c2", "RM_IHPSG13_1P_1024x16_c2_bm_bist")

def rects(text, layer="Metal4"):
    cur, out = None, []
    for line in text.split("\n"):
        w = line.split()
        if w[:1] == ["LAYER"]: cur = w[1]
        elif w[:1] == ["RECT"] and cur == layer: out.append(tuple(round(float(v) / DBU) for v in w[1:5]))
    return out

def region(boxes):
    return k.Region([k.Box(*b) for b in boxes]).merged()

def trim(lef, gds, name):
    pins = region([r for p in re.finditer(r"^\s*PIN (V\S+)\s*\n(.*?)^\s*END \1\s*$", lef, re.S | re.M) for r in rects(p[2])])
    width, height = (round(float(v) / DBU) for v in re.search(r"SIZE (\S+) BY (\S+)", lef).groups())
    side = round(SIDE / DBU)
    cols = region([(p.bbox().left - side, 0, p.bbox().right + side, height) for p in pins.each()]
                  + [(0, 0, pins.bbox().left, height), (pins.bbox().right, 0, width, height)])
    layout = k.Layout(); layout.read(gds); assert abs(layout.dbu - DBU) < 1e-9
    metal = k.Region(layout.cell(name).begin_shapes_rec(layout.find_layer(*M4))).merged()
    other = k.Region([p for p in metal.each() if (k.Region(p) & pins).is_empty()])
    obs = re.search(r"^\s*OBS\s*\n.*?^\s*END\s*$", lef, re.S | re.M)
    old = region(rects(obs[0]))
    assert ((old & cols) & other).is_empty(), name + ": metal of another net inside a cut"
    keep = old - cols
    assert (other - keep - pins).area() <= (other - old - pins).area(), name + ": real metal left without a keep-out"
    out, cur, done = [], None, False
    for line in obs[0].split("\n"):
        w = line.split()
        if w[:1] == ["LAYER"]: cur = w[1]
        if w[:1] == ["RECT"] and cur == "Metal4":
            if not done:
                pad = line[:len(line) - len(line.lstrip())]
                out += [pad + "RECT %s ;" % " ".join("%g" % round(v * DBU, 3) for v in (b.left, b.bottom, b.right, b.top))
                        for b in (q.bbox() for q in keep.decompose_trapezoids_to_region().each())]
                done = True
            continue
        out.append(line)
    print("%s: Metal4 keep-out %.0f -> %.0f um2, no metal in the part cut" % (name, old.area() * 1e-6, keep.area() * 1e-6))
    return lef[:obs.start()] + "\n".join(out) + lef[obs.end():]

if __name__ == "__main__":
    src, dst = sys.argv[1:3]
    os.makedirs(dst, exist_ok=True)
    for m in MACROS:
        text = trim(open("%s/lef/%s.lef" % (src, m)).read(), "%s/gds/%s.gds" % (src, m), m)
        open("%s/%s.lef" % (dst, m), "w", newline="\n").write(text)
