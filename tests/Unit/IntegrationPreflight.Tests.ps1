BeforeAll {
    $preflightModulePath = Join-Path -Path $PSScriptRoot -ChildPath '../TestHelpers/IntegrationPreflight.psm1'

    if (Test-Path -LiteralPath $preflightModulePath)
    {
        Import-Module -Name $preflightModulePath -Force -ErrorAction 'Stop'
    }
}

Describe 'SQL integration prerequisite configuration' {
    BeforeEach {
        $configurationData = @{
            AllNodes = @(
                @{
                    NodeName = 'localhost'
                    DatabaseEngineDefaultInstanceName = 'MSSQLSERVER'
                    DatabaseEngineNamedInstanceName = 'DSCSQLTEST'
                    SMOModuleName = 'SqlServer'
                    SMOModuleVersion = '22.4.5.1'
                    ImagePath = 'C:\Temp\SqlServer.iso'
                    DriveLetter = 'E'
                    SqlInstallAccountUserName = 'TESTHOST\SqlInstall'
                    SqlInstallAccountPassword = 'disposable-test-value'
                    SqlAdministratorAccountUserName = 'TESTHOST\SqlAdmin'
                    SqlAdministratorAccountPassword = 'disposable-test-value'
                    SqlServicePrimaryAccountUserName = 'TESTHOST\svc-SqlPrimary'
                    SqlServicePrimaryAccountPassword = 'disposable-test-value'
                    SqlAgentServicePrimaryAccountUserName = 'TESTHOST\svc-SqlAgentPri'
                    SqlAgentServicePrimaryAccountPassword = 'disposable-test-value'
                    SqlServiceSecondaryAccountUserName = 'TESTHOST\svc-SqlSecondary'
                    SqlServiceSecondaryAccountPassword = 'disposable-test-value'
                    SqlAgentServiceSecondaryAccountUserName = 'TESTHOST\svc-SqlAgentSec'
                    SqlAgentServiceSecondaryAccountPassword = 'disposable-test-value'
                }
            )
        }
    }

    It 'Accepts complete configuration before the media file or accounts exist' {
        Assert-SqlIntegrationConfiguration -ConfigurationData $configurationData
    }

    It 'Rejects configuration without an executable node' {
        $configurationData.AllNodes = @(@{ NodeName = '*' })

        { Assert-SqlIntegrationConfiguration -ConfigurationData $configurationData } |
            Should-Throw -ExceptionMessage '*No integration target node*'
    }

    It 'Rejects a missing setup identity before provisioning' {
        $configurationData.AllNodes[0].SqlInstallAccountUserName = ' '

        { Assert-SqlIntegrationConfiguration -ConfigurationData $configurationData } |
            Should-Throw -ExceptionMessage '*SqlInstallAccountUserName*'
    }

    It 'Rejects a missing password without printing other credential values' {
        $configurationData.AllNodes[0].SqlInstallAccountPassword = ''

        $failure = try
        {
            Assert-SqlIntegrationConfiguration -ConfigurationData $configurationData
        }
        catch
        {
            $_
        }

        $failure.Exception.Message | Should-MatchString 'SqlInstallAccountPassword'
        $failure.Exception.Message | Should-NotMatchString 'disposable-test-value'
    }

    It 'Rejects identical default and named instance targets' {
        $configurationData.AllNodes[0].DatabaseEngineNamedInstanceName = 'MSSQLSERVER'

        { Assert-SqlIntegrationConfiguration -ConfigurationData $configurationData } |
            Should-Throw -ExceptionMessage '*distinct*instance*'
    }

    It 'Does not require excluded database engine instance targets' {
        $configurationData.AllNodes[0].Remove('DatabaseEngineDefaultInstanceName')
        $configurationData.AllNodes[0].Remove('DatabaseEngineNamedInstanceName')

        Assert-SqlIntegrationConfiguration -ConfigurationData $configurationData `
            -SkipDatabaseEngineInstance -SkipDatabaseEngineDefaultInstance
    }

    It 'Allows a skipped default target while still validating the named target' {
        $configurationData.AllNodes[0].Remove('DatabaseEngineDefaultInstanceName')

        Assert-SqlIntegrationConfiguration -ConfigurationData $configurationData -SkipDatabaseEngineDefaultInstance
    }

    It 'Allows a skipped named target while still validating the default target' {
        $configurationData.AllNodes[0].Remove('DatabaseEngineNamedInstanceName')

        Assert-SqlIntegrationConfiguration -ConfigurationData $configurationData -SkipDatabaseEngineInstance
    }

    It 'Does not hide a missing active default target when only the named target is skipped' {
        $configurationData.AllNodes[0].Remove('DatabaseEngineDefaultInstanceName')

        { Assert-SqlIntegrationConfiguration -ConfigurationData $configurationData -SkipDatabaseEngineInstance } |
            Should-Throw -ExceptionMessage '*DatabaseEngineDefaultInstanceName*'
    }
}

Describe 'Bounded integration prerequisite checkpoint' {
    It 'Returns the result of a successful check' {
        $result = Invoke-SqlIntegrationPreflightCheck -Name 'Credentials' -TimeoutSeconds 10 -ScriptBlock {
            'identity-verified'
        }

        $result | Should-Be 'identity-verified'
    }

    It 'Fails on a rejected check rather than continuing or exposing its secret-bearing error' {
        $failure = try
        {
            Invoke-SqlIntegrationPreflightCheck -Name 'Credentials' -TimeoutSeconds 10 -ScriptBlock {
                throw 'Credential rejected: secret-test-sentinel'
            }
        }
        catch
        {
            $_
        }

        $failure.Exception.Message | Should-MatchString "Prerequisite 'Credentials' failed"
        ($failure | Out-String) | Should-NotMatchString 'secret-test-sentinel'
    }

    It 'Stops an unfinished probe within the checkpoint budget and leaves no probe job' {
        $existingJobIds = @(Get-Job | ForEach-Object Id)
        $timer = [System.Diagnostics.Stopwatch]::StartNew()

        { Invoke-SqlIntegrationPreflightCheck -Name 'Credentials' -TimeoutSeconds 2 -ScriptBlock {
                Start-Sleep -Seconds 60
            }
        } | Should-Throw -ExceptionMessage "*Prerequisite 'Credentials' timed out*"

        $timer.Elapsed.TotalSeconds | Should-BeLessThan 5
        @(Get-Job | Where-Object Id -NotIn $existingJobIds).Count | Should-Be 0
    }

    It 'Applies one deadline to sequential checks rather than resetting it for each identity' {
        $timer = [System.Diagnostics.Stopwatch]::StartNew()

        { Invoke-SqlIntegrationPreflightCheck -Name 'Credentials' -TimeoutSeconds 2 -ScriptBlock {
                foreach ($identity in 1..6)
                {
                    Start-Sleep -Seconds 1
                }
            }
        } | Should-Throw -ExceptionMessage "*Prerequisite 'Credentials' timed out*"

        $timer.Elapsed.TotalSeconds | Should-BeLessThan 5
    }
}
