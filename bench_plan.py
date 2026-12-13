import json,os
# (size, setting, variant, games, games_per_job)
R=[]
def s(size,setting,variant,games,per): R.append((size,setting,variant,games,per))
for sz,per in ((6,{1:20,2:10,3:5,4:4}),(9,{1:10,2:5,3:3,4:2})):
    for st in (1,2,3): s(sz,f"s{st}","p25",100,per[st])
    s(sz,"s4","p25",40,per[4])
    s(sz,"s2","tt",100,per[2]); s(sz,"s2","p100",100,per[2])
s(9,"s2","p50",60,5)
s(6,"s2","p25h3",40,5); s(9,"s2","p25h3",40,3)
for d,per in ((4,25),(6,20),(8,10),(10,5)): s(6,f"d{d}","tt",100,per)
for d,per in ((4,20),(6,10),(8,4)): s(9,f"d{d}","tt",100,per)
R=[(a,b,c,0,d,e) for a,b,c,d,e in R]
if os.path.exists("bench_round.json"): R=[tuple(x) for x in json.load(open("bench_round.json"))]  # (size,setting,variant,start,end,per)
jobs=[]
for size,setting,variant,start,end,per in R:
    for g in range(start,end,per):
        jobs.append(dict(size=size,setting=setting,variant=variant,g0=g,g1=min(end,g+per)))
for i,j in enumerate(jobs): j["id"]=i
a,b=jobs[:250],jobs[250:500]
assert len(jobs)<=500,len(jobs)
print("a="+json.dumps(a)); print("b="+json.dumps(b if b else [dict(id=-1)])); print("nb="+str(len(b)))
