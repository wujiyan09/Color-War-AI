import json,glob,math,os,collections,sys
rows={}
for f in glob.glob("results/raw/*.jsonl")+glob.glob("dl/**/*.jsonl",recursive=True):
    for l in open(f):
        l=l.strip()
        if not l.startswith("{"): continue
        r=json.loads(l)
        if "open" not in r: continue  # 旧版本（开局没有随机）的结果作废
        rows[(r["size"],r["setting"],r["variant"],r["game"])]=r
os.makedirs("results/raw",exist_ok=True)
with open("results/raw/all.jsonl","w") as f:
    for k in sorted(rows): f.write(json.dumps(rows[k])+"\n")
for old in glob.glob("results/raw/*.jsonl"):
    if not old.endswith("all.jsonl"): os.remove(old)
G=collections.defaultdict(list)
for r in rows.values(): G[(r["size"],r["setting"],r["variant"])].append(r)
def elo(s): s=min(max(s,1e-3),1-1e-3); return -400*math.log10(1/s-1)
import re
def vname(v):
    if v=="nil": return "对照组（新代码，关闭）"
    g="g" in v.lstrip("p0123456789") or v=="ttg"; sk="s" in v[1:]
    tag=("v2.1" if g else "v2")
    if v.startswith("tt"): return f"{tag} 只共用置换表"
    m=re.match(r"p(\d+)",v); d=int(m.group(1)); h=re.search(r"h(\d+)",v)
    lvl={25:"低",50:"中",100:"高"}[d]
    return f"{tag} 预先思考 {lvl}" + (" +模拟真人想3秒" if h else "")
class N(dict):
    def get(self,k,d=None): return vname(k)
names=N()
out=["| 棋盘 | 设置 | 新版本 | 局数 | 新胜-旧胜 | 未分胜负 | Elo差 [95%区间] | 结论 | 平均步数 | 命中率 | 平均续算深度 | 深度 新/旧 | 节点/秒 旧/新/预想 | 走法相同 | nil=旧 |","|"+"---|"*15]
verdicts=[]
for k in sorted(G,key=lambda k:(k[0],k[1],k[2])):
    rs=G[k]; S=lambda f: sum(r.get(f,0) for r in rs)
    W=sum(r["result"]=="new" for r in rs); L=sum(r["result"]=="old" for r in rs); lp=sum(r["result"]=="loop" for r in rs); N=W+L
    if N==0: continue
    s=W/N; se=math.sqrt(max(s*(1-s),0.25/N)/N); lo,hi=elo(s-1.96*se),elo(s+1.96*se); e=elo(s)
    v="更强" if lo>0 else ("更弱" if hi<0 else f"无显著差别（差距在 {max(abs(lo),abs(hi)):.0f} Elo 以内）")
    verdicts.append((k,v,e,lo,hi,N))
    nm=S("newMoves") or 1
    hit=f'{S("hits")/nm*100:.0f}%' if k[2]!="tt" or S("hits") else "-"
    rd=f'{S("resumedDepth")/nm:.1f}'
    dep=f'{S("newDepth")/nm:.1f}/{S("oldDepth")/max(S("oldMoves"),1):.1f}'
    nps_old=S("oldNodes")/max(S("oldTime"),1e-9); nps_new=S("newNodes")/max(S("newTime"),1e-9)
    pb=S("ponderWall")-S("ponderSlept"); nps_p=S("ponderNodes")/pb if pb>0 else 0
    nps=f'{nps_old/1e3:.0f}k/{nps_new/1e3:.0f}k/'+(f'{nps_p/1e3:.0f}k' if pb>0 else "-")
    ident=f'{S("identSame")/S("identTotal")*100:.1f}% ({int(S("identTotal"))})' if S("identTotal") else "-"
    nil=f'{S("nilSame")/S("nilTotal")*100:.1f}% ({int(S("nilTotal"))})' if S("nilTotal") else "-"
    plies=sum(r["plies"] for r in rs)/len(rs)
    out.append(f'| {k[0]}×{k[0]} | {k[1]} | {names.get(k[2],k[2])} | {N} | {W}-{L} | {lp} | {e:+.0f} [{lo:+.0f}, {hi:+.0f}] | {v} | {plies:.0f} | {hit} | {rd} | {dep} | {nps} | {ident} | {nil} |')
open("results/summary.md","w").write("\n".join(out)+"\n")
print("\n".join(out))
