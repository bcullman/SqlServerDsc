<#
    .SYNOPSIS
        Validates integration configuration and bounds prerequisite probes.

    .DESCRIPTION
        Configuration validation checks required values without accessing accounts
        or media that setup has not created yet. It accepts DSC wildcard defaults
        and excludes database engine targets when their tests are skipped.

        Invoke-SqlIntegrationPreflightCheck runs a self-contained probe in a child
        process with a shared timeout for all operations in that probe. Pass inputs
        explicitly through ArgumentList; parent session functions and variables are
        not inherited. The default probe limit is 25 seconds, reserving the remainder
        of a 30-second checkpoint budget for process cleanup. Probe errors are
        replaced with a sanitized phase failure rather than exposing remote details.
        The caller must terminate dependent work when the checkpoint throws.
        A directly owned process bounds uncooperative native calls as well as
        managed code. Credential payloads use a private pipe, not files or command
        arguments; cleanup never resolves an untrusted PID.

        SQL checkpoints authenticate the configured Windows identity, verify its
        effective SID, and use a non-pooled integrated SQL connection for a fixed
        read-only administrative-membership query. They do not prove SMO/RMO API
        compatibility or later service readiness.

        Invoke-SqlIntegrationAccountPreflight validates setup/admin accounts using
        interactive Windows logon, as required by DSC run-as. Service accounts use
        network authentication to check their passwords before installation grants
        service-logon rights. This does not verify SQL access or SMO impersonation.
        Native token handles and unmanaged password buffers are always released.
#>
function Get-SqlIntegrationNode
{
    [CmdletBinding()]
    param ([System.Object] $ConfigurationData)

    $defaults = $ConfigurationData.AllNodes | Where-Object -FilterScript { $_.NodeName -eq '*' }

    foreach ($node in @($ConfigurationData.AllNodes | Where-Object -FilterScript { $_.NodeName -ne '*' }))
    {
        $resolvedNode = @{}

        foreach ($sourceNode in @($defaults) + @($node))
        {
            if ($null -eq $sourceNode)
            {
                continue
            }

            if ($sourceNode -is [System.Collections.IDictionary])
            {
                foreach ($key in $sourceNode.Keys)
                {
                    $resolvedNode[$key] = $sourceNode[$key]
                }
            }
            else
            {
                foreach ($property in $sourceNode.PSObject.Properties)
                {
                    $resolvedNode[$property.Name] = $property.Value
                }
            }
        }

        $resolvedNode
    }
}

function Assert-SqlIntegrationConfiguration
{
    [CmdletBinding()]
    param
    (
        [Parameter(Mandatory = $true)]
        [System.Object] $ConfigurationData,

        [System.Management.Automation.SwitchParameter] $SkipDatabaseEngineInstance,

        [System.Management.Automation.SwitchParameter] $SkipDatabaseEngineDefaultInstance
    )

    $nodes = @(Get-SqlIntegrationNode -ConfigurationData $ConfigurationData)

    if ($nodes.Count -eq 0)
    {
        throw 'No integration target node is configured.'
    }

    $requiredProperties = @('NodeName', 'SMOModuleName', 'SMOModuleVersion', 'ImagePath', 'DriveLetter')

    foreach ($account in @('SqlInstall', 'SqlAdministrator', 'SqlServicePrimary',
        'SqlAgentServicePrimary', 'SqlServiceSecondary', 'SqlAgentServiceSecondary'))
    {
        $requiredProperties += '{0}AccountUserName' -f $account
        $requiredProperties += '{0}AccountPassword' -f $account
    }

    if (-not $SkipDatabaseEngineInstance)
    {
        $requiredProperties += 'DatabaseEngineNamedInstanceName'
    }

    if (-not $SkipDatabaseEngineDefaultInstance)
    {
        $requiredProperties += 'DatabaseEngineDefaultInstanceName'
    }

    foreach ($resolvedNode in $nodes)
    {
        foreach ($propertyName in $requiredProperties)
        {
            if ([System.String]::IsNullOrWhiteSpace([System.String] $resolvedNode[$propertyName]))
            {
                # Values can contain credentials; report only the missing property's name.
                throw ('Required integration configuration property "{0}" is missing.' -f $propertyName)
            }
        }

        if (-not $SkipDatabaseEngineInstance -and -not $SkipDatabaseEngineDefaultInstance -and
            $resolvedNode.DatabaseEngineDefaultInstanceName -eq $resolvedNode.DatabaseEngineNamedInstanceName)
        {
            throw 'Integration setup requires distinct default and named instance targets.'
        }

        if ($resolvedNode.DriveLetter -notmatch '^[A-Za-z]$')
        {
            throw 'Integration configuration DriveLetter must be one letter.'
        }
    }
}

function Invoke-SqlIntegrationPreflightCheck
{
    [CmdletBinding()]
    param
    (
        [Parameter(Mandatory = $true)]
        [ValidatePattern('^[A-Za-z][A-Za-z0-9 _-]{0,63}$')]
        [System.String] $Name,

        [Parameter(Mandatory = $true)]
        [System.Management.Automation.ScriptBlock] $ScriptBlock,

        [System.Object[]] $ArgumentList = @(),

        [ValidateRange(1, 25)]
        [System.Int32] $TimeoutSeconds = 25
    )

    $timer = [System.Diagnostics.Stopwatch]::StartNew()
    $process = [System.Diagnostics.Process]::new()
    $started = $false
    $failureDetail = ''
    $worker = {
        $ErrorActionPreference = 'Stop'
        try
        {
            $inputText = [System.Text.Encoding]::UTF8.GetString([System.Convert]::FromBase64String([Console]::In.ReadToEnd()))
            $request = [System.Management.Automation.PSSerializer]::Deserialize($inputText)
            $arguments = $request.Arguments
            $results = @(& ([System.Management.Automation.ScriptBlock]::Create($request.ActionText)) @arguments 3>$null 4>$null 5>$null 6>$null)
            $response = @{ Success = $true; Output = $results }
            $text = [System.Management.Automation.PSSerializer]::Serialize($response, 20)
            [Console]::Out.Write([System.Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($text)))
            exit 0
        }
        catch
        {
            # Export only known categories and role labels, never exception text.
            $code = ''
            $role = ''
            $current = $_.Exception
            for ($depth = 0; $null -ne $current -and $depth -lt 8; $depth++)
            {
                $label = $current.Data['SqlServerDscPreflightRole']
                if ($label -in @('SqlInstall', 'SqlAdministrator', 'SqlServicePrimary',
                    'SqlAgentServicePrimary', 'SqlServiceSecondary', 'SqlAgentServiceSecondary'))
                {
                    $role = $label
                }
                switch ($current.Message)
                {
                    'Windows account authentication or required logon rights were rejected.' { $code = 'WindowsLogonRejected' }
                    'Required SQL administrative access was not established.' { $code = 'SqlRoleNotEstablished' }
                    'The required Windows execution identity was not established.' { $code = 'WindowsIdentityMismatch' }
                }
                if ($current.GetType().FullName -eq 'System.Data.SqlClient.SqlException')
                {
                    $code = 'SqlAccessError'
                    if ($current.Number -in @(18452, 18456)) { $code = 'SqlLoginRejected' }
                    if ($current.Number -eq -2) { $code = 'SqlConnectionTimeout' }
                }
                $current = $current.InnerException
            }
            $response = @{ Success = $false; Code = $code; Role = $role }
            $text = [System.Management.Automation.PSSerializer]::Serialize($response, 20)
            [Console]::Out.Write([System.Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($text)))
            exit 1
        }
    }

    try
    {
        $executable = 'pwsh'
        if ($env:OS -eq 'Windows_NT')
        {
            $executable = 'pwsh.exe'
            if ($PSVersionTable.PSEdition -eq 'Desktop')
            {
                $executable = 'powershell.exe'
            }
        }

        $startInfo = [System.Diagnostics.ProcessStartInfo]::new()
        $startInfo.FileName = Join-Path -Path $PSHOME -ChildPath $executable
        $encodedWorker = [System.Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($worker.ToString()))
        $startInfo.Arguments = '-NoLogo -NoProfile -NonInteractive -EncodedCommand {0}' -f $encodedWorker
        $startInfo.UseShellExecute = $false
        $startInfo.CreateNoWindow = $true
        $startInfo.RedirectStandardInput = $true
        $startInfo.RedirectStandardOutput = $true
        $startInfo.RedirectStandardError = $true
        $process.StartInfo = $startInfo
        $started = $process.Start()

        # Drain both output pipes asynchronously so diagnostics cannot fill a pipe
        # and block exit. Inputs are serialized only into the worker's private pipe.
        $outputTask = $process.StandardOutput.ReadToEndAsync()
        $errorTask = $process.StandardError.ReadToEndAsync()
        $request = @{ ActionText = $ScriptBlock.ToString(); Arguments = $ArgumentList }
        $serialized = [System.Management.Automation.PSSerializer]::Serialize($request, 20)
        $process.StandardInput.Write([System.Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($serialized)))
        $process.StandardInput.Close()

        $remainingMilliseconds = [System.Math]::Floor(($TimeoutSeconds - $timer.Elapsed.TotalSeconds) * 1000)
        if ($remainingMilliseconds -le 0 -or -not $process.WaitForExit([System.Int32] $remainingMilliseconds))
        {
            throw [System.TimeoutException]::new(('Prerequisite ''{0}'' timed out.' -f $Name))
        }

        $encodedResult = $outputTask.GetAwaiter().GetResult()
        $null = $errorTask.GetAwaiter().GetResult()
        $resultText = [System.Text.Encoding]::UTF8.GetString([System.Convert]::FromBase64String($encodedResult))
        $result = [System.Management.Automation.PSSerializer]::Deserialize($resultText)
        if ($process.ExitCode -ne 0 -or -not $result.Success)
        {
            $details = @()
            if ($result.Code -in @('WindowsLogonRejected', 'SqlRoleNotEstablished', 'WindowsIdentityMismatch',
                'SqlAccessError', 'SqlLoginRejected', 'SqlConnectionTimeout'))
            {
                $details += $result.Code
            }
            if ($result.Role -in @('SqlInstall', 'SqlAdministrator', 'SqlServicePrimary',
                'SqlAgentServicePrimary', 'SqlServiceSecondary', 'SqlAgentServiceSecondary'))
            {
                $details += $result.Role
            }
            if ($details.Count -gt 0) { $failureDetail = ' ({0})' -f ($details -join ', ') }
            throw [System.InvalidOperationException]::new(('Prerequisite ''{0}'' failed.' -f $Name))
        }

        $result.Output
    }
    catch [System.TimeoutException]
    {
        throw [System.TimeoutException]::new(('Prerequisite ''{0}'' timed out.' -f $Name))
    }
    catch
    {
        throw [System.InvalidOperationException]::new(('Prerequisite ''{0}'' failed{1}.' -f $Name, $failureDetail))
    }
    finally
    {
        try
        {
            if ($started -and -not $process.HasExited)
            {
                # This handle belongs to the process started above; no PID lookup
                # or remoting stop acknowledgment is needed for forced cleanup.
                $process.Kill()
                $null = $process.WaitForExit(1000)
            }
        }
        catch
        {
            if ($started -and -not $process.HasExited)
            {
                throw [System.InvalidOperationException]::new(('Prerequisite ''{0}'' worker cleanup failed.' -f $Name))
            }
        }
        finally
        {
            $process.Dispose()
        }
        Write-Verbose -Message ('Prerequisite "{0}" finished after {1:N2} seconds.' -f $Name, $timer.Elapsed.TotalSeconds)
    }
}

function Invoke-SqlIntegrationAccountPreflight
{
    [System.Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidUsingConvertToSecureStringWithPlainText', '', Justification = 'Converts existing disposable integration configuration values to PSCredential without logging them.')]
    [CmdletBinding()]
    param
    (
        [Parameter(Mandatory = $true)]
        [System.Object] $ConfigurationData,

        [System.Management.Automation.SwitchParameter] $SkipDatabaseEngineInstance,

        [System.Management.Automation.SwitchParameter] $SkipDatabaseEngineDefaultInstance,

        [ValidateRange(1, 25)]
        [System.Int32] $TimeoutSeconds = 25
    )

    Assert-SqlIntegrationConfiguration -ConfigurationData $ConfigurationData `
        -SkipDatabaseEngineInstance:$SkipDatabaseEngineInstance -SkipDatabaseEngineDefaultInstance:$SkipDatabaseEngineDefaultInstance
    $accounts = @(foreach ($node in Get-SqlIntegrationNode -ConfigurationData $ConfigurationData)
    {
        # LogonUser authenticates on this computer, not on an arbitrary remote node.
        if ($node.NodeName -notin @('localhost', '.', $env:COMPUTERNAME))
        {
            throw 'Account preflight requires a local integration target.'
        }

        foreach ($role in @('SqlInstall', 'SqlAdministrator', 'SqlServicePrimary',
            'SqlAgentServicePrimary', 'SqlServiceSecondary', 'SqlAgentServiceSecondary'))
        {
            $logonType = 3 # Network authentication checks service passwords before setup grants service-logon rights.

            if ($role -in @('SqlInstall', 'SqlAdministrator'))
            {
                $logonType = 2 # DSC PsDscRunAsCredential requires interactive logon rights.
            }

            [PSCustomObject] @{
                Role = $role
                LogonType = $logonType
                Credential = [System.Management.Automation.PSCredential]::new(
                    $node['{0}AccountUserName' -f $role],
                    (ConvertTo-SecureString -String $node['{0}AccountPassword' -f $role] -AsPlainText -Force)
                )
            }
        }
    })

    $probe = {
        param ($Accounts)

        $ErrorActionPreference = 'Stop'
        Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class SqlServerDscIntegrationLogon
{
    [DllImport("advapi32.dll", CharSet = CharSet.Unicode, SetLastError = true, ExactSpelling = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    public static extern bool LogonUserW(string user, string domain, IntPtr password,
        int logonType, int provider, out IntPtr token);

    [DllImport("kernel32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    public static extern bool CloseHandle(IntPtr handle);
}
'@

        foreach ($account in $Accounts)
        {
            $credential = $account.Credential
            $userName = $credential.UserName
            $domain = '.'

            if ($userName.Contains('\'))
            {
                $domain, $userName = $userName.Split(@([char] '\'), 2)
            }
            elseif ($userName.Contains('@'))
            {
                $domain = $null
            }

            $passwordPointer = [System.IntPtr]::Zero
            $token = [System.IntPtr]::Zero

            try
            {
                $passwordPointer = [System.Runtime.InteropServices.Marshal]::SecureStringToGlobalAllocUnicode($credential.Password)

                if (-not [SqlServerDscIntegrationLogon]::LogonUserW(
                    $userName, $domain, $passwordPointer, $account.LogonType, 0, [ref] $token))
                {
                    $failure = [System.InvalidOperationException]::new('Windows account authentication or required logon rights were rejected.')
                    $failure.Data['SqlServerDscPreflightRole'] = $account.Role
                    throw $failure
                }
            }
            finally
            {
                if ($token -ne [System.IntPtr]::Zero)
                {
                    $null = [SqlServerDscIntegrationLogon]::CloseHandle($token)
                }

                if ($passwordPointer -ne [System.IntPtr]::Zero)
                {
                    [System.Runtime.InteropServices.Marshal]::ZeroFreeGlobalAllocUnicode($passwordPointer)
                }
            }
        }
    }

    Invoke-SqlIntegrationPreflightCheck -Name 'Credentials' -TimeoutSeconds $TimeoutSeconds `
        -ScriptBlock $probe -ArgumentList (, $accounts)
}

function Initialize-SqlIntegrationAccess
{
    [CmdletBinding()]
    param ()

    if ('SqlServerDscIntegrationAccess' -as [System.Type])
    {
        return
    }

    $references = @('System.Data.dll', 'System.Core.dll')

    if ($PSVersionTable.PSEdition -eq 'Core')
    {
        $references = @((Get-ChildItem -Path (Join-Path $PSHOME 'ref') -Filter '*.dll').FullName)
        $references += [System.Data.SqlClient.SqlConnection].Assembly.Location
    }

    $compilerParameters = @{
        Path = Join-Path -Path $PSScriptRoot -ChildPath 'IntegrationSqlAccess.cs'
        ReferencedAssemblies = $references
        ErrorAction = 'Stop'
    }

    if ($PSVersionTable.PSEdition -eq 'Core')
    {
        # The Framework-compatible client still works on Core but is deprecated
        # and can reference an older System.Data.Common than PowerShell ships.
        $compilerParameters.CompilerOptions = @('/nowarn:1701,0618')
    }

    Add-Type @compilerParameters
}

function Invoke-SqlIntegrationSqlPreflight
{
    [System.Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidUsingConvertToSecureStringWithPlainText', '', Justification = 'Converts existing disposable integration configuration values to PSCredential without logging them.')]
    [CmdletBinding()]
    param
    (
        [Parameter(Mandatory = $true)]
        [System.Object] $ConfigurationData,

        [Parameter(Mandatory = $true)]
        [ValidateSet('Named', 'Default')]
        [System.String] $InstanceType,

        [ValidateRange(1, 25)]
        [System.Int32] $TimeoutSeconds = 25
    )

    $nodes = @(Get-SqlIntegrationNode -ConfigurationData $ConfigurationData)

    if ($nodes.Count -eq 0)
    {
        throw 'No integration target node is configured.'
    }

    $instanceProperty = 'DatabaseEngine{0}InstanceName' -f $InstanceType
    $requests = @(foreach ($node in $nodes)
    {
        foreach ($propertyName in @('NodeName', $instanceProperty,
            'SqlInstallAccountUserName', 'SqlInstallAccountPassword',
            'SqlAdministratorAccountUserName', 'SqlAdministratorAccountPassword'))
        {
            if ([System.String]::IsNullOrWhiteSpace([System.String] $node[$propertyName]))
            {
                throw ('Required SQL access configuration property "{0}" is missing.' -f $propertyName)
            }
        }

        if ($node.NodeName -notin @('localhost', '.', $env:COMPUTERNAME))
        {
            throw 'SQL access preflight requires a local integration target.'
        }

        foreach ($role in @('SqlInstall', 'SqlAdministrator'))
        {
            [PSCustomObject] @{
                ServerName = $node.NodeName
                InstanceName = $node[$instanceProperty]
                Role = $role
                RequireSysAdmin = $true
                Credential = [System.Management.Automation.PSCredential]::new(
                    $node['{0}AccountUserName' -f $role],
                    (ConvertTo-SecureString -String $node['{0}AccountPassword' -f $role] -AsPlainText -Force)
                )
            }
        }
    })

    $probe = {
        param ($Requests, $ModulePath, $BudgetSeconds)

        $ErrorActionPreference = 'Stop'
        $timer = [System.Diagnostics.Stopwatch]::StartNew()
        $module = Import-Module -Name $ModulePath -PassThru -ErrorAction 'Stop'
        & $module { Initialize-SqlIntegrationAccess }

        foreach ($request in $Requests)
        {
            $remaining = $BudgetSeconds - $timer.Elapsed.TotalSeconds

            if ($remaining -lt 2)
            {
                throw 'SQL access checkpoint exhausted its shared operation budget.'
            }

            # Reserve time for both connection and query, without giving each a fresh budget.
            $operationTimeout = [System.Int32] [System.Math]::Floor([System.Math]::Min(5, $remaining / 2))
            try
            {
                [SqlServerDscIntegrationAccess]::AssertSqlAccess(
                    $request.Credential.UserName, $request.Credential.Password,
                    $request.ServerName, $request.InstanceName, $operationTimeout, $request.RequireSysAdmin
                )
            }
            catch
            {
                $failure = [System.InvalidOperationException]::new('SQL access check failed.', $_.Exception)
                $failure.Data['SqlServerDscPreflightRole'] = $request.Role
                throw $failure
            }
        }
    }

    Write-Verbose -Message ('SQL access preflight target: {0} instance; configured identity roles: SqlInstall, SqlAdministrator.' -f $InstanceType)
    Invoke-SqlIntegrationPreflightCheck -Name ('SQL access {0}' -f $InstanceType) -TimeoutSeconds $TimeoutSeconds `
        -ScriptBlock $probe -ArgumentList @($requests, (Join-Path $PSScriptRoot 'IntegrationPreflight.psm1'), $TimeoutSeconds)
}

Export-ModuleMember -Function @('Assert-SqlIntegrationConfiguration', 'Invoke-SqlIntegrationPreflightCheck', 'Invoke-SqlIntegrationAccountPreflight', 'Invoke-SqlIntegrationSqlPreflight')
