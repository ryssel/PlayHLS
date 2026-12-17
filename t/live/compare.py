"""Decode clip.aac (rebuilt from backup) and n.aac (real segment), report the time offset between them.
    python t/live/compare.py t/live/out/<run name>
ffmpeg is taken from $FFMPEG, else from PATH."""
import sys, subprocess, array, math, os
d=sys.argv[1]; FF=os.environ.get("FFMPEG","ffmpeg"); SR=8000
def pcm(name):
    r=subprocess.run([FF,"-loglevel","error","-i",f"{d}/{name}","-ac","1","-ar",str(SR),"-f","s16le","-"],capture_output=True,check=True)
    a=array.array('h'); a.frombytes(r.stdout); return a
A=pcm("n.aac"); Bc=pcm("clip.aac")
def ncc(x,y):
    n=min(len(x),len(y)); x=x[:n]; y=y[:n]; mx=sum(x)/n; my=sum(y)/n
    sxy=sum((p-mx)*(q-my) for p,q in zip(x,y)); sx=math.sqrt(sum((p-mx)**2 for p in x)); sy=math.sqrt(sum((q-my)**2 for q in y))
    return sxy/(sx*sy) if sx and sy else 0
# middle 3 s of the real segment, searched in the clip within +/-1.5 s
m0=int(1.9*SR); ref=A[m0:m0+3*SR]
best=max((ncc(ref,Bc[m0+lag:m0+lag+len(ref)]),lag) for lag in range(-int(1.5*SR),int(1.5*SR),4) if m0+lag>=0 and m0+lag+len(ref)<=len(Bc))
c,l=best
c2,l2=max((ncc(ref,Bc[m0+g:m0+g+len(ref)]),g) for g in range(l-8,l+9) if m0+g>=0 and m0+g+len(ref)<=len(Bc))
print(f"clip {len(Bc)/SR:.3f} s vs real {len(A)/SR:.3f} s; correlation {c2:.3f}; clip content is {l2/SR*1000:+.0f} ms {'late' if l2>0 else 'early'} vs real segment")
