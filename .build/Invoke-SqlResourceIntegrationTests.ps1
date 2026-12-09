<#
    .SYNOPSIS
        Runs SQL setup before its dependent resource integration tests.

    .DESCRIPTION
        Runs setup in a separate build invocation so failed prerequisites prevent
        the remaining resource files from starting. Uses the existing build
        configuration and preserves resource order, tags and failure behavior.
        Each phase writes a distinct NUnit result file for pipeline publication.
        Phases use fresh worker processes to avoid carrying loaded test assemblies
        or module state from setup into the resource suite.

    .PARAMETER TestConfiguration
        The existing integration tag selected by the pipeline matrix.

    .PARAMETER ResourceTestPath
        Ordered resource test files to run after setup succeeds. Exclude SqlSetup;
        the runner executes that file once as the prerequisite phase.

    .PARAMETER RepositoryRoot
        Repository containing build.ps1 and build.yaml. Defaults to this checkout.
#>
[CmdletBinding()]
param
(
    [Parameter()]
    [System.String] $TestConfiguration,

    [Parameter()]
    [System.String[]] $ResourceTestPath,

    [System.String] $RepositoryRoot = (Split-Path -Path $PSScriptRoot -Parent)
)

function Invoke-SqlIntegrationBuildPhase
{
    [System.Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseUsingScopeModifierInNewRunspaces', '', Justification = 'Invocation is an explicit Start-Job parameter passed through ArgumentList; references in its splat are not captures.')]
    [CmdletBinding()]
    param
    (
        [System.String] $BuildScript,
        [System.String] $TestConfiguration,
        [System.String[]] $TestPath,
        [System.Collections.Hashtable] $BuildInfo
    )

    $phaseParameters = @{
        BuildScript = $BuildScript
        Tag = $TestConfiguration
        Paths = $TestPath
        BuildInfo = $BuildInfo
    }
    $phaseJob = $null

    try
    {
        $phaseJob = Start-Job -ArgumentList (, $phaseParameters) -ScriptBlock {
            param ($Invocation)
            $ErrorActionPreference = 'Stop'
            Set-Location -LiteralPath (Split-Path -Path $Invocation.BuildScript -Parent)
            $parameters = @{
                Tasks = 'test'
                CodeCoverageThreshold = 0
                PesterPath = [System.String[]] $Invocation.Paths
                BuildInfo = $Invocation.BuildInfo
            }

            if (-not [System.String]::IsNullOrWhiteSpace($Invocation.Tag))
            {
                $parameters.PesterTag = $Invocation.Tag
            }

            & $Invocation.BuildScript @parameters

            if (-not $?)
            {
                throw 'SQL integration build phase failed.'
            }
        } -ErrorAction 'Stop'

        Receive-Job -Job $phaseJob -Wait -ErrorAction 'Stop'

        if ($phaseJob.State -ne 'Completed')
        {
            throw 'SQL integration build phase did not complete successfully.'
        }
    }
    finally
    {
        if ($null -ne $phaseJob)
        {
            $phaseJob | Stop-Job -ErrorAction 'SilentlyContinue'
            $phaseJob | Remove-Job -Force -ErrorAction 'SilentlyContinue'
        }
    }
}

function Invoke-SqlResourceIntegrationTest
{
    [CmdletBinding()]
    param
    (
        [Parameter(Mandatory = $true)]
        [ValidateNotNullOrEmpty()]
        [System.String] $TestConfiguration,
        [Parameter(Mandatory = $true)]
        [ValidateNotNullOrEmpty()]
        [System.String[]] $ResourceTestPath,
        [System.String] $RepositoryRoot
    )

    $ErrorActionPreference = 'Stop'

    if ($ResourceTestPath | Where-Object -FilterScript {
        (Split-Path -Path $_ -Leaf) -eq 'DSC_SqlSetup.Integration.Tests.ps1'
    })
    {
        throw 'SqlSetup is run by the prerequisite phase; do not include it in ResourceTestPath.'
    }

    Push-Location -LiteralPath $RepositoryRoot

    try
    {
        $buildScript = Join-Path -Path (Get-Location).Path -ChildPath 'build.ps1'

        # Initialize the existing dependency/module paths without running tests.
        & $buildScript -Tasks 'noop'

        if (-not $?)
        {
            throw 'SQL integration build initialization failed.'
        }

        if (-not (Get-Command -Name 'ConvertFrom-Yaml' -ListImported -ErrorAction 'SilentlyContinue'))
        {
            $yamlManifest = Get-ChildItem -Path './output/RequiredModules/powershell-yaml' `
                -Filter 'powershell-yaml.psd1' -Recurse -ErrorAction 'Stop' | Select-Object -First 1

            if ($null -eq $yamlManifest)
            {
                throw 'The resolved powershell-yaml dependency is missing.'
            }

            Import-Module -Name $yamlManifest.FullName -ErrorAction 'Stop'
        }
        $buildInfo = Get-Content -LiteralPath './build.yaml' -Raw | ConvertFrom-Yaml

        # BuildInfo replaces the full build configuration, not just this property.
        $hadSkipPolicy = $buildInfo.Pester.Configuration.Run.ContainsKey('SkipRemainingOnFailure')
        $originalSkipPolicy = $buildInfo.Pester.Configuration.Run.SkipRemainingOnFailure
        $buildInfo.Pester.Configuration.Run.SkipRemainingOnFailure = 'Run'
        $buildInfo.Pester.Configuration.TestResult.OutputPath = 'NUnit_IntegrationSetup.xml'
        Write-Information -MessageData 'Running SQL integration prerequisite/setup phase.' -InformationAction 'Continue'
        Invoke-SqlIntegrationBuildPhase -BuildScript $buildScript -TestConfiguration $TestConfiguration `
            -TestPath 'tests/Integration/Resources/DSC_SqlSetup.Integration.Tests.ps1' -BuildInfo $buildInfo

        if ($hadSkipPolicy)
        {
            $buildInfo.Pester.Configuration.Run.SkipRemainingOnFailure = $originalSkipPolicy
        }
        else
        {
            $buildInfo.Pester.Configuration.Run.Remove('SkipRemainingOnFailure')
        }

        $buildInfo.Pester.Configuration.TestResult.OutputPath = 'NUnit_IntegrationResources.xml'
        Write-Information -MessageData 'SQL integration setup passed; starting dependent resource tests.' -InformationAction 'Continue'
        Invoke-SqlIntegrationBuildPhase -BuildScript $buildScript -TestConfiguration $TestConfiguration `
            -TestPath $ResourceTestPath -BuildInfo $buildInfo
    }
    finally
    {
        Pop-Location
    }
}

if ($MyInvocation.InvocationName -ne '.')
{
    Invoke-SqlResourceIntegrationTest -TestConfiguration $TestConfiguration `
        -ResourceTestPath $ResourceTestPath -RepositoryRoot $RepositoryRoot
}
