BeforeAll {
    Import-Module -Name (Join-Path -Path $PSScriptRoot -ChildPath '../TestHelpers/IntegrationPreflight.psm1') -Force -ErrorAction 'Stop'
}

Describe 'Integration SQL access checkpoint' {
    InModuleScope 'IntegrationPreflight' {
        BeforeEach {
            $configurationData = @{
                AllNodes = @(@{
                    NodeName = 'localhost'
                    DatabaseEngineNamedInstanceName = 'DSCSQLTEST'
                    DatabaseEngineDefaultInstanceName = 'MSSQLSERVER'
                    SqlInstallAccountUserName = 'TESTHOST\SqlInstall'
                    SqlInstallAccountPassword = 'disposable-installer'
                    SqlAdministratorAccountUserName = 'TESTHOST\SqlAdmin'
                    SqlAdministratorAccountPassword = 'disposable-administrator'
                })
            }

            Mock -CommandName Invoke-SqlIntegrationPreflightCheck
        }

        It 'Checks the named instance under one shared deadline for both downstream identities' {
            Invoke-SqlIntegrationSqlPreflight -ConfigurationData $configurationData -InstanceType 'Named' -TimeoutSeconds 7

            Should-Invoke -CommandName Invoke-SqlIntegrationPreflightCheck -Times 1 -Exactly -ParameterFilter {
                $requests = @($ArgumentList[0])
                $Name -eq 'SQL access Named' -and $TimeoutSeconds -eq 7 -and $requests.Count -eq 2 -and
                @($requests | Where-Object { $_.InstanceName -ne 'DSCSQLTEST' -or $_.ServerName -ne 'localhost' }).Count -eq 0
            }
        }

        It 'Checks the default publisher instance without accidentally targeting the named distributor' {
            Invoke-SqlIntegrationSqlPreflight -ConfigurationData $configurationData -InstanceType 'Default'

            Should-Invoke -CommandName Invoke-SqlIntegrationPreflightCheck -Times 1 -Exactly -ParameterFilter {
                $requests = @($ArgumentList[0])
                $Name -eq 'SQL access Default' -and $requests.Count -eq 2 -and
                @($requests | Where-Object InstanceName -NE 'MSSQLSERVER').Count -eq 0
            }
        }

        It 'Uses the configured setup and administrator credentials and requires their expected SQL access' {
            Invoke-SqlIntegrationSqlPreflight -ConfigurationData $configurationData -InstanceType 'Named'

            Should-Invoke -CommandName Invoke-SqlIntegrationPreflightCheck -Times 1 -Exactly -ParameterFilter {
                $requests = @($ArgumentList[0])
                $installer = $requests | Where-Object { $_.Credential.UserName -eq 'TESTHOST\SqlInstall' }
                $administrator = $requests | Where-Object { $_.Credential.UserName -eq 'TESTHOST\SqlAdmin' }
                $null -ne $installer -and $null -ne $administrator -and
                $installer.Credential.GetNetworkCredential().Password -eq 'disposable-installer' -and
                $administrator.Credential.GetNetworkCredential().Password -eq 'disposable-administrator' -and
                $installer.RequireSysAdmin -eq $true -and $administrator.RequireSysAdmin -eq $true
            }
        }

        It 'Does not require a different instance that has not been installed yet' {
            $configurationData.AllNodes[0].Remove('DatabaseEngineDefaultInstanceName')

            Invoke-SqlIntegrationSqlPreflight -ConfigurationData $configurationData -InstanceType 'Named'

            Should-Invoke -CommandName Invoke-SqlIntegrationPreflightCheck -Times 1 -Exactly
        }

        It 'Rejects a missing selected target before starting SQL work' {
            $configurationData.AllNodes[0].DatabaseEngineNamedInstanceName = ''

            { Invoke-SqlIntegrationSqlPreflight -ConfigurationData $configurationData -InstanceType 'Named' } |
                Should-Throw -ExceptionMessage '*DatabaseEngineNamedInstanceName*'

            Should-Invoke -CommandName Invoke-SqlIntegrationPreflightCheck -Times 0 -Exactly
        }

        It 'Propagates authentication or permission rejection without retrying the checkpoint' {
            Mock -CommandName Invoke-SqlIntegrationPreflightCheck -MockWith {
                throw "Prerequisite 'SQL access Named' failed."
            }

            { Invoke-SqlIntegrationSqlPreflight -ConfigurationData $configurationData -InstanceType 'Named' } |
                Should-Throw -ExceptionMessage "*Prerequisite 'SQL access Named' failed*"

            Should-Invoke -CommandName Invoke-SqlIntegrationPreflightCheck -Times 1 -Exactly
        }
    }
}

Describe 'SQL installation access checkpoint placement' {
    BeforeAll {
        $setupPath = Join-Path -Path $PSScriptRoot -ChildPath '../Integration/Resources/DSC_SqlSetup.Integration.Tests.ps1'
        $tokens = $null
        $parseErrors = $null
        $setupAst = [System.Management.Automation.Language.Parser]::ParseFile(
            $setupPath, [ref] $tokens, [ref] $parseErrors
        )
        if ($parseErrors.Count -gt 0)
        {
            throw 'Integration setup source could not be parsed.'
        }
    }

    It 'Checks <InstanceType> access immediately after its installation apply succeeds' -ForEach @(
        @{ InstanceType = 'Named'; ConfigurationName = 'InstallDatabaseEngineNamedInstanceAsSystem_Config' }
        @{ InstanceType = 'Default'; ConfigurationName = 'InstallDatabaseEngineDefaultInstanceAsUser_Config' }
    ) {
        $contexts = @($setupAst.FindAll({
            param ($node)
            $node -is [System.Management.Automation.Language.CommandAst] -and $node.GetCommandName() -eq 'Context'
        }, $true) | Where-Object { $_.Extent.Text.Contains($ConfigurationName) })
        $contexts.Count | Should-Be 1
        $installationTest = $contexts[0].FindAll({
            param ($node)
            $node -is [System.Management.Automation.Language.CommandAst] -and $node.GetCommandName() -eq 'It'
        }, $true) | Select-Object -First 1
        $commands = @($installationTest.FindAll({
            param ($node)
            $node -is [System.Management.Automation.Language.CommandAst]
        }, $true))
        $apply = @($commands | Where-Object { $_.GetCommandName() -eq 'Start-DscConfiguration' })
        $checks = @($commands | Where-Object { $_.GetCommandName() -eq 'Invoke-SqlIntegrationSqlPreflight' })
        $apply.Count | Should-Be 1
        $checks.Count | Should-Be 1
        $checks[0].Extent.StartOffset | Should-BeGreaterThan $apply[0].Extent.EndOffset

        $instanceArgument = $null
        for ($index = 0; $index -lt $checks[0].CommandElements.Count - 1; $index++)
        {
            if ($checks[0].CommandElements[$index] -is [System.Management.Automation.Language.CommandParameterAst] -and
                $checks[0].CommandElements[$index].ParameterName -eq 'InstanceType')
            {
                $instanceArgument = $checks[0].CommandElements[$index + 1].SafeGetValue()
            }
        }
        $instanceArgument | Should-Be $InstanceType
    }
}
