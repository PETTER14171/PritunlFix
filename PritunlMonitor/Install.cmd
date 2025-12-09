@echo off
setlocal EnableExtensions
REM ============================================================
REM Install.cmd - Instalador de PritunlMonitor (elevacion + silencio)
REM Requisitos en la misma carpeta: Prep-PritunlMonitor.ps1, PritunlMonitor.exe
REM ============================================================

set "HERE=%~dp0"
set "PS1=%HERE%Prep-PritunlMonitor.ps1"
set "EXE=%HERE%PritunlMonitor.exe"

if not exist "%PS1%" (
  echo [!] No encuentro Prep-PritunlMonitor.ps1 en: "%HERE%"
  pause
  exit /b 1
)
if not exist "%EXE%" (
  echo [!] No encuentro PritunlMonitor.exe en: "%HERE%"
  pause
  exit /b 2
)

REM ---- Quitar barra invertida final de HERE (si existe) para evitar problemas de quoting ----
if "%HERE:~-1%"=="\" set "HERE=%HERE:~0,-1%"

echo [*] Iniciando instalacion elevando PowerShell x64 de forma oculta...

REM Construimos un comando PowerShell que ejecute Start-Process con ArgumentList limpio.
REM Nota: Usamos comillas simples en PowerShell para envolver la ruta, asi la barra final no rompe nada.
"%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -ExecutionPolicy Bypass -Command ^
  "$pf='%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe';" ^
  "Start-Process -FilePath $pf -Verb RunAs -WindowStyle Hidden -Wait -ArgumentList @('-NoProfile','-ExecutionPolicy','Bypass','-File','%PS1%','-SourceDir','%HERE%','-CreatePublicShortcut')"

set "ERR=%ERRORLEVEL%"
echo [*] Codigo de salida del instalador: %ERR%

echo.
echo [i] Log: C:\ProgramData\PritunlMonitor\install.log

REM Verificacion rapida post-instalacion
echo.
echo [*] Comprobando binario instalado y tarea programada...
if exist "C:\ProgramData\PritunlMonitor\PritunlMonitor.exe" (
  echo [OK] EXE encontrado en C:\ProgramData\PritunlMonitor\
) else (
  echo [!] No se encontro el EXE en C:\ProgramData\PritunlMonitor\
)

schtasks /Query /TN \Pritunl\PritunlFix >nul 2>&1
if %ERRORLEVEL%==0 (
  echo [OK] Tarea \Pritunl\PritunlFix registrada.
) else (
  echo [!] La tarea \Pritunl\PritunlFix no aparece. (Ver log)
)

echo.
if "%ERR%"=="0" (
  echo ✅ Instalacion completada.
) else (
  echo ⚠️ El instalador reporto codigo %ERR%. Consulta el log.
)
echo.
pause
exit /b %ERR%
