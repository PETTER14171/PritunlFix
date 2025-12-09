# Prep-PritunlMonitor.ps1
# Instala PritunlMonitor para que los usuarios sin admin puedan ejecutarlo sin UAC.
# - Copia EXE a C:\ProgramData\PritunlMonitor
# - Crea tarea \Pritunl\PritunlFix como SYSTEM (RL Highest)
# - Aplica ACLs para que usuarios normales puedan consultar/ejecutar la tarea
# - Crea acceso directo en Escritorio Publico (opcional con -CreatePublicShortcut)
# - Log en C:\ProgramData\PritunlMonitor\install.log

[CmdletBinding()]
param(
    [string]$SourceDir = $PSScriptRoot,                 # carpeta origen (por defecto, donde esta este .ps1)
    [string]$InstallDir = "C:\ProgramData\PritunlMonitor",
    [string]$ExeName    = "PritunlMonitor.exe",
    [string]$TaskFolder = "\Pritunl",
    [string]$TaskName   = "PritunlFix",
    [switch]$CreatePublicShortcut                       # crea acceso directo en C:\Users\Public\Desktop
)

function Test-IsAdmin {
  try {
    $wi=[Security.Principal.WindowsIdentity]::GetCurrent()
    (New-Object Security.Principal.WindowsPrincipal($wi)).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
  } catch { $false }
}

# Auto-elevacion por si ejecutan este .ps1 directo (sin el .cmd)
if (-not (Test-IsAdmin)) {
  $argsList = @('-NoProfile','-ExecutionPolicy','Bypass','-File',"`"$PSCommandPath`"")
  if ($PSBoundParameters.Count) {
    foreach($kvp in $PSBoundParameters.GetEnumerator()){
      $k=$kvp.Key; $v=$kvp.Value
      if ($v -is [switch]) { if ($v) { $argsList += "-$k" } }
      else { $argsList += "-$k"; $argsList += "`"$v`"" }
    }
  }
  Start-Process -FilePath "$env:WINDIR\System32\WindowsPowerShell\v1.0\powershell.exe" -ArgumentList $argsList -Verb RunAs -WindowStyle Hidden
  exit
}

$ErrorActionPreference = "Stop"

# --- Logging y carpeta de instalacion ---
New-Item -ItemType Directory -Force -Path $InstallDir | Out-Null
# Dar permisos de escritura a usuarios autenticados para logs (opcional pero recomendable)
& icacls $InstallDir /grant "*S-1-5-11:(OI)(CI)M" /T | Out-Null

$LogFile = Join-Path $InstallDir "install.log"
try { Start-Transcript -Path $LogFile -Append -ErrorAction SilentlyContinue | Out-Null } catch {}

Write-Host "== Instalando PritunlMonitor (elevado) =="
Write-Host ("SourceDir recibido: {0}" -f $SourceDir)

# --- 1) Validar origen y EXE ---
if (-not (Test-Path -LiteralPath $SourceDir)) { throw "No existe SourceDir: $SourceDir" }
$SourceExe = Join-Path $SourceDir $ExeName
if (-not (Test-Path -LiteralPath $SourceExe)) { throw "No encuentro $ExeName en $SourceDir" }
try { Unblock-File -LiteralPath $SourceExe -ErrorAction SilentlyContinue } catch {}

# --- 2) Copiar EXE a destino ---
$DestExe = Join-Path $InstallDir $ExeName
Copy-Item -LiteralPath $SourceExe -Destination $DestExe -Force
Write-Host "Copiado EXE a: $DestExe"

# --- 3) Crear/actualizar tarea SYSTEM (dummy a 23:59) ---
$taskFull = "$TaskFolder\$TaskName"
$tr = "`"$DestExe`" -Silent"
& schtasks.exe /Create /SC ONCE /TN $taskFull /TR $tr /ST 23:59 /RL HIGHEST /RU SYSTEM /F | Out-Null
if ($LASTEXITCODE -ne 0) { throw "schtasks /Create falló (exit $LASTEXITCODE)" }
Write-Host "Tarea creada: $taskFull (SYSTEM)"

# --- 4b) Conceder a 'Authenticated Users' permiso para VER y EJECUTAR la tarea (SDDL) ---
function Grant-TaskRunToAuthenticatedUsers {
    param([string]$TaskPath = "\Pritunl", [string]$TaskName = "PritunlFix")

    # Conectarse al servicio del Programador
    $svc = New-Object -ComObject "Schedule.Service"
    $svc.Connect()  # local
    $folder = $svc.GetFolder($TaskPath)
    $task   = $folder.GetTask($TaskName)

    # Obtener el descriptor actual en SDDL (DACL)
    $sddl = $task.GetSecurityDescriptor(0)  # formato SDDL
    # Queremos añadir: (A;;GRGX;;;AU)  => Allow; Generic Read + Generic Execute; a Authenticated Users
    if ($sddl -notmatch "\(A;;GRGX;;;AU\)") {
        if ($sddl -like "D:*") {
            $sddl = $sddl + "(A;;GRGX;;;AU)"
        } else {
            # en casos raros, normalizamos
            $sddl = "D:(A;;GRGX;;;AU)" + $sddl
        }
        # Aplicar el SDDL actualizado
        $task.SetSecurityDescriptor($sddl, 0)
    }
}

# Llamar a la función para \Pritunl\PritunlFix
Grant-TaskRunToAuthenticatedUsers -TaskPath "\Pritunl" -TaskName "PritunlFix"



# --- 5) Aplicar ACLs para que usuarios normales puedan consultar/ejecutar la tarea ---
$tfolder = $TaskFolder.TrimStart('\')  # "Pritunl"

# Determinar repositorio real de tareas (evita redireccion x86/x64)
$TasksRoot = Join-Path $env:WINDIR 'System32\Tasks'
if (-not (Test-Path -LiteralPath $TasksRoot)) {
    $TasksRoot = Join-Path $env:WINDIR 'Sysnative\Tasks'   # escenarios x86 ejecutando en host x64
}
if (-not (Test-Path -LiteralPath $TasksRoot)) {
    $TasksRoot = Join-Path $env:WINDIR 'Tasks'             # ultimo recurso
}

$TaskDir  = Join-Path $TasksRoot $tfolder
$TaskFile = Join-Path $TaskDir  $TaskName

if (-not (Test-Path -LiteralPath $TaskDir)) {
    New-Item -ItemType Directory -Path $TaskDir -Force | Out-Null
}

# Conceder RX a todos los usuarios autenticados (SID estable S-1-5-11)
& icacls $TaskDir  /grant "*S-1-5-11:(RX)" /T | Out-Null
if (Test-Path -LiteralPath $TaskFile) {
    & icacls $TaskFile /grant "*S-1-5-11:(RX)" | Out-Null
} else {
    Write-Host "Aviso: aun no se ve el archivo de tarea en $TaskFile; suele aparecer tras refrescar."
}

# --- 5) Crear acceso directo ---
try {
  $LnkPath = if ($CreatePublicShortcut) {
    New-Item -ItemType Directory -Force -Path 'C:\Users\Public\Desktop' | Out-Null
    'C:\Users\Public\Desktop\Pritunl Monitor.lnk'
  } else {
    Join-Path ([Environment]::GetFolderPath('Desktop')) 'Pritunl Monitor.lnk'
  }
  $ws = New-Object -ComObject WScript.Shell
  $lnk = $ws.CreateShortcut($LnkPath)
  $lnk.TargetPath       = $DestExe
  $lnk.WorkingDirectory = $InstallDir
  $lnk.IconLocation     = $DestExe
  $lnk.Save()
  Write-Host "Acceso directo creado: $LnkPath"
} catch {
  Write-Warning "No se pudo crear acceso directo: $($_.Exception.Message)"
}

Write-Host "✅ Instalacion completada."
try { Stop-Transcript | Out-Null } catch {}
exit 0
