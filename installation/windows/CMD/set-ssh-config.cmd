:: This script creates a properly formated .ssh/config file to facilitate
:: native SSH command use of sft.exe for authentication to ASA protected servers.
:: No warranty expressed or implied, use at your own risk.
::
:: It is safe to run again: an existing sft Match stanza (from an earlier run of this script,
:: or from Install-OktaPamClient -ConfigureSsh) is replaced instead of added a second time, so
:: the path stays correct after sft is moved or reinstalled.  The previous file is kept as
:: config.oktapam.bak whenever a stanza is replaced.

:: suppress console output
@echo off


::get 8.3 name for userprofile
for %%i in ("%USERPROFILE%") do set "USERPROFILE-SHORT=%%~si"

::the variable keeps the parentheses of (x86) out of the blocks below
set "PF86=%ProgramFiles(x86)%"

::get 8.3 name for ScaleFT Client Tools if installed
set "SFT-Path="
if exist "%PF86%\ScaleFT\bin\sft.exe" (
	for %%i in ("%PF86%\ScaleFT\bin\sft.exe") do set "SFT-Path=%%~si"
	Echo Found system-wide installation of ScaleFT Client Tools.
) else (
	if exist "%USERPROFILE%\AppData\Local\Apps\ScaleFT\bin\sft.exe" (
		for %%i in ("%USERPROFILE%\AppData\Local\Apps\ScaleFT\bin\sft.exe") do set "SFT-Path=%%~si"
		Echo Found user specific installation of ScaleFT Client Tools.
	) else (
		Echo ScaleFT Client Tools is not installed.  Download them from
		Echo https://dist.scaleft.com/client-tools/windows/latest/
		Echo and run this script again.
	)
)

if not defined SFT-Path exit /b 1

::quote the paths when the 8.3 names are not available and they contain spaces
set "SFT-ARG=%SFT-Path%"
set "MATCH-ARG=%SFT-Path%"
set "KH-ARG=%USERPROFILE-SHORT%\AppData\Local\ScaleFT\proxycommand_known_hosts"
if not "%SFT-Path%"=="%SFT-Path: =%" (
	Echo Warning: no 8.3 short name for sft.exe, so its path is quoted in the ssh config.
	set SFT-ARG="%SFT-Path%"
	set MATCH-ARG=\"%SFT-Path%\"
)
if not "%KH-ARG%"=="%KH-ARG: =%" set KH-ARG="%KH-ARG%"

set "SSH-DIR=%USERPROFILE%\.ssh"
set "SSH-CONFIG=%SSH-DIR%\config"
set "SSH-NEW=%SSH-DIR%\config.oktapam.new"

:: create the .ssh directory if it does not exist.
if not exist "%SSH-DIR%" mkdir "%SSH-DIR%"

:: start from the existing config without any earlier sft Match stanza (comment, Match, ProxyCommand
:: and UserKnownHostsFile lines)
set "HAVE-STANZA="
if exist "%SSH-CONFIG%" (
	findstr /r /c:"^# This Match stanza allows SSH to leverage sft\.exe" "%SSH-CONFIG%" >nul && set "HAVE-STANZA=1"
	findstr /v /r /c:"^# This Match stanza allows SSH to leverage sft\.exe" /c:"^Match exec .*resolve -q" /c:"^ *ProxyCommand .*proxycommand" /c:"^ *UserKnownHostsFile .*proxycommand_known_hosts" "%SSH-CONFIG%" > "%SSH-NEW%"
) else (
	type nul > "%SSH-NEW%"
)

:: write Match stanza to the end
>>"%SSH-NEW%" echo # This Match stanza allows SSH to leverage sft.exe for server name resolution and authentication.
>>"%SSH-NEW%" echo Match exec "%MATCH-ARG% resolve -q %%h"
>>"%SSH-NEW%" echo     ProxyCommand %SFT-ARG% proxycommand %%h
>>"%SSH-NEW%" echo     UserKnownHostsFile %KH-ARG%

:: leave the config alone when nothing would change
fc /b "%SSH-CONFIG%" "%SSH-NEW%" >nul 2>&1
if not errorlevel 1 (
	del "%SSH-NEW%"
	Echo %SSH-CONFIG% already has the sft Match stanza.
	exit /b 0
)

if defined HAVE-STANZA (
	copy /y "%SSH-CONFIG%" "%SSH-CONFIG%.oktapam.bak" >nul
	Echo Replacing the existing sft Match stanza in %SSH-CONFIG% ^(backup: config.oktapam.bak^)
) else (
	Echo Adding the sft Match stanza to %SSH-CONFIG%
)
move /y "%SSH-NEW%" "%SSH-CONFIG%" >nul
exit /b 0
