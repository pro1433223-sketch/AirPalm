"""Build an original AirPalm icon with no third-party artwork."""
import math
from pathlib import Path
import struct
import zlib

def chunk(kind, payload):
    body = kind + payload
    return struct.pack(">I", len(payload)) + body + struct.pack(">I",zlib.crc32(body))

def rounded(x,y,cx,cy,w,h,r):
    a,b=abs(x-cx)-w/2+r,abs(y-cy)-h/2+r
    return math.hypot(max(a,0),max(b,0))+min(max(a,b),0)-r

def icon(size):
    polys=[(.53,.35),(.53,.73),(.63,.64),(.71,.78),(.78,.74),(.71,.60),(.84,.59)]
    def inside(x,y):
        signs=[]
        for (a,b),(c,d) in zip(polys,polys[1:]+polys[:1]):
            if (b>y)!=(d>y):
                signs.append(x<(c-a)*(y-b)/(d-b)+a)
        return sum(signs)%2
    rows=[]
    for j in range(size):
        y=(j+.5)/size; row=bytearray([0])
        for i in range(size):
            x=(i+.5)/size
            alpha=max(0,min(255,int((.5-size*rounded(x,y,.50,.50,.90,.90,.205))*255)))
            rgb=(int(26+49*x),int(88+57*(1-y)),int(112+61*(1-y)))
            if rounded(x,y,.435,.48,.47,.34,.08)<0: rgb=(234,249,249)
            if .215<x<.646 and abs(y-.455)<.006: rgb=(119,166,173)
            if math.hypot(x-.415,y-.527)<.009: rgb=(43,151,118)
            if inside(x,y): rgb=(23,47,65)
            row.extend((*rgb,alpha))
        rows.append(bytes(row))
    return b"\x89PNG\r\n\x1a\n"+chunk(b"IHDR",struct.pack(">2I5B",size,size,8,6,0,0,0))+chunk(b"IDAT",zlib.compress(b"".join(rows)))+chunk(b"IEND",b"")
parts=[]
for typ,sz in [(b"icp4",16),(b"icp5",32),(b"ic07",128),(b"ic08",256),(b"ic09",512)]:
    png=icon(sz);parts.append(typ+struct.pack(">I",len(png)+8)+png)
body=b"".join(parts)
Path("Assets/AppIcon.icns").write_bytes(b"icns"+struct.pack(">I",len(body)+8)+body)
