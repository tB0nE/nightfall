# Exercise only the actual profile-query function; never execute firewall changes.
$ErrorActionPreference='Stop'
$source=Join-Path (Split-Path $PSScriptRoot) 'meteor\tools\windows-release\Firewall-Meteor.ps1'
$tokens=$null;$errors=$null
$ast=[Management.Automation.Language.Parser]::ParseFile($source,[ref]$tokens,[ref]$errors)
if($errors.Count){throw 'Firewall script does not parse'}
$function=$ast.Find({param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'ActiveProfiles'},$true)
if(-not $function){throw 'Missing ActiveProfiles'}
Invoke-Expression $function.Extent.Text
function Get-NetConnectionProfile {param($ErrorAction) $script:profiles}
function Get-NetIPConfiguration {param([switch]$All,$ErrorAction) $script:interfaces}
function Profile($category,$v4='LocalNetwork',$v6='NoTraffic') {
    [pscustomobject]@{NetworkCategory=$category;IPv4Connectivity=$v4;IPv6Connectivity=$v6}
}
function Expect([string[]]$expected) {
    $actual=@(ActiveProfiles | Sort-Object)
    if(($actual -join ',') -ne (($expected | Sort-Object) -join ',')){throw "Expected $expected; got $actual"}
}
# Private Ethernet has a default route, Public USB only a local IPv6 address.
$script:interfaces=@([pscustomobject]@{IPv4DefaultGateway='10.0.0.1';NetProfile=[pscustomobject]@{NetworkCategory='Private'};NetAdapter=[pscustomobject]@{Status='Up'}})
$script:profiles=@((Profile 'Private'),(Profile 'Public' 'Disconnected' 'LocalNetwork'))
Expect @('Private','Public')
$script:profiles=@((Profile 'Public' 'Disconnected' 'LocalNetwork'))
Expect @('Public')
$script:profiles=@((Profile 'DomainAuthenticated'),(Profile 'Public'),(Profile 'Public'))
Expect @('Domain','Public')
$script:profiles=@((Profile 'Private'),(Profile 'Public' 'Disconnected' 'Disconnected'))
Expect @('Private')
# A profile query failure can fall back to connected IP interfaces, even
# without a gateway; disconnected adapters must not affect the diagnosis.
$script:profiles=@()
$script:interfaces=@(
    [pscustomobject]@{NetProfile=[pscustomobject]@{NetworkCategory='Public'};NetAdapter=[pscustomobject]@{Status='Up'}},
    [pscustomobject]@{NetProfile=[pscustomobject]@{NetworkCategory='Private'};NetAdapter=[pscustomobject]@{Status='Disconnected'}}
)
Expect @('Public')
Write-Output 'Firewall profile queries: Public USB alongside Ethernet, cable-only, domain, deduplication and disconnected adapters passed'
