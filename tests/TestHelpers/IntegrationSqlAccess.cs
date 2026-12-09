using System;
using System.Data.SqlClient;
using System.Runtime.InteropServices;
using System.Security;
using System.Security.Principal;
using Microsoft.Win32.SafeHandles;

public static class SqlServerDscIntegrationAccess
{
    [DllImport("advapi32.dll", CharSet = CharSet.Unicode, SetLastError = true, ExactSpelling = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool LogonUserW(string user, string domain, IntPtr password,
        int logonType, int provider, out SafeAccessTokenHandle token);

    public static string BuildConnectionString(string server, string instance, int timeout)
    {
        if (String.IsNullOrWhiteSpace(server) || String.IsNullOrWhiteSpace(instance))
        {
            throw new ArgumentException("SQL access check requires a server and instance.");
        }
        if (timeout < 1 || timeout > 5)
        {
            throw new ArgumentOutOfRangeException("timeout");
        }

        var builder = new SqlConnectionStringBuilder();
        builder.DataSource = String.Equals(instance, "MSSQLSERVER", StringComparison.OrdinalIgnoreCase)
            ? server : server + "\\" + instance;
        builder.InitialCatalog = "master";
        builder.IntegratedSecurity = true;
        builder.Pooling = false;
        builder.ConnectTimeout = timeout;
        builder.ConnectRetryCount = 0;
        builder.ApplicationName = "SqlServerDsc integration preflight";
        return builder.ConnectionString;
    }

    public static void AssertPermissionResult(object result)
    {
        if (!(result is int) || (int)result != 1)
        {
            throw new InvalidOperationException("Required SQL administrative access was not established.");
        }
    }

    public static void AssertCurrentSqlAccess(string server, string instance, int timeout, bool requireSysAdmin)
    {
        using (var connection = new SqlConnection(BuildConnectionString(server, instance, timeout)))
        {
            connection.Open();
            using (var command = connection.CreateCommand())
            {
                command.CommandTimeout = timeout;
                command.CommandText = requireSysAdmin
                    ? "SELECT IS_SRVROLEMEMBER(N'sysadmin');" : "SELECT CAST(1 AS int);";
                AssertPermissionResult(command.ExecuteScalar());
            }
        }
    }

    public static void AssertSqlAccess(string account, SecureString password, string server,
        string instance, int timeout, bool requireSysAdmin)
    {
        if (String.IsNullOrWhiteSpace(account) || password == null)
        {
            throw new ArgumentException("SQL access check requires Windows credentials.");
        }

        string user = account;
        string domain = ".";
        int separator = account.IndexOf('\\');
        if (separator >= 0)
        {
            domain = account.Substring(0, separator);
            user = account.Substring(separator + 1);
        }
        else if (account.IndexOf('@') >= 0)
        {
            domain = null;
        }

        IntPtr buffer = IntPtr.Zero;
        SafeAccessTokenHandle token = null;
        try
        {
            buffer = Marshal.SecureStringToGlobalAllocUnicode(password);
            if (!LogonUserW(user, domain, buffer, 2, 0, out token))
            {
                throw new InvalidOperationException("Windows account authentication or required logon rights were rejected.");
            }

            WindowsIdentity.RunImpersonated(token, delegate
            {
                using (var expected = new WindowsIdentity(token.DangerousGetHandle()))
                using (var current = WindowsIdentity.GetCurrent())
                {
                    if (current.User == null || expected.User == null || !expected.User.Equals(current.User))
                    {
                        throw new InvalidOperationException("The required Windows execution identity was not established.");
                    }
                }
                AssertCurrentSqlAccess(server, instance, timeout, requireSysAdmin);
            });
        }
        finally
        {
            if (token != null)
            {
                token.Dispose();
            }
            if (buffer != IntPtr.Zero)
            {
                Marshal.ZeroFreeGlobalAllocUnicode(buffer);
            }
        }
    }
}
