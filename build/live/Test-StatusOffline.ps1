# No live calls, credentials, or GitHub/Azure login. Exercise the same three entry points as Actions.
$ErrorActionPreference = 'Stop'
& {
    . (Join-Path $PSScriptRoot 'Live-Status.ps1')
    $env:LAB_REPOSITORY = $env:GITHUB_REPOSITORY = 'example/lab'
    $env:GITHUB_EVENT_NAME = 'workflow_dispatch'; $env:GITHUB_REF = 'refs/heads/master'
    $env:HEAD_SHA = 'a' * 40; $env:ADO_CONTROL_SHA = 'c' * 40
    $env:GITHUB_RUN_ID = '123'; $env:GITHUB_RUN_ATTEMPT = '1'; $env:PR_NUMBER = '10'
    $env:LAB_REVIEWER_IDS = '100'; $env:ADO_PIPELINE='17'; $env:ADO_ORG='lab'
    $env:ADO_PROJECT = $env:ADO_CLIENT = $env:ADO_TENANT = '00000000-0000-0000-0000-000000000001'
    $env:GITHUB_OUTPUT = Join-Path (Get-Location) ('.fixture-' + [guid]::NewGuid().ToString('N'))
    $run = @{id=75; pipeline=@{id=17}; resources=@{repositories=@{self=@{refName='refs/heads/master';version=$env:ADO_CONTROL_SHA}}}
        templateParameters=@{prNumber='10';headSha=$env:HEAD_SHA}; state='completed'; result='succeeded'}
    $timeline = @{records=@(@{type='Stage';name='Review';state='completed';result='succeeded'},
                            @{type='Stage';name='Live';state='completed';result='succeeded'})}
    $runs = @{value=@(@{id=80;name='Todo API app-only live';state='Completed';build=@{id=75}})}
    $results = @{value=@(@{testCaseTitle='allowed-role';state='Completed';outcome='Passed'},
                         @{testCaseTitle='denied-role';state='Completed';outcome='Passed'})}
    $pr = @{head=@{sha=$env:HEAD_SHA;repo=@{full_name=$env:LAB_REPOSITORY}};
        base=@{ref='master';repo=@{full_name=$env:LAB_REPOSITORY}};state='open'}
    $fixtureState = @{last=$null; queueCount=0; reviewed=$true}
    function Confirm-ReviewedHead { if (!$fixtureState.reviewed) { throw 'Fixture no longer approved.' } }
    function Get-AzureToken { return 'mock-azure-only' }
    function Invoke-StatusApi($Uri,$Headers,$Json) {
        switch -Wildcard ($Uri) {
            'https://api.github.com/repos/example/lab/pulls/10' { return $pr }
            'https://api.github.com/repos/example/lab/statuses/*' {
                if ($Uri -cne "https://api.github.com/repos/example/lab/statuses/$env:HEAD_SHA" -or
                    $Json.context -cne 'sample-live/todo-app-only') { throw 'Wrong status target.' }
                $fixtureState.last=$Json; return
            }
            '*/pipelines/17/runs?api-version=7.1' {
                if ($Json.resources.repositories.self.version -cne $env:ADO_CONTROL_SHA -or
                    $Json.resources.repositories.self.refName -cne 'refs/heads/master' -or
                    $Json.templateParameters.headSha -cne $env:HEAD_SHA -or $Json.templateParameters.prNumber -cne '10') {
                    throw 'Wrong queue request.'
                }
                $fixtureState.queueCount++; return @{id=75}
            }
            '*/pipelines/17/runs/75?api-version=7.1' { return $run }
            '*/build/builds/75/timeline?api-version=7.1' { return $timeline }
            '*/test/runs?buildUri=*%2F75&*' { return $runs }
            '*/test/runs/80/results?*' { return $results }
            default { throw 'Unexpected HTTP call.' }
        }
    }
    function Should-Fail([scriptblock]$Action) {
        try { & $Action } catch { return }
        throw 'Expected a rejection.'
    }
    try {
        $Mode='Bind'; Invoke-Relay
        if ($fixtureState.last.state -cne 'error' -or $fixtureState.queueCount -ne 0) { throw 'Fail-closed initial state missing.' }
        $pr.head.sha='b' * 40; Should-Fail { Invoke-Relay }; $pr.head.sha=$env:HEAD_SHA
        $Mode='Verify'; Invoke-Relay
        if ((Get-Content $env:GITHUB_OUTPUT) -join ',' -cne 'azure_run=75,state=success') { throw 'Invalid outputs.' }
        if ($fixtureState.queueCount -ne 1) { throw 'More than one Azure run queued.' }
        $Mode='Finish'; $env:VERIFY_OUTCOME='success'; $env:VERIFIED_STATE='success'; $env:BOUND_RUN='75'; Invoke-Relay
        if ($fixtureState.last.state -cne 'success' -or $fixtureState.last.target_url -cnotlike '*buildId=75') { throw 'No exact-head success.' }
        $fixtureState.reviewed=$false; Should-Fail { Invoke-Relay }; $fixtureState.reviewed=$true
        if ($fixtureState.last.state -cne 'error') { throw 'Stale approval passed.' }
        $env:VERIFY_OUTCOME='cancelled'; Should-Fail { Invoke-Relay }
        if ($fixtureState.last.state -cne 'error') { throw 'Cancelled job passed.' }
        $run.result='failed'
        if ((Invoke-AzureValidation) -cne 'failure') { throw 'Azure failure did not propagate.' }
        $env:VERIFY_OUTCOME='success'; $env:VERIFIED_STATE='failure'; Should-Fail { Invoke-Relay }
        if ($fixtureState.last.state -cne 'failure') { throw 'No exact-head terminal failure.' }
        $run.result='canceled'; Should-Fail { Invoke-AzureValidation }; $run.result='succeeded'
        $run.resources.repositories.self.version='d' * 40; Should-Fail { Assert-RunBinding $run '75' }
        $run.resources.repositories.self.version=$env:ADO_CONTROL_SHA
        $run.templateParameters.headSha='d' * 40; Should-Fail { Assert-RunBinding $run '75' }
        $timeline.records[1].result='skipped'; Should-Fail { Assert-TestEvidence $timeline $runs $results '75' }
        $timeline.records[1].result='succeeded'
        $runs.value[0].build.id=99; Should-Fail { Assert-TestEvidence $timeline $runs $results '75' }; $runs.value[0].build.id=75
        $results.value[1].outcome='Failed'; Should-Fail { Assert-TestEvidence $timeline $runs $results '75' }
        $results.value[1].outcome='Passed'; $results.value[1].testCaseTitle='allowed-role'
        Should-Fail { Assert-TestEvidence $timeline $runs $results '75' }
        $results.value=@(); Should-Fail { Assert-TestEvidence $timeline $runs $results '75' }
        Write-Host 'Offline exact-head status, Azure binding, terminal outcome and test evidence fixtures passed.'
    } finally { if (Test-Path -LiteralPath $env:GITHUB_OUTPUT) { Remove-Item -LiteralPath $env:GITHUB_OUTPUT } }
}
