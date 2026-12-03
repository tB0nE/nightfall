#!/usr/bin/env python3
"""Compare video identities at XR submission, not network loss or scanout."""
import argparse
import bisect
import csv
import json
from pathlib import Path
import statistics
from analyze_frame_pacing import distribution


def load(path):
    if path.suffix == '.csv':
        rows=[[int(r[k]) for k in ('stage','steady_ns','value')] for r in csv.DictReader(path.open())]
        props={}
        for line in path.with_suffix('.done').read_text().splitlines():
            if '=' in line and not line.startswith('#'):
                k,v=line.split('=',1);props[k]=v
        return rows, {'stream_fps':int(props['fps']),'display_hz':int(props['fps']),
                      'client':'MoonlightXR','frame_pacing':props['frame_pacing'],'route':props.get('route','unknown'),
                      'trace_dropped':int(props['dropped']),'probe_properties':props}
    data=json.loads(path.read_text(encoding='utf-8-sig'))
    settings=data.get('settings_at_start',{})
    route=('proxy' if settings.get('meteor_https_port',0) else 'direct') if 'meteor_https_port' in settings else 'unknown'
    meta=data['metadata']
    pacing=('display-paced-xr' if meta.get('display_release_clock')==1 else 'display-paced-one' if meta.get('display_queue_capacity',2)==1 else 'display-paced' if meta.get('xr_owned_latch') else 'display-paced-notifications') if meta.get('display_paced') else 'xr-owned' if meta.get('xr_owned_latch') else 'late-latch' if meta.get('xr_late_latch') else 'buffered' if meta.get('presentation_buffer') else 'default'
    return data['native_trace']['rows'],dict(meta,client='Nightfall',frame_pacing=pacing,route=route,trace_dropped=data['native_trace'].get('dropped',0))


def extract(path):
    rows,meta=load(path); rows=sorted(rows,key=lambda r:r[1])
    stages={}
    for stage,t,value in rows: stages.setdefault(stage,[]).append((t,value))
    boundaries=[t for t,p in stages.get(5,[])]; frames={}
    for t,p in stages.get(7,[]):
        if p<=0:continue
        index=bisect.bisect_left(boundaries,t)
        if index<len(boundaries):frames[index]=(t,p)
    layers=[frames[i] for i in sorted(frames)]
    if len(layers)<10:raise ValueError('No valid XR video image sample: '+str(path))
    unique=lambda stage:dict((p,t) for t,p in reversed(stages.get(stage,[])) if p>0)
    outputs=unique(1); releases=unique(2); latches=unique(3)
    first_layer={}
    for t,p in layers:first_layer.setdefault(p,t)
    period=1e9/float(meta['stream_fps'])
    first,last=layers[0][0],layers[-1][0]
    eligible={p for p,t in outputs.items() if first+2*period<=t<=last-2*period}
    ordered=sorted((t,p) for p,t in outputs.items())
    output_gaps=[(b[0]-a[0])/1e6 for a,b in zip(ordered,ordered[1:])]
    changes=[]
    for frame in layers:
        if not changes or changes[-1][1]!=frame[1]:changes.append(frame)
    frame_gaps=[(b[0]-a[0])/1e6 for a,b in zip(changes,changes[1:])]
    frame_ticks=[(b[0]-a[0])/1e6 for a,b in zip(layers,layers[1:])]
    latency=lambda a,b:[(t-a[p])/1e6 for p,t in b.items() if p in a and t>=a[p]]
    repeats=sum(a[1]==b[1] for a,b in zip(layers,layers[1:]))
    predictions=[]
    for t,value in stages.get(8,[]):
        if value>0 and (not predictions or predictions[-1]!=value):predictions.append(value)
    predicted_gaps=[(b-a)/1e6 for a,b in zip(predictions,predictions[1:])]
    periods=[v for t,v in stages.get(9,[]) if v>0]
    seconds={}
    for a,b in zip(layers,layers[1:]):
        bucket=seconds.setdefault(int((b[0]-first)/1e9),[0,0]);bucket[0]+=1;bucket[1]+=a[1]==b[1]
    callbacks=stages.get(14,[])
    callback_gaps=[(b[0]-a[0])/1e6 for a,b in zip(callbacks,callbacks[1:])]
    values={'codec_output_interval_ms':output_gaps,'xr_frame_interval_ms':frame_ticks,
            'video_image_change_interval_ms':frame_gaps,
            'codec_output_to_release_ms':latency(outputs,releases),
            'release_to_texture_latch_ms':latency(releases,latches),
            'texture_latch_to_xr_submission_ms':latency(latches,first_layer),
            'codec_output_to_xr_submission_ms':latency(outputs,first_layer),
            'choreographer_callback_interval_ms':callback_gaps}
    result={'path':str(path),'metadata':meta,'duration_s':(last-first)/1e9,
            'codec_outputs':len(outputs),'surface_releases':len(releases),'latched_unique_images':len(latches),'submitted_unique_images':len(first_layer),
            'explicit_decoder_drops':len(stages.get(13,[])),
            'released_but_not_latched':len({p for p,t in releases.items() if first+2*period<=t<=last-2*period}-latches.keys()),
            'latched_but_not_submitted':len({p for p,t in latches.items() if first+2*period<=t<=last-2*period}-first_layer.keys()),
            'codec_hz':(len(ordered)-1)*1e9/(ordered[-1][0]-ordered[0][0]) if len(ordered)>1 else None,
            'xr_video_samples':len(layers),'xr_sample_hz':(len(layers)-1)*1e9/(last-first),
            'repeated_video_images':repeats,'repeat_pct':100*repeats/(len(layers)-1),
            'eligible_outputs':len(eligible),'outputs_not_submitted':len(eligible-first_layer.keys()),
            'video_gaps_over_1_5_periods':sum(g>1.5*period/1e6 for g in frame_gaps),
            'video_gaps_over_2_5_periods':sum(g>2.5*period/1e6 for g in frame_gaps),
            'output_gaps_over_1_5_periods':sum(g>1.5*period/1e6 for g in output_gaps),
            'unresolved_surface_timestamps':len(stages.get(98,[])),
            'unsupported_codec_buffer_indices':len(stages.get(99,[])),
            'runtime_predicted_refresh_hz':1e9/statistics.median(periods) if periods else None,
            'predicted_interval_ms':distribution(predicted_gaps),
            'distributions':{k:distribution(v) for k,v in values.items()},
            'per_second_repeats':seconds,
            'caution':'XR submitted/released video image identity is not physical scanout. CPU submission endpoints differ slightly between clients. Codec PTS is an identity only. Expected rate-mismatch repeats are not automatically defects.'}
    result['valid']=not(meta['trace_dropped'] or result['unresolved_surface_timestamps'] or result['unsupported_codec_buffer_indices'])
    result['matched_rates_verified']=bool(result['codec_hz'] and result['codec_hz']>=.97*meta['stream_fps'] and result['runtime_predicted_refresh_hz'] and abs(result['runtime_predicted_refresh_hz']-meta['stream_fps'])<.6)
    return result,values


def require_eligible(result, allow_unmatched=False):
    if not result['valid']:
        raise ValueError('Corrupt identities or trace overflow: '+result['path'])
    if not result['matched_rates_verified'] and not allow_unmatched:
        raise ValueError('Unmatched decode/display rates; use only for diagnosis: '+result['path'])


def main():
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument('inputs',nargs='+',type=Path);parser.add_argument('--out',required=True,type=Path);parser.add_argument('--plot',action='store_true')
    parser.add_argument('--allow-unmatched',action='store_true',help='Diagnostic reports only; never permits corrupt frame identities or overflow')
    args=parser.parse_args();args.out.mkdir(parents=True,exist_ok=True)
    runs=[];groups={};raw={}
    for path in args.inputs:
        result,values=extract(path)
        require_eligible(result,args.allow_unmatched)
        runs.append(result)
        key=result['metadata']['client']+'-'+str(result['metadata'].get('frame_pacing','default'))+'-'+str(result['metadata']['stream_fps'])+'-'+str(result['metadata'].get('route','unknown'))
        groups.setdefault(key,[]).append(result)
        for name,value in values.items():raw.setdefault(key,{}).setdefault(name,[]).extend(value)
    aggregate={}
    for key,items in groups.items():
        samples=sum(r['xr_video_samples']-1 for r in items);repeats=sum(r['repeated_video_images'] for r in items)
        eligible=sum(r['eligible_outputs'] for r in items);missing=sum(r['outputs_not_submitted'] for r in items)
        aggregate[key]={'seconds':sum(r['duration_s'] for r in items),'samples':samples,'repeats':repeats,
            'repeat_pct':100*repeats/samples,'outputs_not_submitted_pct':100*missing/eligible if eligible else None,
            'valid':all(r['valid'] for r in items),'matched_rates_verified':all(r['matched_rates_verified'] for r in items),'distributions':{name:distribution(v) for name,v in raw[key].items()}}
    report={'runs':runs,'groups':aggregate}
    (args.out/'summary.json').write_text(json.dumps(report,indent=2)+'\n')
    if args.plot:
        import matplotlib
        matplotlib.use('Agg')
        import matplotlib.pyplot as plt
        fig,axes=plt.subplots(3,1,figsize=(12,10),layout='constrained')
        colors={key:f'C{i}' for i,key in enumerate(groups)}
        for key,items in groups.items():
            elapsed=0
            for i,r in enumerate(items):
                points=sorted((int(t),100*v[1]/v[0]) for t,v in r['per_second_repeats'].items() if v[0]>.8*r['metadata']['stream_fps'])
                axes[0].plot([elapsed+t for t,v in points],[v for t,v in points],label=key if i==0 else None,color=colors[key],alpha=.8)
                elapsed+=r['duration_s']+2
        axes[0].set(xlabel='Sampled seconds (separate windows concatenated)',ylabel='Repeated submitted video image (%)');axes[0].legend()
        for key in groups:
            vals=sorted(raw[key]['codec_output_to_xr_submission_ms'])
            if vals:axes[1].plot(vals,[100*(i+1)/len(vals) for i in range(len(vals))],label=key,color=colors[key])
        axes[1].set(xlabel='Codec output → first XR submission (ms, CPU endpoints)',ylabel='Cumulative samples (%)',xlim=(0,50));axes[1].legend()
        title='Matched rates only' if all(r['matched_rates_verified'] for r in runs) else 'Includes rate-mismatched captures'
        keys=list(groups);axes[2].bar(keys,[aggregate[k]['repeat_pct'] for k in keys],color=[colors[k] for k in keys]);axes[2].set(ylabel='Repeated video images (%)',title=title+'; XR image submission, not physical scanout')
        fig.savefig(args.out/'comparison.png',dpi=140);plt.close(fig)
    print(json.dumps(aggregate,indent=2))

if __name__=='__main__':main()
