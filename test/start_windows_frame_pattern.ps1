param([int]$Seconds=90,[string]$Heartbeat='')
$ErrorActionPreference='Stop'
$repo=Split-Path $PSScriptRoot
$exe=Join-Path $repo 'meteor\target\windows-frame-pattern.exe'
$source=Join-Path $PSScriptRoot 'windows_frame_pattern.cs'
if(-not (Test-Path $exe) -or (Get-Item $exe).LastWriteTime -lt (Get-Item $source).LastWriteTime){
    if(Test-Path $exe){Remove-Item -LiteralPath $exe}
    Add-Type -Path $source -ReferencedAssemblies System.Windows.Forms,System.Drawing -OutputAssembly $exe -OutputType WindowsApplication
}
$arguments=@("$Seconds")
if($Heartbeat){$arguments+=('"'+$Heartbeat+'"')}
$p=Start-Process $exe -ArgumentList $arguments -PassThru
@{pid=$p.Id;seconds=$Seconds;x=64;y=64;block=48;measurement='desktop counter drawing cadence follows DWM; not a guaranteed source FPS'} | ConvertTo-Json -Compress
