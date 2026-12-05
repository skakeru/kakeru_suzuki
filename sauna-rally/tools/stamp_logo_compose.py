import sys, numpy as np
from PIL import Image
T=Image.open(''+__import__('os').path.join(__import__('os').path.dirname(__file__),'stamp_bubble_template.png')+'')  # 970x542
def prep(p, force=None):
    im=Image.open(p).convert('RGBA'); a=np.asarray(im).astype(float)
    rgb=a[...,:3]; al=a[...,3]; had_alpha=(al<128).mean()>0.1
    # white background -> transparent if border is white & opaque
    border=np.concatenate([a[0],a[-1],a[:,0],a[:,-1]])
    if (border[:,3]>200).mean()>0.9 and (border[:,:3].min(axis=1)>235).mean()>0.9:
        wh=rgb.min(axis=2)>235; al=np.where(wh,0,al)
    lum=rgb.mean(axis=2); op=al>128
    if (force is True) or (force is None and had_alpha and op.sum() and (lum[op]>200).mean()>0.6):   # mostly white logo -> darken light pixels
        sat=rgb.max(axis=2)-rgb.min(axis=2); light=(lum>150)&(sat<60)
        rgb=np.where(light[...,None], np.array([30,30,30]), rgb)
    out=Image.fromarray(np.dstack([rgb,al]).clip(0,255).astype(np.uint8),'RGBA')
    bb=out.getchannel('A').point(lambda v:255 if v>20 else 0).getbbox()
    return out.crop(bb) if bb else out
def compose(logo, dst, force=None):
    lg=prep(logo, force); bw,bh=600,300
    k=min(bw/lg.width, bh/lg.height); lg=lg.resize((max(1,round(lg.width*k)),max(1,round(lg.height*k))),Image.LANCZOS)
    t=T.copy(); t.alpha_composite(lg,(485-lg.width//2, 235-lg.height//2))
    W,H=400,227; k=min(W/t.width,H/t.height); t=t.resize((round(t.width*k),round(t.height*k)),Image.LANCZOS)
    can=Image.new('RGBA',(W,H),(0,0,0,0)); can.paste(t,((W-t.width)//2,(H-t.height)//2),t)
    can=can.resize((320,round(320*H/W)),Image.LANCZOS); can.save(dst,'WEBP',quality=85)
if __name__=='__main__': compose(sys.argv[1],sys.argv[2], {'1':True,'0':False}.get(sys.argv[3]) if len(sys.argv)>3 else None)
