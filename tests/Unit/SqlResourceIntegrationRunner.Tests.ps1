BeforeAll {
    $repoRoot = Split-Path -Path (Split-Path -Path $PSScriptRoot -Parent) -Parent
    $runnerPath = Join-Path -Path $repoRoot -ChildPath '.build/Invoke-SqlResourceIntegrationTests.ps1'
    $yamlManifest = Get-ChildItem -Path (Join-Path $repoRoot 'output/RequiredModules/powershell-yaml') -Filter 'powershell-yaml.psd1' -Recurse |
        Select-Object -First 1
    Import-Module -Name $yamlManifest.FullName -ErrorAction 'Stop'
}

Describe 'SQL resource integration setup gate' {
    BeforeEach {
        $fixtureRoot = Join-Path -Path $TestDrive -ChildPath ([guid]::NewGuid().ToString('N'))
        $null = New-Item -Path $fixtureRoot -ItemType Directory
        Copy-Item -LiteralPath (Join-Path $repoRoot 'build.yaml') -Destination (Join-Path $fixtureRoot 'build.yaml')
        $resourcePaths = @('tests/Integration/Resources/First.Integration.Tests.ps1', 'tests/Integration/Resources/Second.Integration.Tests.ps1')
        $fixtureControl = Join-Path -Path $fixtureRoot -ChildPath 'failure-phase.txt'
        Set-Content -LiteralPath $fixtureControl -Value 'None'
        $fixtureBuild = @'
param ($Tasks, $CodeCoverageThreshold, $PesterTag, $PesterPath, $BuildInfo)
function Invoke-FixtureBuild
{
    $phase = 'Bootstrap'
    if ($Tasks -eq 'test')
    {
        $phase = 'Resources'
        if (@($PesterPath)[0] -like '*DSC_SqlSetup.Integration.Tests.ps1') { $phase = 'Setup' }
    }
    [PSCustomObject] @{
        Phase = $phase
        ProcessId = $PID
        Paths = @($PesterPath)
        Tag = $PesterTag
        ResultFile = $BuildInfo.Pester.Configuration.TestResult.OutputPath
        PreservedWorkflow = ($null -ne $BuildInfo.BuildWorkflow)
        SkipRemainingOnFailure = $BuildInfo.Pester.Configuration.Run.SkipRemainingOnFailure
    } | ConvertTo-Json -Compress -Depth 5 | Add-Content -LiteralPath (Join-Path $PSScriptRoot 'calls.jsonl')
    if ($Tasks -eq 'test')
    {
        $resultFolder = Join-Path $PSScriptRoot 'output/testResults'
        $null = New-Item -Path $resultFolder -ItemType Directory -Force
        Set-Content -LiteralPath (Join-Path $resultFolder $BuildInfo.Pester.Configuration.TestResult.OutputPath) -Value '<test-results />'
    }
    if ((Get-Content -LiteralPath (Join-Path $PSScriptRoot 'failure-phase.txt')).Trim() -eq $phase)
    {
        throw ('Fixture {0} failed.' -f $phase)
    }
}
Invoke-FixtureBuild
'@
        Set-Content -LiteralPath (Join-Path $fixtureRoot 'build.ps1') -Value $fixtureBuild
    }

    It 'Does not start the resource suite after setup fails and retains setup results' {
        Set-Content -LiteralPath $fixtureControl -Value 'Setup'

        { & $runnerPath -RepositoryRoot $fixtureRoot -TestConfiguration 'Integration_SQL2019' -ResourceTestPath $resourcePaths } |
            Should-Throw -ExceptionMessage '*Fixture Setup failed*'

        $calls = @(Get-Content -LiteralPath (Join-Path $fixtureRoot 'calls.jsonl') | ConvertFrom-Json)
        @($calls | Where-Object Phase -EQ 'Resources').Count | Should-Be 0
        @($calls | Where-Object Phase -EQ 'Setup').Count | Should-Be 1
        Test-Path -LiteralPath (Join-Path $fixtureRoot 'output/testResults/NUnit_IntegrationSetup.xml') | Should-BeTrue
    }

    It 'Does not execute tests when dot-sourced by build task discovery' {
        . $runnerPath -RepositoryRoot $fixtureRoot -TestConfiguration 'Integration_SQL2019' -ResourceTestPath $resourcePaths

        Test-Path -LiteralPath (Join-Path $fixtureRoot 'calls.jsonl') | Should-BeFalse
    }

    It 'Stops before setup if build initialization fails' {
        Set-Content -LiteralPath $fixtureControl -Value 'Bootstrap'

        { & $runnerPath -RepositoryRoot $fixtureRoot -TestConfiguration 'Integration_SQL2019' -ResourceTestPath $resourcePaths } |
            Should-Throw -ExceptionMessage '*Fixture Bootstrap failed*'

        $calls = @(Get-Content -LiteralPath (Join-Path $fixtureRoot 'calls.jsonl') | ConvertFrom-Json)
        $calls.Count | Should-Be 1
    }

    It 'Runs setup once before resources with the original resource order and tag' {
        & $runnerPath -RepositoryRoot $fixtureRoot -TestConfiguration 'Integration_SQL2019' -ResourceTestPath $resourcePaths

        $calls = @(Get-Content -LiteralPath (Join-Path $fixtureRoot 'calls.jsonl') | ConvertFrom-Json)
        ($calls.Phase -join ',') | Should-Be 'Bootstrap,Setup,Resources'
        ($calls[2].Paths -join ',') | Should-Be ($resourcePaths -join ',')
        $calls[1].Tag | Should-Be 'Integration_SQL2019'
        $calls[2].Tag | Should-Be 'Integration_SQL2019'
        $calls[1].PreservedWorkflow | Should-BeTrue
        $calls[2].PreservedWorkflow | Should-BeTrue
        Test-Path -LiteralPath (Join-Path $fixtureRoot 'output/testResults/NUnit_IntegrationSetup.xml') | Should-BeTrue
        Test-Path -LiteralPath (Join-Path $fixtureRoot 'output/testResults/NUnit_IntegrationResources.xml') | Should-BeTrue
    }

    It 'Resolves its default repository root when the pipeline does not supply one' {
        $fixtureBuildFolder = Join-Path -Path $fixtureRoot -ChildPath '.build'
        $null = New-Item -Path $fixtureBuildFolder -ItemType Directory
        $fixtureRunner = Join-Path -Path $fixtureBuildFolder -ChildPath 'Invoke-SqlResourceIntegrationTests.ps1'
        Copy-Item -LiteralPath $runnerPath -Destination $fixtureRunner

        # A wrong-root regression must hit a harmless fixture, never the real build.
        $otherRoot = Join-Path -Path $fixtureRoot -ChildPath 'OtherCheckout'
        $null = New-Item -Path $otherRoot -ItemType Directory
        Set-Content -LiteralPath (Join-Path $otherRoot 'build.ps1') -Value "function Invoke-UnexpectedBuild { throw 'Runner selected the working directory instead of its checkout.' }; Invoke-UnexpectedBuild"
        Push-Location -LiteralPath $otherRoot

        try
        {
            & $fixtureRunner -TestConfiguration 'Integration_SQL2019' -ResourceTestPath $resourcePaths
        }
        finally
        {
            Pop-Location
        }

        $calls = @(Get-Content -LiteralPath (Join-Path $fixtureRoot 'calls.jsonl') | ConvertFrom-Json)
        ($calls.Phase -join ',') | Should-Be 'Bootstrap,Setup,Resources'
    }

    It 'Stops remaining setup tests after a failure without changing the resource policy' {
        $originalConfig = Get-Content -LiteralPath (Join-Path $fixtureRoot 'build.yaml') -Raw | ConvertFrom-Yaml
        & $runnerPath -RepositoryRoot $fixtureRoot -TestConfiguration 'Integration_SQL2019' -ResourceTestPath $resourcePaths

        $calls = @(Get-Content -LiteralPath (Join-Path $fixtureRoot 'calls.jsonl') | ConvertFrom-Json)
        $calls[1].SkipRemainingOnFailure | Should-Be 'Run'
        ($calls[2].SkipRemainingOnFailure -eq $originalConfig.Pester.Configuration.Run.SkipRemainingOnFailure) | Should-BeTrue
    }

    It 'Isolates setup and resources in different worker processes' {
        & $runnerPath -RepositoryRoot $fixtureRoot -TestConfiguration 'Integration_SQL2019' -ResourceTestPath $resourcePaths

        $calls = @(Get-Content -LiteralPath (Join-Path $fixtureRoot 'calls.jsonl') | ConvertFrom-Json)
        ($calls[1].ProcessId -ne $calls[2].ProcessId) | Should-BeTrue
    }

    It 'Propagates a resource failure and preserves both phase result files' {
        Set-Content -LiteralPath $fixtureControl -Value 'Resources'

        { & $runnerPath -RepositoryRoot $fixtureRoot -TestConfiguration 'Integration_SQL2019' -ResourceTestPath $resourcePaths } |
            Should-Throw -ExceptionMessage '*Fixture Resources failed*'

        Test-Path -LiteralPath (Join-Path $fixtureRoot 'output/testResults/NUnit_IntegrationSetup.xml') | Should-BeTrue
        Test-Path -LiteralPath (Join-Path $fixtureRoot 'output/testResults/NUnit_IntegrationResources.xml') | Should-BeTrue
    }
}

Describe 'SQL resource pipeline gate wiring' {
    It 'Uses the shared setup gate in both SQL resource routes and retains failure-result publication' {
        $pipeline = Get-Content -LiteralPath (Join-Path $repoRoot 'azure-pipelines.yml') -Raw | ConvertFrom-Yaml
        foreach ($stageName in @('Integration_Test_Resources_SqlServer', 'Integration_Test_Resources_SqlServer_dbatools'))
        {
            $stage = $pipeline.stages | Where-Object stage -EQ $stageName
            $steps = @($stage.jobs[0].steps)
            $testStep = $steps | Where-Object name -EQ 'test'
            $testStep.powershell | Should-MatchString '\.build/Invoke-SqlResourceIntegrationTests\.ps1'
            $testStep.powershell | Should-MatchString '\-ResourceTestPath'
            $testStep.powershell | Should-NotMatchString 'DSC_SqlSetup\.Integration\.Tests\.ps1'
            $publisher = $steps | Where-Object task -Like 'PublishTestResults@*'
            $publisher.condition | Should-Be 'succeededOrFailed()'
        }
    }
}
