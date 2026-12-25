#Requires -Version 5.1
<#
.SYNOPSIS
    Exports installed software from the registry uninstall keys to CSV or JSON.

.DESCRIPTION
    Reads both the 64-bit and the 32-bit (WOW6432Node) uninstall keys, optionally
    the current user's key, filters out system components and updates, and writes
    the result to CSV or JSON (or to the pipeline when -OutputPath is omitted).
    Read-only: nothing on the machine is changed.

.EXAMPLE
    .\Get-SoftwareInventory.ps1 -Format Csv -OutputPath .\inventory.csv

.EXAMPLE
    .\Get-SoftwareInventory.ps1 -Format Json -IncludeCurrentUser | Out-File inventory.json
#>
[CmdletBinding()]
param(
    [ValidateSet('Csv', 'Json', 'Object')]
    [string]$Format = 'Object',

    [string]$OutputPath,

    [switch]$IncludeCurrentUser
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'ITToolkit.psm1') -Force

$inventory = @(Get-ITSoftwareInventory -IncludeCurrentUser:$IncludeCurrentUser)
Write-Verbose "Found $($inventory.Count) installed product(s)"

switch ($Format) {
    'Csv' {
        if ($OutputPath) {
            $inventory | Export-Csv -LiteralPath $OutputPath -NoTypeInformation -Encoding UTF8
            Write-Verbose "Wrote $OutputPath"
        }
        else {
            $inventory | ConvertTo-Csv -NoTypeInformation
        }
    }
    'Json' {
        $doc = [ordered]@{
            host      = $env:COMPUTERNAME
            timestamp = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
            count     = $inventory.Count
            software  = $inventory
        }
        $json = $doc | ConvertTo-Json -Depth 4
        if ($OutputPath) {
            Set-Content -LiteralPath $OutputPath -Value $json -Encoding UTF8
            Write-Verbose "Wrote $OutputPath"
        }
        else {
            $json
        }
    }
    default { $inventory }
}
