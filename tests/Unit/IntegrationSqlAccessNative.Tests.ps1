Describe 'Native SQL access probe contracts' -Skip:($env:OS -ne 'Windows_NT') {
    BeforeAll {
        Import-Module -Name (Join-Path -Path $PSScriptRoot -ChildPath '../TestHelpers/IntegrationPreflight.psm1') -Force -ErrorAction 'Stop'
        & (Get-Module IntegrationPreflight) { Initialize-SqlIntegrationAccess }
    }

    It 'Accepts confirmed administrative membership' {
        [SqlServerDscIntegrationAccess]::AssertPermissionResult(1)
    }

    It 'Rejects <Case> instead of treating it as established administrative access' -ForEach @(
        @{ Case = 'nonmembership'; Value = 0 }
        @{ Case = 'indeterminate membership'; Value = [System.DBNull]::Value }
        @{ Case = 'missing result'; Value = $null }
        @{ Case = 'unexpected result type'; Value = '1' }
    ) {
        { [SqlServerDscIntegrationAccess]::AssertPermissionResult($Value) } |
            Should-Throw -ExceptionMessage '*administrative access*'
    }

    It 'Selects <Instance> without changing the authenticated account' -ForEach @(
        @{ Instance = 'MSSQLSERVER'; ExpectedServer = 'localhost' }
        @{ Instance = 'DSCSQLTEST'; ExpectedServer = 'localhost\DSCSQLTEST' }
    ) {
        $connectionString = [SqlServerDscIntegrationAccess]::BuildConnectionString('localhost', $Instance, 2)
        $builder = [System.Data.SqlClient.SqlConnectionStringBuilder]::new($connectionString)
        $builder.PSBase.DataSource | Should-Be $ExpectedServer
        $builder.PSBase.InitialCatalog | Should-Be 'master'
    }

    It 'Uses integrated security without SQL credentials or pooled identity reuse' {
        $connectionString = [SqlServerDscIntegrationAccess]::BuildConnectionString('localhost', 'MSSQLSERVER', 2)
        $builder = [System.Data.SqlClient.SqlConnectionStringBuilder]::new($connectionString)
        ($builder.PSBase.IntegratedSecurity -and -not $builder.PSBase.Pooling -and
            [String]::IsNullOrEmpty($builder.PSBase.UserID) -and [String]::IsNullOrEmpty($builder.PSBase.Password)) | Should-BeTrue
        $builder.PSBase.ConnectRetryCount | Should-Be 0
        $builder.PSBase.ConnectTimeout | Should-Be 2
    }

    It 'Rejects operation timeout <Timeout> before connection work' -ForEach @(
        @{ Timeout = 0 }
        @{ Timeout = 6 }
    ) {
        { [SqlServerDscIntegrationAccess]::BuildConnectionString('localhost', 'MSSQLSERVER', $Timeout) } |
            Should-Throw -ExceptionMessage '*timeout*'
    }

    It 'Preserves a Windows credential over the private worker pipe without returning its password' {
        $credential = [System.Management.Automation.PSCredential]::new(
            'TESTHOST\TransportFixture',
            (ConvertTo-SecureString -String 'disposable-transport-fixture' -AsPlainText -Force)
        )
        $result = Invoke-SqlIntegrationPreflightCheck -Name 'Credential transport fixture' -ArgumentList $credential -ScriptBlock {
            param ($Credential)
            [PSCustomObject] @{
                IsCredential = $Credential -is [System.Management.Automation.PSCredential]
                Matches = $Credential.GetNetworkCredential().Password -eq 'disposable-transport-fixture'
            }
        }

        $result.IsCredential | Should-BeTrue
        $result.Matches | Should-BeTrue
        ($result | Out-String) | Should-NotMatchString 'disposable-transport-fixture'
    }

    It 'Reports a known permission category and identity label without exposing raw errors' {
        { Invoke-SqlIntegrationPreflightCheck -Name 'Diagnostic fixture' -ScriptBlock {
                $failure = [System.InvalidOperationException]::new('Required SQL administrative access was not established.')
                $failure.Data['SqlServerDscPreflightRole'] = 'SqlAdministrator'
                throw $failure
            }
        } | Should-Throw -ExceptionMessage '*SqlRoleNotEstablished*SqlAdministrator*'
    }

    It 'Does not export arbitrary exception metadata as an identity label' {
        $failure = try
        {
            Invoke-SqlIntegrationPreflightCheck -Name 'Diagnostic fixture' -ScriptBlock {
                $failure = [System.InvalidOperationException]::new('Required SQL administrative access was not established.')
                $failure.Data['SqlServerDscPreflightRole'] = 'secret-diagnostic-sentinel'
                throw $failure
            }
        }
        catch { $_ }

        $failure.Exception.Message | Should-MatchString 'SqlRoleNotEstablished'
        ($failure | Out-String) | Should-NotMatchString 'secret-diagnostic-sentinel'
    }

    It 'Bounds an uncooperative native call including worker cleanup' {
        $marker = Join-Path -Path $TestDrive -ChildPath 'native-worker-started.txt'
        $existingJobs = @(Get-Job | ForEach-Object Id)
        $timer = [System.Diagnostics.Stopwatch]::StartNew()

        { Invoke-SqlIntegrationPreflightCheck -Name 'Native timeout fixture' -TimeoutSeconds 2 -ArgumentList $marker -ScriptBlock {
                param ($Marker)
                Add-Type -TypeDefinition @'
using System.Runtime.InteropServices;
public static class SqlPreflightBlockingFixture
{
    [DllImport("kernel32.dll", ExactSpelling = true)]
    public static extern void Sleep(uint milliseconds);
}
'@
                Set-Content -LiteralPath $Marker -Value $PID
                [SqlPreflightBlockingFixture]::Sleep(8000)
            }
        } | Should-Throw -ExceptionMessage '*timed out*'

        Test-Path -LiteralPath $marker | Should-BeTrue
        $timer.Elapsed.TotalSeconds | Should-BeLessThan 5
        $workerId = [System.Int32] (Get-Content -LiteralPath $marker)
        @(Get-Process -Id $workerId -ErrorAction SilentlyContinue).Count | Should-Be 0
        @(Get-Job | Where-Object Id -NotIn $existingJobs).Count | Should-Be 0
    }

    It 'Bounds a real SQL pre-login timeout against a local non-SQL listener' {
        $listener = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0)
        $timer = [System.Diagnostics.Stopwatch]::StartNew()
        $failure = $null
        try
        {
            $listener.Start()
            $endpoint = 'tcp:127.0.0.1,{0}' -f $listener.LocalEndpoint.Port
            try
            {
                [SqlServerDscIntegrationAccess]::AssertCurrentSqlAccess($endpoint, 'MSSQLSERVER', 1, $true)
            }
            catch { $failure = $_ }
        }
        finally { $listener.Stop() }

        $failure.Exception.InnerException.GetType().FullName | Should-Be 'System.Data.SqlClient.SqlException'
        $timer.Elapsed.TotalSeconds | Should-BeLessThan 8
    }
}
