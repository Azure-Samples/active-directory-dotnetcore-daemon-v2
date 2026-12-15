#requires -Version 7.2
param([Parameter(Mandatory)][ValidateSet('plan','candidate','validate','build','prepare','recheck','publish')][string]$Mode)
. "$PSScriptRoot/Maintenance.ps1"

function Output($Name, $Value) { Add-Content -LiteralPath $env:GITHUB_OUTPUT -Value "$Name=$Value" }
function Summary($Text) { Add-Content -LiteralPath $env:GITHUB_STEP_SUMMARY -Value $Text }
function Assert-Tree($Actual) {
    if ($env:CANDIDATE_TREE -cnotmatch '^[a-f0-9]{40}$' -or $Actual -cne $env:CANDIDATE_TREE) {
        throw 'Candidate did not reproduce the independently checked Git tree.'
    }
}
function Check-Publication {
    if (Test-Overlap $env:GITHUB_REPOSITORY $env:GITHUB_REF_NAME @($plan.edits.path)) {
        Summary 'SKIP: a new overlapping PR exists.'
        return $false
    }
    Assert-Base -Committed
    return $true
}

if ($Mode -eq 'plan') {
    try { $plan = Get-LivePlan } catch { Summary "BLOCKED: evidence, trust or compatibility check failed."; throw }
    Summary "Planner: **$($plan.state)** ($($plan.edits.Count) direct references needing change)."
    Output state $plan.state
    if ($plan.state -ceq 'ready') { Output plan (ConvertTo-Compact $plan) }
    return
}
$plan = ConvertFrom-Json -AsHashtable -InputObject $env:PLAN_JSON
$branch = "maintenance/dependencies-$env:GITHUB_RUN_ID-$env:GITHUB_RUN_ATTEMPT"
switch ($Mode) {
    candidate {
        Output tree (Set-Candidate $plan)
    }
    validate {
        $fresh = Get-LivePlan
        if ($fresh.state -ceq 'overlap') { Summary 'SKIP: overlapping PR appeared.'; return }
        if ((ConvertTo-Compact $fresh) -cne $env:PLAN_JSON) { throw 'Evidence/plan drift; dispatch again.' }
        Assert-Tree (Set-Candidate $fresh)
        Output build true
    }
    build {
        Assert-Tree (Git write-tree)
        Git diff --exit-code
        if (Test-Path global.json) { throw 'Review SDK selection policy.' }
        # Pin the SDK, not just the target framework; hosted images also contain newer SDKs.
        & dotnet new globaljson --sdk-version 8.0.100 --roll-forward latestFeature
        if ($LASTEXITCODE -or (& dotnet --version) -notmatch '^8\.0\.') { throw '.NET 8 SDK required.' }
        foreach ($project in $Projects) {
            & dotnet build $project --configuration Release --nologo '-p:WarningsAsErrors=NU1701'
            if ($LASTEXITCODE) { throw "Candidate build failed: $project" }
        }
        Assert-Restored $plan
        Git diff --exit-code
        Assert-Tree (Git write-tree)
        Summary 'PASS: offline harness tests, reproduced bounded candidate, verified package hashes, and .NET 8 Release builds of all nine sample projects. Live authentication: NOT RUN.'
        Output tree (Git write-tree)
        Output ready true
    }
    prepare {
        # Clean checkout of the trusted dispatch SHA. No patches, candidate scripts or build artifacts.
        Assert-Base
        $slug = if ($env:GITHUB_REPOSITORY -ceq $Upstream) { 'id4s-sample-maintenance-automation' } else { $env:FORK_APP_SLUG }
        Assert-App $env:GITHUB_REPOSITORY $slug $env:FORK_APP_SLUG
        $bot = Get-GitHub "users/$([uri]::EscapeDataString("${slug}[bot]"))"
        if ($bot.login -cne "${slug}[bot]" -or $bot.id -notmatch '^[1-9]\d*$') { throw 'Cannot verify bot identity.' }
        Assert-Tree (Set-Candidate $plan)
        Git -c "user.name=$($bot.login)" -c "user.email=$($bot.id)+$($bot.login)@users.noreply.github.com" commit -m 'Update direct sample identity dependencies' -m 'Co-authored-by: Copilot <223556219+Copilot@users.noreply.github.com>'
        Assert-Tree (Git rev-parse 'HEAD^{tree}')
        $head = Git rev-parse HEAD
        $versions = @($plan.edits | ForEach-Object { "* ``$($_.path)``: ``$($_.id)`` $($_.from) → $($_.to)" }) -join "`n"
        $links = @($plan.edits.id | Sort-Object -Unique | ForEach-Object {
            $ev = $plan.evidence[$_]
            "* ${_}: [listed release]($($ev.registration)), [package]($($ev.package)), [source]($($ev.source))"
        }) -join "`n"
        $tests = "pwsh -NoProfile -File build/maintenance/Test-Maintenance.ps1  # passed`n" +
            (@($Projects | ForEach-Object { "dotnet build $_ --configuration Release --nologo -p:WarningsAsErrors=NU1701  # passed" }) -join "`n")
        $body = [IO.File]::ReadAllText((Resolve-Path '.github/PULL_REQUEST_TEMPLATE.md')).Replace("`r`n", "`n")
        $body = $body.Replace('* ...', '* Review source evidence and the exact-head CI results before merging.')
        $purpose = $body.IndexOf('* Review', [StringComparison]::Ordinal)
        if ($purpose -lt 0) { throw 'PR template changed; review publisher.' }
        $body = $body.Insert($purpose, "$versions`n`n")
        $body = $body.Replace('[ ] Other... Please describe:', '[x] Other: dependency maintenance')
        $body = $body.Replace('[repo-address]', "https://github.com/$env:GITHUB_REPOSITORY.git").Replace('[repo-name]', ($env:GITHUB_REPOSITORY -split '/')[1]).Replace('[branch-name]', $head).Replace("`nnpm install`n", "`n")
        $body = $body.Replace("```````n``````", "```````n$tests`n``````")
        $body += "`n$links`n`nValidated candidate: ``$head``. Breaking behavior requires maintainer review. Functional/live CI pending; no automated approval, merge or repair.`n"
        [IO.File]::WriteAllText((Join-Path $env:RUNNER_TEMP 'maintenance-pr-body.md'), $body)
    }
    recheck {
        if (Check-Publication) { Output publish true }
    }
    publish {
        Assert-App $env:GITHUB_REPOSITORY $env:APP_SLUG $env:FORK_APP_SLUG
        if ($env:INSTALLATION_ID -notmatch '^[1-9]\d*$' -or
            !$env:GH_TOKEN -or !$env:READ_TOKEN) { throw 'Expected verified repository-scoped App installation and separate read token.' }
        Assert-Tree (Git rev-parse 'HEAD^{tree}')
        if (!(Check-Publication)) { return }
        $remote = "https://github.com/$env:GITHUB_REPOSITORY.git"
        Git -c credential.helper= -c 'credential.helper=!gh auth git-credential' push "--force-with-lease=refs/heads/${branch}:" $remote "HEAD:refs/heads/$branch"
        # GitHub has no atomic push+PR operation. A race here leaves a disposable branch, not a stale PR.
        $remoteHead = Get-GitHub "repos/$env:GITHUB_REPOSITORY/git/ref/heads/$branch"
        if ($remoteHead.object.sha -cne (Git rev-parse HEAD)) { throw 'Unexpected pushed branch tip; inspect manually.' }
        if (!(Check-Publication)) { Summary "Branch pushed without PR: $branch"; return }
        $request = [ordered]@{
            title = 'Update direct sample identity dependencies'; head = $branch; base = $env:GITHUB_REF_NAME; draft = $true
            body = [IO.File]::ReadAllText((Join-Path $env:RUNNER_TEMP 'maintenance-pr-body.md'))
        }
        $pr = Invoke-RestMethod -Method Post -Uri "https://api.github.com/repos/$env:GITHUB_REPOSITORY/pulls" `
            -Headers @{ Authorization = "Bearer $env:GH_TOKEN"; Accept = 'application/vnd.github+json' } `
            -ContentType 'application/json' -MaximumRedirection 0 -TimeoutSec 30 -Body (ConvertTo-Compact $request)
        if ($pr.head.sha -cne (Git rev-parse HEAD) -or $pr.head.repo.full_name -cne $env:GITHUB_REPOSITORY -or
            $pr.base.repo.full_name -cne $env:GITHUB_REPOSITORY -or $pr.user.login -cne "$env:APP_SLUG[bot]") {
            throw 'Unexpected published PR metadata; manual inspection required.'
        }
        Summary "Published $($pr.html_url) at ``$($pr.head.sha)`` with verified App installation $env:INSTALLATION_ID."
    }
}
