# Reversible display-API test, not an HDR streaming/visual acceptance test.
param([int]$BridgePort=0)
$ErrorActionPreference='Stop'
$repo=Split-Path $PSScriptRoot
$tool=Join-Path $repo 'meteor\target\windows-runtime-probe\Release\meteor-display-inventory.exe'
$out=Join-Path $repo 'meteor\target\windows-monitor-test'
New-Item -ItemType Directory -Force $out | Out-Null
$backup=Join-Path $out 'mixed-hdr-original-topology.bin'
& $tool --save-topology $backup
if($LASTEXITCODE){throw 'Could not save original topology'}
$secondary=$null
$hdrWasEnabled=$false
$summary=@{ok=$false;streaming_test=$false;restored=$false}
try {
    $probe=Join-Path $env:LOCALAPPDATA 'Programs\Nightfall Meteor\runtime\host\drivers\sunshine\virtualdisplay_probe.exe'
    & $probe --apply-extended-topology | Out-Null
    if($LASTEXITCODE){throw 'Extend failed'}
    for($attempt=0;$attempt -lt 12;$attempt++){
        $items=(& $tool | ConvertFrom-Json)
        $candidates=@($items | Where-Object {$_.active -and -not $_.os_primary -and $_.adapter -eq 'Sunshine Virtual Display Driver'})
        if($candidates.Count -eq 1){break}
        Start-Sleep -Milliseconds 250
    }
    if($candidates.Count -ne 1){
        $summary.active_outputs=@($items | Where-Object {$_.active} | Select-Object name,adapter,os_primary)
        throw "Expected one active secondary Sunshine virtual display; found $($candidates.Count)"
    }
    $secondary=$candidates[0]
    if($null -eq $secondary.hdr_enabled -or -not $secondary.hdr_supported){throw 'Secondary HDR state unavailable or unsupported'}
    $hdrWasEnabled=[bool]$secondary.hdr_enabled
    & $tool --set-hdr $secondary.name on
    if($LASTEXITCODE){throw 'Could not enable secondary HDR'}
    Start-Sleep -Seconds 1
    $json=& $tool
    $json | Set-Content -Encoding UTF8 (Join-Path $out 'mixed-hdr-inventory.json')
    $items=($json | ConvertFrom-Json)
    $primary=@($items | Where-Object {$_.active -and $_.os_primary})[0]
    $second=@($items | Where-Object {$_.active -and $_.name -eq $secondary.name})[0]
    if(-not $second.hdr_enabled -or $primary.hdr_enabled){throw 'Did not obtain HDR secondary plus SDR primary'}
    $summary.primary=$primary.name;$summary.secondary=$second.name
    $summary.primary_hdr=$primary.hdr_enabled;$summary.secondary_hdr=$second.hdr_enabled
    if($BridgePort){
        $bridge=Join-Path $PSScriptRoot 'windows_nf_bridge.ps1'
        $requests=@{
            default=@{cmd='monitor_manifest'}
            secondary=@{cmd='monitor_manifest';query=('outputs='+[Uri]::EscapeDataString($secondary.name))}
        }
        foreach($name in $requests.Keys){
            $reply=& $bridge -Port $BridgePort -Request ($requests[$name]|ConvertTo-Json -Compress)
            if(-not $reply){throw "No bridge response for $name manifest"}
            $parsed=$reply|ConvertFrom-Json
            $parsed|ConvertTo-Json -Depth 20|Set-Content -Encoding UTF8 (Join-Path $out "mixed-hdr-manifest-$name.json")
            if(-not $parsed.ok){throw "Host manifest query failed: $name"}
        }
        $summary.manifests_queried=$true
    }
    $summary.ok=$true
} catch {$summary.error=$_.Exception.Message} finally {
    if($secondary){
        $setting=if($hdrWasEnabled){'on'}else{'off'}
        & $tool --set-hdr $secondary.name $setting
        if($LASTEXITCODE){$summary.hdr_restore_error=$LASTEXITCODE}
    }
    & $tool --restore-topology $backup
    $summary.restored=$LASTEXITCODE -eq 0 -and -not $summary.ContainsKey('hdr_restore_error')
    $summary | ConvertTo-Json -Depth 5 | Set-Content -Encoding UTF8 (Join-Path $out 'mixed-hdr-summary.json')
}
$summary | ConvertTo-Json -Depth 5
if(-not $summary.ok -or -not $summary.restored){exit 1}
