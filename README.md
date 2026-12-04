# M365 Offboarding Automation

When someone leaves, their access should end on time and in the right order, and nothing their manager or an auditor needs should be lost. This PowerShell tool takes HR's offboarding request and runs the whole sequence in Microsoft 365: block sign-in, end open sessions, preserve the mailbox, remove groups and admin roles, and retire devices.

It's the companion to my [onboarding automation](https://github.com/nicolereidportfolio/m365-onboarding-automation), and it follows my [offboarding runbook](https://github.com/nicolereidportfolio/it-runbooks/blob/main/runbooks/user-offboarding.md) step for step. Offboarding was part of the onboarding and offboarding automation I built and ran for client companies at a managed service provider. All names and data here are fictional.

## The order matters

```mermaid
flowchart LR
    A[HR request] --> B{Validate}
    B -- errors --> C[Back to HR<br/>nothing changed]
    B -- valid --> D[1. Block sign-in]
    D --> E[2. Revoke sessions]
    E --> F[3. Reset password]
    F --> G[4. Convert mailbox<br/>to shared]
    G --> H[5. Auto-reply and<br/>manager access]
    H --> I[6. Remove groups<br/>keep retention groups]
    I --> J[7. Remove admin roles]
    J --> K[8. Retire devices]
    K --> L[Audit log]
```

- **Sessions are revoked right after sign-in is blocked.** Blocking sign-in doesn't sign anyone out of a phone or browser that's already logged in.
- **The mailbox is converted before groups are removed.** With group-based licensing, leaving a group can remove the license, and an unlicensed mailbox is deleted after 30 days. Converting it to a shared mailbox first keeps the mail.
- **Retention groups stay.** Anything on legal hold or under a records policy is left alone.
- **Dynamic groups are skipped and reported,** because the membership rule, not a person, controls them.
- **Protected accounts are refused.** Break-glass and service accounts can't be offboarded by this script.

## Built for real-world failures

- **Dry run is the default.** You have to pass `-Execute` to change anything.
- **It stops at the first failed step** and tells you which step to restart from with `-StartAt`, so a half-finished offboarding is easy to complete.
- **Every run writes a JSON audit log** of the request, the plan and the result of each step, ready for an access review.
- **Involuntary exits get a reminder** to run the first three steps while the HR meeting is happening.

## Run it

PowerShell 7+. A dry run needs nothing else:

```powershell
./src/Invoke-Offboarding.ps1 -RequestPath ./samples/offboard-valid.json
./src/Invoke-Offboarding.ps1 -RequestPath ./samples/offboard-invalid.json
```

To run it against a **test tenant**, install the modules and pass `-Execute`:

```powershell
Install-Module Microsoft.Graph, ExchangeOnlineManagement -Scope CurrentUser
./src/Invoke-Offboarding.ps1 -RequestPath ./samples/offboard-valid.json -Execute
```

Run the tests:

```powershell
Install-Module Pester -Scope CurrentUser
Invoke-Pester ./tests
```

## Configuration

`config/offboarding-config.json` holds the company domain, the retention groups to keep, the protected accounts, and the automatic reply text. HR and IT can change these without touching the code.
