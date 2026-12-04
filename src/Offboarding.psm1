#Requires -Version 7.0
<#
.SYNOPSIS
    Validation, planning and execution for user offboarding in Microsoft 365.

.DESCRIPTION
    Like the onboarding module, the parts that decide WHAT to do
    (Test-OffboardingRequest, New-OffboardingPlan) never touch the tenant.
    Only Invoke-OffboardingPlan makes changes, one step at a time, and it
    records the result of every step so a partial failure is easy to finish.
#>

Set-StrictMode -Version Latest

$script:RequiredFields = @('userPrincipalName', 'exitType', 'lastDay', 'managerUpn', 'requestedBy')
$script:ExitTypes = @('Voluntary', 'Involuntary')

function Get-OffboardingConfig {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Path)
    Get-Content -Path $Path -Raw | ConvertFrom-Json
}

function Get-FieldValue {
    param($Request, [string]$Name)
    $prop = $Request.PSObject.Properties[$Name]
    if ($null -eq $prop -or $null -eq $prop.Value) { return '' }
    return ([string]$prop.Value).Trim()
}

function Test-OffboardingRequest {
    <#
    .SYNOPSIS
        Returns a list of problems with a request. An empty list means it is valid.
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param(
        [Parameter(Mandatory)]$Request,
        [Parameter(Mandatory)]$Config
    )
    $errors = [System.Collections.Generic.List[string]]::new()

    foreach ($field in $script:RequiredFields) {
        if (-not (Get-FieldValue $Request $field)) { $errors.Add("Missing required field: $field") }
    }

    $domainSuffix = "@$($Config.domain)"
    foreach ($field in 'userPrincipalName', 'managerUpn') {
        $value = Get-FieldValue $Request $field
        if ($value -and -not $value.EndsWith($domainSuffix, 'OrdinalIgnoreCase')) {
            $errors.Add("$field must be a $($Config.domain) account: $value")
        }
    }

    $upn = Get-FieldValue $Request 'userPrincipalName'
    if ($upn -and $upn -eq (Get-FieldValue $Request 'managerUpn')) {
        $errors.Add('managerUpn cannot be the person who is leaving.')
    }
    if ($upn -and $Config.protectedAccounts -contains $upn.ToLowerInvariant()) {
        $errors.Add("$upn is a protected account (break-glass or service). Offboard it manually with IT lead approval.")
    }

    $exitType = Get-FieldValue $Request 'exitType'
    if ($exitType -and $script:ExitTypes -notcontains $exitType) {
        $errors.Add("exitType must be Voluntary or Involuntary: $exitType")
    }

    $lastDay = Get-FieldValue $Request 'lastDay'
    if ($lastDay) {
        $parsed = [datetime]::MinValue
        if (-not [datetime]::TryParseExact($lastDay, 'yyyy-MM-dd', [System.Globalization.CultureInfo]::InvariantCulture,
                [System.Globalization.DateTimeStyles]::None, [ref]$parsed)) {
            $errors.Add("lastDay must be in yyyy-MM-dd format: $lastDay")
        }
    }

    return , $errors.ToArray()
}

function New-OffboardingPlan {
    <#
    .SYNOPSIS
        Turns a valid request into an ordered list of steps.

    .DESCRIPTION
        The order matters:
          1. Cut off access first. Blocking sign-in does not end open sessions, so
             sessions are revoked right after.
          2. Preserve data next. The mailbox is converted to shared BEFORE groups
             are removed, because group-based licensing removes the license with
             the group, and an unlicensed mailbox is deleted after 30 days.
          3. Then remove group memberships and admin roles, keeping retention groups.
          4. Devices last.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]$Request,
        [Parameter(Mandatory)]$Config
    )
    $upn = Get-FieldValue $Request 'userPrincipalName'
    $manager = Get-FieldValue $Request 'managerUpn'
    $grantManager = [bool]($Request.PSObject.Properties['grantManagerMailboxAccess'] -and $Request.grantManagerMailboxAccess)
    $hold = [bool]($Request.PSObject.Properties['litigationHold'] -and $Request.litigationHold)

    $steps = [System.Collections.Generic.List[object]]::new()
    $add = { param($name, $text) $steps.Add([pscustomobject]@{ Order = $steps.Count + 1; Step = $name; Description = $text }) }

    & $add 'BlockSignIn'      "Block sign-in for $upn"
    & $add 'RevokeSessions'   'Revoke all refresh tokens and open sessions'
    & $add 'ResetPassword'    'Reset the password to a random value nobody keeps'
    if ($hold) {
        & $add 'LitigationHold' 'Place the mailbox on litigation hold'
    }
    & $add 'ConvertMailbox'   'Convert the mailbox to a shared mailbox (before licenses are removed)'
    & $add 'SetAutoReply'     "Set an automatic reply pointing senders to $manager"
    if ($grantManager) {
        & $add 'GrantManagerAccess' "Give $manager full access to the shared mailbox"
    }
    & $add 'RemoveGroups'     "Remove group memberships, keeping: $($Config.retentionGroups -join ', ')"
    & $add 'RemoveAdminRoles' 'Remove any directory admin roles'
    & $add 'RetireDevices'    'Retire the user''s Intune-managed devices'

    [pscustomobject]@{
        UserPrincipalName = $upn
        ExitType          = Get-FieldValue $Request 'exitType'
        LastDay           = Get-FieldValue $Request 'lastDay'
        ManagerUpn        = $manager
        RequestedBy       = Get-FieldValue $Request 'requestedBy'
        KeepGroups        = @($Config.retentionGroups)
        AutoReply         = ($Config.autoReplyTemplate -replace '\{manager\}', $manager)
        Steps             = $steps.ToArray()
    }
}

function New-RandomPassword {
    $chars = 'ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz23456789!@#$%*?'
    -join (1..24 | ForEach-Object { $chars[[System.Security.Cryptography.RandomNumberGenerator]::GetInt32($chars.Length)] })
}

function Invoke-OffboardingStep {
    param([Parameter(Mandatory)]$Plan, [Parameter(Mandatory)][string]$Step, [Parameter(Mandatory)]$User)
    $upn = $Plan.UserPrincipalName
    switch ($Step) {
        'BlockSignIn'    { Update-MgUser -UserId $User.Id -AccountEnabled:$false -ErrorAction Stop }
        'RevokeSessions' { Revoke-MgUserSignInSession -UserId $User.Id -ErrorAction Stop | Out-Null }
        'ResetPassword'  {
            Update-MgUser -UserId $User.Id -PasswordProfile @{ Password = (New-RandomPassword); ForceChangePasswordNextSignIn = $true } -ErrorAction Stop
        }
        'LitigationHold' { Set-Mailbox -Identity $upn -LitigationHoldEnabled $true -ErrorAction Stop }
        'ConvertMailbox' { Set-Mailbox -Identity $upn -Type Shared -ErrorAction Stop }
        'SetAutoReply'   {
            Set-MailboxAutoReplyConfiguration -Identity $upn -AutoReplyState Enabled `
                -InternalMessage $Plan.AutoReply -ExternalMessage $Plan.AutoReply -ErrorAction Stop
        }
        'GrantManagerAccess' {
            Add-MailboxPermission -Identity $upn -User $Plan.ManagerUpn -AccessRights FullAccess -InheritanceType All -ErrorAction Stop | Out-Null
        }
        'RemoveGroups' {
            $removed = @(); $skipped = @()
            $groups = Get-MgUserMemberOf -UserId $User.Id -All |
                Where-Object { $_.AdditionalProperties['@odata.type'] -eq '#microsoft.graph.group' }
            foreach ($g in $groups) {
                $name = $g.AdditionalProperties['displayName']
                $types = @($g.AdditionalProperties['groupTypes'])
                if ($Plan.KeepGroups -contains $name) { $skipped += "$name (retention)"; continue }
                if ($types -contains 'DynamicMembership') { $skipped += "$name (dynamic: fix the rule or the user's attributes)"; continue }
                Remove-MgGroupMemberByRef -GroupId $g.Id -DirectoryObjectId $User.Id -ErrorAction Stop
                $removed += $name
            }
            "Removed: $($removed -join ', '). Skipped: $($skipped -join ', ')"
        }
        'RemoveAdminRoles' {
            $roles = Get-MgUserMemberOf -UserId $User.Id -All |
                Where-Object { $_.AdditionalProperties['@odata.type'] -eq '#microsoft.graph.directoryRole' }
            foreach ($r in $roles) {
                Remove-MgDirectoryRoleMemberByRef -DirectoryRoleId $r.Id -DirectoryObjectId $User.Id -ErrorAction Stop
            }
            "Roles removed: $(@($roles).Count). Note any in the ticket for the monthly access review."
        }
        'RetireDevices' {
            $devices = Get-MgUserManagedDevice -UserId $User.Id -All
            foreach ($d in $devices) { Invoke-MgRetireDeviceManagementManagedDevice -ManagedDeviceId $d.Id -ErrorAction Stop }
            "Devices retired: $(@($devices).Count). Collect hardware and update the asset register."
        }
        default { throw "Unknown step: $Step" }
    }
}

function Invoke-OffboardingPlan {
    <#
    .SYNOPSIS
        Runs each step in order and records the outcome. Stops at the first failure
        so a technician can fix it and finish from that step with -StartAt.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)]$Plan, [int]$StartAt = 1)

    $user = Get-MgUser -UserId $Plan.UserPrincipalName -ErrorAction Stop
    $results = foreach ($s in $Plan.Steps | Where-Object Order -ge $StartAt) {
        try {
            $detail = Invoke-OffboardingStep -Plan $Plan -Step $s.Step -User $user
            [pscustomobject]@{ Order = $s.Order; Step = $s.Step; Status = 'Done'; Detail = [string]$detail }
        }
        catch {
            [pscustomobject]@{ Order = $s.Order; Step = $s.Step; Status = 'Failed'; Detail = $_.Exception.Message }
            break
        }
    }
    return $results
}

function Write-OffboardingAuditLog {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]$Plan,
        [Parameter(Mandatory)][ValidateSet('DryRun', 'Completed', 'Partial', 'Rejected')][string]$Status,
        $Results = @(),
        [string[]]$Messages = @(),
        [string]$LogDirectory = (Join-Path $PSScriptRoot '..' 'logs')
    )
    New-Item -ItemType Directory -Path $LogDirectory -Force | Out-Null
    $stamp = (Get-Date).ToUniversalTime()
    $entry = [ordered]@{
        timestampUtc = $stamp.ToString('o'); status = $Status; runBy = [Environment]::UserName
        plan = $Plan; results = $Results; messages = $Messages
    }
    $file = Join-Path $LogDirectory ("offboarding-{0:yyyyMMdd-HHmmss}.json" -f $stamp)
    $entry | ConvertTo-Json -Depth 6 | Set-Content -Path $file -Encoding utf8
    return $file
}

Export-ModuleMember -Function Get-OffboardingConfig, Test-OffboardingRequest, New-OffboardingPlan,
    Invoke-OffboardingPlan, Write-OffboardingAuditLog
