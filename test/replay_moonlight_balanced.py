#!/usr/bin/env python3
"""Offline reference for MoonlightXR's two-output Balanced release queue.

Policy source: moonlight-android-xr 75d92f2, MediaCodecDecoderRenderer.java
OUTPUT_BUFFER_QUEUE_LIMIT/startRendererThread/doFrame. No initial two-frame
priming or age cutoff; oldest output drops on producer overflow, and only a
display callback can release an output. SurfaceTexture selects latest ready.

SIMULATION ONLY: callbacks and producer readiness lag are synthetic; XR poll
times and decoded output events are measured Nightfall events. This does not
model decoder pool backpressure, GPU fences, actual Choreographer phase/jitter,
Surface frame-available dispatch or the feedback of a new policy on decoding.
"""
import argparse
import bisect
from collections import deque
import json
from pathlib import Path
import statistics

from analyze_frame_pacing import distribution
from compare_client_pacing import load


def balanced_releases(outputs, callbacks, period, capacity=2):
    if capacity not in (1, 2):
        raise ValueError("Queue capacity must be one or two")
    pending = deque()
    releases = []
    dropped = 0
    index = 0
    last_release_tick = None
    for callback in callbacks:
        while index < len(outputs) and outputs[index][0] <= callback:
            if len(pending) == capacity:
                pending.popleft()
                dropped += 1
            pending.append(outputs[index])
            index += 1
        if last_release_tick is not None and callback - last_release_tick < .8 * period:
            continue
        if pending:
            ready, identity = pending.popleft()
            releases.append((callback, identity))
            last_release_tick = callback
    return releases, dropped


def selections(outputs, releases, polls, lag, period):
    available = [stamp + lag for stamp, identity in releases]
    output_time = {identity: stamp for stamp, identity in outputs}
    first = polls[0] + 4 * period
    last = polls[-1] - 4 * period
    previous = None
    repeats = samples = 0
    seen = set()
    ages = []
    for poll in polls:
        index = bisect.bisect_right(available, poll) - 1
        if index < 0 or poll < first or poll > last:
            continue
        identity = releases[index][1]
        if previous is not None:
            repeats += identity == previous
            samples += 1
        previous = identity
        if identity not in seen:
            seen.add(identity)
            ages.append((poll - output_time[identity]) / 1e6)
    return {'transitions': samples, 'repeats': repeats,
            'repeat_pct': 100 * repeats / samples if samples else None,
            'output_to_first_selection_ms': distribution(ages)}


def run(rows, phases=16, lag_ms=.2, capacity=2):
    outputs = {}
    polls = []
    periods = []
    for stage, stamp, value in sorted(rows, key=lambda row: row[1]):
        if stage == 1:
            outputs.setdefault(value, stamp)
        elif stage == 11:
            polls.append(stamp)
        elif stage == 9 and value > 0:
            periods.append(value)
    if len(polls) < 20 or not periods:
        raise ValueError('Need measured exclusive XR poll and predicted period markers')
    period = statistics.median(periods)
    ordered = sorted((stamp, identity) for identity, stamp in outputs.items())
    lag = lag_ms * 1e6
    results = []
    for phase in range(phases):
        start = polls[0] - 2 * period + phase * period / phases
        count = int((polls[-1] - start) // period) + 1
        callbacks = [round(start + i * period) for i in range(count)]
        releases, drops = balanced_releases(ordered, callbacks, period, capacity)
        results.append(dict(phase_fraction=phase / phases, producer_queue_drops=drops,
                            **selections(ordered, releases, polls, lag, period)))
    repeats = [item['repeat_pct'] for item in results]
    return {'simulation_only': True, 'queue_capacity': capacity, 'producer_ready_lag_ms': lag_ms,
            'synthetic_callback_period_ms': period / 1e6,
            'immediate_model': selections(ordered, ordered, polls, lag, period),
            'balanced_phase_sweep': results,
            'balanced_repeat_pct_min_median_max': [min(repeats), statistics.median(repeats), max(repeats)],
            'limitations': __doc__}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('captures', nargs='+', type=Path)
    parser.add_argument('--capacity', type=int, choices=[1, 2], default=2)
    parser.add_argument('--lag-ms', type=float, default=.2)
    parser.add_argument('--out', required=True, type=Path)
    args = parser.parse_args()
    if args.lag_ms < 0:
        parser.error('Readiness lag must be nonnegative')
    result = []
    for path in args.captures:
        rows, metadata = load(path)
        if metadata['client'] != 'Nightfall' or metadata['route'] != 'direct' or not metadata.get('xr_owned_latch'):
            raise ValueError('Use direct XR-owned captures: ' + str(path))
        result.append(dict(capture=str(path), **run(rows, lag_ms=args.lag_ms, capacity=args.capacity)))
    args.out.parent.mkdir(parents=True, exist_ok=True)
    args.out.write_text(json.dumps(result, indent=2) + '\n')
    print(json.dumps([{key: item[key] for key in ['capture', 'producer_ready_lag_ms', 'immediate_model',
                                               'balanced_repeat_pct_min_median_max']} for item in result], indent=2))


if __name__ == '__main__':
    main()
