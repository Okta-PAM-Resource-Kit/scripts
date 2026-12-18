$script:LogFile = "C:\sftd_bootstrap.log"

function Write-OktaPamLog(){
    param(
        [Parameter(Mandatory=$true)][string]$Message,
        [Parameter(Mandatory=$false)][ValidateSet("INFO","WARNING","ERROR","SUCCESS")][string]$Level = "INFO"
    )
    process{
        $line = "[{0:yyyy-MM-dd HH:mm}] {1}: {2}" -f (Get-Date), $Level, $Message
        Write-Host $line
        Add-Content -Path $script:LogFile -Value $line -ErrorAction SilentlyContinue
    }
}

function Assert-OktaPamAdministrator(){
    if (-not ([Security.Principal.WindowsPrincipal] [Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
        throw "This command must be run as an administrator."
    }
}

# Why Windows Installer would refuse an MSI install from a non-elevated session, or $null if it would not.
# "Turn off Windows Installer" (DisableMSI) 1 allows only managed (assigned or published) MSIs for
# standard users and 2 blocks all of them. When the value is not set the default depends on the OS:
# Windows Server editions behave as 1, so a non-domain server blocks standard-user MSI installs
# without any policy being configured. Administrators are exempt, so an elevated session is never blocked.
function Get-OktaPamMsiBlockReason(){
    $isAdmin = ([Security.Principal.WindowsPrincipal] [Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    if ($isAdmin) { return $null }
    $value = (Get-ItemProperty -Path "HKLM:\SOFTWARE\Policies\Microsoft\Windows\Installer" -Name DisableMSI -ErrorAction SilentlyContinue).DisableMSI
    if ($value -eq 1 -or $value -eq 2) {
        return "the policy 'Turn off Windows Installer' (DisableMSI = $value) blocks MSI installs for standard users"
    }
    if ($null -eq $value) {
        $os = Get-CimInstance -ClassName Win32_OperatingSystem -ErrorAction SilentlyContinue
        if ($os -and $os.ProductType -ne 1) {
            return "$($os.Caption) lets standard users install only managed (assigned or published) MSI packages by default"
        }
    }
    return $null
}

# Stops before a download or an uninstall that Windows Installer would refuse with error 1625.
function Assert-OktaPamMsiAllowed(){
    $reason = Get-OktaPamMsiBlockReason
    if ($reason) {
        throw "Windows Installer would block this install: $reason. Run this command from an elevated (administrator) session, or have the policy changed."
    }
}

function Get-OktaPamPaths(){
    # Select Local System User, where the ScaleFT Server Agent Runs
    $systemprofile = (Get-CIMInstance win32_userprofile  | where-object sid -eq "S-1-5-18" | select -ExpandProperty localpath)
    $configDir = Join-Path $systemprofile -ChildPath 'AppData' | Join-Path -ChildPath "Local" | Join-Path -ChildPath "ScaleFT"
    [pscustomobject]@{
        ConfigDir       = $configDir
        YamlFile        = Join-Path $configDir -ChildPath "sftd.yaml"
        TokenFile       = Join-Path $configDir -ChildPath "enrollment.token"
        DeviceTokenFile = Join-Path $configDir -ChildPath "device.token"
        StateDeviceTokenFile = Join-Path $configDir -ChildPath "state\device.token"
        EnrollmentFlag  = Join-Path $configDir -ChildPath "enrollment.complete"
    }
}

# Extracts the executable path from a service command line such as: "C:\Program Files\x\sftd.exe" --flag
function Get-OktaPamExeFromCommandLine(){
    param([string]$CommandLine)
    if ($CommandLine -match '^\s*"([^"]+)"') { return $Matches[1] }
    if ($CommandLine -match '^\s*(.+?\.exe)(\s|$)') { return $Matches[1] }
    return $null
}

# Path to sftd.exe, or $null. The install folder differs between agent releases, so ask the service first.
function Get-OktaPamAgentExe(){
    $svc = Get-CimInstance -ClassName Win32_Service -Filter "Name='scaleft-server-tools'" -ErrorAction SilentlyContinue
    if ($svc) {
        $exe = Get-OktaPamExeFromCommandLine $svc.PathName
        if ($exe -and (Test-Path $exe)) { return $exe }
    }
    foreach ($dir in "Server Tools", "Server Agent") {
        $candidate = Join-Path $env:ProgramFiles -ChildPath "ScaleFT\$dir\sftd.exe"
        if (Test-Path $candidate) { return $candidate }
    }
    return $null
}

# Windows Installer stores product codes "packed": the first three GUID groups reversed and every
# digit pair of the last two groups swapped. This is the key name under ...\Installer\Products.
function ConvertTo-OktaPamPackedGuid(){
    param([string]$Guid)
    $g = $Guid.Trim('{', '}').Replace('-', '')
    if ($g -notmatch '^[0-9A-Fa-f]{32}$') { return $null }
    $rev = { param($t) -join $t[($t.Length - 1)..0] }
    $packed = (& $rev $g.Substring(0, 8)) + (& $rev $g.Substring(8, 4)) + (& $rev $g.Substring(12, 4))
    foreach ($i in 16, 18, 20, 22, 24, 26, 28, 30) { $packed += (& $rev $g.Substring($i, 2)) }
    return $packed.ToUpper()
}

# The installed ScaleFT MSI of the given kind from the Uninstall registry keys (name, version, product
# code, scope and install location), or $null. Server is the Server Tools agent; Client is the client
# MSI, which Windows Installer names just "ScaleFT" (the server is "ScaleFT Server Tools").
# A per-user client install is also listed under HKLM Uninstall, so the scope is taken from where the
# product is registered with Windows Installer: HKCU\SOFTWARE\Microsoft\Installer\Products means this
# user's own per-user install.
function Get-OktaPamInstalledProduct(){
    param([Parameter(Mandatory=$false)][ValidateSet("Server","Client")][string]$Kind = "Server")
    $uninstall = "SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*"
    $locations = @(
        @{ Path = "HKLM:\$uninstall"; Scope = "AllUsers" },
        @{ Path = "HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*"; Scope = "AllUsers" }
    )
    if ($Kind -eq "Client") {
        $locations += @{ Path = "HKCU:\$uninstall"; Scope = "CurrentUser" }
    }
    foreach ($location in $locations) {
        $entry = Get-ItemProperty -Path $location.Path -ErrorAction SilentlyContinue |
            Where-Object {
                $_.DisplayName -like "*ScaleFT*" -and
                (($Kind -eq "Client" -and ($_.DisplayName -eq "ScaleFT" -or $_.DisplayName -like "*Client*")) -or
                 ($Kind -eq "Server" -and $_.DisplayName -ne "ScaleFT" -and $_.DisplayName -notlike "*Client*" -and $_.DisplayName -notlike "*Gateway*"))
            } |
            Select-Object -First 1
        if ($entry) {
            $code = if ($entry.PSChildName -match '^\{[0-9A-Fa-f-]+\}$') { $entry.PSChildName } else { $null }
            $scope = $location.Scope
            if ($Kind -eq "Client" -and $code) {
                $packed = ConvertTo-OktaPamPackedGuid $code
                if ($packed -and (Test-Path "HKCU:\SOFTWARE\Microsoft\Installer\Products\$packed")) { $scope = "CurrentUser" }
            }
            return [pscustomobject]@{
                DisplayName     = $entry.DisplayName
                DisplayVersion  = $entry.DisplayVersion
                ProductCode     = $code
                Scope           = $scope
                InstallLocation = $entry.InstallLocation
            }
        }
    }
    return $null
}

function Test-OktaPamAgentInstalled(){
    return [bool]((Get-OktaPamInstalledProduct) -or (Get-OktaPamAgentExe))
}

# Normalizes to major.minor.build so it compares equal to release versions
function ConvertTo-OktaPamVersion(){
    param([string]$Text)
    $v = $null
    if (-not [version]::TryParse($Text, [ref]$v)) { return $null }
    if ($v.Build -ge 0 -and $v.Revision -le 0) {
        return [version]::new($v.Major, $v.Minor, $v.Build)
    }
    return $v
}

$script:InstallBaseUrl = "https://dist.scaleft.com/repos/windows/stable/amd64/server-tools"

# Installed agent version from the MSI registration, falling back to sftd.exe. $null if not installed
# or not parseable.
function Get-OktaPamInstalledVersion(){
    $product = Get-OktaPamInstalledProduct
    if ($product -and $product.DisplayVersion) {
        $v = ConvertTo-OktaPamVersion $product.DisplayVersion
        if ($v) { return $v }
    }
    $exe = Get-OktaPamAgentExe
    if ($exe) {
        return (ConvertTo-OktaPamVersion (Get-Item $exe).VersionInfo.ProductVersion)
    }
    return $null
}

# SHA3-512 is only available on .NET 8+ with OS support (e.g. PowerShell 7 on Windows 11 / Server 2025)
function Test-OktaPamSha3Supported(){
    $type = "System.Security.Cryptography.SHA3_512" -as [type]
    return [bool]($type -and $type::IsSupported)
}

# SHA3-512 of a file as unpadded base64url, the encoding dull.json uses
function Get-OktaPamFileSha3512(){
    param([Parameter(Mandatory=$true)][string]$Path)
    $sha = [System.Security.Cryptography.SHA3_512]::Create()
    $stream = [System.IO.File]::OpenRead($Path)
    try {
        $hash = $sha.ComputeHash($stream)
    } finally {
        $stream.Dispose()
        $sha.Dispose()
    }
    return ([Convert]::ToBase64String($hash)).TrimEnd('=').Replace('+', '-').Replace('/', '_')
}

# Available releases, newest first. Index is the value for -VersionsBehind (0 = latest).
function Get-OktaPamReleases(){
    param([Parameter(Mandatory=$false)][string]$BaseUrl = $script:InstallBaseUrl)
    $jsonData = Invoke-RestMethod -Uri "$BaseUrl/dull.json"
    $index = 0
    foreach ($release in @($jsonData.releases)) {
        $installer = $release.links | where { $_.rel -eq "installer" }
        $link = $installer.href
        $version = if ($link -match 'v?(\d+\.\d+\.\d+)') { $Matches[1] } else { [string]$release.version }
        [pscustomobject]@{
            Index   = $index
            Version = $version
            Url     = "$BaseUrl/$link"
            Length  = $installer.length
            Sha3512 = $installer.hashes.sha3_512
        }
        $index++
    }
}

function Get-URL-With-Authenticode(){
    param(
        [Parameter(Mandatory=$true)][string]$url,
        [Parameter(Mandatory=$true)][string]$output
    )
    process{
        $baseDir = Split-Path -Parent -Path $output

        if (!(Test-Path "$output")) {
            echo "Downloading $url to $output"
            New-Item -force -path $baseDir -type directory
            Invoke-WebRequest -UserAgent "OktaPAM/PS1-0.3.0" -UseBasicParsing -TimeoutSec 30 -Uri $url -OutFile $output
        } else {
            echo "Existing $output found"
        }

        $sig = Get-AuthenticodeSignature $output

        if ($sig.Status -ne "Valid") {
            echo "error: signature for $($output) is invalid: $($sig.Status) from $($sig.SignerCertificate.ToString())"
            throw "error: signature for $($output) is invalid: $($sig.Status) from $($sig.SignerCertificate.ToString())"
        }

        echo "$($output) is signed by ScaleFT"
    }
}

# The folder for temporary files. [IO.Path]::GetTempPath() follows %TMP%/%TEMP%, which can point at a
# folder that doesn't exist (a deleted user profile, or a deployment tool that sets TEMP to a path only
# another account has), and then GetTempFileName fails with "The directory name is invalid". Use that
# folder when it exists, create it when only the last level is missing, and otherwise fall back to
# the Windows folder's Temp, then ProgramData.
function Get-OktaPamTempDirectory(){
    $candidates = @([System.IO.Path]::GetTempPath(), (Join-Path $env:SystemRoot 'Temp'), (Join-Path $env:ProgramData 'ScaleFT\Temp'))
    foreach ($dir in $candidates) {
        if (-not $dir) { continue }
        try {
            if (-not (Test-Path -LiteralPath $dir -PathType Container)) {
                New-Item -ItemType Directory -Path $dir -Force -ErrorAction Stop | Out-Null
            }
            $probe = Join-Path $dir ("oktapam-" + [guid]::NewGuid().ToString('N') + ".tmp")
            [System.IO.File]::WriteAllText($probe, '')
            Remove-Item -LiteralPath $probe -Force -ErrorAction SilentlyContinue
            return $dir
        } catch {
            continue
        }
    }
    throw "No writable temporary folder found. TEMP is '$env:TEMP'; also tried $($candidates -join ', ')"
}

# Downloads an MSI to a temp file and checks it: Authenticode signature, a minimum size, and the
# length and SHA3-512 published in dull.json when ExpectedRelease (from Get-OktaPamReleases) is
# given. The file is deleted and an error thrown if a check fails. Returns the MSI and log paths.
function Get-OktaPamVerifiedInstaller(){
    param(
        [Parameter(Mandatory=$true)][string]$Url,
        [Parameter(Mandatory=$false)]$ExpectedRelease,
        [Parameter(Mandatory=$true)][string]$TargetVersion
    )
    $msiPath = Join-Path (Get-OktaPamTempDirectory) ("oktapam-" + [guid]::NewGuid().ToString('N') + '.msi')
    $msiLog = [System.IO.Path]::ChangeExtension($msiPath, '.log')

    # Out-Host keeps the download messages out of this function's return value
    Get-URL-With-Authenticode -url $Url -output $msiPath | Out-Host

    # An error page saved in place of the MSI is far smaller than any real installer
    $msiSize = (Get-Item $msiPath).Length
    if ($msiSize -lt 1000000) {
        Remove-Item -Force $msiPath
        throw "Downloaded file is too small ($msiSize bytes) - may be an error page, not an MSI"
    }

    # Verify the download against the length and SHA3-512 published in dull.json
    if ($ExpectedRelease) {
        if ($ExpectedRelease.Length -and $msiSize -ne $ExpectedRelease.Length) {
            Remove-Item -Force $msiPath
            throw "Downloaded MSI is $msiSize bytes but dull.json lists $($ExpectedRelease.Length) bytes for $($ExpectedRelease.Version)"
        }
        if ($ExpectedRelease.Sha3512 -and (Test-OktaPamSha3Supported)) {
            $actualHash = Get-OktaPamFileSha3512 -Path $msiPath
            if ($actualHash -ne $ExpectedRelease.Sha3512) {
                Remove-Item -Force $msiPath
                throw "SHA3-512 mismatch for $($ExpectedRelease.Version): expected $($ExpectedRelease.Sha3512) but downloaded file is $actualHash"
            }
            Write-OktaPamLog "Size and SHA3-512 verified against dull.json"
        } elseif ($ExpectedRelease.Sha3512) {
            Write-OktaPamLog "Size verified. SHA3-512 is not supported by this PowerShell/OS (needs PowerShell 7 with .NET 8 on Windows 11 or Server 2025) - relying on the Authenticode signature check" "WARNING"
        } else {
            Write-OktaPamLog "Size verified. No hash published in dull.json for $TargetVersion - relying on the Authenticode signature check" "WARNING"
        }
    } else {
        Write-OktaPamLog "$TargetVersion is not listed in dull.json, so size and hash cannot be verified - relying on the Authenticode signature check" "WARNING"
    }

    [pscustomobject]@{ Path = $msiPath; Log = $msiLog }
}

# The service is registered as scaleft-server-tools and displayed as "ScaleFT Server Tools"
# (or "ScaleFT Server Agent" in other releases)
function Get-ScaleFTService(){
    Get-Service -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -eq "scaleft-server-tools" -or $_.DisplayName -in "ScaleFT Server Tools", "ScaleFT Server Agent" } |
        Select-Object -First 1
}

function Stop-ScaleFTService(){
    $svc = Get-ScaleFTService
    if ($svc) {
        if ($svc.Status -ne "Stopped") {
            Write-OktaPamLog "Stopping service $($svc.Name)"
            Stop-Service -Name $svc.Name
            # The process can outlive the stop request and keep device.token open
            $svc.Refresh()
            try { $svc.WaitForStatus("Stopped", [timespan]::FromSeconds(30)) } catch { }
            Get-Process -Name sftd -ErrorAction SilentlyContinue | Wait-Process -Timeout 30 -ErrorAction SilentlyContinue
            return $true
        }
        Write-OktaPamLog "Service $($svc.Name) is not running"
    }
    return $false
}

function Start-ScaleFTService(){
    $svc = Get-ScaleFTService
    if ($svc) {
        Write-OktaPamLog "Starting service $($svc.Name)"
        Start-Service -Name $svc.Name
        return $true
    }
    return $false
}

# The agent keeps device.token in the state directory (older releases) or the config directory
function Test-OktaPamDeviceToken(){
    $paths = Get-OktaPamPaths
    return ((Test-Path $paths.StateDeviceTokenFile) -or (Test-Path $paths.DeviceTokenFile))
}

# Enrollment is only confirmed when device.token exists and enrollment.token is absent
function Test-OktaPamEnrollment(){
    $paths = Get-OktaPamPaths
    return ((-not (Test-Path $paths.TokenFile)) -and (Test-OktaPamDeviceToken))
}

# Polls until enrollment is confirmed. Returns $true on success, $false on timeout.
function Wait-OktaPamEnrollment(){
    param(
        [Parameter(Mandatory=$false)][int]$TimeoutSeconds = 120,
        [Parameter(Mandatory=$false)][int]$IntervalSeconds = 5
    )
    $waited = 0
    while ($waited -lt $TimeoutSeconds) {
        if (Test-OktaPamEnrollment) {
            return $true
        }
        Start-Sleep -Seconds $IntervalSeconds
        $waited += $IntervalSeconds
    }
    return (Test-OktaPamEnrollment)
}

function Set-OktaPamEnrollmentFlag(){
    $paths = Get-OktaPamPaths
    New-Item -ItemType directory -Path $paths.ConfigDir -Force | Out-Null
    "Enrolled on $(Get-Date)" | Out-File $paths.EnrollmentFlag -Encoding "ASCII" -Force
    Write-OktaPamLog "Enrollment flag created at: $($paths.EnrollmentFlag)"
}

# Un-enrolls the server by deleting device.token (from the state or config directory) and the
# enrollment flag. The rest of the state directory is left alone. Does not touch the service.
function Remove-OktaPamEnrollmentData(){
    $paths = Get-OktaPamPaths
    if (Test-Path $paths.EnrollmentFlag) {
        Write-OktaPamLog "Deleting enrollment flag: $($paths.EnrollmentFlag)"
        Remove-Item -Force $paths.EnrollmentFlag
    }
    foreach ($tokenFile in $paths.StateDeviceTokenFile, $paths.DeviceTokenFile) {
        if (Test-Path $tokenFile) {
            Write-OktaPamLog "Deleting device token: $tokenFile"
            Remove-Item -Force $tokenFile
        }
    }
    Write-OktaPamLog "Enrollment data cleared"
}

function Remove-OktaPamAgent(){
    $product = Get-OktaPamInstalledProduct
    if ($product -and $product.ProductCode) {
        Write-OktaPamLog "Uninstalling $($product.DisplayName) $($product.DisplayVersion) ($($product.ProductCode))..."
        $log = Join-Path (Get-OktaPamTempDirectory) "sftd_uninstall.log"
        $status = Start-Process -FilePath msiexec -ArgumentList /x,$product.ProductCode,/qn,/L*V!,$log -Wait -PassThru
        # 3010 means success but a restart is pending
        if ($status.ExitCode -ne 0 -and $status.ExitCode -ne 3010) {
            throw "msiexec uninstall failed with exit code: $($status.ExitCode) Log: $log"
        }
    } elseif (Test-OktaPamAgentInstalled) {
        Write-OktaPamLog "Uninstalling existing OPA agent..."
        Get-CimInstance -ClassName Win32_Product | Where-Object { $_.Name -like '*ScaleFT*' -and $_.Name -notlike '*Client*' -and $_.Name -notlike '*Gateway*' } | ForEach-Object { $_.Uninstall() | Out-Null }
        Start-Sleep -Seconds 10
    } else {
        Write-OktaPamLog "No existing agent installation found"
        return
    }
    if (Test-OktaPamAgentInstalled) {
        Write-OktaPamLog "Agent still appears to be installed after the uninstall attempt" "WARNING"
    } else {
        Write-OktaPamLog "Agent uninstalled successfully"
    }
}

<#
 .Synopsis
  Clears the OktaPAM enrollment data so the server can enroll again.

 .Description
  Deletes device.token and the enrollment.complete flag. The agent stays installed. The
  service is stopped while the data is removed and started again if it was running.
#>
function Clear-OktaPamEnrollment(){
    process{
        $ErrorActionPreference = "Stop";
        Assert-OktaPamAdministrator
        $stopped = Stop-ScaleFTService
        try {
            Remove-OktaPamEnrollmentData
        } finally {
            if ($stopped) {
                Start-ScaleFTService | Out-Null
            }
        }
    }
}

<#
 .Synopsis
  Uninstalls the OktaPAM Server Tools.

 .Description
  Stops the agent service and uninstalls the ScaleFT MSI. Enrollment data is left in place unless
  -ClearEnrollment is given.

 .Parameter ClearEnrollment
  Optional, also deletes device.token and the enrollment.complete flag.
#>
function Uninstall-OktaPamServerTools(){
    [CmdletBinding(PositionalBinding=$false)]
    param(
        [Parameter(Mandatory=$false)][switch]$ClearEnrollment
    )
    process{
        $ErrorActionPreference = "Stop";
        Assert-OktaPamAdministrator
        Stop-ScaleFTService | Out-Null
        Remove-OktaPamAgent
        if ($ClearEnrollment) {
            Remove-OktaPamEnrollmentData
        }
    }
}

<#
 .Synopsis
  Installs the OktaPAM Server Toools

 .Description
  Installs the OktaPAM Server Tools to a specific version, and if installing for the first time
  will set the configuration file with various values.

  Also provides Uninstall-OktaPamServerTools, Clear-OktaPamEnrollment, Test-OktaPamEnrollment,
  Get-OktaPamServerToolsVersion, Register-OktaPamScheduledTask and Unregister-OktaPamScheduledTask.
  Run with no parameters (or -Help) to show this usage; nothing is installed unless you ask for it.
  Progress is logged to the console and to C:\sftd_bootstrap.log.

 .Parameter Help
  Shows this usage. Running with no parameters does the same.

 .Parameter ToolsVersion
  Optional, version of the OktaPAM Server Tools to Install. If not supplied, the latest available
  version is installed. Supplying a version on an already enrolled server implies -Upgrade.

 .Parameter EnrollmentToken
  Optionally sets the OktaPAM Enrollment Token. Without a token the agent is installed but not
  enrolled; enroll it later by running again with -EnrollmentToken.

 .Parameter OverwriteConfig
  Optional, regenerates sftd.yaml (CanonicalName and BrokeredLoginGracePeriodInSeconds) even if
  one already exists. By default an existing sftd.yaml is left unchanged.

 .Parameter Reenroll
  Optional, clears enrollment data (device.token and the enrollment.complete flag) so the
  server enrolls again. The agent stays installed.

 .Parameter Reinstall
  Optional, uninstalls the agent before installing it again. Combine with -Reenroll to also
  clear enrollment data.

 .Parameter Upgrade
  Optional, upgrades an already enrolled server (to the latest version, or to -ToolsVersion)
  while keeping its enrollment. Without -Upgrade an enrolled server is skipped. Supplying
  -ToolsVersion or -VersionsBehind implies -Upgrade. An agent already at or above the target
  version is left alone.

 .Parameter VersionsBehind
  Optional, installs the release N versions behind the latest (0 = latest, 1 = the one before it,
  and so on) for admins who don't want the newest agent. Only the releases published in dull.json
  (currently the 5 newest) can be selected; use -ToolsVersion for an older one. Implies -Upgrade, cannot be combined
  with -ToolsVersion, and never downgrades an agent that is already at or above that version.

 .Parameter EnrollmentTimeoutSeconds
  Optional, how long to wait for the agent to consume enrollment.token and create device.token.
  Defaults to 120.

 .Example
   # Installs a specific version (minimum 1.66.4)
   Install-OktaPamServerTools -ToolsVersion 1.100.2

 .Example
   # Installs and enrolls the agent
   Install-OktaPamServerTools -EnrollmentToken <token>

 .Example
   # Clears enrollment data and enrolls again with a new token
   Install-OktaPamServerTools -EnrollmentToken <token> -Reenroll

 .Example
   # Uninstalls and reinstalls the agent, clearing enrollment data
   Install-OktaPamServerTools -EnrollmentToken <token> -Reinstall -Reenroll
#>
function Show-OktaPamInstallUsage(){
    Write-Host @"
Usage: Install-OktaPamServerTools [options]

  -EnrollmentToken <token>    Enroll the agent with this token
  -ToolsVersion <x.y.z>       Install a specific version (minimum 1.66.4)
  -Upgrade                    Upgrade an enrolled server to the latest version
  -VersionsBehind <n>         Install the release n versions behind the latest (0 = latest)
  -Reenroll                   Clear enrollment data so the server enrolls again
  -Reinstall                  Uninstall the agent first, then install it again
  -OverwriteConfig            Regenerate sftd.yaml even if it already exists
  -EnrollmentTimeoutSeconds   How long to wait for enrollment (default 120)
  -Help                       Show this usage

Examples:
  Install-OktaPamServerTools -EnrollmentToken <token>
  Install-OktaPamServerTools -Upgrade
  Install-OktaPamServerTools -ToolsVersion 1.100.2 -EnrollmentToken <token>

Related: Get-OktaPamServerToolsVersion, Uninstall-OktaPamServerTools,
Clear-OktaPamEnrollment, Test-OktaPamEnrollment, Register-OktaPamScheduledTask
Full help: Get-Help Install-OktaPamServerTools -Full
"@
}

function Install-OktaPamServerTools(){
    [CmdletBinding(PositionalBinding=$false)]
    param(
        [Parameter(Mandatory=$false)][Alias("h")][switch]$Help,
        [Parameter(Mandatory=$false)][ValidateScript({
            if ($_ -notmatch '^[^\s/-]\S*$') { throw "EnrollmentToken must not contain whitespace or start with '-' or '/' - '$_' looks like an option, not a token." }
            $true
        })][string]$EnrollmentToken,
        [Parameter(Mandatory=$false)][ValidateScript({
            if ($_ -notmatch '^\d+\.\d+\.\d+$') { throw "ToolsVersion must look like 1.100.2, not '$_'." }
            if ([version]$_ -lt [version]"1.66.4") { throw "ToolsVersion $_ is older than the minimum supported version 1.66.4." }
            $true
        })][string]$ToolsVersion,
        [Parameter(Mandatory=$false)][switch]$OverwriteConfig,
        [Parameter(Mandatory=$false)][switch]$Reenroll,
        [Parameter(Mandatory=$false)][switch]$Reinstall,
        [Parameter(Mandatory=$false)][switch]$Upgrade,
        [Parameter(Mandatory=$false)][ValidateRange(0,50)][int]$VersionsBehind,
        [Parameter(Mandatory=$false)][int]$EnrollmentTimeoutSeconds = 120
    )
    process{
        # Show usage instead of installing when nothing was asked for
        if ($Help -or $PSBoundParameters.Count -eq 0) {
            if (-not $Help) {
                Write-Host "No parameters given - nothing was installed. Usage:"
            }
            Show-OktaPamInstallUsage
            return
        }

        $ErrorActionPreference = "Stop";
        # Check that the function is being run as administator.
        if (-not ([Security.Principal.WindowsPrincipal] [Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
            Write-Error "This command must be run as an administrator."
            return
        }

        $paths = Get-OktaPamPaths
        $haveToken = $PSBoundParameters.ContainsKey("EnrollmentToken")
        $explicitVersion = $PSBoundParameters.ContainsKey("ToolsVersion")
        $explicitBehind = $PSBoundParameters.ContainsKey("VersionsBehind")
        if ($explicitVersion -and $explicitBehind) {
            throw "-ToolsVersion and -VersionsBehind cannot be used together."
        }
        # -ToolsVersion and -VersionsBehind also count as an explicit request to upgrade
        $doUpgrade = $Upgrade -or $explicitVersion -or $explicitBehind
        $enrolled = $false

        if ($haveToken) {
            Write-OktaPamLog "Using provided enrollment token"
        } else {
            Write-OktaPamLog "No enrollment token provided - agent will be installed without enrollment"
        }
        if ($explicitVersion) {
            Write-OktaPamLog "Specific version requested: $ToolsVersion"
        }

        # Force re-enrollment: clear enrollment data, leave the agent installed
        if ($Reenroll) {
            Write-OktaPamLog "Force re-enrollment requested - clearing enrollment data..." "WARNING"
            if (-not $Reinstall) {
                Stop-ScaleFTService | Out-Null
            }
            Remove-OktaPamEnrollmentData
        }

        # Force reinstallation: uninstall the agent first
        if ($Reinstall) {
            Write-OktaPamLog "Force reinstallation requested - removing existing agent..." "WARNING"
            Stop-ScaleFTService | Out-Null
            Remove-OktaPamAgent
        }

        # Prevent duplicate enrollments when the script is run again (for example at every boot).
        # Asking for a specific version is treated as an explicit upgrade and goes ahead.
        if (-not $Reenroll -and -not $Reinstall) {
            Write-OktaPamLog "Checking if OPA agent is already installed and enrolled..."

            if (Test-Path $paths.EnrollmentFlag) {
                if (Test-OktaPamEnrollment) {
                    Write-OktaPamLog "Enrollment verified - device.token present, enrollment.token absent"
                    $enrolled = $true
                } else {
                    Write-OktaPamLog "Enrollment flag found but enrollment is not confirmed - clearing flag" "WARNING"
                    Remove-Item -Force $paths.EnrollmentFlag
                }
            }

            $svc = Get-ScaleFTService
            if (-not $enrolled -and $svc -and $svc.Status -eq "Running") {
                Write-OktaPamLog "Service $($svc.Name) is running"
                if (Test-OktaPamEnrollment) {
                    Write-OktaPamLog "Enrollment confirmed - device.token present, enrollment.token absent"
                    Set-OktaPamEnrollmentFlag
                    $enrolled = $true
                } else {
                    Write-OktaPamLog "Service is running but enrollment not yet confirmed - enrollment may still be in progress"
                }
            }

            # Installed but not running: start it and see whether it was mid-enrollment
            if (-not $enrolled -and (Test-OktaPamAgentInstalled) -and (-not $svc -or $svc.Status -ne "Running")) {
                Write-OktaPamLog "OPA agent is installed but service is not running - attempting to start it" "WARNING"
                try {
                    Start-ScaleFTService | Out-Null
                    if ((Test-Path $paths.TokenFile) -or (Test-OktaPamDeviceToken)) {
                        Write-OktaPamLog "Waiting for enrollment to complete..."
                        if (Wait-OktaPamEnrollment -TimeoutSeconds $EnrollmentTimeoutSeconds) {
                            Set-OktaPamEnrollmentFlag
                            $enrolled = $true
                        } else {
                            Write-OktaPamLog "Service started but enrollment did not complete - will attempt installation" "WARNING"
                        }
                    }
                } catch {
                    Write-OktaPamLog "Failed to start service - will attempt installation: $($_.Exception.Message)" "WARNING"
                }
            }

            # Leftover enrollment data without an installed agent (for example after an uninstall) is not an enrolled agent
            if ($enrolled -and -not (Test-OktaPamAgentInstalled)) {
                Write-OktaPamLog "Enrollment data found but the agent is not installed - installing it" "WARNING"
                $enrolled = $false
            }

            if ($enrolled -and -not $doUpgrade) {
                Write-OktaPamLog "OPA agent is already enrolled. Skipping installation."
                Write-OktaPamLog "Use -Upgrade (optionally with -VersionsBehind) to upgrade, -Reenroll to force re-enrollment, or -Reinstall to force reinstallation."
                return
            }
            if ($enrolled) {
                Write-OktaPamLog "OPA agent is already enrolled - checking for an upgrade and keeping enrollment"
            } else {
                Write-OktaPamLog "No existing enrolled installation found - proceeding"
            }
        }

        $installBaseUrl = $script:InstallBaseUrl
        # Releases are listed newest first, so -VersionsBehind N picks the Nth release back from the latest
        $releases = @(Get-OktaPamReleases)
        $releaseIndex = if ($explicitBehind) { $VersionsBehind } else { 0 }
        if ($releaseIndex -ge $releases.Count) {
            throw "-VersionsBehind $VersionsBehind is out of range: only $($releases.Count) releases are available (0 = latest)."
        }
        $release = $releases[$releaseIndex]

        # Hash and size to verify the download against; only releases listed in dull.json have them
        $expectedRelease = if ($explicitVersion) { $releases | where { $_.Version -eq $ToolsVersion } | select -First 1 } else { $release }

        if ($explicitVersion) {
            $targetVersion = $ToolsVersion
            $installerURL = "$($installBaseUrl)/v$($ToolsVersion)/ScaleFT-Server-Tools-$($ToolsVersion).msi"
        } else {
            $targetVersion = $release.Version
            $installerURL = $release.Url
        }
        if ($explicitBehind) {
            Write-OktaPamLog "Selected release $VersionsBehind version(s) behind the latest: $targetVersion"
        }
        Write-OktaPamLog "Target version: $targetVersion"
        Write-OktaPamLog "MSI URL: $installerURL"

        # Don't reinstall (or downgrade) an enrolled agent that is already at or above the target
        if ($enrolled) {
            $installedVersion = Get-OktaPamInstalledVersion
            $target = $null
            if ($installedVersion -and [version]::TryParse($targetVersion, [ref]$target)) {
                if ($installedVersion -ge $target) {
                    Write-OktaPamLog "Installed version $installedVersion is already at or above $targetVersion. Nothing to do. To install an older version, run with -Reinstall -ToolsVersion $targetVersion."
                    return
                }
                Write-OktaPamLog "Upgrading from $installedVersion to $targetVersion"
            } else {
                Write-OktaPamLog "Could not compare installed and target versions - proceeding with installation" "WARNING"
            }
        }

        New-Item -ItemType directory -Path $paths.ConfigDir -force | Out-Null

        # Write sftd.yaml on first install only, so upgrades keep any local customizations.
        # Use -OverwriteConfig to regenerate it.
        if ($OverwriteConfig -or !(Test-Path $paths.YamlFile)) {
            Write-OktaPamLog "Writing $($paths.YamlFile)"
            $yaml = @(
                "CanonicalName: $([System.Net.Dns]::GetHostName())",
                "BrokeredLoginGracePeriodInSeconds: 60"
            )
            $yaml | Out-File $paths.YamlFile -Encoding "ASCII" -Force
        } else {
            Write-OktaPamLog "Existing $($paths.YamlFile) found, leaving it unchanged"
        }

        if ($haveToken) {
            Write-OktaPamLog "Writing enrollment token"
            $EnrollmentToken | Out-File $paths.TokenFile -Encoding "ASCII" -Force
        }

        $download = Get-OktaPamVerifiedInstaller -Url $installerURL -ExpectedRelease $expectedRelease -TargetVersion $targetVersion
        $msiPath = $download.Path
        $msiLog = $download.Log

        $stopped = Stop-ScaleFTService

        trap {
            if ($stopped -eq $true) {
                Start-ScaleFTService
            }
            break
        }

        Write-OktaPamLog "Starting msiexec on $($msiPath)"
        Write-OktaPamLog "MSI Log path: $($msiLog)"

        $status = Start-Process -FilePath msiexec -ArgumentList /i,$msiPath,/qn,/L*V!,$msiLog  -Wait -PassThru

        if ($status.ExitCode -ne 0) {
	        Start-ScaleFTService
            if ($status.ExitCode -eq 1638) {
                Write-OktaPamLog "Another version of the agent is already installed. Use -Reinstall to replace it (required for a downgrade)." "ERROR"
            }
            throw "msiexec failed with exit code: $($status.ExitCode) Log: $($msiLog)"
        }

        Write-OktaPamLog "Removing $($msiPath)"
        Remove-Item -Force $msiPath

        $installed = Get-OktaPamInstalledProduct
        $exe = Get-OktaPamAgentExe
        if ($installed -or $exe) {
            $where = if ($exe) { $exe } else { $installed.DisplayName }
            Write-OktaPamLog "Installation verified - $where$(if ($installed.DisplayVersion) { " $($installed.DisplayVersion)" })"
        } else {
            Write-OktaPamLog "Could not confirm the installation from the Uninstall registry keys or sftd.exe - check $msiLog" "WARNING"
        }

        Start-ScaleFTService | Out-Null

        if ($haveToken) {
            # Wait for the agent to consume enrollment.token and create device.token
            Write-OktaPamLog "Waiting for enrollment to complete..."
            if (Wait-OktaPamEnrollment -TimeoutSeconds $EnrollmentTimeoutSeconds) {
                Set-OktaPamEnrollmentFlag
                Write-OktaPamLog "Okta OPA enrollment completed successfully" "SUCCESS"
            } else {
                Write-OktaPamLog "Enrollment did not complete within $EnrollmentTimeoutSeconds seconds - enrollment.token was not consumed or device.token was not created" "ERROR"
                Write-OktaPamLog "The agent may still complete enrollment - check the agent logs. Log file: $($script:LogFile)" "ERROR"
            }
        } else {
            Write-OktaPamLog "Okta OPA agent installed successfully (without enrollment)" "SUCCESS"
        }
    }
}

<#
 .Synopsis
  Creates a scheduled task that runs Install-OktaPamServerTools.

 .Description
  Registers a task that runs as SYSTEM and imports this module to call Install-OktaPamServerTools.
  Because the install is idempotent, an already enrolled server is skipped, so the task is safe
  to run repeatedly. Add -Upgrade (or -ToolsVersion) to make each run upgrade an enrolled server.
  An existing task with the same name is replaced.

  The task definition stores -EnrollmentToken in plain text, readable by local administrators.
  Prefer a single-use token, or install and enroll once and schedule without a token.

 .Parameter TaskName
  Optional, name of the scheduled task. Defaults to OktaPAM-ServerTools.

 .Parameter Schedule
  When to run: AtStartup, Daily, Weekly or Repeat.

 .Parameter At
  Time of day to run for Daily and Weekly (for example "02:30"). For Repeat, the first run time;
  defaults to one minute from now.

 .Parameter DaysOfWeek
  Weekly only, days to run on. Defaults to Sunday.

 .Parameter DaysInterval
  Daily only, run every N days. Defaults to 1.

 .Parameter WeeksInterval
  Weekly only, run every N weeks. Defaults to 1.

 .Parameter RepeatEvery
  Repeat only, interval between runs, for example (New-TimeSpan -Hours 4).

 .Parameter EnrollmentToken
  Optional, passed to Install-OktaPamServerTools on each run.

 .Parameter ToolsVersion
  Optional, passed to Install-OktaPamServerTools on each run.

 .Parameter Upgrade
  Optional, passes -Upgrade to Install-OktaPamServerTools on each run.

 .Parameter VersionsBehind
  Optional, passes -VersionsBehind to Install-OktaPamServerTools on each run, so the server tracks
  the release N versions behind the latest.

 .Example
   # Keep the agent up to date: check every Sunday at 02:00
   Register-OktaPamScheduledTask -Schedule Weekly -DaysOfWeek Sunday -At 02:00 -Upgrade

 .Example
   # Stay one release behind the latest
   Register-OktaPamScheduledTask -Schedule Weekly -At 02:00 -Upgrade -VersionsBehind 1

 .Example
   Register-OktaPamScheduledTask -Schedule Repeat -RepeatEvery (New-TimeSpan -Hours 6)
#>
function Register-OktaPamScheduledTask(){
    [CmdletBinding(PositionalBinding=$false)]
    param(
        [Parameter(Mandatory=$false)][string]$TaskName = "OktaPAM-ServerTools",
        [Parameter(Mandatory=$true)][ValidateSet("AtStartup","Daily","Weekly","Repeat")][string]$Schedule,
        [Parameter(Mandatory=$false)][datetime]$At,
        [Parameter(Mandatory=$false)][System.DayOfWeek[]]$DaysOfWeek = @([System.DayOfWeek]::Sunday),
        [Parameter(Mandatory=$false)][ValidateRange(1,365)][int]$DaysInterval = 1,
        [Parameter(Mandatory=$false)][ValidateRange(1,52)][int]$WeeksInterval = 1,
        [Parameter(Mandatory=$false)][timespan]$RepeatEvery,
        [Parameter(Mandatory=$false)][string]$EnrollmentToken,
        [Parameter(Mandatory=$false)][string]$ToolsVersion,
        [Parameter(Mandatory=$false)][switch]$Upgrade,
        [Parameter(Mandatory=$false)][ValidateRange(0,50)][int]$VersionsBehind
    )
    process{
        $ErrorActionPreference = "Stop";
        Assert-OktaPamAdministrator

        if ($PSBoundParameters.ContainsKey("ToolsVersion") -and $PSBoundParameters.ContainsKey("VersionsBehind")) {
            throw "-ToolsVersion and -VersionsBehind cannot be used together."
        }

        switch ($Schedule) {
            "Daily"  { if (-not $PSBoundParameters.ContainsKey("At")) { throw "-At is required for a Daily schedule." } }
            "Weekly" { if (-not $PSBoundParameters.ContainsKey("At")) { throw "-At is required for a Weekly schedule." } }
            "Repeat" { if (-not $PSBoundParameters.ContainsKey("RepeatEvery")) { throw "-RepeatEvery is required for a Repeat schedule." } }
        }

        switch ($Schedule) {
            "AtStartup" { $trigger = New-ScheduledTaskTrigger -AtStartup }
            "Daily"     { $trigger = New-ScheduledTaskTrigger -Daily -At $At -DaysInterval $DaysInterval }
            "Weekly"    { $trigger = New-ScheduledTaskTrigger -Weekly -At $At -DaysOfWeek $DaysOfWeek -WeeksInterval $WeeksInterval }
            "Repeat"    {
                $start = if ($PSBoundParameters.ContainsKey("At")) { $At } else { (Get-Date).AddMinutes(1) }
                $trigger = New-ScheduledTaskTrigger -Once -At $start -RepetitionInterval $RepeatEvery -RepetitionDuration ([timespan]::FromDays(3650))
            }
        }

        # Single quotes are doubled so values cannot break out of the quoted command
        $modulePath = $MyInvocation.MyCommand.Module.Path -replace "'", "''"
        $installArgs = ""
        if ($PSBoundParameters.ContainsKey("EnrollmentToken")) {
            $installArgs += " -EnrollmentToken '$($EnrollmentToken -replace "'", "''")'"
        }
        if ($PSBoundParameters.ContainsKey("ToolsVersion")) {
            $installArgs += " -ToolsVersion '$($ToolsVersion -replace "'", "''")'"
        }
        if ($Upgrade) {
            $installArgs += " -Upgrade"
        }
        if ($PSBoundParameters.ContainsKey("VersionsBehind")) {
            $installArgs += " -VersionsBehind $VersionsBehind"
        }
        $command = "Import-Module '$modulePath' -Force; Install-OktaPamServerTools$installArgs"

        $psExe = (Get-Process -Id $PID).Path
        $action = New-ScheduledTaskAction -Execute $psExe -Argument "-NoProfile -NonInteractive -ExecutionPolicy Bypass -Command `"$command`""
        # Always the local SYSTEM account (S-1-5-18), never a domain/AD account
        $principal = New-ScheduledTaskPrincipal -UserId "NT AUTHORITY\SYSTEM" -LogonType ServiceAccount -RunLevel Highest
        $settings = New-ScheduledTaskSettingsSet -StartWhenAvailable -MultipleInstances IgnoreNew -ExecutionTimeLimit (New-TimeSpan -Hours 1)

        Register-ScheduledTask -TaskName $TaskName -Trigger $trigger -Action $action -Principal $principal -Settings $settings -Force | Out-Null
        Write-OktaPamLog "Scheduled task '$TaskName' registered ($Schedule)"
        if ($PSBoundParameters.ContainsKey("EnrollmentToken")) {
            Write-OktaPamLog "The enrollment token is stored in plain text in the task definition" "WARNING"
        }
    }
}

<#
 .Synopsis
  Removes the scheduled task created by Register-OktaPamScheduledTask.
#>
function Unregister-OktaPamScheduledTask(){
    [CmdletBinding(PositionalBinding=$false)]
    param(
        [Parameter(Mandatory=$false)][string]$TaskName = "OktaPAM-ServerTools"
    )
    process{
        $ErrorActionPreference = "Stop";
        Assert-OktaPamAdministrator
        if (Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue) {
            Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false
            Write-OktaPamLog "Scheduled task '$TaskName' removed"
        } else {
            Write-OktaPamLog "Scheduled task '$TaskName' not found" "WARNING"
        }
    }
}

<#
 .Synopsis
  Lists the available OktaPAM Server Tools versions and the installed version, if any.

 .Description
  Returns one object per available release, newest first, with:
    Index      the value to pass to -VersionsBehind (0 = latest)
    Version    the release version
    Installed  $true for the release matching the installed agent
    Url        the MSI download URL
    Length     the MSI size in bytes
    Sha3512    the published SHA3-512 (base64url) the download is verified against
  If the installed version is not among the available releases (for example it is older than the
  list, or was installed manually), it is still included with Index set to $null. Does not require
  administrator rights.

 .Parameter InstalledOnly
  Optional, returns only the installed version (or nothing if the agent is not installed) without
  contacting the download server.

 .Example
   Get-OktaPamServerToolsVersion | Format-Table Index, Version, Installed
#>
function Get-OktaPamServerToolsVersion(){
    [CmdletBinding(PositionalBinding=$false)]
    param(
        [Parameter(Mandatory=$false)][switch]$InstalledOnly
    )
    process{
        $ErrorActionPreference = "Stop";
        $installed = Get-OktaPamInstalledVersion

        if ($InstalledOnly) {
            if ($installed) {
                [pscustomobject]@{ Index = $null; Version = $installed.ToString(); Installed = $true; Url = $null; Length = $null; Sha3512 = $null }
            }
            return
        }

        $releases = @(Get-OktaPamReleases)
        $found = $false
        foreach ($r in $releases) {
            $isInstalled = [bool]($installed -and $r.Version -eq $installed.ToString())
            if ($isInstalled) { $found = $true }
            $r | Add-Member -NotePropertyName Installed -NotePropertyValue $isInstalled -PassThru
        }
        if ($installed -and -not $found) {
            [pscustomobject]@{ Index = $null; Version = $installed.ToString(); Installed = $true; Url = $null; Length = $null; Sha3512 = $null }
        }
    }
}

#region sft client

$script:ClientBaseUrl = "https://dist.scaleft.com/repos/windows/stable/amd64/windows-client"

# Marks a completed fleet enrollment so an install that is run again (for example at every boot) does
# not enroll twice. Fleet enrollment is machine wide, so the marker is too.
function Get-OktaPamFleetFlagPath(){
    Join-Path (Join-Path $env:ProgramData "ScaleFT") "fleet-enrollment.complete"
}

# Path to sft.exe, or $null. Where it lives depends on the install scope, so look in the install
# location from the Uninstall key first and then in the usual ScaleFT folders. A per-user copy is
# never used for an all-users install.
function Get-OktaPamClientExe(){
    param(
        [Parameter(Mandatory=$false)]$Product,
        [Parameter(Mandatory=$true)][ValidateSet("AllUsers","CurrentUser")][string]$Scope
    )
    # The standard locations: all users under Program Files (x86), per user under %LOCALAPPDATA%\Apps
    $known = @(${env:ProgramFiles(x86)}, $env:ProgramFiles) | where { $_ } | foreach { Join-Path $_ "ScaleFT\bin\sft.exe" }
    if ($Scope -eq "CurrentUser" -and $env:LOCALAPPDATA) {
        $known = @(Join-Path $env:LOCALAPPDATA "Apps\ScaleFT\bin\sft.exe") + $known
    }
    foreach ($candidate in $known) {
        if (Test-Path $candidate) { return $candidate }
    }

    $dirs = @()
    if ($Product -and $Product.InstallLocation) { $dirs += $Product.InstallLocation }
    $roots = @(${env:ProgramFiles(x86)}, $env:ProgramFiles)
    if ($Scope -eq "CurrentUser") {
        $roots = @((Join-Path $env:LOCALAPPDATA "Apps"), $env:LOCALAPPDATA, (Join-Path $env:LOCALAPPDATA "Programs")) + $roots
    }
    foreach ($root in $roots) {
        if ($root) { $dirs += (Join-Path $root "ScaleFT") }
    }
    foreach ($dir in $dirs) {
        if (-not (Test-Path $dir)) { continue }
        $found = Get-ChildItem -Path $dir -Filter sft.exe -Recurse -File -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($found) { return $found.FullName }
    }
    return $null
}

# Active Setup runs a command once for every user at their first logon (and again whenever its Version
# is raised), which is how "sft register-url-handler" reaches users who log on after an all-users
# install. The registration is per user (it lives in HKCU), so it cannot be done once for the machine.
$script:UrlHandlerActiveSetupKey = "HKLM:\SOFTWARE\Microsoft\Active Setup\Installed Components\OktaPAM-RegisterUrlHandler"

# Creates or updates the Active Setup entry for "sft.exe register-url-handler". The entry's Version is
# raised when the entry is new or its command changed, so every user registers again after a new install.
# Returns $true if the entry was written.
function Set-OktaPamUrlHandlerActiveSetup(){
    param(
        [Parameter(Mandatory=$true)][string]$SftExe,
        [Parameter(Mandatory=$false)][switch]$ForceNewVersion
    )
    $key = $script:UrlHandlerActiveSetupKey
    $command = "`"$SftExe`" register-url-handler"
    if ((Test-Path $key) -and -not $ForceNewVersion) {
        $current = (Get-ItemProperty -Path $key -ErrorAction SilentlyContinue).StubPath
        if ($current -eq $command) { return $false }
    }
    New-Item -Path $key -Force | Out-Null
    Set-ItemProperty -Path $key -Name "(Default)" -Value "Okta Privileged Access: register the sft URL handler"
    Set-ItemProperty -Path $key -Name "StubPath" -Value $command
    # Components are compared numerically, so a later date always wins
    $version = (Get-Date).ToUniversalTime().ToString("yyyy,MM,dd,HHmm")
    Set-ItemProperty -Path $key -Name "Version" -Value $version
    Write-OktaPamLog "Registered the logon step that runs 'sft register-url-handler' once for each user (Active Setup version $version)"
    return $true
}

function Remove-OktaPamUrlHandlerActiveSetup(){
    if (Test-Path $script:UrlHandlerActiveSetupKey) {
        Remove-Item -Path $script:UrlHandlerActiveSetupKey -Recurse -Force
        Write-OktaPamLog "Removed the logon step that registers the sft URL handler"
    }
}

# Runs "sft register-url-handler" for the account running this. Returns $true on success.
function Invoke-OktaPamRegisterUrlHandler(){
    param([Parameter(Mandatory=$true)][string]$SftExe)
    $output = & $SftExe register-url-handler 2>&1
    $exitCode = $LASTEXITCODE
    foreach ($line in @($output)) {
        if ("$line".Trim()) { Write-OktaPamLog "sft: $line" }
    }
    return ($exitCode -eq 0)
}

# "sft config rdp.screensize" is applied once ever for each user. Unlike the URL handler entry above,
# this Active Setup entry keeps a fixed Version that is never raised, so a user who has been through it
# (here or at logon) is not run again after a reinstall or upgrade, and keeps any size they change later.
$script:RdpScreenSize = "1024x768"
$script:RdpActiveSetupKey = "HKLM:\SOFTWARE\Microsoft\Active Setup\Installed Components\OktaPAM-ConfigRdpScreenSize"
$script:RdpActiveSetupUserKey = "HKCU:\Software\Microsoft\Active Setup\Installed Components\OktaPAM-ConfigRdpScreenSize"
$script:RdpActiveSetupVersion = "1,0,0,0"

# Creates the Active Setup entry on first use. After that only the command is kept current (for
# example if sft moved); the Version is left alone so nobody runs it twice.
function Set-OktaPamRdpScreenSizeActiveSetup(){
    param([Parameter(Mandatory=$true)][string]$SftExe)
    $key = $script:RdpActiveSetupKey
    $command = "`"$SftExe`" config rdp.screensize $($script:RdpScreenSize)"
    $isNew = -not (Test-Path $key)
    if ($isNew) {
        New-Item -Path $key -Force | Out-Null
        Set-ItemProperty -Path $key -Name "(Default)" -Value "Okta Privileged Access: set the sft RDP screen size"
    }
    if ($isNew -or (Get-ItemProperty -Path $key).StubPath -ne $command) {
        Set-ItemProperty -Path $key -Name "StubPath" -Value $command
    }
    if ($isNew) {
        # The Version goes in last so the entry is complete before any logon can use it
        Set-ItemProperty -Path $key -Name "Version" -Value $script:RdpActiveSetupVersion
        Write-OktaPamLog "Registered the logon step that runs 'sft config rdp.screensize $($script:RdpScreenSize)' once for each user"
    }
}

function Remove-OktaPamRdpScreenSizeActiveSetup(){
    if (Test-Path $script:RdpActiveSetupKey) {
        Remove-Item -Path $script:RdpActiveSetupKey -Recurse -Force
        Write-OktaPamLog "Removed the logon step that sets the sft RDP screen size"
    }
}

# Runs "sft config rdp.screensize" for the account running this, unless this account has already been
# through it. Marking the account the same way Active Setup does keeps its logon step from running again.
function Invoke-OktaPamRdpScreenSize(){
    param([Parameter(Mandatory=$true)][string]$SftExe)
    $done = (Get-ItemProperty -Path $script:RdpActiveSetupUserKey -ErrorAction SilentlyContinue).Version
    if ($done) {
        Write-OktaPamLog "rdp.screensize was already set for this account - leaving it alone"
        return
    }
    $output = & $SftExe config rdp.screensize $script:RdpScreenSize 2>&1
    $exitCode = $LASTEXITCODE
    foreach ($line in @($output)) {
        if ("$line".Trim()) { Write-OktaPamLog "sft: $line" }
    }
    if ($exitCode -ne 0) {
        Write-OktaPamLog "'sft config rdp.screensize $($script:RdpScreenSize)' failed for this account. It will be run at the account's next logon." "WARNING"
        return
    }
    New-Item -Path $script:RdpActiveSetupUserKey -Force | Out-Null
    Set-ItemProperty -Path $script:RdpActiveSetupUserKey -Name "Version" -Value $script:RdpActiveSetupVersion
    Write-OktaPamLog "Set the sft RDP screen size to $($script:RdpScreenSize) for $([Security.Principal.WindowsIdentity]::GetCurrent().Name)"
}

function Remove-OktaPamClientProduct(){
    param([Parameter(Mandatory=$true)]$Product)
    Assert-OktaPamMsiAllowed
    if (-not $Product.ProductCode) {
        throw "Cannot uninstall $($Product.DisplayName): no product code was found in the Uninstall registry key."
    }
    Write-OktaPamLog "Uninstalling $($Product.DisplayName) $($Product.DisplayVersion) ($($Product.ProductCode))..."
    $log = Join-Path (Get-OktaPamTempDirectory) "sft_client_uninstall.log"
    $status = Start-Process -FilePath msiexec -ArgumentList /x,$Product.ProductCode,/qn,/L*V!,$log -Wait -PassThru
    # 3010 means success but a restart is pending
    if ($status.ExitCode -ne 0 -and $status.ExitCode -ne 3010) {
        throw "msiexec uninstall failed with exit code: $($status.ExitCode) Log: $log"
    }
    Write-OktaPamLog "Client uninstalled"
    if ($Product.Scope -eq "AllUsers") {
        Remove-OktaPamUrlHandlerActiveSetup
        Remove-OktaPamRdpScreenSizeActiveSetup
    }
}

# Runs "sft fleet enroll --token-file <file>". The token goes into a temporary file that only SYSTEM
# and Administrators can read, and the file is always deleted afterwards. Returns $true on success.
function Invoke-OktaPamFleetEnroll(){
    param(
        [Parameter(Mandatory=$true)][string]$SftExe,
        [Parameter(Mandatory=$true)][string]$Token
    )
    $dir = Split-Path -Parent (Get-OktaPamFleetFlagPath)
    New-Item -ItemType directory -Path $dir -Force | Out-Null
    $tokenFile = Join-Path $dir ("fleet-enroll-{0}.token" -f [guid]::NewGuid().ToString("N"))
    try {
        New-Item -ItemType file -Path $tokenFile -Force | Out-Null
        # Restrict access before the secret is written (S-1-5-18 = SYSTEM, S-1-5-32-544 = Administrators)
        & icacls.exe $tokenFile /inheritance:r /grant:r "*S-1-5-18:(F)" "*S-1-5-32-544:(F)" | Out-Null
        if ($LASTEXITCODE -ne 0) {
            throw "Could not restrict access to the temporary token file (icacls exit code $LASTEXITCODE)"
        }
        Set-Content -Path $tokenFile -Value $Token -NoNewline -Encoding ASCII

        Write-OktaPamLog "Running: sft fleet enroll --token-file <temporary token file>"
        $output = & $SftExe fleet enroll --token-file $tokenFile 2>&1
        $exitCode = $LASTEXITCODE
        foreach ($line in @($output)) {
            $text = "$line".Replace($Token, "***")
            if ($text.Trim()) { Write-OktaPamLog "sft: $text" }
        }
        if ($exitCode -ne 0) {
            Write-OktaPamLog "sft fleet enroll failed with exit code $exitCode" "ERROR"
            return $false
        }
        return $true
    } finally {
        Remove-Item -Force $tokenFile -ErrorAction SilentlyContinue
    }
}

# The 8.3 form of a path, which can sit unquoted in an ssh config file. Returns the path unchanged
# when the volume has no short names.
function Get-OktaPamShortPath(){
    param([Parameter(Mandatory=$true)][string]$Path)
    try {
        $fso = New-Object -ComObject Scripting.FileSystemObject
        $item = if (Test-Path -Path $Path -PathType Container) { $fso.GetFolder($Path) } else { $fso.GetFile($Path) }
        return $item.ShortPath
    } catch {
        return $Path
    }
}

# Matches the Match stanza written by set-ssh-config.cmd or by Set-OktaPamSshConfig, so it can be replaced
$script:SshStanzaPattern = '(?m)^# This Match stanza allows SSH to leverage sft\.exe[^\r\n]*\r?\n^Match exec [^\r\n]*(?:\r?\n|$)(?:^[ \t]+(?:ProxyCommand|UserKnownHostsFile)[^\r\n]*(?:\r?\n|$))*'

# Writes the sft Match stanza to the current user's ~/.ssh/config, replacing an existing one so a
# moved or upgraded client does not leave a stale path behind. Returns $true if the file was changed.
function Set-OktaPamSshConfigFile(){
    param([Parameter(Mandatory=$true)][string]$SftExe)

    if ([Security.Principal.WindowsIdentity]::GetCurrent().User.Value -eq "S-1-5-18") {
        Write-OktaPamLog "Running as SYSTEM - the ssh config would go in the SYSTEM profile, which is not useful. Skipping." "WARNING"
        return $false
    }

    $sft = Get-OktaPamShortPath $SftExe
    $sftArg = if ($sft -match '\s') { "`"$sft`"" } else { $sft }
    $matchArg = $sftArg.Replace('"', '\"')
    $knownHosts = Join-Path (Get-OktaPamShortPath $env:USERPROFILE) "AppData\Local\ScaleFT\proxycommand_known_hosts"
    $knownHostsArg = if ($knownHosts -match '\s') { "`"$knownHosts`"" } else { $knownHosts }
    if ($sft -match '\s' -or $knownHosts -match '\s') {
        Write-OktaPamLog "8.3 short paths are not available here, so quoted paths are written to the ssh config. If ssh cannot start sft, check the paths in it." "WARNING"
    }

    $nl = "`r`n"
    $stanza = ("# This Match stanza allows SSH to leverage sft.exe for server name resolution and authentication.",
               "Match exec `"$matchArg resolve -q %h`"",
               "    ProxyCommand $sftArg proxycommand %h",
               "    UserKnownHostsFile $knownHostsArg") -join $nl
    $stanza += $nl

    $sshDir = Join-Path $env:USERPROFILE ".ssh"
    $configPath = Join-Path $sshDir "config"
    New-Item -ItemType directory -Path $sshDir -Force | Out-Null

    $current = if (Test-Path $configPath) { [System.IO.File]::ReadAllText($configPath) } else { "" }
    $count = [regex]::Matches($current, $script:SshStanzaPattern).Count
    if ($count -eq 1 -and [regex]::Match($current, $script:SshStanzaPattern).Value -eq $stanza) {
        Write-OktaPamLog "$configPath already has the sft Match stanza"
        return $false
    }

    if ($count -gt 0) {
        # Keep the first position, drop duplicates left by running the cmd script more than once
        $backup = "$configPath.oktapam.bak"
        Copy-Item -Path $configPath -Destination $backup -Force
        Write-OktaPamLog "Replacing $count existing sft Match stanza(s) in $configPath (backup: $backup)"
        $script:SshStanzaSeen = 0
        $evaluator = [System.Text.RegularExpressions.MatchEvaluator]{
            param($m)
            $script:SshStanzaSeen++
            if ($script:SshStanzaSeen -eq 1) { $stanza } else { "" }
        }
        $updated = [regex]::Replace($current, $script:SshStanzaPattern, $evaluator)
    } else {
        Write-OktaPamLog "Adding the sft Match stanza to $configPath"
        $prefix = if ($current -and -not $current.EndsWith("`n")) { $nl } else { "" }
        $updated = $current + $prefix + $stanza
    }

    # UTF-8 without a byte order mark, which ssh does not accept at the start of its config
    [System.IO.File]::WriteAllText($configPath, $updated, (New-Object System.Text.UTF8Encoding($false)))
    return $true
}

<#
 .Synopsis
  Configures ssh to use the sft client, like set-ssh-config.cmd.

 .Description
  Adds a Match stanza to the current user's ~/.ssh/config so a plain "ssh <server>" (and anything
  that uses ssh, such as scp) resolves and authenticates through sft. It finds sft.exe in the
  all-users location (C:\Program Files (x86)\ScaleFT\bin) or the per-user location
  (%LOCALAPPDATA%\Apps\ScaleFT\bin). Unlike the cmd script it can be run again safely: an existing
  stanza is replaced rather than duplicated, with the old file saved as config.oktapam.bak.

  The config belongs to the account that runs this, so each user runs it for themselves. It is skipped
  when run as SYSTEM.
#>
function Set-OktaPamSshConfig(){
    [CmdletBinding(PositionalBinding=$false)]
    param()
    process{
        $ErrorActionPreference = "Stop";
        $product = Get-OktaPamInstalledProduct -Kind Client
        $sft = Get-OktaPamClientExe -Product $product -Scope CurrentUser
        if (-not $sft) {
            throw "ScaleFT Client Tools is not installed. Install it with Install-OktaPamClient first."
        }
        Write-OktaPamLog "Using $sft"
        Set-OktaPamSshConfigFile -SftExe $sft | Out-Null
    }
}

function Show-OktaPamClientUsage(){
    Write-Host @"
Usage: Install-OktaPamClient [-AllUsers | -CurrentUser] [options]

  -AllUsers                   Install for every user of this machine (run as administrator)
  -CurrentUser                Install for the current user only (the default)
  -FleetEnrollmentToken <t>   Fleet enroll the client with this token (-AllUsers only)
  -ToolsVersion <x.y.z>       Install a specific version
  -Upgrade                    Upgrade an installed client to the latest version
  -VersionsBehind <n>         Install the release n versions behind the latest (0 = latest)
  -ConfigureSsh               Add the sft Match stanza to ~/.ssh/config (like set-ssh-config.cmd)
  -Reenroll                   Fleet enroll again even if this module already did (needs a token)
  -Reinstall                  Uninstall the client first, then install it again
  -Help                       Show this usage

Examples:
  Install-OktaPamClient
  Install-OktaPamClient -ConfigureSsh
  Install-OktaPamClient -AllUsers
  Install-OktaPamClient -AllUsers -FleetEnrollmentToken <token>
  Install-OktaPamClient -AllUsers -Upgrade

Related: Get-OktaPamClientVersion, Set-OktaPamSshConfig, Uninstall-OktaPamClient
Full help: Get-Help Install-OktaPamClient -Full
"@
}

<#
 .Synopsis
  Installs the Okta Privileged Access client (sft), for the current user or for all users.

 .Description
  Downloads the ScaleFT Client Tools MSI, checks its signature, size and SHA3-512, and installs it
  either for the current user (-CurrentUser, the default) or for every user of the machine
  (-AllUsers). A machine must use one or the other, not both, so the install stops if the client is
  already installed the other way unless -Reinstall is given.

  With -AllUsers and -FleetEnrollmentToken the client is then fleet enrolled by running
  "sft fleet enroll --token-file". Fleet enrollment is not available for a per-user install. The token
  is created as a Client Enrollment Policy of type Token (Directory > Clients > Enrollment Policies);
  see https://help.okta.com/oie/en-us/content/topics/privileged-access/clients/pam-silent-client-enroll.htm

  An installed client is skipped unless -Upgrade, -ToolsVersion or -VersionsBehind is given, so the
  command is safe to run repeatedly. A completed fleet enrollment is remembered and not repeated
  unless -Reenroll is given.

  After an -AllUsers install the module runs "sft register-url-handler" for the account running it.
  That registration is per user, so it also adds an Active Setup entry (HKLM\SOFTWARE\Microsoft\Active
  Setup\Installed Components\OktaPAM-RegisterUrlHandler) that makes Windows run the same command once
  for every other user at their first logon. Users who are already signed in get it at their next
  logon. Each install or upgrade raises the entry's version so everyone registers again, and
  uninstalling the client removes the entry.

  It likewise runs "sft config rdp.screensize 1024x768" for the account running the module and, through
  a second Active Setup entry (OktaPAM-ConfigRdpScreenSize), once for every other user at their first
  logon. That entry's version is never raised, so each user gets it only once ever: a reinstall or
  upgrade does not run it again, and a size the user chooses later is kept.

  -AllUsers needs an elevated session. -CurrentUser does not; if it is run elevated it installs for
  the elevated account, which may not be the signed-in user. Progress is logged to the console and to C:\sftd_bootstrap.log
  (the file is skipped when the session cannot write to it).

 .Parameter AllUsers
  Installs for every user of this machine (ALLUSERS=1). Requires administrator rights.

 .Parameter CurrentUser
  Installs for the current user only. This is the default when neither -AllUsers nor -CurrentUser is given.

 .Parameter FleetEnrollmentToken
  Optional, the fleet enrollment token. Only valid with -AllUsers.

 .Parameter ToolsVersion
  Optional, version to install, for example 1.118.1. Implies -Upgrade.

 .Parameter VersionsBehind
  Optional, installs the release N versions behind the latest (0 = latest). Only the releases listed
  in dull.json (the newest 5) can be selected. Implies -Upgrade; cannot be combined with -ToolsVersion.

 .Parameter Upgrade
  Optional, upgrades an installed client to the latest version (or the one selected). A client already
  at or above the target is left alone.

 .Parameter ConfigureSsh
  Optional, adds the sft Match stanza to ~/.ssh/config, as set-ssh-config.cmd does, so plain ssh and scp
  go through sft. It is written for the account running the command only, so after an -AllUsers
  install every other user runs Set-OktaPamSshConfig themselves. Works with both install scopes.

 .Parameter Reenroll
  Optional, runs fleet enrollment again even if it was already done. Requires -FleetEnrollmentToken.

 .Parameter Reinstall
  Optional, uninstalls the client first. Required to switch between per-user and all-users, or to
  go back to an older version.

 .Example
   # Installs for the current user
   Install-OktaPamClient

 .Example
   # Install for all users and fleet enroll
   Install-OktaPamClient -AllUsers -FleetEnrollmentToken <token>

 .Example
   # Install for the current user and set up ssh
   Install-OktaPamClient -ConfigureSsh

 .Example
   # Move from a per-user install to an all-users install
   Install-OktaPamClient -AllUsers -Reinstall
#>
function Install-OktaPamClient(){
    [CmdletBinding(PositionalBinding=$false)]
    param(
        [Parameter(Mandatory=$false)][Alias("h")][switch]$Help,
        [Parameter(Mandatory=$false)][switch]$AllUsers,
        [Parameter(Mandatory=$false)][switch]$CurrentUser,
        [Parameter(Mandatory=$false)][ValidateScript({
            if ($_ -notmatch '^[^\s/-]\S*$') { throw "FleetEnrollmentToken must not contain whitespace or start with '-' or '/' - '$_' looks like an option, not a token." }
            $true
        })][string]$FleetEnrollmentToken,
        [Parameter(Mandatory=$false)][ValidateScript({
            if ($_ -notmatch '^\d+\.\d+\.\d+$') { throw "ToolsVersion must look like 1.118.1, not '$_'." }
            $true
        })][string]$ToolsVersion,
        [Parameter(Mandatory=$false)][ValidateRange(0,50)][int]$VersionsBehind,
        [Parameter(Mandatory=$false)][switch]$Upgrade,
        [Parameter(Mandatory=$false)][switch]$ConfigureSsh,
        [Parameter(Mandatory=$false)][switch]$Reenroll,
        [Parameter(Mandatory=$false)][switch]$Reinstall
    )
    process{
        if ($Help) {
            Show-OktaPamClientUsage
            return
        }

        $ErrorActionPreference = "Stop";

        if ($AllUsers -and $CurrentUser) {
            throw "-AllUsers and -CurrentUser cannot be used together."
        }
        # Per user unless -AllUsers is given
        $scope = if ($AllUsers) { "AllUsers" } else { "CurrentUser" }
        $haveToken = $PSBoundParameters.ContainsKey("FleetEnrollmentToken")
        $explicitVersion = $PSBoundParameters.ContainsKey("ToolsVersion")
        $explicitBehind = $PSBoundParameters.ContainsKey("VersionsBehind")
        if ($haveToken -and -not $AllUsers) {
            throw "-FleetEnrollmentToken is only supported with -AllUsers. Fleet enrollment is not available for a per-user install."
        }
        if ($Reenroll -and -not $haveToken) {
            throw "-Reenroll needs -FleetEnrollmentToken."
        }
        if ($explicitVersion -and $explicitBehind) {
            throw "-ToolsVersion and -VersionsBehind cannot be used together."
        }
        $doUpgrade = $Upgrade -or $explicitVersion -or $explicitBehind

        if ($AllUsers) {
            Assert-OktaPamAdministrator
        } elseif (([Security.Principal.WindowsPrincipal] [Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
            Write-OktaPamLog "Running elevated: -CurrentUser installs for the elevated account ($([Security.Principal.WindowsIdentity]::GetCurrent().Name)), which may not be the signed-in user" "WARNING"
        }

        # A machine uses one install scope or the other. Only the current user's per-user install is visible from here.
        $existing = Get-OktaPamInstalledProduct -Kind Client
        if ($existing -and $existing.Scope -ne $scope -and -not $Reinstall) {
            $have = if ($existing.Scope -eq "AllUsers") { "for all users" } else { "for the current user" }
            throw "$($existing.DisplayName) $($existing.DisplayVersion) is already installed $have. A client must not be installed both per user and for all users. Add -Reinstall to replace it."
        }

        if ($Reinstall -and $existing) {
            Assert-OktaPamMsiAllowed
            Write-OktaPamLog "Force reinstallation requested - removing the existing client..." "WARNING"
            Remove-OktaPamClientProduct -Product $existing
            $existing = $null
        }
        if ($Reinstall -or $Reenroll) {
            $flag = Get-OktaPamFleetFlagPath
            if (Test-Path $flag) {
                Write-OktaPamLog "Clearing the fleet enrollment marker: $flag"
                Remove-Item -Force $flag
            }
        }

        $needInstall = $true
        $installedNow = $false
        if ($existing -and -not $doUpgrade) {
            Write-OktaPamLog "$($existing.DisplayName) $($existing.DisplayVersion) is already installed. Skipping installation. Use -Upgrade to upgrade or -Reinstall to reinstall."
            $needInstall = $false
        }

        if ($needInstall) {
            $baseUrl = $script:ClientBaseUrl
            $releases = @(Get-OktaPamReleases -BaseUrl $baseUrl)
            $releaseIndex = if ($explicitBehind) { $VersionsBehind } else { 0 }
            if ($releaseIndex -ge $releases.Count) {
                throw "-VersionsBehind $VersionsBehind is out of range: only $($releases.Count) releases are available (0 = latest)."
            }
            $release = $releases[$releaseIndex]
            $expectedRelease = if ($explicitVersion) { $releases | where { $_.Version -eq $ToolsVersion } | select -First 1 } else { $release }

            if ($explicitVersion) {
                $targetVersion = $ToolsVersion
                $installerURL = "$baseUrl/v$($ToolsVersion)/ScaleFT-$($ToolsVersion).msi"
            } else {
                $targetVersion = $release.Version
                $installerURL = $release.Url
            }
            if ($explicitBehind) {
                Write-OktaPamLog "Selected release $VersionsBehind version(s) behind the latest: $targetVersion"
            }
            Write-OktaPamLog "Target version: $targetVersion"
            Write-OktaPamLog "MSI URL: $installerURL"

            if ($existing) {
                $installedVersion = ConvertTo-OktaPamVersion $existing.DisplayVersion
                $target = $null
                if ($installedVersion -and [version]::TryParse($targetVersion, [ref]$target)) {
                    if ($installedVersion -ge $target) {
                        Write-OktaPamLog "Installed version $installedVersion is already at or above $targetVersion. Nothing to do. To install an older version, run with -Reinstall -ToolsVersion $targetVersion."
                        $needInstall = $false
                    } else {
                        Write-OktaPamLog "Upgrading from $installedVersion to $targetVersion"
                    }
                } else {
                    Write-OktaPamLog "Could not compare installed and target versions - proceeding with installation" "WARNING"
                }
            }
        }

        if ($needInstall) {
            Assert-OktaPamMsiAllowed
            $download = Get-OktaPamVerifiedInstaller -Url $installerURL -ExpectedRelease $expectedRelease -TargetVersion $targetVersion
            $msiPath = $download.Path
            $msiLog = $download.Log

            # ALLUSERS=1 installs for everyone. A per-user install passes no scope properties and relies
            # on the MSI's default, which is per user.
            $scopeArgs = if ($AllUsers) { @("ALLUSERS=1") } else { @() }
            Write-OktaPamLog "Starting msiexec on $($msiPath) ($scope)"
            Write-OktaPamLog "MSI Log path: $($msiLog)"
            $status = Start-Process -FilePath msiexec -ArgumentList (@("/i", $msiPath) + $scopeArgs + @("/qn", "/L*V!", $msiLog)) -Wait -PassThru

            # 3010 means success but a restart is pending
            if ($status.ExitCode -ne 0 -and $status.ExitCode -ne 3010) {
                if ($status.ExitCode -eq 1638) {
                    Write-OktaPamLog "Another version of the client is already installed. Use -Reinstall to replace it (required for a downgrade)." "ERROR"
                }
                throw "msiexec failed with exit code: $($status.ExitCode) Log: $($msiLog)"
            }
            if ($status.ExitCode -eq 3010) {
                Write-OktaPamLog "A restart is required to finish the installation" "WARNING"
            }

            Write-OktaPamLog "Removing $($msiPath)"
            Remove-Item -Force $msiPath

            $existing = Get-OktaPamInstalledProduct -Kind Client
            if ($existing) {
                Write-OktaPamLog "Installation verified - $($existing.DisplayName) $($existing.DisplayVersion) ($($existing.Scope))"
            } else {
                Write-OktaPamLog "Could not confirm the installation from the Uninstall registry keys - check $msiLog" "WARNING"
            }
            Write-OktaPamLog "Okta Privileged Access client installed successfully" "SUCCESS"
            $installedNow = $true
        }

        # The URL handler is registered per user, so an all-users install registers it for the account
        # running this and leaves a logon step that does the same for every other user's first logon.
        if ($AllUsers) {
            try {
                $sftExe = Get-OktaPamClientExe -Product $existing -Scope $scope
                if (-not $sftExe) {
                    throw "Could not find sft.exe"
                }
                $changed = Set-OktaPamUrlHandlerActiveSetup -SftExe $sftExe -ForceNewVersion:$installedNow
                if ($installedNow -or $changed) {
                    if ([Security.Principal.WindowsIdentity]::GetCurrent().User.Value -eq "S-1-5-18") {
                        Write-OktaPamLog "Running as SYSTEM - not registering the URL handler for this account. Each user registers it at their next logon." "WARNING"
                    } elseif (Invoke-OktaPamRegisterUrlHandler -SftExe $sftExe) {
                        Write-OktaPamLog "Registered the sft URL handler for $([Security.Principal.WindowsIdentity]::GetCurrent().Name)"
                    } else {
                        Write-OktaPamLog "'sft register-url-handler' failed for this account. It will be run again at each user's next logon." "WARNING"
                    }
                }
            } catch {
                Write-OktaPamLog "Could not set up URL handler registration: $($_.Exception.Message)" "WARNING"
            }

            # The RDP screen size is also per user, but is applied only once ever for each of them
            try {
                if (-not $sftExe) {
                    $sftExe = Get-OktaPamClientExe -Product $existing -Scope $scope
                }
                if (-not $sftExe) {
                    throw "Could not find sft.exe"
                }
                Set-OktaPamRdpScreenSizeActiveSetup -SftExe $sftExe
                if ([Security.Principal.WindowsIdentity]::GetCurrent().User.Value -eq "S-1-5-18") {
                    Write-OktaPamLog "Running as SYSTEM - not setting the RDP screen size for this account. Each user gets it at their first logon." "WARNING"
                } else {
                    Invoke-OktaPamRdpScreenSize -SftExe $sftExe
                }
            } catch {
                Write-OktaPamLog "Could not set up the RDP screen size: $($_.Exception.Message)" "WARNING"
            }
        }

        # Done before fleet enrollment so a failed enrollment does not skip it; a failure is reported at the end
        $sshError = $null
        if ($ConfigureSsh) {
            try {
                if ($AllUsers) {
                    Write-OktaPamLog "-ConfigureSsh only updates the ssh config of the account running this command ($([Security.Principal.WindowsIdentity]::GetCurrent().Name)). Other users can run Set-OktaPamSshConfig." "WARNING"
                }
                $sftForSsh = Get-OktaPamClientExe -Product $existing -Scope $scope
                if (-not $sftForSsh) {
                    throw "Could not find sft.exe to put in the ssh config."
                }
                Set-OktaPamSshConfigFile -SftExe $sftForSsh | Out-Null
            } catch {
                $sshError = $_.Exception.Message
                Write-OktaPamLog "ssh config was not updated: $sshError" "ERROR"
            }
        }

        if ($haveToken) {
            if ((Test-Path (Get-OktaPamFleetFlagPath)) -and -not $Reenroll) {
                Write-OktaPamLog "Fleet enrollment was already completed on this machine. Skipping. Use -Reenroll to enroll again."
            } else {
                $sft = Get-OktaPamClientExe -Product $existing -Scope $scope
                if (-not $sft) {
                    throw "Could not find sft.exe to run fleet enrollment. Check the install location, or run 'sft fleet enroll --token-file <file>' manually."
                }
                Write-OktaPamLog "Fleet enrolling with $sft"
                if (Invoke-OktaPamFleetEnroll -SftExe $sft -Token $FleetEnrollmentToken) {
                    $flag = Get-OktaPamFleetFlagPath
                    New-Item -ItemType directory -Path (Split-Path -Parent $flag) -Force | Out-Null
                    "Fleet enrolled on $(Get-Date)" | Out-File $flag -Encoding "ASCII" -Force
                    Write-OktaPamLog "Fleet enrollment completed successfully" "SUCCESS"
                } else {
                    throw "Fleet enrollment failed. See the sft output above, and check the token and that this machine can reach Okta Privileged Access."
                }
            }
        }

        if ($sshError) {
            throw "The client was installed but the ssh config was not updated: $sshError"
        }
    }
}

<#
 .Synopsis
  Uninstalls the Okta Privileged Access client (sft).

 .Description
  Uninstalls the ScaleFT Client Tools MSI, whether it was installed for all users or for the current
  user, and clears the fleet enrollment marker. An all-users install needs an elevated session.
  Fleet enrollment data kept by the client itself is not touched.
#>
function Uninstall-OktaPamClient(){
    [CmdletBinding(PositionalBinding=$false)]
    param()
    process{
        $ErrorActionPreference = "Stop";
        $product = Get-OktaPamInstalledProduct -Kind Client
        if (-not $product) {
            Write-OktaPamLog "No installed client found for the current user or all users"
            return
        }
        if ($product.Scope -eq "AllUsers") {
            Assert-OktaPamAdministrator
        }
        Remove-OktaPamClientProduct -Product $product
        $flag = Get-OktaPamFleetFlagPath
        if ((Test-Path $flag) -and $product.Scope -eq "AllUsers") {
            Remove-Item -Force $flag
        }
    }
}

<#
 .Synopsis
  Lists the available OktaPAM client versions and the installed version, if any.

 .Description
  Returns one object per available release, newest first, with:
    Index      the value to pass to Install-OktaPamClient -VersionsBehind (0 = latest)
    Version    the release version
    Installed  $true for the release matching the installed client
    Scope      AllUsers or CurrentUser for the installed client, otherwise $null
    Url        the MSI download URL
    Length     the MSI size in bytes
    Sha3512    the published SHA3-512 (base64url) the download is verified against
  Only the releases listed in dull.json (the newest 5) are returned; use -ToolsVersion with
  Install-OktaPamClient for an older one. If the installed version is not among them, it is still
  included with Index set to $null. Does not require administrator rights.

 .Parameter InstalledOnly
  Optional, returns only the installed version (or nothing if the client is not installed) without
  contacting the download server.

 .Example
   Get-OktaPamClientVersion | Format-Table Index, Version, Installed, Scope
#>
function Get-OktaPamClientVersion(){
    [CmdletBinding(PositionalBinding=$false)]
    param(
        [Parameter(Mandatory=$false)][switch]$InstalledOnly
    )
    process{
        $ErrorActionPreference = "Stop";
        $product = Get-OktaPamInstalledProduct -Kind Client
        $installed = if ($product -and $product.DisplayVersion) { ConvertTo-OktaPamVersion $product.DisplayVersion } else { $null }
        $scope = if ($product) { $product.Scope } else { $null }

        if ($InstalledOnly) {
            if ($installed) {
                [pscustomobject]@{ Index = $null; Version = $installed.ToString(); Installed = $true; Scope = $scope; Url = $null; Length = $null; Sha3512 = $null }
            }
            return
        }

        $releases = @(Get-OktaPamReleases -BaseUrl $script:ClientBaseUrl)
        $found = $false
        foreach ($r in $releases) {
            $isInstalled = [bool]($installed -and $r.Version -eq $installed.ToString())
            if ($isInstalled) { $found = $true }
            $r | Add-Member -NotePropertyName Installed -NotePropertyValue $isInstalled -PassThru |
                Add-Member -NotePropertyName Scope -NotePropertyValue $(if ($isInstalled) { $scope } else { $null }) -PassThru
        }
        if ($installed -and -not $found) {
            [pscustomobject]@{ Index = $null; Version = $installed.ToString(); Installed = $true; Scope = $scope; Url = $null; Length = $null; Sha3512 = $null }
        }
    }
}

#endregion

Export-ModuleMember -function Install-OktaPamServerTools, Uninstall-OktaPamServerTools, Clear-OktaPamEnrollment, Test-OktaPamEnrollment, Get-OktaPamServerToolsVersion, Register-OktaPamScheduledTask, Unregister-OktaPamScheduledTask, Install-OktaPamClient, Uninstall-OktaPamClient, Get-OktaPamClientVersion, Set-OktaPamSshConfig
