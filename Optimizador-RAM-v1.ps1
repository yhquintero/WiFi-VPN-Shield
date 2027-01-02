<#
.SYNOPSIS
    Optimizador de RAM independiente para Windows 11.

.DESCRIPTION
    Aplicación de escritorio con la misma identidad visual que Wi-Fi Lock & VPN Shield v4:
    misma paleta, mismos encabezados, mismos botones compactos y mismo registro de eventos.
    Es un programa aparte: no depende del shield, no toca Wi-Fi ni VPN y no necesita la
    carpeta de ese proyecto.

    Qué muestra
      - Todas las aplicaciones y procesos con memoria de trabajo, memoria privada, CPU
        aproximada, si responden y si pertenecen al sistema.
      - Memoria del equipo en tiempo real (total, en uso, disponible, compromiso) leída por
        GlobalMemoryStatusEx, sin llamadas CIM en el bucle de la interfaz.
      - Los procesos que más consumen y recomendaciones calculadas sobre la marcha.

    Qué permite hacer
      - Liberar el working set de todas las aplicaciones de usuario o solo de la seleccionada.
        EmptyWorkingSet no cierra programas ni pierde datos: devuelve páginas inactivas al
        sistema y el proceso las vuelve a paginar cuando las necesita.
      - Finalizar una aplicación con confirmación explícita (nunca procesos del sistema).
      - Guardar un informe en texto y abrir la página de inicio de Windows.
      - Liberar su propia memoria automáticamente cuando crece.

    Qué NO hace
      - No termina procesos del sistema, antivirus ni servicios críticos.
      - No desactiva el archivo de paginación ni cambia servicios.
      - No promete bajar el consumo por debajo de lo que usan las aplicaciones abiertas:
        liberar memoria no es lo mismo que cerrar programas.

.PARAMETER UmbralMB
    Consumo mínimo de working set para que una aplicación sea candidata a la liberación
    automática y manual. Por defecto 100 MB.

.PARAMETER IntervaloActualizacionSegundos
    Cada cuántos segundos se refresca la lista de procesos. Por defecto 3.

.PARAMETER OcultarSistema
    Arranca con la casilla "Ocultar procesos del sistema" marcada.

.PARAMETER SinAislar
    Ejecuta la interfaz en el proceso actual de PowerShell en lugar de abrir un proceso
    propio. Solo para depurar: si en esa misma sesión se abrió y cerró otro programa
    WinForms (por ejemplo Wi-Fi VPN Shield), sus temporizadores pueden seguir vivos y el
    bucle de mensajes compartido terminaría ejecutándolos.

.NOTES
    Por defecto la aplicación se relanza en un proceso propio con la ventana de consola
    oculta. Eso la aísla de cualquier resto de una app anterior en la misma sesión y deja
    el terminal libre de inmediato.

.EXAMPLE
    .\Optimizador-RAM.ps1

.EXAMPLE
    .\Optimizador-RAM.ps1 -UmbralMB 200 -IntervaloActualizacionSegundos 5
#>

[CmdletBinding()]
param(
    [int]$UmbralMB = 100,
    [int]$IntervaloActualizacionSegundos = 3,
    [switch]$OcultarSistema,
    [switch]$SinAislar,
    [switch]$ProcesoAislado
)

Set-StrictMode -Version 1.0
$ErrorActionPreference = "Stop"

# ============================================================================
# Aislamiento del proceso.
# Windows Forms comparte el bucle de mensajes del hilo de la sesión de PowerShell.
# Si antes se abrió y cerró otro programa WinForms (Wi-Fi VPN Shield v3/v4) y su
# temporizador no llegó a liberarse, ese temporizador sigue disparando y ejecuta
# código de un script que ya no existe: el síntoma típico es una excepción
# "El término Check-BackgroundJobs no se reconoce" dentro de esta aplicación.
# Abrir la interfaz en un proceso propio elimina el problema de raíz.
# ============================================================================
$script:ModoAislado = [bool]$ProcesoAislado

if (-not $ProcesoAislado -and -not $SinAislar) {
    $rutaScript = [string]$PSCommandPath
    if ([string]::IsNullOrWhiteSpace($rutaScript)) {
        try { $rutaScript = [string]$MyInvocation.MyCommand.Path } catch { $rutaScript = "" }
    }
    if (-not [string]::IsNullOrWhiteSpace($rutaScript)) {
        $nombreMotor = if ($PSVersionTable.PSEdition -eq 'Core') { 'pwsh.exe' } else { 'powershell.exe' }
        $ejecutable = Join-Path -Path $PSHOME -ChildPath $nombreMotor
        $argumentos = @('-NoProfile')
        $politica = $null
        try { $politica = Get-ExecutionPolicy -ErrorAction Stop } catch { }
        if (-not [string]::IsNullOrWhiteSpace($politica) -and $politica -ne 'Undefined') {
            $argumentos += @('-ExecutionPolicy', [string]$politica)
        }
        $argumentos += @('-File', ('"' + $rutaScript + '"'), '-ProcesoAislado')
        $argumentos += @('-UmbralMB', [string]$UmbralMB)
        $argumentos += @('-IntervaloActualizacionSegundos', [string]$IntervaloActualizacionSegundos)
        if ($OcultarSistema) { $argumentos += '-OcultarSistema' }
        try {
            $parametrosInicio = @{
                FilePath = $ejecutable
                ArgumentList = $argumentos
                WindowStyle = 'Hidden'
                WorkingDirectory = (Split-Path -Parent $rutaScript)
                PassThru = $true
                ErrorAction = 'Stop'
            }
            $procesoLanzado = Start-Process @parametrosInicio
            # Si el hijo no sobrevive al arranque (política de ejecución, ruta, etc.)
            # se continúa aquí en lugar de dejar al usuario sin ventana.
            Start-Sleep -Milliseconds 1200
            $sigueVivo = $true
            try { $sigueVivo = -not $procesoLanzado.HasExited } catch { $sigueVivo = $true }
            if ($sigueVivo) {
                Write-Host "Optimizador de RAM iniciado en un proceso propio (PID $($procesoLanzado.Id))." -ForegroundColor Green
                Write-Host "La ventana queda independiente de esta consola; puedes cerrarla cuando quieras." -ForegroundColor DarkGray
                exit 0
            }
            Write-Host "El proceso aislado terminó al arrancar. Se continúa en esta consola." -ForegroundColor Yellow
        }
        catch {
            Write-Host "No se pudo abrir el proceso aislado ($($_.Exception.Message)). Se continúa en este proceso." -ForegroundColor Yellow
        }
    }
}

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
[System.Windows.Forms.Application]::EnableVisualStyles()

# Las excepciones no controladas del bucle de mensajes se registran en lugar de
# mostrar el diálogo de bloqueo de .NET y cerrar la aplicación.
[System.Windows.Forms.Application]::SetUnhandledExceptionMode([System.Windows.Forms.UnhandledExceptionMode]::CatchException)

# ============================================================================
# API nativa: memoria del sistema y liberación del working set.
# GlobalMemoryStatusEx evita consultas CIM cada 3 segundos; EmptyWorkingSet solo
# devuelve páginas inactivas y nunca modifica datos del proceso.
# ============================================================================
$script:ApiState = 0

function Initialize-NativeApi {
    if ($script:ApiState -eq 1) { return $true }
    if ($script:ApiState -eq -1) { return $false }
    try {
        Add-Type -ErrorAction Stop -TypeDefinition @'
using System;
using System.Runtime.InteropServices;

namespace RamOptimizer
{
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Auto)]
    public class MemoryStatus
    {
        public uint Length;
        public uint MemoryLoad;
        public ulong TotalPhysical;
        public ulong AvailablePhysical;
        public ulong TotalPageFile;
        public ulong AvailablePageFile;
        public ulong TotalVirtual;
        public ulong AvailableVirtual;
        public ulong AvailableExtendedVirtual;

        public MemoryStatus()
        {
            this.Length = (uint)Marshal.SizeOf(typeof(MemoryStatus));
        }
    }

    public static class Native
    {
        [DllImport("kernel32.dll", SetLastError = true)]
        [return: MarshalAs(UnmanagedType.Bool)]
        public static extern bool GlobalMemoryStatusEx([In, Out] MemoryStatus status);

        [DllImport("psapi.dll", SetLastError = true)]
        [return: MarshalAs(UnmanagedType.Bool)]
        public static extern bool EmptyWorkingSet(IntPtr processHandle);
    }
}
'@
        $script:ApiState = 1
    }
    catch {
        if ([string]$_.Exception.Message -match 'already exists|ya existe') { $script:ApiState = 1 }
        else { $script:ApiState = -1 }
    }
    return ($script:ApiState -eq 1)
}

# ============================================================================
# Estado de la aplicación. Todo se inicializa aquí: el script usa
# Set-StrictMode, así que una variable sin declarar sería un error.
# ============================================================================
$script:ColorFondo = [System.Drawing.Color]::FromArgb(10, 14, 23)
$script:ColorTarjeta = [System.Drawing.Color]::FromArgb(17, 24, 39)
$script:ColorCabecera = [System.Drawing.Color]::FromArgb(15, 23, 42)
$script:ColorTexto = [System.Drawing.Color]::FromArgb(243, 244, 246)
$script:ColorTenue = [System.Drawing.Color]::FromArgb(148, 163, 184)
$script:ColorCian = [System.Drawing.Color]::FromArgb(34, 211, 238)
$script:ColorVerde = [System.Drawing.Color]::FromArgb(52, 211, 153)
$script:ColorAmbar = [System.Drawing.Color]::FromArgb(245, 158, 11)
$script:ColorRojo = [System.Drawing.Color]::FromArgb(248, 113, 113)
$script:ColorSeleccion = [System.Drawing.Color]::FromArgb(8, 47, 73)
$script:ColorPista = [System.Drawing.Color]::FromArgb(30, 41, 59)

$script:IcoDot = "*"
$script:IcoOk = "[OK]"
$script:IcoX = "[X]"
$script:IcoRefresh = "[R]"
$script:IcoGear = "[CFG]"
$script:IcoInfo = "[i]"
$script:IcoSave = "[S]"

$script:LogHistory = New-Object System.Collections.Generic.List[string]
$script:LogBox = $null
$script:ChkAutoScroll = $null
$script:LstApps = $null
$script:LstTips = $null
$script:ChkAuto = $null
$script:ChkOcultarSistema = $null
$script:CmbOrden = $null
$script:LblTotal = $null
$script:LblUso = $null
$script:LblLibre = $null
$script:LblCompromiso = $null
$script:LblPorcentaje = $null
$script:LblEstado = $null
$script:LblMemoriaApp = $null
$script:LblResumen = $null
$script:LblTop = $null
$script:PanelMemoria = $null
$script:BarraCabecera = $null
$script:UiRes = $null
$script:UiTimer = $null
$script:MemoryTimer = $null
$script:FormClosing = $false
$script:RamPercent = 0.0
$script:RamTotalMB = 0.0
$script:RamUsedMB = 0.0
$script:RamFreeMB = 0.0
$script:RamCommitMB = 0.0
$script:RamCommitLimitMB = 0.0
$script:CpuSamples = @{}
$script:LastSnapshotTime = [DateTime]::MinValue
$script:MaxWorkingSet = 1.0
$script:CurrentSnapshot = @()
$script:ProtectedNames = @()
$script:LastTrimSummary = "Sin liberaciones en esta sesión."
$script:TickCount = 0
$script:SortMode = "Memoria"
$script:CoreCount = [Environment]::ProcessorCount
$script:BytesPerMB = 1048576.0
$script:MemoryAutoTrimMB = 250
$script:LastSelfTrim = [DateTime]::MinValue
$script:ThreadExceptionHandler = $null

# ============================================================================
# Utilidades de formato y registro
# ============================================================================
function Get-ProtectedProcessNames {
    if ($script:ProtectedNames.Count -gt 0) { return $script:ProtectedNames }
    $script:ProtectedNames = @(
        'System', 'Idle', 'Registry', 'Memory Compression', 'Secure System',
        'smss', 'csrss', 'wininit', 'winlogon', 'services', 'lsass', 'svchost',
        'fontdrvhost', 'dwm', 'LogonUI', 'MsMpEng', 'MpDefenderCoreService',
        'SecurityHealthService', 'SgrmBroker', 'audiodg', 'SystemSettings',
        'WUDFHost', 'TrustedInstaller', 'WmiPrvSE', 'ctfmon', 'sihost',
        'StartMenuExperienceHost', 'ShellExperienceHost', 'SearchHost', 'SearchIndexer'
    )
    return $script:ProtectedNames
}

function Test-ProtectedProcess {
    param([string]$Name)
    return ((Get-ProtectedProcessNames) -contains $Name)
}

function Format-Memoria {
    param([double]$Megabytes)
    if ($Megabytes -ge 1024) {
        return ("{0:N2} GB" -f ($Megabytes / 1024.0))
    }
    return ("{0:N1} MB" -f $Megabytes)
}

function Write-Log {
    param([string]$Message, [string]$Level = "INFO")
    $line = "[$(Get-Date -Format 'HH:mm:ss')] [$Level] $Message"
    [void]$script:LogHistory.Add($line)
    while ($script:LogHistory.Count -gt 800) { $script:LogHistory.RemoveAt(0) }
    if ($null -eq $script:LogBox) { return }

    $color = [System.Drawing.Color]::FromArgb(209, 213, 219)
    if ($Level -eq "SUCCESS") { $color = $script:ColorVerde }
    elseif ($Level -eq "ERROR") { $color = $script:ColorRojo }
    elseif ($Level -eq "WARN") { $color = [System.Drawing.Color]::FromArgb(251, 191, 36) }
    elseif ($Level -eq "INFO") { $color = [System.Drawing.Color]::FromArgb(156, 163, 175) }
    elseif ($Level -eq "CYAN") { $color = $script:ColorCian }

    # El RichTextBox guarda formato por carácter: se mantiene acotado a 128 KB.
    if ($script:LogBox.TextLength -gt 131072) {
        $keepLines = 400
        if ($script:LogHistory.Count -lt $keepLines) { $keepLines = $script:LogHistory.Count }
        $recent = @($script:LogHistory.GetRange($script:LogHistory.Count - $keepLines, $keepLines))
        $script:LogBox.Clear()
        $script:LogBox.AppendText(($recent -join "`r`n") + "`r`n")
    }
    else {
        $script:LogBox.SelectionStart = $script:LogBox.TextLength
        $script:LogBox.SelectionLength = 0
        $script:LogBox.SelectionColor = $color
        $script:LogBox.AppendText($line + "`r`n")
    }
    if ($null -ne $script:ChkAutoScroll -and $script:ChkAutoScroll.Checked) { $script:LogBox.ScrollToCaret() }
}

# ============================================================================
# Medición del sistema y de los procesos
# ============================================================================
function Get-MemoriaSistema {
    $result = [pscustomobject]@{
        Available = $false; TotalMB = 0.0; UsedMB = 0.0; FreeMB = 0.0
        UsedPercent = 0.0; CommitMB = 0.0; CommitLimitMB = 0.0
    }
    if (-not (Initialize-NativeApi)) { return $result }
    try {
        $status = New-Object RamOptimizer.MemoryStatus
        if (-not [RamOptimizer.Native]::GlobalMemoryStatusEx($status)) { return $result }
        $result.TotalMB = [math]::Round([double]$status.TotalPhysical / $script:BytesPerMB, 0)
        $result.FreeMB = [math]::Round([double]$status.AvailablePhysical / $script:BytesPerMB, 0)
        $result.UsedMB = [math]::Round(($result.TotalMB - $result.FreeMB), 0)
        $result.UsedPercent = [double]$status.MemoryLoad
        $result.CommitLimitMB = [math]::Round([double]$status.TotalPageFile / $script:BytesPerMB, 0)
        $result.CommitMB = [math]::Round(([double]$status.TotalPageFile - [double]$status.AvailablePageFile) / $script:BytesPerMB, 0)
        $result.Available = $true
    }
    catch { }
    return $result
}

function Get-ProcessSnapshot {
    $now = Get-Date
    $elapsed = ($now - $script:LastSnapshotTime).TotalSeconds
    if ($elapsed -le 0) { $elapsed = 1.0 }
    $script:LastSnapshotTime = $now

    $list = New-Object System.Collections.Generic.List[object]
    $newSamples = @{}
    foreach ($process in @(Get-Process -ErrorAction SilentlyContinue)) {
        $name = ""
        try { $name = [string]$process.ProcessName } catch { continue }
        if ([string]::IsNullOrWhiteSpace($name)) { continue }

        $workingSet = 0.0
        $privateBytes = 0.0
        $threads = 0
        $handles = 0
        $responding = $true
        $title = ""
        try { $workingSet = [double]$process.WorkingSet64 } catch { }
        try { $privateBytes = [double]$process.PrivateMemorySize64 } catch { }
        try { $threads = [int]$process.Threads.Count } catch { }
        try { $handles = [int]$process.HandleCount } catch { }
        try { $responding = [bool]$process.Responding } catch { }
        try { $title = [string]$process.MainWindowTitle } catch { }
        $cpuPercent = 0.0
        try {
            $cpuSeconds = $process.TotalProcessorTime.TotalSeconds
            $previous = $null
            if ($script:CpuSamples.ContainsKey([int]$process.Id)) { $previous = $script:CpuSamples[[int]$process.Id] }
            if ($null -ne $previous -and $elapsed -gt 0 -and $script:CoreCount -gt 0) {
                $delta = [double]$cpuSeconds - [double]$previous
                if ($delta -ge 0) { $cpuPercent = ($delta * 100.0) / ($elapsed * $script:CoreCount) }
                if ($cpuPercent -gt 100.0) { $cpuPercent = 100.0 }
            }
            $newSamples[[int]$process.Id] = [double]$cpuSeconds
        }
        catch { }
        $workingSetMB = [math]::Round($workingSet / $script:BytesPerMB, 1)
        $privateMB = [math]::Round($privateBytes / $script:BytesPerMB, 1)
        # Los textos de la lista se calculan una vez por refresco: el dibujado
        # del ListBox solo los lee y no llama a funciones de formato por elemento.
        $privateText = if ($privateMB -ge 1024) { "{0:N2} GB" -f ($privateMB / 1024.0) } else { "{0:N1} MB" -f $privateMB }
        $memText = if ($workingSetMB -ge 1024) { "{0:N2} GB" -f ($workingSetMB / 1024.0) } else { "{0:N1} MB" -f $workingSetMB }
        $meta = ("PID {0} · CPU {1} % · privada {2}" -f [int]$process.Id, [math]::Round($cpuPercent, 1), $privateText)
        if (-not $responding) { $meta += " · sin respuesta" }
        $level = "ok"
        if ($workingSetMB -ge 800) { $level = "crit" }
        elseif ($workingSetMB -ge 300) { $level = "warn" }
        [void]$list.Add([pscustomobject]@{
            Id = [int]$process.Id
            Name = $name
            WorkingSetMB = $workingSetMB
            PrivateMB = $privateMB
            CpuPercent = [math]::Round($cpuPercent, 1)
            Threads = $threads
            Handles = $handles
            Responding = $responding
            Title = $title
            IsProtected = (Test-ProtectedProcess -Name $name)
            MemText = $memText
            MetaText = $meta
            Level = $level
        })
    }
    $script:CpuSamples = $newSamples
    return $list.ToArray()
}

function Sort-ProcessSnapshot {
    param([object[]]$Items, [string]$Mode)
    switch ($Mode) {
        "CPU" { return @($Items | Sort-Object -Property CpuPercent -Descending) }
        "Nombre" { return @($Items | Sort-Object -Property Name) }
        "PID" { return @($Items | Sort-Object -Property Id) }
        default { return @($Items | Sort-Object -Property WorkingSetMB -Descending) }
    }
}

function Get-Recomendaciones {
    param([object[]]$Items)

    $tips = New-Object System.Collections.Generic.List[string]
    if ($script:RamPercent -ge 85) {
        [void]$tips.Add("RAM al $($script:RamPercent)% : cierra las aplicaciones que no estés usando antes de abrir más.")
    }
    elseif ($script:RamPercent -ge 70) {
        [void]$tips.Add("RAM al $($script:RamPercent)%. Es alto pero normal con navegador y varias apps abiertas.")
    }

    $navegadores = @('msedge', 'chrome', 'firefox', 'brave', 'opera')
    foreach ($navegador in $navegadores) {
        $grupo = @($Items | Where-Object { $_.Name -eq $navegador })
        if ($grupo.Count -eq 0) { continue }
        $total = 0.0
        foreach ($item in $grupo) { $total += $item.WorkingSetMB }
        if ($total -ge 200) {
            [void]$tips.Add(("{0}: {1} procesos y {2}. Activa la suspensión de pestañas inactivas." -f
                $navegador, $grupo.Count, (Format-Memoria -Megabytes $total)))
        }
    }

    $pesados = @(
        @{ Match = 'BingWallpaper'; Label = 'Bing Wallpaper' },
        @{ Match = 'Everything'; Label = 'Everything (indexador)' },
        @{ Match = 'GitHubDesktop'; Label = 'GitHub Desktop' },
        @{ Match = 'WhatsApp'; Label = 'WhatsApp de escritorio' },
        @{ Match = 'Teams'; Label = 'Microsoft Teams' },
        @{ Match = 'OneDrive'; Label = 'OneDrive' },
        @{ Match = 'WidgetService'; Label = 'Widgets de Windows' }
    )
    foreach ($pesado in $pesados) {
        $grupo = @($Items | Where-Object { $_.Name -like $pesado.Match })
        if ($grupo.Count -eq 0) { continue }
        $total = 0.0
        foreach ($item in $grupo) { $total += $item.WorkingSetMB }
        if ($total -ge 100) {
            [void]$tips.Add(("{0}: {1}. Si no lo usas ahora, ciérralo o quítalo del inicio." -f
                $pesado.Label, (Format-Memoria -Megabytes $total)))
        }
    }

    $shells = @($Items | Where-Object { $_.Name -in @('powershell', 'pwsh', 'conhost') })
    if ($shells.Count -ge 3) {
        $total = 0.0
        foreach ($item in $shells) { $total += $item.WorkingSetMB }
        [void]$tips.Add(("{0} procesos de consola PowerShell con {1}. Cierra las ventanas y tareas que no uses." -f
            $shells.Count, (Format-Memoria -Megabytes $total)))
    }

    $sinRespuesta = @($Items | Where-Object { -not $_.Responding -and -not $_.IsProtected })
    if ($sinRespuesta.Count -gt 0) {
        [void]$tips.Add(("{0} aplicación(es) no responden: {1}. Revisa si están bloqueadas." -f
            $sinRespuesta.Count, (($sinRespuesta | Select-Object -First 3 | ForEach-Object { $_.Name }) -join ', ')))
    }

    if ($tips.Count -eq 0) { [void]$tips.Add("Sin patrones de consumo alto: el equipo está en un rango normal.") }
    [void]$tips.Add("El archivo de paginación debe seguir gestionado por Windows; desactivarlo empeora el rendimiento.")
    [void]$tips.Add("Liberar memoria devuelve páginas inactivas; el consumo de fondo solo baja cerrando aplicaciones.")
    return $tips.ToArray()
}

# ============================================================================
# Liberación de memoria por proceso
# ============================================================================
function Invoke-TrimProceso {
    param([int]$ProcessId)

    $result = [pscustomobject]@{
        Id = $ProcessId; Name = ""; BeforeMB = 0.0; AfterMB = 0.0; FreedMB = 0.0
        Applied = $false; Message = ""
    }
    if (-not (Initialize-NativeApi)) {
        $result.Message = "EmptyWorkingSet no disponible en este sistema."
        return $result
    }

    $process = $null
    try { $process = Get-Process -Id $ProcessId -ErrorAction Stop } catch {
        $result.Message = "El proceso terminó o no es accesible."
        return $result
    }
    $result.Name = [string]$process.ProcessName
    try { $result.BeforeMB = [math]::Round($process.WorkingSet64 / $script:BytesPerMB, 1) } catch {
        $result.Message = "No se pudo leer la memoria del proceso."
        return $result
    }

    $handle = [IntPtr]::Zero
    try { $handle = $process.Handle } catch {
        $result.Message = "Sin permisos sobre el proceso."
        return $result
    }
    try { $result.Applied = [bool][RamOptimizer.Native]::EmptyWorkingSet($handle) } catch {
        $result.Applied = $false
        $result.Message = [string]$_.Exception.Message
        return $result
    }
    try { $process.Refresh(); $result.AfterMB = [math]::Round($process.WorkingSet64 / $script:BytesPerMB, 1) } catch { $result.AfterMB = $result.BeforeMB }
    $result.FreedMB = [math]::Round(($result.BeforeMB - $result.AfterMB), 1)
    if ($result.FreedMB -lt 0) { $result.FreedMB = 0.0 }
    return $result
}

function Invoke-TrimGlobal {
    param([int]$MinimumMB = 100)

    $freedTotal = 0.0
    $trimmed = 0
    $skipped = 0
    $candidates = @(Get-Process -ErrorAction SilentlyContinue | Where-Object {
        $_.Id -ne $PID
    })

    foreach ($process in $candidates) {
        $name = ""
        try { $name = [string]$process.ProcessName } catch { continue }
        if (Test-ProtectedProcess -Name $name) { $skipped++; continue }
        $workingSetMB = 0.0
        try { $workingSetMB = [double]$process.WorkingSet64 / $script:BytesPerMB } catch { continue }
        if ($workingSetMB -lt $MinimumMB) { continue }

        $result = Invoke-TrimProceso -ProcessId ([int]$process.Id)
        if (-not $result.Applied) { $skipped++; continue }
        $trimmed++
        $freedTotal += $result.FreedMB
        if ($result.FreedMB -ge 5.0) {
            Write-Log ("{0} (PID {1}): {2} MB -> {3} MB" -f $result.Name, $result.Id, $result.BeforeMB, $result.AfterMB) "INFO"
        }
    }

    $summary = "Liberación completada: {0} aplicaciones ajustadas, {1} MB devueltos, {2} procesos omitidos." -f
        $trimmed, [math]::Round($freedTotal, 1), $skipped
    $script:LastTrimSummary = $summary
    return [pscustomobject]@{ Trimmed = $trimmed; Skipped = $skipped; FreedMB = [math]::Round($freedTotal, 1); Summary = $summary }
}

function Invoke-AutoTrimPropio {
    $now = Get-Date
    if (($now - $script:LastSelfTrim).TotalSeconds -lt 600) { return }
    $self = [System.Diagnostics.Process]::GetCurrentProcess()
    $privateMB = 0.0
    try { $self.Refresh(); $privateMB = [double]$self.PrivateMemorySize64 / $script:BytesPerMB } catch { return }
    if ($privateMB -lt $script:MemoryAutoTrimMB) { return }
    $script:LastSelfTrim = $now
    $before = 0.0
    try { $before = [double]$self.WorkingSet64 / $script:BytesPerMB } catch { $before = 0.0 }
    try {
        [System.GC]::Collect()
        [System.GC]::WaitForPendingFinalizers()
        [System.GC]::Collect()
        if (Initialize-NativeApi) { $null = [RamOptimizer.Native]::EmptyWorkingSet($self.Handle) }
        $self.Refresh()
    }
    catch { }
    $after = $before
    try { $after = [double]$self.WorkingSet64 / $script:BytesPerMB } catch { }
    Write-Log ("Memoria propia liberada: {0:N1} MB -> {1:N1} MB" -f $before, $after) "INFO"
}

# ============================================================================
# Controles con la identidad visual del shield
# ============================================================================
function New-UILabel {
    param([string]$Text, [float]$Size = 9, [bool]$Bold = $false, [System.Drawing.Color]$Color)
    $style = if ($Bold) { [System.Drawing.FontStyle]::Bold } else { [System.Drawing.FontStyle]::Regular }
    $label = New-Object System.Windows.Forms.Label
    $label.Text = $Text
    $label.AutoSize = $true
    $label.ForeColor = $Color
    $label.Font = New-Object System.Drawing.Font("Segoe UI", $Size, $style)
    return $label
}

function New-UIButton {
    param(
        [string]$Text,
        [System.Drawing.Color]$BackColor,
        [System.Drawing.Color]$ForeColor,
        [int]$Height = 26,
        [float]$FontSize = 8,
        [int]$Width = 150
    )
    $button = New-Object System.Windows.Forms.Button
    $button.Text = $Text
    $button.AutoSize = $false
    $button.Dock = 'None'
    $button.Anchor = ([System.Windows.Forms.AnchorStyles]::Top -bor [System.Windows.Forms.AnchorStyles]::Left)
    $button.Size = New-Object System.Drawing.Size($Width, $Height)
    $button.Margin = New-Object System.Windows.Forms.Padding(2)
    $button.BackColor = $BackColor
    $button.ForeColor = $ForeColor
    $button.Font = New-Object System.Drawing.Font("Segoe UI", $FontSize, [System.Drawing.FontStyle]::Bold)
    $button.FlatStyle = 'Flat'
    $button.FlatAppearance.BorderSize = 0
    $button.UseVisualStyleBackColor = $false
    return $button
}

function New-TarjetaEtiqueta {
    param([string]$Text, [System.Drawing.Color]$Color, [bool]$Bold = $false, [float]$Size = 8.5)
    $label = New-UILabel -Text $Text -Size $Size -Bold $Bold -Color $Color
    $label.Dock = 'Fill'
    $label.TextAlign = 'MiddleLeft'
    $label.Padding = New-Object System.Windows.Forms.Padding(10, 0, 0, 0)
    return $label
}

function Get-UiResources {
    if ($null -ne $script:UiRes) { return $script:UiRes }
    $script:UiRes = [pscustomobject]@{
        FontNombre = New-Object System.Drawing.Font("Segoe UI", 10, [System.Drawing.FontStyle]::Bold)
        FontMeta = New-Object System.Drawing.Font("Segoe UI", 8, [System.Drawing.FontStyle]::Regular)
        FontValor = New-Object System.Drawing.Font("Consolas", 9.5, [System.Drawing.FontStyle]::Bold)
        FontTarjeta = New-Object System.Drawing.Font("Segoe UI", 8.5, [System.Drawing.FontStyle]::Bold)
        BrushFondo = New-Object System.Drawing.SolidBrush($script:ColorFondo)
        BrushSeleccion = New-Object System.Drawing.SolidBrush($script:ColorSeleccion)
        BrushTexto = New-Object System.Drawing.SolidBrush($script:ColorTexto)
        BrushTenue = New-Object System.Drawing.SolidBrush($script:ColorTenue)
        BrushPista = New-Object System.Drawing.SolidBrush($script:ColorPista)
        BrushVerde = New-Object System.Drawing.SolidBrush($script:ColorVerde)
        BrushAmbar = New-Object System.Drawing.SolidBrush($script:ColorAmbar)
        BrushRojo = New-Object System.Drawing.SolidBrush($script:ColorRojo)
        BrushCian = New-Object System.Drawing.SolidBrush($script:ColorCian)
    }
    return $script:UiRes
}

function Clear-UiResources {
    if ($null -eq $script:UiRes) { return }
    $resources = $script:UiRes
    foreach ($property in $resources.PSObject.Properties) {
        if ($null -ne $property.Value) { try { $property.Value.Dispose() } catch { } }
    }
    $script:UiRes = $null
}

# ============================================================================
# Actualización de la interfaz
# ============================================================================
function Update-PanelMemoria {
    if ($null -ne $script:PanelMemoria) { $script:PanelMemoria.Invalidate() }
}

function Update-ResumenMemoria {
    $memory = Get-MemoriaSistema
    if (-not $memory.Available) {
        if ($null -ne $script:LblEstado) { $script:LblEstado.Text = "$($script:IcoX) No se pudo leer la memoria del sistema" }
        return
    }
    $script:RamTotalMB = $memory.TotalMB
    $script:RamUsedMB = $memory.UsedMB
    $script:RamFreeMB = $memory.FreeMB
    $script:RamCommitMB = $memory.CommitMB
    $script:RamCommitLimitMB = $memory.CommitLimitMB
    $script:RamPercent = $memory.UsedPercent

    if ($null -ne $script:LblPorcentaje) { $script:LblPorcentaje.Text = ("{0} %" -f [int]$memory.UsedPercent) }
    if ($null -ne $script:LblTotal) { $script:LblTotal.Text = (Format-Memoria -Megabytes $memory.TotalMB) }
    if ($null -ne $script:LblUso) { $script:LblUso.Text = (Format-Memoria -Megabytes $memory.UsedMB) }
    if ($null -ne $script:LblLibre) { $script:LblLibre.Text = (Format-Memoria -Megabytes $memory.FreeMB) }
    if ($null -ne $script:LblCompromiso) {
        $script:LblCompromiso.Text = ("{0} de {1}" -f (Format-Memoria -Megabytes $memory.CommitMB), (Format-Memoria -Megabytes $memory.CommitLimitMB))
    }
    if ($null -ne $script:LblPorcentaje) {
        $colorTexto = if ($memory.UsedPercent -ge 85) { $script:ColorRojo } elseif ($memory.UsedPercent -ge 70) { $script:ColorAmbar } else { $script:ColorVerde }
        $script:LblPorcentaje.ForeColor = $colorTexto
    }
    Update-PanelMemoria
}

# Cualquier fallo al refrescar se registra y la ventana sigue viva: con
# $ErrorActionPreference = "Stop" una excepción sin capturar cerraría la aplicación.
function Update-ListaProcesos {
    try { Update-ListaProcesosInterno }
    catch {
        Write-Log "No se pudo actualizar la lista de procesos: $($_.Exception.Message)" "ERROR"
    }
}

function Update-ListaProcesosInterno {
    if ($null -eq $script:LstApps) { return }

    $seleccionado = -1
    if ($null -ne $script:LstApps.SelectedItem) {
        try { $seleccionado = [int]$script:LstApps.SelectedItem.Id } catch { $seleccionado = -1 }
    }

    $snapshot = @(Get-ProcessSnapshot)
    $script:CurrentSnapshot = $snapshot
    $ocultar = ($null -ne $script:ChkOcultarSistema -and $script:ChkOcultarSistema.Checked)
    if ($ocultar) { $snapshot = @($snapshot | Where-Object { -not $_.IsProtected }) }
    $ordenado = @(Sort-ProcessSnapshot -Items $snapshot -Mode $script:SortMode)

    $maximo = 1.0
    foreach ($item in $ordenado) { if ($item.WorkingSetMB -gt $maximo) { $maximo = [double]$item.WorkingSetMB } }
    $script:MaxWorkingSet = $maximo

    $script:LstApps.BeginUpdate()
    try {
        $script:LstApps.Items.Clear()
        foreach ($item in $ordenado) { [void]$script:LstApps.Items.Add($item) }
    }
    finally { $script:LstApps.EndUpdate() }

    if ($seleccionado -ge 0) {
        for ($i = 0; $i -lt $script:LstApps.Items.Count; $i++) {
            if ([int]$script:LstApps.Items[$i].Id -eq $seleccionado) {
                $script:LstApps.SelectedIndex = $i
                break
            }
        }
    }

    $totalProcesos = $script:CurrentSnapshot.Count
    $visibles = $script:LstApps.Items.Count
    if ($null -ne $script:LblResumen) {
        if ($null -ne $script:LstApps.SelectedItem) {
            $script:LblResumen.Text = ("Seleccionado: {0} (PID {1}) · {2} de {3} procesos" -f
                $script:LstApps.SelectedItem.Name, $script:LstApps.SelectedItem.Id, $visibles, $totalProcesos)
        }
        else {
            $script:LblResumen.Text = ("{0} procesos visibles de {1}" -f $visibles, $totalProcesos)
        }
    }

    $tops = @($script:CurrentSnapshot | Sort-Object -Property WorkingSetMB -Descending | Select-Object -First 5)
    if ($null -ne $script:LblTop) {
        $lineas = New-Object System.Collections.Generic.List[string]
        foreach ($top in $tops) {
            [void]$lineas.Add(("{0} - {1}" -f $top.Name, (Format-Memoria -Megabytes $top.WorkingSetMB)))
        }
        if ($lineas.Count -eq 0) { [void]$lineas.Add("Sin datos") }
        $script:LblTop.Text = ($lineas -join "`r`n")
    }

    if ($null -ne $script:LstTips -and (($script:TickCount % 5) -eq 0 -or $script:LstTips.Items.Count -eq 0)) {
        $tips = @(Get-Recomendaciones -Items $script:CurrentSnapshot)
        $script:LstTips.BeginUpdate()
        try {
            $script:LstTips.Items.Clear()
            foreach ($tip in $tips) { [void]$script:LstTips.Items.Add($tip) }
        }
        finally { $script:LstTips.EndUpdate() }
    }

    $script:TickCount++
    if ($null -ne $script:LblEstado) {
        $script:LblEstado.Text = ("{0} {1} procesos · actualizado {2}" -f $script:IcoDot, $totalProcesos, (Get-Date -Format 'HH:mm:ss'))
        $script:LblEstado.ForeColor = $script:ColorTenue
    }
    Update-RendimientoPropio
}

function Update-RendimientoPropio {
    if ($null -eq $script:LblMemoriaApp) { return }
    $self = [System.Diagnostics.Process]::GetCurrentProcess()
    $workingSet = 0.0
    $private = 0.0
    try { $self.Refresh(); $workingSet = [double]$self.WorkingSet64 / $script:BytesPerMB; $private = [double]$self.PrivateMemorySize64 / $script:BytesPerMB } catch { }
    $script:LblMemoriaApp.Text = ("RAM app: {0:N1} MB (privada {1:N1} MB) | umbral {2} MB" -f $workingSet, $private, $UmbralMB)
}

# ============================================================================
# Acciones
# ============================================================================
function Get-SelectedProcess {
    if ($null -eq $script:LstApps -or $null -eq $script:LstApps.SelectedItem) {
        Write-Log "Selecciona una aplicación de la lista." "WARN"
        return $null
    }
    return $script:LstApps.SelectedItem
}

function Invoke-LiberarGlobal {
    $memory = Get-MemoriaSistema
    if ($memory.Available -and $memory.UsedPercent -lt 40) {
        Write-Log "El uso de RAM es bajo ($($memory.UsedPercent) %); no se fuerza la liberación." "INFO"
        return
    }
    $respuesta = [System.Windows.Forms.MessageBox]::Show(
        ("Se liberará el working set de las aplicaciones de usuario que usen más de {0} MB.`r`n`r`n" +
         "No se cierra ningún programa ni se pierden datos: solo se devuelven al sistema las `r`n" +
         "páginas inactivas. ¿Continuar?") -f $UmbralMB,
        "Liberar memoria RAM",
        [System.Windows.Forms.MessageBoxButtons]::YesNo,
        [System.Windows.Forms.MessageBoxIcon]::Question)
    if ($respuesta -ne [System.Windows.Forms.DialogResult]::Yes) {
        Write-Log "Liberación de memoria cancelada por el usuario." "WARN"
        return
    }

    $cursorPrevio = [System.Windows.Forms.Cursor]::Current
    [System.Windows.Forms.Cursor]::Current = [System.Windows.Forms.Cursors]::WaitCursor
    try {
        Write-Log "Liberando memoria de aplicaciones de usuario (umbral $UmbralMB MB)..." "CYAN"
        $resultado = Invoke-TrimGlobal -MinimumMB $UmbralMB
        Write-Log $resultado.Summary "SUCCESS"
    }
    catch {
        Write-Log "La liberación se interrumpió: $($_.Exception.Message)" "ERROR"
    }
    finally {
        [System.Windows.Forms.Cursor]::Current = $cursorPrevio
    }

    Update-ResumenMemoria
    Update-ListaProcesos
    [System.Windows.Forms.MessageBox]::Show($script:LastTrimSummary, "Liberar memoria RAM",
        [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Information) | Out-Null
}

function Invoke-LiberarSeleccionada {
    $selected = Get-SelectedProcess
    if ($null -eq $selected) { return }
    $resultado = Invoke-TrimProceso -ProcessId ([int]$selected.Id)
    if ($resultado.Applied) {
        Write-Log ("{0} (PID {1}): {2} MB -> {3} MB ({4} MB liberados)" -f $resultado.Name, $resultado.Id, $resultado.BeforeMB, $resultado.AfterMB, $resultado.FreedMB) "SUCCESS"
    }
    else {
        Write-Log ("No se pudo liberar {0} (PID {1}): {2}" -f $selected.Name, $selected.Id, $resultado.Message) "WARN"
    }
    Update-ListaProcesos
}

function Invoke-FinalizarSeleccionada {
    $selected = Get-SelectedProcess
    if ($null -eq $selected) { return }
    if ($selected.IsProtected) {
        Write-Log ("'{0}' es un proceso del sistema y no se finaliza desde aquí." -f $selected.Name) "ERROR"
        [System.Windows.Forms.MessageBox]::Show(
            "Ese proceso pertenece al sistema, al antivirus o al shell de Windows y no se cierra desde esta aplicación.",
            "Proceso protegido", [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Warning) | Out-Null
        return
    }
    if ([int]$selected.Id -eq $PID) {
        Write-Log "No se puede finalizar el propio optimizador." "ERROR"
        return
    }
    $respuesta = [System.Windows.Forms.MessageBox]::Show(
        ("¿Finalizar '{0}' (PID {1})?`r`n`r`nSe perderán los datos sin guardar de esa aplicación." -f $selected.Name, $selected.Id),
        "Finalizar aplicación", [System.Windows.Forms.MessageBoxButtons]::YesNo, [System.Windows.Forms.MessageBoxIcon]::Warning)
    if ($respuesta -ne [System.Windows.Forms.DialogResult]::Yes) {
        Write-Log "Finalización cancelada por el usuario." "WARN"
        return
    }
    try {
        Stop-Process -Id ([int]$selected.Id) -Force -ErrorAction Stop
        Write-Log ("Aplicación finalizada: {0} (PID {1})." -f $selected.Name, $selected.Id) "SUCCESS"
    }
    catch {
        Write-Log ("No se pudo finalizar {0}: {1}" -f $selected.Name, $_.Exception.Message) "ERROR"
    }
    Update-ListaProcesos
}

function Show-DetalleSeleccionado {
    $selected = Get-SelectedProcess
    if ($null -eq $selected) { return }
    $detalle = New-Object System.Collections.Generic.List[string]
    [void]$detalle.Add("Aplicación: $($selected.Name)")
    [void]$detalle.Add("PID: $($selected.Id)")
    [void]$detalle.Add("Memoria de trabajo: $(Format-Memoria -Megabytes $selected.WorkingSetMB)")
    [void]$detalle.Add("Memoria privada: $(Format-Memoria -Megabytes $selected.PrivateMB)")
    [void]$detalle.Add("CPU (intervalo actual): $($selected.CpuPercent) %")
    [void]$detalle.Add("Subprocesos: $($selected.Threads) | identificadores: $($selected.Handles)")
    [void]$detalle.Add("Responde: $(if ($selected.Responding) { 'si' } else { 'no' })")
    [void]$detalle.Add("Proceso del sistema: $(if ($selected.IsProtected) { 'si' } else { 'no' })")
    if (-not [string]::IsNullOrWhiteSpace($selected.Title)) { [void]$detalle.Add("Ventana: $($selected.Title)") }
    [System.Windows.Forms.MessageBox]::Show(($detalle -join "`r`n"), "Detalle del proceso",
        [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Information) | Out-Null
}

function Show-Recomendaciones {
    $tips = @(Get-Recomendaciones -Items $script:CurrentSnapshot)
    $texto = ($tips -join "`r`n`r`n")
    $respuesta = [System.Windows.Forms.MessageBox]::Show(
        ($texto + "`r`n`r`n¿Abrir la página de aplicaciones de inicio de Windows?"),
        "Recomendaciones de rendimiento",
        [System.Windows.Forms.MessageBoxButtons]::YesNo,
        [System.Windows.Forms.MessageBoxIcon]::Information)
    if ($respuesta -eq [System.Windows.Forms.DialogResult]::Yes) {
        try {
            Start-Process -FilePath "ms-settings:startupapps" -ErrorAction Stop
            Write-Log "Se abrió Configuración > Aplicaciones > Inicio." "INFO"
        }
        catch {
            Write-Log "No se pudo abrir la página de inicio: $($_.Exception.Message)" "WARN"
        }
    }
}

function Save-Informe {
    $dialog = New-Object System.Windows.Forms.SaveFileDialog
    try {
        $dialog.Title = "Guardar informe de memoria"
        $dialog.Filter = "Archivos de texto (*.txt)|*.txt|Todos los archivos (*.*)|*.*"
        $dialog.FileName = "Informe-RAM_$(Get-Date -Format 'yyyyMMdd_HHmmss').txt"
        if ($dialog.ShowDialog() -ne [System.Windows.Forms.DialogResult]::OK) { return }

        $lineas = New-Object System.Collections.Generic.List[string]
        [void]$lineas.Add("==================================================================")
        [void]$lineas.Add(" INFORME DE MEMORIA - OPTIMIZADOR DE RAM v1.0")
        [void]$lineas.Add(" Fecha: $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')")
        [void]$lineas.Add(" Equipo: $env:COMPUTERNAME | Usuario: $env:USERNAME")
        [void]$lineas.Add(" Windows: $([Environment]::OSVersion.VersionString)")
        [void]$lineas.Add("==================================================================")
        [void]$lineas.Add("")
        [void]$lineas.Add("Memoria: $(Format-Memoria -Megabytes $script:RamUsedMB) en uso de $(Format-Memoria -Megabytes $script:RamTotalMB) ($([int]$script:RamPercent) %)")
        [void]$lineas.Add("Disponible: $(Format-Memoria -Megabytes $script:RamFreeMB)")
        [void]$lineas.Add("Compromiso: $(Format-Memoria -Megabytes $script:RamCommitMB) de $(Format-Memoria -Megabytes $script:RamCommitLimitMB)")
        [void]$lineas.Add("Ultima liberacion: $($script:LastTrimSummary)")
        [void]$lineas.Add("")
        [void]$lineas.Add("PROCESOS (orden: $($script:SortMode))")
        $tops = @($script:CurrentSnapshot | Sort-Object -Property WorkingSetMB -Descending)
        foreach ($item in $tops) {
            [void]$lineas.Add(("  {0,-32} PID {1,6}  {2,10}  CPU {3,5} %" -f
                $item.Name, $item.Id, (Format-Memoria -Megabytes $item.WorkingSetMB), $item.CpuPercent))
        }
        [void]$lineas.Add("")
        [void]$lineas.Add("RECOMENDACIONES")
        foreach ($tip in @(Get-Recomendaciones -Items $script:CurrentSnapshot)) { [void]$lineas.Add("  - " + $tip) }

        $utf8Bom = New-Object System.Text.UTF8Encoding($true)
        [System.IO.File]::WriteAllText($dialog.FileName, (($lineas -join "`r`n") + "`r`n"), $utf8Bom)
        Write-Log "Informe guardado en: $($dialog.FileName)" "SUCCESS"
    }
    catch {
        Write-Log "No se pudo guardar el informe: $($_.Exception.Message)" "ERROR"
    }
    finally { $dialog.Dispose() }
}

# ============================================================================
# Construcción de la interfaz (misma estructura que Wi-Fi Lock & VPN Shield v4)
# ============================================================================
$form = New-Object System.Windows.Forms.Form
$form.Text = "Optimizador de RAM v1.0 - Windows 11"
$form.Size = New-Object System.Drawing.Size(1180, 780)
$form.MinimumSize = New-Object System.Drawing.Size(980, 700)
$form.StartPosition = 'CenterScreen'
$form.BackColor = $script:ColorFondo
$form.ForeColor = $script:ColorTexto
$form.Font = New-Object System.Drawing.Font("Segoe UI", 9.5)

$root = New-Object System.Windows.Forms.TableLayoutPanel
$root.Dock = 'Fill'
$root.ColumnCount = 1
$root.RowCount = 5
$root.BackColor = $script:ColorFondo
[void]$root.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 100)))
[void]$root.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Absolute, 64)))
[void]$root.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Absolute, 380)))
[void]$root.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Absolute, 70)))
[void]$root.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Percent, 100)))
[void]$root.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Absolute, 58)))
$form.Controls.Add($root)

# --- Cabecera ---------------------------------------------------------------
$headerPanel = New-Object System.Windows.Forms.Panel
$headerPanel.Dock = 'Fill'
$headerPanel.BackColor = $script:ColorCabecera
$root.Controls.Add($headerPanel, 0, 0)

$accentBar = New-Object System.Windows.Forms.Panel
$accentBar.BackColor = [System.Drawing.Color]::FromArgb(6, 182, 212)
$accentBar.Width = 5
$accentBar.Dock = 'Left'
$headerPanel.Controls.Add($accentBar)

$headerStatus = New-Object System.Windows.Forms.Panel
$headerStatus.Dock = 'Right'
$headerStatus.Width = 300
$headerStatus.BackColor = $script:ColorCabecera
$headerPanel.Controls.Add($headerStatus)

$script:LblPorcentaje = New-UILabel -Text "-- %" -Size 18 -Bold $true -Color $script:ColorVerde
$script:LblPorcentaje.AutoSize = $false
$script:LblPorcentaje.Dock = 'Top'
$script:LblPorcentaje.Height = 34
$script:LblPorcentaje.TextAlign = 'MiddleRight'
$script:LblPorcentaje.Padding = New-Object System.Windows.Forms.Padding(0, 0, 14, 0)
$headerStatus.Controls.Add($script:LblPorcentaje)

$script:BarraCabecera = New-Object System.Windows.Forms.Panel
$script:BarraCabecera.Dock = 'Bottom'
$script:BarraCabecera.Height = 12
$script:BarraCabecera.Margin = New-Object System.Windows.Forms.Padding(0)
$script:BarraCabecera.Add_Paint({
    param($sender, $e)
    $res = Get-UiResources
    $bounds = $sender.ClientRectangle
    $e.Graphics.FillRectangle($res.BrushPista, 14, 3, [math]::Max(10, $bounds.Width - 28), 6)
    $ancho = [int](([math]::Max(10, $bounds.Width - 28)) * ($script:RamPercent / 100.0))
    if ($ancho -gt 0) {
        $color = if ($script:RamPercent -ge 85) { $res.BrushRojo } elseif ($script:RamPercent -ge 70) { $res.BrushAmbar } else { $res.BrushVerde }
        $e.Graphics.FillRectangle($color, 14, 3, $ancho, 6)
    }
})
$headerStatus.Controls.Add($script:BarraCabecera)

$lblTitle = New-UILabel -Text "OPTIMIZADOR DE RAM v1.0" -Size 14 -Bold $true -Color $script:ColorCian
$lblTitle.Location = New-Object System.Drawing.Point(20, 10)
$headerPanel.Controls.Add($lblTitle)

$lblSub = New-UILabel -Text "Procesos, memoria real y liberación segura del working set" -Size 8.5 -Color $script:ColorTenue
$lblSub.Location = New-Object System.Drawing.Point(22, 42)
$headerPanel.Controls.Add($lblSub)

# --- Cuerpo: lista de procesos + tarjetas de estado -------------------------
$main = New-Object System.Windows.Forms.TableLayoutPanel
$main.Dock = 'Fill'
$main.ColumnCount = 2
$main.RowCount = 1
$main.Padding = New-Object System.Windows.Forms.Padding(8)
[void]$main.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Percent, 100)))
[void]$main.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 58)))
[void]$main.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 42)))
$root.Controls.Add($main, 0, 1)

$listaCard = New-Object System.Windows.Forms.TableLayoutPanel
$listaCard.Dock = 'Fill'
$listaCard.ColumnCount = 1
$listaCard.RowCount = 3
$listaCard.BackColor = $script:ColorTarjeta
$listaCard.Margin = New-Object System.Windows.Forms.Padding(0, 0, 6, 0)
[void]$listaCard.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 100)))
[void]$listaCard.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Absolute, 26)))
[void]$listaCard.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Percent, 100)))
[void]$listaCard.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Absolute, 26)))
$main.Controls.Add($listaCard, 0, 0)

$lblListaHeader = New-UILabel -Text "APLICACIONES Y PROCESOS (memoria de trabajo)" -Size 8.5 -Bold $true -Color $script:ColorTenue
$lblListaHeader.Dock = 'Fill'
$lblListaHeader.TextAlign = 'MiddleLeft'
$lblListaHeader.Padding = New-Object System.Windows.Forms.Padding(8, 0, 0, 0)
$listaCard.Controls.Add($lblListaHeader, 0, 0)

$script:LstApps = New-Object System.Windows.Forms.ListBox
$script:LstApps.Dock = 'Fill'
$script:LstApps.Margin = New-Object System.Windows.Forms.Padding(6, 0, 6, 0)
$script:LstApps.BackColor = $script:ColorFondo
$script:LstApps.ForeColor = $script:ColorTexto
$script:LstApps.BorderStyle = [System.Windows.Forms.BorderStyle]::FixedSingle
$script:LstApps.DrawMode = [System.Windows.Forms.DrawMode]::OwnerDrawFixed
$script:LstApps.ItemHeight = 40
$script:LstApps.IntegralHeight = $false
$listaCard.Controls.Add($script:LstApps, 0, 1)

$script:LblResumen = New-UILabel -Text "Iniciando..." -Size 8 -Color $script:ColorTenue
$script:LblResumen.Dock = 'Fill'
$script:LblResumen.TextAlign = 'MiddleLeft'
$script:LblResumen.Padding = New-Object System.Windows.Forms.Padding(8, 0, 0, 0)
$listaCard.Controls.Add($script:LblResumen, 0, 2)

$script:LstApps.Add_DrawItem({
    param($sender, $e)
    if ($e.Index -lt 0) { return }
    try {
        $item = $sender.Items[$e.Index]
        $res = Get-UiResources
        $seleccionado = (($e.State -band [System.Windows.Forms.DrawItemState]::Selected) -ne 0)
        $fondo = if ($seleccionado) { $res.BrushSeleccion } else { $res.BrushFondo }
        $e.Graphics.FillRectangle($fondo, $e.Bounds)

        $anchoTotal = $e.Bounds.Width
        $barraAncho = [math]::Max(70, [int]($anchoTotal * 0.20))
        $barraX = $e.Bounds.Right - $barraAncho - 96
        $textoDerecha = $e.Bounds.Right - 12

        $nombre = [string]$item.Name
        if ($item.IsProtected) { $nombre = "[S] " + $nombre }
        if ($nombre.Length -gt 40) { $nombre = $nombre.Substring(0, 37) + "..." }
        $e.Graphics.DrawString($nombre, $res.FontNombre, $res.BrushTexto, ($e.Bounds.X + 12), ($e.Bounds.Y + 4))
        $e.Graphics.DrawString([string]$item.MetaText, $res.FontMeta, $res.BrushTenue, ($e.Bounds.X + 12), ($e.Bounds.Y + 22))

        $barraY = $e.Bounds.Y + 15
        $e.Graphics.FillRectangle($res.BrushPista, $barraX, $barraY, $barraAncho, 10)
        $maximo = if ($script:MaxWorkingSet -gt 0) { $script:MaxWorkingSet } else { 1.0 }
        $relleno = [int](($barraAncho * [double]$item.WorkingSetMB) / $maximo)
        if ($relleno -gt $barraAncho) { $relleno = $barraAncho }
        if ($relleno -gt 0) {
            $brush = if ($item.Level -eq "crit") { $res.BrushRojo } elseif ($item.Level -eq "warn") { $res.BrushAmbar } else { $res.BrushVerde }
            $e.Graphics.FillRectangle($brush, $barraX, $barraY, $relleno, 10)
        }

        $valor = [string]$item.MemText
        $anchoValor = [int]$e.Graphics.MeasureString($valor, $res.FontValor).Width
        $e.Graphics.DrawString($valor, $res.FontValor, $res.BrushTexto, ($textoDerecha - $anchoValor), ($e.Bounds.Y + 12))
    }
    catch { }
})

$script:LstApps.Add_SelectedIndexChanged({
    if ($null -eq $script:LstApps.SelectedItem) { return }
    $seleccion = $script:LstApps.SelectedItem
    $script:LblResumen.Text = ("Seleccionado: {0} (PID {1}) · {2} · usa 'Liberar seleccionada' o 'Finalizar'" -f
        $seleccion.Name, $seleccion.Id, (Format-Memoria -Megabytes $seleccion.WorkingSetMB))
})

$panelDerecho = New-Object System.Windows.Forms.TableLayoutPanel
$panelDerecho.Dock = 'Fill'
$panelDerecho.ColumnCount = 1
$panelDerecho.RowCount = 2
$panelDerecho.Margin = New-Object System.Windows.Forms.Padding(0)
[void]$panelDerecho.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 100)))
[void]$panelDerecho.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Absolute, 180)))
[void]$panelDerecho.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Percent, 100)))
$main.Controls.Add($panelDerecho, 1, 0)

$cardMemoria = New-Object System.Windows.Forms.TableLayoutPanel
$cardMemoria.Dock = 'Fill'
$cardMemoria.ColumnCount = 2
$cardMemoria.RowCount = 6
$cardMemoria.BackColor = $script:ColorTarjeta
$cardMemoria.Margin = New-Object System.Windows.Forms.Padding(0, 0, 0, 6)
[void]$cardMemoria.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 50)))
[void]$cardMemoria.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 50)))
for ($i = 0; $i -lt 6; $i++) { [void]$cardMemoria.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Absolute, 28))) }
$panelDerecho.Controls.Add($cardMemoria, 0, 0)

$lblMemHeader = New-TarjetaEtiqueta -Text "MEMORIA DEL SISTEMA" -Color $script:ColorTenue -Bold $true -Size 8.5
$cardMemoria.Controls.Add($lblMemHeader, 0, 0)
$cardMemoria.SetColumnSpan($lblMemHeader, 2)

$lblTituloTotal = New-TarjetaEtiqueta -Text "Total" -Color $script:ColorTenue
$cardMemoria.Controls.Add($lblTituloTotal, 0, 1)
$script:LblTotal = New-TarjetaEtiqueta -Text "--" -Color $script:ColorTexto -Bold $true -Size 9.5
$script:LblTotal.TextAlign = 'MiddleRight'
$cardMemoria.Controls.Add($script:LblTotal, 1, 1)

$lblTituloUso = New-TarjetaEtiqueta -Text "En uso" -Color $script:ColorTenue
$cardMemoria.Controls.Add($lblTituloUso, 0, 2)
$script:LblUso = New-TarjetaEtiqueta -Text "--" -Color $script:ColorTexto -Bold $true -Size 9.5
$script:LblUso.TextAlign = 'MiddleRight'
$cardMemoria.Controls.Add($script:LblUso, 1, 2)

$lblTituloLibre = New-TarjetaEtiqueta -Text "Disponible" -Color $script:ColorTenue
$cardMemoria.Controls.Add($lblTituloLibre, 0, 3)
$script:LblLibre = New-TarjetaEtiqueta -Text "--" -Color $script:ColorVerde -Bold $true -Size 9.5
$script:LblLibre.TextAlign = 'MiddleRight'
$cardMemoria.Controls.Add($script:LblLibre, 1, 3)

$lblTituloCompromiso = New-TarjetaEtiqueta -Text "Compromiso" -Color $script:ColorTenue
$cardMemoria.Controls.Add($lblTituloCompromiso, 0, 4)
$script:LblCompromiso = New-TarjetaEtiqueta -Text "--" -Color $script:ColorTexto -Bold $true -Size 9
$script:LblCompromiso.TextAlign = 'MiddleRight'
$cardMemoria.Controls.Add($script:LblCompromiso, 1, 4)

$script:PanelMemoria = New-Object System.Windows.Forms.Panel
$script:PanelMemoria.Dock = 'Fill'
$script:PanelMemoria.Margin = New-Object System.Windows.Forms.Padding(10, 2, 10, 8)
$script:PanelMemoria.BackColor = $script:ColorTarjeta
$script:PanelMemoria.Add_Paint({
    param($sender, $e)
    $res = Get-UiResources
    $bounds = $sender.ClientRectangle
    $alto = 12
    $y = [int](($bounds.Height - $alto) / 2)
    $ancho = [math]::Max(10, $bounds.Width)
    $e.Graphics.FillRectangle($res.BrushPista, 0, $y, $ancho, $alto)
    $relleno = [int]($ancho * ($script:RamPercent / 100.0))
    if ($relleno -gt 0) {
        $color = if ($script:RamPercent -ge 85) { $res.BrushRojo } elseif ($script:RamPercent -ge 70) { $res.BrushAmbar } else { $res.BrushVerde }
        $e.Graphics.FillRectangle($color, 0, $y, $relleno, $alto)
    }
})
$cardMemoria.Controls.Add($script:PanelMemoria, 0, 5)
$cardMemoria.SetColumnSpan($script:PanelMemoria, 2)

$cardInferior = New-Object System.Windows.Forms.TableLayoutPanel
$cardInferior.Dock = 'Fill'
$cardInferior.ColumnCount = 1
$cardInferior.RowCount = 4
$cardInferior.BackColor = $script:ColorTarjeta
$cardInferior.Margin = New-Object System.Windows.Forms.Padding(0)
[void]$cardInferior.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 100)))
[void]$cardInferior.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Absolute, 26)))
[void]$cardInferior.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Absolute, 92)))
[void]$cardInferior.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Absolute, 26)))
[void]$cardInferior.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Percent, 100)))
$panelDerecho.Controls.Add($cardInferior, 0, 1)

$lblTopHeader = New-TarjetaEtiqueta -Text "MAYOR CONSUMO" -Color $script:ColorTenue -Bold $true
$cardInferior.Controls.Add($lblTopHeader, 0, 0)

$script:LblTop = New-UILabel -Text "Sin datos" -Size 8.5 -Color $script:ColorTexto
$script:LblTop.Dock = 'Fill'
$script:LblTop.AutoSize = $false
$script:LblTop.TextAlign = 'TopLeft'
$script:LblTop.Padding = New-Object System.Windows.Forms.Padding(10, 2, 0, 0)
$cardInferior.Controls.Add($script:LblTop, 0, 1)

$lblTipsHeader = New-TarjetaEtiqueta -Text "RECOMENDACIONES DE RENDIMIENTO" -Color $script:ColorTenue -Bold $true
$cardInferior.Controls.Add($lblTipsHeader, 0, 2)

$script:LstTips = New-Object System.Windows.Forms.ListBox
$script:LstTips.Dock = 'Fill'
$script:LstTips.Margin = New-Object System.Windows.Forms.Padding(6, 0, 6, 6)
$script:LstTips.BackColor = $script:ColorFondo
$script:LstTips.ForeColor = $script:ColorTenue
$script:LstTips.BorderStyle = [System.Windows.Forms.BorderStyle]::FixedSingle
$script:LstTips.Font = New-Object System.Drawing.Font("Segoe UI", 8.5)
$cardInferior.Controls.Add($script:LstTips, 0, 3)

# --- Barra de acciones ------------------------------------------------------
# Dos filas fijas (acciones y opciones) en lugar de un FlowLayoutPanel único con
# 11 controles: así nada se recorta cuando la ventana está en su ancho mínimo.
$toolBar = New-Object System.Windows.Forms.TableLayoutPanel
$toolBar.Dock = 'Fill'
$toolBar.ColumnCount = 1
$toolBar.RowCount = 2
$toolBar.BackColor = $script:ColorTarjeta
$toolBar.Padding = New-Object System.Windows.Forms.Padding(6, 5, 6, 2)
[void]$toolBar.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 100)))
[void]$toolBar.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Absolute, 30)))
[void]$toolBar.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Absolute, 30)))
$root.Controls.Add($toolBar, 0, 2)

$barraAcciones = New-Object System.Windows.Forms.FlowLayoutPanel
$barraAcciones.Dock = 'Fill'
$barraAcciones.WrapContents = $false
$barraAcciones.AutoScroll = $false
$barraAcciones.BackColor = $script:ColorTarjeta
$barraAcciones.Margin = New-Object System.Windows.Forms.Padding(0)
$toolBar.Controls.Add($barraAcciones, 0, 0)

$barraOpciones = New-Object System.Windows.Forms.FlowLayoutPanel
$barraOpciones.Dock = 'Fill'
$barraOpciones.WrapContents = $false
$barraOpciones.AutoScroll = $false
$barraOpciones.BackColor = $script:ColorTarjeta
$barraOpciones.Margin = New-Object System.Windows.Forms.Padding(0)
$toolBar.Controls.Add($barraOpciones, 0, 1)

$script:BtnRefresh = New-UIButton -Text "$($script:IcoRefresh) Refrescar" -BackColor ([System.Drawing.Color]::FromArgb(2, 132, 199)) -ForeColor $script:ColorTexto -Height 26 -FontSize 8 -Width 100
$barraAcciones.Controls.Add($script:BtnRefresh)

$script:BtnTrimAll = New-UIButton -Text "$($script:IcoOk) Liberar RAM" -BackColor ([System.Drawing.Color]::FromArgb(16, 185, 129)) -ForeColor $script:ColorTexto -Height 26 -FontSize 8 -Width 118
$barraAcciones.Controls.Add($script:BtnTrimAll)

$script:BtnTrimSel = New-UIButton -Text "$($script:IcoGear) Liberar seleccionada" -BackColor ([System.Drawing.Color]::FromArgb(71, 85, 105)) -ForeColor $script:ColorTexto -Height 26 -FontSize 8 -Width 152
$barraAcciones.Controls.Add($script:BtnTrimSel)

$script:BtnKill = New-UIButton -Text "$($script:IcoX) Finalizar app" -BackColor ([System.Drawing.Color]::FromArgb(153, 27, 27)) -ForeColor $script:ColorTexto -Height 26 -FontSize 8 -Width 118
$barraAcciones.Controls.Add($script:BtnKill)

$script:BtnDetail = New-UIButton -Text "$($script:IcoInfo) Detalle" -BackColor ([System.Drawing.Color]::FromArgb(30, 41, 59)) -ForeColor $script:ColorTexto -Height 26 -FontSize 8 -Width 88
$barraAcciones.Controls.Add($script:BtnDetail)

$script:BtnTips = New-UIButton -Text "$($script:IcoGear) Recomendaciones" -BackColor ([System.Drawing.Color]::FromArgb(8, 145, 178)) -ForeColor $script:ColorTexto -Height 26 -FontSize 8 -Width 142
$barraAcciones.Controls.Add($script:BtnTips)

$script:BtnReport = New-UIButton -Text "$($script:IcoSave) Guardar informe" -BackColor ([System.Drawing.Color]::FromArgb(51, 65, 85)) -ForeColor $script:ColorTexto -Height 26 -FontSize 8 -Width 132
$barraAcciones.Controls.Add($script:BtnReport)

$script:CmbOrden = New-Object System.Windows.Forms.ComboBox
$script:CmbOrden.DropDownStyle = [System.Windows.Forms.ComboBoxStyle]::DropDownList
$script:CmbOrden.FlatStyle = [System.Windows.Forms.FlatStyle]::Flat
$script:CmbOrden.BackColor = $script:ColorFondo
$script:CmbOrden.ForeColor = $script:ColorTexto
$script:CmbOrden.Font = New-Object System.Drawing.Font("Segoe UI", 8, [System.Drawing.FontStyle]::Bold)
$script:CmbOrden.Width = 120
$script:CmbOrden.Margin = New-Object System.Windows.Forms.Padding(4, 2, 2, 2)
[void]$script:CmbOrden.Items.Add("Memoria")
[void]$script:CmbOrden.Items.Add("CPU")
[void]$script:CmbOrden.Items.Add("Nombre")
[void]$script:CmbOrden.Items.Add("PID")
$script:CmbOrden.SelectedIndex = 0
$barraOpciones.Controls.Add($script:CmbOrden)

$script:ChkOcultarSistema = New-Object System.Windows.Forms.CheckBox
$script:ChkOcultarSistema.Text = "Ocultar procesos del sistema"
$script:ChkOcultarSistema.Checked = [bool]$OcultarSistema
$script:ChkOcultarSistema.AutoSize = $true
$script:ChkOcultarSistema.ForeColor = [System.Drawing.Color]::FromArgb(156, 163, 175)
$script:ChkOcultarSistema.Margin = New-Object System.Windows.Forms.Padding(10, 6, 2, 2)
$barraOpciones.Controls.Add($script:ChkOcultarSistema)

$script:ChkAuto = New-Object System.Windows.Forms.CheckBox
$script:ChkAuto.Text = "Actualizar automáticamente"
$script:ChkAuto.Checked = $true
$script:ChkAuto.AutoSize = $true
$script:ChkAuto.ForeColor = [System.Drawing.Color]::FromArgb(156, 163, 175)
$script:ChkAuto.Margin = New-Object System.Windows.Forms.Padding(10, 6, 2, 2)
$barraOpciones.Controls.Add($script:ChkAuto)

$script:ChkAutoScroll = New-Object System.Windows.Forms.CheckBox
$script:ChkAutoScroll.Text = "Auto-scroll del registro"
$script:ChkAutoScroll.Checked = $true
$script:ChkAutoScroll.AutoSize = $true
$script:ChkAutoScroll.ForeColor = [System.Drawing.Color]::FromArgb(156, 163, 175)
$script:ChkAutoScroll.Margin = New-Object System.Windows.Forms.Padding(10, 6, 2, 2)
$barraOpciones.Controls.Add($script:ChkAutoScroll)

# --- Registro --------------------------------------------------------------
$logContainer = New-Object System.Windows.Forms.Panel
$logContainer.Dock = 'Fill'
$logContainer.BackColor = [System.Drawing.Color]::FromArgb(7, 11, 18)
$logContainer.Padding = New-Object System.Windows.Forms.Padding(10, 4, 10, 6)
$root.Controls.Add($logContainer, 0, 3)

$script:LogBox = New-Object System.Windows.Forms.RichTextBox
$script:LogBox.Dock = 'Fill'
$script:LogBox.BackColor = [System.Drawing.Color]::FromArgb(7, 11, 18)
$script:LogBox.ForeColor = [System.Drawing.Color]::FromArgb(209, 213, 219)
$script:LogBox.Font = New-Object System.Drawing.Font("Consolas", 8.5)
$script:LogBox.ReadOnly = $true
$script:LogBox.BorderStyle = [System.Windows.Forms.BorderStyle]::FixedSingle
$script:LogBox.WordWrap = $true
$script:LogBox.DetectUrls = $false
$logContainer.Controls.Add($script:LogBox)

# --- Pie --------------------------------------------------------------------
$footerPanel = New-Object System.Windows.Forms.Panel
$footerPanel.Dock = 'Fill'
$footerPanel.BackColor = $script:ColorCabecera
$root.Controls.Add($footerPanel, 0, 4)

$script:LblEstado = New-UILabel -Text "$($script:IcoDot) INICIANDO" -Size 9 -Bold $true -Color $script:ColorTenue
$script:LblEstado.Location = New-Object System.Drawing.Point(14, 8)
$footerPanel.Controls.Add($script:LblEstado)

$lblAyuda = New-UILabel -Text "Liberar memoria no cierra programas: devuelve páginas inactivas al sistema." -Size 8.5 -Color ([System.Drawing.Color]::FromArgb(100, 116, 139))
$lblAyuda.Location = New-Object System.Drawing.Point(14, 32)
$footerPanel.Controls.Add($lblAyuda)

$script:LblMemoriaApp = New-UILabel -Text "RAM app: --" -Size 8 -Color $script:ColorTenue
$script:LblMemoriaApp.AutoSize = $false
$script:LblMemoriaApp.Dock = 'Right'
$script:LblMemoriaApp.Width = 340
$script:LblMemoriaApp.TextAlign = 'MiddleRight'
$script:LblMemoriaApp.Padding = New-Object System.Windows.Forms.Padding(0, 0, 14, 0)
$footerPanel.Controls.Add($script:LblMemoriaApp)

# ============================================================================
# Eventos
# ============================================================================
$script:BtnRefresh.Add_Click({ Update-ResumenMemoria; Update-ListaProcesos })
$script:BtnTrimAll.Add_Click({ Invoke-LiberarGlobal })
$script:BtnTrimSel.Add_Click({ Invoke-LiberarSeleccionada })
$script:BtnKill.Add_Click({ Invoke-FinalizarSeleccionada })
$script:BtnDetail.Add_Click({ Show-DetalleSeleccionado })
$script:BtnTips.Add_Click({ Show-Recomendaciones })
$script:BtnReport.Add_Click({ Save-Informe })

$script:CmbOrden.Add_SelectedIndexChanged({
    $script:SortMode = [string]$script:CmbOrden.SelectedItem
    Write-Log "Orden de la lista: $($script:SortMode)." "INFO"
    Update-ListaProcesos
})

$script:ChkOcultarSistema.Add_CheckedChanged({
    Write-Log ("Procesos del sistema: {0}" -f $(if ($script:ChkOcultarSistema.Checked) { "ocultos" } else { "visibles" })) "INFO"
    Update-ListaProcesos
})

$script:ChkAuto.Add_CheckedChanged({
    if ($script:ChkAuto.Checked) {
        $script:UiTimer.Start()
        Write-Log "Actualización automática activada." "INFO"
    }
    else {
        $script:UiTimer.Stop()
        Write-Log "Actualización automática en pausa." "WARN"
    }
})

$form.Add_FormClosing({
    $script:FormClosing = $true
    if ($null -ne $script:UiTimer) { $script:UiTimer.Stop(); $script:UiTimer.Dispose() }
    if ($null -ne $script:MemoryTimer) { $script:MemoryTimer.Stop(); $script:MemoryTimer.Dispose() }
    Clear-UiResources
})

$form.Add_Shown({
    Write-Log "=== OPTIMIZADOR DE RAM v1.0 INICIADO ===" "CYAN"
    if ($script:ModoAislado) {
        Write-Log "Proceso propio (PID $PID): la interfaz está aislada de otras apps de la consola." "INFO"
    }
    else {
        Write-Log "Ejecución en el proceso de PowerShell (-SinAislar): si otra app WinForms dejó temporizadores vivos, pueden aparecer errores ajenos." "WARN"
    }
    Write-Log "Leyendo memoria del sistema y procesos. Umbral de liberación: $UmbralMB MB." "INFO"
    if (-not (Initialize-NativeApi)) {
        Write-Log "La API nativa no está disponible; el programa funcionará en modo solo lectura." "ERROR"
    }
    $esAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
        [Security.Principal.WindowsBuiltInRole]::Administrator)
    if ($esAdmin) { Write-Log "Ejecutando como administrador: se pueden ajustar más procesos." "INFO" }
    else { Write-Log "Sin elevación: algunos procesos de otros usuarios no se pueden liberar. Abre PowerShell como administrador para cubrirlos." "WARN" }
    Update-ResumenMemoria
    Update-ListaProcesos
    $script:LblEstado.Text = "$($script:IcoOk) LISTO"
    $script:LblEstado.ForeColor = $script:ColorVerde
})

$script:UiTimer = New-Object System.Windows.Forms.Timer
$intervalo = $IntervaloActualizacionSegundos * 1000
if ($intervalo -lt 1000) { $intervalo = 1000 }
$script:UiTimer.Interval = $intervalo
$script:UiTimer.Add_Tick({
    if ($script:FormClosing) { return }
    try {
        Update-ResumenMemoria
        Update-ListaProcesos
    }
    catch { Write-Log "Error al actualizar: $($_.Exception.Message)" "ERROR" }
})
$script:UiTimer.Start()

$script:MemoryTimer = New-Object System.Windows.Forms.Timer
$script:MemoryTimer.Interval = 20000
$script:MemoryTimer.Add_Tick({
    try {
        Update-RendimientoPropio
        Invoke-AutoTrimPropio
    }
    catch { }
})
$script:MemoryTimer.Start()

# Cualquier excepción no controlada del bucle de mensajes (propia o heredada de
# otra app WinForms de la misma sesión) se registra y la ventana sigue viva.
$script:ThreadExceptionHandler = [System.Threading.ThreadExceptionEventHandler]{
    param([object]$sender, [System.Threading.ThreadExceptionEventArgs]$eventArgs)
    try { Write-Log "Excepción no controlada en la interfaz: $($eventArgs.Exception.Message)" "ERROR" } catch { }
}
[System.Windows.Forms.Application]::add_ThreadException($script:ThreadExceptionHandler)

Update-RendimientoPropio
[System.Windows.Forms.Application]::Run($form)
