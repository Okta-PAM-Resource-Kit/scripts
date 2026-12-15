# OktaPAM-PowerShell: Tools for installing the Okta Privileged Access server agent and client with PowerShell

**_These modules are not supported by Okta, are experimental, and are not intended for production use.  No warranty is expressed or implied.  Please review and understand all modules before using.  Use at your own risk._**

## Available Functions

### `Install-OktaPamServerTools`

This function will download and install the OktaPAM Server Tools.  It can optionally set the enrollment token.  If the OktaPAM Server Tools are already installed and enrolled, it does nothing unless you ask for an upgrade with `-Upgrade`. See [Installing OPA ServerTools](#installing-opa-servertools).

### `Install-OktaPamClient`

This function will download and install the Okta Privileged Access client (`sft`) for the current user or for all users, and can fleet enroll it. See [Installing OPA ClientTools](#installing-opa-clienttools).

## Prerequisites

These modules are tested under PowerShell version 7

## Installation

1. Copy the entire module folder, OktaPAM.PS, into 'C:\Program Files\WindowsPowerShell\Modules' (this folder is on the module path for both Windows PowerShell and PowerShell 7)

```Powershell
mkdir "C:\Program Files\WindowsPowerShell\Modules\OktaPAM.PS"
cd "C:\Program Files\WindowsPowerShell\Modules\OktaPAM.PS"
cmd /c "curl -O https://raw.githubusercontent.com/Okta-PAM-Resource-Kit/scripts/main/installation/windows/Powershell/OktaPAM.PS/OktaPAM.PS.psd1"
cmd /c "curl -O https://raw.githubusercontent.com/Okta-PAM-Resource-Kit/scripts/main/installation/windows/Powershell/OktaPAM.PS/OktaPAM.psm1"
```

2. Windows PowerShell 5.1 only: check the execution policy

Windows PowerShell 5.1 on a client version of Windows (Windows 10 or 11) defaults to the `Restricted` policy, which
blocks loading any module script, so the module fails to load until the policy is changed. Servers default to
`RemoteSigned`, and so does PowerShell 7, so this step is not needed there. Check what is in effect:

```Powershell
Get-ExecutionPolicy -List
```

If the effective policy is `Restricted` or `Undefined` (everything undefined means `Restricted` on a client), set it
for every user of the machine by running this in an elevated (administrator) Windows PowerShell session:

```Powershell
Set-ExecutionPolicy -ExecutionPolicy RemoteSigned -Scope LocalMachine
```

This is stored in the registry under `HKLM`, so it applies to all users, including ones who sign in later. A user
whose own `CurrentUser` policy is set is not affected by it: in the `Get-ExecutionPolicy -List` output a policy set
for `CurrentUser` takes precedence over `LocalMachine`, so reset it for anyone who has changed theirs with
`Set-ExecutionPolicy -ExecutionPolicy Undefined -Scope CurrentUser`. Without administrator rights you can only set it
for yourself:

```Powershell
Set-ExecutionPolicy -ExecutionPolicy RemoteSigned -Scope CurrentUser
```

To manage many machines, the "Turn on Script Execution" Group Policy setting does the same thing centrally.

The files fetched with `curl` above are not marked as downloaded from the internet, so `RemoteSigned` lets them load.
If they were downloaded some other way (for example in a browser), run `Unblock-File` on both of them. A policy set by
Group Policy (the `MachinePolicy` and `UserPolicy` rows) overrides these commands and has to be changed there.
`Register-OktaPamScheduledTask` is not affected, because the task it creates runs with `-ExecutionPolicy Bypass`.

3. Verify the module is available

```Powershell
Get-Module -ListAvailable -Name OktaPAM.PS
```

If this prints nothing, check that the folder is named `OktaPAM.PS`, that it contains both `OktaPAM.PS.psd1` and
`OktaPAM.psm1`, and that its parent folder is listed in `$env:PSModulePath`. You can also import the manifest
directly, which works from any location:

```Powershell
Import-Module "C:\Program Files\WindowsPowerShell\Modules\OktaPAM.PS\OktaPAM.PS.psd1" -Force
```

4. Importing the module is optional

Because the module is in a folder on the module path, PowerShell loads it automatically the first time any of its
commands is run, in every user's session, so there is no per-user setup. Importing is not system wide (it only lasts
for the current session) and is only needed to load it explicitly, for example to pick up an updated copy with
`-Force`:

```Powershell
Import-Module -Name OktaPAM.PS -Force
```

## Installing OPA ServerTools

**_Functions from this module must be run as administrator._**

``` Powershell
Install-OktaPamServerTools [-ToolsVersion <version>] [-EnrollmentToken <enrollment_token>] [-OverwriteConfig]
                           [-Reenroll] [-Reinstall] [-Upgrade] [-EnrollmentTimeoutSeconds <n>]
#    -ToolsVersion        Installs the specified version of the software
#                         Version must be in the form of n.nn.n
#                         If ommitted, the lastest available version will be used
#    -EnrollmentToken     Creates an enrollment token file using the provided token value
#                         Without a token the agent is installed but not enrolled
#                         For upgrades, there is no need to provide an enrollment token.
#    -OverwriteConfig     Regenerates sftd.yaml even if one already exists
#    -Reenroll            Deletes device.token and the enrollment flag so the server enrolls again
#    -Reinstall           Uninstalls the agent first. Add -Reenroll to also clear enrollment data
#    -Upgrade             Upgrades an enrolled server (latest, or -ToolsVersion) and keeps enrollment
#    -VersionsBehind      Installs the release N versions behind the latest (0 = latest, 1 = previous)
#                         Implies -Upgrade; cannot be combined with -ToolsVersion
#    -EnrollmentTimeoutSeconds
#                         How long to wait for enrollment to finish (default 120)

Uninstall-OktaPamServerTools [-ClearEnrollment]
Clear-OktaPamEnrollment      # same as -Reenroll without installing
Test-OktaPamEnrollment       # $true when device.token exists and enrollment.token is gone

Get-OktaPamServerToolsVersion [-InstalledOnly]
#    Lists the available versions (newest first) and marks the installed one.
#    Index is the value to use with -VersionsBehind. -InstalledOnly skips the
#    download server and returns just the installed version.

Register-OktaPamScheduledTask -Schedule <AtStartup|Daily|Weekly|Repeat> [-At <time>]
                              [-DaysOfWeek <days>] [-DaysInterval <n>] [-WeeksInterval <n>]
                              [-RepeatEvery <timespan>] [-TaskName <name>]
                              [-Upgrade] [-VersionsBehind <n>] [-ToolsVersion <version>]
                              [-EnrollmentToken <token>]
Unregister-OktaPamScheduledTask [-TaskName <name>]
```

Progress is logged to the console and to `C:\sftd_bootstrap.log`.

Running `Install-OktaPamServerTools` with no parameters (or with `-Help`) only prints the usage;
nothing is installed. Parameters are never taken positionally, so a stray argument such as
`--help` or `foo` is rejected instead of being used as the enrollment token. An
`-EnrollmentToken` that starts with `-` or `/`, or contains whitespace, is rejected as well.
To install the latest agent without enrolling, run `Install-OktaPamServerTools -Upgrade`.

**Already-enrolled servers are skipped.** If the server is enrolled (`device.token` present,
`enrollment.token` absent) the install does nothing, so it is safe to run on every boot. To
upgrade an enrolled server, pass `-Upgrade` (or `-ToolsVersion`, which implies it), or use
`-Reinstall`. Running with no parameters on an enrolled server no longer upgrades.

**Download verification.** After the Authenticode signature check, the MSI's size and SHA3-512
are compared with the values published in `dull.json`. SHA3-512 needs PowerShell 7 (.NET 8) on an
OS that supports it, such as Windows 11 or Server 2025; elsewhere the size is still checked and
a warning is logged. `dull.json` only lists the 5 newest releases, so `-VersionsBehind` can only
select those (0-4) and `Get-OktaPamServerToolsVersion` lists those 5. Use `-ToolsVersion` for an
older release; it is signature-checked but has no published size or hash to verify.

To go back to an older version, use `-Reinstall -ToolsVersion <x.y.z>`; `-Upgrade`, `-ToolsVersion` and `-VersionsBehind` alone never downgrade.

An upgrade only happens when the installed agent is older than the target version. An agent
already at or above the target is left alone, so `-VersionsBehind` never downgrades.

### Scheduled task

`Register-OktaPamScheduledTask` creates a task that imports the module and runs
`Install-OktaPamServerTools`. It always runs as the local `NT AUTHORITY\SYSTEM` account,
not an AD account. An existing task with the same name is replaced.

The usual use is automating agent updates. Install and enroll the agent once, then schedule
`-Upgrade`:

```Powershell
# Check for a newer agent every Sunday at 02:00 and upgrade to the latest
Register-OktaPamScheduledTask -Schedule Weekly -DaysOfWeek Sunday -At 02:00 -Upgrade

# Stay one release behind the latest (use 2 for two behind, and so on)
Register-OktaPamScheduledTask -Schedule Weekly -DaysOfWeek Sunday -At 02:00 -Upgrade -VersionsBehind 1

# Pin to a specific version
Register-OktaPamScheduledTask -Schedule Weekly -DaysOfWeek Sunday -At 02:00 -ToolsVersion 1.75.2

# Check at every boot / every 6 hours instead
Register-OktaPamScheduledTask -Schedule AtStartup -Upgrade
Register-OktaPamScheduledTask -Schedule Repeat -RepeatEvery (New-TimeSpan -Hours 6) -Upgrade

# Remove the task
Unregister-OktaPamScheduledTask
```

A scheduled task can also install and enroll a new server by adding `-EnrollmentToken <token>`,
but the token is stored in plain text in the task definition. Prefer a single-use token, or
enroll once and schedule without one.

The function also writes `sftd.yaml` to the agent's config directory
(`C:\Windows\System32\config\systemprofile\AppData\Local\ScaleFT`) with the server's
hostname as `CanonicalName` and `BrokeredLoginGracePeriodInSeconds: 60`. An existing
`sftd.yaml` is left alone unless `-OverwriteConfig` is given.

## Installing OPA ClientTools

`Install-OktaPamClient` downloads and installs the Okta Privileged Access client (`sft`, the
"ScaleFT Client Tools" MSI) for one user or for everyone on the machine. It uses the same
download checks as the server install: Authenticode signature, size and SHA3-512 from `dull.json`.

```Powershell
Install-OktaPamClient [-AllUsers | -CurrentUser] [-FleetEnrollmentToken <token>] [-ToolsVersion <x.y.z>]
                      [-Upgrade] [-VersionsBehind <n>] [-ConfigureSsh] [-Reenroll] [-Reinstall]
#    -CurrentUser             Installs for the current user only (the default)
#    -AllUsers                Installs for every user of the machine (ALLUSERS=1); needs an elevated session
#    -FleetEnrollmentToken    Fleet enrolls the client after installing. -AllUsers only
#    -ToolsVersion            Installs a specific version (implies -Upgrade)
#    -Upgrade                 Upgrades an installed client to the latest version
#    -VersionsBehind          Installs the release N versions behind the latest (implies -Upgrade)
#    -ConfigureSsh            Adds the sft Match stanza to ~/.ssh/config (what set-ssh-config.cmd does)
#    -Reenroll                Runs fleet enrollment again even if it was already done
#    -Reinstall               Uninstalls first; needed to switch scope or go back to an older version

Uninstall-OktaPamClient
Set-OktaPamSshConfig        # the -ConfigureSsh step on its own, for each user

Get-OktaPamClientVersion [-InstalledOnly]
#    Lists the available versions (newest first) and marks the installed one and its scope.
#    Index is the value to use with -VersionsBehind. -InstalledOnly skips the download server
#    and returns just the installed version. Does not need administrator rights.
```

Without `-AllUsers` the client is installed for the current user, so `-CurrentUser` is optional. Use
`-Help` to print the usage. A machine should use one scope or the other, never both, so the install
stops if the client is already installed the other way. Add `-Reinstall` to replace it.

```Powershell
# For the signed-in user (a normal session works unless Windows Installer blocks standard users, see the notes)
Install-OktaPamClient

# For every user of the machine
Install-OktaPamClient -AllUsers

# For every user, then fleet enroll
Install-OktaPamClient -AllUsers -FleetEnrollmentToken <token>

# For the signed-in user, and set up ssh
Install-OktaPamClient -ConfigureSsh
```

**ssh config.** `-ConfigureSsh` does what [`set-ssh-config.cmd`](../CMD/set-ssh-config.cmd) does: it adds a
`Match` stanza to `~/.ssh/config` so a plain `ssh <server>` (and `scp`, and anything else that uses ssh)
resolves and authenticates through `sft`. It finds `sft.exe` in `C:\Program Files (x86)\ScaleFT\bin` or
`%LOCALAPPDATA%\Apps\ScaleFT\bin`. Unlike the cmd script it can be run again: an existing stanza is
replaced instead of duplicated (the previous file is kept as `config.oktapam.bak`), so the path stays
correct after a move or upgrade. The file belongs to the account running the command, so after an
`-AllUsers` install each user runs `Set-OktaPamSshConfig` for themselves. It is skipped when run as
SYSTEM, for example from a deployment tool.

**Fleet enrollment** runs `sft fleet enroll --token-file <file>` after the install. Create the
token as a Client Enrollment Policy of type **Token** (Directory > Clients > Enrollment Policies);
see the [Okta documentation](https://help.okta.com/oie/en-us/content/topics/privileged-access/clients/pam-silent-client-enroll.htm).
The token is written to a temporary file readable only by SYSTEM and Administrators and deleted
straight afterwards, and it is masked in the log. Fleet enrollment is only available with `-AllUsers`.
A completed enrollment is recorded in `%ProgramData%\ScaleFT\fleet-enrollment.complete` so running the
command again (for example at every boot) does not enroll twice; use `-Reenroll` to force it.

An installed client is skipped unless you pass `-Upgrade`, `-ToolsVersion` or `-VersionsBehind`.
An upgrade never installs an older version; use `-Reinstall -ToolsVersion <x.y.z>` for that.

**URL handler.** `sft register-url-handler` registers the handler in each user's own registry hive, so one run
cannot cover everyone. After an `-AllUsers` install the module runs it for the account running the install and
writes `HKLM\SOFTWARE\Microsoft\Active Setup\Installed Components\OktaPAM-RegisterUrlHandler`. Windows runs that
command once for each user at their next logon, so a user who signs in for the first time later gets the handler
too, without any action from them. Each install or upgrade raises the entry's version so every user registers
again, and `Uninstall-OktaPamClient` removes the entry. Because Active Setup runs at logon, users who are signed in
during the install pick it up at their next logon, and a brief console window may flash while it runs.

**RDP screen size.** An `-AllUsers` install also runs `sft config rdp.screensize 1024x768` for each user, but only
once ever: for the account running the install, and through a second Active Setup entry
(`OktaPAM-ConfigRdpScreenSize`) for every other user at their first logon. Unlike the URL handler entry, this
entry's version is never raised, so a reinstall or upgrade does not run it again and a screen size a user chooses
later is kept. It is not applied for `-CurrentUser` installs.

Notes:

* With `-CurrentUser` from an elevated session the client is installed for the elevated account,
  which may not be the signed-in user, and a warning is logged.
* A per-user install does not need administrator rights, but Windows Installer can still refuse it for a
  standard user (error 1625). Windows Server editions only let standard users install managed (assigned or
  published) MSI packages by default, even on a server that is not in a domain, and the policy
  "Turn off Windows Installer" (`DisableMSI`) can set the same restriction elsewhere. In that case the install,
  upgrade and `-Reinstall` stop before downloading with a message saying so, and must be run from an elevated
  session. Administrators are exempt.
* Only the current user's own per-user install is reported as per user; a per-user install made by another
  user is reported as all users.
* After an `-AllUsers` install the module runs `sft register-url-handler` for the account running it, and adds an
  Active Setup entry so Windows runs it once for every other user at their first logon (see below).
* `Register-OktaPamScheduledTask` only schedules the server tools install, not the client.

## What's New

### 0.3.0

* New `Install-OktaPamClient` installs the sft client (ScaleFT Client Tools) for the current user (the default, or `-CurrentUser`) or for all users (`-AllUsers`), with the same signature, size and SHA3-512 checks, `-Upgrade`, `-ToolsVersion`, `-VersionsBehind` and `-Reinstall` options as the server install
* `-FleetEnrollmentToken` fleet enrolls the client after an all-users install (`sft fleet enroll --token-file`); the token file is access-restricted, deleted afterwards and masked in the log
* `-ConfigureSsh` (and the standalone `Set-OktaPamSshConfig`) adds the sft `Match` stanza to `~/.ssh/config`, like `set-ssh-config.cmd` but safe to run again
* After an `-AllUsers` install the module runs `sft register-url-handler` and adds an Active Setup entry that runs it once for every other user at their first logon
* An `-AllUsers` install also runs `sft config rdp.screensize 1024x768` once ever for each user (for the installing account, and at first logon for everyone else through a second Active Setup entry whose version never changes)
* New `Get-OktaPamClientVersion` lists the available client versions (with their `-VersionsBehind` index) and marks the installed one and its scope; `-InstalledOnly` returns just the installed version
* `/list` on `OPA-Windows-Client-Installer.cmd` and `OPA-Windows-Server-Installer.cmd` prints the available versions and the installed one without installing anything
* New `Uninstall-OktaPamClient`
* The client is registered by Windows Installer under the name `ScaleFT` (the server is `ScaleFT Server Tools`), which the install checks missed; a per-user install also appears under HKLM Uninstall, so its scope is now taken from its `HKCU\SOFTWARE\Microsoft\Installer\Products` registration. `Get-OktaPamClientVersion`, the scope checks and `Uninstall-OktaPamClient` now see per-user and all-users clients (also in `OPA-Windows-Client-Installer.cmd`)
* The client install, upgrade, `-Reinstall` and `Uninstall-OktaPamClient` check before downloading or uninstalling whether Windows Installer would block a standard user (Windows Server default or `DisableMSI`), and say to use an elevated session instead of failing later with error 1625
* The server install no longer treats the client (or gateway) MSI as the server agent when it checks for an existing installation or uninstalls

### 0.2.3

* Fixed enrollment being reported as incomplete: `device.token` is now found in the `state` folder as well as the config folder, which fixes `Test-OktaPamEnrollment` and the post-install enrollment wait
* Fixed `Uninstall-OktaPamServerTools` and the install checks not finding the agent: the agent is now located through its service and the Uninstall registry key instead of a fixed `sftd.exe` path, and is uninstalled by product code
* `-Reenroll` / `Clear-OktaPamEnrollment` now only delete `device.token` and the enrollment flag instead of the whole state folder, which fixes the "in use" failure
* Running `Install-OktaPamServerTools` with no parameters or `-Help` prints a short usage instead of the full help
* `-ToolsVersion` must look like `1.100.2` and not be older than the minimum supported version; fixed the out-of-date example
* README: corrected the module install path and added a check for when `Get-Module -ListAvailable` shows nothing

### 0.2.2

* New `Get-OktaPamServerToolsVersion` lists the available versions (with their `-VersionsBehind` index) and marks the installed one; `-InstalledOnly` returns just the installed version
* Downloads are verified against the size and SHA3-512 published in `dull.json` (SHA3-512 needs PowerShell 7 on Windows 11 / Server 2025; otherwise a warning is logged and the Authenticode check applies)
* `-VersionsBehind` is limited to the releases `dull.json` publishes (the 5 newest); use `-ToolsVersion` for older ones
* Running `Install-OktaPamServerTools` with no parameters now prints usage instead of installing; `-Help` / `-h` does the same
* Parameters are no longer accepted positionally, so a stray argument can no longer end up in `enrollment.token`
* `-EnrollmentToken` is rejected if it starts with `-` or `/` or contains whitespace

### 0.2.1

* Writes `sftd.yaml` (`CanonicalName` and `BrokeredLoginGracePeriodInSeconds`) on first install; `-OverwriteConfig` regenerates it
* `Install-OktaPamServerTools` skips servers that are already enrolled, so it is safe to run repeatedly
* New `Install-OktaPamServerTools` switches: `-Reenroll`, `-Reinstall`, `-Upgrade`, `-VersionsBehind` and `-EnrollmentTimeoutSeconds`
* `-VersionsBehind <n>` installs the release n versions behind the latest, and an agent already at or above the target is never downgraded
* Waits for enrollment to complete and records an `enrollment.complete` flag
* Rejects a downloaded MSI that is too small to be real
* Logs to the console and `C:\sftd_bootstrap.log`
* New functions: `Uninstall-OktaPamServerTools`, `Clear-OktaPamEnrollment`, `Test-OktaPamEnrollment`, `Register-OktaPamScheduledTask` and `Unregister-OktaPamScheduledTask`
* Scheduled tasks run as local `NT AUTHORITY\SYSTEM`
* Behavior change: running with no parameters on an enrolled server no longer upgrades; use `-Upgrade`

### 0.1.1

* Updated to use new repository structure as of 2023Q1.
* Removed support for non-stable release trains
* Removed support for custom instances

