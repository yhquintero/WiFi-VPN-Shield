<#
.SYNOPSIS
    Diagnóstico y liberación controlada de memoria RAM en Windows 11.

.DESCRIPTION
    Informa del estado real de la memoria (total, disponible, uso, compromiso),
    lista los procesos que más consumen y detecta los casos típicos que explican
    un consumo alto: navegadores con muchas pestañas, fondos de pantalla
    animados, clientes Electron y procesos de tareas de PowerShell.

    Por defecto NO modifica nada: solo lee y muestra el informe.
    Con -Aplicar pide confirmación y libera el working set (memoria de trabajo)
    de los procesos de usuario que superen -UmbralMB, excluyendo procesos del
    sistema, antivirus y servicios críticos. EmptyWorkingSet no cierra programas
    ni pierde datos: devuelve páginas inactivas al sistema y el proceso las
    vuelve a cargar cuando las necesita.

    El script no termina procesos, no toca servicios, no cambia la configuración
    de arranque y no requiere permisos de administrador.

.PARAMETER Aplicar
    Libera el working set de los procesos de usuario por encima de -UmbralMB
    tras pedir confirmación explícita.

.PARAMETER UmbralMB
    Consumo mínimo de working set para que un proceso sea candidato. Por defecto 250.

.PARAMETER Top
    Número de procesos que se muestran en el informe. Por defecto 15.

.PARAMETER IncluirInicio
    Añade el inventario de programas de inicio del usuario y del sistema.

.PARAMETER ExportarCsv
    Ruta opcional donde guardar el listado de procesos en CSV.

.EXAMPLE
    .\Optimizar-RAM.ps1

.EXAMPLE
    .\Optimizar-RAM.ps1 -IncluirInicio -ExportarCsv "$env:TEMP\ram.csv"

.EXAMPLE
    .\Optimizar-RAM.ps1 -Aplicar -UmbralMB 400
#>

#Requires -Version 5.1

[CmdletBinding()]
param(
    [switch]$Aplicar,
    [int]$UmbralMB = 250,
    [int]$Top = 15,
    [switch]$IncluirInicio,
    [string]$ExportarCsv = ""
)

Set-StrictMode -Version 1.0
$ErrorActionPreference = "Stop"

$bytesPerMB = 1048576.0

# Procesos que nunca se tocan: sistema, subsistema de seguridad, antivirus,
# gestor de ventanas y el propio shell. Liberar su working set no aporta nada
# y puede provocar tirones en la interfaz.
$protectedNames = @(
    'System', 'Idle', 'Registry', 'Memory Compression', 'Secure System',
    'smss', 'csrss', 'wininit', 'winlogon', 'services', 'lsass', 'svchost',
    'fontdrvhost', 'dwm', 'LogonUI', 'MsMpEng', 'MpDefenderCoreService',
    'SecurityHealthService', 'SgrmBroker', 'audiodg', 'SystemSettings',
    'WUDFHost', 'TrustedInstaller', 'conhost', 'WmiPrvSE'
)

function Write-Section {
    param([string]$Title)
    Write-Host ""
    Write-Host ("=" * 78) -ForegroundColor DarkGray
    Write-Host $Title -ForegroundColor Cyan
    Write-Host ("=" * 78) -ForegroundColor DarkGray
}

function Get-SystemMemoryInfo {
    $info = [pscustomobject]@{
        TotalMB = 0.0; FreeMB = 0.0; UsedMB = 0.0; UsedPercent = 0.0
        CommitTotalMB = 0.0; CommitLimitMB = 0.0; Available = $false
    }
    try {
        $os = Get-CimInstance -ClassName Win32_OperatingSystem -ErrorAction Stop
        $info.TotalMB = [math]::Round([double]$os.TotalVisibleMemorySize / 1024.0, 0)
        $info.FreeMB = [math]::Round([double]$os.FreePhysicalMemory / 1024.0, 0)
        $info.UsedMB = [math]::Round(($info.TotalMB - $info.FreeMB), 0)
        if ($info.TotalMB -gt 0) { $info.UsedPercent = [math]::Round(($info.UsedMB / $info.TotalMB) * 100.0, 1) }
        $info.CommitLimitMB = [math]::Round([double]$os.TotalVirtualMemorySize / 1024.0, 0)
        $info.CommitTotalMB = [math]::Round(([double]$os.TotalVirtualMemorySize - [double]$os.FreeVirtualMemory) / 1024.0, 0)
        $info.Available = $true
    }
    catch { }
    return $info
}

function Get-TopProcesses {
    param([int]$Count = 15)
    $list = New-Object System.Collections.Generic.List[object]
    foreach ($process in @(Get-Process -ErrorAction SilentlyContinue)) {
        if ($null -eq $process) { continue }
        $name = ""
        $description = ""
        try { $name = [string]$process.ProcessName } catch { continue }
        try { $description = [string]$process.Description } catch { $description = "" }
        $workingSet = 0.0
        $privateBytes = 0.0
        $threads = 0
        $handles = 0
        # Las propiedades de procesos protegidos pueden lanzar excepción: se leen
        # con valor por defecto para que un proceso del sistema no corte el informe.
        try { $workingSet = [double]$process.WorkingSet64 } catch { $workingSet = 0.0 }
        try { $privateBytes = [double]$process.PrivateMemorySize64 } catch { $privateBytes = 0.0 }
        try { $threads = [int]$process.Threads.Count } catch { $threads = 0 }
        try { $handles = [int]$process.HandleCount } catch { $handles = 0 }
        [void]$list.Add([pscustomobject]@{
            Id = [int]$process.Id
            Name = $name
            Description = $description
            WorkingSetMB = [math]::Round($workingSet / $bytesPerMB, 1)
            PrivateMB = [math]::Round($privateBytes / $bytesPerMB, 1)
            Threads = $threads
            Handles = $handles
            IsProtected = ($protectedNames -contains $name)
        })
    }
    return @($list | Sort-Object -Property WorkingSetMB -Descending | Select-Object -First $Count)
}

function Get-StartupSummary {
    $items = New-Object System.Collections.Generic.List[object]
    try {
        foreach ($item in @(Get-CimInstance -ClassName Win32_StartupCommand -ErrorAction Stop)) {
            [void]$items.Add([pscustomobject]@{
                Name = [string]$item.Name
                Command = [string]$item.Command
                Location = [string]$item.Location
                User = [string]$item.User
            })
        }
    }
    catch { }
    return $items.ToArray()
}

function Initialize-EmptyWorkingSetApi {
    if ($script:EmptyWorkingSetReady -ne 0) { return ($script:EmptyWorkingSetReady -eq 1) }
    try {
        Add-Type -ErrorAction Stop -Namespace 'WiFiVpnShieldTools' -Name 'MemoryApi' -MemberDefinition @'
[System.Runtime.InteropServices.DllImport("psapi.dll", SetLastError = true)]
public static extern bool EmptyWorkingSet(System.IntPtr hProcess);
'@
        $script:EmptyWorkingSetReady = 1
    }
    catch {
        if ([string]$_.Exception.Message -match 'already exists|ya existe') { $script:EmptyWorkingSetReady = 1 }
        else { $script:EmptyWorkingSetReady = -1 }
    }
    return ($script:EmptyWorkingSetReady -eq 1)
}

$script:EmptyWorkingSetReady = 0

Write-Host "Wi-Fi VPN Shield - Optimización de RAM" -ForegroundColor White
Write-Host "Equipo: $env:COMPUTERNAME | Usuario: $env:USERNAME | Fecha: $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')" -ForegroundColor DarkGray

# ----------------------------------------------------------------------------
# 1. Estado general de la memoria
# ----------------------------------------------------------------------------
Write-Section "1. ESTADO DE LA MEMORIA"
$memory = Get-SystemMemoryInfo
if ($memory.Available) {
    Write-Host ("RAM total:       {0} MB" -f $memory.TotalMB)
    Write-Host ("RAM en uso:      {0} MB ({1} %)" -f $memory.UsedMB, $memory.UsedPercent)
    Write-Host ("RAM disponible:  {0} MB" -f $memory.FreeMB)
    Write-Host ("Compromiso:      {0} MB de {1} MB (memoria física + archivo de paginación)" -f $memory.CommitTotalMB, $memory.CommitLimitMB)
    if ($memory.UsedPercent -ge 85) {
        Write-Host "Aviso: el equipo está por encima del 85 % de RAM. Windows empezara a paginar en disco." -ForegroundColor Yellow
    }
    elseif ($memory.UsedPercent -ge 70) {
        Write-Host "Nota: uso alto pero normal en Windows 11 con navegador y varias aplicaciones abiertas." -ForegroundColor DarkYellow
    }
}
else {
    Write-Host "No se pudo leer Win32_OperatingSystem; se omite el resumen del sistema." -ForegroundColor Yellow
}

# ----------------------------------------------------------------------------
# 2. Procesos que mas consumen
# ----------------------------------------------------------------------------
Write-Section "2. PROCESOS CON MAS MEMORIA (top $Top)"
$processes = Get-TopProcesses -Count $Top
$table = $processes | Select-Object `
    @{ Name = 'PID'; Expression = { $_.Id } },
    @{ Name = 'Proceso'; Expression = { $_.Name } },
    @{ Name = 'WorkingSetMB'; Expression = { $_.WorkingSetMB } },
    @{ Name = 'PrivadaMB'; Expression = { $_.PrivateMB } },
    @{ Name = 'Hilos'; Expression = { $_.Threads } },
    @{ Name = 'Sistema'; Expression = { if ($_.IsProtected) { 'si' } else { '' } } }
$table | Format-Table -AutoSize | Out-Host

$totalListed = 0.0
foreach ($process in $processes) { $totalListed += $process.WorkingSetMB }
Write-Host ("Suma de los procesos mostrados: {0} MB" -f [math]::Round($totalListed, 1)) -ForegroundColor DarkGray

if (-not [string]::IsNullOrWhiteSpace($ExportarCsv)) {
    try {
        $processes | Export-Csv -Path $ExportarCsv -NoTypeInformation -Encoding UTF8
        Write-Host "Listado exportado en: $ExportarCsv" -ForegroundColor Green
    }
    catch { Write-Host "No se pudo exportar el CSV: $($_.Exception.Message)" -ForegroundColor Yellow }
}

# ----------------------------------------------------------------------------
# 3. Detección de patrones que explican el consumo
# ----------------------------------------------------------------------------
Write-Section "3. PATRONES DETECTADOS"
$findings = New-Object System.Collections.Generic.List[string]
$allProcesses = @(Get-Process -ErrorAction SilentlyContinue)

$browserGroups = @(
    @{ Match = 'msedge'; Label = 'Microsoft Edge' },
    @{ Match = 'chrome'; Label = 'Google Chrome' },
    @{ Match = 'firefox'; Label = 'Mozilla Firefox' },
    @{ Match = 'brave'; Label = 'Brave' }
)
foreach ($group in $browserGroups) {
    $matches = @($allProcesses | Where-Object { $_.ProcessName -eq $group.Match })
    if ($matches.Count -eq 0) { continue }
    $browserMB = 0.0
    foreach ($process in $matches) { $browserMB += ($process.WorkingSet64 / $bytesPerMB) }
    [void]$findings.Add(("{0}: {1} procesos, {2} MB. Revisa las pestañas abiertas y activa la suspensión de pestañas inactivas." -f
        $group.Label, $matches.Count, [math]::Round($browserMB, 0)))
}

$knownHeavy = @(
    @{ Match = 'BingWallpaper'; Label = 'Bing Wallpaper (fondo animado)' },
    @{ Match = 'Everything'; Label = 'Everything (indexador de búsqueda)' },
    @{ Match = 'GitHubDesktop'; Label = 'GitHub Desktop (Electron)' },
    @{ Match = 'WhatsApp'; Label = 'WhatsApp de escritorio (Electron)' },
    @{ Match = 'Teams'; Label = 'Microsoft Teams' },
    @{ Match = 'OneDrive'; Label = 'OneDrive' },
    @{ Match = 'Dropbox'; Label = 'Dropbox' }
)
foreach ($item in $knownHeavy) {
    $matches = @($allProcesses | Where-Object { $_.ProcessName -like $item.Match })
    if ($matches.Count -eq 0) { continue }
    $heavyMB = 0.0
    foreach ($process in $matches) { $heavyMB += ($process.WorkingSet64 / $bytesPerMB) }
    if ($heavyMB -ge 100) {
        [void]$findings.Add(("{0}: {1} MB. Si no lo usas ahora, ciérralo; si lo necesitas, quítalo del inicio." -f
            $item.Label, [math]::Round($heavyMB, 0)))
    }
}

$powershellProcesses = @($allProcesses | Where-Object { $_.ProcessName -in @('powershell', 'pwsh') })
if ($powershellProcesses.Count -gt 0) {
    $powershellMB = 0.0
    foreach ($process in $powershellProcesses) { $powershellMB += ($process.WorkingSet64 / $bytesPerMB) }
    [void]$findings.Add(("{0} procesos PowerShell/pwsh con {1} MB. Cada Start-Job crea un proceso completo: las tareas en segundo plano se pagan en RAM." -f
        $powershellProcesses.Count, [math]::Round($powershellMB, 0)))
}

if ($findings.Count -eq 0) { Write-Host "Sin patrones destacables en esta muestra." -ForegroundColor Green }
else {
    foreach ($finding in $findings) { Write-Host ("- " + $finding) -ForegroundColor Gray }
}

# ----------------------------------------------------------------------------
# 4. Programas de inicio (opcional)
# ----------------------------------------------------------------------------
if ($IncluirInicio) {
    Write-Section "4. PROGRAMAS DE INICIO"
    $startup = Get-StartupSummary
    if ($startup.Count -eq 0) { Write-Host "No se pudo enumerar el inicio o está vacío." -ForegroundColor DarkGray }
    else {
        $startup | Select-Object -Property @("Name", "Location", "User") | Format-Table -AutoSize | Out-Host
        Write-Host "Desactiva lo que no necesites desde Configuración > Aplicaciones > Inicio" -ForegroundColor DarkGray
        Write-Host "o desde el Administrador de tareas > Aplicaciones de inicio." -ForegroundColor DarkGray
    }
}

# ----------------------------------------------------------------------------
# 5. Liberacion del working set (solo con -Aplicar)
# ----------------------------------------------------------------------------
Write-Section "5. LIBERACIÓN DEL WORKING SET"
if (-not $Aplicar) {
    Write-Host "Modo informe: no se ha modificado nada." -ForegroundColor Green
    Write-Host "Para liberar memoria de los procesos de usuario por encima de $UmbralMB MB:" -ForegroundColor DarkGray
    Write-Host "    .\Optimizar-RAM.ps1 -Aplicar -UmbralMB $UmbralMB" -ForegroundColor DarkGray
    Write-Host "Esto no cierra programas ni pierde datos: solo devuelve páginas inactivas al sistema." -ForegroundColor DarkGray
}
elseif (-not (Initialize-EmptyWorkingSetApi)) {
    Write-Host "EmptyWorkingSet no esta disponible en este sistema; no se aplicó ningún cambio." -ForegroundColor Yellow
}
else {
    $candidates = @(Get-TopProcesses -Count 500 | Where-Object {
        -not $_.IsProtected -and $_.WorkingSetMB -ge $UmbralMB -and $_.Id -ne $PID
    })
    if ($candidates.Count -eq 0) {
        Write-Host "Ningún proceso de usuario supera el umbral de $UmbralMB MB." -ForegroundColor Green
    }
    else {
        Write-Host "Candidatos ($($candidates.Count)):" -ForegroundColor Cyan
        foreach ($candidate in $candidates) {
            Write-Host ("  - {0} (PID {1}): {2} MB" -f $candidate.Name, $candidate.Id, $candidate.WorkingSetMB)
        }
        $answer = Read-Host "Escribe SI para liberar el working set de estos procesos"
        if ($answer -notmatch '^(?i)(si|sí)$') {
            Write-Host "Cancelado: no se modificó ningún proceso." -ForegroundColor Yellow
        }
        else {
            $freedTotal = 0.0
            foreach ($candidate in $candidates) {
                $process = $null
                try { $process = Get-Process -Id $candidate.Id -ErrorAction Stop } catch { continue }
                $before = 0.0
                try { $before = $process.WorkingSet64 / $bytesPerMB } catch { continue }
                $applied = $false
                try { $applied = [bool][WiFiVpnShieldTools.MemoryApi]::EmptyWorkingSet($process.Handle) }
                catch { $applied = $false }
                if (-not $applied) {
                    Write-Host ("  {0} (PID {1}): no se pudo liberar (permisos o proceso finalizado)" -f $candidate.Name, $candidate.Id) -ForegroundColor DarkYellow
                    continue
                }
                $after = $before
                try { $process.Refresh(); $after = $process.WorkingSet64 / $bytesPerMB } catch { }
                $freed = [math]::Round(($before - $after), 1)
                if ($freed -lt 0) { $freed = 0.0 }
                $freedTotal += $freed
                Write-Host ("  {0} (PID {1}): {2} MB -> {3} MB ({4} MB liberados)" -f
                    $candidate.Name, $candidate.Id, [math]::Round($before, 1), [math]::Round($after, 1), $freed) -ForegroundColor Green
            }
            Write-Host ""
            Write-Host ("Total liberado en esta pasada: {0} MB" -f [math]::Round($freedTotal, 1)) -ForegroundColor Green
            Write-Host "La memoria vuelve a los procesos cuando la necesiten; Windows la reutiliza mientras tanto." -ForegroundColor DarkGray
        }
    }
}

Write-Section "RECOMENDACIONES QUE SÍ CAMBIAN EL CONSUMO DE FONDO"
Write-Host "1. Navegador: activa 'Suspender pestañas inactivas' y limita extensiones." -ForegroundColor Gray
Write-Host "2. Inicio: desactiva fondos animados, indexadores y clientes que no uses a diario." -ForegroundColor Gray
Write-Host "3. Windows 11: Configuración > Sistema > Acerca de > 'Ajustes de rendimiento' no libera RAM;" -ForegroundColor Gray
Write-Host "   el panel 'Consumo de memoria' de Configuración > Sistema > Memoria sí muestra qué aplicación la usa." -ForegroundColor Gray
Write-Host "4. Archivo de paginación: déjalo gestionado por el sistema; desactivarlo empeora el rendimiento." -ForegroundColor Gray
Write-Host "5. En Wi-Fi VPN Shield: la vigilancia y el monitor de Internet son procesos aparte;" -ForegroundColor Gray
Write-Host "   detenerlos desde la interfaz devuelve esa memoria al sistema." -ForegroundColor Gray
Write-Host ""
