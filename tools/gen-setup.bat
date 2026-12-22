@echo off
rem Windows double-click entry: regenerate setup-deb.sh / setup-rhel.sh / kvm-setup.sh
setlocal
cd /d "%~dp0.."

set "BASH_EXE="
if defined GIT_BASH (
    if exist "%GIT_BASH%" set "BASH_EXE=%GIT_BASH%"
)
if not defined BASH_EXE (
    for %%B in (
        "C:\Program Files\Git\bin\bash.exe"
        "C:\Program Files\Git\usr\bin\bash.exe"
        "C:\Program Files (x86)\Git\bin\bash.exe"
    ) do (
        if not defined BASH_EXE if exist "%%~B" set "BASH_EXE=%%~B"
    )
)
if not defined BASH_EXE (
    for /f "delims=" %%B in ('where bash 2^>nul') do (
        if not defined BASH_EXE set "BASH_EXE=%%B"
    )
)
if not defined BASH_EXE (
    echo [ERROR] Git Bash not found. Install Git for Windows or set GIT_BASH to bash.exe.
    pause
    exit /b 1
)

"%BASH_EXE%" tools/gen-setup.sh %*
set "RC=%ERRORLEVEL%"
if not "%RC%"=="0" (
    echo [ERROR] gen-setup.sh failed with exit code %RC%
    pause
    exit /b %RC%
)
echo [OK] generated scripts in scripts\
if "%~1"=="" pause
endlocal
