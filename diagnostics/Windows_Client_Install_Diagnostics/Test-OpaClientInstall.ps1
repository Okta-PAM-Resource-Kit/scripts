<#
.SYNOPSIS
    Works out which policies would stop a standard (non-admin) user installing or running the Okta
    Privileged Access client (ScaleFT Client Tools, sft) on this Windows machine.

.DESCRIPTION
    Static analysis only. It never installs anything and never reads install logs. It reads and
    interprets:
      - the Group Policy resultant set (gpresult XML): applied GPOs, and the Windows Installer,
        run-restriction, AppLocker, Software Restriction and App Control settings they deliver
      - Windows Installer policy in the registry (DisableMSI, DisableUserInstalls,
        AlwaysInstallElevated), machine and user, plus the Intune/MDM copy of those settings
      - Software Restriction Policies (machine and user), evaluated against the per-user sft.exe
        location the way Windows does it (most specific path rule wins)
      - the effective AppLocker policy, enforcement per rule collection, and whether any allow
        rule could cover a per-user sft.exe or a signed MSI
      - "Run only / Don't run specified Windows applications" lists
      - WDAC / App Control for Business and Smart App Control state
      - AppLocker and Code Integrity block / audit events from the last 14 days
      - what is already installed, and whether sft.exe is signed and runs
      - the downloaded MSI itself (signature, mark of the web, install scope) when -MsiPath is given

    Everything is written to a report folder (transcript, findings.csv, findings.json, the gpresult
    files, the AppLocker policy) so it can be sent to whoever manages the GPOs.

    Works in Windows PowerShell 5.1 and PowerShell 7. Run it as the affected user from a normal
    (non-elevated) session. Elevation is not needed: policy registry keys are readable by standard
    users. gpresult may only return the user half of the GPO data without elevation; the registry
    checks still show the effective machine policy.

    These scripts are not supported by Okta, are experimental, and are not intended for production
    use. No warranty is expressed or implied. Review and understand the script before using it.

.PARAMETER MsiPath
    A downloaded ScaleFT-<version>.msi to evaluate (signature, AppLocker and SRP decision, scope).

.PARAMETER GpResultXml
    An existing gpresult XML file (gpresult /x file.xml /f) to analyze instead of running gpresult.
    Useful for a report collected on another machine.

.PARAMETER OutputDir
    Where the report is written. Defaults to %TEMP%\OPA-Client-Install-Diag-<timestamp>.

.EXAMPLE
    .\Test-OpaClientInstall.ps1

.EXAMPLE
    .\Test-OpaClientInstall.ps1 -MsiPath $env:USERPROFILE\Downloads\ScaleFT-1.118.1.msi

.EXAMPLE
    .\Test-OpaClientInstall.ps1 -GpResultXml C:\Temp\gp.xml
#>
[CmdletBinding()]
param(
    [string]$MsiPath,
    [string]$GpResultXml,
    [string]$OutputDir
)

$ErrorActionPreference = "Continue"
$script:Findings = New-Object System.Collections.Generic.List[object]
$script:DaysBack = 14

if (-not $OutputDir) {
    $OutputDir = Join-Path ([IO.Path]::GetTempPath()) ("OPA-Client-Install-Diag-" + (Get-Date -Format "yyyyMMdd-HHmmss"))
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
    try {
        $id = [Security.Principal.WindowsIdentity]::GetCurrent()
        return ([Security.Principal.WindowsPrincipal]$id).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    } catch { return $false }
}

function Get-RecentEvents([string]$LogName, [int[]]$Ids) {
    $filter = @{ LogName = $LogName; StartTime = (Get-Date).AddDays(-$script:DaysBack) }
    if ($Ids) { $filter.Id = $Ids }
    try { return @(Get-WinEvent -FilterHashtable $filter -MaxEvents 500 -ErrorAction Stop) } catch { return @() }
}

# only things that are clearly about this client count as a blocker
function Test-ScaleFtText([string]$Text) {
    return ($Text -match "ScaleFT|sft\.exe|Okta Privileged")
}

function Get-ChildText($Node, [string]$Name) {
    if (-not $Node) { return $null }
    $n = $Node.SelectSingleNode("*[local-name()='$Name']")
    if ($n) { return $n.InnerText.Trim() }
    return $null
}

function ConvertTo-Bool($Text) { return ($Text -match "^(true|1)$") }

# ---------------------------------------------------------------------------------------------
# 1. context
# ---------------------------------------------------------------------------------------------
Write-Section "1. Context"
$elevated = Test-IsElevated
$cs = $null
try { $cs = Get-CimInstance Win32_ComputerSystem -ErrorAction Stop } catch { }
$os = $null
try { $os = Get-CimInstance Win32_OperatingSystem -ErrorAction Stop } catch { }

$whoami = $env:USERNAME
try { $whoami = [Security.Principal.WindowsIdentity]::GetCurrent().Name } catch { }
Add-Finding INFO "Context" ("User {0}, host {1}, PowerShell {2}" -f $whoami, $env:COMPUTERNAME, $PSVersionTable.PSVersion)
if ($os) { Add-Finding INFO "Context" ("{0} build {1}" -f $os.Caption, $os.BuildNumber) }
if ($cs) {
    if ($cs.PartOfDomain) { Add-Finding INFO "Context" ("Domain joined: {0}" -f $cs.Domain) "Domain GPOs can apply." }
    else { Add-Finding INFO "Context" "Not domain joined" "Domain GPOs do not apply. Local policy, Intune/MDM or third-party tools may." }
}
if ($elevated) { Add-Finding WARN "Context" "Running elevated" "Administrators are exempt from several of these policies (Windows Installer, SRP, AppLocker). Re-run from a normal prompt as the affected user." }
else { Add-Finding OK "Context" "Running as a standard (non-elevated) token" }

$mode = $ExecutionContext.SessionState.LanguageMode
if ($mode -ne "FullLanguage") {
    Add-Finding WARN "Context" "PowerShell language mode is $mode" "Constrained mode is set by WDAC or AppLocker script rules. It means application control is active on this machine. Some checks below may be incomplete."
} else {
    Add-Finding OK "Context" "PowerShell language mode is FullLanguage"
}

$localAppData = $env:LOCALAPPDATA
if ($localAppData -like "\\*") {
    Add-Finding WARN "Context" "LOCALAPPDATA is a network path: $localAppData" "Per-user installs to a UNC or redirected profile often fail (MSI cannot write, or execution from a share is blocked)."
} elseif ($localAppData) {
    Add-Finding OK "Context" "LOCALAPPDATA is local: $localAppData"
}
$sftUserPath = $null
if ($localAppData) { $sftUserPath = Join-Path $localAppData "Apps\ScaleFT\bin\sft.exe" }

# ---------------------------------------------------------------------------------------------
# 2. Windows Installer policy (registry)
# ---------------------------------------------------------------------------------------------
Write-Section "2. Windows Installer policy"
$wiMachine = "HKLM:\SOFTWARE\Policies\Microsoft\Windows\Installer"
$wiUser = "HKCU:\SOFTWARE\Policies\Microsoft\Windows\Installer"
$gpoPath = "Computer Configuration > Policies > Administrative Templates > Windows Components > Windows Installer"

$disableMsi = Get-RegValue $wiMachine "DisableMSI"
if ($null -eq $disableMsi) { $disableMsi = Get-RegValue $wiUser "DisableMSI" }
if ($null -eq $disableMsi) {
    # Not configured: Windows Server editions then behave as "for non-managed applications only", even on a
    # server outside a domain, so a standard user can install only assigned or published MSI packages.
    if ($os -and $os.ProductType -ne 1) {
        if ($elevated) {
            Add-Finding WARN "Installer" "'Turn off Windows Installer' is not configured, and $($os.Caption) defaults to blocking standard-user MSI installs" "This is the Windows Server default, not a policy someone set. Administrators are exempt, so this elevated run is not blocked, but a standard user is (msiexec error 1625, 'Non-assigned apps are disabled for non-admin users'). Install from an elevated session, or set $gpoPath > Turn off Windows Installer to Never."
        } else {
            Add-Finding FAIL "Installer" "'Turn off Windows Installer' is not configured, and $($os.Caption) defaults to blocking standard-user MSI installs" "This is the Windows Server default, not a policy someone set: a standard user can install only assigned or published MSI packages (msiexec error 1625, 'Non-assigned apps are disabled for non-admin users'). Install from an elevated session, or set $gpoPath > Turn off Windows Installer to Never."
        }
    } else {
        Add-Finding OK "Installer" "'Turn off Windows Installer' is not configured"
    }
}
elseif ($disableMsi -eq 0) { Add-Finding OK "Installer" "DisableMSI = 0 (never)" }
elseif ($disableMsi -eq 1) { Add-Finding FAIL "Installer" "DisableMSI = 1 (only for non-managed applications)" "Standard users cannot install an MSI that was not assigned or published by GPO; administrators are exempt, so an elevated install still works. Path: $gpoPath > Turn off Windows Installer." }
elseif ($disableMsi -eq 2) { Add-Finding FAIL "Installer" "DisableMSI = 2 (always)" "All MSI installs are blocked. Path: $gpoPath > Turn off Windows Installer." }
else { Add-Finding WARN "Installer" "DisableMSI has unexpected value $disableMsi" }

$dui = Get-RegValue $wiMachine "DisableUserInstalls"
if ($null -eq $dui) { $dui = Get-RegValue $wiUser "DisableUserInstalls" }
if ($dui -eq 1) {
    Add-Finding FAIL "Installer" "DisableUserInstalls = 1" "'Prohibit User Installs' blocks per-user MSI installs, which is how the client installs by default. Path: $gpoPath > Prohibit User Installs. The client can still be installed for all users from an elevated session, or the policy can be exempted."
} elseif ($null -eq $dui) {
    Add-Finding OK "Installer" "'Prohibit User Installs' is not configured"
} else {
    Add-Finding OK "Installer" "DisableUserInstalls = $dui"
}

$aieM = Get-RegValue $wiMachine "AlwaysInstallElevated"
$aieU = Get-RegValue $wiUser "AlwaysInstallElevated"
if ($aieM -eq 1 -and $aieU -eq 1) {
    Add-Finding WARN "Installer" "AlwaysInstallElevated is enabled for both machine and user" "MSIs run as SYSTEM, so a per-user install can land in the wrong profile or fail on ownership. This is also a known privilege-escalation setting that many security teams forbid."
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
    if ($svc.StartType -eq "Disabled") { Add-Finding FAIL "Installer" "Windows Installer service is Disabled" "MSI installs cannot run at all." }
    else { Add-Finding OK "Installer" ("Windows Installer service start type is {0}" -f $svc.StartType) }
} else {
    Add-Finding WARN "Installer" "Windows Installer service (msiserver) not found"
}

# Intune / MDM copy of the same settings
$mdm = "HKLM:\SOFTWARE\Microsoft\PolicyManager\current\device\ApplicationManagement"
if (Test-Path $mdm) {
    $mdmProps = Get-ItemProperty $mdm -ErrorAction SilentlyContinue
    $names = @($mdmProps.PSObject.Properties | Where-Object { $_.Name -notmatch "^PS" -and $_.Name -notmatch "_(ProviderSet|WinningProvider)$" })
    foreach ($p in $names) {
        $st = "INFO"
        $hint = "MDM ApplicationManagement policy."
        if ($p.Name -eq "MSIAlwaysInstallWithElevatedPrivileges" -and $p.Value -eq 1) { $st = "WARN"; $hint = "Same as AlwaysInstallElevated." }
        if ($p.Name -eq "AllowAllTrustedApps" -and $p.Value -eq 0) { $st = "WARN"; $hint = "Sideloading of non-store apps is off; this does not affect MSI installs but shows a locked-down profile." }
        Add-Finding $st "Installer" ("MDM ApplicationManagement/{0} = {1}" -f $p.Name, $p.Value) $hint
    }
}

# ---------------------------------------------------------------------------------------------
# 3. Group Policy resultant set (gpresult XML)
# ---------------------------------------------------------------------------------------------
Write-Section "3. Group Policy resultant set"
$gpXmlPath = $null
if ($GpResultXml) {
    if (Test-Path $GpResultXml) { $gpXmlPath = (Resolve-Path $GpResultXml).Path; Add-Finding INFO "GPO" "Using supplied gpresult XML: $gpXmlPath" }
    else { Add-Finding FAIL "GPO" "-GpResultXml not found: $GpResultXml" }
} else {
    $out = Join-Path $OutputDir "gpresult.xml"
    $outHtml = Join-Path $OutputDir "gpresult.html"
    $userOnly = $false
    try {
        & gpresult.exe /x $out /f 2>&1 | Out-Null
        if (-not (Test-Path $out) -or (Get-Item $out).Length -eq 0) {
            & gpresult.exe /scope user /x $out /f 2>&1 | Out-Null
            $userOnly = $true
        }
        $htmlArgs = @("/h", $outHtml, "/f")
        if ($userOnly) { $htmlArgs = @("/scope", "user") + $htmlArgs }
        & gpresult.exe @htmlArgs 2>&1 | Out-Null
    } catch {
        Add-Finding WARN "GPO" "gpresult could not be run: $($_.Exception.Message)"
    }
    if ((Test-Path $out) -and (Get-Item $out).Length -gt 0) {
        $gpXmlPath = $out
        if ($userOnly) { Add-Finding WARN "GPO" "gpresult returned user-side data only" "Run elevated, or as a user allowed to read RSOP data, to include the Computer section. The registry checks in sections 2, 4, 5 and 6 still show effective machine policy." }
        Add-Finding INFO "GPO" "Saved gpresult.xml and gpresult.html in the report folder"
    } else {
        Add-Finding WARN "GPO" "No gpresult data was produced" "Run 'gpresult /x gp.xml /f' yourself and pass it with -GpResultXml."
    }
}

if ($gpXmlPath) {
    try {
        $gp = New-Object System.Xml.XmlDocument
        $gp.Load($gpXmlPath)
        $root = $gp.DocumentElement
        $genTime = $root.SelectSingleNode(".//*[local-name()='ReadTime']")
        if ($genTime) { Add-Finding INFO "GPO" ("Resultant set read at {0}" -f $genTime.InnerText) }

        foreach ($scopeName in "ComputerResults", "UserResults") {
            $label = $scopeName -replace "Results", ""
            $scope = $root.SelectSingleNode("*[local-name()='$scopeName']")
            if (-not $scope) {
                Add-Finding INFO "GPO" "$label scope: no data in this report"
                continue
            }
            $domainName = Get-ChildText $scope "Domain"
            $site = Get-ChildText $scope "Site"
            Add-Finding INFO "GPO" ("{0} scope: domain {1}, site {2}" -f $label, $domainName, $site)

            # GPO list
            $applied = @()
            foreach ($g in $scope.SelectNodes("*[local-name()='GPO']")) {
                $gname = Get-ChildText $g "Name"
                $isValid = ConvertTo-Bool (Get-ChildText $g "IsValid")
                $filterOk = ConvertTo-Bool (Get-ChildText $g "FilterAllowed")
                $denied = ConvertTo-Bool (Get-ChildText $g "AccessDenied")
                $enabled = ConvertTo-Bool (Get-ChildText $g "Enabled")
                $link = $g.SelectSingleNode("*[local-name()='Link']/*[local-name()='SOMPath']")
                $linkText = ""
                if ($link) { $linkText = $link.InnerText }
                if ($isValid -and $filterOk -and -not $denied -and $enabled) { $applied += $gname; Add-Finding INFO "GPO" ("{0} applied: {1} (linked at {2})" -f $label, $gname, $linkText) }
                else { Add-Finding INFO "GPO" ("{0} NOT applied: {1} (valid={2} filter={3} denied={4} enabled={5})" -f $label, $gname, $isValid, $filterOk, $denied, $enabled) }
            }
            if ($applied.Count -eq 0) { Add-Finding INFO "GPO" "$label scope: no GPOs applied" }

            # settings delivered by each extension
            foreach ($ed in $scope.SelectNodes("*[local-name()='ExtensionData']")) {
                $extName = Get-ChildText $ed "Name"
                $xml = $ed.OuterXml

                foreach ($engine in @(
                    @{ Rx = "AppLocker"; Text = "AppLocker policy"; Where = "Windows Settings > Security Settings > Application Control Policies > AppLocker" },
                    @{ Rx = "Software Restriction|SoftwareRestriction"; Text = "Software Restriction Policies"; Where = "Windows Settings > Security Settings > Software Restriction Policies" },
                    @{ Rx = "Code Integrity|Device Guard|Application Control for Business|Windows Defender Application Control"; Text = "App Control / WDAC / Device Guard settings"; Where = "Administrative Templates > System > Device Guard" })) {
                    if ($xml -match $engine.Rx) {
                        $who = if ($applied.Count -gt 0) { $applied -join "; " } else { "none listed" }
                        Add-Finding WARN "GPO" ("{0} scope delivers {1} (extension '{2}')" -f $label, $engine.Text, $extName) ("Look in: $($engine.Where). GPOs applied to this scope: $who. Details are in the registry/AppLocker sections below.")
                    }
                }

                foreach ($pol in $ed.SelectNodes(".//*[local-name()='Policy']")) {
                    $pname = Get-ChildText $pol "Name"
                    $state = Get-ChildText $pol "State"
                    $cat = Get-ChildText $pol "Category"
                    if (-not $pname) { continue }

                    $detail = @()
                    foreach ($c in $pol.SelectNodes(".//*[local-name()='DropDownList' or local-name()='EditText' or local-name()='ListBox' or local-name()='Numeric' or local-name()='CheckBox']")) {
                        $v = $c.SelectSingleNode(".//*[local-name()='Value']")
                        $cname = Get-ChildText $c "Name"
                        if ($v) { $detail += ("{0}: {1}" -f $cname, ($v.InnerText -replace "\s+", " ").Trim()) }
                        else { $detail += ("{0}: {1}" -f $cname, (Get-ChildText $c "State")) }
                    }
                    $detailText = ($detail -join "; ")
                    $gpoOfPolicy = $pol.SelectSingleNode(".//*[local-name()='GPO']/*[local-name()='Name']")
                    $src = ""
                    if ($gpoOfPolicy) { $src = " (GPO: " + $gpoOfPolicy.InnerText + ")" }

                    $isEnabled = ($state -eq "Enabled")
                    $line = "{0} policy '{1}': {2}{3}{4}" -f $label, $pname, $state, $(if ($detailText) { " [" + $detailText + "]" } else { "" }), $src

                    if ($pname -match "^Turn off Windows Installer$") {
                        if ($isEnabled -and $detailText -notmatch "Never") { Add-Finding FAIL "GPO" $line "Blocks standard users from running MSIs. Set it to Never, or exclude the affected users." }
                        else { Add-Finding OK "GPO" $line }
                    } elseif ($pname -match "Prohibit User Installs") {
                        if ($isEnabled -and $detailText -match "Prohibit") { Add-Finding FAIL "GPO" $line "Per-user MSI installs are blocked." }
                        elseif ($isEnabled) { Add-Finding WARN "GPO" $line "Check the selected behavior: 'Hide' and 'Prohibit' differ." }
                        else { Add-Finding OK "GPO" $line }
                    } elseif ($pname -match "Always install with elevated privileges") {
                        if ($isEnabled) { Add-Finding WARN "GPO" $line "MSIs run as SYSTEM for everyone. Also a known privilege-escalation setting." } else { Add-Finding OK "GPO" $line }
                    } elseif ($pname -match "Don't run specified Windows applications") {
                        if ($isEnabled -and (Test-ScaleFtText $detailText)) { Add-Finding FAIL "GPO" $line "sft.exe is on the disallow list." }
                        elseif ($isEnabled) { Add-Finding INFO "GPO" $line "A disallow list is in force; sft.exe is not named in it." }
                        else { Add-Finding OK "GPO" $line }
                    } elseif ($pname -match "Run only specified Windows applications") {
                        if ($isEnabled -and (Test-ScaleFtText $detailText)) { Add-Finding OK "GPO" $line "sft.exe is on the allow list." }
                        elseif ($isEnabled) { Add-Finding FAIL "GPO" $line "An allow-list is in force and sft.exe is not on it, so it will not run." }
                        else { Add-Finding OK "GPO" $line }
                    } elseif ($cat -match "Windows Installer|Device Guard|Application Control|Smart App Control|Software Restriction") {
                        Add-Finding INFO "GPO" $line
                    }
                }
            }
        }
    } catch {
        Add-Finding WARN "GPO" "Could not parse the gpresult XML: $($_.Exception.Message)" "Open gpresult.html and search for Windows Installer, AppLocker, Software Restriction and Device Guard."
    }
}

# ---------------------------------------------------------------------------------------------
# 4. Software Restriction Policies, evaluated like Windows does
# ---------------------------------------------------------------------------------------------
Write-Section "4. Software Restriction Policies"
$levelNames = @{ 0 = "Disallowed"; 131072 = "Basic User"; 262144 = "Unrestricted" }
$srpRoots = @(
    @{ Path = "HKLM:\SOFTWARE\Policies\Microsoft\Windows\Safer\CodeIdentifiers"; Scope = "machine" },
    @{ Path = "HKCU:\SOFTWARE\Policies\Microsoft\Windows\Safer\CodeIdentifiers"; Scope = "user" }
)
$srpRules = New-Object System.Collections.Generic.List[object]
$srpTargets = @()
if ($sftUserPath) { $srpTargets += $sftUserPath }
if ($MsiPath -and (Test-Path $MsiPath)) { $srpTargets += (Resolve-Path $MsiPath).Path }
$srpFound = $false

foreach ($r in $srpRoots) {
    if (-not (Test-Path $r.Path)) { continue }
    $srpFound = $true
    $defLevel = Get-RegValue $r.Path "DefaultLevel"
    $defName = "not set"
    if ($null -ne $defLevel) { $defName = $levelNames[[int]$defLevel] }
    Add-Finding INFO "SRP" ("{0} SRP configured. DefaultLevel = {1} ({2}), PolicyScope = {3}" -f $r.Scope, $defLevel, $defName, (Get-RegValue $r.Path "PolicyScope")) "Path: Windows Settings > Security Settings > Software Restriction Policies"
    $r.Default = $defLevel

    $exts = Get-RegValue $r.Path "ExecutableTypes"
    if ($exts) { $r.Types = @($exts | ForEach-Object { $_.ToUpper() }) }

    foreach ($lv in "0", "131072", "262144") {
        $pathsKey = Join-Path $r.Path "$lv\Paths"
        if (Test-Path $pathsKey) {
            foreach ($rule in Get-ChildItem $pathsKey -ErrorAction SilentlyContinue) {
                $item = Get-RegValue $rule.PSPath "ItemData"
                if (-not $item) { continue }
                $srpRules.Add([pscustomobject]@{ Level = [int]$lv; Raw = [string]$item; Scope = $r.Scope })
                Add-Finding INFO "SRP" ("{0} path rule [{1}]: {2}" -f $r.Scope, $levelNames[[int]$lv], $item)
            }
        }
        foreach ($sub in "Hashes", "Certificates") {
            $k = Join-Path $r.Path "$lv\$sub"
            if (Test-Path $k) {
                $cnt = @(Get-ChildItem $k -ErrorAction SilentlyContinue).Count
                if ($cnt -gt 0) { Add-Finding INFO "SRP" ("{0} {1} rule(s) at level {2} (not evaluated by this script)" -f $cnt, $sub.ToLower(), $levelNames[[int]$lv]) }
            }
        }
    }
}

if (-not $srpFound) {
    Add-Finding OK "SRP" "No Software Restriction Policies configured"
} else {
    $machineSrp = $srpRoots[0]
    foreach ($t in $srpTargets) {
        $isMsi = $t -match "\.msi$"
        if ($isMsi) {
            $types = @($srpRoots | ForEach-Object { $_.Types } | Where-Object { $_ })
            if ($types.Count -gt 0 -and $types -notcontains "MSI") { Add-Finding INFO "SRP" "MSI is not in the designated file types, so SRP does not check $t"; continue }
        }
        $best = $null
        $bestLen = -1
        foreach ($rule in $srpRules) {
            $raw = $rule.Raw
            if ($raw -match "^HKEY_|^HK[LC]") { continue }
            $pat = [Environment]::ExpandEnvironmentVariables($raw)
            $core = $pat.TrimEnd("*", "\")
            $hit = $false
            if ($pat -match "[\*\?]") { $hit = ($t -like $pat) -or ($t -like ($core + "\*")) }
            else { $hit = ($t -ieq $core) -or ($t -like ($core + "\*")) }
            if ($hit) {
                $len = $core.Length
                if ($len -gt $bestLen -or ($len -eq $bestLen -and $rule.Level -lt $best.Level)) { $best = $rule; $bestLen = $len }
            }
        }
        if ($best) {
            if ($best.Level -eq 0) { Add-Finding FAIL "SRP" ("{0} is Disallowed by the {1} path rule '{2}'" -f $t, $best.Scope, $best.Raw) "Add a more specific Unrestricted path rule for the install location, or install per machine under Program Files." }
            else { Add-Finding OK "SRP" ("{0} is {1} by the {2} path rule '{3}'" -f $t, $levelNames[$best.Level], $best.Scope, $best.Raw) }
        } else {
            $def = $null
            foreach ($r in $srpRoots) { if ($null -ne $r.Default) { $def = [int]$r.Default } }
            if ($null -eq $def) { Add-Finding INFO "SRP" "$t matches no path rule and no DefaultLevel is set" }
            elseif ($def -eq 0) { Add-Finding FAIL "SRP" "$t matches no rule, so the default level Disallowed applies" "Everything not covered by an Unrestricted rule is blocked. Add an Unrestricted rule for the install location." }
            else { Add-Finding OK "SRP" ("{0} matches no rule; default level is {1}" -f $t, $levelNames[$def]) }
        }
    }
}

# ---------------------------------------------------------------------------------------------
# 5. AppLocker
# ---------------------------------------------------------------------------------------------
Write-Section "5. AppLocker"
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
            $rules = @($c.ChildNodes | Where-Object { $_.NodeType -eq "Element" })
            $m = $c.EnforcementMode
            $st = "INFO"
            if ($m -eq "Enabled" -and $rules.Count -gt 0) { $st = "WARN"; $alEnforced = $true }
            Add-Finding $st "AppLocker" ("{0}: {1}, {2} rule(s)" -f $c.Type, $m, $rules.Count) "Path: Windows Settings > Security Settings > Application Control Policies > AppLocker"

            if ($m -ne "Enabled" -or $rules.Count -eq 0) { continue }
            if ($c.Type -notin "Exe", "Msi") { continue }

            # can any allow rule cover this client for a standard user?
            $allow = @($rules | Where-Object { $_.Action -eq "Allow" })
            $coversUsers = @($allow | Where-Object { $_.UserOrGroupSid -in "S-1-1-0", "S-1-5-32-545", "S-1-5-11" })
            $publisherHit = @($coversUsers | Where-Object { $_.OuterXml -match "ScaleFT|Okta" -or $_.OuterXml -match 'PublisherName="\*"' })
            $profileHit = @($coversUsers | Where-Object { $_.OuterXml -match "LOCALAPPDATA|APPDATA|USERPROFILE|OSDRIVE%\\USERS" })
            $anyPath = @($coversUsers | Where-Object { $_.OuterXml -match 'Path="\*"' })
            if ($c.Type -eq "Exe") {
                if ($publisherHit.Count -gt 0 -or $profileHit.Count -gt 0 -or $anyPath.Count -gt 0) {
                    Add-Finding OK "AppLocker" "Exe rules include an allow rule that may cover a per-user sft.exe (publisher or user-profile path)" "Confirm with the allow/deny test below once sft.exe exists."
                } else {
                    Add-Finding FAIL "AppLocker" "Exe rules are enforced and no allow rule for standard users covers %LOCALAPPDATA% or the ScaleFT/Okta publisher" "The default rules only allow Program Files and Windows. A per-user sft.exe will be blocked. Add a publisher rule for the ScaleFT/Okta signing certificate."
                }
            } else {
                if ($publisherHit.Count -gt 0 -or $anyPath.Count -gt 0) {
                    Add-Finding OK "AppLocker" "Windows Installer rules include an allow rule that may cover the signed ScaleFT MSI"
                } else {
                    Add-Finding WARN "AppLocker" "Windows Installer rules are enforced and no allow rule for standard users names the ScaleFT/Okta publisher" "The default rule lets standard users run only digitally signed MSIs from the Windows Installer cache. Test the MSI with -MsiPath for a definite answer."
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
    $sftUserPath,
    (Join-Path ${env:ProgramFiles(x86)} "ScaleFT\bin\sft.exe"),
    (Join-Path $env:ProgramFiles "ScaleFT\bin\sft.exe")
) | Where-Object { $_ -and (Test-Path $_) }

$testFiles = @()
$testFiles += $candidateSft
if ($MsiPath -and (Test-Path $MsiPath)) { $testFiles += (Resolve-Path $MsiPath).Path }

if ($alPolicy -and $testFiles.Count -gt 0 -and (Get-Command Test-AppLockerPolicy -ErrorAction SilentlyContinue)) {
    foreach ($f in $testFiles) {
        $res = $null
        foreach ($who in @($whoami, "Everyone")) {
            try { $res = Test-AppLockerPolicy -PolicyObject $alPolicy -Path $f -User $who -ErrorAction Stop; break }
            catch { $lastErr = $_.Exception.Message }
        }
        if ($res) {
            $decision = $res.PolicyDecision
            if ($decision -match "Denied") { Add-Finding FAIL "AppLocker" "$f -> $decision (rule: $($res.MatchingRule))" "Add a publisher rule for the ScaleFT / Okta signing certificate, or a path rule for the install location." }
            else { Add-Finding OK "AppLocker" "$f -> $decision (rule: $($res.MatchingRule))" }
        } else {
            Add-Finding WARN "AppLocker" "Test-AppLockerPolicy failed for ${f}: $lastErr" "Common on Entra-joined machines where the user name cannot be resolved."
        }
    }
} elseif ($alEnforced -and $testFiles.Count -eq 0) {
    Add-Finding INFO "AppLocker" "AppLocker is enforcing, but there is no sft.exe or -MsiPath to test" "Re-run with -MsiPath <ScaleFT-x.y.z.msi> to get an allow/deny decision for the installer."
}

foreach ($spec in @(
    @{ Log = "Microsoft-Windows-AppLocker/MSI and Script"; Block = 8007; Audit = 8006; Label = "MSI/Script" },
    @{ Log = "Microsoft-Windows-AppLocker/EXE and DLL"; Block = 8004; Audit = 8003; Label = "EXE/DLL" })) {
    $evts = Get-RecentEvents $spec.Log @($spec.Block, $spec.Audit)
    $rel = @($evts | Where-Object { Test-ScaleFtText $_.Message })
    $relBlock = @($rel | Where-Object { $_.Id -eq $spec.Block })
    $relAudit = @($rel | Where-Object { $_.Id -eq $spec.Audit })
    if ($relBlock.Count -gt 0) { Add-Finding FAIL "AppLocker" ("{0}: {1} event(s) BLOCKING ScaleFT in the last {2} days" -f $spec.Label, $relBlock.Count, $script:DaysBack) "Event $($spec.Block) = blocked. Most recent shown below." }
    if ($relAudit.Count -gt 0) { Add-Finding WARN "AppLocker" ("{0}: {1} audit event(s) for ScaleFT in the last {2} days (would be blocked if enforced)" -f $spec.Label, $relAudit.Count, $script:DaysBack) "Event $($spec.Audit) = audit mode." }
    $rel | Select-Object -First 5 | ForEach-Object {
        Write-Host ("       {0} id={1}: {2}" -f $_.TimeCreated, $_.Id, (($_.Message -split "`n")[0])) -ForegroundColor DarkGray
    }
    if ($rel.Count -eq 0) {
        if ($evts.Count -gt 0) { Add-Finding INFO "AppLocker" ("{0}: {1} block/audit events in the last {2} days, none mention ScaleFT" -f $spec.Label, $evts.Count, $script:DaysBack) }
        else { Add-Finding OK "AppLocker" ("{0}: no block/audit events in the last {1} days (or the log is not readable)" -f $spec.Label, $script:DaysBack) }
    }
}

# ---------------------------------------------------------------------------------------------
# 6. Run restrictions, WDAC / App Control, Smart App Control
# ---------------------------------------------------------------------------------------------
Write-Section "6. Run restrictions and App Control"
foreach ($hive in "HKCU", "HKLM") {
    $exp = "${hive}:\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\Explorer"
    foreach ($mode2 in @(@{ Flag = "DisallowRun"; Sub = "DisallowRun"; Kind = "Don't run specified Windows applications" }, @{ Flag = "RestrictRun"; Sub = "RestrictRun"; Kind = "Run only specified Windows applications" })) {
        if ((Get-RegValue $exp $mode2.Flag) -ne 1) { continue }
        $listKey = Join-Path $exp $mode2.Sub
        $items = @()
        if (Test-Path $listKey) {
            $props = Get-ItemProperty $listKey -ErrorAction SilentlyContinue
            $items = @($props.PSObject.Properties | Where-Object { $_.Name -notmatch "^PS" } | ForEach-Object { [string]$_.Value })
        }
        $named = @($items | Where-Object { $_ -match "^sft(\.exe)?$|ScaleFT" })
        if ($mode2.Flag -eq "DisallowRun") {
            if ($named.Count -gt 0) { Add-Finding FAIL "RunPolicy" "$hive '$($mode2.Kind)' lists sft.exe" "sft.exe is explicitly blocked from running." }
            else { Add-Finding INFO "RunPolicy" ("{0} '{1}' is on with {2} entries; sft.exe is not listed" -f $hive, $mode2.Kind, $items.Count) }
        } else {
            if ($named.Count -gt 0) { Add-Finding OK "RunPolicy" "$hive '$($mode2.Kind)' lists sft.exe" }
            else { Add-Finding FAIL "RunPolicy" ("{0} '{1}' is on with {2} entries and sft.exe is not one of them" -f $hive, $mode2.Kind, $items.Count) "Only the listed programs can run, so sft.exe will not start." }
        }
    }
}

$dg = $null
try { $dg = Get-CimInstance -Namespace "root\Microsoft\Windows\DeviceGuard" -ClassName Win32_DeviceGuard -ErrorAction Stop } catch { }
$ciMap = @{ 0 = "Off"; 1 = "Audit mode"; 2 = "Enforced" }
if ($dg) {
    $kci = $dg.CodeIntegrityPolicyEnforcementStatus
    $uci = $dg.UsermodeCodeIntegrityPolicyEnforcementStatus
    Add-Finding INFO "WDAC" ("Kernel-mode policy: {0}; user-mode policy: {1}" -f $ciMap[[int]$kci], $ciMap[[int]$uci])
    if ($uci -eq 2) {
        Add-Finding WARN "WDAC" "User-mode code integrity is ENFORCED" "Only binaries allowed by the WDAC policy will run. The ScaleFT/Okta signer must be in the policy. A per-user MSI install cannot get around it."
    } elseif ($uci -eq 1) {
        Add-Finding INFO "WDAC" "User-mode code integrity is in AUDIT mode" "Nothing is blocked yet, but the Code Integrity log shows what would be."
    } else {
        Add-Finding OK "WDAC" "No user-mode code integrity policy enforced"
    }
} else {
    Add-Finding INFO "WDAC" "Device Guard / WDAC status not available via WMI on this system"
}

$cipDir = "$env:SystemRoot\System32\CodeIntegrity\CiPolicies\Active"
try {
    $cip = @(Get-ChildItem -Path $cipDir -Filter "*.cip" -ErrorAction Stop)
    if ($cip.Count -gt 0) { Add-Finding INFO "WDAC" ("{0} active App Control policy file(s) in CiPolicies\Active" -f $cip.Count) }
} catch { }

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
$ciRel = @($ciEvents | Where-Object { Test-ScaleFtText $_.Message })
$ciBlock = @($ciRel | Where-Object { $_.Id -in 3077, 3033, 3034 })
$ciAudit = @($ciRel | Where-Object { $_.Id -eq 3076 })
if ($ciBlock.Count -gt 0) { Add-Finding FAIL "WDAC" ("{0} Code Integrity event(s) blocking ScaleFT in the last {1} days" -f $ciBlock.Count, $script:DaysBack) "3077 = blocked by policy, 3033/3034 = signing level not met." }
if ($ciAudit.Count -gt 0) { Add-Finding WARN "WDAC" ("{0} Code Integrity audit event(s) for ScaleFT in the last {1} days (would be blocked if enforced)" -f $ciAudit.Count, $script:DaysBack) "3076 = audit mode." }
$ciRel | Select-Object -First 5 | ForEach-Object {
    Write-Host ("       {0} id={1}: {2}" -f $_.TimeCreated, $_.Id, (($_.Message -split "`n")[0])) -ForegroundColor DarkGray
}
if ($ciRel.Count -eq 0) {
    if ($ciEvents.Count -gt 0) { Add-Finding INFO "WDAC" ("{0} Code Integrity block/audit events in the last {1} days, none mention ScaleFT" -f $ciEvents.Count, $script:DaysBack) }
    else { Add-Finding OK "WDAC" "No Code Integrity block/audit events in the last $($script:DaysBack) days (or the log is not readable)" }
}

# ---------------------------------------------------------------------------------------------
# 7. What is installed, and does it run
# ---------------------------------------------------------------------------------------------
Write-Section "7. Installed state"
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
        # client only: server tools and the gateway also carry the ScaleFT name
        if ($p.DisplayName -eq "ScaleFT" -or ($p.DisplayName -like "*Client*" -and ($p.DisplayName -like "*ScaleFT*" -or $p.DisplayName -like "*Okta Privileged Access*"))) {
            # A per-user install is also listed under HKLM; its Windows Installer registration is under HKCU
            $scope = $r.Scope
            if ($k.PSChildName -match '^\{[0-9A-Fa-f-]{36}\}$') {
                $g = $k.PSChildName.Trim('{', '}').Replace('-', '')
                $rev = { param($t) -join $t[($t.Length - 1)..0] }
                $packed = (& $rev $g.Substring(0, 8)) + (& $rev $g.Substring(8, 4)) + (& $rev $g.Substring(12, 4))
                foreach ($n in 16, 18, 20, 22, 24, 26, 28, 30) { $packed += (& $rev $g.Substring($n, 2)) }
                if (Test-Path "HKCU:\SOFTWARE\Microsoft\Installer\Products\$packed") { $scope = "CurrentUser" }
            }
            $installed += [pscustomobject]@{ Name = $p.DisplayName; Version = $p.DisplayVersion; Scope = $scope }
        }
    }
}
if ($installed.Count -gt 0) {
    foreach ($i in $installed) { Add-Finding INFO "Install" ("Registered: {0} {1} [{2}]" -f $i.Name, $i.Version, $i.Scope) }
} else {
    Add-Finding INFO "Install" "No client is registered for this user or machine"
}

if ($candidateSft.Count -eq 0) {
    Add-Finding INFO "Install" "sft.exe not found in the standard locations" "Per user: %LOCALAPPDATA%\Apps\ScaleFT\bin. All users: Program Files (x86)\ScaleFT\bin."
    if ($installed.Count -gt 0) {
        Add-Finding WARN "Install" "A client is registered but sft.exe is missing" "A partial install, an EDR quarantine, or a per-user install made under a different account (for example SYSTEM from a deployment tool)."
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
            if ($LASTEXITCODE -eq 0) { Add-Finding OK "Install" ("Executed: sft --version -> {0}" -f (($out | Out-String).Trim())) }
            else { Add-Finding FAIL "Install" ("sft --version exited {0}: {1}" -f $LASTEXITCODE, (($out | Out-String).Trim())) "'blocked by group policy', 'Access is denied' or a hash/signature error here means AppLocker, SRP, WDAC or EDR is stopping execution." }
        } catch {
            Add-Finding FAIL "Install" "Could not execute sft.exe: $($_.Exception.Message)" "'blocked by group policy', 'Access is denied' or a hash/signature error here means AppLocker, SRP, WDAC or EDR is stopping execution, not the installer."
        }
    }
}

# ---------------------------------------------------------------------------------------------
# 8. The MSI
# ---------------------------------------------------------------------------------------------
if ($MsiPath) {
    Write-Section "8. MSI file"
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
            if ($props.ContainsKey("ALLUSERS") -and $props["ALLUSERS"] -eq "1") {
                Add-Finding WARN "MSI" "MSI sets ALLUSERS=1, so it always installs per machine" "A standard user cannot install it without admin rights."
            } elseif ($props.ContainsKey("ALLUSERS") -and $props["ALLUSERS"] -eq "2") {
                Add-Finding INFO "MSI" "MSI sets ALLUSERS=2" "Installs per machine when run elevated, and per user when run by a standard user."
            } else {
                Add-Finding INFO "MSI" "MSI does not force a scope" "With no ALLUSERS property it installs per user unless one is passed on the command line."
            }
        } catch {
            Add-Finding INFO "MSI" "Could not read MSI properties: $($_.Exception.Message)"
        } finally {
            if ($wi) { [void][Runtime.InteropServices.Marshal]::ReleaseComObject($wi) }
        }
    }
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
    Write-Host "No policy blockers found on this machine. If the install still fails, check EDR/antivirus products, which this script cannot see." -ForegroundColor Green
}
Write-Host "`nReport folder: $OutputDir"
try { Stop-Transcript | Out-Null } catch { }
