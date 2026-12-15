# Dependency updater operations

Run `pwsh -NoProfile -File build/maintenance/Test-Maintenance.ps1` from the repository root.
The tests use in-memory NuGet/GitHub fixtures and a disposable local clone under this directory.
They do not restore dependencies, read tokens, publish, or authenticate to a tenant.

Dispatch **Sample dependency maintenance** at a reviewed commit on the repository's current
default branch. Four separate hosted jobs run:

1. **Plan** (read only). Inventory literal direct references in the nine catalogued chapter
   projects. Check the official NuGet flat-container index, listed stable release, embedded
   nuspec, actual compatible library assets, SHA-512 of the package, and the nuspec's exact
   commit in the approved source repository. SourceLink, Graph and other transitive/tool
   packages are not additional direct identity pins. `Microsoft.Identity.Web.Future` is local
   source; its actual IdWeb and Wilson PackageReferences *are* included. If any local reference
   is ahead of the latest verified stable release, the entire plan is **BLOCKED** for review, not
   marked current or downgraded. No updates or an open PR touching any selected manifest
   (including renamed files) skips publication; missing/incomplete evidence fails the run.
2. **Candidate** (no write authority). Change only the selected literal package versions.
   The job returns a Git tree ID, not executable output, a patch, branch or PR. There are no
   committed lockfiles today; introducing lockfiles, central package management or changing
   the runtime/catalog requires reviewing the updater first. Runtime migration, code repair
   and test changes are deliberately **not** authorized by this updater.
3. **Validate** (fresh checkout). Re-fetch the plan/evidence, reject drift, reproduce the
   candidate, check reverse edits byte-for-byte, check the exact staged paths and tree ID,
   build all nine projects with the .NET 8 SDK in Release, reject fallback framework restore,
   and match resolved direct package hashes to the verified archives. Failure stops here.
   Offline harness checks/builds do not establish live sign-in; functional/approved live CI
   run independently on the generated PR.
4. **Publish** (fresh trusted base, no build/AI). Reconstruct only the allowed edits,
   compare the validated Git tree, and prepare a local commit. Recheck default branch/SHA
   and open PR files before minting the App token and immediately before push and PR creation.
   Only create a new branch and same-repository draft PR; never overwrite a ref, approve,
   merge or repair. A race after pushing can leave a disposable branch with no PR; inspect
   the run before manually deleting it. GitHub has no atomic cross-operation base/PR lock.
   App-authored PRs trigger normal PR CI; the workflow grants no Actions write permission.

## Required owner configuration (external; not performed by these scripts)

* Protect the default branch and the `maintenance-publisher` environment with trusted-branch
  restrictions and required reviewers. In **Azure-Samples/active-directory-dotnetcore-daemon-v2**
  verify the `id4s-sample-maintenance-automation` App installation for this repository:
  metadata read, contents write and pull requests write. No workflows, checks or administration
  write permission. Configure environment variable `MAINTENANCE_APP_CLIENT_ID` and environment
  secret `MAINTENANCE_APP_PRIVATE_KEY` through approved owner-managed secret storage. Do not
  make the secret a general repository or organization secret. Dispatch with `fork_test=false`.
* The sole test fork is **hossnrabbit/active-directory-dotnetcore-daemon-v2**. Protect its
  reviewed default branch and `maintenance-fork-publisher` environment separately. Create/use
  a different fork-only App identity and installation restricted to the test repo; verify it
  has no upstream installation. Set its environment variable `MAINTENANCE_FORK_APP_SLUG` to
  its reviewed App slug, and the same client-ID/key variable **names** to that fork-only
  App's own values. A second key for the upstream App is **not** isolated. Set repository
  variable `MAINTENANCE_FORK_TEST_ENABLED=true` **and** dispatch with `fork_test=true`.
  The token and remote target are restricted to the current repository. Remove the opt-in
  when testing ends. If isolated credentials/installation or environment controls are
  unavailable, publication is **BLOCKED**; there is no PAT or Actions-token fallback.
* Verify the installed App's slug and installation ID in a real approved run; check the
  resulting PR author, repository pair and exact head. Tabletop/offline tests do not verify
  an installation, upstream/fork permissions, remote CI delivery or live lab behavior.

Reference design inspected: [maintenance harness](https://github.com/Azure-Samples/active-directory-aspnetcore-webapp-openidconnect-v2/blob/6d7240ee0aebf52c260a26e65c6d212d643468f1/docs/maintenance-harness.md)
and [publisher](https://github.com/Azure-Samples/active-directory-aspnetcore-webapp-openidconnect-v2/blob/6d7240ee0aebf52c260a26e65c6d212d643468f1/.github/workflows/maintenance-update.yml).
