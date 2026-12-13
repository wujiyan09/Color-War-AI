import re,sys,os
src=sys.argv[1]; out=sys.argv[2]
os.makedirs(out,exist_ok=True)
def patch(text,name):
    t=text.replace("Nov15DuelSearch",name).replace("AISolver.Board","BenchBoard")
    a="private static func capped(_ p: SearchParameters, strength: Int) -> SearchParameters {\n"
    assert t.count(a)==1
    t=t.replace(a,a+"        if let o = BenchHook.override { return SearchParameters(timeMs: o.timeMs, softTimeMs: o.softMs, minTimeMs: min(o.minMs, o.softMs), maxDepth: o.depth, randomize: false) }\n")
    b="        _ = depthCompleted\n"
    assert t.count(b)==1
    t=t.replace(b,"        BenchHook.lastDepth = depthCompleted; BenchHook.lastNodes = context.nodes\n"+b)
    return t
open(f"{out}/OldDuel.swift","w").write(patch(open(f"{src}/bench_old_engine.in").read(),"OldDuel"))
open(f"{out}/NewDuel.swift","w").write(patch(open(f"{src}/Nov15DuelSearch.swift").read(),"NewDuel"))
open(f"{out}/Bot2Weak.swift","w").write(open(f"{src}/Bot2Weak.swift").read())
open(f"{out}/Book.swift","w").write("import Foundation\n"+open(f"{src}/bench_book.in").read())
open(f"{out}/Stubs.swift","w").write(open(f"{src}/bench_stubs.in").read())
open(f"{out}/main.swift","w").write(open(f"{src}/bench_main.in").read())
