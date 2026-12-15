$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
. (Join-Path $PSScriptRoot 'Review.ps1')

function ConvertTo-B64Url([byte[]]$Bytes) {
    return [Convert]::ToBase64String($Bytes).TrimEnd('=').Replace('+','-').Replace('/','_')
}

function Get-AppToken($Client, $Pfx, $Role) {
    $cert = [Security.Cryptography.X509Certificates.X509Certificate2]::new(
        $Pfx, '', [Security.Cryptography.X509Certificates.X509KeyStorageFlags]::EphemeralKeySet)
    $rsa = $null
    try {
        $rsa = [Security.Cryptography.X509Certificates.RSACertificateExtensions]::GetRSAPrivateKey($cert)
        $url = "https://login.microsoftonline.com/$env:LAB_TENANT/oauth2/v2.0/token"
        $now = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
        $header = @{ alg = 'PS256'; typ = 'JWT'; 'x5t#S256' = ConvertTo-B64Url ($cert.GetCertHash('SHA256')) }
        $payload = @{ iss = $Client; sub = $Client; aud = $url; jti = [guid]::NewGuid().ToString()
            nbf = $now - 30; exp = $now + 300 }
        $segments = foreach ($part in @($header, $payload)) {
            ConvertTo-B64Url ([Text.Encoding]::UTF8.GetBytes(($part | ConvertTo-Json -Compress)))
        }
        $unsigned = $segments -join '.'
        $sig = $rsa.SignData([Text.Encoding]::ASCII.GetBytes($unsigned),
            [Security.Cryptography.HashAlgorithmName]::SHA256, [Security.Cryptography.RSASignaturePadding]::Pss)
        $body = @{ client_id = $Client; grant_type = 'client_credentials'; scope = "api://$env:LAB_API_ID/.default"
            client_assertion_type = 'urn:ietf:params:oauth:client-assertion-type:jwt-bearer'
            client_assertion = "$unsigned.$(ConvertTo-B64Url $sig)" }
        $response = Invoke-RestMethod $url -Method Post -Body $body -MaximumRedirection 0 -TimeoutSec 30 -Verbose:$false -Debug:$false
        $token = $response.access_token
        # Sanity-check the lab fixture, not a substitute for the API's signature/issuer validation.
        $part = $token.Split('.')[1].Replace('-','+').Replace('_','/')
        $claims = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($part.PadRight(
            $part.Length + ((4 - $part.Length % 4) % 4), '='))) | ConvertFrom-Json -AsHashtable
        if ($claims['tid'] -ne $env:LAB_TENANT -or $claims['aud'] -ne $env:LAB_API_ID -or
            $claims['azp'] -ne $Client -or $claims.Contains('scp') -or
            @($claims['roles']).Count -ne 1 -or $claims['roles'][0] -cne $Role) {
            throw 'Unexpected app-only fixture.'
        }
        return $token
    } finally { if ($rsa) { $rsa.Dispose() }; $cert.Dispose() }
}

function Test-Todo($Client, $Pfx, $Role, [int]$Expected) {
    try { $token = Get-AppToken $Client $Pfx $Role } catch { throw 'token-fixture' }
    $uri = "https://$env:HEAD_SHA.$env:LAB_DNS_SUFFIX/api/todolist"
    # Never follow redirects with a bearer, echo response bodies, or trust a candidate-supplied host.
    try {
        $r = Invoke-WebRequest $uri -Headers @{ Authorization = "Bearer $token" } -SkipHttpErrorCheck `
            -MaximumRedirection 0 -TimeoutSec 30 -Verbose:$false -Debug:$false
    } catch { throw 'api-transport' }
    if ($r.StatusCode -ne $Expected) { throw 'api-status' }
    if (($r.Headers['X-Lab-Backend-Revision'] -join ',') -cne $env:HEAD_SHA) { throw 'backend-revision' }
    if ($Expected -eq 200) {
        try { $items = ConvertFrom-Json -InputObject $r.Content -NoEnumerate } catch { throw 'todo-payload' }
        if ($items -isnot [array] -or $items.Count -lt 1 -or !$items[0].task -or $items[0].id -le 0) {
            throw 'todo-payload'
        }
    }
}

function Invoke-LiveTests {
    # Fixed allowlisted diagnostics only; no HTTP/MSAL error text or pipeline artifacts from the API.
    $cases = [ordered]@{'allowed-role' = 'not-run'; 'denied-role' = 'not-run'}
    $phase = 'preflight'
    try {
        Confirm-ReviewedHead
        foreach ($id in @($env:LAB_TENANT,$env:LAB_API_ID,$env:LAB_ALLOWED_ID,$env:LAB_DENIED_ID)) {
            if ($id -notmatch '^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$') { throw 'Invalid UUID.' }
        }
        if (@(@($env:LAB_API_ID,$env:LAB_ALLOWED_ID,$env:LAB_DENIED_ID) | Sort-Object -Unique).Count -ne 3 -or
            $env:LAB_DNS_SUFFIX -cnotmatch '^(?:[a-z0-9](?:[a-z0-9-]*[a-z0-9])?\.)+[a-z]{2,63}$') { throw 'Invalid lab config.' }
        foreach ($name in @('allowed-role','denied-role')) {
            $phase = $name
            try {
                if ($name -eq 'allowed-role') { Test-Todo $env:LAB_ALLOWED_ID $env:ALLOWED_PFX 'DaemonAppRole' 200 }
                else { Test-Todo $env:LAB_DENIED_ID $env:DENIED_PFX 'LabNoTodoAccess' 403 }
                $cases[$name] = 'passed'
            } catch {
                $reason = $_.Exception.Message
                if ($reason -cnotin @('token-fixture','api-transport','api-status','backend-revision','todo-payload')) {
                    $reason = 'probe-error'
                }
                $cases[$name] = $reason
                Write-Host "Todo live: $name failed ($reason)."
            }
        }
        $phase = 'final-review'
        Confirm-ReviewedHead
        $phase = 'complete'
    } catch { Write-Host "Live validation stopped at $phase." }
    $passed = @($cases.Values | Where-Object { $_ -eq 'passed' }).Count
    $notRun = @($cases.Values | Where-Object { $_ -eq 'not-run' }).Count
    $failures = 2 - $passed
    $rows = foreach ($name in $cases.Keys) {
        $detail = if ($cases[$name] -ne 'passed') { "<failure message=`"$($cases[$name])`"/>" } else { '' }
        "<testcase classname=`"Todo.AppOnly`" name=`"$name`">$detail</testcase>"
    }
    $out = Join-Path $env:AGENT_TEMPDIRECTORY 'todo-live.xml'
    Set-Content -LiteralPath $out -Value "<testsuite name=`"Todo live`" tests=`"2`" failures=`"$failures`">$($rows -join '')</testsuite>" -Encoding utf8
    Write-Host "Todo live: expected=2 attempted=$(2 - $notRun) passed=$passed failed=$($failures - $notRun) not-run=$notRun phase=$phase."
    if ($passed -ne 2 -or $phase -ne 'complete') { throw 'Protected Todo live validation did not pass.' }
}

if ($MyInvocation.InvocationName -ne '.') { Invoke-LiveTests }
