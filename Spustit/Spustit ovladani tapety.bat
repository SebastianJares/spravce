@echo off
setlocal
title Herni telefon - ovladani tapety

pushd "%~dp0.." || (
    echo Nelze otevrit slozku projektu.
    pause
    exit /b 1
)

if not exist "tool\wallpaper_panel.dart" (
    echo Spoustec patri do slozky Spustit uvnitr projektu Herni telefon.
    goto :fail
)

set "APPO_DART="
for /f "delims=" %%D in ('where dart 2^>nul') do if not defined APPO_DART set "APPO_DART=%%D"
if not defined APPO_DART set "APPO_DART=C:\dev\flutter\bin\cache\dart-sdk\bin\dart.exe"
if not exist "%APPO_DART%" (
    echo Dart nebyl nalezen. Zkontroluj instalaci Flutteru.
    goto :fail
)

call "%APPO_DART%" tool\wallpaper_panel.dart --open
set "APPO_EXIT=%errorlevel%"
if not "%APPO_EXIT%"=="0" pause
popd
exit /b %APPO_EXIT%

:fail
pause
popd
exit /b 1
