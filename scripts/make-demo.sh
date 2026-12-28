#!/bin/bash
# Requires macOS, Swift 6 and Python 3 with Pillow and NumPy.
set -euo pipefail
cd "$(dirname "$0")/.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
swift run --scratch-path .build-film Eskeleh --film "$work"
python3 - "$work" <<'PY'
import sys, math
from pathlib import Path
import numpy as np
from PIL import Image, ImageDraw, ImageFilter

root = Path(sys.argv[1])
W,H = 1600,1360
size = W//2,H//2
scale = 2.25
top = 98
width = round(404*scale)
left = (W-width)//2
def load(name):
    return Image.open(root/(name+'.png')).convert('RGBA')
def fit(im,w):
    return im.resize((w,round(w*im.height/im.width)),Image.Resampling.LANCZOS)

# Refracted light on deep water. Keep the surface still behind the text.
rng = np.random.default_rng(41)
def swell(n):
    a = rng.standard_normal((n,n)).astype('f')
    return np.asarray(Image.fromarray(a).resize((W,H),Image.Resampling.BICUBIC))
x,y = np.meshgrid(np.arange(W),np.arange(H))
u = swell(19)+.35*swell(47)
v = swell(16)+.3*swell(39)
light = np.exp(-1.9*(np.sin(x/39+u)+np.sin(y/29+v)+.4*swell(36))**2)
sea = 5*swell(5)+2*swell(22)+light*10+13*(1-y/H)
base = Image.fromarray(np.uint8(np.clip([4,62,56]+sea[:,:,None]*[.47,1,.89],0,255)))
bar = ImageDraw.Draw(base,'RGBA')
bar.rectangle((0,0,W,65),(1,18,19,145))
bar.line((0,65,W,65),(255,255,255,44))
system = load('system')
base.paste(system,(W-system.width-40,33-system.height//2),system)

def scene(name,count):
    bg=base.copy()
    draw=ImageDraw.Draw(bg,'RGBA')
    if name:
        draw.rounded_rectangle((744,3,856,62),13,(48,83,80,255))
    menu=load('menu'+str(count))
    bg.paste(menu,(752,5),menu)
    if not name: return bg
    panel=fit(load(name),width)
    rect=(left,top,left+width-1,top+panel.height-1)
    mask=Image.new('L',bg.size)
    m=ImageDraw.Draw(mask)
    m.rounded_rectangle(rect,38,255)
    m.polygon([(775,top+2),(800,top-23),(825,top+2)],255)
    for blur,dy,opacity in [(38,23,.43),(6,4,.23)]:
        shadow=mask.filter(ImageFilter.GaussianBlur(blur)).point(lambda a:a*opacity)
        bg.paste((0,9,7),(0,dy,W,H+dy),shadow)
    layer=Image.new('RGB',bg.size,panel.getpixel((50,2))[:3])
    layer.paste(panel,(left,top))
    bg.paste(layer,mask=mask)
    return bg

# Frames at 25 fps. The two unrelated services survive Stop all.
cuts=[(0,'',4),(12,'idle',4),(36,'play',4),(51,'busy',4),(62,'active',5),
      (78,'hover',5),(91,'details',5),(130,'edit',5),(151,'restart',5),
      (162,'updated',5),(196,'running',5),(235,'confirm',5),(251,'stopped',2),
      (270,'off',2),(290,'',2),(295,'',4)]
scenes=[scene(n,c) for _,n,c in cuts]
def pt(x,y): return left+x*scale,top+y*scale
anchor=(790,34)
keys=[(0,(672,126)),(10,anchor),(17,anchor),(36,pt(275,272)),(47,pt(375,273)),
      (53,pt(375,273)),(61,pt(349,289)),(69,pt(349,289)),(87,pt(92,244)),
      (98,pt(92,244)),(115,pt(248,392)),(122,pt(248,392)),(130,pt(266,405)),
      (135,pt(266,405)),(147,pt(337,392)),(154,pt(337,392)),(165,pt(366,413)),
      (177,pt(366,413)),(192,pt(128,26)),(201,pt(128,26)),(231,pt(367,72)),
      (238,pt(367,72)),(246,pt(372,72)),(253,pt(372,72)),(266,pt(48,26)),
      (273,pt(48,26)),(287,anchor),(291,anchor),(299,(672,126))]
clicks=[11,50,90,119,150,195,234,250,269,289]
def cursor(f):
    for (a,p),(b,q) in zip(keys,keys[1:]):
        if a<=f<=b:
            r=(1-math.cos(math.pi*(f-a)/(b-a)))/2
            dx,dy=q[0]-p[0],q[1]-p[1]
            return round(p[0]+r*dx+.36*r*(1-r)*dy),round(p[1]+r*dy-.36*r*(1-r)*dx)
def frame(f):
    i=max(j for j,(t,_,_) in enumerate(cuts) if t<=f)
    t,name,_=cuts[i]
    age=f-t
    im=scenes[i].copy()
    if i and age<4 and name not in ('edit','busy','restart'):
        ease=1-(1-(age+1)/5)**3
        previous=scenes[i-1]
        if name=='idle':
            offset=round(24*(1-ease))
            im.paste(im.crop((0,66+offset,W,H)),(0,66))
        im=Image.blend(previous,im,ease)
    if name in ('busy','restart'):
        x,y=map(round,pt(376,273 if name=='busy' else 245))
        spinner=im.crop((x-20,y-20,x+20,y+20))
        im.paste(spinner.rotate(-30*age,Image.Resampling.BICUBIC,
                                fillcolor=spinner.getpixel((0,0))),(x-20,y-20))
    if 120<=f<130:
        x,y=pt(250,392)
        ImageDraw.Draw(im,'RGBA').rectangle((x-35,y-17,x+35,y+17),(36,125,255,65))
    x,y=cursor(f)
    d=ImageDraw.Draw(im,'RGBA')
    k=min([f-c for c in clicks if f>=c] or [100])
    if k<8:
        r=11+5*k
        cx,cy=cursor(f-k)
        d.ellipse((cx-r,cy-r,cx+r,cy+r),outline=(26,145,235,200-25*k),width=4)
    points=[(0,0),(0,18),(4.7,13.5),(8,21),(11,19.6),(7.6,12.4),(14,12.4),(0,0)]
    path=[(round(x+a*(1.9 if k<2 else 2.24)),round(y+b*(1.9 if k<2 else 2.24))) for a,b in points]
    d.line([(a,b+2) for a,b in path],(0,0,0,90),7,joint='curve')
    d.line(path,'white',5,joint='curve')
    d.polygon(path,'black')
    return im.resize(size,Image.Resampling.LANCZOS)

# Shared palette prevents flicker and keeps unchanged regions compressible.
sample=Image.new('RGB',(800,680*6))
for j,f in enumerate([0,84,146,177,218,244]):
    sample.paste(frame(f),(0,680*j))
pixels=np.asarray(sample).reshape(-1,3)
colors=pixels[(np.ptp(pixels,axis=1)>23)&(pixels.max(axis=1)>118)]
accents=Image.fromarray(colors.reshape(-1,1,3)).quantize(96).getpalette()[:288]
water=pixels[(pixels[:,1]<110)&(pixels[:,1]>pixels[:,0]+12)]
seaColors=Image.fromarray(water.reshape(-1,1,3)).quantize(88).getpalette()[:264]
palette=Image.new('P',(1,1))
palette.putpalette(accents+seaColors+[c for c in range(0,256,4) for _ in range(3)]+[255]*3+
                   [255,59,48,34,126,240,30,145,235,48,83,80,0,142,166,0,122,255,229,104,50])
frames=[frame(i).quantize(palette=palette,dither=Image.Dither.NONE) for i in range(300)]
frames[177].convert('RGB').save('docs/demo-poster.png')
frames[0].save('docs/demo.gif',save_all=True,append_images=frames[1:],duration=40,loop=0,optimize=False,disposal=1)
PY
