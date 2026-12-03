#!/usr/bin/env python3
"""Locate release/latch/copy cadence failures in saved Nightfall traces.

CPU event ordering only. An output callback does not prove that its Surface
buffer was ready to latch, and a released XR image is not physical scanout.
"""
import argparse
import bisect
from collections import Counter, defaultdict
import json
from pathlib import Path

from analyze_frame_pacing import distribution
from compare_client_pacing import load


def analyze(rows):
    stages = defaultdict(list)
    for stage, stamp, identity in sorted(rows, key=lambda row: row[1]):
        if identity > 0:
            stages[stage].append((stamp, identity))
    copies = stages[6]
    if len(copies) < 2:
        raise ValueError('Need native source-copy events')
    latches = stages[3]
    outputs = stages[1]
    latch_times = [t for t, _ in latches]
    output_times = [t for t, _ in outputs]
    histogram = Counter()
    repeats = newer_output = wrong_source = overwritten = 0
    output_ages = []
    examples = []
    for (before, previous), (now, current) in zip(copies, copies[1:]):
        start = bisect.bisect_right(latch_times, before)
        end = bisect.bisect_right(latch_times, now)
        # updateTexImage may return the same texture again. Count identities,
        # rather than treating each API call as another decoded frame.
        changes = []
        last = latches[start - 1][1] if start else None
        for _, identity in latches[start:end]:
            if identity != last:
                changes.append(identity)
            last = identity
        histogram[len(changes)] += 1
        overwritten += max(0, len(changes) - 1)
        if end and latches[end - 1][1] != current:
            wrong_source += 1
        if current == previous:
            repeats += 1
            oi = bisect.bisect_right(output_times, now) - 1
            if oi >= 0 and outputs[oi][1] != current:
                newer_output += 1
                output_ages.append((now - outputs[oi][0]) / 1e6)
                if len(examples) < 5:
                    examples.append({'copy_elapsed_ms': (now - copies[0][0]) / 1e6,
                                     'newer_output_age_ms': output_ages[-1]})
    return {'copy_events': len(copies), 'copy_transitions': len(copies) - 1,
            'repeated_copy_sources': repeats,
            'latch_changes_between_copies': dict(sorted(histogram.items())),
            'copies_not_using_latest_latched_identity': wrong_source,
            'intermediate_latched_images_overwritten_between_copies': overwritten,
            'repeated_copies_with_newer_codec_output': newer_output,
            'newer_output_age_at_repeat_ms': distribution(output_ages),
            'repeat_examples': examples,
            'caution': 'Nightfall source-copy markers, not display scanout. '
                       'Output availability is not Surface buffer readiness. '
                       'Counts use copy intervals; window-edge totals differ '
                       'from the common comparison eligible-output counts.'}


def owned_repeat_readiness(rows):
    stages = defaultdict(list)
    for stage, stamp, identity in sorted(rows, key=lambda row: row[1]):
        stages[stage].append((stamp, identity))
    copies, outputs, polls = stages[6], stages[1], stages[11]
    if not polls or any(value != 1 for stamp, value in polls):
        raise ValueError('Need unconditional XR-owned poll markers')
    output_times = [stamp for stamp, identity in outputs]
    poll_times = [stamp for stamp, value in polls]
    counts = Counter()
    ages = []
    for (_, previous), (now, current) in zip(copies, copies[1:]):
        if current != previous:
            continue
        oi = bisect.bisect_right(output_times, now) - 1
        pi = bisect.bisect_right(poll_times, now) - 1
        if oi < 0 or pi < 0:
            counts['insufficient_edge_events'] += 1
            continue
        poll = poll_times[pi]
        before = bisect.bisect_right(output_times, poll) - 1
        if outputs[oi][1] == current:
            counts['no_newer_output_by_copy'] += 1
        elif before < 0 or outputs[before][1] == current:
            counts['newer_output_after_poll_started'] += 1
        else:
            counts['newer_output_before_poll_started'] += 1
            ages.append((poll - outputs[before][0]) / 1e6)
    return {'repeat_categories': dict(counts),
            'newer_output_age_before_poll_ms': distribution(ages),
            'caution': 'Codec output availability does not establish Surface readiness. '
                       'Events arriving after a poll begins cannot establish a stale-texture bug.'}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('captures', nargs='+', type=Path)
    parser.add_argument('--out', required=True, type=Path)
    args = parser.parse_args()
    runs = []
    for path in args.captures:
        rows, metadata = load(path)
        if metadata['client'] != 'Nightfall' or metadata['route'] != 'direct':
            raise ValueError('Use direct Nightfall captures only: ' + str(path))
        item = dict(path=str(path), **analyze(rows))
        if metadata.get('xr_owned_latch') and not metadata.get('display_paced'):
            item['readiness'] = owned_repeat_readiness(rows)
        runs.append(item)
    args.out.parent.mkdir(parents=True, exist_ok=True)
    args.out.write_text(json.dumps({'runs': runs}, indent=2) + '\n')
    print(json.dumps({'runs': runs}, indent=2))


if __name__ == '__main__':
    main()
