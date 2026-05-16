# IME Required App Check In Remediation

This remediation triggers the Intune Management Extension app check in path that is normally started from the Company Portal Settings Sync button.

It calls the local IME StatusService directly and asks IME to start a required plus available apps check in for the signed in user.

## What it does

| Action | Result |
| --- | --- |
| Runs as the signed in user | Allows IME to map the caller to the Intune user ID |
| Opens the local IME StatusService named pipe | Uses the same local service path exposed by IME |
| Calls `IStatusService.CheckInAsync(Guid)` | Starts the required plus available apps check in path |
| Queries `GetCurrentCheckInIdAsync()` | Confirms whether IME picked up the submitted session |
| Waits for the `SyncComplete` callback when available | Shows whether the session completed successfully |
| Hides the PowerShell console window | Avoids showing a long running window to the end user |

## Files

| File | Purpose |
| --- | --- |
| `IME_RequiredAppCheckin_Intune_Detection_Hidden.ps1` | Detection script. It intentionally exits `1` so Intune runs remediation on schedule |
| `IME_RequiredAppCheckin_Intune_Remediation_Hidden.ps1` | Remediation script. It triggers the IME required plus available apps check in |

## Intune Remediations setup

Create a new remediation package in Intune and upload the scripts like this.

| Intune setting | Value |
| --- | --- |
| Detection script | `IME_RequiredAppCheckin_Intune_Detection_Hidden.ps1` |
| Remediation script | `IME_RequiredAppCheckin_Intune_Remediation_Hidden.ps1` |
| Run this script using the logged on credentials | `Yes` |
| Run script in 64 bit PowerShell | `Yes` |
| Enforce script signature check | `No`, unless you sign the scripts yourself |

The important settings are the logged on user context 
The StatusService also maps the caller to the signed in Intune user. Running this as SYSTEM will fail because IME cannot resolve the user ID for the caller.

## Manual test

Run the remediation manually as the signed in user with the window visible.

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\IME_RequiredAppCheckin_Intune_Remediation_Hidden.ps1 -ShowWindow
```

To force a shorter or longer wait window:

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\IME_RequiredAppCheckin_Intune_Remediation_Hidden.ps1 -ShowWindow -WaitSeconds 60
```

The script automatically relaunches itself in 32 bit Windows PowerShell when needed.

## Logs

The remediation writes its own log file here:

```text
%LOCALAPPDATA%\IMERequiredAppCheckinRemediation\Logs
```

Useful IME logs to compare against:

```text
C:\ProgramData\Microsoft\IntuneManagementExtension\Logs\IntuneManagementExtension.log
C:\ProgramData\Microsoft\IntuneManagementExtension\Logs\AppWorkload.log
C:\ProgramData\Microsoft\IntuneManagementExtension\Logs\AppActionProcessor.log
```

Successful remediation output should include lines like this:

```text
Opening IME StatusService named pipe.
StatusService version=6
Calling CheckInAsync for required plus available apps.
Validation=RequestAccepted
Validation=RunningConfirmedByCurrentCheckInId
Callback SyncComplete: SessionId=..., Success=True, ErrorCode=...
IME required plus available app check-in completed successfully.
```

When completion is not observed inside the wait window, the script still exits successfully if IME accepted the request.

```text
Validation=RequestAccepted
IME required plus available app check-in was accepted. Completion was not confirmed inside the wait window.
```

That means the trigger was accepted by IME, but the script stopped waiting before IME reported completion.

## Exit codes

| Exit code | Meaning |
| --- | --- |
| `0` | IME accepted the check in request, or completion was confirmed |
| `1` | IME was not found, the service was not running, the user context was wrong, or the StatusService call failed |

## How it works

The remediation loads this local IME library:

```text
Microsoft.Management.Clients.IntuneManagementExtension.StatusServiceLibrary.dll
```

Then it opens this named pipe endpoint:

```text
net.pipe://localhost/IntuneManagementExtension/StatusService/
```

The key call is:

```text
IStatusService.CheckInAsync(Guid)
```

That is the full app check in path. It starts available app evaluation first and then continues with required app evaluation.

The available apps only path is a different method:

```text
IStatusService.AvailableAppCheckInAsync(Guid)
```

This project intentionally uses `CheckInAsync(Guid)` because the goal is to mimic the IME app part of Company Portal Settings Sync, not only the available app check in path.

## Troubleshooting

### PowerShell window is still visible

The script hides the console window as soon as it starts. A very short flash can still happen before the script code runs. Fully avoiding that usually needs a packaged executable or another wrapper process.

### StatusService cannot get UserId

This usually means the script was not started as the signed in user.

Check these Intune settings:

| Setting | Expected value |
| --- | --- |
| Run using logged on credentials | `Yes` |
| Run in 64 bit PowerShell | `No` |

### Incorrect format while loading IME DLLs

This usually means the script ran in 64 bit PowerShell while loading 32 bit IME assemblies.

Run it through 32 bit Windows PowerShell:

```text
%WINDIR%\SysWOW64\WindowsPowerShell\v1.0\powershell.exe
```

### IME accepted the request but apps did not install immediately

The script starts the IME check in. It does not bypass assignment, detection logic, applicability rules, requirement rules, download throttling, delivery optimization, or normal IME processing.

If the app is not required for the user or device, or if detection already returns installed, nothing new will install.

## Notes

This is not an official Microsoft tool.

Use it in a lab first before rolling it out broadly.

The script depends on internal IME client libraries and the local StatusService contract. Those internals can change with future IME versions.

