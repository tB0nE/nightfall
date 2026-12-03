# Prepare/restore a private, reversible single-target HDR streaming trial.
param([ValidateSet('Prepare','Restore')][string]$Action='Prepare', [switch]$KeepPatchedHost)
$ErrorActionPreference='Stop'
$repo=Split-Path $PSScriptRoot
$installed=Join-Path $env:LOCALAPPDATA 'Programs\Nightfall Meteor'
$meteor=Join-Path $installed 'nightfall-meteor.exe'
$hostExe=Join-Path $installed 'runtime\host\sunshine.exe'
$config=Join-Path $installed 'runtime\host\config\sunshine.conf'
$tool=Join-Path $repo 'meteor\target\windows-runtime-probe\Release\meteor-display-inventory.exe'
$out=Join-Path $repo 'meteor\target\windows-single-hdr-trial'
$statePath=Join-Path $out 'state.json'
function Stop-OwnedMeteor {
    $items=@(Get-Process nightfall-meteor -ErrorAction SilentlyContinue)
    if(!$items.Count){return}
    if($items.Count -ne 1 -or $items[0].Path -ine $meteor){throw 'Unexpected Meteor process; preserved it'}
    $owned=$items[0]
    try { & (Join-Path $PSScriptRoot 'stop_windows_meteor.ps1') -ExpectedProcessId $owned.Id | Out-Null }
    catch {
        # The development host can hang while draining. Revalidate ownership.
        $remaining=Get-Process -Id $owned.Id -ErrorAction SilentlyContinue
        if($remaining){
            if($remaining.Path -ine $meteor -or $remaining.StartTime -ne $owned.StartTime){throw 'Process identity changed'}
            Stop-Process -Id $remaining.Id -Force
        }
    }
    $children=@(Get-CimInstance Win32_Process -Filter "name='sunshine.exe'" | Where-Object {$_.ExecutablePath -ieq $hostExe})
    foreach($child in $children){Stop-Process -Id $child.ProcessId -Force}
}
function Restore-Trial {
    $state=Get-Content -Raw $statePath|ConvertFrom-Json
    Stop-OwnedMeteor
    Copy-Item (Join-Path $out 'sunshine.conf.private') $config -Force
    if(!$KeepPatchedHost){Copy-Item (Join-Path $out 'sunshine.exe.original') $hostExe -Force}
    if($state.secondary){
        $inventory=& $tool|ConvertFrom-Json
        $target=@($inventory|Where-Object {$_.name -eq $state.secondary -and $_.active})
        if(!$target.Count){
            $probe=Join-Path $installed 'runtime\host\drivers\sunshine\virtualdisplay_probe.exe'
            & $probe --apply-extended-topology|Out-Null
            if($LASTEXITCODE){throw 'Could not reattach target for HDR restoration'}
            Start-Sleep -Seconds 2
        }
        $hdr=if($state.hdr_before){'on'}else{'off'}
        & $tool --set-hdr $state.secondary $hdr | Out-Null
        if($LASTEXITCODE){throw 'Could not restore target HDR'}
    }
    & $tool --restore-topology (Join-Path $out 'topology.bin') | Out-Null
    if($LASTEXITCODE){throw 'Could not restore topology'}
    $state.restored=$true
    $state|ConvertTo-Json|Set-Content -Encoding UTF8 $statePath
    Start-Process $meteor | Out-Null
    @{ok=$true;restored=$true}|ConvertTo-Json
}
if($Action -eq 'Restore'){Restore-Trial;exit}
if(Test-Path $statePath){
    $previous=Get-Content -Raw $statePath|ConvertFrom-Json
    if(!$previous.restored){throw 'A trial is already active; restore it first'}
}
New-Item -ItemType Directory -Force $out|Out-Null
& $tool --save-topology (Join-Path $out 'topology.bin')|Out-Null
if($LASTEXITCODE){throw 'Could not save topology'}
Copy-Item $config (Join-Path $out 'sunshine.conf.private') -Force
Copy-Item $hostExe (Join-Path $out 'sunshine.exe.original') -Force
$state=@{restored=$false;secondary='';hdr_before=$false}
$state|ConvertTo-Json|Set-Content -Encoding UTF8 $statePath
try {
    Stop-OwnedMeteor
    $probe=Join-Path $installed 'runtime\host\drivers\sunshine\virtualdisplay_probe.exe'
    & $probe --apply-extended-topology|Out-Null
    if($LASTEXITCODE){throw 'Could not extend displays'}
    Start-Sleep -Seconds 2
    $items=& $tool|ConvertFrom-Json
    $secondary=@($items|Where-Object {$_.active -and !$_.os_primary -and $_.adapter -eq 'Sunshine Virtual Display Driver'})
    if($secondary.Count -ne 1){throw 'Expected one persistent secondary output'}
    $secondary=$secondary[0]
    if($null -eq $secondary.hdr_enabled -or !$secondary.hdr_supported){throw 'Target HDR unavailable'}
    $state.secondary=$secondary.name;$state.hdr_before=$secondary.hdr_enabled
    $state|ConvertTo-Json|Set-Content -Encoding UTF8 $statePath
    & $tool --set-hdr $secondary.name on|Out-Null
    if($LASTEXITCODE){throw 'Could not enable target HDR'}
    $text=[IO.File]::ReadAllText($config)
    foreach($entry in @(@('output_name',$secondary.name),@('virtual_display_mode','disabled'))){
        $pattern='(?m)^\s*'+$entry[0]+'\s*=.*$'
        $line=$entry[0]+' = '+$entry[1]
        if([regex]::IsMatch($text,$pattern)){$text=[regex]::Replace($text,$pattern,[System.Text.RegularExpressions.MatchEvaluator]{param($m) $line})}
        else {$text+="`n$line`n"}
    }
    [IO.File]::WriteAllText($config,$text,[Text.UTF8Encoding]::new($false))
    Copy-Item (Join-Path $repo 'meteor\target\windows-vibepollo-src\build-multi\sunshine.exe') $hostExe -Force
    Start-Process $meteor|Out-Null
    @{ok=$true;secondary=$secondary.name;hdr=$true;restored=$false}|ConvertTo-Json
} catch {
    $failure=$_.Exception.Message
    Restore-Trial
    throw $failure
}
