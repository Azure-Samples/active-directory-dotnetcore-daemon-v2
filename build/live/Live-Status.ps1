param([ValidateSet('Bind','Verify','Finish')][string]$Mode)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
. (Join-Path $PSScriptRoot 'Review.ps1')

function Assert-RelayConfig {
    Assert-Inputs
    if ($env:LAB_REPOSITORY -cne $env:GITHUB_REPOSITORY -or $env:GITHUB_REF -cne 'refs/heads/master' -or
        $env:GITHUB_EVENT_NAME -cne 'workflow_dispatch' -or $env:GITHUB_RUN_ID -notmatch '^[1-9][0-9]*$' -or
        $env:GITHUB_RUN_ATTEMPT -notmatch '^[1-9][0-9]*$') { throw 'Untrusted dispatch.' }
}

function Assert-AzureConfig {
    if ($env:ADO_ORG -notmatch '^[a-z0-9][a-z0-9-]{0,49}$' -or $env:ADO_PIPELINE -notmatch '^[1-9][0-9]{0,9}$' -or
        $env:ADO_CONTROL_SHA -cnotmatch '^[a-f0-9]{40}$') { throw 'Invalid protected Azure configuration.' }
    foreach ($id in @($env:ADO_PROJECT,$env:ADO_CLIENT,$env:ADO_TENANT)) {
        if ($id -notmatch '^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$') { throw 'Invalid protected identifier.' }
    }
}

function Invoke-StatusApi($Uri, [hashtable]$Headers, $Json) {
    $argsHttp = @{ Uri=$Uri; Headers=$Headers; MaximumRedirection=0; TimeoutSec=20; Verbose=$false; Debug=$false }
    if ($null -ne $Json) {
        return Invoke-RestMethod @argsHttp -Method Post -ContentType 'application/json' -Body ($Json | ConvertTo-Json -Depth 10 -Compress)
    }
    return Invoke-RestMethod @argsHttp
}

function Get-AzureToken {
    # Exchange Actions OIDC for the Azure DevOps resource. No Azure subscription or PAT required.
    $oidc = Invoke-StatusApi "$env:ACTIONS_ID_TOKEN_REQUEST_URL&audience=api%3A%2F%2FAzureADTokenExchange" `
        @{ Authorization="Bearer $env:ACTIONS_ID_TOKEN_REQUEST_TOKEN" } $null
    $body = @{ client_id=$env:ADO_CLIENT; grant_type='client_credentials'
        client_assertion_type='urn:ietf:params:oauth:client-assertion-type:jwt-bearer'
        client_assertion=$oidc.value; scope='499b84ac-1321-427f-aa17-267ca6975798/.default' }
    (Invoke-RestMethod "https://login.microsoftonline.com/$env:ADO_TENANT/oauth2/v2.0/token" -Method Post `
        -Body $body -MaximumRedirection 0 -TimeoutSec 20 -Verbose:$false -Debug:$false).access_token
}

function Write-CommitStatus($State, $Description, $RunId) {
    $target = "https://github.com/$env:LAB_REPOSITORY/actions/runs/$env:GITHUB_RUN_ID/attempts/$env:GITHUB_RUN_ATTEMPT"
    if ($RunId -match '^[1-9][0-9]*$') {
        Assert-AzureConfig
        $target = "https://dev.azure.com/$env:ADO_ORG/$env:ADO_PROJECT/_build/results?buildId=$RunId"
    }
    $payload = @{ state=$State; context='sample-live/todo-app-only'; description=$Description; target_url=$target }
    $null = Invoke-StatusApi "https://api.github.com/repos/$env:LAB_REPOSITORY/statuses/$env:HEAD_SHA" `
        @{ Authorization="Bearer $env:STATUS_TOKEN"; Accept='application/vnd.github+json' } $payload
}

function Assert-RunBinding($Run, $Id) {
    if ([string]$Run.id -cne $Id -or [string]$Run.pipeline.id -cne $env:ADO_PIPELINE -or
        $Run.resources.repositories.self.refName -cne 'refs/heads/master' -or
        $Run.resources.repositories.self.version -cne $env:ADO_CONTROL_SHA -or
        [string]$Run.templateParameters.prNumber -cne $env:PR_NUMBER -or
        $Run.templateParameters.headSha -cne $env:HEAD_SHA) { throw 'Azure run binding mismatch.' }
}

function Assert-TestEvidence($Timeline, $Runs, $Results, $BuildId) {
    foreach ($name in @('Review','Live')) {
        $stages = @($Timeline.records | Where-Object { $_.type -ceq 'Stage' -and $_.name -ceq $name })
        if ($stages.Count -ne 1 -or $stages[0].state -ne 'completed' -or $stages[0].result -ne 'succeeded') {
            throw 'Missing or unsuccessful stage.'
        }
    }
    $list = @($Runs.value)
    if ($list.Count -ne 1 -or $list[0].name -cne 'Todo API app-only live' -or $list[0].state -ne 'Completed' -or
        [string]$list[0].build.id -cne $BuildId) { throw 'Unexpected test run.' }
    $seen = @()
    foreach ($r in $Results.value) {
        if ($r.state -ne 'Completed' -or $r.outcome -ne 'Passed') { throw 'Required test did not pass.' }
        $seen += $r.testCaseTitle
    }
    if ((($seen | Sort-Object) -join ',') -cne 'allowed-role,denied-role' -or $seen.Count -ne 2) {
        throw 'Missing, duplicate or unexpected test.'
    }
}

function Invoke-AzureValidation {
    Assert-AzureConfig
    Confirm-ReviewedHead
    $root = "https://dev.azure.com/$env:ADO_ORG/$env:ADO_PROJECT/_apis"
    $url = "$root/pipelines/$env:ADO_PIPELINE/runs"
    $auth = @{ Authorization="Bearer $(Get-AzureToken)" }
    $request = @{ resources=@{ repositories=@{ self=@{ refName='refs/heads/master'; version=$env:ADO_CONTROL_SHA } } }
        templateParameters=@{ prNumber=$env:PR_NUMBER; headSha=$env:HEAD_SHA } }
    $queued = Invoke-StatusApi "${url}?api-version=7.1" $auth $request
    $id = [string]$queued.id
    if ($id -notmatch '^[1-9][0-9]*$') { throw 'Invalid Azure run ID.' }
    "azure_run=$id" >> $env:GITHUB_OUTPUT
    Write-Host "Bound Azure run $id to the requested PR head."
    $deadline = [DateTimeOffset]::UtcNow.AddMinutes(40)
    do {
        $run = Invoke-StatusApi "$url/${id}?api-version=7.1" $auth $null
        if ($run.state -eq 'completed') { break }
        if ([DateTimeOffset]::UtcNow -ge $deadline) { throw 'Approval or run timed out.' }
        Start-Sleep 20
    } while ($true)
    Assert-RunBinding $run $id
    if ($run.result -ceq 'failed') { return 'failure' }
    if ($run.result -cne 'succeeded') { throw 'Azure run did not succeed.' }
    $timeline = Invoke-StatusApi "$root/build/builds/$id/timeline?api-version=7.1" $auth $null
    $runs = Invoke-StatusApi "$root/test/runs?buildUri=vstfs%3A%2F%2F%2FBuild%2FBuild%2F$id&includeRunDetails=true&%24top=2&api-version=7.1" $auth $null
    if (@($runs.value).Count -ne 1 -or [string]$runs.value[0].id -notmatch '^[1-9][0-9]*$') { throw 'Missing unique bound test run.' }
    $results = Invoke-StatusApi "$root/test/runs/$($runs.value[0].id)/results?%24top=3&api-version=7.1" $auth $null
    Assert-TestEvidence $timeline $runs $results $id
    return 'success'
}

function Invoke-Relay {
    Assert-RelayConfig
    switch ($Mode) {
        'Bind' {
            $pr = Invoke-StatusApi "https://api.github.com/repos/$env:LAB_REPOSITORY/pulls/$env:PR_NUMBER" @{} $null
            if ($pr.head.sha -cne $env:HEAD_SHA -or $pr.head.repo.full_name -ne $env:LAB_REPOSITORY -or
                $pr.base.repo.full_name -ne $env:LAB_REPOSITORY -or $pr.base.ref -cne 'master' -or $pr.state -ne 'open') {
                throw 'Requested SHA is not this PR head.'
            }
            # Intentionally terminal, not pending: forced runner loss must never strand a pending status
            # or leave an old green status active. Only verified evidence can overwrite this with green.
            Write-CommitStatus 'error' 'Not verified: protected validation running or interrupted.' ''
        }
        'Verify' {
            $state = Invoke-AzureValidation
            "state=$state" >> $env:GITHUB_OUTPUT
        }
        'Finish' {
            $state = 'error'
            if ($env:VERIFY_OUTCOME -ceq 'success' -and $env:VERIFIED_STATE -cin @('success','failure')) {
                $state = $env:VERIFIED_STATE
            }
            if ($state -eq 'success') {
                try { Confirm-ReviewedHead } catch { $state = 'error' }
            }
            $descriptions = @{success='Both protected Todo app-only cases passed.'; failure='Protected Azure run failed.'
                error='Protected validation blocked, incomplete, cancelled or stale.'}
            Write-CommitStatus $state $descriptions[$state] $env:BOUND_RUN
            if ($state -ne 'success') { throw 'Protected status is not successful.' }
        }
    }
}

if ($MyInvocation.InvocationName -ne '.') {
    try { Invoke-Relay } catch { throw "Protected status $Mode failed. Inspect the bound run and protected configuration." }
}
