#!/usr/bin/env python3
"""Offline phase analysis using CPU render markers, not exact display times.

Analysis uses only the standard library. Plotting optionally needs matplotlib.
Never infer exact host/display clock mismatch from frame-count/window density.
"""
import argparse
import bisect
import json
import math
from pathlib import Path
import statistics


def fit_clock(stamps):
    if len(stamps)<2 or stamps[-1]<=stamps[0]:return None
    origin=stamps[0]
    values=[(t-origin)/1e9 for t in stamps]
    middle=(len(values)-1)/2
    mean=statistics.mean(values)
    slope=sum((i-middle)*(v-mean) for i,v in enumerate(values))/sum((i-middle)**2 for i in range(len(values)))
    return {'samples':len(stamps),'span_s':values[-1],
            'endpoint_hz':(len(stamps)-1)/values[-1], 'fit_hz':1/slope,
            'origin_ns':origin+(mean-middle*slope)*1e9,'period_ns':slope*1e9}


def period_search(points):
    """Exploratory sine fit of 1-second repeat rates; no significance claim."""
    if len(points)<20:return None
    origin=points[0][0]
    span=points[-1][0]-origin
    if span<40:return None
    times=[t-origin for t,v in points]; values=[v for t,v in points]
    mean=statistics.mean(values); centered=[v-mean for v in values]
    variance=sum(v*v for v in centered)
    if variance==0:return None
    best=None
    for i in range(300):
        period=2*(span/4)**(i/299)
        s=[math.sin(2*math.pi*t/period) for t in times]
        c=[math.cos(2*math.pi*t/period) for t in times]
        sm=statistics.mean(s);cm=statistics.mean(c)
        s=[x-sm for x in s];c=[x-cm for x in c]
        ss=sum(x*x for x in s);cc=sum(x*x for x in c);sc=sum(x*y for x,y in zip(s,c))
        sy=sum(x*y for x,y in zip(s,centered));cy=sum(x*y for x,y in zip(c,centered))
        determinant=ss*cc-sc*sc
        if determinant<1e-12:continue
        a=(sy*cc-cy*sc)/determinant;b=(cy*ss-sy*sc)/determinant
        explained=max(0,min(1,(a*sy+b*cy)/variance))
        if best is None or explained>best['explained_fraction']:
            best={'period_s':period,'explained_fraction':explained,'observed_cycles':span/period,
                  'at_search_boundary':i in (0,299),'fewer_than_three_cycles':span/period<3}
    return best


def circular_drift(points):
    """Fit 1-second circular-mean phases; a CPU-phase proxy, not panel Hz."""
    points=[p for p in sorted(points) if p[2]>=.3]
    if len(points)<4:return None
    origin=points[0][0];times=[];unwrapped=[];previous=None;value=0
    for t,phase,coherence in points:
        if previous is None:value=phase
        else:value+=(phase-previous+.5)%1-.5
        previous=phase;times.append(t-origin);unwrapped.append(value)
    mean_t=statistics.mean(times);mean_p=statistics.mean(unwrapped)
    denominator=sum((t-mean_t)**2 for t in times)
    if not denominator:return None
    slope=sum((t-mean_t)*(p-mean_p) for t,p in zip(times,unwrapped))/denominator
    residuals=[p-(mean_p+slope*(t-mean_t)) for t,p in zip(times,unwrapped)]
    return {'phase_cycles_per_second':slope,'candidate_period_s':1/abs(slope) if abs(slope)>1e-9 else None,
            'span_s':times[-1],'observed_phase_cycles':unwrapped[-1]-unwrapped[0],
            'residual_rms_cycles':math.sqrt(statistics.mean(r*r for r in residuals)),
            'mean_circular_coherence':statistics.mean(p[2] for p in points),
            'max_sample_gap_s':max(b-a for a,b in zip(times,times[1:])),
            'caution':'Circular unwrapping assumes less than half a cycle of drift between samples; gaps and changing CPU render phase can alias it. Not an exact host/display clock measurement.'}


def analyse(capture,bins=16):
    rows=sorted(capture.get('native_trace',{}).get('rows',[]),key=lambda r:r[1])
    outputs={};render=[];queries=[]
    for stage,stamp,pts in rows:
        if pts<=0:continue
        if stage==1:outputs.setdefault(pts,stamp)
        elif stage==5:render.append((stamp,pts))
        elif stage==7:queries.append((stamp,pts))
    ordered=sorted((t,p) for p,t in outputs.items())
    render_stamps=[t for t,p in render]
    clock=fit_clock(render_stamps);video_clock=fit_clock([t for t,p in ordered])
    if not clock or not video_clock:return {'available':False},{}
    by_frame={}
    for t,p in queries:
        index=bisect.bisect_left(render_stamps,t)
        if index<len(render_stamps):by_frame[index]=(t,p)
    presented=[by_frame[i] for i in sorted(by_frame)] if by_frame else render
    kind='native XR released-image identity' if by_frame else 'post-draw latest texture (not XR image identity)'
    period=clock['period_ns'];origin=clock['origin_ns']
    phase=lambda t:((t-origin)/period)%1
    seen={p for t,p in presented}
    eligible=[(t,p) for t,p in ordered if presented[0][0]+2*period<=t<=presented[-1][0]-2*period]
    phase_bins=[{'phase_start':i/bins,'outputs':0,'not_seen':0} for i in range(bins)]
    scatter=[];phase_seconds={}
    for t,p in eligible:
        ph=phase(t);missing=p not in seen
        bucket=phase_bins[min(bins-1,int(ph*bins))]
        bucket['outputs']+=1;bucket['not_seen']+=int(missing)
        scatter.append(((t-presented[0][0])/1e9,ph,int(missing)))
        phase_seconds.setdefault(int((t-presented[0][0])/1e9),[]).append(ph)
    phase_points=[]
    for second,phases in sorted(phase_seconds.items()):
        if len(phases)<.5*video_clock['fit_hz']:continue
        x=sum(math.cos(2*math.pi*p) for p in phases);y=sum(math.sin(2*math.pi*p) for p in phases)
        phase_points.append((presented[0][0]/1e9+second+.5,(math.atan2(y,x)/(2*math.pi))%1,math.hypot(x,y)/len(phases)))
    time_bins={};repeat_phase_bins=[{'samples':0,'repeats':0} for _ in range(bins)]
    stamps=[t for t,p in ordered]
    for previous,current in zip(presented,presented[1:]):
        t,p=current;repeated=p==previous[1]
        second=int((t-presented[0][0])/1e9)
        entry=time_bins.setdefault(second,{'samples':0,'repeats':0})
        entry['samples']+=1;entry['repeats']+=int(repeated)
        last=bisect.bisect_right(stamps,t)-1
        if last>=0:
            bucket=repeat_phase_bins[min(bins-1,int(phase(stamps[last])*bins))]
            bucket['samples']+=1;bucket['repeats']+=int(repeated)
    points=[(presented[0][0]/1e9+k+.5,v['repeats']/v['samples']) for k,v in sorted(time_bins.items()) if v['samples']>=.8*clock['fit_hz']]
    difference=video_clock['fit_hz']-clock['fit_hz']
    result={'available':True,'identity':kind,'codec_clock':video_clock,'render_clock_proxy':clock,
            'fitted_rate_difference_hz':difference,
            'candidate_beat_s':1/abs(difference) if abs(difference)>1e-9 else None,
            'phase_bins_output_not_seen':phase_bins,'phase_bins_repeat_given_latest_output':repeat_phase_bins,
            'repeats_per_second':time_bins,'exploratory_periodicity':period_search(points),
            'circular_phase_drift':circular_drift(phase_points),
            'trace_dropped':capture.get('native_trace',{}).get('dropped',0),
            'caution':'CPU render phase proxy, not OpenXR predicted/actual display time. Codec rate is not measured host capture rate. Short correlated-jitter records cannot establish exact hardware clock mismatch or prove a beat.'}
    return result,{'scatter':scatter,'time_points':points,'phase_points':phase_points,'start_ns':presented[0][0]}


def plot(result,detail,path):
    import matplotlib
    matplotlib.use('Agg')
    import matplotlib.pyplot as plt
    fig,axes=plt.subplots(3,1,figsize=(11,8),layout='constrained')
    points=detail['time_points'];start=detail['start_ns']/1e9
    axes[0].plot([t-start for t,v in points],[100*v for t,v in points])
    axes[0].set(xlabel='Seconds',ylabel='Repeated image samples (%)',title=path.stem+' — '+result['identity'])
    scatter=detail['scatter']
    for missing,color,label in [(0,'#6487a5','Seen'),(1,'#d95139','Not seen')]:
        values=[r for r in scatter if r[2]==missing]
        axes[1].scatter([r[0] for r in values],[r[1] for r in values],s=3,c=color,label=label,alpha=.55)
    axes[1].set(xlabel='Seconds',ylabel='Codec-output phase / render period',ylim=(0,1))
    axes[1].legend(loc='upper right')
    buckets=result['phase_bins_output_not_seen']
    axes[2].bar([b['phase_start'] for b in buckets],[100*b['not_seen']/b['outputs'] if b['outputs']>=30 else math.nan for b in buckets],width=.9/len(buckets),align='edge')
    axes[2].set(xlabel='Codec-output phase relative to fitted CPU render clock',ylabel='Outputs not seen (%)',xlim=(0,1))
    axes[2].text(.01,.96,'Bins with <30 outputs omitted',transform=axes[2].transAxes,va='top',fontsize=8)
    counts=axes[2].twinx()
    counts.plot([b['phase_start']+.5/len(buckets) for b in buckets],[b['outputs'] for b in buckets],color='#555555',alpha=.5)
    counts.set_ylabel('Decoded outputs per phase bin',color='#555555')
    fig.savefig(path,dpi=130);plt.close(fig)


def main():
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument('inputs',nargs='+',type=Path)
    parser.add_argument('--out',required=True,type=Path)
    parser.add_argument('--plot',action='store_true')
    parser.add_argument('--group-identical',action='store_true',help='Pool periodicity only when all inputs have the same effective policy/workload')
    args=parser.parse_args();args.out.mkdir(parents=True,exist_ok=True)
    paths=sorted({p for value in args.inputs for p in (value.rglob('capture.json') if value.is_dir() else [value])})
    report={'runs':[]};points=[];phase_points=[];details=[]
    for path in paths:
        result,detail=analyse(json.loads(path.read_text(encoding='utf-8-sig')))
        result['capture']=str(path)
        if not result['available']:continue
        name=path.parent.parent.name+'-'+path.parent.name if path.parent.name[:1].isdigit() else path.parent.name
        (args.out/(name+'.json')).write_text(json.dumps(result,indent=2))
        if args.plot:plot(result,detail,args.out/(name+'.png'))
        report['runs'].append(result);points.extend(detail['time_points']);phase_points.extend(detail['phase_points']);details.append(detail)
    if args.group_identical:
        report['group_periodicity']=period_search(sorted(points))
        report['group_circular_phase_drift']=circular_drift(phase_points)
        if args.plot and details:
            start=min(d['start_ns'] for d in details)
            scatter=[((d['start_ns']-start)/1e9+t,ph,missing) for d in details for t,ph,missing in d['scatter']]
            pooled=[{'phase_start':i/16,'outputs':0,'not_seen':0} for i in range(16)]
            for run in report['runs']:
                for target,source in zip(pooled,run['phase_bins_output_not_seen']):
                    target['outputs']+=source['outputs'];target['not_seen']+=source['not_seen']
            report['group_phase_bins_output_not_seen']=pooled
            plot({'identity':'same-policy segments; CPU phase proxy','phase_bins_output_not_seen':pooled},
                 {'start_ns':start,'time_points':sorted(points),'scatter':scatter},args.out/'group-overview.png')
    (args.out/'summary.json').write_text(json.dumps(report,indent=2))
    print(json.dumps([{'run':r['capture'],'codec_hz':r['codec_clock']['fit_hz'],'render_proxy_hz':r['render_clock_proxy']['fit_hz'],'candidate_beat_s':r['candidate_beat_s'],'periodicity':r['exploratory_periodicity']} for r in report['runs']],indent=2))


if __name__=='__main__':main()
