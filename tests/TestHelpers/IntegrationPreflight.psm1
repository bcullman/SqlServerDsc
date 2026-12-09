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

        [System.Management.Automation.SwitchParameter] $SkipDatabaseEngineInstance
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
        $requiredProperties += 'DatabaseEngineDefaultInstanceName', 'DatabaseEngineNamedInstanceName'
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

        if (-not $SkipDatabaseEngineInstance -and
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

        # Leave time for process cleanup within the checkpoint's 30-second budget.
        [ValidateRange(1, 25)]
        [System.Int32] $TimeoutSeconds = 25
    )

    $timer = [System.Diagnostics.Stopwatch]::StartNew()
    $job = $null

    try
    {
        # A separate process lets the caller stop a blocked Windows/SQL API call.
        $job = Start-Job -ScriptBlock $ScriptBlock -ArgumentList $ArgumentList -ErrorAction 'Stop'
        $remainingSeconds = $TimeoutSeconds - $timer.Elapsed.TotalSeconds

        if ($remainingSeconds -le 0)
        {
            throw [System.TimeoutException]::new(('Prerequisite ''{0}'' timed out.' -f $Name))
        }

        $null = Wait-Job -Job $job -Timeout ([System.Int32] [System.Math]::Ceiling($remainingSeconds)) -ErrorAction 'Stop'

        if ($job.State -in @('Running', 'NotStarted', 'Blocked') -or $timer.Elapsed.TotalSeconds -gt $TimeoutSeconds)
        {
            throw [System.TimeoutException]::new(('Prerequisite ''{0}'' timed out.' -f $Name))
        }

        if ($job.State -ne 'Completed' -or @($job.ChildJobs | Where-Object -FilterScript { $_.Error.Count -gt 0 }).Count -gt 0)
        {
            throw [System.InvalidOperationException]::new(('Prerequisite ''{0}'' failed.' -f $Name))
        }

        Receive-Job -Job $job -ErrorAction 'Stop' -WarningAction 'SilentlyContinue' `
            -InformationAction 'SilentlyContinue' -Verbose:$false -Debug:$false
    }
    catch [System.TimeoutException]
    {
        throw [System.TimeoutException]::new(('Prerequisite ''{0}'' timed out.' -f $Name))
    }
    catch
    {
        # Remote exceptions and streams can echo secrets. Do not propagate them.
        throw [System.InvalidOperationException]::new(('Prerequisite ''{0}'' failed.' -f $Name))
    }
    finally
    {
        if ($null -ne $job)
        {
            $job | Stop-Job -ErrorAction 'SilentlyContinue'
            $job | Remove-Job -Force -ErrorAction 'SilentlyContinue'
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

        [ValidateRange(1, 25)]
        [System.Int32] $TimeoutSeconds = 25
    )

    Assert-SqlIntegrationConfiguration -ConfigurationData $ConfigurationData -SkipDatabaseEngineInstance:$SkipDatabaseEngineInstance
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
                    throw 'Windows account authentication or required logon rights were rejected.'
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

Export-ModuleMember -Function @('Assert-SqlIntegrationConfiguration', 'Invoke-SqlIntegrationPreflightCheck', 'Invoke-SqlIntegrationAccountPreflight')
