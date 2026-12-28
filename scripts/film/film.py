"""Eskeleh title sequence. Screen-space camera coordinates at 1200 x 500."""
from PIL import Image as I, ImageDraw, ImageFont, ImageChops, ImageEnhance, ImageFilter
from pathlib import Path
from math import *
from functools import lru_cache
import sys
import numpy as np

assets=Path(__file__).parent
work=Path(sys.argv[1])
def asset(n): return I.open(assets/(n+'.webp')).convert('RGBA')
@lru_cache(None)
def ui(n): return I.open(work/(n+'.png')).convert('RGB')
water=asset('water').convert('RGB').filter(ImageFilter.GaussianBlur(1.05))
anchor,dock,spray=map(asset,['anchor','dock','spray'])
dock=dock.transpose(I.Transpose.ROTATE_90)
colors=['#ff862c','#209aff','#a472ff','#50e872','#20d5eb']
ports=[3000,8080,5173,3001,8000]
def resize(im,w):
    return im.resize((max(1,round(w)),max(1,round(im.height*w/im.width))),I.Resampling.LANCZOS)
def rotate(im,a):
    return im.rotate(a,resample=I.Resampling.BICUBIC,expand=True) if a else im
def put(im,x,y,opacity=1,shadow=0):
    pos=round(x-im.width/2),round(y-im.height/2)
    mask=im.getchannel('A')
    if opacity<1: mask=mask.point(lambda p:p*opacity)
    if shadow:
        canvas.paste((0,3,6),(pos[0]+4,pos[1]+shadow,pos[0]+4+im.width,pos[1]+shadow+im.height),mask.filter(ImageFilter.GaussianBlur(shadow)))
    canvas.paste(im,pos,mask)
@lru_cache(None)
def font(size,weight):
    return ImageFont.truetype('/System/Library/Fonts/Avenir Next.ttc',size,index=weight)
def text(img,x,y,s,size,color='white',weight=0,align='mm'):
    ImageDraw.Draw(img).text((x,y),s,font=font(size,weight),fill=color,anchor=align)
@lru_cache(None)
def light(c):
    y,x=np.mgrid[-1:1:300j,-1:1:300j]
    a=np.clip((1-np.sqrt(x*x+y*y)),0,1)**2
    return I.fromarray(np.uint8(a[:,:,None]*np.array(list(bytes.fromhex(c[1:])))))
def shine(x,y,w,c,power=1):
    a=resize(light(c),w)
    x,y=round(x-w/2),round(y-w/2)
    canvas.paste(ImageChops.add(canvas.crop((x,y,x+a.width,y+a.height)),a.point(lambda v:v*power)),(x,y))
def sea(x=0,y=0):
    global canvas
    x,y=int(150+x),int(205+y)
    canvas=water.crop((x,y,x+1200,y+500))
def boat(i):
    a=asset('boat' if i==0 else 'blue')
    if i>=2:
        b=np.array(a)
        mask=(b[:,:,2].astype(float)>b[:,:,0]*1.22)&(b[:,:,2]>80)
        b[mask,:3]=np.clip((b[mask,2:3]/245)*list(bytes.fromhex(colors[i][1:])),0,255)
        a=I.fromarray(b)
    return a
def emblem(i):
    # Pull each white emblem directly from the project's native tile.
    icon=ui('active').crop((40,192+92*i,85,237+92*i))
    alpha=icon.getchannel('R' if i else 'G').point(lambda p:max(0,(p-152)*2.5))
    a=I.new('RGBA',alpha.size,'white')
    a.putalpha(alpha)
    return a
emblems=list(map(emblem,range(5)))
boats=list(map(boat,range(5)))
def plaque(i,port,w=126):
    a=I.new('RGBA',(160,60))
    ImageDraw.Draw(a).rounded_rectangle((1,1,158,58),14,(5,18,24,250),colors[i],3)
    text(a,80,28,':'+str(port),38)
    return resize(a,w)
def ship(i,x,y,w,angle,lit=1):
    if lit and w<145: shine(x,y,w*3.25,colors[i],lit*.82)
    a=rotate(resize(boats[i],w),angle)
    if lit<1: a=ImageEnhance.Color(a).enhance(.12+.88*lit)
    put(ImageEnhance.Brightness(a).enhance(.52+.5*lit),x,y,shadow=max(4,int(w*.07)))
    # The cargo sits slightly aft of the hull center. Stabilize its marking in world space.
    offset=.076*w
    put(resize(emblems[i],w*.414),x+sin(radians(angle))*offset,y+cos(radians(angle))*offset,.55+.45*lit)
def ramp(f,a,b): return min(1,max(0,(f-a)/(b-a)))
def ease(f,a,b): return .5-.5*cos(pi*ramp(f,a,b))
def pop(f,a,b):
    t=ramp(f,a,b)-1
    return 1+2.5*t**3+1.5*t**2
def punch(x,y,r,c,k):
    if not 0<=k<10:return
    t=k/10
    d=ImageDraw.Draw(canvas,'RGBA')
    size=r*(.1+t)
    d.ellipse((x-size,y-size,x+size,y+size),outline=(*bytes.fromhex(c[1:]),round(210*(1-t))),width=5)
    for j in range(12):
        u=j*pi/6
        d.line((x+size*cos(u),y+size*sin(u),x+size*1.24*cos(u),y+size*1.24*sin(u)),fill=(*bytes.fromhex(c[1:]),round(250*(1-t))),width=4)
def zoom(x,y,z):
    global canvas
    dx,dy=600/z,250/z
    canvas=canvas.transform((1200,500),I.Transform.EXTENT,(x-dx,y-dy,x+dx,y+dy),I.Resampling.BICUBIC)
def conflict(f):
    t=ease(f,-13,21)
    kick=sin((f-21)*.72)*exp(-abs(f-21)*.17) if f>21 else 0
    sea(22*kick,15*kick)
    shine(130,174,645,colors[0],.42)
    shine(1090,330,645,colors[1],.42)
    ship(2,115+f,440+20*sin(f/7),148,-35+f,.5)
    ship(3,1070-f*1.5,15+f,126,145-f,.55)
    for i,s in enumerate([-1,1]):
        x=600+s*(550-310*t+90*ease(f,21,31))
        y=250+s*(89-45*t+20*kick)
        ship(i,x,y,235,(-103 if not i else 77)+s*(22*(1-t)+kick*18))
        put(rotate(plaque(i,3000,212),-9+sin(f*.3+i)*10),x,max(64,min(436,y+s*113)),shadow=8)
    if f>=21:
        put(resize(spray,150+23*(f-21)),600,250,1-ramp(f,23,34))
        punch(600,250,220,'#ffbe85',f-21)
    if 21<=f<=27: shine(600,250,720,'#ff3618',1-ease(f,21,27))
    for j in range(3):
        k=f-30-6*j
        if k<=0:continue
        a=I.new('RGBA',(736,192))
        d=ImageDraw.Draw(a)
        d.rounded_rectangle((1,1,734,190),20,'#130f16','#fa4d41',3)
        for l,c in enumerate(['#ff5346','#ffbb40','#35ce74']):
            d.ellipse((25+l*32,18,43+l*32,36),c)
        text(a,366,26,['bakery-web','orchard-api','localhost :3000'][j],25,'#ffc5af')
        text(a,367,104,'EADDRINUSE',102,'#ff4738',8)
        put(rotate(resize(a,736*pop(k,0,5)),[9,-8,3][j]),[450,750,600][j],[140,360,250][j],shadow=12)
    if f>21: zoom(600+kick*15,250+kick*9,1+.06*abs(kick)+.12*ease(f,43,56))

berths=[(655,115),(850,115),(1045,115),(753,385),(948,385)]
def harbor(f):
    global canvas
    k=f-61
    kick=sin(k*1.5)*exp(-k*.2)
    sea(-kick*45,40*kick)
    if k<26:
        shine(600,250,990,'#58fddf',.8*(1-ease(k,10,25)))
        put(resize(spray,300+830*(1-exp(-k*.115))),600,250,1-ease(k,7,22))
        r=60+35*k
        ImageDraw.Draw(canvas,'RGBA').ellipse((600-r,250-r,600+r,250+r),outline=(170,255,244,round(155*(1-k/26))),width=6)
    slide=ease(f,145,163)-ease(f,270,282)
    shift=round(66*slide+4*slide*sin((f-165)*.08))
    # The pier builds from right to left, in seven-board sections.
    for j in reversed(range(5)):
        for b in reversed(range(7)):
            t=pop(f,74+(34-j*7-b)*.44,81+(34-j*7-b)*.44)
            if t<=0:continue
            plank=resize(dock,154)
            u,v=round(b*154/7),round((b+1)*154/7)
            put(plank.crop((u,0,v,plank.height)),632+shift+122*j-77+(u+v)/2,250+(1-t)*(330 if b%2 else -330),shadow=0)
    count=0
    for i,(x,y) in enumerate(berths):
        x+=shift
        top=i<3
        t=pop(f,78+i*4,101+i*4)
        q=f-(96+i*6 if i<4 else 174)
        lit=pop(q+1,0,6)*(1-ease(f,254+3*i,257+3*i))
        if q>=0 and f<255+i*3:count+=1
        bx=x-(1-t)*(390 if top else -260)
        by=y+(1-t)*(-250 if top else 270)
        if t<=0: continue
        if t>.78:
            for s in [-1,1]:
                ImageDraw.Draw(canvas).line((bx+s*11,by+(83 if top else -83),x+s*67,250+(-41 if top else 41)),fill='#c28d51',width=4)
        ship(i,bx,by,90+(1-t)*56,(180 if top else 0)+(1-t)*(-114 if top else 96),lit)
        if lit>0:
            sign=plaque(i,8081 if i==4 and f>=216 else ports[i],round(126*lit))
            if i==4 and 211<=f<=221:
                sign=sign.resize((sign.width,max(2,round(sign.height*abs(cos(pi*(f-211)/10))))))
            put(sign,x,219 if top else 281,shadow=4)
            if i!=4: punch(x,y,124,'#ffe1a2',q)
            elif 0<=q<14:
                r=26+10*q
                ImageDraw.Draw(canvas,'RGBA').ellipse((x-r,y-r,x+r,y+r),outline=(112,243,255,210-15*q),width=4)
    t=ease(f,73,92)
    slide=ease(f,145,163)-ease(f,281,287)
    put(resize(anchor,356+kick*49-288*t-26*slide),600-490*t+159*slide,
        248-119*t+kick*19-92*slide,shadow=round(14-9*t))
    if count or f>=255:
        text(canvas,171+139*slide,129-92*slide,str(count),round(54-14*slide),'#ffcc7f')
    if 103<f<154:
        a=I.new('RGBA',(546,235))
        text(a,14,90,'Eskeleh',108,'#fff6df',8,'lm')
        text(a,21,194,'A port for every project.',34,'#a9e6d6',2,'lm')
        put(a,323-615*(1-ease(f,103,119)+ease(f,143,154)),272)
    if 148<=f<=282: panel(f)
    if k<12:zoom(600,250,1+.07*abs(kick))

def pointer(x,y,k):
    d=ImageDraw.Draw(canvas,'RGBA')
    if 0<=k<6:
        r=7+3*k
        d.ellipse((x-r,y-r,x+r,y+r),outline=(220,255,255,215-35*k),width=3)
    p=[(x+a*1.6,y+b*1.6) for a,b in [(0,0),(0,18),(5,14),(8,21),(11,20),(8,13),(14,13),(0,0)]]
    d.line(p,'white',4,joint='curve')
    d.polygon(p,'black')

def panel(f):
    # Track a viewport over the real 2x panel, following the expanded Atlas row.
    state=next(n for t,n in [(244,'confirm'),(229,'closed'),(216,'updated'),(205,'edit'),
                              (189,'details'),(174,'active'),(164,'play'),(0,'idle')] if f>=t)
    source=ui('off' if f>=269 else state)
    if 255<=f<269:
        source=source.copy()
        for i in range(5):
            if f>=255+3*i:
                source.paste(ui('off').crop((27,175+i*80,97,245+i*80)),(27,179+92*i))
    scroll=round(53+118*(ease(f,189,198)-ease(f,220,229)))
    w=574
    h=round(w*292/404)
    card=source.crop((0,2*scroll,808,2*(scroll+292))).resize((w,h),I.Resampling.LANCZOS).convert('RGBA')
    mask=I.new('L',(w,h))
    ImageDraw.Draw(mask).rounded_rectangle((0,0,w-1,h-1),28,255)
    card.putalpha(mask)
    ImageDraw.Draw(card).rounded_rectangle((0,0,w-1,h-1),28,None,(103,111,107,255),2)
    left=round(23+6*sin((f-154)*.067)-641*(1-ease(f,148,164)+ease(f,270,282)))
    top=round(74+3*cos((f-160)*.09))
    shade=I.new('L',(w+80,h+80))
    shade.paste(mask,(40,40))
    shade=shade.filter(ImageFilter.GaussianBlur(17)).point(lambda x:x*.86)
    canvas.paste((0,5,4),(left-40,top-26,left+w+40,top+h+54),shade)
    put(card,left+w/2,top+h/2)
    if 159<=f<260:
        keys=[(159,249,353),(170,376,319),(174,376,319),(186,94,291),(191,94,291),
              (201,251,438),(205,251,438),(213,333,438),(216,333,438),(220,351,408),
              (231,354,166),(240,367,72),(245,367,72),(253,371,72),(259,410,12)]
        for (a,x,y),(b,u,v) in zip(keys,keys[1:]):
            if a<=f<=b:
                t=ease(f,a,b)
                px=left+(x+(u-x)*t)*w/404
                py=top+(y+(v-y)*t-scroll)*w/404
                pointer(px,py,min([f-j for j in (173,188,202,215,243,254) if f>=j] or [10]))
                break

def frame(f):
    global canvas
    if f<61:
        conflict(f)
        if f>=53:
            t=ramp(f,53,61)**1.6
            falling=resize(anchor,460-104*t)
            # Directional shutter blur on the anchor alone.
            a=np.asarray(falling.convert('RGBa'),dtype=np.float32)
            total=np.pad(a,((22,22),(0,0),(0,0))).cumsum(axis=0)
            pixels=((total[44:]-total[:-44])/44).astype('uint8')
            falling=I.frombytes('RGBa',falling.size,pixels.tobytes()).convert('RGBA')
            put(falling,600,-305+553*t,shadow=20)
    elif f>=285:conflict(f-300)
    else:harbor(f)
    # Retreat into the same water plate on both sides of the cut.
    if 279<=f<=289:
        canvas=I.blend(water.crop((150,205,1350,705)),canvas,abs(f-284)/5)
    return canvas

def export():
    frames=[frame(i) for i in range(300)]
    frames[135].save('docs/demo-poster.png')
    for quality in [76,73,69,63]:
        frames[0].save(work/'demo.webp',save_all=True,append_images=frames[1:],
                       duration=40,loop=0,quality=quality,method=4)
        size=(work/'demo.webp').stat().st_size
        print(quality,size,flush=True)
        if size<=9000000: break
    else:
        raise ValueError("WebP exceeds the README size budget")
    from shutil import copyfile
    copyfile(work/'demo.webp','docs/demo.webp')

if __name__=='__main__':
    export()
