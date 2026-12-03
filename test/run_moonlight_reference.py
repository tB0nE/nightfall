#!/usr/bin/env python3
"""Bounded MoonlightXR/Nightfall comparison; preserve data, settings and host config."""
import argparse
import json
from pathlib import Path
import re
import shlex
import subprocess
import threading
import time
import xml.etree.ElementTree as ET

ROOT=Path(__file__).resolve().parents[1]
ADB=str(ROOT/'meteor/target/windows-platform-tools/platform-tools/adb.exe')
REMOTE='/sdcard/Android/data/com.gilleece.moonlightxr/files'
NF='app.nightfall.quest'; ML='com.gilleece.moonlightxr'


def active_probe_log(log_text, tag):
    """A preserved process keeps previous sessions in logcat's backlog."""
    marker='PACING_PROBE_CONFIG tag='+tag+' '
    start=log_text.rfind(marker)
    return log_text[start:] if start>=0 else ''


def windows(path):return subprocess.check_output(['wslpath','-w',str(path)],text=True).strip()

def command(args,timeout=45,check=True):
    p=subprocess.run(args,capture_output=True,text=True,timeout=timeout)
    if check and p.returncode:raise RuntimeError(p.stderr or p.stdout or str(args))
    return p.stdout.strip().lstrip('\ufeff')

def adb(*args,check=True):return command([ADB,*args],check=check)

def psfile(path,*args,timeout=60):return command(['powershell.exe','-NoProfile','-File',windows(path),*args],timeout=timeout)


def main():
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--out',required=True,type=Path)
    parser.add_argument('--preserve-reference',action='store_true',help='Use an already-open Moonlight PC list without a cold start')
    parser.add_argument('--physical-host',action='store_true',help='Use reversible physical DISPLAY1 fixture even for reference-only runs')
    parser.add_argument('--restore-meteor-pins-from',type=Path,help='Restore previously backed-up public pins after this run')
    parser.add_argument('--temporary-verified-meteor-key',help='Test-only pin for the locally verified managed host; original trust file is restored')
    parser.add_argument('--routes',help='Optional comma-separated route per condition')
    parser.add_argument('--route',choices=['direct','proxy'],default='direct')
    parser.add_argument('--reference-only',action='store_true',help='Collect Moonlight only without touching Nightfall or host configuration')
    parser.add_argument('--port',type=int,default=63518)
    parser.add_argument('--host-uuid',help='Use the verified GameStream UUID instead of resolving a saved display name')
    parser.add_argument('--desktop-id',type=int,help='Use a verified Desktop app ID instead of the shortcut app-list cache')
    parser.add_argument('--manual-launch',action='store_true',help='Wait up to two minutes for the user to start Desktop from the visible PC list')
    parser.add_argument('--fps',type=int,choices=[72,120],default=120)
    parser.add_argument('--seconds',type=int,default=180)
    parser.add_argument('--sequence',default='moonlight-balanced,nightfall-default,moonlight-latency,moonlight-balanced,nightfall-default')
    parser.add_argument('--nightfall-experiment',choices=['baseline','owned-handoff','display-paced','middle-paced','notification-paced','feature-paced','xr-phase'],default='baseline')
    parser.add_argument('--keep-ai', action='store_true', help='Preserve the enabled AI profile for notification-driven release pacing')
    parser.add_argument('--hdr', action='store_true', help='Request genuine HDR; the host display must already have HDR enabled')
    args=parser.parse_args()
    if args.seconds<15 or args.seconds>180:parser.error('Use 15–180 seconds')
    sequence=args.sequence.split(',')
    if any(s not in ['moonlight-balanced','moonlight-latency','nightfall-default'] for s in sequence):parser.error('Unknown condition')
    if args.reference_only and any(c=='nightfall-default' for c in sequence):parser.error('Reference-only mode cannot include Nightfall')
    routes=args.routes.split(',') if args.routes else [args.route]*len(sequence)
    if len(routes)!=len(sequence) or any(r not in ['direct','proxy'] for r in routes):parser.error('One direct/proxy route is required per condition')
    args.out=args.out.resolve();args.out.mkdir(parents=True,exist_ok=True)
    report={'ok':False,'runs':[],'cleanup_errors':[],'sequence':sequence,'fps':args.fps}
    trust_backup=None
    trust_changed=False
    stop=threading.Event();source=None;fixture=False;saved=None;props_backup=None;props_present=False;config_touched=False
    def bridge(req):
        path=args.out/'request.json';path.write_text(json.dumps(req))
        reply=json.loads(psfile(ROOT/'test/windows_nf_bridge.ps1','-Port',str(args.port),'-RequestFile',windows(path),timeout=15))
        if not reply.get('ok'):raise RuntimeError(str(reply))
        return reply
    def evaluate(expr):return bridge({'cmd':'eval','expr':expr}).get('value')
    def disconnect_if_streaming():
        # Resume/discovery can briefly occupy the app thread. Retry this
        # read-only guard, never a stream mutation whose reply was lost.
        deadline=time.monotonic()+35
        while True:
            try:
                current=bridge({'cmd':'state'})['state']
                break
            except (RuntimeError,subprocess.TimeoutExpired):
                report['readiness_retries']=report.get('readiness_retries',0)+1
                if time.monotonic()>=deadline:raise
                time.sleep(1)
        if current['streaming']:
            evaluate('disconnect_stream()')

    def keep_awake():
        while not stop.is_set():
            try:
                adb('shell','setprop','debug.oculus.guardian_pause','0')
                adb('shell','am','broadcast','-a','com.oculus.vrpowermanager.prox_close')
                adb('shell','input','keyevent','KEYCODE_WAKEUP')
            except Exception:pass
            stop.wait(2)
    def launch_nf():
        adb('shell','am','broadcast','-a','com.oculus.vrpowermanager.prox_close')
        adb('shell','setprop','debug.oculus.guardian_pause','0')
        try:
            return bridge({'cmd':'state'})
        except Exception:
            pass
        adb('shell','am','start','--activity-reorder-to-front','-n',NF+'/com.godot.game.GodotAppLauncher')
        adb('forward','tcp:'+str(args.port),'tcp:47950')
        deadline=time.monotonic()+35
        while True:
            try:return bridge({'cmd':'state'})
            except Exception:
                if time.monotonic()>deadline:raise RuntimeError('Nightfall not active; clear the Quest tracking/system dialog')
                time.sleep(2)
    def pause(seconds,label):
        end=time.monotonic()+seconds
        while time.monotonic()<end:
            time.sleep(max(.01,min(10,end-time.monotonic())));print(label,round(max(0,end-time.monotonic())),flush=True)
    def stop_source():
        nonlocal source
        if source:
            script='$p=Get-Process -Id '+str(source)+' -ErrorAction SilentlyContinue; if($p -and $p.Path -ieq (Resolve-Path "meteor/target/windows-frame-pattern.exe").Path){Stop-Process -Id $p.Id}'
            command(['powershell.exe','-NoProfile','-Command',script]);source=None
    def ui():
        result=adb('shell','uiautomator','dump','--compressed','/sdcard/Download/pacing-reference-ui.xml')
        if 'dumped to' not in result:raise RuntimeError('Fresh Android UI dump unavailable: '+result)
        return ET.fromstring(adb('shell','cat','/sdcard/Download/pacing-reference-ui.xml'))
    def tap(node):
        coords=list(map(int,re.findall(r'\d+',node.get('bounds',''))))
        if len(coords)!=4:raise RuntimeError('Invalid UI target bounds')
        adb('shell','input','tap',str((coords[0]+coords[2])//2),str((coords[1]+coords[3])//2))
    def start_ml():
        adb('shell','am','broadcast','-a','com.oculus.vrpowermanager.prox_close')
        adb('shell','setprop','debug.oculus.guardian_pause','0')
        # Upstream exported shortcut resolves the paired PC and cached Desktop
        # by name. No coordinate/UI timing assumptions or private data access.
        # Waiting for resumed activity here can hang behind Quest Guardian.
        # Launch first, inspect foreground, then validate real decoder startup.
        print('Moonlight PC-list launch: '+adb('shell','am','start','-n',ML+'/com.limelight.PcView'),flush=True)
        time.sleep(2)
        # Quest's multi-display window dump may omit mCurrentFocus entirely;
        # the activity dump includes the active immersive task's focus.
        focus=adb('shell','dumpsys','activity','activities')
        if any('mCurrentFocus=Window' in line and 'com.oculus.guardian' in line for line in focus.splitlines()):
            # Only dismiss the explicit temporary lost-tracking prompt; never
            # alter boundary configuration or enter travel mode.
            tree=ui()
            button=next((n for n in tree.iter('node') if n.get('text')=='Continue without tracking'),None)
            if button is None:raise RuntimeError('Quest tracking prompt requires user attention')
            tap(button);time.sleep(2)
            adb('shell','am','start','-n',ML+'/com.limelight.PcView')
        time.sleep(5) # Let discovery refresh the paired host after adapter changes.
        launch=['am','start','-W','-n',ML+'/com.limelight.ShortcutTrampoline',
                '--es','UUID' if args.host_uuid else 'Name',args.host_uuid or 'TBONES-LAIR (Nightfall)',
                '--es','AppName','Desktop']
        if args.desktop_id is not None:
            launch.extend(['--es','AppId',str(args.desktop_id)])
        launch_reply=adb('shell',*launch) if args.host_uuid else adb('shell',shlex.join(launch))
        print('Moonlight shortcut launch: '+launch_reply,flush=True)
        time.sleep(3)
    def heartbeat(path):
        values=list(map(int,path.read_text().split(',')))
        if time.time()-path.stat().st_mtime>3:raise RuntimeError('Animated source stopped')
        return values
    thread=threading.Thread(target=keep_awake,daemon=True)
    try:
        if args.restore_meteor_pins_from:
            trust_backup=args.restore_meteor_pins_from.read_text()
            trust_changed=True
        adb('shell','am','broadcast','-a','com.oculus.vrpowermanager.prox_close')
        adb('shell','input','keyevent','KEYCODE_WAKEUP');adb('shell','setprop','debug.oculus.guardian_pause','0');thread.start()
        if not args.reference_only:
            launch_nf()
            saved=evaluate('[settings.codec_preference,settings.h264_high_bitrate,settings.hdr_enabled,settings.usb_link_enabled,settings.host.bitrate_mbps,settings.host.bitrate_idx,settings.host.codec_bitrates,settings.host.resolution_idx,settings.host.default_resolution_selected,settings.host.virtual_display_count,settings.host.virtual_only,settings.balanced_pacing,settings.host.sbs_mode,settings.host.sbs_last_mode]')
            (args.out/'original-nf-extra-settings.json').write_text(json.dumps(saved,indent=2))
            if args.temporary_verified_meteor_key:
                info=json.loads(command(['powershell.exe','-NoProfile','-Command',
                    '(Invoke-RestMethod -Uri http://127.0.0.1:49900/meteor -TimeoutSec 3) | ConvertTo-Json -Depth 12 -Compress']))
                if info.get('key')!=args.temporary_verified_meteor_key or info.get('service')!='nightfall-meteor' or info.get('sunshine',{}).get('https')!=49984:
                    raise RuntimeError('Local managed Meteor identity does not match the verified test key')
                # Obtain a fresh ConfigFile through the existing XR discovery
                # object; no private pairing material is read or changed.
                if evaluate('welcome_screen.get_xr_control().current_config()') is not None:
                    raise RuntimeError('Existing XR configuration must be preserved; cannot use fresh test config adapter')
                evaluate('welcome_screen.get_xr_control().set_discovered_host("10.0.0.13",'+json.dumps(info)+')')
                evaluate('set_meta("pacing_trust_config",welcome_screen.get_xr_control().current_config())')
                evaluate('welcome_screen.get_xr_control().set_discovered_host("",{})')
                evaluate('get_meta("pacing_trust_config").clear()')
                if evaluate('get_meta("pacing_trust_config").load("user://meteor_keys.cfg")')!=0:
                    raise RuntimeError('Cannot back up the existing Meteor trust file')
                if evaluate('get_meta("pacing_trust_config").get_sections()')!=['keys']:
                    raise RuntimeError('Unexpected trust-file sections; no pin update made')
                trust_backup=evaluate('get_meta("pacing_trust_config").encode_to_text()')
                (args.out/'original-meteor-public-pins.cfg').write_text(trust_backup)
                evaluate('get_meta("pacing_trust_config").save("user://meteor_keys.pacing-backup.cfg")')
                hosts=evaluate('stream_backend.get_hosts()')
                host_id=evaluate('current_host_id')
                host=next(h for h in hosts if h['id']==host_id)
                key_ids={host.get('server_unique_id') or '10.0.0.13','10.0.0.13'}
                trust_changed=True
                for key_id in key_ids:
                    evaluate('get_meta("pacing_trust_config").set_value("keys",'+json.dumps(key_id)+','+json.dumps(info['key'])+')')
                if evaluate('get_meta("pacing_trust_config").save("user://meteor_keys.cfg")')!=0:
                    raise RuntimeError('Temporary verified pin could not be saved')
                print('Applied temporary verified Windows Meteor public-key pin; original backed up',flush=True)

        props_present=adb('shell','test','-f',REMOTE+'/pacing.properties',check=False)=='' and command([ADB,'shell','ls',REMOTE+'/pacing.properties'],check=False).endswith('pacing.properties')
        if props_present:
            props_backup=adb('shell','cat',REMOTE+'/pacing.properties')
            (args.out/'original-moonlight-pacing.properties').write_text(props_backup)
        if not args.reference_only:
            disconnect_if_streaming()
        if not args.reference_only or args.physical_host:
            print('Preparing identical physical capture source',flush=True)
            psfile(ROOT/'test/windows_physical_pacing_fixture.ps1','-Action','Prepare');fixture=True
        if not args.preserve_reference:adb('shell','am','force-stop',ML)
        for index,condition in enumerate(sequence,1):
            route=routes[index-1]
            print('Starting '+str(index)+' '+condition+' route='+route,flush=True)
            run=args.out/(str(index)+'-'+condition);run.mkdir()
            if condition=='nightfall-default':
                launch_nf();disconnect_if_streaming()
                # Scope these extra settings around the existing baseline runner,
                # which independently restores FPS, AI depth, latch and redraw.
                evaluate('settings_controller._set_codec_without_restart(1)')
                evaluate('settings.set("hdr_enabled",'+str(args.hdr).lower()+')');evaluate('settings.set("usb_link_enabled", false)')
                evaluate('settings.host.set("bitrate_mbps",40)');evaluate('settings.host.set("bitrate_idx",-1)')
                evaluate('settings.host.set("resolution_idx",resolutions.find(Vector2i(2560,1440)))')
                evaluate('settings.host.set("default_resolution_selected",true)')
                evaluate('settings.host.set("virtual_display_count",0)')
                evaluate('settings.host.set("virtual_only",false)')
                evaluate('set("host_resolution",compute_requested_resolution())')
                segment_limit=45 if args.nightfall_experiment in ['display-paced','middle-paced','notification-paced','feature-paced','xr-phase'] else 60
                segments=(args.seconds+segment_limit-1)//segment_limit;seconds=args.seconds//segments
                log=(run/'runner.log').open('w')
                with log:
                    inner_command=['/usr/bin/python3',str(ROOT/'test/run_windows_pacing_comparison.py'),'--port',str(args.port),'--seconds',str(seconds),'--fps',str(args.fps),'--segments',str(segments),'--experiment',args.nightfall_experiment,'--route',route,'--leave-awake','--out',str(run/'captures')]
                    if args.keep_ai:inner_command.append('--keep-depth')
                    if args.hdr:inner_command.append('--require-hdr')
                    p=subprocess.Popen(inner_command,stdout=log,stderr=subprocess.STDOUT)
                    deadline=time.monotonic()+args.seconds*(3 if args.nightfall_experiment=='middle-paced' else 2 if args.nightfall_experiment in ['owned-handoff','display-paced','notification-paced','feature-paced','xr-phase'] else 1)+300
                    while p.poll() is None:
                        if time.monotonic()>deadline:p.terminate();raise RuntimeError('Nightfall baseline exceeded bounded deadline')
                        print('Nightfall baseline sampling/checks in progress',flush=True);time.sleep(10)
                summary=json.loads((run/'captures/summary.json').read_text());report['runs'].append({'condition':condition,'route':route,'path':str(run),'summary_ok':summary['ok']})
                if p.returncode or not summary['ok'] or summary['cleanup_errors']:raise RuntimeError('Nightfall baseline invalid; see runner summary')
                # The inner runner restores normal proximity in its finally;
                # wake before querying the now-disconnected app's preferences.
                launch_nf()
                context=evaluate('[[host_resolution.x,host_resolution.y],settings_controller.desktop_manual_bitrate(),settings.codec_preference,settings.hdr_enabled,settings.usb_link_enabled]')
                (run/'effective-extra-settings.json').write_text(json.dumps(context))
                if context[0]!=[2560,1440] or context[1:]!=[40,1,args.hdr,False]:raise RuntimeError('Nightfall stream settings differ from reference')
                disconnect_if_streaming()
            else:
                tag=re.sub(r'[^A-Za-z0-9_-]','_',args.out.name)[:20]+'-'+str(index)+'-'+condition+'-'+str(args.fps)
                props=run/'pacing.properties'
                props.write_text('tag='+tag+'\nfps='+str(args.fps)+'\nhost=10.0.0.13\nroute='+args.route+'\nframe_pacing='+condition.split('-')[1]+'\nwarmup=20\nseconds='+str(args.seconds)+'\nrecord=true\n')
                adb('shell','mkdir','-p',REMOTE)
                adb('shell','rm','-f',REMOTE+'/'+tag+'.done',REMOTE+'/'+tag+'.csv')
                adb('push',windows(props),REMOTE+'/pacing.properties');config_touched=True
                hb=run/'source-heartbeat.txt'
                source_data=json.loads(psfile(ROOT/'test/start_windows_frame_pattern.ps1','-Seconds',str(args.seconds+180),'-Heartbeat',windows(hb)));source=source_data['pid']
                time.sleep(1);before=heartbeat(hb)
                if args.manual_launch:
                    print('Manual Desktop launch ready: '+tag,flush=True)
                else:
                    start_ml()
                pid=adb('shell','pidof',ML)
                telemetry_file=(run/'quest-runtime.log').open('w')
                telemetry=subprocess.Popen([ADB,'logcat','--pid='+pid,'-v','epoch'],stdout=telemetry_file,stderr=subprocess.STDOUT)
                try:
                    startup_deadline=time.monotonic()+(120 if args.manual_launch else 30)
                    deadline=startup_deadline+args.seconds+30
                    checked_start=False
                    while time.monotonic()<deadline:
                        if (args.out/'abort').exists():raise RuntimeError('Capture aborted by source-validation check')
                        if subprocess.run([ADB,'shell','test','-f',REMOTE+'/'+tag+'.done'],capture_output=True,timeout=10).returncode==0:
                            break
                        time.sleep(10)
                        log_text=(run/'quest-runtime.log').read_text(errors='replace')
                        session_log=active_probe_log(log_text,tag)
                        if not checked_start:
                            if session_log and 'Output format changed' in session_log:
                                checked_start=True
                                print('Verified active probe and decoder startup: '+tag,flush=True)
                            elif time.monotonic()>startup_deadline:
                                raise RuntimeError('Reference stream/probe did not start; see runtime log')
                        if checked_start and ('Control stream connection failed' in session_log or 'PACING_PROBE_CONFIG_FAILED' in session_log):
                            raise RuntimeError('Reference stream interrupted; discard this capture')
                        print('MoonlightXR capture remaining at most '+str(round(deadline-time.monotonic())),flush=True)
                    else:raise RuntimeError('Reference trace did not complete before bounded deadline')
                    for ext in ['done','csv']:
                        adb('pull',REMOTE+'/'+tag+'.'+ext,windows(run/(tag+'.'+ext)))
                    after=heartbeat(hb)
                    (run/'source.json').write_text(json.dumps({'before':before,'after':after,'source':source_data},indent=2))
                    if after[0]<=before[0]:raise RuntimeError('Source counter did not advance')
                finally:
                    telemetry.terminate();telemetry.wait(timeout=10);telemetry_file.close()
                    if args.preserve_reference:
                        # Upstream quit shortcut finishes Game normally and
                        # retains the PC-list process for the next condition.
                        adb('shell','input','keycombination','KEYCODE_CTRL_LEFT','KEYCODE_ALT_LEFT','KEYCODE_SHIFT_LEFT','KEYCODE_Q')
                        time.sleep(2)
                        adb('shell','am','start','-n',ML+'/com.limelight.PcView')
                    else:adb('shell','am','force-stop',ML)
                    stop_source()
                from compare_client_pacing import extract
                measurement,_=extract(run/(tag+'.csv'))
                (run/'measurement-summary.json').write_text(json.dumps(measurement,indent=2))
                report['runs'].append({'condition':condition,'path':str(run),'trace':str(run/(tag+'.csv')),
                                      'trace_valid':measurement['valid'],'matched_rates_verified':measurement['matched_rates_verified'],
                                      'codec_hz':measurement['codec_hz']})
                if not measurement['valid'] or not measurement['matched_rates_verified']:
                    raise RuntimeError('Reference is not a valid matched-rate capture: codec '+str(measurement['codec_hz'])+' Hz')
            (args.out/'summary.json').write_text(json.dumps(report,indent=2))
            pause(15,'Waiting for host session teardown')
        report['ok']=True
    finally:
        stop_source()
        if config_touched:
            try:
                if props_present:
                    backup=args.out/'original-moonlight-pacing.properties';adb('push',windows(backup),REMOTE+'/pacing.properties')
                else:adb('shell','rm','-f',REMOTE+'/pacing.properties')
            except Exception as error:report['cleanup_errors'].append(str(error))
        if saved is not None:
            try:
                launch_nf();disconnect_if_streaming()
                targets=['settings.codec_preference','settings.h264_high_bitrate','settings.hdr_enabled','settings.usb_link_enabled','settings.host.bitrate_mbps','settings.host.bitrate_idx','settings.host.codec_bitrates','settings.host.resolution_idx','settings.host.default_resolution_selected','settings.host.virtual_display_count','settings.host.virtual_only','settings.balanced_pacing','settings.host.sbs_mode','settings.host.sbs_last_mode']
                for target,value in zip(targets,saved):
                    obj,key=target.rsplit('.',1)
                    evaluate(obj+'.set('+json.dumps(key)+','+json.dumps(value)+')')
                evaluate('set("host_resolution",compute_requested_resolution())')
                evaluate('state_manager.save_state()')
            except Exception as error:report['cleanup_errors'].append(str(error))
        if trust_changed:
            try:
                launch_nf()
                evaluate('get_meta("pacing_trust_config").clear()')
                if evaluate('get_meta("pacing_trust_config").parse('+json.dumps(trust_backup)+')')!=0:
                    raise RuntimeError('Cannot parse original public-key pins')
                if evaluate('get_meta("pacing_trust_config").save("user://meteor_keys.cfg")')!=0:
                    raise RuntimeError('Cannot restore original public-key pins')
                evaluate('welcome_screen.get_xr_control().set_discovered_host("",{})')
                evaluate('remove_meta("pacing_trust_config")')
                report['meteor_pins_restored']=True
            except Exception as error:report['cleanup_errors'].append(str(error))
        if fixture:
            try:psfile(ROOT/'test/windows_physical_pacing_fixture.ps1','-Action','Restore')
            except Exception as error:report['cleanup_errors'].append(str(error))
        stop.set();thread.join(timeout=6)
        for args2 in [('shell','am','broadcast','-a','com.oculus.vrpowermanager.automation_disable'),('shell','setprop','debug.oculus.guardian_pause','1')]:
            try:adb(*args2)
            except Exception as error:report['cleanup_errors'].append(str(error))
        (args.out/'summary.json').write_text(json.dumps(report,indent=2)+'\n')
    if not report['ok'] or report['cleanup_errors']:raise SystemExit(1)

if __name__=='__main__':main()
