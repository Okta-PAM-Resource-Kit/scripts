<#
.SYNOPSIS
    Diagnoses why the Okta Privileged Access client (ScaleFT Client Tools, sft) will not install
    or run on a Windows machine, with a focus on Group Policy and application control.

.DESCRIPTION
    Read-only by default. Collects and interprets:
      - who is running, elevation, domain membership, PowerShell language mode, profile redirection
      - Windows Installer policies (DisableMSI, DisableUserInstalls, AlwaysInstallElevated, ...)
      - Software Restriction Policies (default level, path rules that cover %LocalAppData%)
      - AppLocker effective policy, enforcement mode, and a per-file allow/deny test
      - WDAC / App Control for Business and Smart App Control state
      - what is already installed, where sft.exe is, whether it is signed and whether it runs
      - the MSI itself (signature, mark of the web, per-user capability) when -MsiPath is given
      - AppLocker, Code Integrity and MsiInstaller event log entries from the last 14 days
      - an existing msiexec verbose log (-MsiLog), mapped to known policy-block error codes

    Everything is written to a report folder (transcript, findings.csv, findings.json) so it can be
    sent to whoever manages the GPOs. Nothing is changed unless you pass -TryInstall.

    Works in Windows PowerShell 5.1 and PowerShell 7. Does not need elevation, but a few checks
    (effective GPO list, some policy keys) give more detail when run elevated.

    These scripts are not supported by Okta, are experimental, and are not intended for production
    use. No warranty is expressed or implied. Review and understand the script before using it.

.PARAMETER MsiPath
    A downloaded ScaleFT-<version>.msi to evaluate (signature, AppLocker decision, MSI properties).

.PARAMETER MsiLog
    An existing msiexec verbose log (/L*V) to analyze. If omitted, the newest log under %TEMP% that
    looks like an sft or ScaleFT install log is used, when one exists.

.PARAMETER TryInstall
    Runs a quiet per-user install of -MsiPath (the same way the installers in this repo do:
    msiexec /qn /i <msi>, no scope property), writes a verbose log, and analyzes it. Asks first.

.PARAMETER OutputDir
    Where the report is written. Defaults to %TEMP%\OPA-Client-Install-Diag-<timestamp>.

.EXAMPLE
    .\Test-OpaClientInstall.ps1

.EXAMPLE
    .\Test-OpaClientInstall.ps1 -MsiPath $env:USERPROFILE\Downloads\ScaleFT-1.118.1.msi -TryInstall
#>
[CmdletBinding()]
param(
    [string]$MsiPath,
    [string]$MsiLog,
    [switch]$TryInstall,
    [string]$OutputDir
)

$ErrorActionPreference = "Continue"
$script:Findings = New-Object System.Collections.Generic.List[object]
$script:DaysBack = 14

if (-not $OutputDir) {
    $OutputDir = Join-Path $env:TEMP ("OPA-Client-Install-Diag-" + (Get-Date -Format "yyyyMMdd-HHmmss"))
}
New-Item -ItemType Directory -Path $OutputDir -Force | Out-Null
try { Start-Transcript -Path (Join-Path $OutputDir "transcript.txt") -Force | Out-Null } catch { }

# ---------------------------------------------------------------------------------------------
# helpers
# ---------------------------------------------------------------------------------------------
function Add-Finding {
    param(
        [ValidateSet("OK", "INFO", "WARN", "FAIL")] [string]$Status,
        [string]$Area,
        [string]$Message,
        [string]$Hint = ""
    )
    $script:Findings.Add([pscustomobject]@{ Status = $Status; Area = $Area; Message = $Message; Hint = $Hint })
    $color = @{ OK = "Green"; INFO = "Gray"; WARN = "Yellow"; FAIL = "Red" }[$Status]
    Write-Host ("[{0,-4}] {1}: {2}" -f $Status, $Area, $Message) -ForegroundColor $color
    if ($Hint) { Write-Host ("       -> {0}" -f $Hint) -ForegroundColor DarkGray }
}

function Write-Section([string]$Title) {
    Write-Host ""
    Write-Host ("=== {0} ===" -f $Title) -ForegroundColor Cyan
}

function Get-RegValue([string]$Path, [string]$Name) {
    try {
        $item = Get-ItemProperty -Path $Path -Name $Name -ErrorAction Stop
        return $item.$Name
    } catch { return $null }
}

function Test-IsElevated {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    return ([Security.Principal.WindowsPrincipal]$id).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Get-RecentEvents([string]$LogName, [int[]]$Ids, [string]$ProviderName) {
    $filter = @{ LogName = $LogName; StartTime = (Get-Date).AddDays(-$script:DaysBack) }
    if ($Ids) { $filter.Id = $Ids }
    if ($ProviderName) { $filter.ProviderName = $ProviderName }
    try { return @(Get-WinEvent -FilterHashtable $filter -ErrorAction Stop) } catch { return @() }
}

function Test-RelevantText([string]$Text) {
    return ($Text -match "ScaleFT|sft\.exe|sft-|Okta|\\Apps\\|LocalAppData|AppData\\Local")
}

# ---------------------------------------------------------------------------------------------
# 1. context
# ---------------------------------------------------------------------------------------------
Write-Section "1. Context"
$elevated = Test-IsElevated
$cs = $null
try { $cs = Get-CimInstance Win32_ComputerSystem -ErrorAction Stop } catch { }
$os = $null
try { $os = Get-CimInstance Win32_OperatingSystem -ErrorAction Stop } catch { }

Add-Finding INFO "Context" ("User {0}, host {1}, PowerShell {2}" -f [Security.Principal.WindowsIdentity]::GetCurrent().Name, $env:COMPUTERNAME, $PSVersionTable.PSVersion)
if ($os) { Add-Finding INFO "Context" ("{0} build {1}" -f $os.Caption, $os.BuildNumber) }
if ($cs) {
    if ($cs.PartOfDomain) { Add-Finding INFO "Context" ("Domain joined: {0}" -f $cs.Domain) "GPOs from this domain can apply." }
    else { Add-Finding INFO "Context" "Not domain joined" "Domain GPOs do not apply. Local policy, Intune/MDM or third-party tools may." }
}
if ($elevated) { Add-Finding INFO "Context" "Running elevated" "Per-user install behavior is best reproduced from a NON-elevated prompt." }
else { Add-Finding INFO "Context" "Running as a standard (non-elevated) token" }

$mode = $ExecutionContext.SessionState.LanguageMode
if ($mode -ne "FullLanguage") {
    Add-Finding WARN "Context" "PowerShell language mode is $mode" "Constrained mode is set by WDAC or AppLocker script rules. It means application control is active on this machine."
} else {
    Add-Finding OK "Context" "PowerShell language mode is FullLanguage"
}

$localAppData = $env:LOCALAPPDATA
if ($localAppData -like "\\*") {
    Add-Finding WARN "Context" "LOCALAPPDATA is a network path: $localAppData" "Per-user installs to a UNC or redirected profile often fail (MSI cannot write, or execution from a share is blocked)."
} else {
    Add-Finding OK "Context" "LOCALAPPDATA is local: $localAppData"
}
try {
    $probe = Join-Path $localAppData ("opa-diag-" + [guid]::NewGuid().ToString("N") + ".tmp")
    Set-Content -Path $probe -Value "x" -ErrorAction Stop
    Remove-Item $probe -Force -ErrorAction SilentlyContinue
    Add-Finding OK "Context" "LOCALAPPDATA is writable by this user"
} catch {
    Add-Finding FAIL "Context" "Cannot write to LOCALAPPDATA: $($_.Exception.Message)" "A per-user install writes to %LOCALAPPDATA%\Apps\ScaleFT. Check NTFS permissions, profile redirection and EDR/DLP file blocking."
}

# ---------------------------------------------------------------------------------------------
# 2. Windows Installer policy
# ---------------------------------------------------------------------------------------------
Write-Section "2. Windows Installer policy"
$wiMachine = "HKLM:\SOFTWARE\Policies\Microsoft\Windows\Installer"
$wiUser = "HKCU:\SOFTWARE\Policies\Microsoft\Windows\Installer"
$gpoPath = "Computer Configuration > Policies > Administrative Templates > Windows Components > Windows Installer"

$disableMsi = Get-RegValue $wiMachine "DisableMSI"
if ($null -eq $disableMsi) { $disableMsi = Get-RegValue $wiUser "DisableMSI" }
if ($null -eq $disableMsi) { Add-Finding OK "Installer" "'Turn off Windows Installer' is not configured" }
elseif ($disableMsi -eq 0) { Add-Finding OK "Installer" "DisableMSI = 0 (never)" }
elseif ($disableMsi -eq 1) { Add-Finding FAIL "Installer" "DisableMSI = 1 (only for non-managed applications)" "Standard users cannot install an MSI that was not assigned or published by GPO. Path: $gpoPath > Turn off Windows Installer." }
elseif ($disableMsi -eq 2) { Add-Finding FAIL "Installer" "DisableMSI = 2 (always)" "All MSI installs are blocked. Path: $gpoPath > Turn off Windows Installer." }
else { Add-Finding WARN "Installer" "DisableMSI has unexpected value $disableMsi" }

$dui = Get-RegValue $wiMachine "DisableUserInstalls"
if ($null -eq $dui) { $dui = Get-RegValue $wiUser "DisableUserInstalls" }
if ($dui -eq 1) {
    Add-Finding FAIL "Installer" "DisableUserInstalls = 1" "'Prohibit User Installs' blocks per-user MSI installs, which is exactly how the client installs by default. Path: $gpoPath > Prohibit User Installs. Install per machine (ALLUSERS=1) from an elevated session, or get the policy exempted."
} elseif ($null -eq $dui) {
    Add-Finding OK "Installer" "'Prohibit User Installs' is not configured"
} else {
    Add-Finding OK "Installer" "DisableUserInstalls = $dui"
}

$aieM = Get-RegValue $wiMachine "AlwaysInstallElevated"
$aieU = Get-RegValue $wiUser "AlwaysInstallElevated"
if ($aieM -eq 1 -and $aieU -eq 1) {
    Add-Finding WARN "Installer" "AlwaysInstallElevated is enabled for both machine and user" "MSIs run as SYSTEM, so a 'per-user' install can land in the wrong profile or fail on ownership. This is also a known privilege-escalation setting that many security teams forbid."
} elseif ($aieM -eq 1 -or $aieU -eq 1) {
    Add-Finding INFO "Installer" "AlwaysInstallElevated set on one side only (machine=$aieM user=$aieU)" "It only takes effect when both are 1."
} else {
    Add-Finding OK "Installer" "AlwaysInstallElevated not enabled"
}

foreach ($n in "DisableMedia", "DisableBrowse", "DisablePatch", "DisableRollback", "SafeForScripting", "LimitSystemRestoreCheckpointing") {
    $v = Get-RegValue $wiMachine $n
    if ($null -ne $v) { Add-Finding INFO "Installer" "$n = $v (machine policy)" }
}

$svc = Get-Service -Name msiserver -ErrorAction SilentlyContinue
if ($svc) {
    Add-Finding INFO "Installer" ("Windows Installer service: {0}, start type {1}" -f $svc.Status, $svc.StartType) "It is normally 'Stopped / Manual' until an install starts."
    if ($svc.StartType -eq "Disabled") { Add-Finding FAIL "Installer" "Windows Installer service is Disabled" "MSI installs cannot run at all." }
} else {
    Add-Finding WARN "Installer" "Windows Installer service (msiserver) not found"
}

# ---------------------------------------------------------------------------------------------
# 3. Software Restriction Policies
# ---------------------------------------------------------------------------------------------
Write-Section "3. Software Restriction Policies"
$srp = "HKLM:\SOFTWARE\Policies\Microsoft\Windows\Safer\CodeIdentifiers"
if (Test-Path $srp) {
    $defLevel = Get-RegValue $srp "DefaultLevel"
    $levelName = @{ 0 = "Disallowed"; 131072 = "Basic User"; 262144 = "Unrestricted" }[[int]$defLevel]
    Add-Finding INFO "SRP" ("SRP is configured. DefaultLevel = {0} ({1}), PolicyScope = {2}, TransparentEnabled = {3}" -f $defLevel, $levelName, (Get-RegValue $srp "PolicyScope"), (Get-RegValue $srp "TransparentEnabled")) "Path: Computer Configuration > Policies > Windows Settings > Security Settings > Software Restriction Policies"
    if ($defLevel -eq 0) {
        Add-Finding WARN "SRP" "Default security level is Disallowed" "Everything not covered by an Unrestricted rule is blocked, including sft.exe in %LocalAppData%. Look for 1260 in the MSI log."
    }
    $levelMap = @{ "0" = "Disallowed"; "131072" = "Basic User"; "262144" = "Unrestricted" }
    foreach ($lv in "0", "131072", "262144") {
        $pathsKey = Join-Path $srp "$lv\Paths"
        if (-not (Test-Path $pathsKey)) { continue }
        foreach ($rule in Get-ChildItem $pathsKey -ErrorAction SilentlyContinue) {
            $item = Get-RegValue $rule.PSPath "ItemData"
            if (-not $item) { continue }
            $expanded = [Environment]::ExpandEnvironmentVariables([string]$item)
            Add-Finding INFO "SRP" ("Path rule [{0}]: {1}" -f $levelMap[$lv], $item)
            $coversLocal = $false
            if ($localAppData -and $expanded) {
                $e = $expanded.TrimEnd("*", "\")
                if ($localAppData -like ($e + "*")) { $coversLocal = $true }
            }
            if ($coversLocal -and $lv -eq "0") {
                Add-Finding FAIL "SRP" "A Disallowed path rule covers LOCALAPPDATA ($item)" "sft.exe under %LOCALAPPDATA%\Apps\ScaleFT\bin will be blocked. Add an Unrestricted path rule for it, or install per machine under Program Files."
            }
        }
    }
} else {
    Add-Finding OK "SRP" "No Software Restriction Policies configured"
}

# ---------------------------------------------------------------------------------------------
# 4. AppLocker
# ---------------------------------------------------------------------------------------------
Write-Section "4. AppLocker"
$appId = Get-Service -Name AppIDSvc -ErrorAction SilentlyContinue
if ($appId) { Add-Finding INFO "AppLocker" ("Application Identity service: {0}, start type {1}" -f $appId.Status, $appId.StartType) "AppLocker rules are only enforced while this service runs." }

$alPolicy = $null
$alXml = $null
if (Get-Command Get-AppLockerPolicy -ErrorAction SilentlyContinue) {
    try {
        $alXml = Get-AppLockerPolicy -Effective -Xml -ErrorAction Stop
        $alPolicy = Get-AppLockerPolicy -Effective -ErrorAction Stop
    } catch {
        Add-Finding WARN "AppLocker" "Could not read the effective AppLocker policy: $($_.Exception.Message)"
    }
} else {
    Add-Finding INFO "AppLocker" "AppLocker PowerShell cmdlets not available on this edition of Windows"
}

$alEnforced = $false
if ($alXml) {
    try {
        [xml]$x = $alXml
        $collections = @($x.AppLockerPolicy.RuleCollection)
        if (-not $collections -or $collections.Count -eq 0) {
            Add-Finding OK "AppLocker" "No AppLocker policy is applied to this user/machine"
        }
        foreach ($c in $collections) {
            $count = @($c.ChildNodes | Where-Object { $_.NodeType -eq "Element" }).Count
            $m = $c.EnforcementMode
            $st = "INFO"
            if ($m -eq "Enabled" -and $count -gt 0) { $st = "WARN"; $alEnforced = $true }
            Add-Finding $st "AppLocker" ("{0}: {1}, {2} rule(s)" -f $c.Type, $m, $count) "Path: Computer Configuration > Policies > Windows Settings > Security Settings > Application Control Policies > AppLocker"
        }
        # rules whose conditions mention LocalAppData / AppData
        foreach ($c in $collections) {
            foreach ($r in @($c.ChildNodes | Where-Object { $_.NodeType -eq "Element" })) {
                $name = $r.Name
                $txt = $r.OuterXml
                if ($txt -match "LOCALAPPDATA|APPDATA|USERPROFILE") {
                    Add-Finding INFO "AppLocker" ("{0} rule '{1}' ({2}) references a user-profile path" -f $c.Type, $name, $r.Action)
                }
            }
        }
    } catch {
        Add-Finding WARN "AppLocker" "Could not parse the AppLocker policy XML: $($_.Exception.Message)"
    }
    $alXml | Out-File -FilePath (Join-Path $OutputDir "applocker-effective-policy.xml") -Encoding utf8
}

# files to test against AppLocker
$candidateSft = @(
    (Join-Path $env:LOCALAPPDATA "Apps\ScaleFT\bin\sft.exe"),
    (Join-Path ${env:ProgramFiles(x86)} "ScaleFT\bin\sft.exe"),
    (Join-Path $env:ProgramFiles "ScaleFT\bin\sft.exe")
) | Where-Object { $_ -and (Test-Path $_) }

$testFiles = @()
$testFiles += $candidateSft
if ($MsiPath -and (Test-Path $MsiPath)) { $testFiles += (Resolve-Path $MsiPath).Path }

if ($alPolicy -and $testFiles.Count -gt 0 -and (Get-Command Test-AppLockerPolicy -ErrorAction SilentlyContinue)) {
    $me = [Security.Principal.WindowsIdentity]::GetCurrent().Name
    foreach ($f in $testFiles) {
        try {
            $res = Test-AppLockerPolicy -PolicyObject $alPolicy -Path $f -User $me -ErrorAction Stop
            $decision = $res.PolicyDecision
            $rule = $res.MatchingRule
            if ($decision -match "Denied") {
                Add-Finding FAIL "AppLocker" "$f -> $decision (rule: $rule)" "Add a publisher rule for the ScaleFT / Okta signing certificate, or a path rule for the install location."
            } else {
                Add-Finding OK "AppLocker" "$f -> $decision (rule: $rule)"
            }
        } catch {
            Add-Finding WARN "AppLocker" "Test-AppLockerPolicy failed for ${f}: $($_.Exception.Message)"
        }
    }
} elseif ($alEnforced -and $testFiles.Count -eq 0) {
    Add-Finding INFO "AppLocker" "AppLocker is enforcing, but no sft.exe or -MsiPath to test yet" "Re-run with -MsiPath <ScaleFT-x.y.z.msi> to get an allow/deny decision for the installer."
}

foreach ($spec in @(
    @{ Log = "Microsoft-Windows-AppLocker/MSI and Script"; Ids = 8006, 8007; Label = "MSI/Script" },
    @{ Log = "Microsoft-Windows-AppLocker/EXE and DLL"; Ids = 8003, 8004; Label = "EXE/DLL" })) {
    $evts = Get-RecentEvents $spec.Log $spec.Ids
    $rel = @($evts | Where-Object { Test-RelevantText $_.Message })
    if ($rel.Count -gt 0) {
        Add-Finding FAIL "AppLocker" ("{0} block/audit events mentioning ScaleFT or user-profile paths in the last {1} days: {2}" -f $spec.Label, $script:DaysBack, $rel.Count) "Event 8004/8007 = blocked, 8003/8006 = would be blocked (audit mode). Most recent shown below."
        $rel | Select-Object -First 5 | ForEach-Object {
            Write-Host ("       {0} id={1}: {2}" -f $_.TimeCreated, $_.Id, (($_.Message -split "`n")[0])) -ForegroundColor DarkGray
        }
    } elseif ($evts.Count -gt 0) {
        Add-Finding INFO "AppLocker" ("{0}: {1} block/audit events in the last {2} days, none mention ScaleFT" -f $spec.Label, $evts.Count, $script:DaysBack)
    } else {
        Add-Finding OK "AppLocker" ("{0}: no block/audit events in the last {1} days (or log not readable)" -f $spec.Label, $script:DaysBack)
    }
}

# ---------------------------------------------------------------------------------------------
# 5. WDAC / App Control for Business / Smart App Control
# ---------------------------------------------------------------------------------------------
Write-Section "5. WDAC / App Control for Business"
$dg = $null
try { $dg = Get-CimInstance -Namespace "root\Microsoft\Windows\DeviceGuard" -ClassName Win32_DeviceGuard -ErrorAction Stop } catch { }
$ciMap = @{ 0 = "Off"; 1 = "Audit mode"; 2 = "Enforced" }
if ($dg) {
    $kci = $dg.CodeIntegrityPolicyEnforcementStatus
    $uci = $dg.UsermodeCodeIntegrityPolicyEnforcementStatus
    Add-Finding INFO "WDAC" ("Kernel-mode policy: {0}; user-mode policy: {1}" -f $ciMap[[int]$kci], $ciMap[[int]$uci])
    if ($uci -eq 2) {
        Add-Finding WARN "WDAC" "User-mode code integrity is ENFORCED" "Only binaries allowed by the WDAC policy will run. The ScaleFT/Okta signer must be in the policy. Check the CodeIntegrity log below for the blocked file."
    } elseif ($uci -eq 1) {
        Add-Finding INFO "WDAC" "User-mode code integrity is in AUDIT mode" "Nothing is blocked yet, but the log shows what would be."
    } else {
        Add-Finding OK "WDAC" "No user-mode code integrity policy enforced"
    }
} else {
    Add-Finding INFO "WDAC" "Device Guard / WDAC status not available via WMI on this system"
}

$sac = Get-RegValue "HKLM:\SYSTEM\CurrentControlSet\Control\CI\Policy" "VerifiedAndReputablePolicyState"
if ($null -ne $sac) {
    $sacName = @{ 0 = "Off"; 1 = "On (enforced)"; 2 = "Evaluation" }[[int]$sac]
    if ($sac -eq 1) {
        Add-Finding WARN "WDAC" "Smart App Control is $sacName" "Smart App Control blocks unsigned or low-reputation binaries and cannot be exempted per app. It can only be turned off (not back on) in Windows Security."
    } else {
        Add-Finding INFO "WDAC" "Smart App Control: $sacName"
    }
}

$ciEvents = Get-RecentEvents "Microsoft-Windows-CodeIntegrity/Operational" @(3076, 3077, 3033, 3034)
$ciRel = @($ciEvents | Where-Object { Test-RelevantText $_.Message })
if ($ciRel.Count -gt 0) {
    Add-Finding FAIL "WDAC" ("Code Integrity events mentioning ScaleFT or user-profile paths in the last {0} days: {1}" -f $script:DaysBack, $ciRel.Count) "3077 = blocked by policy, 3076 = would be blocked (audit), 3033/3034 = DLL signing level not met."
    $ciRel | Select-Object -First 5 | ForEach-Object {
        Write-Host ("       {0} id={1}: {2}" -f $_.TimeCreated, $_.Id, (($_.Message -split "`n")[0])) -ForegroundColor DarkGray
    }
} elseif ($ciEvents.Count -gt 0) {
    Add-Finding INFO "WDAC" ("{0} Code Integrity block/audit events in the last {1} days, none mention ScaleFT" -f $ciEvents.Count, $script:DaysBack)
} else {
    Add-Finding OK "WDAC" "No Code Integrity block/audit events in the last $($script:DaysBack) days (or log not readable)"
}

# ---------------------------------------------------------------------------------------------
# 6. What is installed, and does it run
# ---------------------------------------------------------------------------------------------
Write-Section "6. Installed state"
$uninstallRoots = @(
    @{ Path = "HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall"; Scope = "CurrentUser" },
    @{ Path = "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall"; Scope = "AllUsers" },
    @{ Path = "HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall"; Scope = "AllUsers (x86)" }
)
$installed = @()
foreach ($r in $uninstallRoots) {
    if (-not (Test-Path $r.Path)) { continue }
    foreach ($k in Get-ChildItem $r.Path -ErrorAction SilentlyContinue) {
        $p = Get-ItemProperty $k.PSPath -ErrorAction SilentlyContinue
        if ($p.DisplayName -like "*ScaleFT*" -or $p.DisplayName -like "*Okta Privileged Access*") {
            $installed += [pscustomobject]@{ Name = $p.DisplayName; Version = $p.DisplayVersion; Scope = $r.Scope }
        }
    }
}
if ($installed.Count -gt 0) {
    foreach ($i in $installed) { Add-Finding INFO "Install" ("Registered: {0} {1} [{2}]" -f $i.Name, $i.Version, $i.Scope) }
} else {
    Add-Finding INFO "Install" "No ScaleFT / Okta Privileged Access product is registered for this user or machine"
}

if ($candidateSft.Count -eq 0) {
    Add-Finding INFO "Install" "sft.exe not found in the standard locations" "Per user: %LOCALAPPDATA%\Apps\ScaleFT\bin. All users: Program Files (x86)\ScaleFT\bin."
    if ($installed.Count -gt 0) {
        Add-Finding WARN "Install" "A product is registered but sft.exe is missing" "A partial install, an EDR quarantine, or a per-user install made under a different account (for example SYSTEM from a deployment tool)."
    }
} else {
    foreach ($sft in $candidateSft) {
        Add-Finding OK "Install" "Found $sft"
        $sig = Get-AuthenticodeSignature -FilePath $sft -ErrorAction SilentlyContinue
        if ($sig) {
            $subj = ""
            if ($sig.SignerCertificate) { $subj = $sig.SignerCertificate.Subject }
            if ($sig.Status -eq "Valid") { Add-Finding OK "Install" "sft.exe signature Valid: $subj" }
            else { Add-Finding WARN "Install" "sft.exe signature is $($sig.Status): $($sig.StatusMessage)" "A publisher allow rule in AppLocker/WDAC needs a valid signature to match." }
        }
        try {
            $out = & $sft --version 2>&1
            Add-Finding OK "Install" ("Executed: sft --version -> {0}" -f (($out | Out-String).Trim()))
        } catch {
            Add-Finding FAIL "Install" "Could not execute sft.exe: $($_.Exception.Message)" "'blocked by group policy', 'Access is denied' or a hash/signature error here means AppLocker, SRP, WDAC or EDR is stopping execution, not the installer."
        }
    }
}

# ---------------------------------------------------------------------------------------------
# 7. The MSI
# ---------------------------------------------------------------------------------------------
if ($MsiPath) {
    Write-Section "7. MSI file"
    if (-not (Test-Path $MsiPath)) {
        Add-Finding FAIL "MSI" "MsiPath does not exist: $MsiPath"
    } else {
        $MsiPath = (Resolve-Path $MsiPath).Path
        $fi = Get-Item $MsiPath
        Add-Finding INFO "MSI" ("{0}, {1:N0} bytes" -f $MsiPath, $fi.Length)
        try { Add-Finding INFO "MSI" ("SHA256 {0}" -f (Get-FileHash -Algorithm SHA256 -Path $MsiPath).Hash) } catch { }

        $sig = Get-AuthenticodeSignature -FilePath $MsiPath
        if ($sig.Status -eq "Valid") { Add-Finding OK "MSI" "Authenticode signature Valid: $($sig.SignerCertificate.Subject)" }
        else { Add-Finding FAIL "MSI" "Authenticode signature is $($sig.Status): $($sig.StatusMessage)" "AppLocker's default Windows Installer rule lets standard users run only digitally signed MSIs. Re-download rather than repackaging." }

        $zone = $null
        try { $zone = Get-Content -Path $MsiPath -Stream Zone.Identifier -ErrorAction Stop } catch { }
        if ($zone) { Add-Finding WARN "MSI" "File carries Mark of the Web (Zone.Identifier)" "Some SmartScreen/EDR policies block or prompt on these. Unblock-File can clear it if policy allows." }
        else { Add-Finding OK "MSI" "No Mark of the Web" }

        $wi = $null
        try {
            $wi = New-Object -ComObject WindowsInstaller.Installer
            $db = $wi.GetType().InvokeMember("OpenDatabase", "InvokeMethod", $null, $wi, @($MsiPath, 0))
            $props = @{}
            $view = $db.GetType().InvokeMember("OpenView", "InvokeMethod", $null, $db, @("SELECT Property, Value FROM Property"))
            $view.GetType().InvokeMember("Execute", "InvokeMethod", $null, $view, $null) | Out-Null
            while ($true) {
                $rec = $view.GetType().InvokeMember("Fetch", "InvokeMethod", $null, $view, $null)
                if ($null -eq $rec) { break }
                $props[$rec.GetType().InvokeMember("StringData", "GetProperty", $null, $rec, @(1))] = $rec.GetType().InvokeMember("StringData", "GetProperty", $null, $rec, @(2))
            }
            $view.GetType().InvokeMember("Close", "InvokeMethod", $null, $view, $null) | Out-Null
            foreach ($n in "ProductName", "ProductVersion", "Manufacturer", "ALLUSERS", "MSIINSTALLPERUSER") {
                if ($props.ContainsKey($n)) { Add-Finding INFO "MSI" ("Property {0} = {1}" -f $n, $props[$n]) }
            }
            if (-not $props.ContainsKey("ALLUSERS") -and -not $props.ContainsKey("MSIINSTALLPERUSER")) {
                Add-Finding INFO "MSI" "MSI sets neither ALLUSERS nor MSIINSTALLPERUSER" "With no scope property it installs per user for a standard user, and per machine when launched elevated."
            }
        } catch {
            Add-Finding INFO "MSI" "Could not read MSI properties: $($_.Exception.Message)"
        } finally {
            if ($wi) { [void][Runtime.InteropServices.Marshal]::ReleaseComObject($wi) }
        }
    }
}

# ---------------------------------------------------------------------------------------------
# 8. MsiInstaller events
# ---------------------------------------------------------------------------------------------
Write-Section "8. Recent MsiInstaller events"
$msiEvents = Get-RecentEvents "Application" $null "MsiInstaller"
$msiRel = @($msiEvents | Where-Object { $_.Message -match "ScaleFT" })
if ($msiRel.Count -gt 0) {
    foreach ($e in ($msiRel | Select-Object -First 8)) {
        $st = "INFO"
        if ($e.Id -eq 11708) { $st = "FAIL" }
        if ($e.Id -eq 11707) { $st = "OK" }
        Add-Finding $st "MsiInstaller" ("{0} id={1}: {2}" -f $e.TimeCreated, $e.Id, (($e.Message -split "`n")[0]))
    }
} else {
    Add-Finding INFO "MsiInstaller" "No ScaleFT MsiInstaller events in the last $($script:DaysBack) days (or the log is not readable by this user)"
}

# ---------------------------------------------------------------------------------------------
# 9. Optional install attempt, then log analysis
# ---------------------------------------------------------------------------------------------
$logToAnalyze = $null
if ($TryInstall) {
    Write-Section "9a. Install attempt"
    if (-not $MsiPath -or -not (Test-Path $MsiPath)) {
        Add-Finding FAIL "TryInstall" "-TryInstall needs a valid -MsiPath"
    } else {
        if ($elevated) {
            Add-Finding WARN "TryInstall" "This session is elevated, so the MSI will install per machine, not per user" "Open a normal (non-admin) PowerShell to reproduce the user's experience."
        }
        $answer = Read-Host "Run 'msiexec /qn /i $MsiPath' as $env:USERNAME now? This installs software. (y/N)"
        if ($answer -match "^(y|yes)$") {
            $logToAnalyze = Join-Path $OutputDir "msiexec-install.log"
            $p = Start-Process -FilePath "msiexec.exe" -ArgumentList @("/qn", "/i", "`"$MsiPath`"", "/L*V", "`"$logToAnalyze`"") -Wait -PassThru
            $codeText = @{ 0 = "success"; 1602 = "user cancelled"; 1603 = "fatal error"; 1618 = "another install in progress"; 1619 = "package could not be opened"; 1620 = "package invalid"; 1625 = "blocked by system policy"; 1638 = "another version already installed"; 3010 = "success, reboot required" }[$p.ExitCode]
            if (-not $codeText) { $codeText = "see the log" }
            $st = "FAIL"
            if ($p.ExitCode -in 0, 3010) { $st = "OK" }
            Add-Finding $st "TryInstall" ("msiexec exit code {0} ({1})" -f $p.ExitCode, $codeText)
        } else {
            Add-Finding INFO "TryInstall" "Skipped by user"
        }
    }
}

if (-not $logToAnalyze) {
    if ($MsiLog -and (Test-Path $MsiLog)) { $logToAnalyze = (Resolve-Path $MsiLog).Path }
    elseif (-not $MsiLog) {
        $auto = Get-ChildItem -Path $env:TEMP -Filter "*.log" -ErrorAction SilentlyContinue |
            Where-Object { $_.Name -match "sft|scaleft|msi" } |
            Sort-Object LastWriteTime -Descending | Select-Object -First 1
        if ($auto) { $logToAnalyze = $auto.FullName }
    } else {
        Add-Finding WARN "MsiLog" "-MsiLog not found: $MsiLog"
    }
}

if ($logToAnalyze) {
    Write-Section "9. MSI log analysis"
    Add-Finding INFO "MsiLog" "Analyzing $logToAnalyze"
    $text = $null
    try { $text = Get-Content -Path $logToAnalyze -Raw -ErrorAction Stop } catch { }
    if (-not $text) {
        # msiexec writes UTF-16 on some builds
        try { $text = Get-Content -Path $logToAnalyze -Raw -Encoding Unicode -ErrorAction Stop } catch { }
    }
    if ($text) {
        $patterns = @(
            @{ Rx = "Error 1625|forbidden by system policy"; St = "FAIL"; Msg = "1625: installation blocked by system policy"; Hint = "Windows Installer policy (DisableMSI / DisableUserInstalls) or AppLocker's Windows Installer rules. See sections 2 and 4." },
            @{ Rx = "Error 1260|blocked by Group Policy|Software Restriction"; St = "FAIL"; Msg = "1260: blocked by Software Restriction Policy"; Hint = "An SRP rule disallows the MSI or a file it runs. See section 3." },
            @{ Rx = "Error 1925|do not have sufficient privileges"; St = "FAIL"; Msg = "1925: insufficient privileges to complete the installation for all users"; Hint = "The package was run per machine (ALLUSERS=1) without elevation. Use the per-user path or run elevated." },
            @{ Rx = "DisableUserInstalls|User installs are disabled|per-user installs"; St = "FAIL"; Msg = "Log references the per-user install restriction"; Hint = "'Prohibit User Installs' is in effect." },
            @{ Rx = "Error 1603|Return value 3"; St = "WARN"; Msg = "1603 / Return value 3: fatal error during installation"; Hint = "Search the log upward from this line for the first 'Error' or custom action failure." },
            @{ Rx = "Error 1619|Error 1620"; St = "FAIL"; Msg = "1619/1620: package could not be opened"; Hint = "Path is not readable (share or redirected folder), or the file is corrupt or blocked by EDR." },
            @{ Rx = "Error 2203|Error 1303|Error 1308|Error 1327"; St = "FAIL"; Msg = "2203/1303/1308/1327: file system or drive access problem"; Hint = "Cannot read/write a path the installer needs. Check TEMP and LOCALAPPDATA permissions and redirection." },
            @{ Rx = "Error 1618"; St = "WARN"; Msg = "1618: another installation is already in progress"; Hint = "Wait for the other install or reboot." },
            @{ Rx = "Error 1638"; St = "WARN"; Msg = "1638: another version of this product is already installed"; Hint = "Uninstall the existing client or use the installers' reinstall option." },
            @{ Rx = "Installation success or error status: 0"; St = "OK"; Msg = "Log ends with success status 0"; Hint = "" }
        )
        $hit = $false
        foreach ($pt in $patterns) {
            $m = [regex]::Matches($text, $pt.Rx, "IgnoreCase")
            if ($m.Count -gt 0) {
                $hit = $true
                Add-Finding $pt.St "MsiLog" ("{0} (x{1})" -f $pt.Msg, $m.Count) $pt.Hint
            }
        }
        foreach ($n in "ALLUSERS", "MSIINSTALLPERUSER", "Privileged", "Elevated", "Client-side and UI is none") {
            $ml = [regex]::Matches($text, "(?m)^.*\b$n\b.*$") | Select-Object -First 2
            foreach ($l in $ml) { Add-Finding INFO "MsiLog" ($l.Value.Trim()) }
        }
        if (-not $hit) { Add-Finding INFO "MsiLog" "No known policy-block error codes found in the log" }
    } else {
        Add-Finding WARN "MsiLog" "Log is empty or could not be read"
    }
} else {
    Add-Finding INFO "MsiLog" "No MSI log to analyze" "Capture one with: msiexec /i <file>.msi /L*V install.log   then re-run with -MsiLog install.log"
}

# ---------------------------------------------------------------------------------------------
# 10. GPO report (best effort)
# ---------------------------------------------------------------------------------------------
Write-Section "10. Applied GPOs"
try {
    $gpOut = Join-Path $OutputDir "gpresult.html"
    & gpresult.exe /h $gpOut /f 2>&1 | Out-Null
    if (Test-Path $gpOut) {
        Add-Finding INFO "GPO" "Saved full resultant-set report: $gpOut" "Search it for Windows Installer, AppLocker, Software Restriction and Device Guard. Run elevated for the Computer section."
    }
} catch {
    Add-Finding INFO "GPO" "gpresult not available: $($_.Exception.Message)"
}

# ---------------------------------------------------------------------------------------------
# summary
# ---------------------------------------------------------------------------------------------
Write-Section "Summary"
$script:Findings | Export-Csv -Path (Join-Path $OutputDir "findings.csv") -NoTypeInformation -Encoding UTF8
$script:Findings | ConvertTo-Json -Depth 3 | Out-File -FilePath (Join-Path $OutputDir "findings.json") -Encoding utf8

$fails = @($script:Findings | Where-Object { $_.Status -eq "FAIL" })
$warns = @($script:Findings | Where-Object { $_.Status -eq "WARN" })
Write-Host ("{0} FAIL, {1} WARN" -f $fails.Count, $warns.Count)
if ($fails.Count -gt 0) {
    Write-Host "`nLikely blockers:" -ForegroundColor Red
    $fails | ForEach-Object { Write-Host (" - [{0}] {1}" -f $_.Area, $_.Message) -ForegroundColor Red }
}
if ($warns.Count -gt 0) {
    Write-Host "`nWorth a look:" -ForegroundColor Yellow
    $warns | ForEach-Object { Write-Host (" - [{0}] {1}" -f $_.Area, $_.Message) -ForegroundColor Yellow }
}
if ($fails.Count -eq 0 -and $warns.Count -eq 0) {
    Write-Host "No policy blockers found on this machine. If the install still fails, capture an MSI log and re-run with -MsiLog." -ForegroundColor Green
}
Write-Host "`nReport folder: $OutputDir"
try { Stop-Transcript | Out-Null } catch { }
