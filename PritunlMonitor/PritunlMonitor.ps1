# PritunlMonitor.ps1
# Monitor runtime para Pritunl con barra de progreso opcional y modo silencioso.
# Usa tarea programada \Pritunl\PritunlFix (SYSTEM) para elevar sin pedir UAC.

[CmdletBinding()]
param(
    [switch]$Silent
)

$ErrorActionPreference = 'Continue'

# --- Configuración ---
$ServiceCandidates = @('Pritunl','pritunl')
$LogDir  = 'C:\ProgramData\PritunlMonitor'
$LogFile = Join-Path $LogDir 'monitor.log'
$EventSource  = 'PritunlMonitor'
$EventLogName = 'Application'
$FallbackTask = '\Pritunl\PritunlFix'
$ProfilesPort = 9770
$LogMaxSizeBytes = 5MB

# --- Utilidades ---
function Ensure-Path([string]$Path){
    if (-not (Test-Path -LiteralPath $Path)){
        New-Item -ItemType Directory -Path $Path -Force | Out-Null
    }
}

function Write-Log([string]$Message,[string]$Level='INFO'){
    try {
        Ensure-Path $LogDir
        $timestamp = Get-Date -Format 'yyyy-MM-dd HH:mm:ss'
        $line = "[$timestamp] [$Level] $Message"
        Add-Content -LiteralPath $LogFile -Value $line
        $fi = Get-Item -LiteralPath $LogFile -ErrorAction SilentlyContinue
        if ($fi -and $fi.Length -gt $LogMaxSizeBytes) {
            $archive = "$($LogFile).$(Get-Date -Format 'yyyyMMddHHmmss').old"
            Move-Item -LiteralPath $LogFile -Destination $archive -Force
        }
    } catch { }
}

function Test-IsAdmin {
    try {
        $wi = [Security.Principal.WindowsIdentity]::GetCurrent()
        $wp = New-Object Security.Principal.WindowsPrincipal($wi)
        return $wp.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    } catch { return $false }
}

# Detectar si hay escritorio interactivo
$HasDesktop = $true
try { $null = [Environment]::UserInteractive } catch { $HasDesktop = $false }
if (-not [Environment]::UserInteractive) { $HasDesktop = $false }

# Forzar silencio si no hay escritorio o si somos SYSTEM
$RunningAsSystem = ([Security.Principal.WindowsIdentity]::GetCurrent().Name -eq 'NT AUTHORITY\SYSTEM')
if ($RunningAsSystem -or -not $HasDesktop) { $Silent = $true }

# --- UI (Progress) ---
$ProgressUI = $null
$ProgressBar = $null
$ProgressLabel = $null

function Show-ProgressWindow {
    param([string]$Title = 'Pritunl Monitor')
    Add-Type -AssemblyName System.Windows.Forms | Out-Null

    $form = New-Object System.Windows.Forms.Form
    $form.Text = $Title
    $form.StartPosition = 'CenterScreen'
    $form.TopMost = $true
    $form.FormBorderStyle = 'FixedDialog'
    $form.MaximizeBox = $false
    $form.MinimizeBox = $false
    $form.Width = 480
    $form.Height = 140

    $label = New-Object System.Windows.Forms.Label
    $label.AutoSize = $false
    $label.Width = 440
    $label.Height = 40
    $label.Left = 15
    $label.Top = 15
    $label.Text = 'Inicializando...'

    $bar = New-Object System.Windows.Forms.ProgressBar
    $bar.Left = 15
    $bar.Top = 60
    $bar.Width = 440
    $bar.Height = 20
    $bar.Style = 'Continuous'
    $bar.Minimum = 0
    $bar.Maximum = 100
    $bar.Value = 5

    $form.Controls.Add($label)
    $form.Controls.Add($bar)

    $form.Show()
    $form.Refresh()

    $script:ProgressUI = $form
    $script:ProgressBar = $bar
    $script:ProgressLabel = $label
}

function Set-Progress {
    param([int]$Percent, [string]$Text)
    Write-Log $Text 'STEP'
    if ($Silent) { return }
    if ($ProgressUI -and -not $ProgressUI.IsDisposed) {
        try {
            if ($null -ne $ProgressLabel) { $ProgressLabel.Text = $Text }
            if ($null -ne $ProgressBar) {
                $Percent = [Math]::Min(100, [Math]::Max(0, $Percent))
                $ProgressBar.Value = $Percent
            }
            $ProgressUI.Refresh()
            [System.Windows.Forms.Application]::DoEvents()
        } catch { }
    }
}

function Close-Progress {
    if ($Silent) { return }
    if ($ProgressUI -and -not $ProgressUI.IsDisposed) {
        try { $ProgressUI.Close(); $ProgressUI.Dispose() } catch { }
    }
}

# MessageBox UI (solo si no es silencioso)
if (-not $Silent) {
    Add-Type -AssemblyName System.Windows.Forms | Out-Null
    function Show-Info($msg){ [System.Windows.Forms.MessageBox]::Show($msg, 'Pritunl Monitor', 'OK', [System.Windows.Forms.MessageBoxIcon]::Information) | Out-Null }
    function Show-Error($msg){ [System.Windows.Forms.MessageBox]::Show($msg, 'Pritunl Monitor', 'OK', [System.Windows.Forms.MessageBoxIcon]::Error) | Out-Null }
} else {
    function Show-Info($msg){ Write-Log $msg 'INFO' }
    function Show-Error($msg){ Write-Log $msg 'ERROR' }
}

# --- EventLog (solo si admin) ---
$UseEventLog = $false
if (Test-IsAdmin) {
    try {
        if (-not [System.Diagnostics.EventLog]::SourceExists($EventSource)) {
            New-EventLog -LogName $EventLogName -Source $EventSource -ErrorAction Stop
        }
        $UseEventLog = $true
    } catch {
        Write-Log "No se pudo crear origen de EventLog: $($_.Exception.Message)" "WARN"
        $UseEventLog = $false
    }
}
function Write-EventMsg([string]$Message,[string]$EntryType='Information',[int]$EventId=1000){
    Write-Log $Message $EntryType.ToUpper()
    if ($UseEventLog) {
        try { Write-EventLog -LogName $EventLogName -Source $EventSource -EntryType $EntryType -EventId $EventId -Message $Message -ErrorAction Stop } catch { }
    }
}

# --- Servicio helpers ---
function Get-PritunlService {
    foreach ($n in $ServiceCandidates) {
        try {
            $svc = Get-Service -Name $n -ErrorAction SilentlyContinue
            if ($svc) { return $svc }
        } catch { }
    }
    return $null
}

function Invoke-FallbackTask {
    param([int]$RetryDelaySec = 4)
    try {
        $tn  = '\Pritunl\PritunlFix'

        # Primer intento
        $out = & schtasks.exe /Run /TN $tn 2>&1
        $code = $LASTEXITCODE
        $txt  = ($out | Out-String).Trim()

        if ($code -eq 0 -or $txt -match 'already running' -or $txt -match 'ya .*ejecuci') {
            Start-Sleep -Seconds $RetryDelaySec
            return $true
        }

        # Segundo intento (a veces la primera llamada no dispara en caliente)
        Start-Sleep -Seconds $RetryDelaySec
        $out2 = & schtasks.exe /Run /TN $tn 2>&1
        $code2 = $LASTEXITCODE
        $txt2  = ($out2 | Out-String).Trim()
        if ($code2 -eq 0 -or $txt2 -match 'already running' -or $txt2 -match 'ya .*ejecuci') {
            Start-Sleep -Seconds $RetryDelaySec
            return $true
        }

        Write-Log ("schtasks /Run fallo (code={0}/{1}): {2} | {3}" -f $code,$code2,$txt,$txt2) 'WARN'
    } catch {
        Write-Log ("Error invocando schtasks /Run: {0}" -f $_.Exception.Message) 'ERROR'
    }
    return $false
}

function Wait-Running($ServiceName, [int]$Seconds = 65) {
    $limit = (Get-Date).AddSeconds($Seconds)
    do {
        Start-Sleep -Milliseconds 500
        $svc = Get-Service -Name $ServiceName -ErrorAction SilentlyContinue
        if ($svc -and $svc.Status -eq 'Running'){ return $true }
    } while ((Get-Date) -lt $limit)
    return $false
}

# Puerto check con fallback
function Test-ProfilePort([int]$Port = $ProfilesPort){
    try {
        if (Get-Command -Name Test-NetConnection -ErrorAction SilentlyContinue) {
            return Test-NetConnection -ComputerName 127.0.0.1 -Port $Port -InformationLevel Quiet
        } else {
            try {
                $tcp = New-Object System.Net.Sockets.TcpClient
                $iar = $tcp.BeginConnect('127.0.0.1', $Port, $null, $null)
                $ok = $iar.AsyncWaitHandle.WaitOne(800)
                if ($ok) { $tcp.EndConnect($iar); $tcp.Close(); return $true }
                $tcp.Close(); return $false
            } catch { return $false }
        }
    } catch { return $false }
}

function Ensure-ProfilePortHealthy($ServiceName) {
    if (Test-ProfilePort $ProfilesPort) { return $true }

    Write-EventMsg "Servicio en Running pero el puerto $ProfilesPort no responde; intentando reintento..." 'Warning' 2007

    if (-not (Test-IsAdmin)) {
        if (Invoke-FallbackTask) {
            if (Wait-Running -ServiceName $ServiceName -Seconds 40 -and (Test-ProfilePort $ProfilesPort)) {
                Write-EventMsg "Puerto $ProfilesPort OK tras reintento vía tarea programada." 'Information' 1010
                return $true
            } else {
                Write-EventMsg "Tras reintento vía tarea, el puerto $ProfilesPort sigue sin responder." 'Error' 2008
                return $false
            }
        } else {
            Write-EventMsg "No se pudo invocar la tarea programada para reintentar el puerto $ProfilesPort." 'Error' 2009
            return $false
        }
    } else {
        try {
            Restart-Service -Name $ServiceName -Force -ErrorAction Stop
            if (Wait-Running -ServiceName $ServiceName -Seconds 40 -and (Test-ProfilePort $ProfilesPort)) {
                Write-EventMsg "Puerto $ProfilesPort OK tras reinicio del servicio." 'Information' 1011
                return $true
            } else {
                Write-EventMsg "Tras reinicio del servicio, el puerto $ProfilesPort sigue sin responder." 'Error' 2010
                return $false
            }
        } catch {
            Write-EventMsg ("Fallo reiniciando el servicio durante el reintento de puerto {0}: {1}" -f $ProfilesPort, $_.Exception.Message) 'Error' 2011
            return $false
        }
    }
}


function Ensure-Service-Running($Service) {
    if (-not $Service){
        Write-EventMsg "Servicio de Pritunl no encontrado (probé: $($ServiceCandidates -join ', '))." 'Error' 2001
        return 2
    }

    if ($Service.Status -ne 'Running') {
        Write-EventMsg "Servicio '$($Service.ServiceName)' no está en ejecución (estado: $($Service.Status)). Intentando iniciar..." 'Warning' 2002

        if (-not (Test-IsAdmin)) {
            # Intento 1: lanzar tarea y esperar
            if (Invoke-FallbackTask) {
                if (Wait-Running -ServiceName $Service.ServiceName -Seconds 45) {
                    if (Ensure-ProfilePortHealthy -ServiceName $Service.ServiceName) {
                        Write-EventMsg "Servicio '$($Service.ServiceName)' en ejecución (port $ProfilesPort OK) vía tarea programada." 'Information' 1001
                        return 0
                    }
                }

                # Intento 2: dar otra oportunidad (a veces el servicio arranca pero tarda en exponer puerto)
                Start-Sleep -Seconds 5
                if (Wait-Running -ServiceName $Service.ServiceName -Seconds 30 -and (Ensure-ProfilePortHealthy -ServiceName $Service.ServiceName)) {
                    Write-EventMsg "Servicio '$($Service.ServiceName)' en ejecución tras segundo intento (port $ProfilesPort OK) vía tarea programada." 'Information' 1002
                    return 0
                }

                Write-EventMsg "La tarea programada no logró estabilizar el servicio '$($Service.ServiceName)' en el tiempo esperado." 'Error' 2005
                return 2
            } else {
                Write-EventMsg "Sin privilegios y no pude invocar la tarea '$FallbackTask'." 'Error' 2006
                return 2
            }
        }


        try {
                # Prueba restart forzado directo (más efectivo si el estado es 'Stopped' con restos)
                Restart-Service -Name $Service.ServiceName -Force -ErrorAction Stop

                # Espera razonable a Running
                if (-not (Wait-Running -ServiceName $Service.ServiceName -Seconds 30)) {
                    # Si no arrancó, intenta Start-Service como fallback
                    Start-Service -Name $Service.ServiceName -ErrorAction Stop
                    if (-not (Wait-Running -ServiceName $Service.ServiceName -Seconds 30)) {
                        throw "No arrancó"
                    }
                }
            } catch {
                Write-EventMsg "Fallo al iniciar '$($Service.ServiceName)': $($_.Exception.Message). Intentando reinicio forzado..." 'Warning' 2003
                try {
                    Restart-Service -Name $Service.ServiceName -Force -ErrorAction Stop
                    if (-not (Wait-Running -ServiceName $Service.ServiceName -Seconds 30)) { throw "No arrancó tras reinicio" }
                } catch {
                    Write-EventMsg "No se pudo poner en ejecución '$($Service.ServiceName)'. $($_.Exception.Message)" 'Error' 2004
                    return 2
                }
            }
        # Con admin
        try {
            & sc.exe config $Service.ServiceName start= auto | Out-Null
            Start-Service -Name $Service.ServiceName -ErrorAction Stop

            $limit = (Get-Date).AddSeconds(10)
            do {
                Start-Sleep -Milliseconds 300
                $Service = Get-Service -Name $Service.ServiceName -ErrorAction SilentlyContinue
            } while ($Service.Status -ne 'Running' -and (Get-Date) -lt $limit)

            if ($Service.Status -ne 'Running') { throw "No arrancó" }
        } catch {
            Write-EventMsg "Fallo al iniciar '$($Service.ServiceName)': $($_.Exception.Message). Intentando reinicio forzado..." 'Warning' 2003
            try {
                Restart-Service -Name $Service.ServiceName -Force -ErrorAction Stop
                $limit = (Get-Date).AddSeconds(10)
                do {
                    Start-Sleep -Milliseconds 300
                    $Service = Get-Service -Name $Service.ServiceName -ErrorAction SilentlyContinue
                } while ($Service.Status -ne 'Running' -and (Get-Date) -lt $limit)

                if ($Service.Status -ne 'Running') { throw "No arrancó tras reinicio" }
            } catch {
                Write-EventMsg "No se pudo poner en ejecución '$($Service.ServiceName)'. $($_.Exception.Message)" 'Error' 2004
                return 2
            }
        }

        if (-not (Ensure-ProfilePortHealthy -ServiceName $Service.ServiceName)) { return 2 }

        Write-EventMsg "Servicio '$($Service.ServiceName)' en ejecución (port $ProfilesPort OK)." 'Information' 1001
        return 0
    } else {
        if (Ensure-ProfilePortHealthy -ServiceName $Service.ServiceName) {
            Write-Log "Servicio '$($Service.ServiceName)' ya estaba en ejecución y puerto $ProfilesPort OK." 'INFO'
            return 0
        } else { return 2 }
    }
}

# --- Main ---
try {
    Ensure-Path $LogDir

    if (-not $Silent) { Show-ProgressWindow -Title 'Pritunl Monitor' }
    Set-Progress -Percent 10 -Text 'Verificando servicio de Pritunl...'

    $svc = Get-PritunlService
    if (-not $svc) {
        Set-Progress -Percent 30 -Text 'No se encontró el servicio. Revisando instalación...'
        Write-EventMsg "Servicio de Pritunl no encontrado." 'Error' 2001
        Close-Progress
        Show-Error "No se encontró el servicio de Pritunl. Revisa la instalación del cliente."
        exit 2
    }

    Set-Progress -Percent 40 -Text "Estado actual: $($svc.Status). Preparando acciones..."
    $result = Ensure-Service-Running $svc

    if ($result -eq 0) {
        Set-Progress -Percent 90 -Text "Verificando puerto $ProfilesPort..."
        if (Test-ProfilePort $ProfilesPort) {
            Set-Progress -Percent 100 -Text 'Completado.'
            Close-Progress
            Show-Info "Listo. El servicio '$($svc.ServiceName)' está en ejecución y el puerto $ProfilesPort responde."
            exit 0
        } else {
            Close-Progress
            Show-Error "El servicio está en ejecución, pero el puerto $ProfilesPort no respondió. Revisa $LogFile."
            exit 2
        }
    } else {
        Close-Progress
        Show-Error "No se pudo dejar operativo el servicio '$($svc.ServiceName)'. Revisa el log en $LogFile."
        exit 2
    }
} catch {
    Close-Progress
    Write-Log "Error inesperado: $($_.Exception.Message)" "ERROR"
    Show-Error "Ocurrió un error inesperado. Revisa $LogFile."
    exit 2
}

