#!/usr/bin/env python3
"""Collect a bounded client cadence run through an existing ADB forward.

From WSL on a Windows host (the default), or with --transport direct from a
Linux host, where the forwarded port is reachable on 127.0.0.1.
"""
import argparse
import json
from pathlib import Path
import subprocess
import sys
import time

from analyze_frame_pacing import analyze, native_timing

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / 'tools'))


def windows(path):
    return subprocess.check_output(['wslpath', '-w', str(path)], text=True).strip()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--port', type=int, required=True)
    parser.add_argument('--seconds', type=int, default=60)
    parser.add_argument('--out', type=Path, required=True)
    parser.add_argument('--connect', action='store_true')
    parser.add_argument('--expected-fps',type=int)
    parser.add_argument('--require-ai-off',action='store_true')
    parser.add_argument('--require-ai-on',action='store_true')
    parser.add_argument('--require-hdr',action='store_true')
    parser.add_argument('--buffered',action='store_true',help='Opt-in decoded-output FIFO release experiment; flat video only')
    parser.add_argument('--xr-latch',action='store_true',help='Latch a pending SurfaceTexture update at native XR copy; no buffer')
    parser.add_argument('--xr-owned-latch',action='store_true',help='Update SurfaceTexture exclusively at XR copies; SDR flat video only')
    parser.add_argument('--display-paced',action='store_true',help='Use Android display callbacks to release the two-output queue')
    parser.add_argument('--xr-release-clock',action='store_true')
    parser.add_argument('--two-phase',action='store_true',help='Two-phase latch on the XR release clock')
    parser.add_argument('--display-queue-capacity', type=int, choices=[1, 2], default=2)
    parser.add_argument('--warmup',type=int,default=0)
    parser.add_argument('--expected-pacing-mode',choices=['immediate','render'])
    parser.add_argument('--transport', choices=['windows', 'direct'], default='windows',
                        help='windows: through PowerShell from WSL; direct: 127.0.0.1 (Linux host)')
    args = parser.parse_args()
    args.out.mkdir(parents=True, exist_ok=True)

    def bridge(request):
        if args.transport == 'direct':
            import nf
            try:
                reply = nf.request(request, args.port, timeout=50)
            except OSError as error:
                raise RuntimeError(f'No bridge reply: {error}')
            if not reply.get('ok'):
                raise RuntimeError(str(reply))
            return reply
        path = args.out / 'request.json'
        path.write_text(json.dumps(request))
        result = subprocess.run(['powershell.exe', '-NoProfile', '-File', windows(ROOT/'test/windows_nf_bridge.ps1'),
                                 '-Port', str(args.port), '-RequestFile', windows(path)],
                                capture_output=True, text=True, timeout=50)
        if result.returncode or not result.stdout.strip():
            raise RuntimeError(result.stderr or 'No bridge reply')
        reply = json.loads(result.stdout.lstrip('\ufeff'))
        if not reply.get('ok'):
            raise RuntimeError(str(reply))
        return reply

    startup_deadline=time.monotonic()+30
    while True:
        try:
            state = bridge({'cmd': 'state'})['state']
            break
        except (RuntimeError,subprocess.TimeoutExpired):
            if time.monotonic()>=startup_deadline:raise
            time.sleep(1)
    if args.connect and not state['streaming']:
        try:
            pressed=bridge({'cmd': 'press', 'target': 'WelcomeConnect'})
            if not pressed.get('hit',True):
                bridge({'cmd':'eval','expr':'stream_manager.call_deferred("on_pair_pressed")'})
        except RuntimeError as error:
            if 'no visible control' not in str(error):raise
            bridge({'cmd':'eval','expr':'stream_manager.call_deferred("on_pair_pressed")'})
        deadline = time.monotonic()+50
        while time.monotonic()<deadline:
            state=bridge({'cmd':'state'})['state']
            if state['streaming']:
                break
            time.sleep(2)
        if not state['streaming']:
            raise RuntimeError('Stream did not start: '+str(state.get('status_line')))
        time.sleep(8)
    state=bridge({'cmd':'state'})['state']
    if not state['streaming']:raise RuntimeError('No active stream')
    context=bridge({'cmd':'eval','expr':'[settings.host.stream_fps,display_refresh_rate,settings.hdr_enabled,settings.host.ai_3d_speed,settings.usb_link_enabled,stream_backend.get_color_transfer_type(),settings_controller.desktop_manual_bitrate(),settings.codec_preference,[host_resolution.x,host_resolution.y],stream_manager.stream_host_address,stream_manager._meteor.get("ports", {}).get("https", 0)]'})['value']
    if args.expected_fps and (context[0]!=args.expected_fps or abs(context[1]-args.expected_fps)>.6):
        raise RuntimeError('Requested matched FPS/Hz not active: '+str(context))
    if args.require_ai_off and context[3]!=0:raise RuntimeError('AI 3D is not off: '+str(context))
    if args.require_ai_on and context[3]==0:raise RuntimeError('AI 3D is not enabled')
    if args.require_hdr and (not context[2] or context[5]==0):raise RuntimeError('Genuine HDR was not negotiated: '+str(context))
    if args.expected_pacing_mode:
        mode=bridge({'cmd':'eval','expr':'stream_backend.get_frame_paced_gles()'})['value']
        if mode!=(args.expected_pacing_mode=='render'):raise RuntimeError('Unexpected latching mode: '+str(mode))
    if args.require_ai_on:
        mode=bridge({'cmd':'eval','expr':'settings_controller.get_stereo_mode()'})['value']
        if mode not in [6,10]:raise RuntimeError('AI stereo warp is overridden by SBS or a debug view: '+str(mode))
    ai_before = bridge({'cmd':'eval','expr':'depth_estimator.depth_revision'})['value'] if args.require_ai_on else None
    requested_unix_us = time.time_ns()//1000
    start = bridge({'cmd': 'pacing_start', 'seconds': args.seconds, 'buffered':args.buffered, 'xr_latch':args.xr_latch, 'xr_owned_latch':args.xr_owned_latch, 'display_paced':args.display_paced, 'warmup':args.warmup, 'queue_capacity':args.display_queue_capacity,'xr_release_clock':args.xr_release_clock,'two_phase':args.two_phase})
    start['host_request_started_unix_us'] = requested_unix_us
    start['host_reply_received_unix_us'] = time.time_ns()//1000
    start['settings_at_start']=dict(zip(['stream_fps','display_hz','hdr_requested','ai_3d_speed','usb_streaming','negotiated_transfer','bitrate_mbps','codec_preference','requested_resolution','stream_host_address','meteor_https_port'],context))
    (args.out/'start.json').write_text(json.dumps(start, indent=2))
    # Keep status output live without serialising the growing capture on the
    # app thread during measurement; that would introduce observer stalls.
    deadline = time.monotonic()+args.seconds+args.warmup+2
    while time.monotonic()<deadline:
        time.sleep(min(10, max(0.1, deadline-time.monotonic())))
        print('Capture in progress',flush=True)
    result=bridge({'cmd':'pacing_result'})
    if result['running']:
        raise RuntimeError('Capture did not stop within its deadline')
    result['settings_at_start']=start['settings_at_start']
    (args.out/'capture.json').write_text(json.dumps(result))
    summary=analyze(result)
    summary['native_timing']=native_timing(result)
    summary['settings_at_start']=start['settings_at_start']
    summary['state_after']=bridge({'cmd':'state'})['state']
    if args.require_ai_on:
        summary['ai_after']=bridge({'cmd':'eval','expr':'[depth_estimator.depth_revision,depth_estimator.depth_source_age_ms,stream_backend.get_depth_last_inference_hz(),depth_estimator.meteor_in_use(),depth_estimator._native_depth_capture_active,settings_controller.get_stereo_mode(),depth_estimator.depth_texture != null]'})['value']
        summary['ai_revision_before']=ai_before
    (args.out/'summary.json').write_text(json.dumps(summary,indent=2))
    if args.require_ai_on and (summary['ai_after'][0]<=ai_before or not summary['ai_after'][6] or summary['ai_after'][5] not in [6,10]):
        raise RuntimeError('AI is selected but live depth maps did not advance')
    if result['metadata'].get('buffer_mode_changed') or result['metadata'].get('warmup_interrupted'):
        raise RuntimeError('Capture context changed or platform callback stopped')
    if summary['seconds']<args.seconds-.5:
        raise RuntimeError('Capture did not contain the full requested measurement window')
    rows=result.get('native_trace',{}).get('rows',[])
    if any(row[0] in [20,98] for row in rows):
        raise RuntimeError('Platform watchdog fallback or unresolved Surface identity in trace')
    if args.display_paced:
        if result['metadata'].get('display_queue_capacity') != args.display_queue_capacity:
            raise RuntimeError('Native display queue capacity changed')
        if result['metadata'].get('display_release_clock') != int(args.xr_release_clock):
            raise RuntimeError('Native release clock differs from request')
        ticks=[row[1] for row in rows if row[0]==(21 if args.xr_release_clock else 14)]
        expected=args.expected_fps or result['metadata']['stream_fps']
        if len(ticks)<2 or (len(ticks)-1)*1e9/(ticks[-1]-ticks[0])<.97*expected:
            raise RuntimeError('Android display callback did not run at the requested stream rate')
    print(json.dumps(summary,indent=2))


if __name__=='__main__':
    main()
