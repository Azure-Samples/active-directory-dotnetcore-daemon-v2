#requires -Version 7.2
# No NuGet, GitHub, tenant, App installation, test framework download or commits.
. "$PSScriptRoot/Maintenance.ps1"
$passed = 0
function Case($Name, $Test) {
    & $Test
    $script:passed++
    Write-Host "PASS $Name"
}
function Check($Condition, $Message) { if (!$Condition) { throw $Message } }
function Rejects($Code, $Expected) {
    try { & $Code | Out-Null } catch {
        if ($_.Exception.Message -like "*$Expected*") { return }
        throw
    }
    throw "Expected failure containing: $Expected"
}

$inventory = @(Get-Inventory)
Case 'discover direct identity references, not bundled project as a package' {
    Check ($inventory.Count -eq 10 -and @($inventory.path | Sort-Object -Unique).Count -eq 9) 'Unexpected inventory.'
    Check (@($inventory | Where-Object path -Like '*/Microsoft.Identity.Web.Future/*').Count -eq 2) 'Support project references omitted.'
    Check ('Microsoft.Identity.Web.Future' -notin $inventory.id) 'ProjectReference misidentified as release.'
}

$sha = Git rev-parse HEAD
$latest = { param($id) [ordered]@{ id = $id; version = '20.0.0' } }
Case 'all references at latest verified stable skip without scanning open PRs' {
    $current = @{ path = $Projects[0]; id = 'Microsoft.Identity.Web.GraphServiceClient'; current = '20.0.0' }
    $noop = New-Plan @($current) $sha $latest { throw 'Unexpected overlap request.' }
    Check ($noop.state -ceq 'current' -and !$noop.edits.Count) 'Expected no-op.'
}
Case 'an ahead-of-feed reference blocks the entire plan, even with another eligible update' {
    $refs = @(
        @{ path = $Projects[0]; id = 'Microsoft.Identity.Web.GraphServiceClient'; current = '19.9.9' }
        @{ path = $Projects[1]; id = 'Microsoft.Identity.Web'; current = '20.0.1' }
    )
    Rejects { New-Plan $refs $sha $latest { throw 'Unexpected overlap request.' } } 'ahead of latest verified stable 20.0.0'
}
Case 'one overlapping project suppresses the entire coordinated candidate' {
    $plan = New-Plan $inventory $sha $latest { param($paths) $Projects[0] -cin $paths }
    Check ($plan.state -ceq 'overlap') 'Expected overlap skip.'
}
Case 'missing evidence fails closed' {
    Rejects { New-Plan $inventory $sha { throw 'Feed offline.' } { $false } } 'Feed offline'
}

function Archive($Id, $Repo, $Framework) {
    $stream = [IO.MemoryStream]::new()
    $zip = [IO.Compression.ZipArchive]::new($stream, 'Create', $true)
    try {
        $writer = [IO.StreamWriter]::new($zip.CreateEntry("$Id.nuspec").Open())
        $writer.Write("<package><metadata><id>$Id</id><version>4.10.0</version><repository url=`"https://github.com/$Repo`" commit=`"$('a'*40)`"/><dependencies><group targetFramework=`"$Framework`"/></dependencies></metadata></package>")
        $writer.Dispose()
        $null = $zip.CreateEntry("lib/$Framework/sample.dll")
    } finally { $zip.Dispose() }
    try { ,$stream.ToArray() } finally { $stream.Dispose() }
}
Case 'listed stable release, archive, source and supported assets must agree' {
    function Get-NuGetJson($Uri) {
        if ($Uri.EndsWith('/index.json')) { return @{ versions = @('4.2.0','4.10.0','5.0.0','6.0.0-preview') } }
        @{ listed = !$Uri.EndsWith('/5.0.0.json') }
    }
    function Get-NuGetBytes($Uri) { ,(Archive $id $repo $tfm) }
    function Get-GitHub($Path) { @{ sha = $returnedCommit } }
    $returnedCommit = 'a'*40
    $id = 'Microsoft.Identity.Web'
    $repo = $Sources[$id]
    $tfm = 'net8.0'
    $e = Get-PackageEvidence $id
    Check ($e.version -ceq '4.10.0' -and $e.source.EndsWith($returnedCommit) -and $e.sha512.Length -eq 88) 'Invalid release evidence.'
    $returnedCommit = 'b'*40
    Rejects { Get-PackageEvidence $id } 'Source commit unavailable'
    $tfm = 'net10.0'
    Rejects { Get-PackageEvidence $id } 'migration requires'
    $repo = 'example/not-the-maintainer'
    Rejects { Get-PackageEvidence $id } 'Unverified package/source'
}
Case 'PR file pagination includes renamed paths and blocks incomplete coverage' {
    $pr = [pscustomobject]@{ number = 7; changed_files = 101; head = @{sha = 'h'}; base = @{sha = 'b'} }
    function Get-GitHub($path) {
        if ($path -match 'pulls\?') { return ,@($pr) }
        if ($path -match '/files\?.*page=1$') { return ,@((1..100) | ForEach-Object { [pscustomobject]@{ filename = "$_.txt" } }) }
        if ($path -match '/files\?') {
            if ($missing) { return ,@() }
            return ,@([pscustomobject]@{filename = 'renamed'; previous_filename = $Projects[0]})
        }
        $pr
    }
    $missing = $false
    Check (Test-Overlap $TestFork master @($Projects[0])) 'Rename not detected.'
    Check (!(Test-Overlap $TestFork master @('other'))) 'Unexpected overlap.'
    $missing = $true
    Rejects { Test-Overlap $TestFork master @('other') } 'Incomplete PR file list'
}
Case 'only canonical upstream or separately opted-in authorized fork' {
    Assert-Target $Upstream $false ''
    Assert-Target $TestFork $true 'true'
    Rejects { Assert-Target $TestFork $true 'false' } 'not authorized'
    Rejects { Assert-Target $TestFork $false 'true' } 'not authorized'
    Rejects { Assert-Target 'example/active-directory-dotnetcore-daemon-v2' $true 'true' } 'not authorized'
    Assert-App $Upstream 'id4s-sample-maintenance-automation' ''
    Assert-App $TestFork 'isolated-test-app' 'isolated-test-app'
    Rejects { Assert-App $TestFork 'id4s-sample-maintenance-automation' 'id4s-sample-maintenance-automation' } 'Unexpected App'
    Rejects { Assert-App $TestFork 'unreviewed-app' 'isolated-test-app' } 'Unexpected App'
}
Case 'base drift and non-default dispatch are rejected' {
    function Get-GitHub($path) {
        if ($path -like '*/git/ref/*') { return @{object = @{sha = $tip}} }
        @{full_name = $Upstream; fork = $false; default_branch = 'master'}
    }
    $keys = 'GITHUB_REPOSITORY','GITHUB_EVENT_NAME','GITHUB_REF','GITHUB_SHA'
    $saved = @{}; foreach ($key in $keys) { $saved[$key] = [Environment]::GetEnvironmentVariable($key) }
    try {
        $env:GITHUB_REPOSITORY = $Upstream; $env:GITHUB_EVENT_NAME = 'workflow_dispatch'
        $env:GITHUB_REF = 'refs/heads/master'; $env:GITHUB_SHA = $sha; $tip = $sha
        Assert-Base
        $tip = 'd'*40; Rejects { Assert-Base } 'Base moved'
        $env:GITHUB_REF = 'refs/heads/topic'; Rejects { Assert-Base } 'Not the trusted default'
    } finally { foreach ($key in $keys) { [Environment]::SetEnvironmentVariable($key, $saved[$key]) } }
}
Case 'bounded implementer + independent validator reject altered bytes, version, path or duplicate references' {
    $ref = $inventory[0]
    $edit = @{path = $ref.path; id = $ref.id; from = $ref.current; to = '20.0.0'}
    $before = (Read-Project $ref.path).raw
    $after = New-ProjectCandidate $ref.path $before @($edit)
    Assert-ProjectCandidate $before $after @($edit)
    Rejects { Assert-ProjectCandidate $before ($after.Replace('net8.0','net10.0')) @($edit) } 'Non-version changes'
    Rejects { Assert-ProjectCandidate $before ($after.Replace('20.0.0','20.0.1')) @($edit) } 'Expected target version'
    Rejects { New-ProjectCandidate $ref.path ($before + $before) @($edit) } 'ambiguous'
    $edit.to = $ref.current; Rejects { New-ProjectCandidate $ref.path $before @($edit) } 'Invalid proposed edit'
    $edit.path = '../outside'; Rejects { New-ProjectCandidate $edit.path $before @($edit) } 'Invalid proposed edit'
}
Case 'clean local checkout produces identical tree twice; unrelated or invalid state cannot be staged' {
    $fixture = Join-Path $PSScriptRoot ('.fixture-' + [guid]::NewGuid().ToString('N'))
    try {
        Git clone --quiet --local --no-hardlinks --no-checkout -c core.longpaths=true -- . $fixture
        Push-Location $fixture
        try {
            Git checkout --quiet --detach $sha
            $plan = New-Plan @(Get-Inventory) $sha $latest { $false }
            $json = ConvertTo-Compact $plan
            $tree = Set-Candidate ($json | ConvertFrom-Json -AsHashtable)
            Check ($tree -cmatch '^[0-9a-f]{40}$') 'Candidate tree missing.'
            Rejects { Set-Candidate $plan } 'baseline/state'
            Git restore --source=HEAD --staged --worktree -- .
            Check ((Set-Candidate $plan) -ceq $tree) 'Non-deterministic candidate.'
            Git restore --source=HEAD --staged --worktree -- .
            $plan.edits[0].path = 'README.md'; Rejects { Set-Candidate $plan } 'outside reviewed catalog'
            $edit = $plan.edits[1]
            $obj = Join-Path (Split-Path $edit.path) 'obj'
            $null = New-Item -ItemType Directory -Force $obj
            $key = "$($edit.id)/$($edit.to)"
            $assets = @{ targets = @{ 'net8.0' = @{ $key = @{} } }; libraries = @{ $key = @{sha512 = 'verified-hash'} } }
            Set-Content -LiteralPath (Join-Path $obj 'project.assets.json') -Value (ConvertTo-Compact $assets)
            $evidence = @{ edits = @($edit); evidence = @{ $edit.id = @{sha512 = 'verified-hash'} } }
            Assert-Restored $evidence
            $evidence.evidence[$edit.id].sha512 = 'wrong-hash'
            Rejects { Assert-Restored $evidence } 'Resolved assets differ'
        } finally { Pop-Location }
    } finally { if (Test-Path -LiteralPath $fixture) { Remove-Item -LiteralPath $fixture -Force -Recurse } }
}
Write-Host "$passed offline cases passed."
