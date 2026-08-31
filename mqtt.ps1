<#
.SYNOPSIS
  Ad-hoc MQTT client through the broker container - nothing to install.

.EXAMPLE
  .\mqtt.ps1 monitor                    # follow ALL topics (Ctrl+C to stop)
  .\mqtt.ps1 sub  sensor/#              # subscribe to one topic
  .\mqtt.ps1 pub  sensor/temp 28.5      # publish one message
  .\mqtt.ps1 pub  sensor/temp 28.5 -Extra '-r','-q','1'
  .\mqtt.ps1 stats                      # broker statistics from $SYS
  .\mqtt.ps1 users                      # list users in the password file
#>
[CmdletBinding()]
param(
    [Parameter(Position = 0)]
    [ValidateSet('monitor', 'sub', 'pub', 'stats', 'users', 'help')]
    [string]$Command = 'help',

    [Parameter(Position = 1)] [string]$Topic,
    [Parameter(Position = 2)] [string]$Message,

    [string[]]$Extra = @()   # raw options passed to mosquitto_pub / mosquitto_sub
)

$ErrorActionPreference = 'Continue'
Set-Location -Path $PSScriptRoot

if (-not (Test-Path '.env')) { Write-Host 'FATAL: .env not found.' -ForegroundColor Red; exit 1 }

function Get-EnvValue {
    param([string]$Name, [string]$Default = '')
    $m = Select-String -Path '.env' -Pattern "^\s*$Name=" | Select-Object -Last 1
    if ($null -eq $m) { return $Default }
    $v = ($m.Line -replace "^\s*$Name=", '').TrimEnd("`r")
    if ($v.Length -ge 2) {
        if ($v.StartsWith('"') -and $v.EndsWith('"'))     { $v = $v.Substring(1, $v.Length - 2) }
        elseif ($v.StartsWith("'") -and $v.EndsWith("'")) { $v = $v.Substring(1, $v.Length - 2) }
    }
    if ([string]::IsNullOrEmpty($v)) { return $Default }
    return $v
}

$Container = Get-EnvValue 'CONTAINER_NAME' 'mosquitto'
$Port      = Get-EnvValue 'MQTT_PORT'      '1883'
$User      = Get-EnvValue 'MQTT_USERNAME'  ''
$Pass      = Get-EnvValue 'MQTT_PASSWORD'  ''

$stateOut = docker inspect -f '{{.State.Status}}' $Container 2>&1
$stateRc  = $LASTEXITCODE
$state = "$($stateOut | Select-Object -First 1)".Trim()
if ($stateRc -ne 0) { $state = 'missing' }
if ($state -ne 'running') {
    Write-Host "FATAL: container '$Container' is not running (status: $state)." -ForegroundColor Red
    exit 1
}

$auth = @()
if ($User) { $auth = @('-u', $User, '-P', $Pass) }

function Invoke-Sub { param([string[]]$SubArgs)
    docker exec -i $Container mosquitto_sub -h 127.0.0.1 -p $Port @auth @SubArgs
}
function Invoke-Pub { param([string[]]$PubArgs)
    docker exec -i $Container mosquitto_pub -h 127.0.0.1 -p $Port @auth @PubArgs
}

switch ($Command) {
    'monitor' {
        Write-Host "Following every topic on ${Container}:${Port} (Ctrl+C to stop)"
        Invoke-Sub (@('-t', '#', '-v') + $Extra)
    }
    'sub' {
        if (-not $Topic) { Write-Host 'Usage: .\mqtt.ps1 sub <topic>' -ForegroundColor Red; exit 2 }
        Invoke-Sub (@('-t', $Topic, '-v') + $Extra)
    }
    'pub' {
        if (-not $Topic -or $null -eq $Message) {
            Write-Host 'Usage: .\mqtt.ps1 pub <topic> <message>' -ForegroundColor Red; exit 2
        }
        Invoke-Pub (@('-t', $Topic, '-m', $Message) + $Extra) | Out-Null
        if ($LASTEXITCODE -eq 0) { Write-Host "sent -> $Topic" -ForegroundColor Green }
        else { Write-Host "failed to send to $Topic" -ForegroundColor Red; exit 1 }
    }
    'stats' {
        Write-Host "Broker statistics (${Container}:${Port})"
        $topics = @(
            'version', 'uptime', 'clients/connected', 'clients/total',
            'subscriptions/count', 'messages/received', 'messages/sent',
            'publish/messages/received', 'publish/messages/sent',
            'retained messages/count', 'load/messages/received/1min', 'heap/current'
        )
        foreach ($t in $topics) {
            $out = Invoke-Sub @('-t', "`$SYS/broker/$t", '-C', '1', '-W', '3') 2>&1 |
                   Where-Object { $_ -isnot [System.Management.Automation.ErrorRecord] }
            $v = "$($out -join '')".Trim()
            if ([string]::IsNullOrEmpty($v)) { $v = '<n/a>' }
            Write-Host ("  {0,-34} {1}" -f $t, $v)
        }
    }
    'users' {
        Write-Host 'Users in /mosquitto/config/passwd:'
        $out = docker exec $Container sh -c 'cut -d: -f1 /mosquitto/config/passwd 2>/dev/null' 2>&1 |
               Where-Object { $_ -isnot [System.Management.Automation.ErrorRecord] }
        foreach ($u in $out) { if ("$u".Trim()) { Write-Host "  - $u" } }
    }
    default {
        Get-Help $PSCommandPath -Examples
    }
}
