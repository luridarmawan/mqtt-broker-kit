<#
.SYNOPSIS
  Runs the self-test suite against the running Mosquitto broker.

.DESCRIPTION
  By default the tests run from a SEPARATE container aimed at
  host.docker.internal, so the port mapping is exercised too - not just
  loopback inside the broker container.

.EXAMPLE
  .\test.ps1
  .\test.ps1 -Full
  .\test.ps1 -Only retained
  .\test.ps1 -Local -NoColor
#>
[CmdletBinding()]
param(
    [switch]$Full,      # also run the persistence test (RESTARTS the broker)
    [switch]$Local,     # force the tests to run inside the broker container
    [switch]$NoColor,   # disable ANSI colors
    [string]$Only = ''  # only tests whose name contains this text
)

# Windows PowerShell 5.1 wraps a native executable's stderr into ErrorRecord objects.
# With 'Stop', an ordinary stderr line (e.g. the "Container ... Restarting" progress
# message) throws a NativeCommandError even when the exit code is 0. So errors are
# handled explicitly instead.
$ErrorActionPreference = 'Continue'
Set-Location -Path $PSScriptRoot

if (-not (Test-Path '.env')) {
    Write-Error "FATAL: .env not found. Copy it first: Copy-Item .env.example .env"
    exit 1
}

# Read .env without executing it: values may contain spaces (e.g. MQTT_LOG_TYPES)
function Get-EnvValue {
    param([string]$Name, [string]$Default = '')
    $match = Select-String -Path '.env' -Pattern "^\s*$Name=" | Select-Object -Last 1
    if ($null -eq $match) { return $Default }
    $v = $match.Line -replace "^\s*$Name=", ''
    $v = $v.TrimEnd("`r")
    if ($v.Length -ge 2) {
        if ($v.StartsWith('"') -and $v.EndsWith('"'))   { $v = $v.Substring(1, $v.Length - 2) }
        elseif ($v.StartsWith("'") -and $v.EndsWith("'")) { $v = $v.Substring(1, $v.Length - 2) }
    }
    if ([string]::IsNullOrEmpty($v)) { return $Default }
    return $v
}

$ContainerName = Get-EnvValue 'CONTAINER_NAME'       'mosquitto'
$Image         = Get-EnvValue 'MOSQUITTO_IMAGE'      'eclipse-mosquitto:latest'
$BindIp        = Get-EnvValue 'MQTT_BIND_IP'         '0.0.0.0'
$Port          = Get-EnvValue 'MQTT_PORT'            '1883'
$WsPort        = Get-EnvValue 'MQTT_WS_PORT'         '9001'
$WsEnable      = Get-EnvValue 'MQTT_WS_ENABLE'       'false'
$AllowAnon     = Get-EnvValue 'MQTT_ALLOW_ANONYMOUS' 'false'
$User          = Get-EnvValue 'MQTT_USERNAME'        ''
$Pass          = Get-EnvValue 'MQTT_PASSWORD'        ''

# ---- precondition: the container must be running ---------------------------
# Capture the WHOLE output first: 'Select-Object -First 1' breaks the pipeline and
# kills the docker process, which would leave $LASTEXITCODE non-zero on success.
$inspectOut = docker inspect -f '{{.State.Status}}' $ContainerName 2>&1
$inspectRc  = $LASTEXITCODE
$state = "$($inspectOut | Select-Object -First 1)".Trim()
if ($inspectRc -ne 0) { $state = 'missing' }
if ($state -ne 'running') {
    Write-Host "FATAL: container '$ContainerName' is not running (status: $state)." -ForegroundColor Red
    Write-Host "       Start it first: docker compose up -d"
    exit 1
}
$healthOut = docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}n/a{{end}}' $ContainerName 2>&1
$health = "$($healthOut | Select-Object -First 1)".Trim()
Write-Host "Container '$ContainerName': $state (health: $health)"

# ---- assemble arguments ----------------------------------------------------
$envArgs = @(
    '-e', "MQTT_PORT=$Port"
    '-e', "MQTT_WS_PORT=$WsPort"
    '-e', "MQTT_WS_ENABLE=$WsEnable"
    '-e', "MQTT_ALLOW_ANONYMOUS=$AllowAnon"
    '-e', "MQTT_USERNAME=$User"
    '-e', "MQTT_PASSWORD=$Pass"
    '-e', "TEST_ONLY=$Only"
)
if ($NoColor) { $envArgs += @('-e', 'NO_COLOR=1') }

$ttyArgs = @()
if (-not [Console]::IsOutputRedirected) { $ttyArgs = @('-t') }

$scriptsDir = Join-Path $PSScriptRoot 'scripts'

if ($Local -or ($BindIp -ne '0.0.0.0')) {
    if (($BindIp -ne '0.0.0.0') -and (-not $Local)) {
        Write-Host "Note: MQTT_BIND_IP=$BindIp - the port is not reachable from another container."
    }
    Write-Host 'Mode: from inside the broker container (loopback)'
    docker exec @ttyArgs @envArgs -e TEST_HOST=127.0.0.1 $ContainerName sh /opt/scripts/tests.sh
    $rc = $LASTEXITCODE
} else {
    Write-Host 'Mode: separate container -> host.docker.internal (port mapping is exercised too)'
    docker run --rm @ttyArgs `
        --add-host=host.docker.internal:host-gateway `
        -v "${scriptsDir}:/opt/scripts:ro" `
        @envArgs -e TEST_HOST=host.docker.internal `
        --entrypoint sh $Image /opt/scripts/tests.sh
    $rc = $LASTEXITCODE
}

# ---- persistence test: needs a broker restart, so it runs from the host ----
if ($Full) {
    Write-Host ''
    Write-Host '6. Persistence across a restart'
    $topic = 'selftest/persistence-restart'
    $value = "value-before-restart-$([DateTimeOffset]::Now.ToUnixTimeSeconds())"

    $auth = @()
    if ($User) { $auth = @('-u', $User, '-P', $Pass) }

    docker exec $ContainerName mosquitto_pub -h 127.0.0.1 -p $Port @auth -t $topic -m $value -q 1 -r 2>&1 | Out-Null

    Write-Host '  ....  restarting the broker'
    docker compose restart 2>&1 | Out-Null
    for ($i = 0; $i -lt 30; $i++) {
        $hOut = docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}healthy{{end}}' $ContainerName 2>&1
        $h = "$($hOut | Select-Object -First 1)".Trim()
        if ($h -eq 'healthy') { break }
        Start-Sleep -Seconds 1
    }

    # Drop the stderr lines (ErrorRecord) so only the MQTT payload remains
    $got = docker exec $ContainerName mosquitto_sub -h 127.0.0.1 -p $Port @auth -t $topic -C 1 -W 8 2>&1 |
        Where-Object { $_ -isnot [System.Management.Automation.ErrorRecord] }
    if ($got -is [array]) { $got = $got -join '' }
    $got = "$got".Trim()

    if ($got -eq $value) {
        Write-Host '  [ OK ]  Retained message survived the restart (data/mosquitto.db)' -ForegroundColor Green
    } else {
        $shown = $got
        if ([string]::IsNullOrEmpty($shown)) { $shown = '<no message>' }
        Write-Host "  [FAIL]  Retained message lost after the restart: '$shown'" -ForegroundColor Red
        $rc = 1
    }

    docker exec $ContainerName mosquitto_pub -h 127.0.0.1 -p $Port @auth -t $topic -r -n 2>&1 | Out-Null
}

exit $rc
