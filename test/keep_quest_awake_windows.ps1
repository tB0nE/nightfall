param([string]$Serial='2G0YC1ZF8P08QN',[ValidateRange(10,1800)][int]$Seconds=600)
# Bounded desk-test helper. Stop this process and send automation_disable after use.
$adb=Join-Path (Split-Path $PSScriptRoot) 'meteor\target\windows-platform-tools\platform-tools\adb.exe'
$end=[DateTime]::UtcNow.AddSeconds($Seconds)
try {
    & $adb -s $Serial shell input keyevent KEYCODE_WAKEUP *> $null
    & $adb -s $Serial shell setprop debug.oculus.guardian_pause 0 *> $null
    while([DateTime]::UtcNow -lt $end){
        & $adb -s $Serial shell am broadcast -a com.oculus.vrpowermanager.prox_close *> $null
        Start-Sleep -Seconds 10
    }
} finally {
    & $adb -s $Serial shell am broadcast -a com.oculus.vrpowermanager.automation_disable *> $null
    & $adb -s $Serial shell setprop debug.oculus.guardian_pause 1 *> $null
}
