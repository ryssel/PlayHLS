"""Poll normal + backup DR playlists, refine each stream's timeline from whole-second PDTs
(interval intersection), then predict the backup offset for a normal segment and verify by xcorr.
    python t/live/pdt_refine.py [seconds to observe, default 600]
Writes to t/live/out/probe/. ffmpeg is taken from $FFMPEG, else from PATH."""
import sys, time, re, urllib.request, datetime, subprocess, os
BASE="https://drliveradio2.akamaized.net/hls/live/"
N=BASE+"2118698/p4kobenhavn/playlist-320000.m3u8"; B=BASE+"2118698-b/p4kobenhavn/playlist-320000.m3u8"
def get(u): return urllib.request.urlopen(u,timeout=20).read()
def parse(txt):
    seq=int(re.search(r"MEDIA-SEQUENCE:(\d+)",txt).group(1))
    p=re.search(r"PROGRAM-DATE-TIME:(\S+)",txt).group(1)
    pdt=datetime.datetime.fromisoformat(p.replace("Z","+00:00")).timestamp()
    segs=re.findall(r"#EXTINF:([\d.]+).*\n(\S+)",txt)
    return seq,pdt,[(float(d),u) for d,u in segs]
class TL:
    def __init__(s): s.ref=None
    def obs(s,seq,pdt,segs):
        cum=0.0; starts={}
        for i,(d,u) in enumerate(segs): starts[seq+i]=(pdt+cum,u,d); cum+=d
        if s.ref is None or s.ref not in starts:
            s.ref=seq+len(segs)-1; s.lo=starts[s.ref][0]; s.hi=s.lo+1; s.n=1; return
        lo=starts[s.ref][0]; hi=lo+1
        nlo,nhi=max(s.lo,lo),min(s.hi,hi)
        if nlo>=nhi: print("EMPTY intersection, reset",s.lo,s.hi,lo,hi); s.lo,s.hi=lo,hi
        else: s.lo,s.hi=nlo,nhi
        s.n+=1; s.starts=starts
    def t(s,k):  # midpoint estimate for chunk k (k must be in last starts)
        return (s.lo+s.hi)/2 + (s.starts[k][0]-s.starts[s.ref][0])
tn,tb=TL(),TL(); dur=float(sys.argv[1]) if len(sys.argv)>1 else 600
end=time.time()+dur; i=0
while time.time()<end:
    for tl,u in ((tn,N),(tb,B)):
        tl.obs(*parse(get(u).decode()))
    i+=1
    if i%6==0: print(f"{i:4d} normal width {tn.hi-tn.lo:.3f} (n={tn.n})  backup width {tb.hi-tb.lo:.3f} (n={tb.n})",flush=True)
    time.sleep(4.5)
# pick a normal segment ~5 back from the end, compute predicted offset into backup
ks=sorted(tn.starts); k=ks[-5]; T=tn.t(k)
bk=[j for j in sorted(tb.starts) if tb.t(j)<=T][-1]; off=T-tb.t(bk)
print(f"normal seg {k} T={T:.3f}; backup seg {bk} predicted offset {off:.3f} s; width n={tn.hi-tn.lo:.3f} b={tb.hi-tb.lo:.3f}")
# naive (raw PDT, last playlist) offset for comparison
naive=tn.starts[k][0]-tb.starts[bk][0]; print(f"naive offset from raw PDT {naive:.3f}")
d=os.path.join(os.path.dirname(os.path.abspath(__file__)),"out","probe"); os.makedirs(d,exist_ok=True)
def save(url,name): open(name,"wb").write(get(url))
ff=os.environ.get("FFMPEG","ffmpeg")
save(tn.starts[k][1] if tn.starts[k][1].startswith("http") else N.rsplit("/",1)[0]+"/"+tn.starts[k][1], d+"/n.ts")
for j in (bk-1,bk,bk+1):
    u=tb.starts[j][1]; save(u if u.startswith("http") else B.rsplit("/",1)[0]+"/"+u, d+f"/b{j-bk+1}.ts")
open(d+"/b.ts","wb").write(b"".join(open(d+f"/b{x}.ts","rb").read() for x in (0,1,2)))
for n in ("n","b"): subprocess.run([ff,"-loglevel","error","-y","-i",d+f"/{n}.ts","-ac","1","-ar","8000","-f","s16le",d+f"/{n}.raw"],check=True)
print("predicted: normal seg starts", f"{off:.3f}", "s into backup seg bk (=", f"{off+6.82667:.3f}", "s into the 3-seg backup file)")
import array, math
def load(p): a=array.array('h'); a.frombytes(open(p,'rb').read()); return a
A=load(d+"/n.raw"); Bv=load(d+"/b.raw")
def env(x,f=80): return [sum(abs(v) for v in x[i:i+f])/f for i in range(0,len(x)-f,f)]
ea,eb=env(A)[:600],env(Bv)
def ncc(x,y):
    n=len(x); mx=sum(x)/n; my=sum(y)/n
    sxy=sum((p-mx)*(q-my) for p,q in zip(x,y)); sx=math.sqrt(sum((p-mx)**2 for p in x)); sy=math.sqrt(sum((q-my)**2 for q in y))
    return sxy/(sx*sy) if sx and sy else 0
best=max((ncc(ea,eb[s:s+len(ea)]),s) for s in range(0,len(eb)-len(ea)))
s0=best[1]*80; ma=A[:30000]
c2,l=max((ncc(ma,Bv[lag:lag+len(ma)]),lag) for lag in range(max(0,s0-160),s0+161,2) if len(Bv[lag:lag+len(ma)])==len(ma))
print(f"MEASURED: env corr {best[0]:.3f}, sample corr {c2:.3f}: normal seg starts {l/8000-6.82667:.3f} s into backup seg bk (predicted {off:.3f}, naive {naive:.3f})")
