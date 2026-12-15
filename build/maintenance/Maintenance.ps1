#requires -Version 7.2
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$Utf8 = [Text.UTF8Encoding]::new($false, $true)
$Upstream = 'Azure-Samples/active-directory-dotnetcore-daemon-v2'
$TestFork = 'hossnrabbit/active-directory-dotnetcore-daemon-v2'
$Sources = @{
    'Microsoft.Identity.Web' = 'AzureAD/microsoft-identity-web'
    'Microsoft.Identity.Web.DownstreamApi' = 'AzureAD/microsoft-identity-web'
    'Microsoft.Identity.Web.GraphServiceClient' = 'AzureAD/microsoft-identity-web'
    'Microsoft.Identity.Web.TokenAcquisition' = 'AzureAD/microsoft-identity-web'
    'Microsoft.IdentityModel.Protocols.SignedHttpRequest' = 'AzureAD/azure-activedirectory-identitymodel-extensions-for-dotnet'
}
$Projects = @(
    '1-Call-MSGraph/daemon-console/daemon-console.csproj'
    '2-Call-OwnApi/TodoList-WebApi/TodoList-WebApi.csproj'
    '2-Call-OwnApi/daemon-console/Daemon-Console.csproj'
    '4-Call-OwnApi-Pop/Microsoft.Identity.Web.Future/Microsoft.Identity.Web.Future.csproj'
    '4-Call-OwnApi-Pop/TodoList-WebApi/TodoList-WebApi.csproj'
    '4-Call-OwnApi-Pop/daemon-console/Daemon-Console.csproj'
    '5-Call-MSGraph-ManagedIdentity/daemon-console/Daemon-Console.csproj'
    '6-Call-OwnApi-ManagedIdentity/TodoList-WebApi/TodoList-WebApi.csproj'
    '6-Call-OwnApi-ManagedIdentity/daemon-console/Daemon-Console.csproj'
)

function Git {
    $result = & (Get-Command git -CommandType Application | Select-Object -First 1).Source @args
    if ($LASTEXITCODE) { throw "Git command failed ($LASTEXITCODE)." }
    $result
}

function Assert-EqualSet($Expected, $Actual, $Message) {
    if (@($Expected).Count -ne @($Actual).Count -or
        (@($Expected | Where-Object { $_ -cnotin $Actual }).Count)) { throw $Message }
}

function Read-Project($Path) {
    $raw = $Utf8.GetString([IO.File]::ReadAllBytes((Resolve-Path -LiteralPath $Path)))
    $xml = [xml]($raw.TrimStart([char]0xfeff))
    $tfms = @($xml.SelectNodes('//TargetFramework|//TargetFrameworks'))
    if ($tfms.Count -ne 1 -or $tfms[0].InnerText -cne 'net8.0' -or
        $tfms[0].SelectSingleNode('ancestor-or-self::*[@Condition]')) { throw "Review runtime policy for $Path." }
    $refs = [ordered]@{}
    foreach ($r in $xml.SelectNodes('//PackageReference')) {
        $id = $r.GetAttribute('Include')
        foreach ($modifier in 'Update', 'Remove') {
            if ($r.GetAttribute($modifier) -match '^(Microsoft\.Identity|Azure\.Identity|System\.IdentityModel)') {
                throw "Unsupported identity reference override in $Path."
            }
        }
        if ($id -notmatch '^(Microsoft\.Identity|Azure\.Identity|System\.IdentityModel)') { continue }
        $version = $r.GetAttribute('Version')
        if ($id -cnotin $Sources.Keys -or $refs.Contains($id) -or $version -cnotmatch '^\d+\.\d+\.\d+$' -or
            $r.SelectSingleNode('ancestor-or-self::*[@Condition]') -or $r.Attributes.Count -ne 2 -or $r.HasChildNodes) {
            throw "Unsupported identity reference in $Path."
        }
        $refs[$id] = $version
    }
    if (!$refs.Count) { throw "Missing direct identity reference in $Path." }
    [ordered]@{ raw = $raw; refs = $refs }
}

function Get-Inventory {
    $found = @(Git ls-files -- '*.csproj' | Where-Object { $_ -match '^\d+-' })
    Assert-EqualSet $Projects $found 'Sample catalog changed; review before updating.'
    if (@(Git ls-files -- '*packages.lock.json' 'packages.lock.json' '*Directory.Packages.props').Count) {
        throw 'Lockfile or central package management detected; reviewed update support is required.'
    }
    foreach ($path in $Projects) {
        foreach ($kv in (Read-Project $path).refs.GetEnumerator()) {
            [ordered]@{ path = $path; id = $kv.Key; current = $kv.Value }
        }
    }
}

function Get-GitHub($Path) {
    $headers = @{ Accept = 'application/vnd.github+json'; 'X-GitHub-Api-Version' = '2022-11-28' }
    if ($env:READ_TOKEN) { $headers.Authorization = "Bearer $env:READ_TOKEN" }
    Invoke-RestMethod "https://api.github.com/$Path" -Headers $headers -MaximumRedirection 0 -TimeoutSec 30
}

function Get-StableVersions($Versions) {
    $stable = @($Versions | Where-Object { $_ -notmatch '-' })
    if (!$stable.Count -or @($stable | Where-Object { $_ -cnotmatch '^\d+\.\d+\.\d+$' }).Count) {
        throw 'Missing or unsupported stable NuGet version.'
    }
    $stable | Sort-Object { [version]$_ } -Descending -Unique
}

function Get-NuGetJson($Uri) { Invoke-RestMethod $Uri -TimeoutSec 30 }

function Get-NuGetBytes($Uri) {
    $client = [Net.Http.HttpClient]::new()
    try {
        $client.Timeout = [TimeSpan]::FromSeconds(60)
        $client.MaxResponseContentBufferSize = 64MB
        $bytes = $client.GetByteArrayAsync($Uri).GetAwaiter().GetResult()
        ,$bytes
    } finally { $client.Dispose() }
}

function Get-PackageEvidence($Id) {
    $ownerRepo = $Sources[$Id]
    if (!$ownerRepo) { throw 'Unapproved package.' }
    $idLower = $Id.ToLowerInvariant()
    $flat = "https://api.nuget.org/v3-flatcontainer/$idLower"
    $index = Get-NuGetJson "$flat/index.json"
    $version = $null
    foreach ($v in Get-StableVersions $index.versions) {
        $leaf = "https://api.nuget.org/v3/registration5-gz-semver2/$idLower/$v.json"
        $reg = Get-NuGetJson $leaf
        if ($reg.listed -isnot [bool]) { throw "No listing evidence for $Id." }
        if ($reg.listed) { $version = $v; break }
    }
    if (!$version) { throw "No listed stable release for $Id." }
    $package = "$flat/$version/$idLower.$version.nupkg"
    $bytes = Get-NuGetBytes $package
    $stream = [IO.MemoryStream]::new($bytes, $false)
    $zip = [IO.Compression.ZipArchive]::new($stream)
    try {
        $entry = @($zip.Entries | Where-Object { $_.FullName -ieq "$Id.nuspec" })
        if ($entry.Count -ne 1 -or $entry[0].Length -gt 1MB) { throw "Invalid manifest for $Id." }
        $reader = [IO.StreamReader]::new($entry[0].Open())
        try { $spec = [xml]$reader.ReadToEnd() } finally { $reader.Dispose() }
        $meta = $spec.package.metadata
        if ($meta.id -ine $Id -or $meta.version -cne $version -or
            ($meta.repository.url.TrimEnd('/') -replace '\.git$', '') -ine "https://github.com/$ownerRepo" -or
            $meta.repository.commit -cnotmatch '^[a-f0-9]{40}$') { throw "Unverified package/source for $Id." }
        # Deliberately conservative. Other framework families or migrations require human review.
        $groups = @($meta.dependencies.group | ForEach-Object { $_.targetFramework })
        $assets = @($zip.Entries | ForEach-Object { $_.FullName } | Where-Object {
            $_ -imatch '^(ref|lib)/(net8\.0|netstandard2\.[01])/[^/]+\.dll$'
        })
        if (!$assets.Count -or !@($groups | Where-Object { $_ -imatch '^(net8\.0|\.NETCoreApp8\.0|(\.NETStandard|netstandard)2\.[01])$' }).Count) {
            throw "No verified net8.0-compatible asset/group for $Id; migration requires separate reviewed policy."
        }
        $commit = $meta.repository.commit
        $source = Get-GitHub "repos/$ownerRepo/git/commits/$commit"
        if ($source.sha -cne $commit) { throw "Source commit unavailable for $Id." }
        [ordered]@{
            id = $Id; version = $version; registration = $leaf; package = $package
            sha512 = [Convert]::ToBase64String([Security.Cryptography.SHA512]::HashData($bytes))
            source = "https://github.com/$ownerRepo/commit/$commit"; assets = @($assets | Sort-Object)
        }
    } finally { $zip.Dispose(); $stream.Dispose() }
}

function Test-Overlap($Repo, $Base, $Paths) {
    for ($page = 1; ; $page++) {
        $pulls = Get-GitHub "repos/$Repo/pulls?state=open&base=$([uri]::EscapeDataString($Base))&per_page=100&page=$page"
        foreach ($pr in $pulls) {
            $endpoint = "repos/$Repo/pulls/$($pr.number)"
            $detail = Get-GitHub $endpoint
            if ($detail.changed_files -gt 3000) { throw 'PR file list exceeds GitHub coverage.' }
            $seen = 0
            for ($n = 1; $seen -lt $detail.changed_files; $n++) {
                $files = Get-GitHub "$endpoint/files?per_page=100&page=$n"
                if (!$files.Count) { throw 'Incomplete PR file list.' }
                foreach ($file in $files) {
                    if ($file.filename -cin $Paths -or
                        ($file.PSObject.Properties['previous_filename'] -and $file.previous_filename -cin $Paths)) { return $true }
                }
                $seen += $files.Count
            }
            $after = Get-GitHub $endpoint
            if ($seen -ne $detail.changed_files -or $after.head.sha -cne $detail.head.sha -or
                $after.base.sha -cne $detail.base.sha) { throw 'PR changed during overlap check.' }
        }
        if ($pulls.Count -lt 100) { return $false }
    }
}

function New-Plan($Inventory, $BaseSha, $EvidenceProvider, $OverlapProvider) {
    $evidence = [ordered]@{}
    $edits = @(
        foreach ($ref in $Inventory) {
            if (!$evidence.Contains($ref.id)) {
                $evidence[$ref.id] = & $EvidenceProvider $ref.id
                if ($evidence[$ref.id].id -cne $ref.id -or $evidence[$ref.id].version -notmatch '^\d+\.\d+\.\d+$') {
                    throw "Missing evidence for $($ref.id)."
                }
            }
            $next = $evidence[$ref.id].version
            if ([version]$ref.current -gt [version]$next) {
                throw "BLOCKED: $($ref.path) pins $($ref.id) $($ref.current), ahead of latest verified stable $next."
            }
            if ([version]$next -gt [version]$ref.current) {
                [ordered]@{ path = $ref.path; id = $ref.id; from = $ref.current; to = $next }
            }
        }
    )
    $state = if (!$edits.Count) { 'current' } elseif (& $OverlapProvider @($edits.path)) { 'overlap' } else { 'ready' }
    [ordered]@{ state = $state; base = $BaseSha; edits = $edits; evidence = $evidence }
}

function ConvertTo-Compact($Value) { ConvertTo-Json -InputObject $Value -Depth 10 -Compress }

function Assert-Target($Repo, $IsFork, $OptIn) {
    if ($Repo -ceq $Upstream -and !$IsFork) { return }
    if ($Repo -ceq $TestFork -and $IsFork -and $OptIn -ceq 'true') { return }
    throw 'Repository/fork not authorized.'
}

function Assert-App($Repo, $Actual, $ForkApp) {
    $upstreamApp = 'id4s-sample-maintenance-automation'
    if ($Repo -ceq $Upstream -and $Actual -ceq $upstreamApp) { return }
    if ($Repo -ceq $TestFork -and $ForkApp -cmatch '^[a-z0-9][a-z0-9-]{1,62}$' -and
        $ForkApp -cne $upstreamApp -and $Actual -ceq $ForkApp) { return }
    throw 'Unexpected App slug for this repository.'
}

function Assert-Base([switch]$Committed) {
    $repo = Get-GitHub "repos/$env:GITHUB_REPOSITORY"
    Assert-Target $repo.full_name $repo.fork $env:FORK_OPT_IN
    if ($repo.full_name -cne $env:GITHUB_REPOSITORY -or $env:GITHUB_EVENT_NAME -cne 'workflow_dispatch' -or
        $env:GITHUB_REF -cne "refs/heads/$($repo.default_branch)") { throw 'Not the trusted default branch.' }
    $tip = Get-GitHub "repos/$env:GITHUB_REPOSITORY/git/ref/heads/$($repo.default_branch)"
    $base = if ($Committed) { Git rev-parse HEAD^ } else { Git rev-parse HEAD }
    if ($tip.object.sha -cne $env:GITHUB_SHA -or $base -cne $env:GITHUB_SHA) {
        throw 'Base moved; dispatch again after review.'
    }
}

function Get-LivePlan {
    Assert-Base
    New-Plan @(Get-Inventory) $env:GITHUB_SHA ${function:Get-PackageEvidence} {
        param($Paths)
        Test-Overlap $env:GITHUB_REPOSITORY $env:GITHUB_REF_NAME $Paths
    }
}

function Get-RefLiteral($Id, $Version) { "<PackageReference Include=`"$Id`" Version=`"$Version`" />" }

function New-ProjectCandidate($Path, $Original, $Edits) {
    $result = $Original
    foreach ($e in $Edits) {
        if ($e.path -cne $Path -or $Path -cnotin $Projects -or $e.id -cnotin $Sources.Keys -or
            $e.from -cnotmatch '^\d+\.\d+\.\d+$' -or $e.to -cnotmatch '^\d+\.\d+\.\d+$' -or
            [version]$e.to -le [version]$e.from) { throw 'Invalid proposed edit.' }
        $old = Get-RefLiteral $e.id $e.from
        if ([regex]::Matches($result, [regex]::Escape($old)).Count -ne 1) { throw 'Missing/ambiguous baseline reference.' }
        $result = $result.Replace($old, (Get-RefLiteral $e.id $e.to))
    }
    $result
}

function Assert-ProjectCandidate($Original, $Candidate, $Edits) {
    # Reverse only the planned, unique version edits; compare every other byte (including BOM/EOL).
    $reverse = $Candidate
    foreach ($e in $Edits) {
        $new = Get-RefLiteral $e.id $e.to
        if ([regex]::Matches($reverse, [regex]::Escape($new)).Count -ne 1) { throw 'Expected target version absent/ambiguous.' }
        $reverse = $reverse.Replace($new, (Get-RefLiteral $e.id $e.from))
    }
    if (![string]::Equals($reverse, $Original, [StringComparison]::Ordinal)) { throw 'Non-version changes in candidate.' }
}

function Set-Candidate($Plan) {
    if ($Plan.state -cne 'ready' -or $Plan.base -cne (Git rev-parse HEAD) -or !$Plan.edits.Count -or
        @(Git status --porcelain --untracked-files=all).Count) { throw 'Invalid candidate baseline/state.' }
    $paths = @($Plan.edits.path | Sort-Object -Unique)
    foreach ($path in $paths) {
        if ($path -cnotin $Projects) { throw 'Candidate path outside reviewed catalog.' }
        $edits = @($Plan.edits | Where-Object path -CEQ $path)
        $original = (Read-Project $path).raw
        $candidate = New-ProjectCandidate $path $original $edits
        Assert-ProjectCandidate $original $candidate $edits
        [IO.File]::WriteAllBytes((Resolve-Path -LiteralPath $path), $Utf8.GetBytes($candidate))
    }
    Git add -- $paths
    Git diff --cached --check
    Assert-EqualSet $paths @(Git diff --cached --name-only) 'Unexpected staged scope.'
    Git write-tree
}

function Assert-Restored($Plan) {
    foreach ($e in $Plan.edits) {
        $assets = Get-Content -LiteralPath (Join-Path (Split-Path $e.path) 'obj/project.assets.json') -Raw | ConvertFrom-Json -AsHashtable
        $key = "$($e.id)/$($e.to)"
        if (!$assets.targets['net8.0'].Contains($key) -or
            $assets.libraries[$key].sha512 -cne $Plan.evidence[$e.id].sha512) {
            throw "Resolved assets differ from verified release for $($e.path): $key."
        }
    }
}
