param([int]$BasePort=49989,[string]$Request='"depth"',[string]$RequestFile='')
# Same-user local control pipe used by Meteor's own depth/settings windows.
$ErrorActionPreference='Stop'
[Console]::OutputEncoding=[Text.UTF8Encoding]::new($false)
if($RequestFile){$Request=[IO.File]::ReadAllText($RequestFile)}
if($Request.Length -gt 65535){throw 'Control request exceeds the protocol limit'}
[void]($Request | ConvertFrom-Json)
$pipe=[IO.Pipes.NamedPipeClientStream]::new('.',"nightfall-meteor-$BasePort",[IO.Pipes.PipeDirection]::InOut,[IO.Pipes.PipeOptions]::Asynchronous)
try {
    $pipe.Connect(5000)
    $bytes=[Text.Encoding]::UTF8.GetBytes($Request+"`n")
    $pipe.Write($bytes,0,$bytes.Length)
    $pipe.Flush()
    $reader=[IO.StreamReader]::new($pipe)
    $pending=$reader.ReadLineAsync()
    if(-not $pending.Wait(10000)){throw 'Meteor control reply timed out'}
    $reply=$pending.GetAwaiter().GetResult()
    if(-not $reply){throw 'Meteor control closed without a reply'}
    $parsed=$reply | ConvertFrom-Json
    if($parsed.PSObject.Properties.Name -contains 'error'){throw $parsed.error}
    $reply
} finally {$pipe.Dispose()}
