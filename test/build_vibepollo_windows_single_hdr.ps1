param([string]$Source='', [string]$Build='')
$ErrorActionPreference='Stop'
$repo=Split-Path $PSScriptRoot
if(!$Source){$Source=Join-Path $repo 'meteor\target\windows-vibepollo-src'}
if(!$Build){$Build=Join-Path $Source 'build-multi'}
foreach($name in @('vibepollo_windows_single_monitor_hdr.patch','vibepollo_failed_start_cleanup.patch')) {
    $patch=Join-Path $PSScriptRoot $name
    & git -C $Source apply --reverse --check $patch 2>$null
    if($LASTEXITCODE){
        & git -C $Source apply --check $patch
        if($LASTEXITCODE){throw "Host source does not match $name"}
        & git -C $Source apply $patch
        if($LASTEXITCODE){throw "Could not apply $name"}
    }
}
$env:PATH="C:\msys64\ucrt64\bin;$env:PATH"
& cmake --build $Build --target sunshine --parallel 4
if($LASTEXITCODE){throw 'Windows host build failed'}
