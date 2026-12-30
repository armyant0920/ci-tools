@echo off
rem Sync-PreScan.cmd - copies the pre-scan tool and the rules of this repository to the shared pre-scan folder.
rem
rem   Double-click it, or run:  Sync-PreScan.cmd [shared pre-scan folder] [preview]
rem   example:  Sync-PreScan.cmd \\server\share\ci-prescan
rem
rem Without a folder it asks for one the first time and remembers it in this working copy
rem (git config --local prescan.sharedir); the window then stays open until a key is pressed.
rem
rem It refuses to run unless this working copy is exactly origin/master (after a fetch) and the folders
rem prescan\ and secret-scan\ have no local change, so what lands on the share is what GitLab has.
rem
rem What it writes on the share (prescan-settings.json, which holds the Agent key, is never touched):
rem   app\                         mirror of prescan\app
rem   PreScan.cmd, README.txt      from prescan\
rem   ci-tools-copy\secret-scan\   mirror of secret-scan\
rem   ci-tools-copy\version.txt    the commit that was copied
rem With "preview" it only lists what would be copied or removed.
setlocal EnableExtensions
set "REPO=%~dp0"
if "%REPO:~-1%"=="\" set "REPO=%REPO:~0,-1%"
set "DST=%~1"
set "LIST="
set "ASKED="
set "RC=0"
if /i "%~2"=="preview" set "LIST=/L"

if not "%DST%"=="" goto :havedst
set "ASKED=1"
for /f "delims=" %%i in ('git -C "%REPO%" config --local --get prescan.sharedir 2^>nul') do set "DST=%%i"
if "%DST%"=="" goto :askdst
echo Shared pre-scan folder: %DST%
set "ANS="
set /p "ANS=Press Enter to copy to this folder, or type another folder: "
if not "%ANS%"=="" set "DST=%ANS%"
goto :havedst

:askdst
set /p "DST=Shared pre-scan folder, for example \\server\share\ci-prescan : "
if "%DST%"=="" goto :usage

:havedst
set DST=%DST:"=%
if "%DST:~-1%"=="\" set "DST=%DST:~0,-1%"
if not exist "%DST%\PreScan.cmd" goto :badtarget
if not exist "%REPO%\prescan\app\Run-PreScan.ps1" goto :norepo

echo Checking that this working copy is origin/master ...
git -C "%REPO%" fetch origin
if errorlevel 1 goto :gitfail

set "HEADSHA="
set "MASTERSHA="
for /f "delims=" %%i in ('git -C "%REPO%" rev-parse HEAD') do set "HEADSHA=%%i"
for /f "delims=" %%i in ('git -C "%REPO%" rev-parse origin/master') do set "MASTERSHA=%%i"
if not defined HEADSHA goto :gitfail
if not defined MASTERSHA goto :gitfail
if /i not "%HEADSHA%"=="%MASTERSHA%" goto :notmaster

set "DIRTY="
for /f "delims=" %%i in ('git -C "%REPO%" status --porcelain -- prescan secret-scan') do set "DIRTY=1"
if defined DIRTY goto :dirty

echo Copying commit %HEADSHA% to "%DST%" ...
echo [1/3] app\
robocopy "%REPO%\prescan\app" "%DST%\app" /MIR /R:2 /W:2 /NJH /NJS /NP /NDL %LIST%
if errorlevel 8 goto :copyfail
echo [2/3] PreScan.cmd, README.txt
robocopy "%REPO%\prescan" "%DST%" PreScan.cmd README.txt /R:2 /W:2 /NJH /NJS /NP /NDL %LIST%
if errorlevel 8 goto :copyfail
echo [3/3] ci-tools-copy\secret-scan\
robocopy "%REPO%\secret-scan" "%DST%\ci-tools-copy\secret-scan" /MIR /R:2 /W:2 /NJH /NJS /NP /NDL %LIST%
if errorlevel 8 goto :copyfail

if defined LIST goto :previewdone
git -C "%REPO%" log -1 --format="commit=%%H%%ndate=%%cI" > "%DST%\ci-tools-copy\version.txt"
>> "%DST%\ci-tools-copy\version.txt" echo synced_by=%USERNAME%
git -C "%REPO%" config --local prescan.sharedir "%DST%"
echo.
echo Done. The share now holds commit %HEADSHA%.
echo A step that lists no file had nothing to change.
goto :end

:previewdone
echo.
echo Preview only: nothing was changed.
goto :end

:usage
echo usage:   Sync-PreScan.cmd [shared pre-scan folder] [preview]
echo example: Sync-PreScan.cmd \\server\share\ci-prescan
set "RC=2"
goto :end

:badtarget
echo ERROR: "%DST%" does not look like the shared pre-scan folder: PreScan.cmd was not found there.
set "RC=2"
goto :end

:norepo
echo ERROR: prescan\app\Run-PreScan.ps1 was not found beside this script.
set "RC=2"
goto :end

:gitfail
echo ERROR: git could not read this repository or reach origin.
set "RC=1"
goto :end

:notmaster
echo ERROR: this working copy is not at origin/master. Nothing was copied.
echo        HEAD           %HEADSHA%
echo        origin/master  %MASTERSHA%
echo        Commit and push to master (or check out master and pull), then run this again.
set "RC=1"
goto :end

:dirty
echo ERROR: prescan\ or secret-scan\ has changes that are not committed. Nothing was copied.
git -C "%REPO%" status --short -- prescan secret-scan
echo        Commit and push them to master first, then run this again.
set "RC=1"
goto :end

:copyfail
echo ERROR: robocopy failed. The share may hold a mix of old and new files; run this again.
set "RC=1"
goto :end

:end
if defined ASKED echo.
if defined ASKED pause
exit /b %RC%
