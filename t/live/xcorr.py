"""Cross-correlate two mono 16-bit 8 kHz raw files (e.g. from pdt_refine.py) and print the offset.
    python t/live/xcorr.py a.raw b.raw"""
import sys, array, math
def load(p):
    a=array.array('h'); a.frombytes(open(p,'rb').read()); return a
A=load(sys.argv[1]); B=load(sys.argv[2]); SR=8000
def env(x,f=80):  # 10 ms frames
    return [sum(abs(v) for v in x[i:i+f])/f for i in range(0,len(x)-f,f)]
ea,eb=env(A),env(B)
seg=int(6.82667*100)
mid=ea[seg:2*seg]  # middle segment of A
def ncc(x,y):
    n=len(x); mx=sum(x)/n; my=sum(y)/n
    sxy=sum((p-mx)*(q-my) for p,q in zip(x,y)); sx=math.sqrt(sum((p-mx)**2 for p in x)); sy=math.sqrt(sum((q-my)**2 for q in y))
    return sxy/(sx*sy) if sx and sy else 0
best=[]
for start in range(0,len(eb)-seg):
    best.append((ncc(mid,eb[start:start+seg]),start))
best.sort(reverse=True)
for c,s in best[:3]: print("env corr %.3f  B-offset %+.2f s vs same-numbered segment"%(c,(s-seg)/100))
c,s=best[0]; s0=(s*80)  # sample-level refine
ma=A[seg*80:seg*80+20000]
res=[]
for lag in range(s0-160,s0+161,2):
    y=B[lag:lag+len(ma)]
    if len(y)<len(ma): continue
    res.append((ncc(ma,y),lag))
res.sort(reverse=True); c2,l=res[0]
print("sample corr %.3f  offset %+.4f s"%(c2,(l-seg*80)/SR))
