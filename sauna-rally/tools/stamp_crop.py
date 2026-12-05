import sys, numpy as np
from PIL import Image
from scipy import ndimage as nd
def crop(src, dst, W=400):
    im = Image.open(src).convert('RGB')
    if im.size != (1080,1920): im = im.resize((1080,1920))
    a = np.asarray(im).astype(int)
    y0, y1 = 560, 1340
    reg = a[y0:y1]
    white = reg.min(axis=2) > 215
    lab, n = nd.label(white)
    best=None
    for i,sl in enumerate(nd.find_objects(lab),1):
        h=sl[0].stop-sl[0].start; w=sl[1].stop-sl[1].start
        if w>700 and h>300:
            sz=(lab[sl]==i).sum()
            if best is None or sz>best[1]: best=(i,sz)
    if not best: return None
    inner = nd.binary_fill_holes(lab==best[0])
    dark = reg.max(axis=2) < 90
    ring = nd.binary_dilation(inner, iterations=26) & dark
    m = inner | ring
    m = nd.binary_closing(m, iterations=3); m = nd.binary_fill_holes(m); m = nd.binary_opening(m, structure=np.ones((3,3)), iterations=5)
    # keep largest component
    lab2,_ = nd.label(m); sizes=nd.sum(m,lab2,range(1,lab2.max()+1)); m = lab2==(1+int(np.argmax(sizes)))
    ys,xs = np.where(m)
    bb = (xs.min(), ys.min(), xs.max()+1, ys.max()+1)
    rgb = reg.copy(); rgb[m & ~inner] = (17,17,17)
    alpha = nd.gaussian_filter((m*255).astype(float), 1.0)
    rgba = np.dstack([rgb, alpha]).clip(0,255).astype(np.uint8)
    out = Image.fromarray(rgba,'RGBA').crop(bb)
    H = round(W*272/480)
    k = min(W/out.width, H/out.height)
    out = out.resize((round(out.width*k), round(out.height*k)), Image.LANCZOS)
    can = Image.new('RGBA', (W,H), (0,0,0,0)); can.paste(out, ((W-out.width)//2, (H-out.height)//2), out)
    can.save(dst, optimize=True)
    return out.size, bb
if __name__=='__main__':
    print(crop(sys.argv[1], sys.argv[2]))
