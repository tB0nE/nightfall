#!/usr/bin/env python3
"""Bounded A/B/A test with a continuously drawing, monitored desktop source."""
import argparse
import json
from pathlib import Path
import subprocess
import time
import threading

from capture_windows_pacing import ROOT, windows
from analyze_frame_pacing import quest_runtime_timing, native_render_cost


OWNED_MODES = frozenset(['xr-owned','display-paced','display-paced-one','feature-immediate','feature-paced','xr-paced'])
PACED_MODES = frozenset(['display-paced','display-paced-one','notification-paced','feature-paced','xr-paced'])


def pacing_arguments(mode):
    result=[]
    if mode=='buffered':result.append('--buffered')
    if mode=='xr-latch':result.append('--xr-latch')
    if mode in OWNED_MODES:result.append('--xr-owned-latch')
    if mode in PACED_MODES:result.append('--display-paced')
    if mode=='xr-paced':result.append('--xr-release-clock')
    if mode=='display-paced-one':result.extend(['--display-queue-capacity','1'])
    return result


def comparison_modes(experiment,segments):
    return {'latch':['immediate','render','immediate'],
               'render-cap':['capped','uncapped','capped','uncapped'],
               'xr-redraw':['gated','continuous','gated','continuous'],
               'production':['default'],
               'ai-load':['ai-on','ai-off','ai-on','ai-off'],
               'ai-stage':['full','raw','full','raw'],
               'baseline':['baseline']*segments,
               'buffer':['latest','buffered']*segments,
               'handoff':['queued','xr-latch']*segments,
               'owned-handoff':['queued','xr-owned']*segments,
               'display-paced':['xr-owned','display-paced']*segments,
               'middle-paced':sum((['xr-owned','display-paced-one','display-paced'] if i%2==0 else ['display-paced','display-paced-one','xr-owned'] for i in range(segments)), []),
               'xr-phase':sum((['feature-paced','xr-paced'] if i%2==0 else ['xr-paced','feature-paced'] for i in range(segments)), []),
               'feature-paced':sum((['feature-immediate','feature-paced'] if i%2==0 else ['feature-paced','feature-immediate'] for i in range(segments)), []),
               'notification-paced':sum((['notification-immediate','notification-paced'] if i%2==0 else ['notification-paced','notification-immediate'] for i in range(segments)), [])}[experiment]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--port', type=int, required=True)
    parser.add_argument('--seconds', type=int, default=30)
    parser.add_argument('--out', type=Path, required=True)
    parser.add_argument('--experiment',choices=['latch','render-cap','xr-redraw','production','ai-load','ai-stage','baseline','buffer','handoff','owned-handoff','display-paced','middle-paced','notification-paced','feature-paced','xr-phase'],default='latch')
    parser.add_argument('--fps',type=int,choices=[72,120],default=120)
    parser.add_argument('--segments',type=int,choices=range(1,7),default=3)
    parser.add_argument('--route',choices=['proxy','direct'],default='proxy')
    parser.add_argument('--keep-depth',action='store_true')
    parser.add_argument('--leave-awake',action='store_true',help='Outer runner owns restoring proximity/Guardian after its post-checks')
    parser.add_argument('--require-hdr',action='store_true')
    args = parser.parse_args()
    if args.experiment in ['baseline','buffer'] and args.seconds>75:parser.error('Use <=75-second segments to stay below the native trace event limit')
    if args.experiment in ['handoff','owned-handoff'] and args.seconds>60:parser.error('Use <=60-second segments for latch trace capacity')
    if args.experiment in ['display-paced','middle-paced','notification-paced','feature-paced','xr-phase'] and args.seconds>45:parser.error('Use <=45-second segments for display-callback trace capacity')
    if args.experiment in ['ai-load','ai-stage']:args.keep_depth=True
    args.out.mkdir(parents=True, exist_ok=True)

    def ps(script):
        run = subprocess.run(['powershell.exe', '-NoProfile', '-Command', script],
                             capture_output=True, text=True, timeout=50)
        if run.returncode:
            raise RuntimeError(run.stderr or run.stdout)
        return run.stdout.strip().lstrip('\ufeff')

    def bridge(request):
        path = args.out/'control-request.json'
        path.write_text(json.dumps(request))
        run = subprocess.run(['powershell.exe', '-NoProfile', '-File', windows(ROOT/'test/windows_nf_bridge.ps1'),
                              '-Port', str(args.port), '-RequestFile', windows(path)],
                             capture_output=True, text=True, timeout=50)
        reply = json.loads(run.stdout.lstrip('\ufeff')) if run.stdout.strip() else {}
        if run.returncode or not reply.get('ok'):
            raise RuntimeError(run.stderr or str(reply))
        return reply

    def evaluate(expr):
        return bridge({'cmd': 'eval', 'expr': expr}).get('value')

    heartbeat = args.out/'source-heartbeat.txt'
    if heartbeat.exists():
        heartbeat.unlink()

    def source_state():
        counter, elapsed = map(int, heartbeat.read_text().split(','))
        if time.time()-heartbeat.stat().st_mtime > 3:
            raise RuntimeError('Desktop source heartbeat stopped')
        return counter, elapsed

    saved_bypass=evaluate('stream_manager._meteor_bypass')
    saved = evaluate('[settings.host.stream_fps,settings.host.ai_3d_speed,stream_backend.get_frame_paced_gles()]')
    if args.experiment=='render-cap':saved.append(bridge({'cmd':'pacing_render_cap'})['value'])
    if args.experiment in ['xr-redraw','production','ai-load','ai-stage','baseline','buffer','handoff','owned-handoff','display-paced','middle-paced','notification-paced','feature-paced','xr-phase']:
        state=bridge({'cmd':'pacing_xr_redraw'})
        saved.append(state.get('override',int(state['value'])))
    if args.experiment=='ai-stage':saved.append(evaluate('settings.host.ai_3d_process_debug'))
    (args.out/'original-settings.json').write_text(json.dumps(saved))
    saved_sbs = None
    source_pid = None
    telemetry = None
    telemetry_file = None
    awake_stop=threading.Event()
    awake_thread=None
    report = {'ok': False, 'runs': [], 'cleanup_errors': []}
    try:
        adb=str(ROOT/'meteor/target/windows-platform-tools/platform-tools/adb.exe')
        def keep_awake():
            while not awake_stop.is_set():
                try:
                    subprocess.run([adb,'shell','am','broadcast','-a','com.oculus.vrpowermanager.prox_close'],
                                   stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL,timeout=5)
                except subprocess.TimeoutExpired:
                    pass
                awake_stop.wait(2)
        awake_thread=threading.Thread(target=keep_awake,daemon=True)
        awake_thread.start()
        pid=subprocess.check_output([adb,'shell','pidof','app.nightfall.quest'],text=True,timeout=10).strip()
        if not pid.isdecimal():raise RuntimeError('Nightfall PID is unavailable or ambiguous')
        telemetry_file=(args.out/'quest-runtime.log').open('w')
        telemetry=subprocess.Popen([adb,'logcat','--pid='+pid,'-v','epoch','-s','VrApi:I',
                                    'nightfall-xr:I','TextureUploader:I','godot:I'],
                                   stdout=telemetry_file,stderr=subprocess.STDOUT)
        if bridge({'cmd':'state'})['state']['streaming']:
            evaluate('disconnect_stream()')
        evaluate(f'settings_controller.set_stream_fps({args.fps})')
        if saved[1] != 0 and not args.keep_depth:
            evaluate('settings_controller.toggle_ai_3d_enabled()')
        if args.keep_depth and evaluate('settings.host.ai_3d_depth_sync'):
            raise RuntimeError('Retained colour/depth-sync timing needs a separate trace; disable depth sync before this trial')
        if args.experiment in ['ai-load','ai-stage'] and saved[1]==0:
            raise RuntimeError('AI load comparison requires an existing enabled AI profile')
        # Let the host finish session display setup before validating the source.
        # Some Windows topology changes silently lower the physical refresh rate.
        # Resolve the current Desktop identity rather than relying on the
        # welcome screen's legacy default app ID before server selection.
        apps=evaluate('stream_backend.get_apps(current_host_id)')
        desktop=next((app for app in apps if app.get('name')=='Desktop'),None)
        if desktop is None:raise RuntimeError('No cached Desktop app for the selected paired host')
        (args.out/'selected-desktop.json').write_text(json.dumps(desktop,indent=2))
        evaluate('stream_manager.set("_meteor_bypass",'+str(args.route=='direct').lower()+')')
        evaluate('stream_manager.call_deferred("start_stream", current_host_id, '+str(int(desktop['id']))+')')
        deadline=time.monotonic()+50
        while not bridge({'cmd':'state'})['state']['streaming']:
            if time.monotonic()>=deadline:raise RuntimeError('Stream did not start')
            time.sleep(2)
        time.sleep(8)
        # Connection negotiation can reload per-host preferences. Verify the
        # effective state after that boundary instead of trusting preconnect UI.
        effective=evaluate('[settings.host.stream_fps,settings.host.ai_3d_speed,settings.host.ai_3d_depth_sync,settings.host.sbs_mode,display_refresh_rate]')
        if args.experiment in ['notification-paced','feature-paced','xr-phase'] and effective[3]!=0:
            saved_sbs=effective[3]
            evaluate('settings.host.set("sbs_mode",0)')
            evaluate('settings_controller.apply_stereo()')
            time.sleep(3)
            effective=evaluate('[settings.host.stream_fps,settings.host.ai_3d_speed,settings.host.ai_3d_depth_sync,settings.host.sbs_mode,display_refresh_rate]')
        report['post_connect_settings']=effective
        print('Post-connect settings '+json.dumps(effective),flush=True)
        if not args.keep_depth and effective[1]!=0:
            evaluate('settings_controller.toggle_ai_3d_enabled()')
            time.sleep(4)
        if effective[0]!=args.fps:
            evaluate('stream_manager.set("_meteor_bypass",'+str(args.route=='direct').lower()+')')
            evaluate(f'settings_controller.set_stream_fps({args.fps})')
            time.sleep(12)
            if not bridge({'cmd':'state'})['state']['streaming']:
                raise RuntimeError('FPS correction restart did not reconnect')
        route_context=evaluate('[stream_manager._meteor.get("ports",{}).get("https",0),stream_manager.stream_host_address]')
        report['route']={'requested':args.route,'meteor_https_port':route_context[0],'host':route_context[1]}
        if (route_context[0]==0)!=(args.route=='direct'):raise RuntimeError('Effective stream route differs from request: '+str(route_context))
        inventory=json.loads(ps('& ./meteor/target/windows-runtime-probe/Release/meteor-display-inventory.exe'))
        primary=next(x for x in inventory if x['active'] and x['os_primary'])
        manifest=bridge({'cmd':'monitor_manifest'})['manifest']
        selected=[m['label'] for m in manifest['monitors'] if m['enabled']]
        report['source_display']=primary
        report['selected_outputs']=selected
        if selected != [primary['name']] or primary['hz']<args.fps:
            raise RuntimeError('Animated-source monitor is not the single captured output at sufficient refresh')
        source_seconds=max(600,args.segments*(3 if args.experiment=="middle-paced" else 2)*(args.seconds+25)+120)
        source = json.loads(ps("& './test/start_windows_frame_pattern.ps1' -Seconds "+str(source_seconds)+" -Heartbeat '"+
                               windows(heartbeat)+"'"))
        source_pid = source['pid']
        report['source']=source
        deadline = time.monotonic()+10
        while not heartbeat.exists() and time.monotonic() < deadline:
            time.sleep(.2)
        modes=comparison_modes(args.experiment,args.segments)
        if args.experiment in ['notification-paced','feature-paced','xr-phase'] and (args.keep_depth or args.require_hdr):
            saved_balanced=evaluate('settings.balanced_pacing')
            try:
                evaluate('settings.set("balanced_pacing",true)')
                time.sleep(2)
                report['production_balanced_smoke']=evaluate('[native_xr_renderer.pacing_policy.active,native_xr_renderer.pacing_policy.owned_latch,stream_backend.get_display_pacing_capacity()]')
                if report['production_balanced_smoke'] != [True,True,2]:
                    raise RuntimeError('Production AI/HDR release policy did not activate as expected')
                clock_context=evaluate('[stream_backend.get_display_pacing_clock(),settings.host.ai_3d_speed,stream_backend.get_color_transfer_type()]')
                report['production_release_clock']=clock_context
                expected_clock=1 if clock_context[1]>0 or clock_context[2]!=0 else 0
                if clock_context[0]!=expected_clock:
                    raise RuntimeError('Automatic production release clock differs from AI/HDR policy: '+str(clock_context))
            finally:
                evaluate('settings.set("balanced_pacing",'+str(bool(saved_balanced)).lower()+')')
        for index, mode in enumerate(modes):
            evaluate('stream_backend.set_frame_paced_gles('+('true' if mode == 'render' else 'false')+')')
            if args.experiment=='render-cap':bridge({'cmd':'pacing_render_cap','fps':0 if mode=='uncapped' else 120})
            if args.experiment=='xr-redraw':bridge({'cmd':'pacing_xr_redraw','enabled':mode=='continuous'})
            if args.experiment=='ai-load':
                # Hold presentation gating constant to isolate depth/inference
                # load from the new AI-off production presentation policy.
                bridge({'cmd':'pacing_xr_redraw','enabled':False})
                current=evaluate('settings.host.ai_3d_speed')
                if (current!=0)!=(mode=='ai-on'):evaluate('settings_controller.toggle_ai_3d_enabled()')
                if mode=='ai-on':evaluate(f'settings_controller.set_ai_3d_mode({int(saved[1])})')
                time.sleep(8)
            if args.experiment=='ai-stage':
                bridge({'cmd':'pacing_xr_redraw','enabled':False})
                evaluate('settings_controller.set_ai_3d_process_debug('+('5' if mode=='full' else '1')+')')
                if evaluate('settings_controller.get_depth_process_stage()')!=(5 if mode=='full' else 1):
                    raise RuntimeError('Android production policy overrides this debug stage; no effective A/B change')
                time.sleep(3)
            if args.experiment in ['production','baseline','buffer','handoff','owned-handoff','display-paced','middle-paced','notification-paced','feature-paced','xr-phase']:
                policy=bridge({'cmd':'pacing_xr_redraw','reset':True})
                report['policy_context']=evaluate('[is_streaming,settings.host.ai_3d_speed,settings.host.ai_3d_depth_sync,browser_content_active(),settings.host.stream_fps,display_refresh_rate]')
                if policy.get('override')!=-1 or (not policy['value'] and args.experiment not in ['notification-paced','feature-paced','xr-phase']):raise RuntimeError('Production redraw policy is not active')
                report['production_policy']=policy
            time.sleep(2)
            before = source_state()
            if args.keep_depth:
                report.setdefault('ai_context',[]).append({'mode':mode,'value':evaluate(
                    '[settings_controller.get_depth_model_label(),settings.host.ai_3d_speed,settings.host.ai_3d_hz_cap,settings.host.ai_3d_process_debug,depth_estimator.meteor_in_use(),stream_backend.get_effective_depth_backend(),stream_backend.get_depth_last_inference_ms(),stream_backend.get_depth_last_inference_hz(),stream_backend.get_depth_last_age_ms(),depth_estimator._native_depth_capture_active,native_xr_renderer.get_warp_gpu_ms()]')})
            name = f'{index+1}-{mode}'
            print('Starting '+name, flush=True)
            command = ['/usr/bin/python3', str(ROOT/'test/capture_windows_pacing.py'), '--port', str(args.port),
                       '--seconds', str(args.seconds), '--expected-fps', str(args.fps),
                       '--expected-pacing-mode', 'render' if mode=='render' else 'immediate', '--out', str(args.out/name)]
            command.extend(pacing_arguments(mode))
            if args.experiment in ['display-paced','middle-paced','notification-paced','feature-paced','xr-phase']:command.extend(['--warmup','5'])
            if not args.keep_depth:command.append('--require-ai-off')
            if args.keep_depth:command.append('--require-ai-on')
            if args.require_hdr:command.append('--require-hdr')
            with (args.out/(name+'.log')).open('w') as log:
                subprocess.run(command, stdout=log, stderr=subprocess.STDOUT, check=True, timeout=args.seconds+160)
            after = source_state()
            summary = json.loads((args.out/name/'summary.json').read_text())
            if args.experiment=='render-cap' and summary['metadata']['render_cap']!=(0 if mode=='uncapped' else 120):
                raise RuntimeError('Render cap changed during the comparison')
            if bool(summary['metadata'].get('presentation_buffer',False)) != (mode=='buffered'):
                raise RuntimeError('Presentation buffer experiment mode did not match request')
            if bool(summary['metadata'].get('xr_late_latch',False)) != (mode=='xr-latch'):
                raise RuntimeError('Late-latch experiment mode did not match request')
            if bool(summary['metadata'].get('xr_owned_latch',False)) != (mode in OWNED_MODES):
                raise RuntimeError('Exclusive XR-latch experiment mode did not match request')
            if bool(summary['metadata'].get('display_paced',False)) != (mode in PACED_MODES):
                raise RuntimeError('Display-paced experiment mode did not match request')
            native = summary['native_timing']
            if mode in ['xr-latch','xr-owned','display-paced','display-paced-one','feature-immediate','feature-paced','xr-paced'] and (not native.get('xr_late_latch_attempts',0) or native.get('xr_late_latch_unavailable',0)):
                raise RuntimeError('Late latch was not exercised on its owning GL context; comparison invalid')
            if mode=='buffered':
                capture=json.loads((args.out/name/'capture.json').read_text())
                if 'presentation_gate_watchdog_fallback' not in capture.get('native_trace',{}).get('stages',[]):
                    raise RuntimeError('Buffered comparison requires native watchdog telemetry; update the APK')
            if mode=='buffered' and native.get('presentation_gate_watchdog_fallbacks',0):
                raise RuntimeError('Presentation buffer watchdog fell back; sample is not a valid buffered comparison')
            if args.experiment in ['xr-redraw','production','baseline','buffer','handoff','owned-handoff','display-paced','middle-paced','notification-paced','feature-paced','xr-phase'] and not native.get('native_xr',{}).get('available'):
                raise RuntimeError('Native XR trace unavailable; refusing a render-boundary-only comparison')
            if native.get('trace_dropped',0):
                raise RuntimeError('Native trace overflowed; shorten the capture before comparing timing')
            start=summary['metadata'].get('measurement_started_unix_us',json.loads((args.out/name/'start.json').read_text())['host_request_started_unix_us'])/1e6
            elapsed = summary['seconds']
            log_text=(args.out/'quest-runtime.log').read_text(errors='replace')
            result = {'name': name, 'source_before': before, 'source_after': after,
                      'source_counter_advanced': after[0] > before[0],
                      'codec_fps': native.get('codec_output_rate_hz') or native['codec_output_pts']/elapsed,
                      'codec_count_over_app_window_fps':native['codec_output_pts']/elapsed,
                      'render_samples': native['render_boundary_samples'],
                      'render_repeats': native['render_boundary_same_pts'],
                      'quest_runtime':quest_runtime_timing(log_text,start,start+elapsed),
                      'render_cost':native_render_cost(log_text,start,start+elapsed),
                      'native_timing': native}
            if args.experiment in ['owned-handoff','display-paced','middle-paced','notification-paced','feature-paced','xr-phase']:
                from analyze_direct_handoff import analyze as analyze_handoff
                capture=json.loads((args.out/name/'capture.json').read_text())
                result['handoff']=analyze_handoff(capture['native_trace']['rows'])
                if mode in OWNED_MODES and (result['handoff']['copies_not_using_latest_latched_identity'] or result['handoff']['intermediate_latched_images_overwritten_between_copies']):
                    raise RuntimeError('Exclusive XR ownership did not hold in the native trace')
            if native.get('native_xr',{}).get('available'):
                result['xr_layer_samples']=native['native_xr']['layer_samples']
                result['xr_layer_repeats']=native['native_xr']['layer_same_pts']
            report['runs'].append(result)
            print(json.dumps({k:v for k,v in result.items() if k != 'native_timing'}), flush=True)
        report['ok'] = all(r['source_counter_advanced'] and r['codec_fps'] >= .97*args.fps for r in report['runs'])
        report['caution'] = 'Render boundaries are not physical display scanout. Full-rate comparisons require codec FPS >= 97% of requested FPS.'
    finally:
        awake_stop.set()
        if awake_thread:awake_thread.join(timeout=6)
        if telemetry:
            telemetry.terminate()
            try:telemetry.wait(timeout=5)
            except subprocess.TimeoutExpired:telemetry.kill();telemetry.wait(timeout=5)
        if telemetry_file:telemetry_file.close()
        actions = [lambda:evaluate('stream_manager.set("_meteor_bypass",'+str(bool(saved_bypass)).lower()+')'),lambda: evaluate('stream_backend.set_frame_paced_gles('+str(bool(saved[2])).lower()+')'),
                   lambda: evaluate('disconnect_stream()'),
                   lambda: evaluate(f'settings_controller.set_stream_fps({int(saved[0])})')]
        if args.experiment=='render-cap':actions.append(lambda:bridge({'cmd':'pacing_render_cap','fps':int(saved[3])}))
        if args.experiment in ['xr-redraw','production','ai-load','ai-stage','baseline','buffer','handoff','owned-handoff','display-paced','middle-paced','notification-paced','feature-paced','xr-phase']:actions.append(lambda:bridge({'cmd':'pacing_xr_redraw','reset':True} if saved[3]==-1 else {'cmd':'pacing_xr_redraw','enabled':bool(saved[3])}))
        if saved[1] != 0:
            def restore_depth():
                current = evaluate('settings.host.ai_3d_speed')
                if current == 0:
                    evaluate('settings_controller.toggle_ai_3d_enabled()')
                evaluate(f'settings_controller.set_ai_3d_mode({int(saved[1])})')
            actions.append(restore_depth)
        if args.experiment=='ai-stage':actions.append(lambda:evaluate(f'settings_controller.set_ai_3d_process_debug({int(saved[4])})'))
        if saved_sbs is not None:
            actions.append(lambda:evaluate('settings.host.set("sbs_mode",'+str(saved_sbs)+')'))
            actions.append(lambda:evaluate('settings_controller.apply_stereo()'))
        if source_pid:
            actions.append(lambda: ps(f'$p=Get-Process -Id {source_pid} -ErrorAction SilentlyContinue; '
                                     'if($p -and $p.Path -ieq (Resolve-Path "meteor/target/windows-frame-pattern.exe").Path)'
                                     '{Stop-Process -Id $p.Id}'))
        for action in actions:
            try:
                action()
            except Exception as error:
                report['cleanup_errors'].append(str(error))
        if awake_thread and not args.leave_awake:
            for command in [['shell','am','broadcast','-a','com.oculus.vrpowermanager.automation_disable'],
                            ['shell','setprop','debug.oculus.guardian_pause','1']]:
                try:subprocess.run([adb]+command,stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL,check=True,timeout=10)
                except (subprocess.SubprocessError,OSError) as error:report['cleanup_errors'].append(str(error))
        (args.out/'summary.json').write_text(json.dumps(report, indent=2))
    if not report['ok'] or report['cleanup_errors']:
        raise SystemExit(1)


if __name__ == '__main__':
    main()
