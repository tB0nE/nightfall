param([ValidateSet('Prepare','Restore')][string]$Action='Prepare')
$ErrorActionPreference='Stop'
$repo=Split-Path $PSScriptRoot
$installed=Join-Path $env:LOCALAPPDATA 'Programs\Nightfall Meteor'
$meteor=Join-Path $installed 'nightfall-meteor.exe'
$hostExe=Join-Path $installed 'runtime\host\sunshine.exe'
$config=Join-Path $installed 'runtime\host\config\sunshine.conf'
$out=Join-Path $repo 'build\verify\windows-pacing-20261130\physical-host-fixture'
$backup=Join-Path $out 'sunshine.conf.private'
$statePath=Join-Path $out 'state.json'
function Stop-OwnedStack {
    $items=@(Get-Process nightfall-meteor -ErrorAction SilentlyContinue)
    if($items.Count -gt 1){throw 'Multiple Meteor processes; preserved them'}
    if($items.Count){
        $owned=$items[0]
        if($owned.Path -ine $meteor){throw 'Unexpected Meteor executable; preserved it'}
        try { & (Join-Path $PSScriptRoot 'stop_windows_meteor.ps1') -ExpectedProcessId $owned.Id | Out-Null }
        catch {
            $remaining=Get-Process -Id $owned.Id -ErrorAction SilentlyContinue
            if($remaining){
                if($remaining.Path -ine $meteor -or $remaining.StartTime -ne $owned.StartTime){throw 'Meteor process identity changed'}
                Stop-Process -Id $remaining.Id -Force
            }
        }
    }
    $children=@(Get-CimInstance Win32_Process -Filter "name='sunshine.exe'" | Where-Object {$_.ExecutablePath -ieq $hostExe})
    foreach($child in $children){
        # Supervisor teardown may finish between enumeration and this loop.
        $live=Get-Process -Id $child.ProcessId -ErrorAction SilentlyContinue
        if($live -and $live.Path -ieq $hostExe){Stop-Process -InputObject $live -Force -ErrorAction SilentlyContinue}
    }
}
if($Action -eq 'Restore'){
    $state=Get-Content -Raw $statePath|ConvertFrom-Json
    if($state.restored){@{ok=$true;already_restored=$true}|ConvertTo-Json;exit}
    Stop-OwnedStack
    Copy-Item $backup $config -Force
    $state.restored=$true
    $state|ConvertTo-Json|Set-Content -Encoding UTF8 $statePath
    Start-Process $meteor|Out-Null
    @{ok=$true;restored=$true}|ConvertTo-Json
    exit
}
if(Test-Path $statePath){
    $prior=Get-Content -Raw $statePath|ConvertFrom-Json
    if(!$prior.restored){throw 'Physical pacing fixture is already active; restore it first'}
}
New-Item -ItemType Directory -Force $out|Out-Null
Copy-Item $config $backup -Force
@{restored=$false}|ConvertTo-Json|Set-Content -Encoding UTF8 $statePath
try {
    Stop-OwnedStack
    $text=Get-Content -Raw $config
    foreach($entry in @(@('output_name','\\.\DISPLAY1'),@('virtual_display_mode','disabled'))){
        $pattern='(?m)^\s*'+$entry[0]+'\s*=.*$'
        $line=$entry[0]+' = '+$entry[1]
        if([regex]::IsMatch($text,$pattern)){$text=[regex]::Replace($text,$pattern,[Text.RegularExpressions.MatchEvaluator]{param($m) $line})}
        else {$text+="`n$line`n"}
    }
    [IO.File]::WriteAllText($config,$text,[Text.UTF8Encoding]::new($false))
    Start-Process $meteor|Out-Null
    @{ok=$true;physical='\\.\DISPLAY1';restored=$false}|ConvertTo-Json
} catch {
    Copy-Item $backup $config -Force
    @{restored=$true}|ConvertTo-Json|Set-Content -Encoding UTF8 $statePath
    if(!(Get-Process nightfall-meteor -ErrorAction SilentlyContinue)){Start-Process $meteor|Out-Null}
    throw
}
