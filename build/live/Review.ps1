$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

function Assert-Inputs {
    if ($env:LAB_REPOSITORY -cnotmatch '^[A-Za-z0-9-]+/[A-Za-z0-9_.-]+$' -or
        $env:PR_NUMBER -cnotmatch '^[1-9][0-9]{0,9}$' -or
        $env:HEAD_SHA -cnotmatch '^[0-9a-f]{40}$' -or
        $env:LAB_REVIEWER_IDS -notmatch '^[1-9][0-9]*(,[1-9][0-9]*)*$') {
        throw 'Invalid protected configuration or PR selector.'
    }
}

function Assert-ReviewedHead($Pr, [array]$Reviews) {
    if ($Pr.state -cne 'open' -or $Pr.draft -or $Pr.base.ref -cne 'master' -or
        $Pr.base.repo.full_name -ne $env:LAB_REPOSITORY -or
        $Pr.head.repo.full_name -ne $env:LAB_REPOSITORY -or $Pr.head.sha -cne $env:HEAD_SHA) {
        throw 'Expected an open, non-draft same-repository PR targeting master at the requested head.'
    }
    $latest = @{}
    foreach ($r in ($Reviews | Sort-Object { [long]$_.id })) {
        if ($r.state -in @('APPROVED','CHANGES_REQUESTED','DISMISSED')) { $latest[[string]$r.user.id] = $r }
    }
    $approved = $false
    foreach ($r in $latest.Values) {
        if ($r.state -eq 'CHANGES_REQUESTED') { throw 'Outstanding changes requested.' }
        if ($r.state -eq 'APPROVED' -and $r.commit_id -ceq $env:HEAD_SHA -and
            [string]$r.user.id -in ($env:LAB_REVIEWER_IDS -split ',') -and $r.user.id -ne $Pr.user.id) {
            $approved = $true
        }
    }
    if (!$approved) { throw 'No current independent lab-owner approval of this exact commit.' }
}

function Confirm-ReviewedHead {
    Assert-Inputs
    $uri = "https://api.github.com/repos/$env:LAB_REPOSITORY/pulls/$env:PR_NUMBER"
    $opts = @{ Headers = @{ Accept = 'application/vnd.github+json'; 'User-Agent' = 'sample-lab-control' }
        MaximumRedirection = 0; TimeoutSec = 20; Verbose = $false; Debug = $false }
    # Read-only anonymous calls: this lab supports public repositories only.
    $reviews = @()
    for ($page = 1; $page -le 10; $page++) {
        $batch = Invoke-RestMethod "$uri/reviews?per_page=100&page=$page" @opts
        $reviews += $batch
        if ($batch.Count -lt 100) { break }
        if ($page -eq 10) { throw 'Review pagination limit; cannot establish review state.' }
    }
    Assert-ReviewedHead (Invoke-RestMethod $uri @opts) $reviews
}
