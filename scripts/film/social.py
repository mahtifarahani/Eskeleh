"""Link preview image, 1280 x 640. Chat apps crop it to a near square, so everything
that matters stays inside the middle 780 px."""
import film as f
from film import *

plain=f.put
def put(im,*a,**k):
    # Room around the image, so its blurred shadow has no hard edge.
    b=I.new('RGBA',(im.width+80,im.height+80))
    b.paste(im,(40,40))
    plain(b,*a,**k)
f.put=put
f.canvas=resize(water,1500).crop((110,120,1390,760))
f.shine(640,400,1100,'#1fa58c',.35)
for x in range(-20,1400,122):
    put(resize(dock,154),x,556)
for i,x in enumerate([410,640,870]):
    f.shine(x,400,430,colors[i],.8)
    f.ship(i,x,400,122,180)
    put(plaque(i,ports[i],196),x,540,shadow=6)
title=I.new('RGBA',(780,220))
text(title,390,84,'Eskeleh',138,'#fff6df',8)
text(title,390,184,'A port for every project.',42,'#a9e6d6',2)
put(title,640,140,shadow=8)
f.canvas.save('docs/social.png',optimize=True)
