"""Export the owner's actual A/note/cutlass mark as Sonos Basic SVG assets.

Requires Pillow, fonttools and Brotli for the repository's WOFF2 font. This is a
deterministic vector conversion, not a raster redesign: trace the alpha boundary
at 128, simplify with maximum 0.65-source-pixel error, retain the original holes.
Full-color service PNGs preserve the existing silver/gold artwork on opaque
dark teal at the required pixel sizes and 72 DPI. SVG service fallbacks use the
white silhouette on dark teal; the badge and full logo use white paths on transparency.
"""
from collections import defaultdict
from pathlib import Path
import hashlib,json
from PIL import Image
ROOT=Path(__file__).resolve().parents[1]
OUT=ROOT/'web/assets/sonos'

def contour(mask,w,h):
 edges=defaultdict(list)
 def edge(a,b):edges[a].append(b)
 for i,v in enumerate(mask):
  if not v:continue
  y,x=divmod(i,w)
  if y==0 or not mask[i-w]:edge((x,y),(x+1,y))
  if x==w-1 or not mask[i+1]:edge((x+1,y),(x+1,y+1))
  if y==h-1 or not mask[i+w]:edge((x+1,y+1),(x,y+1))
  if x==0 or not mask[i-1]:edge((x,y+1),(x,y))
 directions={(1,0):0,(0,1):1,(-1,0):2,(0,-1):3};ranking={1:0,0:1,3:2,2:3}
 paths=[]
 while edges:
  start=min(edges);current=start;last=None;path=[start]
  while True:
   possible=edges[current]
   if last is None:nextpoint=min(possible)
   else:
    direction=directions[(current[0]-last[0],current[1]-last[1])]
    def rank(point):
     new=directions[(point[0]-current[0],point[1]-current[1])]
     return ranking[(new-direction)%4]
    nextpoint=min(possible,key=rank)
   possible.remove(nextpoint)
   if not possible:del edges[current]
   last,current=current,nextpoint;path.append(current)
   if current==start:break
  area=sum(a[0]*b[1]-b[0]*a[1] for a,b in zip(path,path[1:]))/2
  paths.append((area,path))
 return paths

def rdp(points,epsilon=.65):
 if len(points)<3:return points
 a,b=points[0],points[-1];dx=b[0]-a[0];dy=b[1]-a[1];den=dx*dx+dy*dy
 distance=lambda p: ((dy*(p[0]-a[0])-dx*(p[1]-a[1]))**2/den if den else (p[0]-a[0])**2+(p[1]-a[1])**2)
 k=max(range(1,len(points)-1),key=lambda i:distance(points[i]))
 if distance(points[k])<=epsilon*epsilon:return [a,b]
 return rdp(points[:k+1],epsilon)[:-1]+rdp(points[k:],epsilon)

def simplify(path):
 points=path[:-1]
 points=[p for i,p in enumerate(points) if (p[0]-points[i-1][0])*(points[(i+1)%len(points)][1]-p[1])!=(p[1]-points[i-1][1])*(points[(i+1)%len(points)][0]-p[0])]
 if len(points)<3:return []
 k=max(range(1,len(points)),key=lambda i:(points[i][0]-points[0][0])**2+(points[i][1]-points[0][1])**2)
 return rdp(points[:k+1])[:-1]+rdp(points[k:]+points[:1])[:-1]

def paths(mask,w,h,minarea=20):
 loops=contour(mask,w,h);out=[]
 for area,path in loops:
  if abs(area)<minarea:continue
  points=simplify(path)
  if len(points)>2:out.append('M'+' '.join(f'{x},{y}' for x,y in points)+'Z')
 return ' '.join(out)


def outline(text):
 from fontTools.ttLib import TTFont
 from fontTools.varLib.instancer import instantiateVariableFont
 from fontTools.pens.svgPathPen import SVGPathPen
 from fontTools.pens.transformPen import TransformPen
 from fontTools.pens.boundsPen import BoundsPen
 font=instantiateVariableFont(TTFont(ROOT/'web/assets/fonts/outfit-latin-wght-normal.woff2'),{'wght':600},inplace=False)
 glyphs=font.getGlyphSet();cmap=font.getBestCmap();pen=SVGPathPen(glyphs);bounds=BoundsPen(glyphs);x=0
 for char in text:
  glyph=glyphs[cmap[ord(char)]];transform=(1,0,0,-1,x,0)
  glyph.draw(TransformPen(pen,transform));glyph.draw(TransformPen(bounds,transform));x+=glyph.width
 return pen.getCommands(),bounds.bounds

def svg(name,width,height,content):
 (OUT/name).write_text('<svg xmlns="http://www.w3.org/2000/svg" version="1.1" baseProfile="basic" width="'+str(width)+'" height="'+str(height)+'" viewBox="0 0 '+str(width)+' '+str(height)+'">'+content+'</svg>\n')

def main():
 source=ROOT/'web/assets/arrify-logo.png';im=Image.open(source).convert('RGBA');w,h=im.size
 mask=bytes(1 if a>=128 else 0 for a in im.getchannel('A').tobytes())
 loops=contour(mask,w,h);polygons=[simplify(path) for area,path in loops if abs(area)>=20]
 polygons=[points for points in polygons if len(points)>=3]
 xs=[x for points in polygons for x,y in points];ys=[y for points in polygons for x,y in points]
 x0,x1,y0,y1=min(xs),max(xs),min(ys),max(ys);width,height=x1-x0,y1-y0
 def shape(scale,tx=0,ty=0):
  d=' '.join('M'+' '.join(f'{(x-x0)*scale+tx:.3f},{(y-y0)*scale+ty:.3f}' for x,y in points)+'Z' for points in polygons)
  return '<path fill="#FFFFFF" fill-rule="evenodd" d="'+d+'"/>'
 scale=36/max(width,height);badge=shape(scale,(40-width*scale)/2,(40-height*scale)/2)
 svg('badge.svg',40,40,badge)
 for size in (40,400):
  # A 40-unit viewBox shares identical layout at both required physical sizes.
  content='<rect width="40" height="40" fill="#091F2E"/>'+badge
  (OUT/('service-logo-'+str(size)+'.svg')).write_text('<svg xmlns="http://www.w3.org/2000/svg" version="1.1" baseProfile="basic" width="'+str(size)+'" height="'+str(size)+'" viewBox="0 0 40 40">'+content+'</svg>\n')
 for size in (20,40,80,112,200,400):
  factor=size*.9/max(w,h);dimensions=(max(1,round(w*factor)),max(1,round(h*factor)))
  foreground=im.resize(dimensions,Image.Resampling.LANCZOS)
  background=Image.new('RGB',(size,size),'#091F2E')
  background.paste(foreground,((size-dimensions[0])//2,(size-dimensions[1])//2),foreground)
  background.save(OUT/('service-logo-'+str(size)+'.png'),dpi=(72,72),optimize=True)
 name,(nx0,ny0,nx1,ny1)=outline('Arrify');textscale=20/(ny1-ny0);markwidth=width/height*20;gap=4
 fullwidth=round(markwidth+gap+(nx1-nx0)*textscale,3)
 wordmark='<path fill="#FFFFFF" transform="matrix('+str(textscale)+' 0 0 '+str(textscale)+' '+str(markwidth+gap-nx0*textscale)+' '+str(-ny0*textscale)+')" d="'+name+'"/>'
 svg('full-logo.svg',fullwidth,20,shape(20/height)+wordmark)
 digest=hashlib.sha256(source.read_bytes()).hexdigest()
 (OUT/'SOURCES.txt').write_text("The Sonos mark is a faithful deterministic vector contour of the owner's actual\nArrify A/music-note/cutlass artwork: ../arrify-logo.png (transparent PNG).\nSource SHA-256: "+digest+'\n\nGenerated by tools/export_sonos_brand.py using alpha cutoff 128 and at most\n0.65 source-pixel contour simplification. Original inner openings are retained.\nFull-color service PNGs retain the original silver/gold artwork on a solid opaque\ndark teal square at 20/40/80/112/200/400 px and 72 DPI. SVG service fallbacks place\nthe white mark on the same solid square; badge.svg and full-logo.svg use the same\nactual mark in white on transparency. No generic\nfont glyph substitutes for the Arrify mark. The separate Arrify name in the full\nlogo uses outlined Outfit at weight 600, under the SIL Open Font License; see\n../fonts/outfit-OFL.txt. These SVG Basic 1.1 files contain only paths and the\nservice background rectangle, with no embedded bitmaps, fonts, text elements,\nmasks, scripts, hidden layers or external resources. The normal app artwork is\nunchanged. These are Sonos-format assets, not a claim of Sonos certification.\n\nSonos logo specifications: https://docs.sonos.com/docs/add-logos\nSearch presentation: https://docs.sonos.com/docs/search\nLocalization format: https://docs.sonos.com/docs/localization\n')
 print(json.dumps({'exportedSvg':4,'exportedPng':6,'sourceSha256':digest,'retainedContours':len(polygons),'fullLogoWidth':fullwidth,'alphaCutoff':128,'maximumSourcePixelError':0.65}))

if __name__=='__main__':main()
