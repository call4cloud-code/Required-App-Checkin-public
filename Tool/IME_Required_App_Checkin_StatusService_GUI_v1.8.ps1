<#
IME Required App Check-in StatusService GUI Tool v1.8

Purpose
  Mimic the IME part of Company Portal Settings > Sync without restarting IME.

Primary path
  net.pipe://localhost/IntuneManagementExtension/StatusService/
  IStatusService.CheckInAsync(Guid)              required plus available apps
  IStatusService.AvailableAppCheckInAsync(Guid)  available apps only

This version is intentionally boring:
  No hidden child PowerShell process
  No log watcher
  Uses GetCurrentCheckInIdAsync and SyncComplete callback for validation
  No Company Portal AppService bridge
  Startup crash handling writes a log and shows a dialog
#>

[CmdletBinding()]
param(
    [ValidateSet('Gui','FullCheckIn','AvailableAppsCheckIn','CheckVersion','ServiceCommandAppSync','ServiceCommandComplianceSync')]
    [string]$Action = 'Gui',

    [int]$WaitSeconds = 60,

    [string]$StatusServiceLibraryPath,

    [switch]$NoGui
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

$script:ToolVersion = '1.8'
$script:ToolName = 'IME Required App Check-in'
$script:LogRoot = Join-Path $env:LOCALAPPDATA 'IMERequiredAppCheckinStatusServiceTool\Logs'
$script:LogFile = $null
$script:GuiLogTextBox = $null
$script:ImeAssemblyResolveRegistered = $false
$script:ImeAssemblyResolveFolder = $null
$script:LastActionResult = 'Not run yet'
$script:LastActionLevel = 'INFO'
$script:LastSessionId = $null

function Initialize-ToolLog {
    if (-not (Test-Path $script:LogRoot)) {
        New-Item -Path $script:LogRoot -ItemType Directory -Force | Out-Null
    }
    if (-not $script:LogFile) {
        $script:LogFile = Join-Path $script:LogRoot ('IMERequiredAppCheckinStatusServiceTool_{0}.log' -f (Get-Date -Format 'yyyyMMdd_HHmmss'))
    }
}

function Write-Log {
    param(
        [string]$Message,
        [ValidateSet('INFO','OK','WARN','ERROR','DEBUG')]
        [string]$Level = 'INFO'
    )

    Initialize-ToolLog
    $line = '{0} {1,-5} {2}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss.fff'), $Level, $Message

    try { Write-Host $line } catch { }
    try { Add-Content -Path $script:LogFile -Value $line -Encoding UTF8 } catch { }

    if ($script:GuiLogTextBox) {
        try {
            $append = {
                param($text)
                $script:GuiLogTextBox.AppendText($text + [Environment]::NewLine)
                $script:GuiLogTextBox.SelectionStart = $script:GuiLogTextBox.Text.Length
                $script:GuiLogTextBox.ScrollToCaret()
            }
            if ($script:GuiLogTextBox.InvokeRequired) {
                [void]$script:GuiLogTextBox.BeginInvoke($append, @($line))
            } else {
                & $append $line
                [System.Windows.Forms.Application]::DoEvents()
            }
        } catch { }
    }
}

function Show-CrashDialog {
    param([string]$Text)
    try {
        Add-Type -AssemblyName System.Windows.Forms -ErrorAction SilentlyContinue
        [System.Windows.Forms.MessageBox]::Show($Text, 'IME Required App Check-in crashed', 'OK', 'Error') | Out-Null
    } catch {
        try { Write-Host $Text } catch { }
    }
}

function Test-IsWindowsPowerShell {
    return ($PSVersionTable.PSEdition -eq 'Desktop')
}

function Test-IsAdmin {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object Security.Principal.WindowsPrincipal($identity)
    return $principal.IsInRole([Security.Principal.WindowsBuiltinRole]::Administrator)
}

function Start-UnelevatedSelf {
    if (-not $PSCommandPath) {
        throw 'Cannot relaunch because PSCommandPath is empty.'
    }

    $psExe = Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $argLine = '-NoProfile -STA -ExecutionPolicy Bypass -File "{0}"' -f $PSCommandPath

    Write-Log "Launching unelevated through Explorer: $psExe $argLine" 'INFO'

    # Launching via Explorer is the most reliable simple way to escape an elevated token.
    Start-Process -FilePath (Join-Path $env:WINDIR 'explorer.exe') -ArgumentList ('"{0}" {1}' -f $psExe, $argLine)
}

function Get-IMEInstallCandidates {
    $roots = @()
    if ($env:ProgramFiles) {
        $roots += (Join-Path $env:ProgramFiles 'Microsoft Intune Management Extension')
    }
    $programFilesX86 = [Environment]::GetEnvironmentVariable('ProgramFiles(x86)')
    if ($programFilesX86) {
        $roots += (Join-Path $programFilesX86 'Microsoft Intune Management Extension')
    }
    $roots | Where-Object { $_ -and (Test-Path $_) } | Select-Object -Unique
}

function Resolve-StatusServiceLibrary {
    param([string]$ExplicitPath)

    if ($ExplicitPath -and $ExplicitPath.Trim()) {
        if (Test-Path $ExplicitPath) {
            return (Resolve-Path $ExplicitPath).Path
        }
        throw "StatusServiceLibraryPath was provided but does not exist: $ExplicitPath"
    }

    $fileName = 'Microsoft.Management.Clients.IntuneManagementExtension.StatusServiceLibrary.dll'
    $candidates = New-Object System.Collections.Generic.List[string]

    foreach ($root in Get-IMEInstallCandidates) {
        foreach ($sub in @('', 'Content')) {
            $folder = $root
            if ($sub) { $folder = Join-Path $root $sub }
            $candidate = Join-Path $folder $fileName
            if (Test-Path $candidate) { [void]$candidates.Add($candidate) }
        }

        Get-ChildItem -Path $root -Filter $fileName -Recurse -ErrorAction SilentlyContinue | ForEach-Object {
            [void]$candidates.Add($_.FullName)
        }
    }

    $selected = $candidates | Select-Object -Unique | Sort-Object | Select-Object -First 1
    if (-not $selected) {
        throw "Could not find $fileName. Use Browse or -StatusServiceLibraryPath to point to the IME DLL."
    }

    return $selected
}

function Get-IMEServiceInfo {
    try {
        $svc = Get-Service -Name 'IntuneManagementExtension' -ErrorAction Stop
        $exePath = $null
        try {
            $svcWmi = Get-CimInstance -ClassName Win32_Service -Filter "Name='IntuneManagementExtension'" -ErrorAction Stop
            $exePath = $svcWmi.PathName
        } catch { }

        [pscustomobject]@{
            Found = $true
            Status = $svc.Status
            Path = $exePath
        }
    }
    catch {
        [pscustomobject]@{
            Found = $false
            Status = $null
            Path = $null
        }
    }
}

function Invoke-IMEServiceCustomCommand {
    param(
        [ValidateSet('AppSync','ComplianceSync')]
        [string]$Command
    )

    $commandCode = switch ($Command) {
        'AppSync'        { 200 }
        'ComplianceSync' { 220 }
    }

    Write-Log "Sending IntuneManagementExtension service custom command $commandCode for $Command."

    Add-Type -AssemblyName System.ServiceProcess
    $svc = New-Object System.ServiceProcess.ServiceController('IntuneManagementExtension')

    if ($svc.Status -ne [System.ServiceProcess.ServiceControllerStatus]::Running) {
        throw "IntuneManagementExtension service is not running. Current status: $($svc.Status)"
    }

    $svc.ExecuteCommand($commandCode)
    Write-Log "Service custom command $commandCode sent." 'OK'
}

function Initialize-IMEStatusServiceAssemblies {
    param([string]$StatusDll)

    $folder = Split-Path -Parent $StatusDll
    Write-Log "Preparing IME assembly resolver for: $folder" 'DEBUG'

    if (-not $script:ImeAssemblyResolveRegistered) {
        $script:ImeAssemblyResolveRegistered = $true
        $script:ImeAssemblyResolveFolder = $folder

        [System.AppDomain]::CurrentDomain.add_AssemblyResolve({
            param($sender, $args)

            try {
                $assemblyName = New-Object System.Reflection.AssemblyName($args.Name)
                $candidate = Join-Path $script:ImeAssemblyResolveFolder ($assemblyName.Name + '.dll')
                if (Test-Path $candidate) {
                    return [System.Reflection.Assembly]::LoadFrom($candidate)
                }
            }
            catch {
            }

            return $null
        })

        Write-Log 'Registered IME assembly resolver.' 'DEBUG'
    }

    try {
        [void][System.Reflection.Assembly]::LoadFrom($StatusDll)
        Write-Log "Loaded StatusService assembly: $StatusDll" 'DEBUG'
    }
    catch {
        Write-Log "Could not load StatusService assembly $StatusDll : $($_.Exception.Message)" 'WARN'
    }
}

function Get-ExceptionTreeText {
    param([System.Exception]$Exception)

    $lines = New-Object System.Collections.Generic.List[string]
    $current = $Exception
    $index = 0
    while ($current) {
        [void]$lines.Add("Exception[$index] $($current.GetType().FullName): $($current.Message)")

        $rtl = $current -as [System.Reflection.ReflectionTypeLoadException]
        if ($rtl -and $rtl.LoaderExceptions) {
            $loaderIndex = 0
            foreach ($loader in $rtl.LoaderExceptions) {
                if ($loader) {
                    [void]$lines.Add("  LoaderException[$loaderIndex] $($loader.GetType().FullName): $($loader.Message)")
                    if ($loader -is [System.IO.FileNotFoundException]) {
                        [void]$lines.Add("    FileName: $($loader.FileName)")
                    }
                }
                $loaderIndex++
            }
        }

        $current = $current.InnerException
        $index++
    }

    return ($lines -join [Environment]::NewLine)
}

function Add-IMEStatusServiceClientType {
    param([string]$StatusDll)

    if ('ImeStatusServiceInvokerV18' -as [type]) {
        return
    }

    Initialize-IMEStatusServiceAssemblies -StatusDll $StatusDll

    $source = @'
using System;
using System.Collections.Generic;
using System.ServiceModel;
using System.Threading;
using System.Security.Principal;
using Microsoft.Management.Clients.IntuneManagementExtension.StatusServiceLibrary;

[CallbackBehavior(UseSynchronizationContext = false, ConcurrencyMode = ConcurrencyMode.Multiple)]
public sealed class ImeStatusServiceCallbackV18 : IStatusServiceCallback
{
    public static readonly List<string> Lines = new List<string>();
    public static ManualResetEventSlim SyncCompleted = new ManualResetEventSlim(false);
    public static bool? LastSuccess = null;
    public static string LastErrorCode = "<none>";

    private static void AddLine(string line)
    {
        lock (Lines)
        {
            Lines.Add(line);
        }
    }

    public void SyncComplete(SyncResult result)
    {
        if (result == null)
        {
            AddLine("Callback SyncComplete: result was null");
            LastSuccess = false;
            LastErrorCode = "NullResult";
            SyncCompleted.Set();
            return;
        }

        LastSuccess = result.Success;
        LastErrorCode = result.ErrorCode.ToString();
        AddLine("Callback SyncComplete: SessionId=" + result.SessionId + ", Success=" + result.Success + ", ErrorCode=" + result.ErrorCode);
        if (result.Success)
        {
            AddLine("Validation=CallbackCompletedSuccess");
        }
        else
        {
            AddLine("Validation=CallbackCompletedWithError:" + result.ErrorCode);
        }
        SyncCompleted.Set();
    }

    public void AppStatusUpdate(AppInstallStatusReport report)
    {
        if (report == null)
        {
            AddLine("Callback AppStatusUpdate: report was null");
            return;
        }

        AddLine("Callback AppStatusUpdate: AppId=" + report.AppId + ", Required=" + report.Required + ", Status=" + report.Status + ", Status2=" + report.Status2 + ", ErrorCode=" + report.ErrorCode);
    }

    public void DownloadProgressUpdate(DownloadProgressReport report)
    {
        if (report == null)
        {
            AddLine("Callback DownloadProgressUpdate: report was null");
            return;
        }

        AddLine("Callback DownloadProgressUpdate: AppId=" + report.AppId + ", BytesDownloaded=" + report.BytesDownloaded + ", TotalSizeInBytes=" + report.TotalSizeInBytes);
    }
}

public static class ImeStatusServiceInvokerV18
{
    public static string Invoke(string action, int waitSeconds)
    {
        lock (ImeStatusServiceCallbackV18.Lines)
        {
            ImeStatusServiceCallbackV18.Lines.Clear();
        }
        ImeStatusServiceCallbackV18.SyncCompleted.Reset();
        ImeStatusServiceCallbackV18.LastSuccess = null;
        ImeStatusServiceCallbackV18.LastErrorCode = "<none>";

        Guid sessionId = Guid.NewGuid();
        ImeStatusServiceCallbackV18.Lines.Add("SessionId=" + sessionId);

        WindowsIdentity currentIdentity = WindowsIdentity.GetCurrent();
        ImeStatusServiceCallbackV18.Lines.Add("ClientIdentity Name=" + currentIdentity.Name);
        ImeStatusServiceCallbackV18.Lines.Add("ClientIdentity User=" + (currentIdentity.User == null ? "<null>" : currentIdentity.User.Value));
        ImeStatusServiceCallbackV18.Lines.Add("ClientIdentity Owner=" + (currentIdentity.Owner == null ? "<null>" : currentIdentity.Owner.Value));
        ImeStatusServiceCallbackV18.Lines.Add("ClientIdentity IsAuthenticated=" + currentIdentity.IsAuthenticated + ", ImpersonationLevel=" + currentIdentity.ImpersonationLevel);

        NetNamedPipeBinding binding = new NetNamedPipeBinding(NetNamedPipeSecurityMode.Transport);
        binding.OpenTimeout = TimeSpan.FromSeconds(10);
        binding.SendTimeout = TimeSpan.FromSeconds(30);
        binding.ReceiveTimeout = TimeSpan.FromMinutes(3);
        binding.CloseTimeout = TimeSpan.FromSeconds(10);
        binding.MaxReceivedMessageSize = 10485760;

        InstanceContext callbackContext = new InstanceContext(new ImeStatusServiceCallbackV18());
        DuplexChannelFactory<IStatusService> factory = null;
        IStatusService channel = null;
        ICommunicationObject communicationObject = null;

        try
        {
            factory = new DuplexChannelFactory<IStatusService>(callbackContext, binding, new EndpointAddress(StatusServiceConstants.ServiceAddress));
            factory.Credentials.Windows.AllowedImpersonationLevel = TokenImpersonationLevel.Impersonation;
            ImeStatusServiceCallbackV18.Lines.Add("AllowedImpersonationLevel=" + factory.Credentials.Windows.AllowedImpersonationLevel);
            channel = factory.CreateChannel();
            communicationObject = (ICommunicationObject)channel;

            communicationObject.Open();
            ImeStatusServiceCallbackV18.Lines.Add("Opened StatusService channel: " + StatusServiceConstants.ServiceAddress);

            uint version = channel.GetVersionAsync().GetAwaiter().GetResult();
            ImeStatusServiceCallbackV18.Lines.Add("StatusService version=" + version);

            Guid currentBefore = SafeGetCurrentCheckInId(channel, "before request");

            if (String.Equals(action, "CheckVersion", StringComparison.OrdinalIgnoreCase))
            {
                ImeStatusServiceCallbackV18.Lines.Add("Validation=StatusServiceReachable");
                SafeClose(communicationObject, factory);
                return JoinLines();
            }

            if (String.Equals(action, "FullCheckIn", StringComparison.OrdinalIgnoreCase))
            {
                ImeStatusServiceCallbackV18.Lines.Add("Calling CheckInAsync for required plus available apps.");
                channel.CheckInAsync(sessionId).GetAwaiter().GetResult();
            }
            else if (String.Equals(action, "AvailableAppsCheckIn", StringComparison.OrdinalIgnoreCase))
            {
                ImeStatusServiceCallbackV18.Lines.Add("Calling AvailableAppCheckInAsync for available apps only.");
                channel.AvailableAppCheckInAsync(sessionId).GetAwaiter().GetResult();
            }
            else
            {
                throw new ArgumentException("Unsupported action: " + action);
            }

            ImeStatusServiceCallbackV18.Lines.Add("StatusService request accepted.");
            ImeStatusServiceCallbackV18.Lines.Add("Validation=RequestAccepted");

            Guid currentAfter = SafeGetCurrentCheckInId(channel, "after request");
            if (currentAfter.Equals(sessionId))
            {
                ImeStatusServiceCallbackV18.Lines.Add("Validation=RunningConfirmedByCurrentCheckInId");
            }
            else if (currentAfter.Equals(Guid.Empty))
            {
                ImeStatusServiceCallbackV18.Lines.Add("Validation=CurrentCheckInIdEmptyAfterAccept");
            }
            else
            {
                ImeStatusServiceCallbackV18.Lines.Add("Validation=DifferentCurrentCheckInId:" + currentAfter);
            }

            if (waitSeconds > 0)
            {
                bool completed = false;
                DateTime deadline = DateTime.UtcNow.AddSeconds(waitSeconds);
                Guid lastSeen = currentAfter;
                bool sawOurSession = currentAfter.Equals(sessionId);

                while (DateTime.UtcNow < deadline)
                {
                    if (ImeStatusServiceCallbackV18.SyncCompleted.Wait(TimeSpan.FromSeconds(1)))
                    {
                        completed = true;
                        break;
                    }

                    Guid currentDuringWait = SafeGetCurrentCheckInId(channel, null);
                    if (!currentDuringWait.Equals(lastSeen))
                    {
                        ImeStatusServiceCallbackV18.Lines.Add("CurrentCheckInId during wait=" + FormatGuid(currentDuringWait));
                        lastSeen = currentDuringWait;
                    }

                    if (currentDuringWait.Equals(sessionId))
                    {
                        sawOurSession = true;
                    }
                    else if (sawOurSession && currentDuringWait.Equals(Guid.Empty))
                    {
                        ImeStatusServiceCallbackV18.Lines.Add("CurrentCheckInId cleared after matching our session.");
                        completed = true;
                        break;
                    }
                }

                ImeStatusServiceCallbackV18.Lines.Add("WaitForSyncComplete=" + completed);
                Guid currentFinal = SafeGetCurrentCheckInId(channel, "final");

                if (completed)
                {
                    if (ImeStatusServiceCallbackV18.LastSuccess == true)
                    {
                        ImeStatusServiceCallbackV18.Lines.Add("Validation=CompletedAndSuccessful");
                    }
                    else if (ImeStatusServiceCallbackV18.LastSuccess == false)
                    {
                        ImeStatusServiceCallbackV18.Lines.Add("Validation=CompletedButFailed:" + ImeStatusServiceCallbackV18.LastErrorCode);
                    }
                    else if (sawOurSession && currentFinal.Equals(Guid.Empty))
                    {
                        ImeStatusServiceCallbackV18.Lines.Add("Validation=CompletedByCurrentCheckInIdCleared");
                    }
                    else
                    {
                        ImeStatusServiceCallbackV18.Lines.Add("Validation=CompletedObservableButNoCallbackResult");
                    }
                }
                else
                {
                    ImeStatusServiceCallbackV18.Lines.Add("Validation=AcceptedButNotCompletedWithinWaitWindow");
                }
            }
            else
            {
                ImeStatusServiceCallbackV18.Lines.Add("WaitForSyncComplete=skipped");
                ImeStatusServiceCallbackV18.Lines.Add("Validation=AcceptedOnlyNoWait");
            }

            SafeClose(communicationObject, factory);
            return JoinLines();
        }
        catch (Exception ex)
        {
            ImeStatusServiceCallbackV18.Lines.Add("Exception=" + ex.GetType().FullName + ": " + ex.Message);
            try { if (communicationObject != null) communicationObject.Abort(); } catch { }
            try { if (factory != null) factory.Abort(); } catch { }
            return JoinLines();
        }
    }

    private static Guid SafeGetCurrentCheckInId(IStatusService channel, string label)
    {
        try
        {
            Guid current = channel.GetCurrentCheckInIdAsync().GetAwaiter().GetResult();
            if (label != null)
            {
                ImeStatusServiceCallbackV18.Lines.Add("CurrentCheckInId " + label + "=" + FormatGuid(current));
            }
            return current;
        }
        catch (Exception ex)
        {
            if (label != null)
            {
                ImeStatusServiceCallbackV18.Lines.Add("CurrentCheckInId " + label + " query failed: " + ex.GetType().FullName + ": " + ex.Message);
            }
            return Guid.Empty;
        }
    }

    private static string FormatGuid(Guid value)
    {
        if (value.Equals(Guid.Empty)) return "<empty>";
        return value.ToString();
    }

    private static void SafeClose(ICommunicationObject communicationObject, DuplexChannelFactory<IStatusService> factory)
    {
        try
        {
            if (communicationObject != null && communicationObject.State == CommunicationState.Opened)
            {
                communicationObject.Close();
            }
        }
        catch
        {
            try { if (communicationObject != null) communicationObject.Abort(); } catch { }
        }

        try
        {
            if (factory != null && factory.State == CommunicationState.Opened)
            {
                factory.Close();
            }
        }
        catch
        {
            try { if (factory != null) factory.Abort(); } catch { }
        }
    }

    private static string JoinLines()
    {
        lock (ImeStatusServiceCallbackV18.Lines)
        {
            return String.Join(Environment.NewLine, ImeStatusServiceCallbackV18.Lines.ToArray());
        }
    }
}
'@

    $refs = @(
        'System.dll',
        'System.Core.dll',
        'System.ServiceModel.dll',
        'System.Runtime.Serialization.dll',
        $StatusDll
    )

    Write-Log "Compiling StatusService client helper against: $StatusDll" 'DEBUG'
    try {
        Add-Type -ReferencedAssemblies $refs -TypeDefinition $source -Language CSharp
        Write-Log 'StatusService client helper compiled.' 'OK'
    }
    catch {
        $detail = Get-ExceptionTreeText -Exception $_.Exception
        Write-Log "StatusService helper compile failed:$([Environment]::NewLine)$detail" 'ERROR'
        throw
    }
}

function Invoke-IMEStatusServiceAction {
    param(
        [string]$StatusDll,
        [ValidateSet('FullCheckIn','AvailableAppsCheckIn','CheckVersion')]
        [string]$Action,
        [int]$WaitSeconds
    )

    Add-IMEStatusServiceClientType -StatusDll $StatusDll

    Write-Log 'Opening IME StatusService named pipe.'
    $result = [ImeStatusServiceInvokerV18]::Invoke($Action, $WaitSeconds)

    $script:LastActionResult = 'Unknown'
    $script:LastActionLevel = 'INFO'
    $script:LastSessionId = $null

    foreach ($line in ($result -split [Environment]::NewLine)) {
        if ($line) {
            if ($line -like 'SessionId=*') {
                $script:LastSessionId = ($line -replace '^SessionId=','')
                Write-Log $line 'INFO'
            }
            elseif ($line -like 'Validation=CompletedAndSuccessful*' -or $line -like 'Validation=CallbackCompletedSuccess*') {
                $script:LastActionResult = 'Completed successfully'
                $script:LastActionLevel = 'OK'
                Write-Log $line 'OK'
            }
            elseif ($line -like 'Validation=CompletedByCurrentCheckInIdCleared*') {
                $script:LastActionResult = 'Completed. Current check-in cleared'
                $script:LastActionLevel = 'OK'
                Write-Log $line 'OK'
            }
            elseif ($line -like 'Validation=RunningConfirmedByCurrentCheckInId*') {
                if ($script:LastActionResult -notlike 'Completed*') {
                    $script:LastActionResult = 'Running. Current check-in ID matches this session'
                    $script:LastActionLevel = 'OK'
                }
                Write-Log $line 'OK'
            }
            elseif ($line -like 'Validation=RequestAccepted*') {
                if ($script:LastActionResult -eq 'Unknown') {
                    $script:LastActionResult = 'Accepted by IME'
                    $script:LastActionLevel = 'OK'
                }
                Write-Log $line 'OK'
            }
            elseif ($line -like 'Validation=AcceptedButNotCompletedWithinWaitWindow*') {
                $script:LastActionResult = 'Accepted, still running or no completion callback within wait window'
                $script:LastActionLevel = 'WARN'
                Write-Log $line 'WARN'
            }
            elseif ($line -like 'Validation=AcceptedOnlyNoWait*') {
                $script:LastActionResult = 'Accepted. Completion was not monitored'
                $script:LastActionLevel = 'OK'
                Write-Log $line 'OK'
            }
            elseif ($line -like 'Validation=CompletedButFailed*' -or $line -like 'Validation=CallbackCompletedWithError*' -or $line -like 'Exception=*') {
                $script:LastActionResult = 'Failed or completed with error'
                $script:LastActionLevel = 'ERROR'
                Write-Log $line 'ERROR'
            }
            elseif ($line -like 'Validation=StatusServiceReachable*') {
                $script:LastActionResult = 'StatusService reachable'
                $script:LastActionLevel = 'OK'
                Write-Log $line 'OK'
            }
            elseif ($line -like 'WaitForSyncComplete=False*') {
                Write-Log $line 'WARN'
            }
            elseif ($line -like 'CurrentCheckInId*' -or $line -like 'Validation=*') {
                Write-Log $line 'DEBUG'
            }
            elseif ($line -like 'Callback SyncComplete:*Success=True*') {
                $script:LastActionResult = 'Completed successfully'
                $script:LastActionLevel = 'OK'
                Write-Log $line 'OK'
            }
            else {
                Write-Log $line 'INFO'
            }
        }
    }
}

function Invoke-ToolAction {
    param(
        [ValidateSet('FullCheckIn','AvailableAppsCheckIn','CheckVersion','ServiceCommandAppSync','ServiceCommandComplianceSync')]
        [string]$RequestedAction,
        [int]$RequestedWaitSeconds,
        [string]$RequestedStatusServiceLibraryPath
    )

    Write-Log "IME Required App Check-in StatusService Tool v$script:ToolVersion started. Action: $RequestedAction"
    Write-Log "Log file: $script:LogFile" 'DEBUG'
    Write-Log "Process is 64-bit: $([Environment]::Is64BitProcess)" 'DEBUG'

    if ([Environment]::Is64BitProcess) {
        Write-Log 'Running in 64-bit PowerShell. For this IME StatusService test, 32-bit Windows PowerShell is preferred because IME is installed under Program Files (x86).' 'WARN'
    }

    if (-not (Test-IsWindowsPowerShell)) {
        Write-Log 'Windows PowerShell 5.1 is recommended. PowerShell 7 can fail with older WCF and .NET Framework assemblies.' 'WARN'
    }

    $isAdmin = Test-IsAdmin
    Write-Log "Running elevated: $isAdmin" 'DEBUG'

    if ($isAdmin -and $RequestedAction -in @('FullCheckIn','AvailableAppsCheckIn','CheckVersion')) {
        Write-Log 'The IME StatusService maps the caller to the active Intune user. Company Portal runs unelevated, so run this StatusService action unelevated as the logged-in Intune user.' 'WARN'
        throw 'Run this action unelevated. Elevated admin tokens can open the named pipe, but IME can fail to map the caller to UserId.'
    }

    $ime = Get-IMEServiceInfo
    if (-not $ime.Found) {
        throw 'IntuneManagementExtension service was not found.'
    }
    Write-Log "IntuneManagementExtension service status: $($ime.Status)" 'OK'
    if ($ime.Path) { Write-Log "IntuneManagementExtension service path: $($ime.Path)" 'DEBUG' }

    switch ($RequestedAction) {
        'ServiceCommandAppSync' {
            Invoke-IMEServiceCustomCommand -Command AppSync
            break
        }
        'ServiceCommandComplianceSync' {
            Invoke-IMEServiceCustomCommand -Command ComplianceSync
            break
        }
        default {
            $statusDll = Resolve-StatusServiceLibrary -ExplicitPath $RequestedStatusServiceLibraryPath
            Write-Log "Using StatusService library: $statusDll" 'OK'
            Invoke-IMEStatusServiceAction -StatusDll $statusDll -Action $RequestedAction -WaitSeconds $RequestedWaitSeconds
            break
        }
    }

    Write-Log 'Done.' 'OK'
}

function Show-IMEStatusServiceGui {
    Add-Type -AssemblyName System.Windows.Forms
    Add-Type -AssemblyName System.Drawing

    [System.Windows.Forms.Application]::EnableVisualStyles()

    $form = New-Object System.Windows.Forms.Form
    $form.Text = "IME Required App Check-in v$script:ToolVersion"
    $form.Size = New-Object System.Drawing.Size(980, 690)
    $form.MinimumSize = New-Object System.Drawing.Size(900, 620)
    $form.StartPosition = 'CenterScreen'
    $form.Font = New-Object System.Drawing.Font('Segoe UI', 9)

    $header = New-Object System.Windows.Forms.Panel
    $header.Dock = 'Top'
    $header.Height = 84
    $header.BackColor = [System.Drawing.Color]::FromArgb(0, 120, 212)
    $form.Controls.Add($header)

    $title = New-Object System.Windows.Forms.Label
    $title.Text = 'IME Required App Check-in'
    $title.ForeColor = [System.Drawing.Color]::White
    $title.Font = New-Object System.Drawing.Font('Segoe UI Semibold', 18)
    $title.AutoSize = $true
    $title.Location = New-Object System.Drawing.Point(22, 12)
    $header.Controls.Add($title)

    $subtitle = New-Object System.Windows.Forms.Label
    $subtitle.Text = 'Mimics the IME part of Company Portal Settings Sync through the IME StatusService named pipe.'
    $subtitle.ForeColor = [System.Drawing.Color]::White
    $subtitle.Font = New-Object System.Drawing.Font('Segoe UI', 10)
    $subtitle.AutoSize = $true
    $subtitle.Location = New-Object System.Drawing.Point(25, 50)
    $header.Controls.Add($subtitle)

    $main = New-Object System.Windows.Forms.TableLayoutPanel
    $main.Dock = 'Fill'
    $main.ColumnCount = 2
    $main.RowCount = 1
    $main.Padding = New-Object System.Windows.Forms.Padding(14)
    [void]$main.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Absolute, 310)))
    [void]$main.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 100)))
    $form.Controls.Add($main)
    $main.BringToFront()

    $left = New-Object System.Windows.Forms.Panel
    $left.Dock = 'Fill'
    $main.Controls.Add($left, 0, 0)

    $right = New-Object System.Windows.Forms.Panel
    $right.Dock = 'Fill'
    $main.Controls.Add($right, 1, 0)

    $statusBox = New-Object System.Windows.Forms.GroupBox
    $statusBox.Text = 'Status'
    $statusBox.Location = New-Object System.Drawing.Point(0, 0)
    $statusBox.Size = New-Object System.Drawing.Size(300, 184)
    $left.Controls.Add($statusBox)

    $lblService = New-Object System.Windows.Forms.Label
    $lblService.AutoSize = $false
    $lblService.Text = 'IME service: checking...'
    $lblService.Location = New-Object System.Drawing.Point(14, 28)
    $lblService.Size = New-Object System.Drawing.Size(270, 22)
    $statusBox.Controls.Add($lblService)

    $lblPowerShell = New-Object System.Windows.Forms.Label
    $lblPowerShell.AutoSize = $false
    $lblPowerShell.Text = 'PowerShell: checking...'
    $lblPowerShell.Location = New-Object System.Drawing.Point(14, 56)
    $lblPowerShell.Size = New-Object System.Drawing.Size(270, 22)
    $statusBox.Controls.Add($lblPowerShell)

    $lblAdmin = New-Object System.Windows.Forms.Label
    $lblAdmin.AutoSize = $false
    $lblAdmin.Text = 'Elevated: checking...'
    $lblAdmin.Location = New-Object System.Drawing.Point(14, 84)
    $lblAdmin.Size = New-Object System.Drawing.Size(270, 22)
    $statusBox.Controls.Add($lblAdmin)

    $lblDll = New-Object System.Windows.Forms.Label
    $lblDll.AutoSize = $false
    $lblDll.Text = 'StatusService DLL: checking...'
    $lblDll.Location = New-Object System.Drawing.Point(14, 112)
    $lblDll.Size = New-Object System.Drawing.Size(270, 28)
    $statusBox.Controls.Add($lblDll)

    $lblResult = New-Object System.Windows.Forms.Label
    $lblResult.AutoSize = $false
    $lblResult.Text = 'Last result: not run yet'
    $lblResult.Location = New-Object System.Drawing.Point(14, 146)
    $lblResult.Size = New-Object System.Drawing.Size(270, 28)
    $lblResult.Font = New-Object System.Drawing.Font('Segoe UI Semibold', 9)
    $statusBox.Controls.Add($lblResult)

    $actionsBox = New-Object System.Windows.Forms.GroupBox
    $actionsBox.Text = 'Actions'
    $actionsBox.Location = New-Object System.Drawing.Point(0, 194)
    $actionsBox.Size = New-Object System.Drawing.Size(300, 230)
    $left.Controls.Add($actionsBox)

    $btnFull = New-Object System.Windows.Forms.Button
    $btnFull.Text = 'Full check-in'
    $btnFull.Location = New-Object System.Drawing.Point(14, 28)
    $btnFull.Size = New-Object System.Drawing.Size(270, 34)
    $actionsBox.Controls.Add($btnFull)

    $btnAvailable = New-Object System.Windows.Forms.Button
    $btnAvailable.Text = 'Available apps only'
    $btnAvailable.Location = New-Object System.Drawing.Point(14, 70)
    $btnAvailable.Size = New-Object System.Drawing.Size(270, 32)
    $actionsBox.Controls.Add($btnAvailable)

    $btnVersion = New-Object System.Windows.Forms.Button
    $btnVersion.Text = 'Query StatusService state'
    $btnVersion.Location = New-Object System.Drawing.Point(14, 110)
    $btnVersion.Size = New-Object System.Drawing.Size(270, 32)
    $actionsBox.Controls.Add($btnVersion)

    $btnFallbackApp = New-Object System.Windows.Forms.Button
    $btnFallbackApp.Text = 'Fallback service command 200'
    $btnFallbackApp.Location = New-Object System.Drawing.Point(14, 150)
    $btnFallbackApp.Size = New-Object System.Drawing.Size(270, 32)
    $actionsBox.Controls.Add($btnFallbackApp)

    $btnFallbackCompliance = New-Object System.Windows.Forms.Button
    $btnFallbackCompliance.Text = 'Fallback compliance command 220'
    $btnFallbackCompliance.Location = New-Object System.Drawing.Point(14, 190)
    $btnFallbackCompliance.Size = New-Object System.Drawing.Size(270, 32)
    $actionsBox.Controls.Add($btnFallbackCompliance)

    $optionsBox = New-Object System.Windows.Forms.GroupBox
    $optionsBox.Text = 'Options'
    $optionsBox.Location = New-Object System.Drawing.Point(0, 434)
    $optionsBox.Size = New-Object System.Drawing.Size(300, 185)
    $left.Controls.Add($optionsBox)

    $lblWait = New-Object System.Windows.Forms.Label
    $lblWait.Text = 'Wait for completion seconds'
    $lblWait.AutoSize = $true
    $lblWait.Location = New-Object System.Drawing.Point(14, 30)
    $optionsBox.Controls.Add($lblWait)

    $numWait = New-Object System.Windows.Forms.NumericUpDown
    $numWait.Minimum = 0
    $numWait.Maximum = 180
    $numWait.Value = [Math]::Min([Math]::Max($WaitSeconds, 0), 180)
    $numWait.Location = New-Object System.Drawing.Point(190, 27)
    $numWait.Size = New-Object System.Drawing.Size(92, 24)
    $optionsBox.Controls.Add($numWait)

    $txtDll = New-Object System.Windows.Forms.TextBox
    $txtDll.Location = New-Object System.Drawing.Point(14, 66)
    $txtDll.Size = New-Object System.Drawing.Size(222, 24)
    $txtDll.Text = $StatusServiceLibraryPath
    $optionsBox.Controls.Add($txtDll)

    $btnBrowse = New-Object System.Windows.Forms.Button
    $btnBrowse.Text = 'Browse'
    $btnBrowse.Location = New-Object System.Drawing.Point(242, 65)
    $btnBrowse.Size = New-Object System.Drawing.Size(44, 26)
    $optionsBox.Controls.Add($btnBrowse)

    $btnRefresh = New-Object System.Windows.Forms.Button
    $btnRefresh.Text = 'Refresh status'
    $btnRefresh.Location = New-Object System.Drawing.Point(14, 104)
    $btnRefresh.Size = New-Object System.Drawing.Size(128, 28)
    $optionsBox.Controls.Add($btnRefresh)

    $btnOpenLogs = New-Object System.Windows.Forms.Button
    $btnOpenLogs.Text = 'Open logs'
    $btnOpenLogs.Location = New-Object System.Drawing.Point(158, 104)
    $btnOpenLogs.Size = New-Object System.Drawing.Size(128, 28)
    $optionsBox.Controls.Add($btnOpenLogs)

    $btnUnelevated = New-Object System.Windows.Forms.Button
    $btnUnelevated.Text = 'Launch unelevated'
    $btnUnelevated.Location = New-Object System.Drawing.Point(14, 140)
    $btnUnelevated.Size = New-Object System.Drawing.Size(272, 28)
    $optionsBox.Controls.Add($btnUnelevated)

    $logLabel = New-Object System.Windows.Forms.Label
    $logLabel.Text = 'Output'
    $logLabel.Font = New-Object System.Drawing.Font('Segoe UI Semibold', 10)
    $logLabel.Dock = 'Top'
    $logLabel.Height = 26
    $right.Controls.Add($logLabel)

    $bottomPanel = New-Object System.Windows.Forms.Panel
    $bottomPanel.Dock = 'Bottom'
    $bottomPanel.Height = 36
    $right.Controls.Add($bottomPanel)

    $progress = New-Object System.Windows.Forms.ProgressBar
    $progress.Style = 'Blocks'
    $progress.Dock = 'Fill'
    $bottomPanel.Controls.Add($progress)

    $btnClear = New-Object System.Windows.Forms.Button
    $btnClear.Text = 'Clear'
    $btnClear.Dock = 'Right'
    $btnClear.Width = 90
    $bottomPanel.Controls.Add($btnClear)
    $btnClear.BringToFront()

    $txtLog = New-Object System.Windows.Forms.TextBox
    $txtLog.Multiline = $true
    $txtLog.ScrollBars = 'Both'
    $txtLog.WordWrap = $false
    $txtLog.ReadOnly = $true
    $txtLog.Dock = 'Fill'
    $txtLog.Font = New-Object System.Drawing.Font('Consolas', 9)
    $right.Controls.Add($txtLog)
    $txtLog.BringToFront()
    $script:GuiLogTextBox = $txtLog

    function Set-GuiBusy {
        param([bool]$Busy)
        foreach ($button in @($btnFull,$btnAvailable,$btnVersion,$btnFallbackApp,$btnFallbackCompliance,$btnRefresh,$btnBrowse,$btnOpenLogs,$btnUnelevated)) {
            $button.Enabled = -not $Busy
        }
        if ($Busy) {
            $progress.Style = 'Marquee'
            $progress.MarqueeAnimationSpeed = 35
        } else {
            $progress.MarqueeAnimationSpeed = 0
            $progress.Style = 'Blocks'
            try { $progress.Value = 0 } catch { }
        }
        [System.Windows.Forms.Application]::DoEvents()
    }

    function Refresh-GuiStatus {
        try {
            $ime = Get-IMEServiceInfo
            if ($ime.Found) {
                $lblService.Text = "IME service: $($ime.Status)"
                if ($ime.Status -eq 'Running') { $lblService.ForeColor = [System.Drawing.Color]::DarkGreen } else { $lblService.ForeColor = [System.Drawing.Color]::DarkOrange }
            } else {
                $lblService.Text = 'IME service: not found'
                $lblService.ForeColor = [System.Drawing.Color]::DarkRed
            }

            if (Test-IsWindowsPowerShell) {
                $lblPowerShell.Text = "PowerShell: Windows PowerShell $($PSVersionTable.PSVersion)"
                $lblPowerShell.ForeColor = [System.Drawing.Color]::DarkGreen
            } else {
                $lblPowerShell.Text = "PowerShell: $($PSVersionTable.PSEdition) $($PSVersionTable.PSVersion)"
                $lblPowerShell.ForeColor = [System.Drawing.Color]::DarkOrange
            }

            $admin = Test-IsAdmin
            if ($admin) {
                $lblAdmin.Text = 'Elevated: True  run unelevated for StatusService'
                $lblAdmin.ForeColor = [System.Drawing.Color]::DarkRed
            } else {
                $lblAdmin.Text = 'Elevated: False'
                $lblAdmin.ForeColor = [System.Drawing.Color]::DarkGreen
            }

            try {
                $dllPath = Resolve-StatusServiceLibrary -ExplicitPath $txtDll.Text
                $lblDll.Text = 'StatusService DLL: found'
                $lblDll.ForeColor = [System.Drawing.Color]::DarkGreen
                if (-not $txtDll.Text.Trim()) { $txtDll.Text = $dllPath }
            } catch {
                $lblDll.Text = 'StatusService DLL: not found'
                $lblDll.ForeColor = [System.Drawing.Color]::DarkRed
            }
        } catch {
            Write-Log "Status refresh failed: $($_.Exception.Message)" 'ERROR'
        }
    }

    function Start-GuiAction {
        param(
            [ValidateSet('FullCheckIn','AvailableAppsCheckIn','CheckVersion','ServiceCommandAppSync','ServiceCommandComplianceSync')]
            [string]$RequestedAction
        )

        Set-GuiBusy $true
        $lblResult.Text = "Last result: running $RequestedAction..."
        $lblResult.ForeColor = [System.Drawing.Color]::DarkOrange
        try {
            Write-Log "=== $RequestedAction ==="
            Invoke-ToolAction -RequestedAction $RequestedAction -RequestedWaitSeconds ([int]$numWait.Value) -RequestedStatusServiceLibraryPath $txtDll.Text.Trim()

            if ($script:LastActionLevel -eq 'OK') {
                $lblResult.ForeColor = [System.Drawing.Color]::DarkGreen
            }
            elseif ($script:LastActionLevel -eq 'WARN') {
                $lblResult.ForeColor = [System.Drawing.Color]::DarkOrange
            }
            elseif ($script:LastActionLevel -eq 'ERROR') {
                $lblResult.ForeColor = [System.Drawing.Color]::DarkRed
            }
            else {
                $lblResult.ForeColor = [System.Drawing.Color]::Black
            }

            if ($script:LastSessionId) {
                $lblResult.Text = "Last result: $($script:LastActionResult)"
            } else {
                $lblResult.Text = "Last result: $($script:LastActionResult)"
            }
        }
        catch {
            $msg = $_.Exception.ToString()
            $script:LastActionResult = 'Failed'
            $script:LastActionLevel = 'ERROR'
            $lblResult.Text = 'Last result: failed'
            $lblResult.ForeColor = [System.Drawing.Color]::DarkRed
            Write-Log $msg 'ERROR'
            Show-CrashDialog $msg
        }
        finally {
            Set-GuiBusy $false
            Refresh-GuiStatus
        }
    }

    $btnFull.Add_Click({ Start-GuiAction -RequestedAction 'FullCheckIn' })
    $btnAvailable.Add_Click({ Start-GuiAction -RequestedAction 'AvailableAppsCheckIn' })
    $btnVersion.Add_Click({ Start-GuiAction -RequestedAction 'CheckVersion' })
    $btnFallbackApp.Add_Click({ Start-GuiAction -RequestedAction 'ServiceCommandAppSync' })
    $btnFallbackCompliance.Add_Click({ Start-GuiAction -RequestedAction 'ServiceCommandComplianceSync' })
    $btnRefresh.Add_Click({ Refresh-GuiStatus })
    $btnClear.Add_Click({ $txtLog.Clear() })
    $btnOpenLogs.Add_Click({ Start-Process explorer.exe $script:LogRoot })
    $btnUnelevated.Add_Click({
        try { Start-UnelevatedSelf }
        catch { Write-Log $_.Exception.Message 'ERROR'; Show-CrashDialog $_.Exception.ToString() }
    })
    $btnBrowse.Add_Click({
        $dialog = New-Object System.Windows.Forms.OpenFileDialog
        $dialog.Filter = 'StatusService DLL|Microsoft.Management.Clients.IntuneManagementExtension.StatusServiceLibrary.dll|DLL files|*.dll|All files|*.*'
        $dialog.Title = 'Select StatusServiceLibrary.dll'
        if ($txtDll.Text.Trim()) {
            try { $dialog.InitialDirectory = Split-Path $txtDll.Text.Trim() -Parent } catch { }
        }
        if ($dialog.ShowDialog($form) -eq [System.Windows.Forms.DialogResult]::OK) {
            $txtDll.Text = $dialog.FileName
            Refresh-GuiStatus
        }
    })

    Write-Log "IME Required App Check-in GUI v$script:ToolVersion"
    Write-Log "Log folder: $script:LogRoot"
    Write-Log 'Use Full check-in to mimic the Company Portal Settings Sync IME app part. Run unelevated, like Company Portal.'
    Refresh-GuiStatus

    [void]$form.ShowDialog()
}

function Invoke-Main {
    Initialize-ToolLog

    if ($Action -eq 'Gui' -and -not $NoGui) {
        Show-IMEStatusServiceGui
    }
    else {
        if ($Action -eq 'Gui') {
            throw 'Use an action other than Gui when -NoGui is specified.'
        }
        Invoke-ToolAction -RequestedAction $Action -RequestedWaitSeconds $WaitSeconds -RequestedStatusServiceLibraryPath $StatusServiceLibraryPath
    }
}

try {
    Invoke-Main
}
catch {
    Initialize-ToolLog
    $text = "Startup or action failed:`r`n`r`n$($_.Exception.ToString())`r`n`r`nLog file:`r`n$script:LogFile"
    try { Add-Content -Path $script:LogFile -Value $text -Encoding UTF8 } catch { }
    Show-CrashDialog $text
    throw
}
