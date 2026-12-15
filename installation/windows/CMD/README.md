# Okta OPA Windows Installation Scripts (Command Shell)

**_These scripts are not supported by Okta, are experimental, and are not intended for production use.  No warranty is expressed or implied.  Please review and understand all scripts before using.  Use at your own risk._**

## Server Agent Installation

`OPA-Windows-Server-Installer.cmd` is a simple command shell script that installs, enrolls and upgrades the scaleft-server-tools.  It installs the latest version unless you pass `/version`.

Script usage:

```bash
cmd /c "curl -O https://raw.githubusercontent.com/Okta-PAM-Resource-Kit/scripts/refs/heads/main/installation/windows/CMD/OPA-Windows-Server-Installer.cmd"
cmd /c "OPA-Windows-Server-Installer.cmd /token:<enrollment_token>"
```

Options:

| Option | Meaning |
| --- | --- |
| `/token:<token>` | Enroll the agent with this token. Without a token the agent is installed but not enrolled. |
| `/version:<x.y.z>` | Install a specific version instead of the latest. Implies `/upgrade` on an enrolled server. |
| `/upgrade` | Upgrade an already enrolled agent to the latest version (or `/version`) and keep its enrollment. Does nothing if the installed version is already at or above the target. |
| `/reenroll` | Delete `device.token` and the enrollment flag so the server enrolls again. |
| `/reinstall` | Uninstall the agent first, then install it again. |
| `/list` | List the available agent versions and the installed one, then exit without installing anything. Only the 5 newest releases are listed, so use `/version` for an older one. |

To go back to an older version (a downgrade), use `/reinstall /version:<x.y.z>`.  `/upgrade` and `/version` alone never install a version older than the one already installed.

An enrolled server is skipped unless you pass `/upgrade`, `/version`, `/reenroll` or `/reinstall`, so the script is safe to run at every boot.

The downloaded MSI must have a valid Authenticode signature, and is checked against the size and SHA3-512 published in `dull.json`.  SHA3-512 needs PowerShell 7 on Windows 11 or Server 2025; elsewhere only the size is checked and a warning is logged.  An invalid signature, or a size or hash mismatch, stops the install.

## Client (sft) Installation

`OPA-Windows-Client-Installer.cmd` installs the sft client (ScaleFT Client Tools) for the current user or for all users, and can fleet enroll it and set up ssh.  It installs the latest version unless you pass `/version`.

Script usage:

```bash
cmd /c "curl -O https://raw.githubusercontent.com/Okta-PAM-Resource-Kit/scripts/refs/heads/main/installation/windows/CMD/OPA-Windows-Client-Installer.cmd"
cmd /c "OPA-Windows-Client-Installer.cmd"
```

Options:

| Option | Meaning |
| --- | --- |
| `/currentuser` | Install for the current user only. This is the default. |
| `/allusers` | Install for every user of the machine. Needs an elevated command prompt. |
| `/token:<token>` | Fleet enroll the client with this token (`sft fleet enroll --token-file`). Only available with `/allusers`. |
| `/ssh` | Add the sft `Match` stanza to the current user's `.ssh\config`, the same as `set-ssh-config.cmd`. |
| `/version:<x.y.z>` | Install a specific version instead of the latest. Implies `/upgrade` on an installed client. |
| `/upgrade` | Upgrade an installed client to the latest version (or `/version`). Does nothing if the installed version is already at or above the target. |
| `/reenroll` | Fleet enroll again even if the script already did. Needs `/token`. |
| `/reinstall` | Uninstall the client first, then install it again. Needed to switch between `/currentuser` and `/allusers`, or to go back to an older version. |
| `/list` | List the available client versions and the installed one, then exit without installing anything. Only the 5 newest releases are listed, so use `/version` for an older one. |

A per-user install needs no administrator rights, but Windows Installer can still refuse it for a standard user (error 1625).  Windows Server editions only let standard users install managed (assigned or published) MSI packages by default, even when the server is not in a domain, and the policy "Turn off Windows Installer" can set the same restriction elsewhere.  The script checks for this before it downloads the MSI or uninstalls anything, and stops with a message to run it from an elevated command prompt instead.  Administrators are exempt.

A machine must use one install scope or the other, never both, so the script stops if the client is already installed the other way.  An installed client is skipped unless you pass `/upgrade`, `/version` or `/reinstall`, so the script is safe to run repeatedly.  A completed fleet enrollment is recorded in `%ProgramData%\ScaleFT\fleet-enrollment.complete` and is not repeated unless you pass `/reenroll`.

The token is a Client Enrollment Policy of type Token, see the [Okta documentation](https://help.okta.com/oie/en-us/content/topics/privileged-access/clients/pam-silent-client-enroll.htm).  It is written to a temporary file that only SYSTEM and Administrators can read, and the file is deleted straight afterwards.

**URL handler.**  `sft register-url-handler` registers the handler for one user only.  After an `/allusers` install the script runs it for the account running the script, and adds an Active Setup entry (`HKLM\SOFTWARE\Microsoft\Active Setup\Installed Components\OktaPAM-RegisterUrlHandler`) so Windows runs the same command once for every other user at their first logon.  Users who are signed in during the install get it at their next logon.  Each install raises the entry's version so everyone registers again, and `/reinstall` removes the entry along with the old client.

**RDP screen size.**  `/allusers` also runs `sft config rdp.screensize 1024x768` for each user, but only once ever.  The script runs it for the account running the script and adds a second Active Setup entry (`OktaPAM-ConfigRdpScreenSize`) that runs it for every other user at their first logon.  Unlike the URL handler entry, this entry's version is never raised, so a reinstall or upgrade does not run it again, and a screen size a user chooses afterwards is kept.  It is not applied for `/currentuser` installs.

The downloaded MSI must have a valid Authenticode signature, and is checked against the size and SHA3-512 published in `dull.json`, as for the server script.

## Client ssh config update

`set-ssh-config.cmd` updates the user's local .ssh/config file with a match clause that uses openssh proxycommand to invoke sft automatically.  This allows a user to connect to a server without calling sft directly:

ssh <target_host>

This means that any app that uses SSH for transport should work natively.  For example, to SCP a file from a remote host to the current folder:

scp <target_host>:<target_file> .

Script usage:

```bash
cmd /c "curl -O https://raw.githubusercontent.com/Okta-PAM-Resource-Kit/scripts/refs/heads/main/installation/windows/CMD/set-ssh-config.cmd"
cmd /c "set-ssh-config.cmd"
```

The script can be run again safely.  An existing sft `Match` stanza is replaced instead of added a second time, so the path stays correct after sft is moved or reinstalled, and the previous file is kept as `config.oktapam.bak`.  `OPA-Windows-Client-Installer.cmd /ssh` does the same thing.
