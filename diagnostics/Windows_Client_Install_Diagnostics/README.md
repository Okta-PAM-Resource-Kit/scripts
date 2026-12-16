# Windows Client Install Diagnostics

**_These scripts are not supported by Okta, are experimental, and are not intended for production use.  No warranty is expressed or implied.  Please review and understand all scripts before using.  Use at your own risk._**

`Test-OpaClientInstall.ps1` works out which policies would stop a standard (non-admin) user installing or running the Okta Privileged Access client (ScaleFT Client Tools, `sft`) on a Windows machine.  The client installs per user by default (`%LOCALAPPDATA%\Apps\ScaleFT\bin`), which needs no admin rights, so when it fails the cause is usually a policy rather than permissions.

The script is a static policy check.  It never installs anything and never reads install logs.  It reads the Group Policy resultant set and the registry, evaluates the policies the way Windows does, and reports which ones would block the install or stop `sft.exe` from running.  Besides reading settings it writes and deletes nothing outside its report folder, runs `gpresult`, and runs `sft --version` if the client is already installed.

## What it checks

| Section | What it looks at | Typical finding |
| --- | --- | --- |
| Context | User, elevation, domain membership, PowerShell language mode, whether `%LOCALAPPDATA%` is local | Constrained language mode, redirected profile |
| Windows Installer policy | `DisableMSI`, `DisableUserInstalls`, `AlwaysInstallElevated` (machine and user), the `msiserver` service, Intune/MDM `ApplicationManagement` values | "Prohibit User Installs" is enabled; a Windows Server edition with no policy set, where standard users can install only managed MSIs by default |
| Group Policy resultant set | `gpresult` XML: applied and filtered GPOs per scope, Windows Installer settings, "Run only / Don't run specified Windows applications", and whether AppLocker, SRP or App Control settings are being delivered | The GPO that sets "Turn off Windows Installer" |
| Software Restriction Policies | Machine and user path rules, default level, evaluated against the per-user `sft.exe` path with the most specific rule winning | A Disallowed rule on the user profile with no more specific exception |
| AppLocker | Effective policy, enforcement per rule collection, whether an allow rule could cover a per-user `sft.exe` or the signed MSI, allow/deny test of existing files, block and audit events | Exe rules only allow Program Files and Windows |
| Run restrictions, WDAC, Smart App Control | Run-only / don't-run lists, WDAC enforcement state, Code Integrity block and audit events | `sft.exe` blocked because its publisher isn't allowed |
| Installed state | Registered client, location, signature, and whether `sft --version` runs | Installed fine but blocked from running |
| MSI file (`-MsiPath`) | Signature, mark of the web, the scope the MSI forces | Unsigned or blocked-download MSI |

Each finding is `OK`, `INFO`, `WARN` or `FAIL`, with a hint that names the GPO path to check.  An AppLocker or Code Integrity audit event is a `WARN` (it would be blocked if enforced), a block event is a `FAIL`.

## Usage

Run it from a normal (non-administrator) PowerShell session as the affected user, so it reproduces what that user sees.  Windows PowerShell 5.1 and PowerShell 7 both work.  Administrators are exempt from several of these policies, so an elevated run can look clean when a standard user's run does not.

Download the script:

```powershell
curl.exe -O https://raw.githubusercontent.com/Okta-PAM-Resource-Kit/scripts/refs/heads/main/diagnostics/Windows_Client_Install_Diagnostics/Test-OpaClientInstall.ps1
```

Check the policies for the current user:

```powershell
.\Test-OpaClientInstall.ps1
```

Also evaluate the downloaded installer:

```powershell
.\Test-OpaClientInstall.ps1 -MsiPath $env:USERPROFILE\Downloads\ScaleFT-1.118.1.msi
```

Export the Group Policy resultant set on the affected machine:

```powershell
gpresult /x gp.xml /f
```

Analyze that export on any machine:

```powershell
.\Test-OpaClientInstall.ps1 -GpResultXml .\gp.xml
```

If execution policy blocks the script, run it like this.  If that is itself blocked by policy, that is a useful finding.

```powershell
powershell -ExecutionPolicy Bypass -File .\Test-OpaClientInstall.ps1
```

Without elevation `gpresult` may return only the user half of the GPO data.  The script says so when that happens.  The registry checks still show the effective machine policy, because standard users can read the policy keys.

## Output

Everything is written to `%TEMP%\OPA-Client-Install-Diag-<timestamp>` (override with `-OutputDir`):

* `transcript.txt` - the full console output
* `findings.csv` and `findings.json` - one row per finding, for sharing with the team that manages the GPOs
* `gpresult.xml` and `gpresult.html` - the resultant set of policy
* `applocker-effective-policy.xml` - the effective AppLocker policy, when there is one

Review the files before sending them outside your organization.  They contain user and host names and policy details.

## Limits

* The `gpresult` XML is parsed by element name, not against a fixed schema, so a setting that Windows reports in an unusual shape may be missed.  The registry and AppLocker checks do not depend on it, and `gpresult.html` always has the full detail.
* SRP hash and certificate rules, and AppLocker rules beyond publisher and path conditions, are not evaluated.  `Test-AppLockerPolicy` gives the definite answer for a file that exists, which is why `-MsiPath` helps.
* EDR and antivirus products are outside what the script can see.

## Reading the results

| Finding | Likely cause | Where to look |
| --- | --- | --- |
| Turn off Windows Installer / Prohibit User Installs | Windows Installer policy | Administrative Templates > Windows Components > Windows Installer |
| `DisableMSI` not configured on Windows Server (msiexec error 1625, "Non-assigned apps are disabled for non-admin users") | The Windows Server default, not a policy someone set; administrators are exempt | Install from an elevated session, or set Turn off Windows Installer to Never |
| MSI denied by AppLocker, or no allow rule names the publisher | AppLocker Windows Installer rules | Application Control Policies > AppLocker > Windows Installer Rules |
| `sft.exe` Disallowed by SRP | Software Restriction Policy | Software Restriction Policies > Additional Rules |
| Install works, `sft` won't run | AppLocker Executable Rules, SRP, run restrictions or WDAC | Sections for AppLocker, SRP and run restrictions |
| Everything passes here but fails for users | Different GPO scope or OU, or an EDR product | Compare `gpresult.xml` between machines |

Typical fixes are a publisher rule for the ScaleFT/Okta signing certificate in AppLocker or WDAC, or installing for all users from an elevated session as done by the installers in [`installation/windows`](../../installation/windows/README.md).  Treat these as starting points and confirm them with whoever owns the policy.
