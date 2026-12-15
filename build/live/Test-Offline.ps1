# No tenant, network calls, real certificates, or Azure DevOps agent required.
$ErrorActionPreference = 'Stop'
& {
    . (Join-Path $PSScriptRoot 'Invoke-Todo.ps1')
    $env:LAB_REPOSITORY = 'example/sample'; $env:PR_NUMBER = '42'
    $env:HEAD_SHA = 'a' * 40; $env:LAB_REVIEWER_IDS = '123'
    $pr = @{ state='open'; draft=$false; user=@{id=7}; base=@{ref='master';repo=@{full_name='example/sample'}}
        head=@{sha=$env:HEAD_SHA;repo=@{full_name='example/sample'}} }
    $approval = @{state='APPROVED';id=10;user=@{id=123};commit_id=$env:HEAD_SHA}
    function Should-Fail([scriptblock]$Action) {
        try { & $Action } catch { return }
        throw 'Expected a rejection.'
    }
    Assert-Inputs
    Assert-ReviewedHead $pr @($approval)
    Should-Fail { Assert-ReviewedHead $pr @() }
    $pr.head.sha = 'b' * 40
    Should-Fail { Assert-ReviewedHead $pr @($approval) }
    $pr.head.sha = $env:HEAD_SHA
    $pr.head.repo.full_name = 'stranger/fork'
    Should-Fail { Assert-ReviewedHead $pr @($approval) }
    $pr.head.repo.full_name = $env:LAB_REPOSITORY
    $pr.user.id = 123
    Should-Fail { Assert-ReviewedHead $pr @($approval) }
    $pr.user.id = 7
    $dismissal = @{state='DISMISSED';id=11;user=@{id=123};commit_id=$env:HEAD_SHA}
    Should-Fail { Assert-ReviewedHead $pr @($dismissal,$approval) }
    $approval.commit_id = 'b' * 40
    Should-Fail { Assert-ReviewedHead $pr @($approval) }
    # Generate a disposable in-memory key, never load a certificate from the agent or real lab.
    & {
        $env:LAB_TENANT = [guid]::NewGuid().ToString()
        $env:LAB_API_ID = [guid]::NewGuid().ToString()
        $fixtureClient = [guid]::NewGuid().ToString()
        $key = [Security.Cryptography.RSA]::Create(2048)
        $req = [Security.Cryptography.X509Certificates.CertificateRequest]::new(
            'CN=synthetic', $key, [Security.Cryptography.HashAlgorithmName]::SHA256,
            [Security.Cryptography.RSASignaturePadding]::Pkcs1)
        $cert = $req.CreateSelfSigned([DateTimeOffset]::UtcNow.AddMinutes(-1), [DateTimeOffset]::UtcNow.AddMinutes(2))
        try {
            $pfx = $cert.Export([Security.Cryptography.X509Certificates.X509ContentType]::Pfx, '')
            function Invoke-RestMethod($Uri,$Method,$Body,$MaximumRedirection,$TimeoutSec,$Verbose,$Debug) {
                if ($Uri -ne "https://login.microsoftonline.com/$env:LAB_TENANT/oauth2/v2.0/token" -or
                    $Body.grant_type -ne 'client_credentials' -or $Body.scope -ne "api://$env:LAB_API_ID/.default" -or
                    $Body.client_id -ne $fixtureClient) { throw 'Incorrect token request.' }
                $parts = $Body.client_assertion.Split('.')
                $s = $parts[2].Replace('-','+').Replace('_','/')
                $sig = [Convert]::FromBase64String($s.PadRight($s.Length + ((4 - $s.Length % 4) % 4), '='))
                if (!$key.VerifyData([Text.Encoding]::ASCII.GetBytes("$($parts[0]).$($parts[1])"), $sig,
                    [Security.Cryptography.HashAlgorithmName]::SHA256, [Security.Cryptography.RSASignaturePadding]::Pss)) {
                    throw 'Incorrect assertion signature.'
                }
                $claims = @{ tid=$env:LAB_TENANT; aud=$env:LAB_API_ID; azp=$fixtureClient; roles=@('DaemonAppRole') }
                $encoded = ConvertTo-B64Url ([Text.Encoding]::UTF8.GetBytes(($claims | ConvertTo-Json -Compress)))
                return @{ access_token="fixture.$encoded.fixture" }
            }
            $null = Get-AppToken $fixtureClient $pfx 'DaemonAppRole'
            Should-Fail { Get-AppToken $fixtureClient $pfx 'LabNoTodoAccess' }
        } finally { $cert.Dispose(); $key.Dispose() }
    }
    function Get-AppToken { return 'offline-fixture' }
    function Invoke-WebRequest { return $fixture }
    $fixture = @{ StatusCode=200; Headers=@{'X-Lab-Backend-Revision'=$env:HEAD_SHA}; Content='[{"id":1,"task":"test"}]' }
    Test-Todo dummy dummy dummy 200
    $fixture.Content = '[]'
    Should-Fail { Test-Todo dummy dummy dummy 200 }
    $fixture.StatusCode = 401
    Should-Fail { Test-Todo dummy dummy dummy 403 }
    $fixture.StatusCode = 403
    Test-Todo dummy dummy dummy 403
    $fixture.Headers.Clear()
    Should-Fail { Test-Todo dummy dummy dummy 403 }
    Write-Host 'Offline review and probe assertions passed (not live validation).'
}
