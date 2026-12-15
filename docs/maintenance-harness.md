# Sample CI and dependency maintenance

Inventory baseline: upstream `master` at `d0f8548d91a146e950d36dc0f4981898817e447f`.
Design reference: [harness, publisher and Azure Pipelines example at 6d7240e](https://github.com/Azure-Samples/active-directory-aspnetcore-webapp-openidconnect-v2/tree/6d7240ee0aebf52c260a26e65c6d212d643468f1).
The baseline had a Visual Studio aggregate build (`build.bat`, `buildAllSlns.proj`), daily NuGet Dependabot and externally provided GitHub checks; no tracked Actions workflows, agent instructions, tests or package locks. Keep those existing checks. Chapters 1, 2, 4 and 6 have app creation instructions; they are not unattended CI provisioning.

## What is exercised

All compiled projects target `net8.0`; run builds on Windows with the **8.x SDK**. The protected probe runs on Linux against a separately deployed .NET 8 service. In the table, `build` means `dotnet build <chapter solution> -c Release` in that chapter. Package names abbreviated `Web` mean `Microsoft.Identity.Web`; all direct identity packages come from NuGet.org.

| Chapter | Direct packages at baseline | Command / expected behavior | Required live resource | CI disposition |
|---|---|---|---|---|
| 1 Graph | Web.GraphServiceClient 3.6.2 | build `daemon-console.sln`; console queries Graph users as an app | Isolated directory, consented `User.Read.All`, daemon credential | Build; Graph live deferred (directory-wide permission not needed in minimum lab) |
| 2 Todo | Web.DownstreamApi + Web 3.6.2 | build `daemon-console.sln`; daemon requests Todo items; API requires `DaemonAppRole` | Separate API and daemon registrations; negative client with unrelated role | Build + mock HTTP 200/403/401; protected certificate probe for real 200/403 |
| 3 Key Vault | None; guidance only | Follow chapter instructions to source credentials for another sample | Approved vault/certificate/read access | No independent build or executable; live deferred |
| 4 PoP | Web.TokenAcquisition + Web 3.6.2; Microsoft.IdentityModel.Protocols.SignedHttpRequest 8.0.2 | build `daemon-console.sln`; daemon sends signed HTTP request | Dedicated PoP client/API | Build only; nonce-less legacy pattern is no longer recommended. `Microsoft.Identity.Web.Future` is local source, not a feed package |
| 5 MI Graph | Web.GraphServiceClient 3.6.2 | build `Daemon-Console.sln`; managed identity lists users | Approved identity-enabled compute + Graph application permission | Build; live deferred |
| 6 MI Todo | Web.DownstreamApi + Web 3.6.2 | build `daemon-console-calls-api-msi.sln`; MI calls Todo API | Approved identity-enabled compute + API app-role assignment | Build; live deferred |

With the .NET 8 SDK and PowerShell 7, from the repository root:

```powershell
dotnet msbuild buildAllSlns.proj -t:restore,Build
dotnet test tests\TodoApi.Tests -c Release --logger 'trx;LogFileName=todo.trx' --results-directory TestResults
pwsh -NoProfile -File build\maintenance\Test-Maintenance.ps1
pwsh -NoProfile -File build\live\Test-Offline.ps1
pwsh -NoProfile -File build\live\Test-StatusOffline.ps1
```

The Todo tests substitute only authentication in a test host; the sample's actual routing, authorization attribute and controller run. They never acquire a token. The live stage tests real certificate acquisition and calls the reviewed API, not the sample console. See the [lab and exact-head status checklist](maintenance-lab.md) before enabling it.

## Running the updater

Dispatch [Sample dependency maintenance](../.github/workflows/maintenance-update.yml) on the trusted default branch. The planner uses no write credential. A clean validation job reproduces the candidate, compares the Git tree, checks evidence and builds. Paths and edit shapes are bounded; tests, CI files, target frameworks and package migrations cannot be rewritten by the updater. If a release loses compatibility, block and propose a separate human-reviewed migration with release/source evidence, support policy and runtime/test coverage changes. Do not repair failures automatically. See [updater operations](../build/maintenance/README.md) for feed and source verification, duplicate handling, and publisher setup.

The owner must verify the production installation of `id4s-sample-maintenance-automation` for this repository. Scope it to the repo and grant only contents/PR write and implicit metadata read. Put `MAINTENANCE_APP_CLIENT_ID` and `MAINTENANCE_APP_PRIVATE_KEY` in the protected `maintenance-publisher` environment, with deployment restricted to the protected default branch and independent reviewer approval. Never put a signing key at repository scope where another workflow could reference it. No PAT, alternate publisher, automatic approval or merge. The separate publisher reconstitutes the validated tree from the trusted base; it does not run candidate code.

## Fork acceptance procedure

1. First open the **implementation draft upstream**. An independent owner must review the exact implementation SHA before adopting it on the fork default branch; record both SHAs and their relationship. Do not merge the upstream PR for testing.
2. Use only `hossnrabbit/active-directory-dotnetcore-daemon-v2`, a separately authorized fork-only App/key in `maintenance-fork-publisher`, an independent lab, protected default branch and fork-only installation. Set repository variable `MAINTENANCE_FORK_TEST_ENABLED=true` and the approved `MAINTENANCE_FORK_APP_SLUG`; use `fork_test=true`. Never reuse upstream credentials. Enable Actions only after owner review.
3. Use a reviewed fork baseline with all supported direct packages at the verified stable versions. Dispatch and verify no-op, no branch and no PR. Record the baseline SHA and run. On that fork only, have a human prepare and review a controlled older compatible version on the default branch. Re-dispatch; verify App authorship and that both sides of the **second** PR belong to the fork. While it is open, re-dispatch to verify overlap suppression.
4. Inspect the generated head SHA, its credential-free workflow run and per-chapter results. After independent review, use the protected live procedure and confirm success **and terminal failure** attribution on that exact SHA. Record links, actual counts, discrepancies and owner blockers in the upstream draft; do not describe an unrun leg as passed. Remove only test-owned branches/resources after preserving evidence. Disable fork opt-in when finished.
