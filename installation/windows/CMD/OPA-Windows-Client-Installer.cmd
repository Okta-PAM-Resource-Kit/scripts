@echo off
setlocal enabledelayedexpansion

:: ============================================================================
:: Okta Privileged Access (OPA) - Windows Client (sft) Installer
:: ============================================================================
:: Installs the Okta Privileged Access client (sft, "ScaleFT Client Tools") for the
:: current user or for all users, and can fleet enroll it and set up ssh.
::
:: Usage: OPA-Windows-Client-Installer.cmd [OPTIONS]
::
:: Options:
::   /currentuser      - Install for the current user only (the default)
::   /allusers         - Install for every user of this machine (ALLUSERS=1).
::                       Needs an elevated command prompt. After the install it runs
::                       "sft register-url-handler" for the account running the script and
::                       adds an Active Setup entry that runs it once for every other user
::                       at their first logon. It also runs "sft config rdp.screensize
::                       1024x768" for each user, but only once ever
::   /token:VALUE      - Fleet enrollment token. Runs "sft fleet enroll --token-file" after
::                       the install. Only available with /allusers
::   /ssh              - Add the sft Match stanza to the current user's .ssh\config, the
::                       same as set-ssh-config.cmd. Safe to run again
::   /version:VALUE    - Specific client version like "1.118.1" (optional, uses latest)
::   /upgrade          - Upgrade an installed client to the latest version (or to
::                       /version). Does nothing if the installed version is already at or
::                       above the target. /version implies /upgrade
::   /reenroll         - Fleet enroll again even if this script already did. Needs /token
::   /reinstall        - Uninstall the client first, then install it again. Needed to switch
::                       between /currentuser and /allusers, or to go back to an older version
::   /list             - List the available client versions and the installed one, then exit
::                       without installing anything
::
:: A machine must use one install scope or the other, never both.
::
:: The downloaded MSI must have a valid Authenticode signature, and is checked against
:: the size and SHA3-512 published in dull.json. SHA3-512 needs PowerShell 7 on
:: Windows 11 / Server 2025; otherwise only the size is checked and a warning is logged.
::
:: Note: You can use either /switch:value or /switch=value syntax for value parameters
::
:: Examples:
::   OPA-Windows-Client-Installer.cmd
::   OPA-Windows-Client-Installer.cmd /ssh
::   OPA-Windows-Client-Installer.cmd /allusers
::   OPA-Windows-Client-Installer.cmd /allusers /token:eyJzIjoi...
::   OPA-Windows-Client-Installer.cmd /allusers /upgrade
::   OPA-Windows-Client-Installer.cmd /allusers /reinstall
::   OPA-Windows-Client-Installer.cmd /list
:: ============================================================================

:: The (x86) in this path would end a ( ) block early if it were expanded inside one
set "PF86=%ProgramFiles(x86)%"

set "BASE_URL=https://dist.scaleft.com/repos/windows/stable/amd64/windows-client"
set "JSON_URL=%BASE_URL%/dull.json"
set "TEMP_JSON=%TEMP%\scaleft_client_dull.json"
set "TEMP_MSI=%TEMP%\sft_client_installer.msi"
set "MSI_LOG=%TEMP%\sft_client_install.log"
set "FLEET_DIR=%ProgramData%\ScaleFT"
set "FLEET_FLAG=%ProgramData%\ScaleFT\fleet-enrollment.complete"
set "AS_KEY=HKLM\SOFTWARE\Microsoft\Active Setup\Installed Components\OktaPAM-RegisterUrlHandler"
:: "sft config rdp.screensize" is applied once ever for each user (see :SetupRdpScreenSize)
set "RDP_SIZE=1024x768"
set "RDP_KEY=HKLM\SOFTWARE\Microsoft\Active Setup\Installed Components\OktaPAM-ConfigRdpScreenSize"
set "RDP_USER_KEY=HKCU\Software\Microsoft\Active Setup\Installed Components\OktaPAM-ConfigRdpScreenSize"
:: Set by :FindSft
set "SFT_EXE="

:: Only an elevated session can write to the root of C:. High integrity (S-1-16-12288) is an elevated
:: administrator and System (S-1-16-16384) is SYSTEM, for example when run by a deployment tool.
set IS_ADMIN=0
whoami /groups 2>nul | findstr /c:"S-1-16-12288" /c:"S-1-16-16384" >nul && set IS_ADMIN=1
if !IS_ADMIN! equ 1 (
    set "LOG_FILE=C:\sftd_bootstrap.log"
) else (
    set "LOG_FILE=%TEMP%\sft_client_bootstrap.log"
)

:: ============================================================================
:: Parse command line switches
:: ============================================================================
set ALL_USERS=0
set CURRENT_USER=0
set CONFIGURE_SSH=0
set FLEET_TOKEN=
set TOKEN_PROVIDED=0
set SPECIFIC_VERSION=
set DO_UPGRADE=0
set FORCE_REENROLL=0
set FORCE_REINSTALL=0
set LIST_ONLY=0

:: Raw command line: cmd treats = as an argument delimiter, so %~1 loses trailing ==
set "RAW_ARGS=%*"

:parse_args
if "%~1"=="" goto :args_done

set arg=%~1

if /i "!arg!"=="/help" goto :show_help
if /i "!arg!"=="/?" goto :show_help
if /i "!arg!"=="-help" goto :show_help
if /i "!arg!"=="-h" goto :show_help

if /i "!arg!"=="/allusers" (
    set ALL_USERS=1
    shift
    goto :parse_args
)
if /i "!arg!"=="/currentuser" (
    set CURRENT_USER=1
    shift
    goto :parse_args
)
if /i "!arg!"=="/ssh" (
    set CONFIGURE_SSH=1
    shift
    goto :parse_args
)
if /i "!arg!"=="/upgrade" (
    set DO_UPGRADE=1
    shift
    goto :parse_args
)
if /i "!arg!"=="/reenroll" (
    set FORCE_REENROLL=1
    shift
    goto :parse_args
)
if /i "!arg!"=="/reinstall" (
    set FORCE_REINSTALL=1
    shift
    goto :parse_args
)
if /i "!arg!"=="/list" (
    set LIST_ONLY=1
    shift
    goto :parse_args
)

:: /token switch (support both : and = separators)
echo !arg! | findstr /i "^/token[:=]" >nul
if !errorlevel! equ 0 (
    :: Extract value after /token: or /token= (both are 7 chars)
    set FLEET_TOKEN=!arg:~7!
    :: Recover trailing = padding (base64) that cmd strips from arguments
    set "RAW_AFTER=!RAW_ARGS:*/token=!"
    set "RAW_AFTER=!RAW_AFTER:~1!"
    set "RAW_TOKEN="
    for /f "tokens=1" %%t in ("!RAW_AFTER!") do set "RAW_TOKEN=%%~t"
    if defined RAW_TOKEN set "FLEET_TOKEN=!RAW_TOKEN!"
    set TOKEN_PROVIDED=1
    shift
    goto :parse_args
)

:: /version switch (support both : and = separators)
echo !arg! | findstr /i "^/version[:=]" >nul
if !errorlevel! equ 0 (
    :: Extract value after /version: or /version= (both are 9 chars)
    set SPECIFIC_VERSION=!arg:~9!
    :: Asking for a specific version also counts as a request to upgrade
    set DO_UPGRADE=1
    shift
    goto :parse_args
)

call :Log "WARNING: Unknown parameter ignored: !arg!"
shift
goto :parse_args

:args_done

:: Listing needs no elevation and changes nothing
if !LIST_ONLY! equ 1 (
    call :DetectClient
    goto :ListVersions
)

:: ============================================================================
:: Check the options
:: ============================================================================
if !ALL_USERS! equ 1 if !CURRENT_USER! equ 1 (
    call :Log "ERROR: /allusers and /currentuser cannot be used together"
    exit /b 1
)
set SCOPE=CurrentUser
if !ALL_USERS! equ 1 set SCOPE=AllUsers

if !TOKEN_PROVIDED! equ 1 if !ALL_USERS! equ 0 (
    call :Log "ERROR: /token is only supported with /allusers. Fleet enrollment is not available for a per-user install"
    exit /b 1
)
if !FORCE_REENROLL! equ 1 if !TOKEN_PROVIDED! equ 0 (
    call :Log "ERROR: /reenroll needs /token"
    exit /b 1
)
if !TOKEN_PROVIDED! equ 1 if "!FLEET_TOKEN!"=="" (
    call :Log "ERROR: /token needs a value"
    exit /b 1
)
if not "!SPECIFIC_VERSION!"=="" (
    echo !SPECIFIC_VERSION! | findstr /r "^[0-9][0-9]*\.[0-9][0-9]*\.[0-9][0-9]*$" >nul
    if !errorlevel! neq 0 (
        call :Log "ERROR: /version must look like 1.118.1, not !SPECIFIC_VERSION!"
        exit /b 1
    )
)
if !ALL_USERS! equ 1 if !IS_ADMIN! equ 0 (
    call :Log "ERROR: /allusers must be run from an elevated command prompt (Run as administrator)"
    exit /b 1
)
if !ALL_USERS! equ 0 if !IS_ADMIN! equ 1 (
    call :Log "WARNING: Running elevated: the client is installed for the elevated account (%USERNAME%), which may not be the signed-in user"
)

call :Log "INFO: Install scope: !SCOPE!"

:: ============================================================================
:: Check for an existing installation
:: ============================================================================
call :DetectClient
if !CLIENT_INSTALLED! equ 1 (
    call :Log "INFO: Found !CLIENT_NAME! !CLIENT_VERSION! installed for !CLIENT_SCOPE!"
    :: A machine must use one install scope or the other
    if /i not "!CLIENT_SCOPE!"=="!SCOPE!" if !FORCE_REINSTALL! equ 0 (
        call :Log "ERROR: The client is already installed for !CLIENT_SCOPE!, and it must not be installed both per user and for all users"
        call :Log "ERROR: Run with /reinstall to replace it"
        exit /b 1
    )
)

:: ============================================================================
:: Force reinstallation / re-enrollment
:: ============================================================================
if !FORCE_REINSTALL! equ 1 if !CLIENT_INSTALLED! equ 1 (
    call :CheckMsiAllowed
    if !errorlevel! neq 0 exit /b 1
    call :Log "WARNING: Force reinstallation requested - removing the existing client..."
    call :UninstallClient
    if !errorlevel! neq 0 exit /b 1
)
if !FORCE_REINSTALL! equ 1 if exist "!FLEET_FLAG!" del /f /q "!FLEET_FLAG!" 2>nul
if !FORCE_REENROLL! equ 1 if exist "!FLEET_FLAG!" (
    call :Log "INFO: Clearing the fleet enrollment marker: !FLEET_FLAG!"
    del /f /q "!FLEET_FLAG!" 2>nul
)

:: An installed client is left alone unless an upgrade was requested
set INSTALLED_NOW=0
if !CLIENT_INSTALLED! equ 1 if !DO_UPGRADE! equ 0 (
    call :Log "INFO: The client is already installed. Skipping installation. Use /upgrade to upgrade or /reinstall to reinstall."
    goto :post_install
)

call :CheckMsiAllowed
if !errorlevel! neq 0 exit /b 1

:: ============================================================================
:: Determine MSI download URL
:: ============================================================================
if not "!SPECIFIC_VERSION!"=="" (
    call :Log "INFO: Using specific version: !SPECIFIC_VERSION!"
    set MSI_URL=%BASE_URL%/v!SPECIFIC_VERSION!/ScaleFT-!SPECIFIC_VERSION!.msi
    set TARGET_VERSION=!SPECIFIC_VERSION!

    :: Version metadata is still needed to verify the download (best effort here)
    if exist "%TEMP_JSON%" del "%TEMP_JSON%" 2>nul
    powershell -Command "try { Invoke-WebRequest -Uri '%JSON_URL%' -OutFile '%TEMP_JSON%' -UseBasicParsing -ErrorAction Stop } catch { exit 1 }"
    if !errorlevel! neq 0 (
        call :Log "WARNING: Could not download version metadata - the download cannot be verified"
    )
) else (
    call :Log "INFO: Fetching latest version information from %JSON_URL%..."
    powershell -Command "try { Invoke-WebRequest -Uri '%JSON_URL%' -OutFile '%TEMP_JSON%' -UseBasicParsing -ErrorAction Stop } catch { exit 1 }"
    if !errorlevel! neq 0 (
        call :Log "ERROR: Failed to download version metadata from %JSON_URL%"
        call :Log "ERROR: Check network connectivity and URL availability"
        exit /b 1
    )

    :: JSON structure: { "releases": [{ "links": [{ "href": "v1.118.1/ScaleFT-1.118.1.msi" }] }] }
    set "MSI_RELATIVE_PATH="
    for /f "delims=" %%i in ('powershell -Command "$json = Get-Content '%TEMP_JSON%' | ConvertFrom-Json; Write-Output $json.releases[0].links[0].href"') do set MSI_RELATIVE_PATH=%%i
    if "!MSI_RELATIVE_PATH!"=="" (
        call :Log "ERROR: Failed to parse MSI path from JSON metadata"
        exit /b 1
    )
    set MSI_URL=%BASE_URL%/!MSI_RELATIVE_PATH!
    for /f "tokens=1 delims=/" %%v in ("!MSI_RELATIVE_PATH!") do set DETECTED_VERSION=%%v
    set TARGET_VERSION=!DETECTED_VERSION:v=!
    call :Log "INFO: Latest available version: !TARGET_VERSION!"
)
call :Log "INFO: MSI URL: !MSI_URL!"

:: An installed client that is already at or above the target version needs no upgrade
if !CLIENT_INSTALLED! equ 1 (
    call :CompareVersion
    if "!COMPARE_RESULT!"=="CURRENT" (
        call :Log "INFO: Installed version is already at or above !TARGET_VERSION! - nothing to do"
        call :Log "INFO: To install an older version, run with /reinstall /version:!TARGET_VERSION!"
        if exist "%TEMP_JSON%" del "%TEMP_JSON%" 2>nul
        goto :post_install
    )
)

:: ============================================================================
:: Download, verify and install the MSI
:: ============================================================================
if exist "!TEMP_MSI!" del "!TEMP_MSI!" 2>nul
call :Log "INFO: Downloading the client MSI to !TEMP_MSI!..."
powershell -Command "try { Invoke-WebRequest -Uri '!MSI_URL!' -OutFile '!TEMP_MSI!' -UseBasicParsing -ErrorAction Stop } catch { exit 1 }"
if !errorlevel! neq 0 (
    call :Log "ERROR: Failed to download MSI from !MSI_URL!"
    call :Log "ERROR: Check network connectivity and URL availability"
    exit /b 1
)
if not exist "!TEMP_MSI!" (
    call :Log "ERROR: Download appeared to succeed but the MSI file was not found at !TEMP_MSI!"
    exit /b 1
)
for %%A in ("!TEMP_MSI!") do set MSI_SIZE=%%~zA
if !MSI_SIZE! lss 1000000 (
    call :Log "ERROR: Downloaded file is too small (!MSI_SIZE! bytes) - may be an error page, not an MSI"
    del "!TEMP_MSI!" 2>nul
    exit /b 1
)
call :Log "INFO: MSI downloaded successfully (!MSI_SIZE! bytes)"

:: Verify the Authenticode signature, then the size and SHA3-512 published in dull.json
set VERIFY_MSI=!TEMP_MSI!
call :VerifySignature
if "!SIG_FAILED!"=="1" (
    call :Log "ERROR: The downloaded MSI does not have a valid Authenticode signature - not installing it"
    del "!TEMP_MSI!" 2>nul
    if exist "%TEMP_JSON%" del "%TEMP_JSON%" 2>nul
    exit /b 1
)
set VERIFY_VERSION=!TARGET_VERSION!
set VERIFY_JSON=%TEMP_JSON%
call :VerifyDownload
if exist "%TEMP_JSON%" del "%TEMP_JSON%" 2>nul
if "!VERIFY_FAILED!"=="1" (
    call :Log "ERROR: The downloaded MSI does not match dull.json - not installing it"
    del "!TEMP_MSI!" 2>nul
    exit /b 1
)

:: ALLUSERS=1 installs for everyone. A per-user install passes no scope property.
set "MSI_PROPS="
if !ALL_USERS! equ 1 set "MSI_PROPS=ALLUSERS=1"
call :Log "INFO: Installing the Okta Privileged Access client (!SCOPE!)..."
start /wait "" msiexec /qn /i "!TEMP_MSI!" !MSI_PROPS! /L*V "!MSI_LOG!"
set MSI_RC=!errorlevel!
:: 3010 means success but a restart is pending
if !MSI_RC! neq 0 if !MSI_RC! neq 3010 (
    call :Log "ERROR: Failed to install the client (Exit Code: !MSI_RC!)"
    if !MSI_RC! equ 1638 call :Log "ERROR: Another version of the client is already installed - run with /reinstall to replace it (required for a downgrade)"
    call :Log "ERROR: Check !MSI_LOG! for details"
    del "!TEMP_MSI!" 2>nul
    exit /b 1
)
if !MSI_RC! equ 3010 call :Log "WARNING: A restart is required to finish the installation"
del "!TEMP_MSI!" 2>nul
set INSTALLED_NOW=1

call :DetectClient
if !CLIENT_INSTALLED! equ 1 (
    call :Log "INFO: Installation verified - !CLIENT_NAME! !CLIENT_VERSION! (!CLIENT_SCOPE!)"
) else (
    call :Log "WARNING: Could not confirm the installation from the Uninstall registry keys - check !MSI_LOG!"
)
call :Log "SUCCESS: Okta Privileged Access client installed"

:post_install
set EXIT_CODE=0

call :FindSft

:: ============================================================================
:: All users: register the URL handler now and for every user's first logon
:: ============================================================================
if !ALL_USERS! equ 1 (
    if defined SFT_EXE (
        call :SetupUrlHandler
        call :SetupRdpScreenSize
    ) else (
        call :Log "WARNING: Could not find sft.exe - the URL handler was not registered"
    )
)

:: ============================================================================
:: ssh config (before fleet enrollment, so a failed enrollment does not skip it)
:: ============================================================================
if !CONFIGURE_SSH! equ 1 (
    if !ALL_USERS! equ 1 call :Log "WARNING: /ssh only updates the ssh config of the account running this script (%USERNAME%). Other users can run set-ssh-config.cmd"
    if defined SFT_EXE (
        call :ConfigureSsh
        if !errorlevel! neq 0 set EXIT_CODE=1
    ) else (
        call :Log "ERROR: Could not find sft.exe, so the ssh config was not updated"
        set EXIT_CODE=1
    )
)

:: ============================================================================
:: Fleet enrollment
:: ============================================================================
if !TOKEN_PROVIDED! equ 1 (
    call :FleetEnroll
    if !errorlevel! neq 0 set EXIT_CODE=1
)

if !EXIT_CODE! equ 0 (
    echo.
    echo ============================================================================
    echo Done.  Log file: %LOG_FILE%
    if exist "%MSI_LOG%" echo MSI log: %MSI_LOG%
    echo ============================================================================
) else (
    call :Log "ERROR: One or more steps failed - see the messages above"
)
exit /b !EXIT_CODE!

:: ============================================================================
:: Display help information
:: ============================================================================
:show_help
echo.
echo ============================================================================
echo Okta Privileged Access (OPA) - Windows Client (sft) Installer
echo ============================================================================
echo.
echo Usage: %~nx0 [OPTIONS]
echo.
echo Options:
echo   /currentuser      - Install for the current user only (the default)
echo   /allusers         - Install for every user of this machine (elevated prompt needed).
echo                       Registers the sft URL handler for the current account and adds
echo                       a first-logon step that registers it for every other user.
echo                       It also sets "sft config rdp.screensize 1024x768" once ever per user
echo   /token:VALUE      - Fleet enrollment token (/allusers only)
echo   /ssh              - Add the sft Match stanza to .ssh\config (like set-ssh-config.cmd)
echo   /version:VALUE    - Specific client version like "1.118.1" (optional, uses latest)
echo   /upgrade          - Upgrade an installed client to the latest version (or /version)
echo                       /version implies /upgrade
echo   /reenroll         - Fleet enroll again even if this script already did (needs /token)
echo   /reinstall        - Uninstall first, then install again. Needed to switch between
echo                       /currentuser and /allusers, or to go back to an older version
echo   /list             - List the available versions and the installed one, then exit
echo   /help, /?         - Display this help message
echo.
echo Note: You can use either /switch:value or /switch=value syntax for value parameters
echo.
echo Examples:
echo   %~nx0
echo   %~nx0 /list
echo   %~nx0 /ssh
echo   %~nx0 /allusers
echo   %~nx0 /allusers /token:eyJzIjoi...
echo   %~nx0 /allusers /upgrade
echo   %~nx0 /allusers /reinstall
echo.
echo ============================================================================
exit /b 0

:: ============================================================================
:: Prints the available client versions (the releases listed in dull.json, newest first) and
:: marks the installed one. Uses CLIENT_VERSION from :DetectClient.
:: ============================================================================
:ListVersions
echo.
echo Available client versions, newest first. Only the releases listed in dull.json are shown;
echo use /version for an older one.
powershell -NoProfile -Command "$v = $env:CLIENT_VERSION; try { $j = Invoke-RestMethod -Uri $env:JSON_URL -ErrorAction Stop } catch { Write-Host ('ERROR: Could not download ' + $env:JSON_URL + ': ' + $_.Exception.Message); exit 1 }; $inst = $null; if ($v -and [version]::TryParse($v, [ref]$inst)) { if ($inst.Build -ge 0 -and $inst.Revision -le 0) { $inst = [version]::new($inst.Major, $inst.Minor, $inst.Build) } } else { $inst = $null }; $found = $false; foreach ($r in @($j.releases)) { $mark = ''; if ($inst -and $r.version -eq $inst.ToString()) { $mark = '  (installed)'; $found = $true }; Write-Host ('  ' + $r.version + $mark) }; if ($inst -and -not $found) { Write-Host ('  Installed: ' + $inst + ' (not in the list above)') }; if (-not $inst) { Write-Host '  Not installed' }"
echo.
exit /b 0

:: ============================================================================
:: Stops before a download or uninstall that Windows Installer would refuse with error 1625. A
:: standard user is blocked when Turn off Windows Installer (DisableMSI) is 1 or 2, or when it is not
:: set on a Windows Server edition, where the default allows only managed MSI packages. Elevated
:: sessions are exempt. Returns 1 after logging the reason.
:: ============================================================================
:CheckMsiAllowed
set "MSI_BLOCK="
for /f "usebackq delims=" %%r in (`powershell -NoProfile -Command "$a = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator); if ($a) { exit }; $v = (Get-ItemProperty 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\Installer' -Name DisableMSI -ErrorAction SilentlyContinue).DisableMSI; if ($v -eq 1 -or $v -eq 2) { 'the policy Turn off Windows Installer (DisableMSI = ' + $v + ') blocks MSI installs for standard users'; exit }; if ($null -eq $v) { $o = Get-CimInstance -ClassName Win32_OperatingSystem -ErrorAction SilentlyContinue; if ($o -and $o.ProductType -ne 1) { $o.Caption + ' lets standard users install only managed (assigned or published) MSI packages by default' } }"`) do set "MSI_BLOCK=%%r"
if defined MSI_BLOCK (
    call :Log "ERROR: Windows Installer would block this install: !MSI_BLOCK!"
    call :Log "ERROR: Run this script from an elevated command prompt, or have the policy changed"
    exit /b 1
)
exit /b 0

:: ============================================================================
:: Looks for an installed ScaleFT client MSI (named just "ScaleFT") in the Uninstall registry keys.
:: A per-user install is listed there too; it is told apart by its Windows Installer registration
:: under HKCU. Sets CLIENT_INSTALLED (0/1), CLIENT_NAME, CLIENT_SCOPE
:: (AllUsers or CurrentUser), CLIENT_VERSION, CLIENT_PRODUCT (product code, or -) and
:: CLIENT_LOCATION (install folder, or -).
:: ============================================================================
:DetectClient
set CLIENT_INSTALLED=0
set "CLIENT_NAME="
set "CLIENT_SCOPE="
set "CLIENT_VERSION="
set "CLIENT_PRODUCT="
set "CLIENT_LOCATION="
for /f "usebackq tokens=1-5 delims=|" %%a in (`powershell -NoProfile -Command "$k = @(@('HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*','AllUsers'),@('HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*','AllUsers'),@('HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*','CurrentUser')); foreach ($i in $k) { $e = Get-ItemProperty $i[0] -ErrorAction SilentlyContinue | Where-Object { $_.DisplayName -like '*ScaleFT*' -and ($_.DisplayName -eq 'ScaleFT' -or $_.DisplayName -like '*Client*') } | Select-Object -First 1; if ($e) { $c = if ($e.PSChildName -match '^\{.*\}$') { $e.PSChildName } else { '-' }; $v = if ($e.DisplayVersion) { $e.DisplayVersion } else { '-' }; $l = if ($e.InstallLocation) { $e.InstallLocation } else { '-' }; $s = $i[1]; if ($c -ne '-') { $g = $c.Trim('{','}').Replace('-',''); $r = { param($t) -join $t[($t.Length - 1)..0] }; $q = (& $r $g.Substring(0,8)) + (& $r $g.Substring(8,4)) + (& $r $g.Substring(12,4)); foreach ($j in 16,18,20,22,24,26,28,30) { $q += (& $r $g.Substring($j,2)) }; if (Test-Path ('HKCU:\SOFTWARE\Microsoft\Installer\Products\' + $q)) { $s = 'CurrentUser' } }; ($s + '|' + $v + '|' + $c + '|' + $l + '|' + $e.DisplayName); break } }"`) do (
    set CLIENT_INSTALLED=1
    set "CLIENT_SCOPE=%%a"
    set "CLIENT_VERSION=%%b"
    set "CLIENT_PRODUCT=%%c"
    set "CLIENT_LOCATION=%%d"
    set "CLIENT_NAME=%%e"
)
goto :eof

:: ============================================================================
:: Uninstalls the detected client by product code. Returns 0 on success.
:: ============================================================================
:UninstallClient
if "!CLIENT_PRODUCT!"=="-" (
    call :Log "ERROR: Cannot uninstall !CLIENT_NAME!: no product code was found in the Uninstall registry key"
    exit /b 1
)
call :Log "INFO: Uninstalling !CLIENT_NAME! !CLIENT_VERSION! (!CLIENT_PRODUCT!)..."
start /wait "" msiexec /x !CLIENT_PRODUCT! /qn /L*V "%TEMP%\sft_client_uninstall.log"
set UNINSTALL_RC=!errorlevel!
if !UNINSTALL_RC! neq 0 if !UNINSTALL_RC! neq 3010 (
    call :Log "ERROR: msiexec uninstall failed with exit code !UNINSTALL_RC! - see %TEMP%\sft_client_uninstall.log"
    exit /b 1
)
call :Log "INFO: Client uninstalled"
if /i "!CLIENT_SCOPE!"=="AllUsers" (
    reg delete "!AS_KEY!" /f /reg:64 >nul 2>&1 && call :Log "INFO: Removed the first-logon URL handler step"
    reg delete "!RDP_KEY!" /f /reg:64 >nul 2>&1 && call :Log "INFO: Removed the first-logon RDP screen size step"
)
set CLIENT_INSTALLED=0
exit /b 0

:: ============================================================================
:: Sets SFT_EXE to the installed sft.exe, or leaves it undefined. The all-users install is under
:: Program Files (x86), the per-user install under %LOCALAPPDATA%\Apps. A per-user copy is never
:: used for an all-users install.
:: ============================================================================
:FindSft
set "SFT_EXE="
if !ALL_USERS! equ 0 if exist "%LOCALAPPDATA%\Apps\ScaleFT\bin\sft.exe" set "SFT_EXE=%LOCALAPPDATA%\Apps\ScaleFT\bin\sft.exe"
for %%P in ("%PF86%\ScaleFT\bin\sft.exe" "%ProgramFiles%\ScaleFT\bin\sft.exe") do if not defined SFT_EXE if exist "%%~P" set "SFT_EXE=%%~P"
if not defined SFT_EXE if defined CLIENT_LOCATION if not "!CLIENT_LOCATION!"=="-" (
    if exist "!CLIENT_LOCATION!\bin\sft.exe" set "SFT_EXE=!CLIENT_LOCATION!\bin\sft.exe"
)
if defined SFT_EXE call :Log "INFO: Using !SFT_EXE!"
goto :eof

:: ============================================================================
:: All-users install: registers the sft URL handler for the account running this script, and
:: adds an Active Setup entry so Windows runs the same command once for every other user at
:: their first logon (the registration is per user, so it cannot be done once for the machine).
:: Active Setup runs again for everyone when its Version is raised, which happens on each
:: install, so a reinstall or upgrade is picked up too.
:: ============================================================================
:SetupUrlHandler
set AS_CHANGED=0
reg query "!AS_KEY!" /reg:64 >nul 2>&1
if !errorlevel! neq 0 set AS_CHANGED=1
if !INSTALLED_NOW! equ 1 set AS_CHANGED=1
if !AS_CHANGED! equ 0 (
    call :Log "INFO: The first-logon URL handler step is already in place"
    goto :eof
)
set "AS_VERSION="
for /f "usebackq delims=" %%v in (`powershell -NoProfile -Command "(Get-Date).ToUniversalTime().ToString('yyyy,MM,dd,HHmm')"`) do set "AS_VERSION=%%v"
if not defined AS_VERSION set "AS_VERSION=1,0,0,1"
reg add "!AS_KEY!" /ve /d "Okta Privileged Access: register the sft URL handler" /f /reg:64 >nul
reg add "!AS_KEY!" /v StubPath /t REG_SZ /d "\"!SFT_EXE!\" register-url-handler" /f /reg:64 >nul
reg add "!AS_KEY!" /v Version /t REG_SZ /d "!AS_VERSION!" /f /reg:64 >nul
if !errorlevel! neq 0 (
    call :Log "WARNING: Could not write the first-logon URL handler step to the registry"
) else (
    call :Log "INFO: Added the first-logon step that runs 'sft register-url-handler' once for each user (Active Setup version !AS_VERSION!)"
)

:: SYSTEM has no use for a URL handler
whoami | find /i "nt authority\system" >nul
if !errorlevel! equ 0 (
    call :Log "WARNING: Running as SYSTEM - not registering the URL handler for this account. Each user registers it at their next logon."
    goto :eof
)
"!SFT_EXE!" register-url-handler
if !errorlevel! equ 0 (
    call :Log "INFO: Registered the sft URL handler for %USERNAME%"
) else (
    call :Log "WARNING: 'sft register-url-handler' failed for this account. It will be run again at each user's next logon."
)
goto :eof

:: ============================================================================
:: Applies "sft config rdp.screensize" once ever for each user. Unlike the URL handler entry, this
:: Active Setup entry keeps a fixed Version that is never raised, so a user who has been through it
:: (here or at logon) is not run again after a reinstall or upgrade, and keeps any size they change
:: later. The command in the entry is kept current (for example if sft moved).
:: ============================================================================
:SetupRdpScreenSize
reg query "!RDP_KEY!" /reg:64 >nul 2>&1
if !errorlevel! neq 0 (
    reg add "!RDP_KEY!" /ve /d "Okta Privileged Access: set the sft RDP screen size" /f /reg:64 >nul
    reg add "!RDP_KEY!" /v StubPath /t REG_SZ /d "\"!SFT_EXE!\" config rdp.screensize !RDP_SIZE!" /f /reg:64 >nul
    :: The Version goes in last so the entry is complete before any logon can use it
    reg add "!RDP_KEY!" /v Version /t REG_SZ /d "1,0,0,0" /f /reg:64 >nul
    call :Log "INFO: Added the first-logon step that runs 'sft config rdp.screensize !RDP_SIZE!' once for each user"
) else (
    reg add "!RDP_KEY!" /v StubPath /t REG_SZ /d "\"!SFT_EXE!\" config rdp.screensize !RDP_SIZE!" /f /reg:64 >nul
)

whoami | find /i "nt authority\system" >nul
if !errorlevel! equ 0 (
    call :Log "WARNING: Running as SYSTEM - not setting the RDP screen size for this account. Each user gets it at their first logon."
    goto :eof
)
:: This account may already have been through it, here or at logon
reg query "!RDP_USER_KEY!" /v Version /reg:64 >nul 2>&1
if !errorlevel! equ 0 (
    call :Log "INFO: rdp.screensize was already set for this account - leaving it alone"
    goto :eof
)
"!SFT_EXE!" config rdp.screensize !RDP_SIZE!
if !errorlevel! neq 0 (
    call :Log "WARNING: 'sft config rdp.screensize !RDP_SIZE!' failed for this account. It will be run at the account's next logon."
    goto :eof
)
reg add "!RDP_USER_KEY!" /v Version /t REG_SZ /d "1,0,0,0" /f /reg:64 >nul
call :Log "INFO: Set the sft RDP screen size to !RDP_SIZE! for %USERNAME%"
goto :eof

:: ============================================================================
:: Adds the sft Match stanza to the current user's .ssh\config, replacing an existing one so a
:: moved or upgraded client does not leave a stale path behind. The same logic as
:: set-ssh-config.cmd. Returns 0 on success.
:: ============================================================================
:ConfigureSsh
:: 8.3 names keep the paths free of spaces
for %%i in ("%USERPROFILE%") do set "USERPROFILE-SHORT=%%~si"
for %%i in ("!SFT_EXE!") do set "SFT-Path=%%~si"

set "SFT-ARG=!SFT-Path!"
set "MATCH-ARG=!SFT-Path!"
set "KH-ARG=!USERPROFILE-SHORT!\AppData\Local\ScaleFT\proxycommand_known_hosts"
if not "!SFT-Path!"=="!SFT-Path: =!" (
    call :Log "WARNING: No 8.3 short name for sft.exe, so its path is quoted in the ssh config"
    set SFT-ARG="!SFT-Path!"
    set MATCH-ARG=\"!SFT-Path!\"
)
if not "!KH-ARG!"=="!KH-ARG: =!" set KH-ARG="!KH-ARG!"

set "SSH-DIR=%USERPROFILE%\.ssh"
set "SSH-CONFIG=!SSH-DIR!\config"
set "SSH-NEW=!SSH-DIR!\config.oktapam.new"
if not exist "!SSH-DIR!" mkdir "!SSH-DIR!"

:: Start from the existing config without any earlier sft Match stanza (comment, Match,
:: ProxyCommand and UserKnownHostsFile lines)
set "HAVE-STANZA="
if exist "!SSH-CONFIG!" (
    findstr /r /c:"^# This Match stanza allows SSH to leverage sft\.exe" "!SSH-CONFIG!" >nul && set "HAVE-STANZA=1"
    findstr /v /r /c:"^# This Match stanza allows SSH to leverage sft\.exe" /c:"^Match exec .*resolve -q" /c:"^ *ProxyCommand .*proxycommand" /c:"^ *UserKnownHostsFile .*proxycommand_known_hosts" "!SSH-CONFIG!" > "!SSH-NEW!"
) else (
    type nul > "!SSH-NEW!"
)

>>"!SSH-NEW!" echo # This Match stanza allows SSH to leverage sft.exe for server name resolution and authentication.
>>"!SSH-NEW!" echo Match exec "!MATCH-ARG! resolve -q %%h"
>>"!SSH-NEW!" echo     ProxyCommand !SFT-ARG! proxycommand %%h
>>"!SSH-NEW!" echo     UserKnownHostsFile !KH-ARG!

:: Leave the config alone when nothing would change
fc /b "!SSH-CONFIG!" "!SSH-NEW!" >nul 2>&1
if not errorlevel 1 (
    del "!SSH-NEW!"
    call :Log "INFO: !SSH-CONFIG! already has the sft Match stanza"
    exit /b 0
)
if defined HAVE-STANZA (
    copy /y "!SSH-CONFIG!" "!SSH-CONFIG!.oktapam.bak" >nul
    call :Log "INFO: Replacing the existing sft Match stanza in !SSH-CONFIG! (backup: config.oktapam.bak)"
) else (
    call :Log "INFO: Adding the sft Match stanza to !SSH-CONFIG!"
)
move /y "!SSH-NEW!" "!SSH-CONFIG!" >nul
if !errorlevel! neq 0 (
    call :Log "ERROR: Could not update !SSH-CONFIG!"
    exit /b 1
)
exit /b 0

:: ============================================================================
:: Runs "sft fleet enroll --token-file" with FLEET_TOKEN. The token goes into a temporary file
:: that only SYSTEM and Administrators can read, which is always deleted afterwards. A completed
:: enrollment is remembered in FLEET_FLAG so running again (for example at every boot) does not
:: enroll twice; /reenroll forces it. Returns 0 on success.
:: ============================================================================
:FleetEnroll
if exist "!FLEET_FLAG!" if !FORCE_REENROLL! equ 0 (
    call :Log "INFO: Fleet enrollment was already completed on this machine. Skipping. Use /reenroll to enroll again."
    exit /b 0
)
if not defined SFT_EXE (
    call :Log "ERROR: Could not find sft.exe to run fleet enrollment. Run 'sft fleet enroll --token-file FILE' manually."
    exit /b 1
)
if not exist "!FLEET_DIR!" mkdir "!FLEET_DIR!"
set "FLEET_TOKEN_FILE=!FLEET_DIR!\fleet-enroll-!RANDOM!!RANDOM!.token"
type nul > "!FLEET_TOKEN_FILE!"
:: Restrict access before the secret is written (S-1-5-18 = SYSTEM, S-1-5-32-544 = Administrators)
icacls "!FLEET_TOKEN_FILE!" /inheritance:r /grant:r "*S-1-5-18:(F)" "*S-1-5-32-544:(F)" >nul
if !errorlevel! neq 0 (
    del /f /q "!FLEET_TOKEN_FILE!" 2>nul
    call :Log "ERROR: Could not restrict access to the temporary token file"
    exit /b 1
)
<nul set /p "=!FLEET_TOKEN!">"!FLEET_TOKEN_FILE!"
call :Log "INFO: Running: sft fleet enroll --token-file (temporary token file)"
"!SFT_EXE!" fleet enroll --token-file "!FLEET_TOKEN_FILE!"
set FLEET_RC=!errorlevel!
del /f /q "!FLEET_TOKEN_FILE!" 2>nul
if !FLEET_RC! neq 0 (
    call :Log "ERROR: sft fleet enroll failed with exit code !FLEET_RC!"
    call :Log "ERROR: Check the token and that this machine can reach Okta Privileged Access"
    exit /b 1
)
echo Fleet enrolled on %date% at %time%>"!FLEET_FLAG!"
call :Log "SUCCESS: Fleet enrollment completed"
exit /b 0

:: ============================================================================
:: Checks the Authenticode signature of VERIFY_MSI (environment). Sets SIG_FAILED=1
:: unless the signature is valid; failing to check it also counts as a failure.
:: ============================================================================
:VerifySignature
set SIG_FAILED=0
for /f "usebackq delims=" %%L in (`powershell -NoProfile -Command "$ErrorActionPreference='Stop'; try { $s = Get-AuthenticodeSignature -FilePath $env:VERIFY_MSI; $who = if ($s.SignerCertificate) { $s.SignerCertificate.Subject -replace '[&|<>^%%]','' } else { 'no signer' }; if ($s.Status -eq 'Valid') { 'INFO: Authenticode signature is valid - signed by ' + $who; 'RESULT:OK' } else { 'ERROR: Authenticode signature is not valid: ' + $s.Status + ' - ' + $who; 'RESULT:FAIL' } } catch { 'ERROR: Could not check the Authenticode signature: ' + $_.Exception.Message; 'RESULT:FAIL' }"`) do (
    if "%%L"=="RESULT:FAIL" (
        set SIG_FAILED=1
    ) else if not "%%L"=="RESULT:OK" (
        call :Log "%%L"
    )
)
goto :eof

:: ============================================================================
:: Checks the downloaded MSI against the size and SHA3-512 in dull.json.
:: Inputs (environment): VERIFY_MSI, VERIFY_VERSION, VERIFY_JSON
:: Sets VERIFY_FAILED=1 on a size or hash mismatch. A missing hash, an unlisted
:: version or a PowerShell without SHA3-512 support only logs a warning.
:: pwsh (PowerShell 7) is preferred because Windows PowerShell has no SHA3-512.
:: ============================================================================
:VerifyDownload
set VERIFY_FAILED=0
set PS_VERIFY=powershell
where pwsh >nul 2>&1
if !errorlevel! equ 0 set PS_VERIFY=pwsh
for /f "usebackq delims=" %%L in (`%PS_VERIFY% -NoProfile -Command "$ErrorActionPreference='Stop'; try { if (-not (Test-Path $env:VERIFY_JSON)) { 'WARNING: Version metadata is not available - size and hash cannot be verified'; 'RESULT:OK'; exit }; $j = Get-Content -Raw $env:VERIFY_JSON | ConvertFrom-Json; $r = @($j.releases) | Where-Object { $_.version -eq $env:VERIFY_VERSION } | Select-Object -First 1; if (-not $r) { 'WARNING: Version ' + $env:VERIFY_VERSION + ' is not listed in dull.json - size and hash cannot be verified'; 'RESULT:OK'; exit }; $l = @($r.links) | Where-Object { $_.rel -eq 'installer' } | Select-Object -First 1; $size = (Get-Item $env:VERIFY_MSI).Length; if ($l.length -and $size -ne $l.length) { 'ERROR: Downloaded MSI is ' + $size + ' bytes but dull.json lists ' + $l.length; 'RESULT:FAIL'; exit }; $want = $l.hashes.sha3_512; $t = 'System.Security.Cryptography.SHA3_512' -as [type]; if ($want -and $t -and $t::IsSupported) { $sha = $t::Create(); $s = [System.IO.File]::OpenRead($env:VERIFY_MSI); try { $h = $sha.ComputeHash($s) } finally { $s.Dispose() }; $got = [Convert]::ToBase64String($h).TrimEnd('=').Replace('+','-').Replace('/','_'); if ($got -ne $want) { 'ERROR: SHA3-512 mismatch - expected ' + $want + ' but downloaded file is ' + $got; 'RESULT:FAIL'; exit }; 'INFO: Size and SHA3-512 verified against dull.json' } elseif ($want) { 'WARNING: Size verified. SHA3-512 is not supported by this PowerShell/OS - needs PowerShell 7 on Windows 11 or Server 2025' } else { 'WARNING: Size verified. No hash is published for this version' }; 'RESULT:OK' } catch { 'WARNING: Could not verify the download: ' + $_.Exception.Message; 'RESULT:OK' }"`) do (
    if "%%L"=="RESULT:FAIL" (
        set VERIFY_FAILED=1
    ) else if not "%%L"=="RESULT:OK" (
        call :Log "%%L"
    )
)
goto :eof

:: ============================================================================
:: Compares the installed client version (CLIENT_VERSION) with TARGET_VERSION.
:: Sets COMPARE_RESULT=CURRENT when the installed version is at or above the target,
:: UPGRADE otherwise (including when the versions cannot be compared).
:: ============================================================================
:CompareVersion
set COMPARE_RESULT=UPGRADE
for /f "usebackq delims=" %%L in (`powershell -NoProfile -Command "$i = $null; $t = $null; if ([version]::TryParse($env:CLIENT_VERSION, [ref]$i) -and [version]::TryParse($env:TARGET_VERSION, [ref]$t)) { if ($i.Build -ge 0 -and $i.Revision -le 0) { $i = [version]::new($i.Major, $i.Minor, $i.Build) }; 'INFO: Installed version ' + $i + ', target version ' + $t; if ($i -ge $t) { 'RESULT:CURRENT' } else { 'RESULT:UPGRADE' } } else { 'WARNING: Could not compare installed and target versions - proceeding with the upgrade'; 'RESULT:UPGRADE' }"`) do (
    if "%%L"=="RESULT:CURRENT" (
        set COMPARE_RESULT=CURRENT
    ) else if not "%%L"=="RESULT:UPGRADE" (
        call :Log "%%L"
    )
)
goto :eof

:: ============================================================================
:: Logging function with timestamp
:: ============================================================================
:Log
set msg=%~1
for /f "tokens=2-4 delims=/ " %%a in ('echo %date%') do set current_date=%%c-%%a-%%b
for /f "tokens=1-2 delims=: " %%a in ('echo %time%') do set current_time=%%a:%%b
echo [%current_date% %current_time%] %msg%
echo [%current_date% %current_time%] %msg% >> "%LOG_FILE%"
goto :eof
