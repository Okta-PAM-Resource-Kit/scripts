# Windows Client Install Diagnostics

**_These scripts are not supported by Okta, are experimental, and are not intended for production use.  No warranty is expressed or implied.  Please review and understand all scripts before using.  Use at your own risk._**

`Test-OpaClientInstall.ps1` helps work out why the Okta Privileged Access client (ScaleFT Client Tools, `sft`) won't install or run on a Windows machine, most often because of Group Policy or application control.  The client installs per user by default (`%LOCALAPPDATA%\Apps\ScaleFT\bin`), which needs no admin rights, so when it fails the cause is usually a policy rather than permissions.

The script only reads settings.  Nothing is changed unless you pass `-TryInstall`, which asks for confirmation first.

## What it checks

| Section | What it looks at | Typical finding |
| --- | --- | --- |
| Context | User, elevation, domain membership, PowerShell language mode, whether `%LOCALAPPDATA%` is local and writable | Constrained language mode, redirected profile |
| Windows Installer policy | `DisableMSI`, `DisableUserInstalls`, `AlwaysInstallElevated`, the `msiserver` service | "Prohibit User Installs" is enabled |
| Software Restriction Policies | Default level and path rules, including any that cover `%LOCALAPPDATA%` | A Disallowed rule on the user profile |
| AppLocker | Effective policy, enforcement mode per rule collection, allow/deny decision for the MSI and `sft.exe`, block events | Windows Installer rules deny an unsigned or unlisted MSI |
| WDAC / App Control, Smart App Control | Enforcement state and Code Integrity block events | `sft.exe` blocked because its publisher isn't allowed |
| Installed state | Registered product, location, signature, and whether `sft --version` runs | Installed fine but blocked from running |
| MSI file (`-MsiPath`) | Signature, mark of the web, MSI properties | Unsigned or unblocked-download MSI |
| MsiInstaller events | Recent success and failure entries in the Application log | Event 11708 install failed |
| MSI log (`-MsiLog`) | Known policy-block codes such as 1625 and 1260 | "Error 1625: forbidden by system policy" |
| Applied GPOs | Saves a `gpresult` HTML report | Which GPO sets the offending policy |

Each finding is `OK`, `INFO`, `WARN` or `FAIL`, with a hint that names the GPO path to check.

## Usage

Run it from a normal (non-administrator) PowerShell session as the affected user, so it reproduces what that user sees.  Windows PowerShell 5.1 and PowerShell 7 both work.

```powershell
# Policy and state check only
.\Test-OpaClientInstall.ps1

# Also evaluate the downloaded installer
.\Test-OpaClientInstall.ps1 -MsiPath $env:USERPROFILE\Downloads\ScaleFT-1.118.1.msi

# Analyze a log you already captured
.\Test-OpaClientInstall.ps1 -MsiLog C:\Temp\install.log

# Reproduce the install: runs "msiexec /qn /i <msi>" per user, logs it, and analyzes the log
.\Test-OpaClientInstall.ps1 -MsiPath $env:USERPROFILE\Downloads\ScaleFT-1.118.1.msi -TryInstall
```

If execution policy blocks the script, run it with `powershell -ExecutionPolicy Bypass -File .\Test-OpaClientInstall.ps1`.  If that is itself blocked by policy, that is a useful finding.

To capture an install log without the script:

```cmd
msiexec /i ScaleFT-1.118.1.msi /L*V install.log
```

## Output

Everything is written to `%TEMP%\OPA-Client-Install-Diag-<timestamp>` (override with `-OutputDir`):

* `transcript.txt` - the full console output
* `findings.csv` and `findings.json` - one row per finding, for sharing with the team that manages the GPOs
* `applocker-effective-policy.xml` - the effective AppLocker policy, when there is one
* `gpresult.html` - the resultant set of policy (run elevated to include the Computer section)
* `msiexec-install.log` - only when `-TryInstall` is used

Review the files before sending them outside your organization.  They contain user and host names and policy details.

## Reading the results

| Symptom | Likely cause | Where to look |
| --- | --- | --- |
| MSI error 1625 | Windows Installer policy or AppLocker Windows Installer rules | Windows Installer > Turn off Windows Installer / Prohibit User Installs; AppLocker > Windows Installer Rules |
| MSI error 1260 | Software Restriction Policy | Software Restriction Policies > Additional Rules |
| Install succeeds, `sft` won't run | AppLocker Executable Rules, SRP, or WDAC | Section 4 and 5 findings, and the block events |
| Install lands in the wrong profile | Deployment tool installing as SYSTEM, or `AlwaysInstallElevated` | Section 2 and 6 findings |
| Everything passes here but fails for users | Different GPO scope, a different OU, or an EDR product | Compare `gpresult.html` between machines |

Typical fixes are a publisher rule for the ScaleFT/Okta signing certificate in AppLocker or WDAC, or an install per machine (`ALLUSERS=1`) from an elevated session as done by the installers in [`installation/windows`](../../installation/windows/README.md).  Treat these as starting points and confirm them with whoever owns the policy.
