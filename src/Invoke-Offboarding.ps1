#Requires -Version 7.0
<#
.SYNOPSIS
    Offboards one user from an HR offboarding request.

.DESCRIPTION
    Validates the request, prints the ordered plan, and with -Execute connects
    to Microsoft Graph and Exchange Online and runs it. If a step fails, the run
    stops and tells you which step to restart from with -StartAt.

.EXAMPLE
    ./src/Invoke-Offboarding.ps1 -RequestPath ./samples/offboard-valid.json

.EXAMPLE
    ./src/Invoke-Offboarding.ps1 -RequestPath ./samples/offboard-valid.json -Execute
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$RequestPath,
    [string]$ConfigPath = (Join-Path $PSScriptRoot '..' 'config' 'offboarding-config.json'),
    [switch]$Execute,
    [int]$StartAt = 1
)

$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'Offboarding.psm1') -Force

$config = Get-OffboardingConfig -Path $ConfigPath
$request = Get-Content -Path $RequestPath -Raw | ConvertFrom-Json

$problems = Test-OffboardingRequest -Request $request -Config $config
if ($problems.Count -gt 0) {
    Write-Host 'Request rejected. Nothing was changed. Send these back to HR:' -ForegroundColor Red
    $problems | ForEach-Object { Write-Host "  - $_" }
    $log = Write-OffboardingAuditLog -Plan $request -Status Rejected -Messages $problems
    Write-Host "Audit log: $log"
    exit 1
}

$plan = New-OffboardingPlan -Request $request -Config $config
Write-Host "Offboarding plan for $($plan.UserPrincipalName) ($($plan.ExitType), last day $($plan.LastDay))" -ForegroundColor Cyan
if ($plan.ExitType -eq 'Involuntary') {
    Write-Host '  Involuntary exit: run steps 1-3 while the HR meeting is happening.' -ForegroundColor Yellow
}
$plan.Steps | ForEach-Object { Write-Host ("  {0,2}. {1}" -f $_.Order, $_.Description) }

if (-not $Execute) {
    $log = Write-OffboardingAuditLog -Plan $plan -Status DryRun
    Write-Host "`nDry run only. Re-run with -Execute to apply. Audit log: $log" -ForegroundColor Yellow
    exit 0
}

Connect-MgGraph -Scopes 'User.ReadWrite.All', 'GroupMember.ReadWrite.All', 'RoleManagement.ReadWrite.Directory',
    'DeviceManagementManagedDevices.PrivilegedOperations.All', 'DeviceManagementManagedDevices.Read.All' -NoWelcome
Connect-ExchangeOnline -ShowBanner:$false

$results = Invoke-OffboardingPlan -Plan $plan -StartAt $StartAt
$results | Format-Table Order, Step, Status, Detail -AutoSize -Wrap

$failed = $results | Where-Object Status -eq 'Failed' | Select-Object -First 1
if ($failed) {
    $log = Write-OffboardingAuditLog -Plan $plan -Status Partial -Results $results
    Write-Host "Stopped at step $($failed.Order) ($($failed.Step)). Fix it, then re-run with -Execute -StartAt $($failed.Order)." -ForegroundColor Red
    Write-Host "Audit log: $log"
    exit 2
}

$log = Write-OffboardingAuditLog -Plan $plan -Status Completed -Results $results
Write-Host "`nAll steps done. Audit log: $log" -ForegroundColor Green
Write-Host 'Next: confirm with HR, collect hardware, and set a reminder for the end of the retention period.'
