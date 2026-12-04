#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.0' }

BeforeAll {
    Import-Module (Join-Path $PSScriptRoot '..' 'src' 'Offboarding.psm1') -Force
    $script:Config = Get-OffboardingConfig -Path (Join-Path $PSScriptRoot '..' 'config' 'offboarding-config.json')

    function New-TestRequest {
        param([hashtable]$Overrides = @{})
        $base = [ordered]@{
            userPrincipalName         = 'jordan.alvarez@contoso-health.example'
            exitType                  = 'Voluntary'
            lastDay                   = '2030-01-31'
            managerUpn                = 'priya.shah@contoso-health.example'
            grantManagerMailboxAccess = $true
            litigationHold            = $false
            requestedBy               = 'hr.team@contoso-health.example'
        }
        foreach ($key in $Overrides.Keys) { $base[$key] = $Overrides[$key] }
        [pscustomobject]$base
    }
}

Describe 'Test-OffboardingRequest' {
    It 'accepts a valid request' {
        Test-OffboardingRequest -Request (New-TestRequest) -Config $Config | Should -BeNullOrEmpty
    }

    It 'flags missing required fields' {
        $errors = Test-OffboardingRequest -Request (New-TestRequest @{ requestedBy = '' }) -Config $Config
        $errors | Should -Contain 'Missing required field: requestedBy'
    }

    It 'rejects accounts outside the company domain' {
        $errors = Test-OffboardingRequest -Request (New-TestRequest @{ managerUpn = 'boss@gmail.com' }) -Config $Config
        ($errors -join "`n") | Should -Match 'managerUpn must be'
    }

    It 'refuses to offboard a protected account' {
        $errors = Test-OffboardingRequest -Request (New-TestRequest @{ userPrincipalName = 'breakglass01@contoso-health.example' }) -Config $Config
        ($errors -join "`n") | Should -Match 'protected account'
    }

    It 'rejects a manager who is the person leaving' {
        $errors = Test-OffboardingRequest -Request (New-TestRequest @{ managerUpn = 'jordan.alvarez@contoso-health.example' }) -Config $Config
        ($errors -join "`n") | Should -Match 'cannot be the person who is leaving'
    }

    It 'rejects an unknown exit type and a bad date' {
        $errors = Test-OffboardingRequest -Request (New-TestRequest @{ exitType = 'Fired'; lastDay = '01/31/2030' }) -Config $Config
        ($errors -join "`n") | Should -Match 'exitType must be'
        ($errors -join "`n") | Should -Match 'yyyy-MM-dd'
    }
}

Describe 'New-OffboardingPlan' {
    BeforeAll {
        $script:Plan = New-OffboardingPlan -Request (New-TestRequest) -Config $Config
        $script:Order = @{}
        foreach ($s in $Plan.Steps) { $Order[$s.Step] = $s.Order }
    }

    It 'blocks sign-in first and revokes sessions second' {
        $Plan.Steps[0].Step | Should -Be 'BlockSignIn'
        $Plan.Steps[1].Step | Should -Be 'RevokeSessions'
    }

    It 'converts the mailbox before removing groups (so the license is not lost first)' {
        $Order['ConvertMailbox'] | Should -BeLessThan $Order['RemoveGroups']
    }

    It 'keeps retention groups' {
        $Plan.KeepGroups | Should -Contain 'SG-Legal-Hold'
    }

    It 'includes manager mailbox access only when requested' {
        $Order.ContainsKey('GrantManagerAccess') | Should -BeTrue
        $noAccess = New-OffboardingPlan -Request (New-TestRequest @{ grantManagerMailboxAccess = $false }) -Config $Config
        $noAccess.Steps.Step | Should -Not -Contain 'GrantManagerAccess'
    }

    It 'places a litigation hold before converting the mailbox when requested' {
        $held = New-OffboardingPlan -Request (New-TestRequest @{ litigationHold = $true }) -Config $Config
        $steps = @($held.Steps.Step)
        [array]::IndexOf($steps, 'LitigationHold') | Should -BeLessThan ([array]::IndexOf($steps, 'ConvertMailbox'))
    }

    It 'fills the manager into the automatic reply' {
        $Plan.AutoReply | Should -Match 'priya.shah@contoso-health.example'
    }

    It 'numbers steps in order' {
        $Plan.Steps.Order | Should -Be (1..$Plan.Steps.Count)
    }
}
