# .build scripts

Documentation for the SqlServerDsc module build and pipeline scripts.

## `Invoke-SqlResourceIntegrationTests.ps1`

The normal and dbatools SQL resource integration jobs use this runner to execute
`DSC_SqlSetup.Integration.Tests.ps1` before the remaining resource files. Failed
setup throws and prevents the resource phase from starting. The resource paths
remain in the dependency order supplied by the pipeline, using its selected tag.
The setup invocation uses Pester's stop-on-first-failure policy, while retaining
cleanup hooks. The resource invocation keeps the original failure policy.

Setup checks the configured accounts before downloading media. This early check
does not establish SQL permissions, SMO connectivity or later service readiness.
The account checkpoint has a bounded probe budget; installation and the complete
resource suite retain their existing job timeout behavior.

Immediately after each selected engine installation, setup checks integrated SQL
access for the configured installer and SQL administrator identities. Both must
have the administrative membership required by the resource tests. The check
runs before the instance is deliberately stopped and before later installation
or resource work. Skipped default and named instances are handled independently.

The SQL check uses native Windows impersonation and a fixed read-only query,
without adding grants or changing SQL configuration. It establishes SQL login
and role membership, not compatibility with every version-specific SMO/RMO API.
Connections are not pooled or retried. A separate owned process bounds each
checkpoint, including blocked native calls; credential input stays in a private
pipe. Successful hosted matrix execution remains necessary to establish compatibility.

Each phase runs in a fresh worker process so test assemblies and module state are
not carried into the next build invocation. Workers are stopped and removed when
the phase completes or fails. The runner can be dot-sourced by build task discovery
without executing tests.

The runner loads the complete existing `build.yaml` and changes only the NUnit
output filename for each phase: `NUnit_IntegrationSetup.xml` and
`NUnit_IntegrationResources.xml`, beneath the existing test-results directory.
The pipeline still publishes results after success or failure. Already-running
independent matrix jobs are not cancelled when another job fails.

See [issue #2506](https://github.com/dsccommunity/SqlServerDsc/issues/2506) for the
early-failure goal and required validation evidence.

## `Test-ShouldRunDscResourceIntegrationTests.ps1`

This script dynamically determines whether DSC resource integration tests
should run in Azure Pipelines.

### What the Script Does
<!-- markdownlint-disable-next-line MD013 -->
The [`Test-ShouldRunDscResourceIntegrationTests.ps1`](./Test-ShouldRunDscResourceIntegrationTests.ps1) script analyzes git
changes between two references and determines if DSC resource integration tests
need to run. It automatically discovers which public commands are used by DSC
resources and classes, then checks if any relevant files have been modified.

### How It Works

The script performs an optimized analysis by checking for changes in this order:

1. **Early Source Check**: First checks if any files under the configured
   source path (`-SourcePath`, default `source/`) have changed
   - If no source changes, skips integration tests immediately
1. **DSC Resources**: Files under `source/DSCResources/`
1. **Classes**: Files under `source/Classes/`
1. **Public Commands**: Commands that are actually used by DSC resources or
   classes (dynamically discovered)
1. **Private Functions**: Functions used by the monitored public commands or
   class-based DSC resources
1. **Integration Tests**: DSC resource integration test files under
   `tests/Integration/Resources/`

### Flow Diagram

The following diagram illustrates the decision flow of the script:

<!-- markdownlint-disable MD013 - Mermaid diagram has long lines -->
```mermaid
flowchart TD
    Start([Start Script]) --> Init[Initialize Parameters<br/>BaseBranch, CurrentBranch, UseMergeBase]
    Init --> GetChanges[Get Changed Files<br/>git diff between branches]

    GetChanges --> HasChanges{Any Changed<br/>Files?}
    HasChanges -->|No| RunTrue[Return TRUE<br/>Run integration tests]

    HasChanges -->|Yes| CheckSource{Any Changes<br/>Under SourcePath?}
    CheckSource -->|No| Skip[Return FALSE<br/>Skip integration tests]

    CheckSource -->|Yes| Discover[Discover Public Commands<br/>Used by DSC Resources]
    Discover --> CheckDscRes{DSC Resources or<br/>Classes Changed?<br/>source/DSCResources/<br/>source/Classes/}
    CheckDscRes -->|Yes| RunTrue

    CheckDscRes -->|No| CheckPublic{Public Commands<br/>Used by DSC<br/>Resources Changed?<br/>source/Public/}
    CheckPublic -->|Yes| RunTrue

    CheckPublic -->|No| CheckPrivate{Private Functions<br/>Used by DSC-related<br/>Commands Changed?<br/>source/Private/}
    CheckPrivate -->|Yes| RunTrue

    CheckPrivate -->|No| CheckTests{Integration Test<br/>Files Changed?<br/>tests/Integration/Resources/}
    CheckTests -->|Yes| RunTrue

    CheckTests -->|No| Skip

    RunTrue --> End([End])
    Skip --> End

    style Start fill:#e1f5fe
    style End fill:#e8f5e8
    style RunTrue fill:#fff3e0
    style Skip fill:#f3e5f5
```
<!-- markdownlint-enable MD013 -->

### Parameters

| Parameter | Type | Default | Purpose |
|-----------|------|---------|---------|
| `BaseBranch` | String | `'origin/main'` | Base branch to compare against |
| `CurrentBranch` | String | `'HEAD'` | Current branch or commit to compare |
| `UseMergeBase` | Switch | `$false` | Use merge-base to compute diff base |

### Outputs

<!-- markdownlint-disable MD013 - Table with long descriptions -->
| Output | Type | Description |
|--------|------|-------------|
| Return value | Boolean | `$true` when the monitored categories have relevant changes between the specified refs, `$false` when no such changes are detected |
<!-- markdownlint-enable MD013 -->

### Usage

#### Azure Pipelines

The Azure Pipelines task sets an output variable that downstream stages can
use to conditionally run DSC resource integration tests. The script returns
a boolean value that the pipeline captures, e.g.:

<!-- markdownlint-disable MD013 -->
```yaml
- powershell: |
    $shouldRun = & ./.build/Test-ShouldRunDscResourceIntegrationTests.ps1 -BaseBranch $targetBranch -CurrentBranch HEAD -UseMergeBase
    Write-Host "##vso[task.setvariable variable=ShouldRunDscResourceIntegrationTests;isOutput=true]$shouldRun"
  displayName: 'Determine if DSC resource tests should run'
  name: determineShouldRun
```
<!-- markdownlint-enable MD013 -->

Downstream stages reference this output variable in a stage `condition:`
using the pattern:
<!-- markdownlint-disable MD013 -->
```yaml
condition: |
and(
   succeeded(),
   eq(lower(dependencies.stageName.outputs['jobName.taskName.ShouldRunDscResourceIntegrationTests']), 'true')
)
```
<!-- markdownlint-enable MD013 -->

#### Command Line

```powershell
# Basic usage (compares current HEAD with origin/main)
.build/Test-ShouldRunDscResourceIntegrationTests.ps1

# Custom branches
.build/Test-ShouldRunDscResourceIntegrationTests.ps1 -BaseBranch 'origin/dev' \
    -CurrentBranch 'feature-branch'
```
