#Requires -Version 5.1
<#
.SYNOPSIS
    Windows health check: disk free space, pending updates, pending reboot.

.DESCRIPTION
    Emits a JSON report (same shape as linux/health_check.sh) and exits with:
      0 = all checks OK
      1 = at least one warning
      2 = at least one critical
      3 = the script itself failed
    Read-only. Pending updates are read from the Windows Update Agent COM API
    (cached scan result); reboot state from the usual registry flags.

.EXAMPLE
    .\Test-SystemHealth.ps1 -WarnFreePercent 20 -CritFreePercent 10 -OutputPath C:\Reports\health.json

.EXAMPLE
    powershell.exe -NoProfile -File .\Test-SystemHealth.ps1 -SkipUpdates ; $LASTEXITCODE
#>
[CmdletBinding()]
param(
    [ValidateRange(0, 100)][int]$WarnFreePercent = 20,
    [ValidateRange(0, 100)][int]$CritFreePercent = 10,
    [int]$UpdatesWarnCount = 1,
    [switch]$SecurityUpdatesCritical,
    [switch]$SkipUpdates,
    [string]$OutputPath
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

try {
    Import-Module (Join-Path $PSScriptRoot 'ITToolkit.psm1') -Force

    if ($CritFreePercent -ge $WarnFreePercent) {
        throw "CritFreePercent ($CritFreePercent) must be lower than WarnFreePercent ($WarnFreePercent)"
    }

    $checks = @()
    $checks += @(Get-ITDiskStatus -WarnFreePercent $WarnFreePercent -CritFreePercent $CritFreePercent)
    if (-not $SkipUpdates) {
        $checks += Get-ITUpdateStatus -WarnCount $UpdatesWarnCount -SecurityIsCritical:$SecurityUpdatesCritical
    }
    $checks += Get-ITRebootStatus

    $overall = Get-ITOverallStatus -Check $checks
    $os = $null
    try { $os = (Get-CimInstance -ClassName Win32_OperatingSystem -ErrorAction Stop).Caption } catch { $os = 'unknown' }

    $report = [ordered]@{
        tool       = 'Test-SystemHealth.ps1'
        version    = '1.0.0'
        host       = $env:COMPUTERNAME
        os         = $os
        timestamp  = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
        status     = $overall.status
        exit_code  = $overall.exit_code
        thresholds = [ordered]@{ warn_free_pct = $WarnFreePercent; crit_free_pct = $CritFreePercent }
        checks     = $checks
    }
    $json = $report | ConvertTo-Json -Depth 5
    if ($OutputPath) { Set-Content -LiteralPath $OutputPath -Value $json -Encoding UTF8 }
    $json
    exit $overall.exit_code
}
catch {
    $err = [ordered]@{
        tool      = 'Test-SystemHealth.ps1'
        host      = $env:COMPUTERNAME
        timestamp = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
        status    = 'error'
        exit_code = 3
        error     = $_.Exception.Message
    }
    $err | ConvertTo-Json
    exit 3
}
