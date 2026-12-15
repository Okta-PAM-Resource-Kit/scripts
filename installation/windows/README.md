# Okta OPA Installation Scripts for Windows

**_These scripts are not supported by Okta, are experimental, and are not intended for production use.  No warranty is expressed or implied.  Please review and understand all scripts before using.  Use at your own risk._**

There are two ways to install the Okta Privileged Access server agent (ServerTools) and client (ClientTools, `sft`) on Windows.  Both download the signed MSI from Okta, verify it, and install it.  Pick the one that suits how you work; you don't need both.

| | [PowerShell module](Powershell/README.md) | [Command shell scripts](CMD/README.md) |
| --- | --- | --- |
| Folder | `Powershell` | `CMD` |
| What you get | The `OktaPAM.PS` module with `Install-OktaPamServerTools` and `Install-OktaPamClient`, plus version listing and uninstall functions | Three scripts: `OPA-Windows-Server-Installer.cmd`, `OPA-Windows-Client-Installer.cmd` and `set-ssh-config.cmd` |
| Setup | Copy the module into the PowerShell module folder once | Download the script you need and run it, nothing to install |
| Choose it if | You want repeatable, scriptable installs, scheduled automatic upgrades, or to stay a few releases behind the latest | You want a quick one-off install, or to run a single command from a deployment tool without installing a module |
| Tested with | PowerShell 7 (Windows PowerShell 5.1 may need the execution policy changed, see its README) | Command Prompt, which calls PowerShell itself for downloads and checks |

Both options can:

* install, enroll, upgrade and reinstall the server agent
* install the client for the current user or for all users, with fleet enrollment and URL handler registration for all-users installs
* set up ssh to go through `sft`
* list the available versions

Only the PowerShell module can also schedule automatic upgrades (`Register-OktaPamScheduledTask`), install a release a set number of versions behind the latest (`-VersionsBehind`), and uninstall the server agent or client without reinstalling.

Installing the server agent, or the client for all users, needs an elevated (administrator) session in either option.  The client for the current user needs none, unless Windows Installer blocks standard users, which is the default on Windows Server editions; the scripts check for this and say so.  Upgrading or reinstalling the client then needs an elevated session too.
