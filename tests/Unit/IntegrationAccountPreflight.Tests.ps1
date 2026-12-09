BeforeAll {
    Import-Module -Name (Join-Path -Path $PSScriptRoot -ChildPath '../TestHelpers/IntegrationPreflight.psm1') -Force -ErrorAction 'Stop'
}

Describe 'Integration account credential checkpoint' {
    InModuleScope 'IntegrationPreflight' {
        BeforeEach {
            $node = @{
                NodeName = 'localhost'
                DatabaseEngineDefaultInstanceName = 'MSSQLSERVER'
                DatabaseEngineNamedInstanceName = 'DSCSQLTEST'
                SMOModuleName = 'SqlServer'
                SMOModuleVersion = '22.4.5.1'
                ImagePath = 'C:\Temp\SqlServer.iso'
                DriveLetter = 'E'
            }

            foreach ($role in @('SqlInstall', 'SqlAdministrator', 'SqlServicePrimary',
                'SqlAgentServicePrimary', 'SqlServiceSecondary', 'SqlAgentServiceSecondary'))
            {
                $node['{0}AccountUserName' -f $role] = 'TESTHOST\{0}' -f $role
                $node['{0}AccountPassword' -f $role] = 'disposable-{0}' -f $role
            }

            $configurationData = @{ AllNodes = @($node) }

            Mock -CommandName Invoke-SqlIntegrationPreflightCheck
        }

        It 'Checks all configured identities within one bounded credential checkpoint' {
            Invoke-SqlIntegrationAccountPreflight -ConfigurationData $configurationData -TimeoutSeconds 10

            Should-Invoke -CommandName Invoke-SqlIntegrationPreflightCheck -Times 1 -Exactly -ParameterFilter {
                $Name -eq 'Credentials' -and $TimeoutSeconds -eq 10 -and
                @($ArgumentList[0]).Count -eq 6 -and $null -ne $ScriptBlock
            }
        }

        It 'Uses each configured password without substituting the primary service password' {
            Invoke-SqlIntegrationAccountPreflight -ConfigurationData $configurationData

            Should-Invoke -CommandName Invoke-SqlIntegrationPreflightCheck -Times 1 -Exactly -ParameterFilter {
                $credentials = @($ArgumentList[0])
                $primary = $credentials | Where-Object { $_.Credential.UserName -eq 'TESTHOST\SqlServicePrimary' }
                $secondary = $credentials | Where-Object { $_.Credential.UserName -eq 'TESTHOST\SqlServiceSecondary' }
                $null -ne $primary -and $null -ne $secondary -and
                $primary.Credential.GetNetworkCredential().Password -eq 'disposable-SqlServicePrimary' -and
                $secondary.Credential.GetNetworkCredential().Password -eq 'disposable-SqlServiceSecondary'
            }
        }

        It 'Propagates a failed credential checkpoint instead of allowing setup to continue' {
            Mock -CommandName Invoke-SqlIntegrationPreflightCheck -MockWith {
                throw "Prerequisite 'Credentials' failed."
            }

            { Invoke-SqlIntegrationAccountPreflight -ConfigurationData $configurationData } |
                Should-Throw -ExceptionMessage "*Prerequisite 'Credentials' failed*"

            Should-Invoke -CommandName Invoke-SqlIntegrationPreflightCheck -Times 1 -Exactly
        }

        It 'Rejects incomplete credentials without starting a worker' {
            $configurationData.AllNodes[0].SqlInstallAccountPassword = ''

            { Invoke-SqlIntegrationAccountPreflight -ConfigurationData $configurationData } |
                Should-Throw -ExceptionMessage '*SqlInstallAccountPassword*'

            Should-Invoke -CommandName Invoke-SqlIntegrationPreflightCheck -Times 0 -Exactly
        }
    }
}

Describe 'SQL setup prerequisite ordering' {
    It 'Checks account credentials before the first media download' {
        $setupPath = Join-Path -Path $PSScriptRoot -ChildPath '../Integration/Resources/DSC_SqlSetup.Integration.Tests.ps1'
        $tokens = $null
        $parseErrors = $null
        $setupAst = [System.Management.Automation.Language.Parser]::ParseFile(
            $setupPath, [ref] $tokens, [ref] $parseErrors
        )

        $parseErrors.Count | Should-Be 0
        $commands = $setupAst.FindAll({
            param ($node)
            $node -is [System.Management.Automation.Language.CommandAst]
        }, $true)

        $credentialChecks = @($commands | Where-Object {
            $_.GetCommandName() -eq 'Invoke-SqlIntegrationAccountPreflight'
        })
        $downloads = @($commands | Where-Object { $_.GetCommandName() -eq 'Invoke-WebRequest' })

        $credentialChecks.Count | Should-BeGreaterThan 0
        $downloads.Count | Should-BeGreaterThan 0
        $credentialChecks[0].Extent.StartOffset | Should-BeLessThan $downloads[0].Extent.StartOffset
    }
}
