#!/usr/bin/env python3
"""Counterfactual decoded-event replay; does NOT model GPU buffers or cost."""
import argparse
import bisect
from collections import deque
import json
from pathlib import Path
import statistics

from analyze_frame_pacing import distribution


def replay(outputs,ticks,policy,period_ns):
    stamps=[t for t,p in outputs]
    pending=deque();next_output=0;started=False;last=None;previous=None
    repeats=0;samples=0;shown=set();ages=[];capacity_drops=0;age_drops=0
    phase_bins=[{'samples':0,'repeats':0} for _ in range(16)]
    for tick in ticks:
        while next_output<len(outputs) and outputs[next_output][0]<=tick:
            pending.append(next_output);next_output+=1
            if policy=='fifo2' and len(pending)>3:
                pending.popleft();capacity_drops+=1
        if policy=='fifo2':
            while pending and tick-stamps[pending[0]]>2*period_ns:
                pending.popleft();age_drops+=1
            if not started and len(pending)>=2:started=True
            if started and pending:last=pending.popleft()
        else:
            cutoff=tick-(period_ns if policy=='delayed-latest' else 0)
            index=bisect.bisect_right(stamps,cutoff)-1
            if index>=0:last=index
            pending.clear()
        if tick<ticks[0]+2*period_ns or tick>ticks[-1]-2*period_ns or last is None:continue
        repeat=last==previous
        samples+=1;repeats+=repeat
        latest=bisect.bisect_right(stamps,tick)-1
        if latest>=0:
            phase=((stamps[latest]-ticks[0])/period_ns)%1
            bucket=phase_bins[min(15,int(16*phase))]
            bucket['samples']+=1;bucket['repeats']+=repeat
        if last not in shown:
            shown.add(last);ages.append((tick-stamps[last])/1e6)
        previous=last
    return {'policy':policy,'samples':samples,'repeated_identity':repeats,
            'repeat_pct':100*repeats/samples if samples else None,
            'first_selection_age_ms':distribution(ages),'capacity_drops':capacity_drops,
            'age_drops':age_drops,'phase_bins':phase_bins}


def run(capture):
    rows=sorted(capture.get('native_trace',{}).get('rows',[]),key=lambda r:r[1])
    outputs={};boundaries=[];queries=[]
    for stage,t,pts in rows:
        if pts<=0:continue
        if stage==1:outputs.setdefault(pts,t)
        elif stage==5:boundaries.append(t)
        elif stage==7:queries.append(t)
    by_frame={}
    for t in queries:
        index=bisect.bisect_left(boundaries,t)
        if index<len(boundaries):by_frame[index]=t
    ticks=[by_frame[i] for i in sorted(by_frame)] if by_frame else boundaries
    if len(ticks)<3 or len(outputs)<3:return {'available':False}
    ordered=sorted((t,p) for p,t in outputs.items())
    period=statistics.median(b-a for a,b in zip(ticks,ticks[1:]))
    return {'available':True,'period_ms':period/1e6,
            'policies':[replay(ordered,ticks,policy,period) for policy in ['latest','delayed-latest','fifo2']],
            'caution':'Algorithm simulation of the same decoded events and CPU render polls, not measured performance. FIFO primes 2 frames, retains <=3, trims pending frames older than 2 periods. No GPU ownership/fences, inference contention or exact XR predicted-display clock is modelled.'}


def main():
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument('captures',nargs='+',type=Path)
    parser.add_argument('--out',required=True,type=Path)
    args=parser.parse_args()
    result=[]
    for path in args.captures:
        item=run(json.loads(path.read_text(encoding='utf-8-sig')))
        item['capture']=str(path);result.append(item)
    args.out.parent.mkdir(parents=True,exist_ok=True)
    args.out.write_text(json.dumps(result,indent=2))
    print(json.dumps([{'capture':r['capture'],'policies':[{k:p[k] for k in ['policy','repeat_pct','first_selection_age_ms','capacity_drops','age_drops']} for p in r.get('policies',[])]} for r in result],indent=2))


if __name__=='__main__':main()
