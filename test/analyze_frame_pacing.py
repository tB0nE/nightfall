#!/usr/bin/env python3
"""Analyse opt-in client frame sampling. This does not measure panel scanout."""
import argparse
import json
import math
import re
import bisect
import statistics
from pathlib import Path


def distribution(values):
    values = sorted(values)
    if not values:
        return None
    return {key: round(values[min(len(values)-1, max(0, math.ceil(p*len(values))-1))], 3)
            for key, p in [('p50', .5), ('p95', .95), ('p99', .99), ('max', 1)]}


def quest_runtime_timing(log, start, end):
    """Read per-app VrApi log samples, not photon/texture presentation IDs."""
    rows=[]
    for line in log.splitlines():
        match=re.search(r'^\s*([0-9]+\.[0-9]+)\s+.*\bVrApi\s*:\s*FPS=(\d+)/(\d+),.*?\bStale=(\d+)(?:,|$)',line)
        if match and start<=float(match[1])<=end:
            rows.append((float(match[1]),int(match[2]),int(match[3]),int(match[4])))
    return {'available':bool(rows),'samples':len(rows),
            'reported_fps':distribution([r[1] for r in rows]),
            'requested_hz':sorted({r[2] for r in rows}),
            'stale_counter_sum':sum(r[3] for r in rows),
            'samples_reporting_stale':sum(r[3]>0 for r in rows),
            'caution':'Per-app runtime log telemetry; not physical scanout or identification of the video texture shown. Input log must be filtered to the Nightfall PID.'}


def native_render_cost(log,start,end):
    values={};count=0
    for line in log.splitlines():
        stamp=re.match(r'^\s*([0-9]+\.[0-9]+)\s+',line)
        if not stamp or not start<=float(stamp[1])<=end or 'Native render timing avg over' not in line:continue
        count+=1
        for key,value in re.findall(r'([a-z_/]+)=([0-9.]+)ms',line):
            values.setdefault(key,[]).append(float(value))
    return {'available':count>0,'windows':count,'window_means_ms':{k:distribution(v) for k,v in values.items()},
            'caution':'Distributions of logged averaging windows, not individual-frame spike percentiles.'}


def analyze(capture):
    rows = capture['rows']
    metadata = capture['metadata']
    ticks = [(b[0]-a[0])/1000 for a, b in zip(rows, rows[1:])]
    valid = [r for r in rows if r[1] > 0]
    changed = []
    for row in valid:
        if not changed or row[1] != changed[-1][1]:
            changed.append(row)
    gaps = [(b[0]-a[0])/1000 for a, b in zip(changed, changed[1:])]
    fps = float(metadata['stream_fps'])
    period = 1000/fps
    duration = (rows[-1][0]-rows[0][0])/1e6 if len(rows)>1 else 0
    return {
        'measurement': 'application frame sampling, not physical panel scanout',
        'metadata': metadata, 'seconds': round(duration, 3), 'samples': len(rows),
        'sampling_hz': round((len(rows)-1)/duration, 2) if duration else 0,
        'sampling_interval_ms': distribution(ticks),
        'frame_ids_available': bool(valid), 'selected_frame_changes': len(changed),
        'selected_frame_interval_ms': distribution(gaps),
        'selected_frame_gaps_over_1_5_periods': sum(g > 1.5*period for g in gaps),
        'selected_frame_gaps_over_2_5_periods': sum(g > 2.5*period for g in gaps),
        'selected_frame_number_skips': sum(max(0,b[1]-a[1]-1) for a,b in zip(changed,changed[1:])),
        'sampled_same_frame': sum(a[1]==b[1] for a,b in zip(valid,valid[1:])),
        'max_decode_queue': max((r[3] for r in rows),default=0),
        'caution': 'Same-frame samples can be expected when render and video rates differ; frame-number skips do not establish network loss.'}


def host_arrivals(capture, trace):
    ids=[r[1] for r in capture['rows'] if r[1]>0]
    if not ids:
        return {'available':False}
    low,high=ids[0],ids[-1]
    rows=[]
    for line in Path(trace).read_text().splitlines():
        fields=line.split('\t')
        if len(fields)==4 and not line.startswith('#'):
            index,stamp,size,idr=map(int,fields)
            if low<=index<=high:
                rows.append((index,stamp))
    gaps=[(b[1]-a[1])/1000 for a,b in zip(rows,rows[1:])]
    duration=(rows[-1][1]-rows[0][1])/1e6 if len(rows)>1 else 0
    period=1000/float(capture['metadata']['stream_fps'])
    return {'available':bool(gaps),'frame_id_range':[low,high],'frames':len(rows),
            'fps':round((len(rows)-1)/duration,3) if duration else None,
            'arrival_interval_ms':distribution(gaps),
            'gaps_over_1_5_periods':sum(g>1.5*period for g in gaps),
            'gaps_over_2_5_periods':sum(g>2.5*period for g in gaps),
            'trace':str(trace),
            'caution':'Use the trace from the matching stream epoch; arrival timing includes host and host-to-Meteor transport.'}


def native_timing(capture):
    trace=capture.get('native_trace',{})
    rows=sorted(trace.get('rows',[]),key=lambda r:r[1])
    outputs={};releases={};latches={};render=[];unchanged_latches=0;previous=None
    for stage,stamp,pts in rows:
        if pts<=0:continue
        if stage==1:outputs.setdefault(pts,stamp)
        elif stage==2:releases.setdefault(pts,stamp)
        elif stage==3:
            unchanged_latches+=pts==previous
            previous=pts
            latches.setdefault(pts,stamp)
        elif stage==5:render.append((stamp,pts))
    if not latches:
        return {'available':False,'reason':'No SurfaceTexture latch events; this diagnostic currently requires the Android GLES output path','trace_dropped':trace.get('dropped',0)}
    output_release=[(releases[p]-t)/1e6 for p,t in outputs.items() if p in releases and releases[p]>=t]
    release_latch=[(t-releases[p])/1e6 for p,t in latches.items() if p in releases and t>=releases[p]]
    first_render={}
    for stamp,pts in render:first_render.setdefault(pts,stamp)
    latch_render=[(first_render[p]-t)/1e6 for p,t in latches.items() if p in first_render and first_render[p]>=t]
    output_render=[(first_render[p]-t)/1e6 for p,t in outputs.items() if p in first_render and first_render[p]>=t]
    first,last=min(latches.values()),max(latches.values())
    period=1e9/float(capture['metadata']['stream_fps'])
    eligible={p for p,t in releases.items() if first+period<=t<=last-period}
    render_eligible={p for p,t in latches.items()
                     if render and render[0][0]+period<=t<=render[-1][0]-period}
    changes=[]
    for r in render:
        if not changes or changes[-1][1]!=r[1]:changes.append(r)
    output_order=sorted((t,p) for p,t in outputs.items())
    output_stamps=[r[0] for r in output_order]
    output_intervals=[(b[0]-a[0])/1e6 for a,b in zip(output_order,output_order[1:])]
    repeats_with_output=0
    repeated_output_ages=[]
    for previous,current in zip(render,render[1:]):
        if previous[1]!=current[1]:continue
        index=bisect.bisect_right(output_stamps,current[0])-1
        if index>=0 and output_order[index][1]>current[1]:
            repeats_with_output+=1
            repeated_output_ages.append((current[0]-output_order[index][0])/1e6)
    return {'available':True,'measurement':'codec output through SurfaceTexture latch and Godot frame_post_draw; not physical scanout',
            'codec_output_pts':len(outputs),'surface_release_pts':len(releases),'latched_unique_pts':len(latches),
            'codec_output_rate_hz':(len(output_order)-1)*1e9/(output_order[-1][0]-output_order[0][0]) if len(output_order)>1 else None,
            'render_boundary_rate_hz':(len(render)-1)*1e9/(render[-1][0]-render[0][0]) if len(render)>1 else None,
            'codec_output_interval_ms':distribution(output_intervals),
            'codec_output_gaps_over_1_5_periods':sum(g>1.5*period/1e6 for g in output_intervals),
            'matched_release_to_latch':len(release_latch),
            'codec_output_to_release_ms':distribution(output_release),
            'release_call_to_texture_latch_ms':distribution(release_latch),
            'texture_latch_to_first_render_post_draw_ms':distribution(latch_render),
            'codec_output_to_first_render_post_draw_ms':distribution(output_render),
            'same_timestamp_update_tex_image':unchanged_latches,
            'released_but_not_latched_inside_window':len(eligible-latches.keys()),
            'latched_but_not_seen_at_render_boundary_inside_window':len(render_eligible-first_render.keys()),
            'render_boundary_samples':len(render),'render_boundary_same_pts':sum(a[1]==b[1] for a,b in zip(render,render[1:])),
            'render_repeats_with_newer_codec_output_available':repeats_with_output,
            'newer_codec_output_age_at_repeated_render_ms':distribution(repeated_output_ages),
            'render_frame_change_interval_ms':distribution([(b[0]-a[0])/1e6 for a,b in zip(changes,changes[1:])]),
            'native_xr':native_xr_timing(capture),
            'presentation_gate_watchdog_fallbacks':sum(r[0]==10 for r in rows),
            'xr_late_latch_checks':sum(r[0]==11 for r in rows),
            'xr_late_latch_attempts':sum(r[0]==11 and r[2]>0 for r in rows),
            'xr_late_latch_unavailable':sum(r[0]==12 for r in rows),
            'trace_dropped':trace.get('dropped',0)}


def xr_display_timing(capture):
    # XrTime has its own epoch. Only difference XrTime against XrTime;
    # never subtract a media PTS or a CPU trace timestamp from it.
    values=[r[2] for r in capture.get('native_trace',{}).get('rows',[]) if r[0]==8 and r[2]>0]
    ticks=[]
    for value in values:
        if not ticks or value!=ticks[-1]:ticks.append(value)
    if len(ticks)<2:return {'available':False,'reason':'Requires predicted-display diagnostic events'}
    deltas=[b-a for a,b in zip(ticks,ticks[1:])]
    if any(d<=0 for d in deltas):
        return {'available':False,'reason':'OpenXR predicted timeline moved backwards; split session epochs'}
    median=statistics.median(deltas)
    periods=[r[2] for r in capture.get('native_trace',{}).get('rows',[]) if r[0]==9 and r[2]>0]
    return {'available':True,'query_samples':len(values),'unique_predicted_times':len(ticks),
            'predicted_interval_ms':distribution([d/1e6 for d in deltas]),
            'median_predicted_cadence_hz':1e9/median,
            'runtime_predicted_period_ms':distribution([p/1e6 for p in periods]),
            'runtime_predicted_refresh_hz':1e9/statistics.median(periods) if periods else None,
            'predicted_gaps_over_1_5_periods':sum(d>1.5*median for d in deltas),
            'caution':'Runtime predicted schedule, not physical scanout. Missed predictions inflate intervals; no CPU/XrTime epoch conversion assumed.'}


def native_xr_timing(capture):
    rows=sorted(capture.get('native_trace',{}).get('rows',[]),key=lambda r:r[1])
    outputs={};copies={};queries=[];boundaries=[]
    for stage,stamp,pts in rows:
        if pts<=0:continue
        if stage==1:outputs.setdefault(pts,stamp)
        elif stage==6:copies.setdefault(pts,stamp)
        elif stage==5:boundaries.append(stamp)
        elif stage==7:queries.append((stamp,pts))
    # Godot queries composition-layer counts several times per draw. Keep the
    # final collected image in each post-draw window, not every count query.
    by_frame={}
    for stamp,pts in queries:
        index=bisect.bisect_left(boundaries,stamp)
        if index<len(boundaries):by_frame[index]=(stamp,pts)
    layers=[by_frame[i] for i in sorted(by_frame)]
    if not layers:return {'available':False,'reason':'No native XR layer trace; requires direct OES output without retained depth-sync colour'}
    first_layer={}
    for stamp,pts in layers:first_layer.setdefault(pts,stamp)
    changes=[]
    for item in layers:
        if not changes or changes[-1][1]!=item[1]:changes.append(item)
    period=1e9/float(capture['metadata']['stream_fps'])
    eligible={p for p,t in outputs.items() if layers[0][0]+period<=t<=layers[-1][0]-period}
    return {'available':True,'measurement':'native OES draw source and released-swapchain identity at XR layer collection; not physical scanout',
            'display_timing':xr_display_timing(capture),
            'layer_query_samples':len(queries),'layer_samples':len(layers),'layer_unique_pts':len(first_layer),
            'layer_same_pts':sum(a[1]==b[1] for a,b in zip(layers,layers[1:])),
            'source_unique_pts':len(copies),
            'codec_output_to_xr_source_sample_ms':distribution([(t-outputs[p])/1e6 for p,t in copies.items() if p in outputs and t>=outputs[p]]),
            'codec_output_to_first_xr_layer_ms':distribution([(t-outputs[p])/1e6 for p,t in first_layer.items() if p in outputs and t>=outputs[p]]),
            'layer_change_interval_ms':distribution([(b[0]-a[0])/1e6 for a,b in zip(changes,changes[1:])]),
            'outputs_not_seen_in_layer_inside_window':len(eligible-first_layer.keys())}


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('capture', type=Path)
    parser.add_argument('--host-frames',type=Path)
    args = parser.parse_args()
    capture=json.loads(args.capture.read_text(encoding='utf-8-sig'))
    result=analyze(capture)
    result['native_timing']=native_timing(capture)
    if args.host_frames:
        result['host_arrivals']=host_arrivals(capture,args.host_frames)
    print(json.dumps(result, indent=2))
