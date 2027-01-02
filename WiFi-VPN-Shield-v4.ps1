﻿<#
.SYNOPSIS
    Wi-Fi Lock & VPN Shield v4.0 para Windows 11 / MediaTek MT7921.
.DESCRIPTION
    Versión depurada de v3. Ejecuta escaneos, conexiones, optimizaciones, diagnóstico y
    mediciones en trabajos de segundo plano para no congelar Windows Forms.

    La optimización equilibrada incluye: perfil prioritario, 5 GHz preferido, canal de
    5 GHz de 80 MHz, potencia de transmisión máxima, No SMPS, ahorro de energía desactivado,
    plan de energía de máximo rendimiento, TCP/QoS y KeepAlive para VPN. Crea una copia de
    seguridad en %LOCALAPPDATA%\WiFi-VPN-Shield antes de modificar valores y permite restaurarla.

    Al abrirse, la UI inicia automáticamente el escaneo, la selección de la red visible
    más fuerte con perfil guardado, la conexión, la optimización y la vigilancia VPN.
    La medición manual descarga aproximadamente 4 MiB y calcula Mbps. El monitor Internet
    repite muestras de descarga y se muestra por separado del Wi-Fi nominal y de RX/TX.
    Fast.com se ofrece primero como prueba oficial en el navegador; como no tiene una API
    pública estable para PowerShell, la medición automática usa Cloudflare, OVH y Cachefly.
    Los gráficos muestran Wi-Fi RX/TX, descarga real de Internet y contadores del adaptador
    VPN activo. La cabecera distingue asociación Wi-Fi, enlace saludable e Internet por HTTP.
    La vigilancia puede cambiar entre perfiles Wi-Fi conocidos con margen de señal; las
    redes sin perfil requieren autorización y se guardan únicamente en el almacén de Windows.
    La recuperación es automática, pero no garantiza una VPN permanente ni supera el plan contratado.
.EXAMPLE
    powershell.exe -ExecutionPolicy Bypass -File .\WiFi-VPN-Shield-v4.ps1
#>

param(
    [string]$Mode = "UI",
    [string]$Payload = "{}",
    [switch]$FromJobWrapper,
    [switch]$ElevationAttempted,
    # Memoria: umbral de bytes privados del proceso de la UI por encima del cual
    # se libera el working set (0 desactiva la liberación automática).
    [int]$MemoryAutoTrimMB = 350,
    [switch]$NoMemoryAutoTrim
)

# Parser de compatibilidad para paquetes v1 y Mode|base64:... . Los trabajos
# actuales usan un wrapper estático; estos formatos se admiten para workers directos.
$script:WorkerTransport = "parameters"
if ($FromJobWrapper) { $script:WorkerTransport = "wrapper" }
$workerModes = @('Auto', 'Scan', 'Connect', 'Optimize', 'Restore', 'DeepRepair', 'Disconnect', 'Diagnostic', 'Speed', 'Monitor', 'InternetMonitor')
$workerArgument = [string]$Mode
if ($Mode -eq 'UI' -and @($args).Count -gt 0) { $workerArgument = [string]$args[0] }
$workerTransportInvalid = $false
if ($workerArgument.StartsWith('v1:')) {
    try {
        $decodedWorkerArgument = [System.Text.Encoding]::UTF8.GetString([System.Convert]::FromBase64String($workerArgument.Substring(3)))
        $workerArgument = $decodedWorkerArgument
        $script:WorkerTransport = "v1"
    }
    catch { $workerTransportInvalid = $true }
}
if (-not $workerTransportInvalid) {
    if ($workerArgument.Contains('|')) {
        $separatorIndex = $workerArgument.IndexOf('|')
        if ($separatorIndex -gt 0) {
            $candidateMode = $workerArgument.Substring(0, $separatorIndex)
            $candidatePayload = $workerArgument.Substring($separatorIndex + 1)
            if ($candidateMode -in $workerModes -and $candidatePayload.StartsWith('base64:')) {
                $Mode = $candidateMode
                $Payload = $candidatePayload
                if ($script:WorkerTransport -eq 'parameters') { $script:WorkerTransport = "pipe" }
            }
            else { $workerTransportInvalid = $true }
        }
        else { $workerTransportInvalid = $true }
    }
    elseif ($script:WorkerTransport -eq 'v1') { $workerTransportInvalid = $true }
}
if ($workerTransportInvalid) { $Mode = 'InvalidTransport' }

Set-StrictMode -Version 1.0
$ErrorActionPreference = "Stop"
$script:WorkerMode = $Mode
$script:WorkerEventQueue = New-Object System.Collections.Generic.List[object]

if ($PSVersionTable.PSVersion.Major -lt 5) {
    if ($Mode -eq "UI") {
        Add-Type -AssemblyName System.Windows.Forms
        [System.Windows.Forms.MessageBox]::Show("Se requiere Windows PowerShell 5.1 o superior.", "Versión incompatible", [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Error)
    }
    exit 1
}

$isAdministrator = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdministrator) {
    if ($Mode -eq "UI" -and -not $FromJobWrapper) {
        Add-Type -AssemblyName System.Windows.Forms
        if ($ElevationAttempted) {
            [System.Windows.Forms.MessageBox]::Show(
                "La copia elevada no pudo obtener permisos de administrador. Cierra esta ventana y abre el script desde un acceso o terminal como Administrador.",
                "Elevación no disponible",
                [System.Windows.Forms.MessageBoxButtons]::OK,
                [System.Windows.Forms.MessageBoxIcon]::Error)
            exit 1
        }

        # La elevación siempre requiere confirmación del usuario mediante UAC.
        # No cambia la directiva global ni amplía permisos más allá de esa elevación.
        $elevationAnswer = [System.Windows.Forms.MessageBox]::Show(
            "Wi-Fi Lock & VPN Shield necesita permisos de administrador para gestionar Wi-Fi, VPN y redes. ¿Deseas reiniciarla como administrador? Windows mostrará una solicitud UAC.",
            "Permisos necesarios",
            [System.Windows.Forms.MessageBoxButtons]::YesNo,
            [System.Windows.Forms.MessageBoxIcon]::Warning)
        $elevationError = $null
        if ($elevationAnswer -eq [System.Windows.Forms.DialogResult]::Yes) {
            try {
                $scriptPathForElevation = [string]$PSCommandPath
                if ([string]::IsNullOrWhiteSpace($scriptPathForElevation)) {
                    $scriptPathForElevation = [string]$MyInvocation.MyCommand.Path
                }
                if ([string]::IsNullOrWhiteSpace($scriptPathForElevation)) {
                    throw "No se pudo determinar la ruta del script."
                }

                $powerShellFileName = if ($PSVersionTable.PSEdition -eq 'Core') { 'pwsh.exe' } else { 'powershell.exe' }
                $powerShellPath = Join-Path -Path $PSHOME -ChildPath $powerShellFileName
                $elevationArguments = @('-NoProfile')

                # Conserva la directiva efectiva de esta sesión solo para el proceso
                # elevado. Si se abrió con Bypass, el hijo también lo necesita.
                $currentExecutionPolicy = $null
                try { $currentExecutionPolicy = Get-ExecutionPolicy -ErrorAction Stop } catch { }
                if (-not [string]::IsNullOrWhiteSpace($currentExecutionPolicy) -and
                    $currentExecutionPolicy -ne 'Undefined') {
                    $elevationArguments += @('-ExecutionPolicy', [string]$currentExecutionPolicy)
                }
                $elevationArguments += @('-File', ('"' + $scriptPathForElevation + '"'), '-ElevationAttempted')
                if ($PSBoundParameters.ContainsKey('MemoryAutoTrimMB')) {
                    $elevationArguments += @('-MemoryAutoTrimMB', [string]$MemoryAutoTrimMB)
                }
                if ($NoMemoryAutoTrim) { $elevationArguments += '-NoMemoryAutoTrim' }
                $elevationParameters = @{
                    FilePath = $powerShellPath
                    ArgumentList = $elevationArguments
                    Verb = 'RunAs'
                    WorkingDirectory = [System.IO.Path]::GetDirectoryName($scriptPathForElevation)
                    ErrorAction = 'Stop'
                }
                $null = Start-Process @elevationParameters
                exit 0
            }
            catch { $elevationError = [string]$_.Exception.Message }
        }

        if ([string]::IsNullOrWhiteSpace($elevationError)) {
            $elevationError = "Se canceló la elevación o el usuario eligió no continuar."
        }
        [System.Windows.Forms.MessageBox]::Show(
            "No se pudo abrir la aplicación con permisos de administrador. $elevationError",
            "Elevación cancelada o fallida",
            [System.Windows.Forms.MessageBoxButtons]::OK,
            [System.Windows.Forms.MessageBoxIcon]::Warning)
    }
    else {
        Write-Error "Se requieren permisos de Administrador para este worker. Abre primero la interfaz como Administrador."
    }
    exit 1
}

# ============================================================================
# Funciones compartidas. En modo UI no se ejecutan comandos pesados; en modo worker
# se usan dentro de un proceso Start-Job independiente.
# ============================================================================

# ============================================================================
# Memoria del proceso: medición y liberación controlada del working set.
# Vive en la sección compartida para que la UI y cada worker puedan limitar
# su propio consumo sin depender de herramientas externas ni de reinicios.
# EmptyWorkingSet no destruye datos: solo devuelve páginas inactivas al sistema
# y el proceso las vuelve a paginar cuando realmente las necesita.
# ============================================================================
$script:WorkingSetTrimApiState = 0          # 0 = sin probar, 1 = disponible, -1 = no disponible
$script:LastWorkingSetTrim = [DateTime]::MinValue
$script:LastWorkingSetTrimSkip = [DateTime]::MinValue
# Se guarda un único objeto Process del propio proceso: crearlo en cada medición
# dejaría identificadores abiertos hasta la siguiente recolección.
$script:SelfProcess = $null

function Get-SelfProcess {
    if ($null -eq $script:SelfProcess) {
        $script:SelfProcess = [System.Diagnostics.Process]::GetCurrentProcess()
    }
    return $script:SelfProcess
}

function Initialize-WorkingSetTrimApi {
    if ($script:WorkingSetTrimApiState -eq 1) { return $true }
    if ($script:WorkingSetTrimApiState -eq -1) { return $false }
    try {
        Add-Type -ErrorAction Stop -Namespace 'WiFiVpnShield' -Name 'MemoryApi' -MemberDefinition @'
[System.Runtime.InteropServices.DllImport("psapi.dll", SetLastError = true)]
public static extern bool EmptyWorkingSet(System.IntPtr hProcess);
'@
        $script:WorkingSetTrimApiState = 1
    }
    catch {
        # Si el tipo ya existe (por una carga previa) el error es inofensivo.
        if ([string]$_.Exception.Message -match 'already exists|ya existe') {
            $script:WorkingSetTrimApiState = 1
        }
        else {
            $script:WorkingSetTrimApiState = -1
        }
    }
    return ($script:WorkingSetTrimApiState -eq 1)
}

function Get-CurrentProcessMemory {
    param([switch]$IncludeManagedHeap)
    $memory = [pscustomobject]@{
        WorkingSetMB = 0.0; PrivateMB = 0.0; ManagedMB = 0.0; Threads = 0; Handles = 0; Available = $false
    }
    try {
        $process = Get-SelfProcess
        $process.Refresh()
        $memory.WorkingSetMB = [math]::Round($process.WorkingSet64 / 1048576.0, 1)
        $memory.PrivateMB = [math]::Round($process.PrivateMemorySize64 / 1048576.0, 1)
        $memory.Threads = [int]$process.Threads.Count
        $memory.Handles = [int]$process.HandleCount
        $memory.Available = $true
    }
    catch { }
    if ($IncludeManagedHeap) {
        try { $memory.ManagedMB = [math]::Round(([System.GC]::GetTotalMemory($false) / 1048576.0), 1) } catch { }
    }
    return $memory
}

function Invoke-WorkingSetTrim {
    param(
        [int]$ThresholdPrivateMB = 0,
        [int]$MinIntervalSeconds = 300,
        [switch]$Force
    )

    $result = [pscustomobject]@{
        TrimApplied = $false; Skipped = ""; Reason = ""
        WorkingSetBeforeMB = 0.0; WorkingSetAfterMB = 0.0
        PrivateBeforeMB = 0.0; PrivateAfterMB = 0.0
        ManagedBeforeMB = 0.0; ManagedAfterMB = 0.0
    }

    $now = Get-Date
    if (-not $Force -and $MinIntervalSeconds -gt 0 -and
        ($now - $script:LastWorkingSetTrim).TotalSeconds -lt $MinIntervalSeconds) {
        $result.Skipped = "intervalo"
        return $result
    }

    $before = Get-CurrentProcessMemory -IncludeManagedHeap
    if (-not $before.Available) {
        $result.Skipped = "sin-datos"
        return $result
    }
    $result.WorkingSetBeforeMB = $before.WorkingSetMB
    $result.PrivateBeforeMB = $before.PrivateMB
    $result.ManagedBeforeMB = $before.ManagedMB

    # El umbral evita liberar memoria cuando el proceso ya es pequeño: forzar
    # la liberación en cada ciclo solo produciría fallos de página innecesarios.
    if (-not $Force -and $ThresholdPrivateMB -gt 0 -and $before.PrivateMB -lt $ThresholdPrivateMB) {
        $script:LastWorkingSetTrimSkip = $now
        $result.Skipped = "umbral"
        $result.Reason = "Privada $($before.PrivateMB) MB < umbral $ThresholdPrivateMB MB"
        return $result
    }

    $script:LastWorkingSetTrim = $now
    try {
        [System.GC]::Collect()
        [System.GC]::WaitForPendingFinalizers()
        [System.GC]::Collect()
        if (Initialize-WorkingSetTrimApi) {
            try {
                $result.TrimApplied = [bool][WiFiVpnShield.MemoryApi]::EmptyWorkingSet((Get-SelfProcess).Handle)
            }
            catch { $result.TrimApplied = $false }
        }
        else {
            $result.Reason = "EmptyWorkingSet no disponible; solo se ejecutó el recolector."
        }
    }
    catch { $result.Reason = [string]$_.Exception.Message }

    $after = Get-CurrentProcessMemory -IncludeManagedHeap
    if ($after.Available) {
        $result.WorkingSetAfterMB = $after.WorkingSetMB
        $result.PrivateAfterMB = $after.PrivateMB
        $result.ManagedAfterMB = $after.ManagedMB
    }
    return $result
}

function Format-WorkingSetTrimText {
    param([object]$Trim)
    if ($null -eq $Trim) { return "Memoria: sin cambios (no se ejecutó la liberación)." }
    if (-not $Trim.TrimApplied -and [string]::IsNullOrWhiteSpace($Trim.Reason)) {
        return "Memoria: liberación no aplicada ($($Trim.Skipped))."
    }
    $freed = [math]::Round(($Trim.WorkingSetBeforeMB - $Trim.WorkingSetAfterMB), 1)
    $text = "Memoria liberada: working set $($Trim.WorkingSetBeforeMB) MB -> $($Trim.WorkingSetAfterMB) MB ($freed MB devueltos)"
    if (-not [string]::IsNullOrWhiteSpace($Trim.Reason)) { $text += "; $($Trim.Reason)" }
    return $text
}

function Queue-WorkerEvent {
    param([object]$Event)
    [void]$script:WorkerEventQueue.Add($Event)
}

function Write-WorkerLog {
    param([string]$Message, [string]$Level = "INFO")
    Queue-WorkerEvent -Event ([pscustomobject]@{
        Kind = "Log"; Action = $script:WorkerMode; Level = $Level; Message = $Message
    })
}

function ConvertTo-WorkerJson {
    param([object]$Value, [int]$Depth = 8)
    try {
        $json = ConvertTo-Json -InputObject $Value -Depth $Depth -Compress -ErrorAction Stop
        if (-not [string]::IsNullOrWhiteSpace($json)) { return [string]$json }
    }
    catch { }
    return $null
}

function Flush-WorkerEvents {
    $events = $script:WorkerEventQueue.ToArray()
    $script:WorkerEventQueue.Clear()
    foreach ($event in $events) {
        $eventJson = ConvertTo-WorkerJson -Value $event
        if ($null -ne $eventJson) { $eventJson; continue }
        $fallbackEvent = [pscustomobject]@{
            Kind = "Log"; Action = $script:WorkerMode; Level = "WARN"
            Message = "No se pudo serializar un evento del worker."
        }
        $fallbackJson = ConvertTo-WorkerJson -Value $fallbackEvent -Depth 4
        if ($null -ne $fallbackJson) { $fallbackJson }
    }
}

function Write-WorkerResult {
    param([string]$Action, [bool]$Success, [string]$Message, [object]$Data = $null)
    $result = [pscustomobject]@{
        Kind = "Result"; Action = $Action; Success = $Success; Message = $Message; Data = $Data
    }
    $resultJson = ConvertTo-WorkerJson -Value $result
    if ($null -eq $resultJson) {
        $fallbackResult = [pscustomobject]@{
            Kind = "Result"; Action = $Action; Success = $false
            Message = "No se pudo serializar el resultado del worker."; Data = $null
        }
        $resultJson = ConvertTo-WorkerJson -Value $fallbackResult -Depth 4
    }
    if ($null -eq $resultJson) { throw "No se pudo serializar el resultado del worker." }
    $resultJson
}

function Get-PayloadValue {
    param([object]$Payload, [string]$Name, [int]$Depth = 0)
    if ($null -eq $Payload) { return $null }

    if ($Payload -is [string]) {
        $jsonText = $Payload.Trim()
        if ($Depth -lt 3 -and ($jsonText.StartsWith('{') -or $jsonText.StartsWith('['))) {
            try {
                $parsedPayload = ConvertFrom-Json -InputObject $jsonText
                if ($parsedPayload -isnot [string]) {
                    return (Get-PayloadValue -Payload $parsedPayload -Name $Name -Depth ($Depth + 1))
                }
                elseif ($Depth + 1 -lt 3 -and $parsedPayload -cne $jsonText) {
                    return (Get-PayloadValue -Payload $parsedPayload -Name $Name -Depth ($Depth + 1))
                }
            }
            catch { }
        }
        return $null
    }

    # Windows PowerShell 5.1 puede deserializar ConvertFrom-Json como un
    # PSObject cuyas propiedades no se resuelven de forma fiable con el
    # indexador por nombre. Recorremos la colección y comparamos sin distinción
    # de mayúsculas; también admitimos hashtables y diccionarios.
    if ($Payload -is [System.Collections.IDictionary]) {
        foreach ($key in $Payload.Keys) {
            if ([string]$key -ieq $Name) { return $Payload[$key] }
        }
        return $null
    }
    try {
        foreach ($property in $Payload.PSObject.Properties) {
            if ($property.Name -ieq $Name) { return $property.Value }
        }
    }
    catch { return $null }
    return $null
}

function Get-ErrorDiagnosticText {
    param([object]$ErrorRecord)

    # No serializar TargetObject ni el payload: solo metadatos del error.
    $message = [string](Get-PayloadValue -Payload $ErrorRecord -Name 'Message')
    if ([string]::IsNullOrWhiteSpace($message)) {
        $exception = Get-PayloadValue -Payload $ErrorRecord -Name 'Exception'
        if ($exception -is [string]) { $message = $exception }
        else { $message = [string](Get-PayloadValue -Payload $exception -Name 'Message') }
    }
    if ([string]::IsNullOrWhiteSpace($message)) {
        try { $message = [string]$ErrorRecord } catch { }
    }
    $errorId = [string](Get-PayloadValue -Payload $ErrorRecord -Name 'FullyQualifiedErrorId')
    $invocation = Get-PayloadValue -Payload $ErrorRecord -Name 'InvocationInfo'
    $position = [string](Get-PayloadValue -Payload $invocation -Name 'PositionMessage')
    $errorType = ""
    try { $errorType = $ErrorRecord.GetType().FullName } catch { }

    $parts = @()
    if (-not [string]::IsNullOrWhiteSpace($message)) { $parts += $message }
    if (-not [string]::IsNullOrWhiteSpace($errorId)) { $parts += "ErrorId=$errorId" }
    if (-not [string]::IsNullOrWhiteSpace($position)) { $parts += "Origen=$($position -replace '[\r\n]+', ' ')" }
    if ($parts.Count -eq 0 -and -not [string]::IsNullOrWhiteSpace($errorType)) { $parts += "Tipo=$errorType" }
    return ($parts -join ' | ')
}

function Repair-NetshText {
    param([string]$Text)

    # Windows 11 24H2 puede emitir UTF-8 mientras PowerShell 5.1 usa OEM.
    # Si la captura ya contiene ese mojibake, recuperamos los bytes originales.
    $mojibakePattern = '[├│┬┴┼─┌┐└┘═║╔╗╚╝]'
    if ([string]::IsNullOrEmpty($Text) -or $Text -notmatch $mojibakePattern) { return $Text }
    $utf8 = [System.Text.UTF8Encoding]::new($false, $true)
    foreach ($codePage in @(850, 437)) {
        try {
            $legacy = [System.Text.Encoding]::GetEncoding($codePage)
            $bytes = $legacy.GetBytes($Text)
            $repaired = $utf8.GetString($bytes)
            if ($repaired -notmatch $mojibakePattern) { return $repaired }
        }
        catch { }
    }
    return $Text
}

function Get-WiFiAdapter {
    # Seleccionamos explícitamente ByName y filtramos después; así no dependemos
    # de -Physical ni de la resolución implícita del parameter set.
    $adapters = @(Get-NetAdapter -Name '*' -ErrorAction SilentlyContinue | Where-Object {
        $_.MediaType -eq "802.11" -or $_.InterfaceDescription -match "Wireless|Wi-Fi|WLAN|MT7921|MediaTek"
    })
    if ($adapters.Count -eq 0) { return $null }
    $mediatek = @($adapters | Where-Object { $_.InterfaceDescription -match 'MT7921|MediaTek' -and $_.Status -eq 'Up' } | Select-Object -First 1)
    if ($mediatek.Count -gt 0) { return $mediatek[0] }
    $active = @($adapters | Where-Object { $_.Status -eq "Up" } | Select-Object -First 1)
    if ($active.Count -gt 0) { return $active[0] }
    return $adapters[0]
}

function Get-OSInfo {
    $path = "HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion"
    $property = Get-ItemProperty -Path $path -ErrorAction SilentlyContinue
    if ($null -eq $property) {
        return [pscustomobject]@{
            Name = [Environment]::OSVersion.VersionString
            Build = [string][Environment]::OSVersion.Version
        }
    }
    $name = ("$($property.ProductName) $($property.DisplayVersion)").Trim()
    return [pscustomobject]@{ Name = $name; Build = [string]$property.CurrentBuild }
}

function Resolve-WiFiAddressInfo {
    # Direcciones IPv4/gateway por CIM. Se aísla en su propia función para que la
    # vigilancia pueda reutilizar el resultado y no repetir llamadas CIM cada vuelta.
    param([object]$Info, [string]$AdapterName)

    $wifiAdapter = $null
    try { $wifiAdapter = Get-NetAdapter -Name $AdapterName -ErrorAction SilentlyContinue | Select-Object -First 1 } catch { }

    try {
        # Get-NetIPConfiguration no admite -AddressFamily ni -InterfaceDescription
        # en Windows PowerShell 5.1; se filtra por índice o alias de la interfaz.
        $ipConfiguration = @()
        if ($null -ne $wifiAdapter) {
            $ipConfiguration = @(Get-NetIPConfiguration -InterfaceIndex $wifiAdapter.InterfaceIndex -ErrorAction SilentlyContinue | Select-Object -First 1)
        }
        else {
            $ipConfiguration = @(Get-NetIPConfiguration -InterfaceAlias $AdapterName -ErrorAction SilentlyContinue | Select-Object -First 1)
        }
        if ($ipConfiguration.Count -gt 0 -and $null -ne $ipConfiguration[0]) {
            $ipv4 = @($ipConfiguration[0].IPv4Address) | Where-Object {
                $null -ne $_ -and $_.IPAddress -ne "0.0.0.0" -and $_.IPAddress -notlike "169.254.*"
            } | Select-Object -First 1
            if ($null -ne $ipv4) { $info.IPv4 = [string]$ipv4.IPAddress }
            $gateway = @($ipConfiguration[0].IPv4DefaultGateway) | Where-Object {
                $null -ne $_ -and $_.NextHop -ne "0.0.0.0"
            } | Select-Object -First 1
            if ($null -ne $gateway) { $info.Gateway = [string]$gateway.NextHop }
        }
    }
    catch {
        $info.IpError = "No se pudo leer Get-NetIPConfiguration: $($_.Exception.Message)"
    }

    # Fallbacks por índice de interfaz para configuraciones IPv4 parciales.
    if ([string]::IsNullOrWhiteSpace($info.IPv4)) {
        try {
            if ($null -ne $wifiAdapter) {
                $ipAddress = Get-NetIPAddress -InterfaceIndex $wifiAdapter.InterfaceIndex -AddressFamily IPv4 -ErrorAction SilentlyContinue |
                    Where-Object {
                        $_.AddressState -eq "Preferred" -and $_.IPAddress -ne "0.0.0.0" -and $_.IPAddress -notlike "169.254.*"
                    } | Select-Object -First 1
            }
            else {
                $ipAddress = Get-NetIPAddress -InterfaceAlias $AdapterName -AddressFamily IPv4 -ErrorAction SilentlyContinue |
                    Where-Object {
                        $_.AddressState -eq "Preferred" -and $_.IPAddress -ne "0.0.0.0" -and $_.IPAddress -notlike "169.254.*"
                    } | Select-Object -First 1
            }
            if ($null -ne $ipAddress) { $info.IPv4 = [string]$ipAddress.IPAddress }
        }
        catch {
            $info.IpError = "No se pudo leer Get-NetIPAddress: $($_.Exception.Message)"
        }
    }

    if ([string]::IsNullOrWhiteSpace($info.Gateway) -and $null -ne $wifiAdapter) {
        try {
            $route = Get-NetRoute -InterfaceIndex $wifiAdapter.InterfaceIndex -DestinationPrefix "0.0.0.0/0" -ErrorAction SilentlyContinue |
                Sort-Object RouteMetric | Select-Object -First 1
            if ($null -ne $route -and $route.NextHop -ne "0.0.0.0") { $info.Gateway = [string]$route.NextHop }
        }
        catch {
            $info.IpError = "No se pudo leer Get-NetRoute: $($_.Exception.Message)"
        }
    }

    return $wifiAdapter
}

function Get-CurrentWiFiInfo {
    param(
        [string]$AdapterName,
        # Caché opcional de direcciones para procesos que consultan el estado en
        # bucle (vigilancia). Si se omite, el comportamiento es el anterior.
        [hashtable]$AddressCache = $null,
        [switch]$ForceAddressRefresh
    )

    if ([string]::IsNullOrWhiteSpace($AdapterName)) {
        $adapter = Get-WiFiAdapter
        if ($null -ne $adapter) { $AdapterName = [string]$adapter.Name }
    }

    $info = [pscustomobject]@{
        Adapter = $AdapterName; State = $null; SSID = $null; ProfileName = $null; BSSID = $null
        Signal = $null; Rssi = $null; Channel = $null; RadioType = $null
        IPv4 = $null; Gateway = $null; Connected = $false; LinkHealthy = $false
        SignalEstimated = $false; Error = $null; IpError = $null
    }
    if ([string]::IsNullOrWhiteSpace($AdapterName)) { return $info }

    $raw = & netsh wlan show interfaces 2>&1 | Out-String
    $exitCode = $LASTEXITCODE
    $raw = Repair-NetshText -Text $raw
    if ($exitCode -ne 0) {
        $info.Error = "netsh wlan show interfaces falló ($exitCode): $raw"
        return $info
    }

    $currentAdapter = $null
    foreach ($line in ($raw -split "`r?`n")) {
        if ($line -match '^\s*(?:Nombre|Name|Interface\s+name)\b[^:]*:\s*(.+)$') {
            $currentAdapter = $matches[1].Trim()
            continue
        }
        if ($currentAdapter -ne $AdapterName) { continue }

        if ($line -match '^\s*(?:Estado|State)\b[^:]*:\s*(.+)$') {
            $info.State = $matches[1].Trim()
        }
        elseif ($line -match '^\s*SSID\s*:\s*(.+)$') {
            $info.SSID = $matches[1].Trim()
        }
        elseif ($line -match '^\s*(?:Perfil|Profile)\s*:\s*(.+)$') {
            # La interfaz ya asociada puede identificar el perfil aunque el
            # listado de perfiles tenga otro formato o esté incompleto.
            $info.ProfileName = $matches[1].Trim()
        }
        elseif ($line -match '^\s*(?:AP\s+)?BSSID\s*:\s*(.+)$') {
            $info.BSSID = $matches[1].Trim()
        }
        elseif ($line -match '^\s*(?:Se.{1,6}al|Signal)\s*:\s*(\d+)\s*%') {
            $info.Signal = [int]$matches[1]
        }
        elseif ($line -match '^\s*RSSI\s*:\s*(-?\d+)') {
            $info.Rssi = [int]$matches[1]
        }
        elseif ($line -match '^\s*(?:Canal|Channel)\s*:\s*(\d+)') {
            $info.Channel = [int]$matches[1]
        }
        elseif ($line -match '^\s*(?:Tipo de radio|Radio type)\s*:\s*(.+)$') {
            $info.RadioType = $matches[1].Trim()
        }
    }

    if ($null -eq $info.Signal -and $null -ne $info.Rssi) {
        $calculated = 2 * ($info.Rssi + 100)
        $info.Signal = [math]::Max(0, [math]::Min(100, $calculated))
        $info.SignalEstimated = $true
    }

    # La comparación debe estar anclada: "disconnected" no debe contar como connected.
    $info.Connected = ($info.State -match '^(?:conectado|conectada|connected)\b') -and (-not [string]::IsNullOrWhiteSpace($info.SSID))

    # La vigilancia consulta el estado cada 3 s: releer todas las direcciones en
    # cada vuelta multiplica llamadas CIM (Get-NetAdapter, Get-NetIPConfiguration,
    # Get-NetIPAddress, Get-NetRoute) y la memoria que el worker retiene. Con la
    # caché se refresca la dirección cada pocos segundos y se reutiliza el resto.
    $cachedAddressUsable = ($null -ne $AddressCache) -and (-not $ForceAddressRefresh) -and
        $AddressCache.ContainsKey('Valid') -and [bool]$AddressCache['Valid']
    $wifiAdapter = $null
    if ($cachedAddressUsable) {
        $info.IPv4 = [string]$AddressCache['IPv4']
        $info.Gateway = [string]$AddressCache['Gateway']
        if ($AddressCache.ContainsKey('Adapter')) { $wifiAdapter = $AddressCache['Adapter'] }
        if ($AddressCache.ContainsKey('IpError')) { $info.IpError = $AddressCache['IpError'] }
    }
    else {
        $wifiAdapter = Resolve-WiFiAddressInfo -Info $info -AdapterName $AdapterName
        if ($null -ne $AddressCache) {
            $AddressCache['Valid'] = $true
            $AddressCache['IPv4'] = [string]$info.IPv4
            $AddressCache['Gateway'] = [string]$info.Gateway
            $AddressCache['Adapter'] = $wifiAdapter
            $AddressCache['IpError'] = $info.IpError
            $AddressCache['UpdatedAt'] = [DateTime]::Now
        }
    }

    $hasValidIp = (-not [string]::IsNullOrWhiteSpace($info.IPv4)) -and ($info.IPv4 -ne '0.0.0.0') -and ($info.IPv4 -notlike "169.254.*")
    $info.LinkHealthy = ($info.Connected -and $hasValidIp -and (-not [string]::IsNullOrWhiteSpace($info.Gateway)))
    return $info
}

function Get-AvailableWiFiNetworks {
    $raw = & netsh wlan show networks mode=bssid 2>&1 | Out-String
    $exitCode = $LASTEXITCODE
    $raw = Repair-NetshText -Text $raw
    if ($exitCode -ne 0) { throw "netsh wlan show networks falló ($exitCode): $raw" }

    $map = @{}
    $currentSSID = $null
    $currentMaxSignal = -1
    $currentAuth = ""

    foreach ($line in ($raw -split "`r?`n")) {
        if ($line -match '^\s*SSID\s+\d+\s*:\s*(.*)$') {
            if ($null -ne $currentSSID -and $currentSSID.Trim() -ne "") {
                $clean = $currentSSID.Trim()
                if (-not $map.ContainsKey($clean) -or $currentMaxSignal -gt $map[$clean].Signal) {
                    $map[$clean] = [pscustomobject]@{ SSID = $clean; Signal = $currentMaxSignal; Auth = $currentAuth }
                }
            }
            $currentSSID = $matches[1]
            $currentMaxSignal = -1
            $currentAuth = ""
        }
        elseif ($line -match '^\s*(?:Autenticaci.{1,8}n|Authentication)\s*:\s*(.+)$') {
            $currentAuth = $matches[1].Trim()
        }
        elseif ($line -match '^\s*(?:Se.{1,6}al|Signal)\s*:\s*(\d+)\s*%') {
            $signal = [int]$matches[1]
            if ($signal -gt $currentMaxSignal) { $currentMaxSignal = $signal }
        }
    }

    if ($null -ne $currentSSID -and $currentSSID.Trim() -ne "") {
        $clean = $currentSSID.Trim()
        if (-not $map.ContainsKey($clean) -or $currentMaxSignal -gt $map[$clean].Signal) {
            $map[$clean] = [pscustomobject]@{ SSID = $clean; Signal = $currentMaxSignal; Auth = $currentAuth }
        }
    }

    $list = New-Object System.Collections.Generic.List[object]
    foreach ($key in $map.Keys) {
        $entry = $map[$key]
        $signalValue = if ($entry.Signal -lt 0) { 0 } else { $entry.Signal }
        [void]$list.Add([pscustomobject]@{ SSID = [string]$key; Signal = [int]$signalValue; Auth = [string]$entry.Auth })
    }
    return $list.ToArray() | Sort-Object Signal -Descending
}

function Find-WiFiProfile {
    param([string]$SSID)

    if ([string]::IsNullOrWhiteSpace($SSID)) { return $null }
    $raw = & netsh wlan show profiles 2>&1 | Out-String
    $exitCode = $LASTEXITCODE
    $raw = Repair-NetshText -Text $raw
    if ($exitCode -ne 0) { throw "netsh wlan show profiles falló ($exitCode): $raw" }

    # netsh no tiene una salida única: algunas versiones imprimen
    # "All User Profile : nombre" y otras un encabezado seguido de entradas
    # indentadas. Solo se leen nombres de perfiles; nunca key=clear.
    $profiles = New-Object System.Collections.Generic.List[string]
    $profileSection = $false
    $profileLabelPattern = '(?i)^(?:all\s+user\s+profiles?|user\s+profiles?|profiles?\s+of\s+user|perfiles?\s+de\s+usuario|todos\s+los\s+perfiles?\s+de\s+usuario)(?:\s+en\s+el\s+equipo)?$'
    foreach ($line in ($raw -split "`r?`n")) {
        $trimmed = $line.Trim()
        if ($trimmed -eq "" -or $trimmed -match '^-+$') { continue }
        $parts = @($line -split ':', 2)
        $label = if ($parts.Count -eq 2) { $parts[0].Trim() } else { "" }
        $value = if ($parts.Count -eq 2) { $parts[1].Trim() } else { "" }
        $isProfileHeading = ($trimmed -match '(?i)^(?:all\s+user\s+profiles?\b|user\s+profiles?\b|profiles?\s+of\s+user\b|perfiles?\s+de\s+usuario\b|todos\s+los\s+perfiles?\s+de\s+usuario\b)')
        if ($isProfileHeading) {
            $profileSection = $true
            if ($value -ne "" -and -not $profiles.Contains($value)) { [void]$profiles.Add($value) }
            continue
        }
        # Reconocemos etiquetas completas en español e inglés. Si el encabezado
        # ya está activo, una entrada indentada se toma completa para admitir
        # también dos puntos dentro del nombre del perfil.
        if ($parts.Count -eq 2 -and $value -ne "" -and $label -match $profileLabelPattern) {
            if (-not $profiles.Contains($value)) { [void]$profiles.Add($value) }
            $profileSection = $true
            continue
        }
        if ($line -match '^\s+\S' -and $profileSection) {
            if (-not $profiles.Contains($trimmed)) { [void]$profiles.Add($trimmed) }
            continue
        }
        if ($line -match '^\s+\S' -and $parts.Count -eq 1) {
            $profileSection = $true
            if (-not $profiles.Contains($trimmed)) { [void]$profiles.Add($trimmed) }
            continue
        }
        if ($parts.Count -eq 2 -and $value -ne "") { $profileSection = $false }
    }

    if ($profiles.Count -eq 0) {
        Write-WorkerLog "No se reconoció ningún perfil en la salida de 'netsh wlan show profiles'." "WARN"
    }
    foreach ($profile in $profiles) {
        if ($profile -ieq $SSID) { return $profile }
    }

    # Consulta directa cuando el nombre del perfil coincide con el SSID.
    $directProfile = & netsh wlan show profile name="$SSID" 2>&1 | Out-String
    $directProfile = Repair-NetshText -Text $directProfile
    if ($LASTEXITCODE -eq 0) {
        foreach ($line in ($directProfile -split "`r?`n")) {
            if ($line -match '^\s*(?:SSID|nombre\s+de\s+la\s+red|network\s+name)\s*:\s*(.+)$') {
                if ($matches[1].Trim() -ceq $SSID) { return $SSID }
                break
            }
        }
    }

    # Un perfil puede tener otro nombre que el SSID; hay que inspeccionarlo.
    foreach ($profile in $profiles) {
        $profileRaw = & netsh wlan show profile name="$profile" 2>&1 | Out-String
        $profileExitCode = $LASTEXITCODE
        $profileRaw = Repair-NetshText -Text $profileRaw
        if ($profileExitCode -ne 0) { continue }
        foreach ($line in ($profileRaw -split "`r?`n")) {
            if ($line -match '^\s*(?:SSID|nombre\s+de\s+la\s+red|network\s+name)\s*:\s*(.+)$') {
                if ($matches[1].Trim() -ceq $SSID) { return $profile }
                break
            }
        }
    }
    # Si el SSID ya está asociado, netsh show interfaces puede exponer el
    # perfil actual incluso cuando el listado anterior no fue reconocido.
    # Es un fallback de solo lectura y no exporta la clave Wi-Fi.
    try {
        $currentAdapter = Get-WiFiAdapter
        if ($null -ne $currentAdapter) {
            $currentForProfile = Get-CurrentWiFiInfo -AdapterName ([string]$currentAdapter.Name)
            $currentSSID = [string](Get-PayloadValue -Payload $currentForProfile -Name 'SSID')
            $currentProfile = [string](Get-PayloadValue -Payload $currentForProfile -Name 'ProfileName')
            if ($currentSSID -ceq $SSID -and -not [string]::IsNullOrWhiteSpace($currentProfile)) {
                Write-WorkerLog "Perfil actual recuperado de la interfaz para '$SSID'." "INFO"
                return $currentProfile
            }
        }
    }
    catch {
        Write-WorkerLog "No se pudo recuperar el perfil actual desde la interfaz: $($_.Exception.Message)" "WARN"
    }
    return $null
}

function Invoke-ProfileParameter {
    param([string]$ProfileName, [string]$Parameter, [string]$Value)
    $output = & netsh wlan set profileparameter name="$ProfileName" "$Parameter=$Value" 2>&1
    $exitCode = $LASTEXITCODE
    if ($exitCode -ne 0) {
        Write-WorkerLog "No se pudo aplicar $Parameter=$Value al perfil '$ProfileName': $($output -join ' ')" "WARN"
        return $false
    }
    return $true
}

function Set-ProfileLock {
    param([string]$ProfileName, [string]$AdapterName)
    $ok = $true
    if (-not (Invoke-ProfileParameter -ProfileName $ProfileName -Parameter "autoSwitch" -Value "no")) { $ok = $false }
    if (-not (Invoke-ProfileParameter -ProfileName $ProfileName -Parameter "ConnectionMode" -Value "auto")) { $ok = $false }
    # Randomization=no es la sintaxis documentada; MACRandomization=disabled no lo es.
    if (-not (Invoke-ProfileParameter -ProfileName $ProfileName -Parameter "Randomization" -Value "no")) { $ok = $false }
    if (-not (Invoke-ProfileParameter -ProfileName $ProfileName -Parameter "cost" -Value "unrestricted")) { $ok = $false }

    $output = & netsh wlan set profileorder name="$ProfileName" interface="$AdapterName" priority=1 2>&1
    if ($LASTEXITCODE -ne 0) {
        Write-WorkerLog "No se pudo priorizar el perfil '$ProfileName': $($output -join ' ')" "WARN"
        $ok = $false
    }
    return $ok
}

function Connect-ToTarget {
    param([string]$SSID, [string]$AdapterName, [string]$ProfileName = "", [switch]$ForceReconnect)

    if ([string]::IsNullOrWhiteSpace($SSID)) {
        Write-WorkerLog "El worker recibió un SSID vacío; no se puede conectar." "ERROR"
        return [pscustomobject]@{ Success = $false; ProfileName = $null; LockApplied = $false; Current = $null; Message = "SSID vacío en el worker." }
    }

    if ([string]::IsNullOrWhiteSpace($AdapterName)) {
        $adapter = Get-WiFiAdapter
        if ($null -ne $adapter) { $AdapterName = [string]$adapter.Name }
    }
    if ([string]::IsNullOrWhiteSpace($AdapterName)) {
        Write-WorkerLog "No se detectó un adaptador Wi-Fi físico." "ERROR"
        return [pscustomobject]@{ Success = $false; ProfileName = $null; LockApplied = $false; Current = $null; Message = "No hay adaptador Wi-Fi." }
    }

    $profileFound = $false
    if (-not [string]::IsNullOrWhiteSpace($ProfileName)) { $profileFound = $true }
    else {
        try { $ProfileName = Find-WiFiProfile -SSID $SSID }
        catch {
            Write-WorkerLog "No se pudo consultar los perfiles Wi-Fi: $($_.Exception.Message)" "WARN"
            $ProfileName = $null
        }
        if (-not [string]::IsNullOrWhiteSpace($ProfileName)) { $profileFound = $true }
    }

    $beforeConnect = Get-CurrentWiFiInfo -AdapterName $AdapterName
    if (-not $profileFound -and $null -ne $beforeConnect -and
        $beforeConnect.SSID -ceq $SSID) {
        $currentProfile = [string](Get-PayloadValue -Payload $beforeConnect -Name 'ProfileName')
        if (-not [string]::IsNullOrWhiteSpace($currentProfile)) {
            $ProfileName = $currentProfile
            $profileFound = $true
            Write-WorkerLog "Perfil recuperado de la conexión actual: '$ProfileName'." "INFO"
        }
    }
    # Si ya hay una conexión válida al SSID seleccionado, no es necesario
    # desconectarla ni solicitar nuevamente las credenciales a Windows.
    if (-not $ForceReconnect -and $null -ne $beforeConnect -and $beforeConnect.Connected -and $beforeConnect.SSID -ceq $SSID -and $beforeConnect.LinkHealthy) {
        $lockApplied = $false
        if ($profileFound) { $lockApplied = Set-ProfileLock -ProfileName $ProfileName -AdapterName $AdapterName }
        else { Write-WorkerLog "Ya conectado a '$SSID', pero no se encontró un perfil para configurarlo." "WARN" }
        $message = if ($lockApplied) { "Ya conectado y bloqueo aplicado." } else { "Ya conectado; revisa los parámetros de bloqueo o el perfil." }
        $logLevel = if ($lockApplied) { "SUCCESS" } else { "WARN" }
        $connectivity = Test-InternetConnectivity
        $internetOnline = [bool]$connectivity.Online
        if (-not $internetOnline) {
            $message += " Wi-Fi asociado, pero Internet no está alcanzable."
            $logLevel = "WARN"
        }
        Write-WorkerLog $message $logLevel
        return [pscustomobject]@{
            Success = $true; ProfileName = $ProfileName; LockApplied = $lockApplied; Current = $beforeConnect
            InternetOnline = $internetOnline; InternetSource = [string]$connectivity.Source
            InternetMessage = [string]$connectivity.Message; Message = $message
        }
    }

    if (-not $profileFound) {
        $message = "No existe un perfil guardado para '$SSID'. Conéctate una vez desde Windows con sus credenciales y repite el proceso."
        Write-WorkerLog $message "ERROR"
        return [pscustomobject]@{ Success = $false; ProfileName = $null; LockApplied = $false; Current = $beforeConnect; Message = $message }
    }

    $lockApplied = Set-ProfileLock -ProfileName $ProfileName -AdapterName $AdapterName
    if ($lockApplied) {
        Write-WorkerLog "Perfil '$ProfileName' bloqueado: autoSwitch=no, conexión automática, MAC fija, costo unrestricted y prioridad 1." "SUCCESS"
    }
    else {
        Write-WorkerLog "El perfil existe, pero algunos parámetros de bloqueo no se pudieron aplicar." "WARN"
    }

    $autoOutput = & netsh wlan set autoconfig enabled=yes interface="$AdapterName" 2>&1
    if ($LASTEXITCODE -ne 0) { Write-WorkerLog "No se pudo habilitar WLAN AutoConfig: $($autoOutput -join ' ')" "WARN" }

    if ($null -ne $beforeConnect -and $beforeConnect.Connected -and ($ForceReconnect -or $beforeConnect.SSID -cne $SSID)) {
        $disconnectOutput = & netsh wlan disconnect 2>&1
        if ($LASTEXITCODE -ne 0) { Write-WorkerLog "No se pudo desconectar la red anterior: $($disconnectOutput -join ' ')" "WARN" }
        Start-Sleep -Milliseconds 800
    }

    $connectOutput = & netsh wlan connect name="$ProfileName" ssid="$SSID" interface="$AdapterName" 2>&1
    $connectCode = $LASTEXITCODE
    if ($connectCode -ne 0) { Write-WorkerLog "netsh connect devolvió código ${connectCode}: $($connectOutput -join ' ')" "WARN" }

    $deadline = (Get-Date).AddSeconds(20)
    $current = $null
    while ((Get-Date) -lt $deadline) {
        $current = Get-CurrentWiFiInfo -AdapterName $AdapterName
        if ($current.Connected -and $current.SSID -ceq $SSID -and $current.LinkHealthy) {
            if (-not $lockApplied) { $lockApplied = Set-ProfileLock -ProfileName $ProfileName -AdapterName $AdapterName }
            $message = if ($lockApplied) { "Conexión y bloqueo completados." } else { "Conexión completada; revisa los parámetros de bloqueo." }
            $logLevel = if ($lockApplied) { "SUCCESS" } else { "WARN" }
            $connectivity = Test-InternetConnectivity
            $internetOnline = [bool]$connectivity.Online
            if (-not $internetOnline) {
                $message += " Wi-Fi asociado, pero Internet no está alcanzable."
                $logLevel = "WARN"
            }
            Write-WorkerLog "Conectado a '$SSID' con IP $($current.IPv4) y gateway $($current.Gateway). $message" $logLevel
            return [pscustomobject]@{
                Success = $true; ProfileName = $ProfileName; LockApplied = $lockApplied; Current = $current
                InternetOnline = $internetOnline; InternetSource = [string]$connectivity.Source
                InternetMessage = [string]$connectivity.Message; Message = $message
            }
        }
        Start-Sleep -Milliseconds 500
    }

    $message = "Tiempo de conexión agotado."
    if ($null -ne $current -and -not [string]::IsNullOrWhiteSpace($current.Error)) { $message += " $($current.Error)" }
    Write-WorkerLog "No se completó la conexión a '$SSID' en 20 segundos. $message" "ERROR"
    return [pscustomobject]@{
        Success = $false; ProfileName = $ProfileName; LockApplied = $lockApplied; Current = $current
        InternetOnline = $false; InternetSource = ""; InternetMessage = "Conexión Wi-Fi no completada"; Message = $message
    }
}

function Invoke-WiFiRoam {
    param(
        [string]$AdapterName, [string]$CurrentSSID, [int]$CurrentSignal = 0,
        [bool]$CurrentHealthy = $true, [bool]$AllowUnknown = $true
    )

    # La conmutación automática solo usa perfiles que Windows ya conoce. Una red
    # desconocida se devuelve como solicitud de credenciales, nunca se conecta
    # ni se intenta adivinar su clave desde el worker.
    $networks = @(Get-AvailableWiFiNetworks)
    $knownCandidates = New-Object System.Collections.Generic.List[object]
    $unknownCandidates = New-Object System.Collections.Generic.List[object]
    foreach ($network in $networks) {
        $ssid = [string]$network.SSID
        if ([string]::IsNullOrWhiteSpace($ssid) -or $ssid -ceq $CurrentSSID) { continue }
        $signal = [int]$network.Signal
        try { $profileName = Find-WiFiProfile -SSID $ssid }
        catch {
            Write-WorkerLog "No se pudo consultar el perfil de '$ssid' durante el escaneo de alternativas: $($_.Exception.Message)" "WARN"
            continue
        }
        $candidate = [pscustomobject]@{
            SSID = $ssid; Signal = $signal; Auth = [string]$network.Auth
            ProfileName = [string]$profileName; HasProfile = (-not [string]::IsNullOrWhiteSpace($profileName))
        }
        if ($candidate.HasProfile) { [void]$knownCandidates.Add($candidate) }
        else { [void]$unknownCandidates.Add($candidate) }
    }

    $known = @($knownCandidates.ToArray() | Sort-Object Signal -Descending)
    $unknown = @($unknownCandidates.ToArray() | Sort-Object Signal -Descending)
    $bestUnknown = if ($unknown.Count -gt 0) { $unknown[0] } else { $null }
    $margin = if ($CurrentHealthy) { 15 } else { 0 }
    $minimumSignal = if ($CurrentHealthy) { 60 } else { 35 }
    $roamErrors = New-Object System.Collections.Generic.List[string]
    $attempts = 0
    foreach ($candidate in $known) {
        $better = ($candidate.Signal -ge ($CurrentSignal + $margin))
        if ($candidate.Signal -lt $minimumSignal -or (-not $better -and $CurrentHealthy)) { continue }
        $attempts++
        if ($attempts -gt 3) { break }
        Write-WorkerLog "Probando alternativa conocida '$($candidate.SSID)' con señal $($candidate.Signal)% frente a $CurrentSignal%." "CYAN"
        $connection = Connect-ToTarget -SSID $candidate.SSID -ProfileName $candidate.ProfileName -AdapterName $AdapterName
        $connectionInternet = Get-PayloadValue -Payload $connection -Name 'InternetOnline'
        if ($connection.Success -and $null -ne $connectionInternet -and [bool]$connectionInternet) {
            return [pscustomobject]@{
                Action = "Switch"; Success = $true; SSID = [string]$candidate.SSID
                ProfileName = [string]$candidate.ProfileName; Signal = [int]$candidate.Signal
                Current = $connection.Current; InternetOnline = $true
                InternetSource = [string](Get-PayloadValue -Payload $connection -Name 'InternetSource')
                InternetMessage = [string](Get-PayloadValue -Payload $connection -Name 'InternetMessage')
                Message = $connection.Message
            }
        }
        [void]$roamErrors.Add("$($candidate.SSID): $($connection.Message)")
    }
    if ($AllowUnknown -and $null -ne $bestUnknown) {
        $margin = if ($CurrentHealthy) { 20 } else { 10 }
        $minimumSignal = if ($CurrentHealthy) { 60 } else { 50 }
        if ($bestUnknown.Signal -ge $minimumSignal -and $bestUnknown.Signal -ge ($CurrentSignal + $margin)) {
            return [pscustomobject]@{
                Action = "Credentials"; Success = $true; Network = $bestUnknown
                Message = "Hay una red mejor sin perfil: '$($bestUnknown.SSID)'. Se requiere autorización para guardar sus credenciales."
            }
        }
    }

    if ($roamErrors.Count -gt 0) {
        return [pscustomobject]@{
            Action = "Error"; Success = $false
            Message = "No se pudo cambiar a una alternativa conocida. $($roamErrors -join ' | ')"
        }
    }
    return [pscustomobject]@{ Action = "None"; Success = $true; Message = "No hay una alternativa que cumpla el margen de señal." }
}

function Invoke-AutoWorkflow {
    param([string]$AdapterName)

    if ([string]::IsNullOrWhiteSpace($AdapterName)) {
        $adapter = Get-WiFiAdapter
        if ($null -ne $adapter) { $AdapterName = [string]$adapter.Name }
    }
    if ([string]::IsNullOrWhiteSpace($AdapterName)) { throw "No se detectó un adaptador Wi-Fi físico." }

    $networks = @(Get-AvailableWiFiNetworks)
    if ($networks.Count -eq 0) {
        return [pscustomobject]@{ Success = $false; Networks = @(); Message = "No se encontraron redes Wi-Fi visibles." }
    }

    # Solo se proponen redes que Windows pueda conectar sin pedir credenciales
    # interactivas. La señal más alta tiene prioridad; se prueban las demás si
    # la mejor no completa una conexión con IP y gateway válidos.
    $candidates = New-Object System.Collections.Generic.List[object]
    foreach ($network in $networks) {
        $ssid = [string]$network.SSID
        if ([string]::IsNullOrWhiteSpace($ssid)) { continue }
        try { $profileName = Find-WiFiProfile -SSID $ssid }
        catch {
            Write-WorkerLog "No se pudo consultar el perfil de '$ssid': $($_.Exception.Message)" "WARN"
            continue
        }
        if ([string]::IsNullOrWhiteSpace($profileName)) { continue }
        [void]$candidates.Add([pscustomobject]@{
            SSID = $ssid; ProfileName = [string]$profileName; Signal = [int]$network.Signal
        })
    }
    if ($candidates.Count -eq 0) {
        return [pscustomobject]@{
            Success = $false; Networks = $networks
            Message = "Hay redes visibles, pero ninguna tiene un perfil guardado. Conéctate una vez desde Windows y repite el proceso."
        }
    }

    $orderedCandidates = @($candidates.ToArray() | Sort-Object -Property Signal -Descending)
    $errors = New-Object System.Collections.Generic.List[string]
    foreach ($candidate in $orderedCandidates) {
        Write-WorkerLog "Probando automáticamente '$($candidate.SSID)' (señal $($candidate.Signal)%)." "CYAN"
        $connection = Connect-ToTarget -SSID $candidate.SSID -ProfileName $candidate.ProfileName -AdapterName $AdapterName
        if (-not $connection.Success) {
            [void]$errors.Add("$($candidate.SSID): $($connection.Message)")
            continue
        }
        $connectionInternet = Get-PayloadValue -Payload $connection -Name 'InternetOnline'
        $internetOnline = ($null -ne $connectionInternet -and [bool]$connectionInternet)
        if (-not $internetOnline) {
            # Wi-Fi y Internet son estados independientes. Un enlace asociado
            # debe permitir iniciar la vigilancia aunque HTTP esté caído.
            Write-WorkerLog "Wi-Fi asociado a '$($candidate.SSID)', pero Internet no está confirmado." "WARN"
        }

        $optimization = $null
        $optimizationError = $null
        try { $optimization = Invoke-Optimization -AdapterName $AdapterName }
        catch {
            $optimizationError = $_.Exception.Message
            Write-WorkerLog "La conexión funcionó, pero la optimización no se completó: $optimizationError" "WARN"
        }
        $message = "Conexión automática completada en '$($candidate.SSID)'."
        if (-not $internetOnline) { $message += " Wi-Fi asociado, pero Internet no está confirmado." }
        if ($null -ne $optimizationError) { $message += " Optimización pendiente: $optimizationError" }
        return [pscustomobject]@{
            Success = $true; SSID = [string]$candidate.SSID; ProfileName = [string]$candidate.ProfileName
            AdapterName = [string]$AdapterName; Signal = [int]$candidate.Signal
            LockApplied = [bool]$connection.LockApplied; Current = $connection.Current
            InternetOnline = $internetOnline
            InternetSource = [string](Get-PayloadValue -Payload $connection -Name 'InternetSource')
            InternetMessage = [string](Get-PayloadValue -Payload $connection -Name 'InternetMessage')
            Optimization = $optimization; OptimizationError = $optimizationError
            Networks = $networks; Message = $message
        }
    }

    return [pscustomobject]@{
        Success = $false; Networks = $networks
        Message = "No se pudo conectar automáticamente a ninguna red con perfil. $($errors -join ' | ')"
    }
}

function Get-VPNAdapters {
    $list = New-Object System.Collections.Generic.List[object]
    $adapters = @(Get-NetAdapter -ErrorAction SilentlyContinue)
    foreach ($adapter in $adapters) {
        $text = "$($adapter.Name) $($adapter.InterfaceDescription)"
        $knownVPN = $text -match 'TAP-Windows|OpenVPN|Wintun|WireGuard|SoftEther|AnyConnect|GlobalProtect|FortiClient|Pulse Secure|Juniper|NordLynx'
        # DCO solo cuenta si también identifica VPN; evita falsos positivos genéricos.
        $dcoVPN = ($text -match '\bDCO\b') -and ($text -match 'VPN|OpenVPN')
        if ($knownVPN -or $dcoVPN) { [void]$list.Add($adapter) }
    }
    return $list.ToArray()
}

function Get-ActiveVPNInterface {
    $vpn = @(Get-VPNAdapters | Where-Object { $_.Status -eq "Up" } | Select-Object -First 1)
    if ($vpn.Count -gt 0) { return $vpn[0] }
    return $null
}

function Get-VPNEndpointDetails {
    param([object]$Adapter)

    $details = [pscustomobject]@{ Server = ""; LocalIP = ""; Description = "" }
    if ($null -eq $Adapter) { return $details }
    $details.Description = [string]$Adapter.InterfaceDescription
    try {
        $vpnAddress = Get-NetIPAddress -InterfaceIndex $Adapter.InterfaceIndex -ErrorAction SilentlyContinue |
            Where-Object {
                $_.AddressFamily -eq 'IPv4' -and $_.IPAddress -ne '0.0.0.0' -and
                $_.IPAddress -ne '127.0.0.1' -and $_.IPAddress -notlike '169.254.*'
            } | Select-Object -First 1
        if ($null -ne $vpnAddress) { $details.LocalIP = [string]$vpnAddress.IPAddress }
    }
    catch { }

    # OpenVPN/WireGuard y otros clientes pueden tener el túnel en un proceso de
    # servicio, no en la ventana gráfica. Buscamos un endpoint remoto solo en
    # esos procesos; si Windows no lo expone, devolvemos una cadena vacía.
    $processIds = @()
    try {
        $vpnProcesses = Get-CimInstance Win32_Process -ErrorAction SilentlyContinue |
            Where-Object { $_.Name -match '(?i)openvpn|ovpnagent|wireguard|wg-quic|softether|anyconnect|globalprotect|forticlient|pulse|nordvpn' }
        $processIds = @($vpnProcesses | ForEach-Object { [int]$_.ProcessId })
    }
    catch { }
    if ($processIds.Count -eq 0) { return $details }

    $connections = @()
    try { $connections += @(Get-NetTCPConnection -OwningProcess $processIds -ErrorAction SilentlyContinue) } catch { }
    try {
        if (Get-Command Get-NetUDPConnection -ErrorAction SilentlyContinue) {
            $connections += @(Get-NetUDPConnection -OwningProcess $processIds -ErrorAction SilentlyContinue)
        }
    }
    catch { }
    $remote = $connections | Where-Object {
        $null -ne $_.RemoteAddress -and
        $_.RemoteAddress -ne '0.0.0.0' -and $_.RemoteAddress -ne '::' -and
        $_.RemoteAddress -ne '127.0.0.1' -and $_.RemoteAddress -ne '::1' -and
        [int]$_.RemotePort -gt 0
    } | Select-Object -First 1
    if ($null -ne $remote) {
        $address = [string]$remote.RemoteAddress
        if ($address.Contains(':')) { $address = "[$address]" }
        $details.Server = ("{0}:{1}" -f $address, [int]$remote.RemotePort)
    }
    return $details
}

function Get-LinkStatistics {
    param([string]$AdapterName, [object]$Adapter = $null)
    # Si el llamador ya tiene el objeto de adaptador (por ejemplo, la vigilancia
    # que acaba de leer Get-NetAdapter), se reutiliza para no repetir la consulta CIM.
    $adapter = $Adapter
    if ($null -eq $adapter) {
        $adapter = Get-NetAdapter -Name $AdapterName -ErrorAction SilentlyContinue | Select-Object -First 1
    }
    $stats = $null
    if ($null -ne $adapter) {
        try {
            # El pipeline usa el InterfaceIndex del adaptador ya seleccionado;
            # evita depender de una resolución ambigua del nombre localizado.
            $stats = $adapter | Get-NetAdapterStatistics -ErrorAction SilentlyContinue | Select-Object -First 1
        }
        catch { $stats = $null }
    }
    if ($null -eq $stats) {
        try { $stats = Get-NetAdapterStatistics -Name $AdapterName -ErrorAction SilentlyContinue | Select-Object -First 1 } catch { $stats = $null }
    }
    $linkMbps = 0.0
    if ($null -ne $adapter) {
        $match = [regex]::Match([string]$adapter.LinkSpeed, '(\d+(?:[.,]\d+)?)')
        if ($match.Success) {
            $linkText = $match.Groups[1].Value.Replace(',', '.')
            $linkMbps = [double]::Parse($linkText, [Globalization.CultureInfo]::InvariantCulture)
        }
    }
    $receivedValue = Get-PayloadValue -Payload $stats -Name 'ReceivedBytes'
    $sentValue = Get-PayloadValue -Payload $stats -Name 'SentBytes'
    $statsAvailable = ($null -ne $receivedValue -and $null -ne $sentValue)
    $received = [long]0
    $sent = [long]0
    if ($statsAvailable) {
        $received = [long]$receivedValue
        $sent = [long]$sentValue
    }
    return [pscustomobject]@{
        LinkMbps = $linkMbps; RxBytes = $received; TxBytes = $sent; Timestamp = [DateTime]::UtcNow
        StatsAvailable = $statsAvailable
    }
}

function Convert-MbpsToKBps {
    param([double]$Mbps)
    if ($Mbps -le 0 -or [double]::IsNaN($Mbps) -or [double]::IsInfinity($Mbps)) { return 0.0 }
    # 1 Mbps = 1.000.000 bits/s; KB/s aquí significa KiB/s (1.024 bytes).
    return ($Mbps * 1000000.0 / 8.0) / 1024.0
}

function Get-AdapterRateDelta {
    param([object]$Current, [object]$Previous)
    $rxMbps = 0.0
    $txMbps = 0.0
    $valid = $false
    $counterReset = $false
    $currentAvailable = ($null -ne $Current -and [bool](Get-PayloadValue -Payload $Current -Name 'StatsAvailable'))
    $previousAvailable = ($null -ne $Previous -and [bool](Get-PayloadValue -Payload $Previous -Name 'StatsAvailable'))
    if ($currentAvailable -and $previousAvailable) {
        $elapsed = ($Current.Timestamp - $Previous.Timestamp).TotalSeconds
        if ($elapsed -gt 0) {
            $rxBytesDelta = ([double]$Current.RxBytes) - ([double]$Previous.RxBytes)
            $txBytesDelta = ([double]$Current.TxBytes) - ([double]$Previous.TxBytes)
            if ($rxBytesDelta -ge 0 -and $txBytesDelta -ge 0) {
                $rxMbps = ($rxBytesDelta * 8.0 / [double]$elapsed) / 1000000.0
                $txMbps = ($txBytesDelta * 8.0 / [double]$elapsed) / 1000000.0
                $valid = $true
            }
            else {
                # Un contador reiniciado no es una tasa negativa ni una muestra válida.
                $counterReset = $true
            }
        }
    }
    return [pscustomobject]@{
        RxMbps = $rxMbps; TxMbps = $txMbps; Valid = $valid; CounterReset = $counterReset
    }
}

function Test-InternetConnectivity {
    # Asociar Wi-Fi no demuestra salida a Internet. Estas respuestas públicas
    # se comprueban en el worker, nunca en el hilo de Windows Forms.
    try { [System.Net.ServicePointManager]::SecurityProtocol = [System.Net.SecurityProtocolType]::Tls12 } catch { }
    $endpoints = @(
        [pscustomobject]@{ Url = "https://connectivitycheck.gstatic.com/generate_204"; Kind = "204" },
        [pscustomobject]@{ Url = "https://www.msftconnecttest.com/connecttest.txt"; Kind = "text" }
    )
    $errors = New-Object System.Collections.Generic.List[string]
    foreach ($endpoint in $endpoints) {
        $request = $null
        $response = $null
        $reader = $null
        try {
            $request = [System.Net.HttpWebRequest]::Create([string]$endpoint.Url)
            $request.Method = "GET"
            $request.Timeout = 3000
            $request.ReadWriteTimeout = 3000
            $request.AllowAutoRedirect = $false
            $request.UserAgent = "WiFi-VPN-Shield/4.0"
            $response = $request.GetResponse()
            $statusCode = [int]$response.StatusCode
            if ($statusCode -eq 204 -and $endpoint.Kind -eq "204") {
                return [pscustomobject]@{
                    Online = $true; Source = [string]$endpoint.Url
                    Message = "Internet alcanzable"; CheckedAt = [DateTime]::UtcNow
                }
            }
            if ($statusCode -eq 200 -and $endpoint.Kind -eq "text") {
                $reader = New-Object System.IO.StreamReader($response.GetResponseStream())
                $buffer = New-Object char[] 128
                $read = $reader.Read($buffer, 0, $buffer.Length)
                $body = if ($read -gt 0) { [string]::new($buffer, 0, $read) } else { "" }
                if ($body -match 'Microsoft Connect Test') {
                    return [pscustomobject]@{
                        Online = $true; Source = [string]$endpoint.Url
                        Message = "Internet alcanzable"; CheckedAt = [DateTime]::UtcNow
                    }
                }
                [void]$errors.Add("$($endpoint.Url) -> respuesta no esperada")
            }
            else {
                [void]$errors.Add("$($endpoint.Url) -> HTTP $statusCode")
            }
        }
        catch {
            $errorText = [string]$_.Exception.Message
            try {
                $webException = $_.Exception -as [System.Net.WebException]
                if ($null -ne $webException -and $null -ne $webException.Response) {
                    $errorStatus = [int]$webException.Response.StatusCode
                    $errorText += " (HTTP $errorStatus)"
                    if ($null -eq $response) { $webException.Response.Dispose() }
                }
            }
            catch { }
            [void]$errors.Add("$($endpoint.Url) -> $errorText")
        }
        finally {
            if ($null -ne $reader) { $reader.Dispose() }
            if ($null -ne $response) { $response.Dispose() }
        }
    }
    $message = "No se pudo confirmar acceso a Internet"
    if ($errors.Count -gt 0) { $message += ". Detalle: $($errors.ToArray() -join ' | ')" }
    return [pscustomobject]@{
        Online = $false; Source = ""; Message = $message
        CheckedAt = [DateTime]::UtcNow
    }
}

function Get-RegistrySnapshot {
    param([string]$Path, [string]$Name)
    $keyExists = Test-Path -Path $Path
    $snapshot = [pscustomobject]@{
        Path = $Path; Name = $Name; KeyExists = [bool]$keyExists
        Exists = $false; Value = $null; ValueKind = $null
    }
    if (-not $keyExists) { return $snapshot }

    $property = Get-ItemProperty -Path $Path -Name $Name -ErrorAction SilentlyContinue
    if ($null -ne $property -and $null -ne $property.PSObject.Properties[$Name]) {
        $snapshot.Exists = $true
        $snapshot.Value = $property.$Name
        $key = Get-Item -Path $Path -ErrorAction SilentlyContinue
        if ($null -ne $key) { $snapshot.ValueKind = [string]$key.GetValueKind($Name) }
    }
    return $snapshot
}

function New-RegistryPlan {
    param([string]$Path, [string]$Name, [object]$Value, [string]$Kind = "DWord")
    $snapshot = Get-RegistrySnapshot -Path $Path -Name $Name
    if ($snapshot.Exists -and ([string]$snapshot.Value -eq [string]$Value)) { return $null }
    return [pscustomobject]@{ Snapshot = $snapshot; Path = $Path; Name = $Name; TargetValue = $Value; TargetKind = $Kind }
}

function Write-RegistryValue {
    param([string]$Path, [string]$Name, [object]$Value, [string]$Kind = "DWord")
    [void](New-Item -Path $Path -Force -ErrorAction Stop)
    New-ItemProperty -Path $Path -Name $Name -Value $Value -PropertyType $Kind -Force -ErrorAction Stop | Out-Null
}

function Restore-RegistrySnapshot {
    param([object]$Snapshot)
    try {
        if ($Snapshot.Exists) {
            $kind = if ([string]::IsNullOrWhiteSpace($Snapshot.ValueKind)) { "String" } else { [string]$Snapshot.ValueKind }
            Write-RegistryValue -Path $Snapshot.Path -Name $Snapshot.Name -Value $Snapshot.Value -Kind $kind
        }
        elseif (Test-Path -Path $Snapshot.Path) {
            Remove-ItemProperty -Path $Snapshot.Path -Name $Snapshot.Name -ErrorAction SilentlyContinue
        }
        return $true
    }
    catch {
        Write-WorkerLog "No se pudo restaurar $($Snapshot.Path)\$($Snapshot.Name): $($_.Exception.Message)" "WARN"
        return $false
    }
}

function Get-AdvancedTarget {
    param([string]$Name, [string]$Keyword)
    # No se fuerza Band Selection a 5G Only: se conserva su valor para no eliminar el fallback 2.4 GHz.
    $text = "$Name $Keyword"
    if ($text -match '(?i)mimo.*power|smps') { return "No SMPS" }
    if ($text -match '(?i)transmit.*power|potencia.*transmisi') { return "Highest" }
    if ($text -match '(?i)preferred.*band|band.*preferida') { return "Prefer 5GHz" }
    if ($text -match '(?i)channel.*(width|bandwidth).*5|ancho.*canal.*5|5.*channel.*(width|bandwidth)|5.*bandwidth') { return "80MHz" }
    if ($text -match '(?i)u-apsd|apsd') { return "Disabled" }
    if ($text -match '(?i)target.*wake|twt') { return "Disabled" }
    if ($text -match '(?i)packet.*coalesc|coalesc') { return "Disabled" }
    if ($text -match '(?i)roam|itiner') { return "Lowest" }
    if ($text -match '(?i)power.*save|ahorro.*energ|energy.*save') { return "Disabled" }
    return $null
}

function Resolve-AdvancedValue {
    param([object]$Property, [string]$Target)
    $valid = @($Property.ValidDisplayValues)
    if ($valid.Count -eq 1 -and $valid[0] -is [string] -and $valid[0] -match '[;,]') {
        $valid = @($valid[0] -split '[;,]')
    }
    if ($valid.Count -eq 0) { return $null }

    $match = $valid | Where-Object { ([string]$_).Trim() -eq $Target } | Select-Object -First 1
    if ($null -ne $match) { return ([string]$match).Trim() }

    $pattern = $null
    if ($Target -eq "Highest") { $pattern = '(?i)highest|max|maximum|100|m[aá]xim' }
    elseif ($Target -eq "Prefer 5GHz") { $pattern = '(?i)prefer.*5\s*ghz|5\s*ghz.*prefer' }
    elseif ($Target -eq "80MHz") { $pattern = '(?i)^80\s*MHz$|^80$' }
    elseif ($Target -eq "No SMPS") { $pattern = '(?i)no\s*smps|smps.*disab|disab.*smps' }
    elseif ($Target -eq "Disabled") { $pattern = '(?i)disab|off|none|no\s*power\s*save|maximum performance|m[aá]xima rendimiento|^0$' }
    elseif ($Target -eq "Lowest") { $pattern = '(?i)lowest|^low$|min|minimum|m[ií]nim|^1$' }
    if ($null -ne $pattern) {
        $match = $valid | Where-Object { ([string]$_).Trim() -match $pattern } | Select-Object -First 1
        if ($null -ne $match) { return ([string]$match).Trim() }
    }
    if ($Target -eq "No SMPS") {
        $match = $valid | Where-Object { ([string]$_).Trim() -match '(?i)^disabled$|^off$' } | Select-Object -First 1
        if ($null -ne $match) { return ([string]$match).Trim() }
    }
    return $null
}

function Get-AdvancedPropertyPlan {
    param([string]$AdapterName)
    $plan = New-Object System.Collections.Generic.List[object]
    $properties = @(Get-NetAdapterAdvancedProperty -Name $AdapterName -ErrorAction Stop)
    foreach ($property in $properties) {
        $target = Get-AdvancedTarget -Name $property.DisplayName -Keyword $property.RegistryKeyword
        if ([string]::IsNullOrWhiteSpace($target)) { continue }
        $value = Resolve-AdvancedValue -Property $property -Target $target
        if ([string]::IsNullOrWhiteSpace($value)) { continue }
        if ([string]$property.DisplayValue -eq $value) { continue }
        [void]$plan.Add([pscustomobject]@{
            DisplayName = [string]$property.DisplayName
            RegistryKeyword = [string]$property.RegistryKeyword
            OldDisplayValue = [string]$property.DisplayValue
            OldRegistryValue = $property.RegistryValue
            TargetValue = $value
        })
    }
    return $plan.ToArray()
}

function Get-PowerPlanSnapshot {
    $subGroup = '19cbb8fa-5279-450e-9fac-8a3d5fedd0c1'
    $setting = '12bbebe6-58d6-4636-95bb-3217ef867c1a'
    $activeRaw = & powercfg /getactivescheme 2>&1 | Out-String
    if ($LASTEXITCODE -ne 0) { throw "powercfg /getactivescheme devolvió ${LASTEXITCODE}: $activeRaw" }

    $activeGuid = $null
    $guidMatches = [regex]::Matches($activeRaw, '[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}')
    if ($guidMatches.Count -gt 0) { $activeGuid = $guidMatches[$guidMatches.Count - 1].Value }
    if ([string]::IsNullOrWhiteSpace($activeGuid)) {
        Write-WorkerLog "No se pudo identificar el esquema de energía activo: $($activeRaw.Trim())" "WARN"
        return $null
    }

    $queryRaw = & powercfg /query SCHEME_CURRENT $subGroup $setting 2>&1 | Out-String
    if ($LASTEXITCODE -ne 0) { throw "powercfg /query devolvió ${LASTEXITCODE}: $queryRaw" }
    $ac = $null
    $dc = $null
    foreach ($line in ($queryRaw -split "`r?`n")) {
        $parts = @($line -split ':', 2)
        if ($parts.Count -ne 2) { continue }
        $label = $parts[0].Trim()
        $valueText = $parts[1].Trim()
        $valueMatch = [regex]::Match($valueText, '^(0x[0-9a-fA-F]+|\d+)$', [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)
        if (-not $valueMatch.Success) { continue }
        $value = if ($valueMatch.Groups[1].Value -match '(?i)^0x') {
            [Convert]::ToInt32($valueMatch.Groups[1].Value.Substring(2), 16)
        }
        else { [int]$valueMatch.Groups[1].Value }
        # powercfg puede traducir las etiquetas; se admiten AC/DC y sus
        # equivalentes en español sin depender de la frase completa.
        if ($label -match '(?i)(?:\bAC\b|corriente\s+alterna)') { $ac = $value }
        elseif ($label -match '(?i)(?:\bDC\b|corriente\s+continua)') { $dc = $value }
    }
    if ($null -eq $ac -or $null -eq $dc) {
        Write-WorkerLog "No se pudieron interpretar los valores AC/DC de powercfg. Salida: $($queryRaw.Trim())" "WARN"
        return $null
    }
    return [pscustomobject]@{ SubGroup = $subGroup; Setting = $setting; Ac = $ac; Dc = $dc; ActiveSchemeGuid = $activeGuid }
}

function Get-TcpGlobalState {
    $raw = & netsh int tcp show global 2>&1 | Out-String
    $raw = Repair-NetshText -Text $raw
    $state = @{}
    foreach ($line in ($raw -split "`r?`n")) {
        if ($line -notmatch ':') { continue }
        $parts = $line -split ':', 2
        $label = $parts[0].Trim()
        $value = $parts[1].Trim()
        if ($label -match '(?i)auto.?tuning|ajuste autom') { $state['AutotuningLevel'] = $value }
        elseif ($label -match '(?i)^timestamps$') { $state['Timestamps'] = $value }
        elseif ($label -match '(?i)rss|escalado lateral|receive[- ]side scaling|receive side scaling') { $state['Rss'] = $value }
        elseif ($label -match '(?i)direct cache|acceso directo') { $state['Dca'] = $value }
    }
    return $state
}

function Convert-TcpValue {
    param([string]$Value, [string]$Kind)
    $text = $Value.Trim().ToLowerInvariant()
    if ($Kind -eq 'AutotuningLevel') {
        if ($text -match 'normal') { return 'normal' }
        if ($text -match 'restricted') { return 'restricted' }
        if ($text -match 'disabled|deshabil') { return 'disabled' }
    }
    else {
        # Comprobar deshabilitado antes que habilitado para no confundir "deshabilitado".
        if ($text -match 'disabled|deshabil|inactivo') { return 'disabled' }
        if ($text -match 'enabled|habilitado|activo') { return 'enabled' }
    }
    return $null
}

function Get-TcpSettingPlan {
    $state = Get-TcpGlobalState
    $plan = New-Object System.Collections.Generic.List[object]
    $targets = @(
        @{ Key = 'AutotuningLevel'; Parameter = 'autotuninglevel'; Target = 'normal' },
        @{ Key = 'Timestamps'; Parameter = 'timestamps'; Target = 'enabled' },
        @{ Key = 'Rss'; Parameter = 'rss'; Target = 'enabled' },
        @{ Key = 'Dca'; Parameter = 'dca'; Target = 'enabled' }
    )
    foreach ($target in $targets) {
        if (-not $state.ContainsKey($target.Key)) { continue }
        $current = Convert-TcpValue -Value $state[$target.Key] -Kind $target.Key
        if ([string]::IsNullOrWhiteSpace($current)) {
            Write-WorkerLog "No se pudo interpretar el valor TCP '$($target.Key)'; se omite ese cambio." "WARN"
            continue
        }
        if ($current -eq $target.Target) { continue }
        [void]$plan.Add([pscustomobject]@{
            Key = $target.Key; Parameter = $target.Parameter; OldValue = $current; TargetValue = $target.Target
        })
    }
    return $plan.ToArray()
}

function Get-BackupDirectory {
    $root = $env:LOCALAPPDATA
    if ([string]::IsNullOrWhiteSpace($root)) { $root = Join-Path $env:USERPROFILE 'AppData\Local' }
    return Join-Path $root 'WiFi-VPN-Shield'
}

function Invoke-Optimization {
    param([string]$AdapterName)

    if ([string]::IsNullOrWhiteSpace($AdapterName)) {
        $adapter = Get-WiFiAdapter
        if ($null -ne $adapter) { $AdapterName = [string]$adapter.Name }
    }
    if ([string]::IsNullOrWhiteSpace($AdapterName)) { throw "No se detectó un adaptador Wi-Fi físico." }

    $adapter = Get-NetAdapter -Name $AdapterName -ErrorAction SilentlyContinue
    $description = if ($null -ne $adapter) { [string]$adapter.InterfaceDescription } else { "" }
    $advanced = @()
    try { $advanced = @(Get-AdvancedPropertyPlan -AdapterName $AdapterName) }
    catch { Write-WorkerLog "No se pudieron leer las propiedades avanzadas; se continuarán con los demás ajustes: $($_.Exception.Message)" "WARN" }
    $registryPlans = New-Object System.Collections.Generic.List[object]

    # PnPCapabilities solo si la clave corresponde exactamente al adaptador detectado.
    $classKey = 'HKLM:\SYSTEM\CurrentControlSet\Control\Class\{4d36e972-e325-11ce-bfc1-08002be10318}'
    $adapterKey = $null
    $classEntries = @(Get-ChildItem -Path $classKey -ErrorAction SilentlyContinue)
    foreach ($entry in $classEntries) {
        $driverProperty = Get-ItemProperty -Path $entry.PSPath -Name 'DriverDesc' -ErrorAction SilentlyContinue
        if ($null -eq $driverProperty -or [string]::IsNullOrWhiteSpace($driverProperty.DriverDesc)) { continue }
        if ($driverProperty.DriverDesc -eq $description -or ($description -ne "" -and $driverProperty.DriverDesc -match [regex]::Escape($description))) {
            $adapterKey = $entry.PSPath
            break
        }
    }
    if ($null -eq $adapterKey -and $description -match 'MT7921') {
        foreach ($entry in $classEntries) {
            $driverProperty = Get-ItemProperty -Path $entry.PSPath -Name 'DriverDesc' -ErrorAction SilentlyContinue
            if ($null -ne $driverProperty -and $driverProperty.DriverDesc -match 'MediaTek.*MT7921|MT7921.*MediaTek') {
                $adapterKey = $entry.PSPath
                break
            }
        }
    }
    if ($null -ne $adapterKey) {
        $plan = New-RegistryPlan -Path $adapterKey -Name 'PnPCapabilities' -Value 24 -Kind 'DWord'
        if ($null -ne $plan) { [void]$registryPlans.Add($plan) }
    }
    else {
        Write-WorkerLog "No se localizó la clave PnP exacta del adaptador; PnPCapabilities se omite." "WARN"
    }

    # Wi-Fi Sense/OEM solo si la clave ya existe; no se crean claves ineficaces en Windows 11.
    $wcmKey = 'HKLM:\SOFTWARE\Microsoft\WcmSvc\wifinetworkmanager\config'
    if (Test-Path -Path $wcmKey) {
        foreach ($name in @('AutoConnectAllowedOEM', 'WiFiSenseAllowed')) {
            $plan = New-RegistryPlan -Path $wcmKey -Name $name -Value 0 -Kind 'DWord'
            if ($null -ne $plan) { [void]$registryPlans.Add($plan) }
        }
    }
    else {
        Write-WorkerLog "La clave Wi-Fi Sense/OEM no existe; se omite ese ajuste." "INFO"
    }

    $tcpKey = 'HKLM:\SYSTEM\CurrentControlSet\Services\Tcpip\Parameters'
    foreach ($item in @(@{ Name = 'KeepAliveTime'; Value = 300000 }, @{ Name = 'KeepAliveInterval'; Value = 1000 })) {
        $plan = New-RegistryPlan -Path $tcpKey -Name $item.Name -Value $item.Value -Kind 'DWord'
        if ($null -ne $plan) { [void]$registryPlans.Add($plan) }
    }

    $qosKey = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\Psched'
    $qosPlan = New-RegistryPlan -Path $qosKey -Name 'NonBestEffortLimit' -Value 0 -Kind 'DWord'
    if ($null -ne $qosPlan) { [void]$registryPlans.Add($qosPlan) }

    $powerPlan = $null
    try { $powerPlan = Get-PowerPlanSnapshot }
    catch { Write-WorkerLog "No se pudo leer el plan de energía; se omite: $($_.Exception.Message)" "WARN" }
    if ($null -eq $powerPlan) { Write-WorkerLog "No se pudieron leer los índices AC/DC del plan; se omite ese cambio." "WARN" }

    $tcpPlan = @()
    try { $tcpPlan = @(Get-TcpSettingPlan) }
    catch { Write-WorkerLog "No se pudo leer la configuración TCP global; se omiten esos cambios: $($_.Exception.Message)" "WARN" }
    $servicePlan = $null
    $wlanService = Get-Service -Name WlanSvc -ErrorAction SilentlyContinue
    if ($null -ne $wlanService -and ($wlanService.StartType -ne 'Automatic' -or $wlanService.Status -ne 'Running')) {
        $servicePlan = [pscustomobject]@{ StartType = [string]$wlanService.StartType; Status = [string]$wlanService.Status }
    }

    $changeCount = $advanced.Count + $registryPlans.Count + $tcpPlan.Count
    if ($null -ne $powerPlan -and ($powerPlan.Ac -ne 0 -or $powerPlan.Dc -ne 0)) { $changeCount++ }
    if ($null -ne $servicePlan) { $changeCount++ }
    if ($changeCount -eq 0) {
        Write-WorkerLog "Los ajustes equilibrados ya están aplicados; no fue necesario modificar nada." "INFO"
        return [pscustomobject]@{ Changed = $false; BackupPath = $null; WarningCount = 0; Message = "No hubo cambios." }
    }

    $backup = [pscustomobject]@{
        Version = 1
        Created = (Get-Date).ToString('o')
        AdapterName = $AdapterName
        AdapterDescription = $description
        AdvancedProperties = @($advanced)
        RegistryValues = @($registryPlans.ToArray())
        PowerPlan = $powerPlan
        TcpSettings = @($tcpPlan)
        Service = $servicePlan
    }

    $backupDirectory = Get-BackupDirectory
    [void](New-Item -ItemType Directory -Path $backupDirectory -Force -ErrorAction Stop)
    $backupPath = Join-Path $backupDirectory ("backup-{0}.json" -f (Get-Date -Format 'yyyyMMdd_HHmmss'))
    $latestPath = Join-Path $backupDirectory 'latest.json'
    $json = $backup | ConvertTo-Json -Depth 8
    $utf8 = New-Object System.Text.UTF8Encoding($true)
    $hadLatest = Test-Path -Path $latestPath
    # La copia se escribe antes de cualquier cambio; si falla, no se aplica nada.
    [System.IO.File]::WriteAllText($backupPath, $json, $utf8)
    if (-not $hadLatest) {
        [System.IO.File]::WriteAllText($latestPath, $json, $utf8)
        Write-WorkerLog "Copia original creada en: $backupPath" "CYAN"
    }
    else {
        # No sobrescribir latest.json: así una optimización repetida no pierde la línea base original.
        Write-WorkerLog "Nueva copia creada en: $backupPath; se conservó latest.json como línea base original." "CYAN"
    }

    $warningCount = 0
    foreach ($item in $advanced) {
        try {
            Set-NetAdapterAdvancedProperty -Name $AdapterName -DisplayName $item.DisplayName -DisplayValue $item.TargetValue -ErrorAction Stop | Out-Null
            Write-WorkerLog "Adaptador: $($item.DisplayName) = $($item.TargetValue)" "SUCCESS"
        }
        catch {
            $warningCount++
            Write-WorkerLog "No se pudo cambiar $($item.DisplayName): $($_.Exception.Message)" "WARN"
        }
    }

    foreach ($item in $registryPlans.ToArray()) {
        try {
            Write-RegistryValue -Path $item.Path -Name $item.Name -Value $item.TargetValue -Kind $item.TargetKind
            Write-WorkerLog "Registro: $($item.Name) = $($item.TargetValue)" "SUCCESS"
        }
        catch {
            $warningCount++
            Write-WorkerLog "No se pudo cambiar $($item.Name): $($_.Exception.Message)" "WARN"
        }
    }

    if ($null -ne $powerPlan -and ($powerPlan.Ac -ne 0 -or $powerPlan.Dc -ne 0)) {
        try {
            & powercfg /setacvalueindex SCHEME_CURRENT $powerPlan.SubGroup $powerPlan.Setting 0 2>&1 | Out-Null
            if ($LASTEXITCODE -ne 0) { throw "powercfg AC devolvió $LASTEXITCODE" }
            & powercfg /setdcvalueindex SCHEME_CURRENT $powerPlan.SubGroup $powerPlan.Setting 0 2>&1 | Out-Null
            if ($LASTEXITCODE -ne 0) { throw "powercfg DC devolvió $LASTEXITCODE" }
            & powercfg /setactive SCHEME_CURRENT 2>&1 | Out-Null
            if ($LASTEXITCODE -ne 0) { throw "powercfg setactive devolvió $LASTEXITCODE" }
            Write-WorkerLog "Plan de energía: máximo rendimiento en AC y DC." "SUCCESS"
        }
        catch {
            $warningCount++
            Write-WorkerLog "No se pudo aplicar el plan de energía: $($_.Exception.Message)" "WARN"
        }
    }

    foreach ($item in $tcpPlan) {
        $output = & netsh int tcp set global "$($item.Parameter)=$($item.TargetValue)" 2>&1
        if ($LASTEXITCODE -ne 0) {
            $warningCount++
            Write-WorkerLog "No se pudo cambiar TCP $($item.Parameter): $($output -join ' ')" "WARN"
        }
        else { Write-WorkerLog "TCP $($item.Parameter) = $($item.TargetValue)" "SUCCESS" }
    }

    if ($null -ne $servicePlan) {
        try {
            $currentService = Get-Service -Name WlanSvc -ErrorAction Stop
            if ($currentService.StartType -ne 'Automatic') { Set-Service -Name WlanSvc -StartupType Automatic -ErrorAction Stop }
            $currentService = Get-Service -Name WlanSvc -ErrorAction Stop
            if ($currentService.Status -ne 'Running') { Start-Service -Name WlanSvc -ErrorAction Stop }
            Write-WorkerLog "WlanSvc configurado como automático y en ejecución." "SUCCESS"
        }
        catch {
            $warningCount++
            Write-WorkerLog "No se pudo ajustar WlanSvc: $($_.Exception.Message)" "WARN"
        }
    }

    Write-WorkerLog "Optimización aplicada. Reinicia el equipo si Windows solicita consolidar cambios de registro o adaptador." "INFO"
    return [pscustomobject]@{
        Changed = $true; BackupPath = $backupPath; AdvancedCount = $advanced.Count
        RegistryCount = $registryPlans.Count; TcpCount = $tcpPlan.Count; WarningCount = $warningCount
        Message = "Optimización equilibrada aplicada."
    }
}

function Invoke-Restore {
    $latestPath = Join-Path (Get-BackupDirectory) 'latest.json'
    if (-not (Test-Path -Path $latestPath)) { throw "No hay una copia de seguridad disponible en $latestPath" }
    $backup = Get-Content -Path $latestPath -Raw -ErrorAction Stop | ConvertFrom-Json

    $adapterName = [string]$backup.AdapterName
    $adapter = Get-NetAdapter -Name $adapterName -ErrorAction SilentlyContinue
    if ($null -eq $adapter -and -not [string]::IsNullOrWhiteSpace($backup.AdapterDescription)) {
        $candidate = Get-WiFiAdapter
        if ($null -ne $candidate -and $candidate.InterfaceDescription -eq $backup.AdapterDescription) { $adapter = $candidate }
    }

    if ($null -ne $backup.AdvancedProperties) {
        if ($null -eq $adapter) {
            Write-WorkerLog "No se encontró el adaptador guardado; las propiedades avanzadas no se pueden restaurar." "WARN"
        }
        else {
            foreach ($item in $backup.AdvancedProperties) {
                try {
                    Set-NetAdapterAdvancedProperty -Name $adapter.Name -DisplayName $item.DisplayName -DisplayValue ([string]$item.OldDisplayValue) -ErrorAction Stop | Out-Null
                    Write-WorkerLog "Restaurado $($item.DisplayName) = $($item.OldDisplayValue)" "SUCCESS"
                }
                catch { Write-WorkerLog "No se pudo restaurar $($item.DisplayName): $($_.Exception.Message)" "WARN" }
            }
        }
    }

    if ($null -ne $backup.RegistryValues) {
        foreach ($item in $backup.RegistryValues) {
            if ($null -ne $item -and $null -ne $item.Snapshot) {
                if (Restore-RegistrySnapshot -Snapshot $item.Snapshot) {
                    Write-WorkerLog "Registro restaurado: $($item.Snapshot.Name)" "SUCCESS"
                }
            }
        }
    }

    if ($null -ne $backup.PowerPlan) {
        try {
            if ([string]::IsNullOrWhiteSpace($backup.PowerPlan.ActiveSchemeGuid)) { throw "La copia no contiene el GUID del esquema original." }
            $scheme = [string]$backup.PowerPlan.ActiveSchemeGuid
            & powercfg /setacvalueindex $scheme $backup.PowerPlan.SubGroup $backup.PowerPlan.Setting $backup.PowerPlan.Ac 2>&1 | Out-Null
            if ($LASTEXITCODE -ne 0) { throw "powercfg AC devolvió $LASTEXITCODE" }
            & powercfg /setdcvalueindex $scheme $backup.PowerPlan.SubGroup $backup.PowerPlan.Setting $backup.PowerPlan.Dc 2>&1 | Out-Null
            if ($LASTEXITCODE -ne 0) { throw "powercfg DC devolvió $LASTEXITCODE" }
            & powercfg /setactive $scheme 2>&1 | Out-Null
            if ($LASTEXITCODE -ne 0) { throw "powercfg setactive devolvió $LASTEXITCODE" }
            Write-WorkerLog "Plan de energía restaurado." "SUCCESS"
        }
        catch { Write-WorkerLog "No se pudo restaurar el plan de energía: $($_.Exception.Message)" "WARN" }
    }

    if ($null -ne $backup.TcpSettings) {
        foreach ($item in $backup.TcpSettings) {
            $output = & netsh int tcp set global "$($item.Parameter)=$($item.OldValue)" 2>&1
            if ($LASTEXITCODE -ne 0) { Write-WorkerLog "No se pudo restaurar TCP $($item.Parameter): $($output -join ' ')" "WARN" }
            else { Write-WorkerLog "TCP restaurado: $($item.Parameter) = $($item.OldValue)" "SUCCESS" }
        }
    }

    if ($null -ne $backup.Service) {
        try {
            Set-Service -Name WlanSvc -StartupType $backup.Service.StartType -ErrorAction Stop
            $service = Get-Service -Name WlanSvc -ErrorAction Stop
            if ($backup.Service.Status -ne 'Running' -and $service.Status -eq 'Running') { Stop-Service -Name WlanSvc -Force -ErrorAction Stop }
            Write-WorkerLog "Inicio de WlanSvc restaurado." "SUCCESS"
        }
        catch { Write-WorkerLog "No se pudo restaurar WlanSvc: $($_.Exception.Message)" "WARN" }
    }

    return [pscustomobject]@{ Restored = $true; BackupPath = $latestPath; Message = "Copia de seguridad restaurada." }
}

function Invoke-DeepRepair {
    $success = $true
    $outputs = New-Object System.Collections.Generic.List[string]
    $failedCommands = New-Object System.Collections.Generic.List[string]
    $commands = @(
        @{ File = 'netsh'; Args = 'winsock reset' },
        @{ File = 'netsh'; Args = 'int ip reset' },
        @{ File = 'ipconfig'; Args = '/flushdns' },
        @{ File = 'arp'; Args = '-d *' }
    )
    foreach ($command in $commands) {
        $arguments = $command.Args -split ' '
        $file = [string]$command.File
        $output = & $file @arguments 2>&1
        $code = $LASTEXITCODE
        $outputLines = @($output | ForEach-Object { Repair-NetshText -Text ([string]$_) })
        $outputText = [string]($outputLines -join ' ')
        [void]$outputs.Add("$($command.File) $($command.Args): código $code $outputText")
        if ($code -ne 0) {
            $success = $false
            [void]$failedCommands.Add("$file $($command.Args) (código $code)")
            if ($outputText -match '(?i)acceso denegado|access denied|requires elevation|requiere elevaci') {
                Write-WorkerLog "$file $($command.Args) requiere una sesión elevada. Ejecuta el script como Administrador y repite la reparación." "WARN"
            }
        }
    }
    $level = if ($success) { 'INFO' } else { 'WARN' }
    foreach ($line in $outputs) { Write-WorkerLog -Message $line -Level $level }
    $message = if ($success) {
        "Reparación completada; reinicia Windows para completar Winsock/TCP/IP."
    } else {
        "Reparación parcial: $($failedCommands -join ', '). Revisa los comandos fallidos y reinicia Windows."
    }
    Write-WorkerLog $message "WARN"
    return [pscustomobject]@{
        Success = $success; Message = $message; FailedCommands = $failedCommands.ToArray()
    }
}

function Invoke-Diagnostic {
    param([string]$AdapterName)
    $adapter = $null
    if ([string]::IsNullOrWhiteSpace($AdapterName)) { $adapter = Get-WiFiAdapter }
    else { $adapter = Get-NetAdapter -Name $AdapterName -ErrorAction SilentlyContinue }

    if ($null -ne $adapter) {
        Write-WorkerLog "Adaptador: $($adapter.Name) | $($adapter.InterfaceDescription) | Estado: $($adapter.Status) | Enlace: $($adapter.LinkSpeed)" "INFO"
        $driverProperty = $adapter.PSObject.Properties['DriverVersion']
        if ($null -ne $driverProperty) {
            Write-WorkerLog "Driver: $($adapter.DriverVersion) | $($adapter.DriverDate) | $($adapter.DriverProvider)" "INFO"
        }
        else {
            $device = Get-PnpDevice -Class Net -ErrorAction SilentlyContinue | Where-Object { $_.FriendlyName -eq $adapter.InterfaceDescription } | Select-Object -First 1
            if ($null -ne $device) { Write-WorkerLog "Driver PnP: $($device.DriverVersion) | $($device.DriverDate) | $($device.DriverProvider)" "INFO" }
        }
    }
    else {
        Write-WorkerLog "No se detectó adaptador Wi-Fi físico." "ERROR"
    }

    $current = Get-CurrentWiFiInfo -AdapterName $AdapterName
    if (-not [string]::IsNullOrWhiteSpace($current.Error)) { Write-WorkerLog $current.Error "ERROR" }
    Write-WorkerLog "WLAN: Connected=$($current.Connected) | Healthy=$($current.LinkHealthy) | SSID='$($current.SSID)' | Perfil='$($current.ProfileName)' | Señal=$($current.Signal)% | RSSI=$($current.Rssi) | Canal=$($current.Channel)" "INFO"
    Write-WorkerLog "IP: $($current.IPv4) | Gateway: $($current.Gateway) | BSSID: $($current.BSSID)" "INFO"

    $vpnAdapters = @(Get-VPNAdapters)
    if ($vpnAdapters.Count -eq 0) { Write-WorkerLog "No hay adaptadores VPN reconocidos." "INFO" }
    foreach ($vpn in $vpnAdapters) { Write-WorkerLog "VPN: $($vpn.Name) | $($vpn.InterfaceDescription) | $($vpn.Status)" "INFO" }

    if (-not [string]::IsNullOrWhiteSpace($current.IpError)) { Write-WorkerLog $current.IpError "WARN" }
    $raw = & netsh wlan show interfaces 2>&1 | Out-String
    $raw = Repair-NetshText -Text $raw
    foreach ($line in ($raw -split "`r?`n")) { Write-WorkerLog "  $line" "INFO" }
    # show profiles no incluye key=clear: sirve para verificar las etiquetas
    # reales sin exportar ni registrar la clave Wi-Fi.
    $profileRaw = & netsh wlan show profiles 2>&1 | Out-String
    $profileRaw = Repair-NetshText -Text $profileRaw
    foreach ($line in ($profileRaw -split "`r?`n")) { Write-WorkerLog "  $line" "INFO" }
    $connectivity = $null
    try { $connectivity = Test-InternetConnectivity }
    catch { Write-WorkerLog "No se pudo ejecutar la comprobación HTTP: $($_.Exception.Message)" "WARN" }
    if ($null -ne $connectivity) {
        Write-WorkerLog "Internet: Online=$($connectivity.Online) | $($connectivity.Message)" "INFO"
    }
    return [pscustomobject]@{ Current = $current; Message = "Diagnóstico generado." }
}

function Invoke-SpeedTest {
    param(
        [int]$Bytes = 4194304,
        [int]$TimeoutSeconds = 45,
        [int]$MinimumBytes = 1048576,
        [int]$MaxBytes = 16777216,
        [string[]]$Urls = $null,
        [switch]$Quiet
    )

    if ($Bytes -lt 1) { $Bytes = 4194304 }
    if ($TimeoutSeconds -lt 1) { $TimeoutSeconds = 45 }
    if ($MinimumBytes -lt 1) { $MinimumBytes = 1 }
    if ($MaxBytes -lt $Bytes) { $MaxBytes = $Bytes }
    if ($null -eq $Urls -or $Urls.Count -eq 0) {
        # Fast.com no publica una API de medición estable para PowerShell; su
        # prueba oficial se abre desde la UI. Se prueban fuentes alternativas
        # en orden y solo se acepta una descarga completa y válida.
        $Urls = @(
            "https://speed.cloudflare.com/__down?bytes=$Bytes",
            'https://proof.ovh.net/files/10Mb.dat',
            'https://cachefly.cachefly.net/10mb.test'
        )
    }

    # HttpWebRequest usa el proxy del sistema y el mismo mecanismo de red que
    # ya funciona en Test-InternetConnectivity. No se suplantan cabeceras de
    # navegador ni se eluden restricciones de los servidores de medición.
    try { [System.Net.ServicePointManager]::SecurityProtocol = [System.Net.SecurityProtocolType]::Tls12 } catch { }
    $lastError = ""
    foreach ($url in $Urls) {
        $request = $null
        $response = $null
        $stream = $null
        try {
            $request = [System.Net.HttpWebRequest]::Create([string]$url)
            $request.Method = "GET"
            $request.Timeout = [int]($TimeoutSeconds * 1000)
            $request.ReadWriteTimeout = [int]($TimeoutSeconds * 1000)
            $request.AllowAutoRedirect = $true
            $request.AutomaticDecompression = [System.Net.DecompressionMethods]::None
            $request.UserAgent = "WiFi-VPN-Shield/4.0"
            $request.PreAuthenticate = $false

            $watch = [System.Diagnostics.Stopwatch]::StartNew()
            $response = $request.GetResponse()
            $statusCode = [int]$response.StatusCode
            if ($statusCode -lt 200 -or $statusCode -ge 300) {
                $lastError = if ([string]::IsNullOrWhiteSpace($lastError)) { "$url -> HTTP $statusCode" } else { "$lastError | $url -> HTTP $statusCode" }
                continue
            }

            $requiredMinimum = [long]$MinimumBytes
            $bytesMatch = [regex]::Match($url, '[?&]bytes=(\d+)', [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)
            if ($bytesMatch.Success) {
                $requiredMinimum = [math]::Max($requiredMinimum, [long]$bytesMatch.Groups[1].Value)
            }
            if ($requiredMinimum -gt $MaxBytes) { throw "El tamaño solicitado supera el límite de medición." }

            $contentType = [string]$response.ContentType
            if ($contentType -match 'text/html|application/json|text/plain') {
                throw "La respuesta HTTP no es un archivo de prueba ($contentType)."
            }
            $expectedBytes = [long]$response.ContentLength
            if ($expectedBytes -gt 0) {
                if ($expectedBytes -lt $requiredMinimum) {
                    throw "Respuesta demasiado pequeña ($expectedBytes bytes); no es una medición válida."
                }
                if ($expectedBytes -gt $MaxBytes) {
                    throw "Respuesta superior al límite de medición ($expectedBytes bytes)."
                }
            }

            # Leer por bloques evita guardar toda la descarga en memoria y mide
            # los bytes realmente recibidos, sin incluir una bufferización posterior.
            $stream = $response.GetResponseStream()
            $buffer = [byte[]]::new(65536)
            $total = [long]0
            while ($true) {
                $read = $stream.Read($buffer, 0, $buffer.Length)
                if ($watch.Elapsed.TotalSeconds -gt $TimeoutSeconds) {
                    throw "La descarga superó el tiempo límite de $TimeoutSeconds segundos."
                }
                if ($read -le 0) { break }
                if ($total -eq 0) {
                    $previewLength = [int][Math]::Min([int]$read, 32)
                    $preview = [System.Text.Encoding]::ASCII.GetString($buffer, 0, $previewLength)
                    if ($preview -match '(?i)forbidden|access denied|<!doctype|<html') {
                        throw "La respuesta es un error HTML/texto, no una medición."
                    }
                }
                $total += [long]$read
                if ($total -gt $MaxBytes) { throw "La descarga superó el límite de $MaxBytes bytes." }
            }
            $watch.Stop()
            $elapsedSeconds = [double]$watch.Elapsed.TotalSeconds

            if ($expectedBytes -gt 0 -and $total -ne $expectedBytes) {
                throw "Descarga incompleta: se recibieron $total de $expectedBytes bytes."
            }
            if ($total -lt $requiredMinimum) {
                throw "Respuesta demasiado pequeña o incompleta ($total bytes); se esperaba al menos $requiredMinimum."
            }
            if ($elapsedSeconds -le 0) { throw "Tiempo de medición no válido." }

            $mbps = ([double]$total * 8.0 / $elapsedSeconds) / 1000000.0
            $kilobytesPerSecond = ([double]$total / 1024.0) / $elapsedSeconds
            $roundedMbps = [math]::Round($mbps, 2)
            if ($roundedMbps -le 0) { throw "Velocidad calculada no válida ($roundedMbps Mbps)." }
            $sourceName = if ($url -like '*fast.com*') { 'Fast.com' }
                elseif ($url -like '*cloudflare*') { 'Cloudflare' }
                elseif ($url -like '*proof.ovh.net*') { 'OVH' }
                elseif ($url -like '*cachefly*') { 'Cachefly' }
                else { $url }
            if (-not $Quiet) {
                Write-WorkerLog "Descarga '$url': $total bytes en $([math]::Round($elapsedSeconds, 3)) s = $roundedMbps Mbps." "INFO"
            }
            return [pscustomobject]@{
                Success = $true; Url = $url; Source = $sourceName; Bytes = $total; Seconds = $elapsedSeconds
                Mbps = $roundedMbps; KilobytesPerSecond = [math]::Round($kilobytesPerSecond, 2)
                MeasuredAt = (Get-Date).ToString('o')
                Message = "Medición completada: $roundedMbps Mbps ($total bytes)."
            }
        }
        catch {
            $errorText = [string]$_.Exception.Message
            # Conservar el código HTTP si WebException lo trae en la respuesta;
            # no se serializa el objeto ni sus credenciales o cabeeceras.
            try {
                $webException = $_.Exception -as [System.Net.WebException]
                if ($null -ne $webException -and $null -ne $webException.Response) {
                    $errorStatus = [int]$webException.Response.StatusCode
                    $errorText += " (HTTP $errorStatus)"
                    if ($null -eq $response) { $webException.Response.Dispose() }
                }
            }
            catch { }
            $lastError = if ([string]::IsNullOrWhiteSpace($lastError)) { "$url -> $errorText" } else { "$lastError | $url -> $errorText" }
        }
        finally {
            if ($null -ne $stream) { $stream.Dispose() }
            if ($null -ne $response) { $response.Dispose() }
        }
    }
    return [pscustomobject]@{ Success = $false; Message = "No se pudo completar la medición. $lastError" }
}

function Start-InternetMonitorWorker {
    param([int]$IntervalSeconds = 10)

    if ($IntervalSeconds -lt 5) { $IntervalSeconds = 5 }
    $sampleBytes = 1048576
    $sampleUrl = "https://speed.cloudflare.com/__down?bytes=$sampleBytes"
    $sampleUrls = @($sampleUrl, 'https://proof.ovh.net/files/10Mb.dat', 'https://cachefly.cachefly.net/10mb.test')
    $lastErrorLog = [DateTime]::MinValue
    $internetLoopIteration = 0
    Write-WorkerLog "Monitor de Internet iniciado: descarga estimada cada $IntervalSeconds segundos." "CYAN"

    while ($true) {
        $sample = $null
        try {
            $sample = Invoke-SpeedTest -Bytes $sampleBytes -TimeoutSeconds 20 -MinimumBytes 1048576 -MaxBytes 11534336 -Urls $sampleUrls -Quiet
        }
        catch {
            $sample = [pscustomobject]@{ Success = $false; Message = $_.Exception.Message }
        }

        if ($null -ne $sample -and $sample.Success) {
            Queue-WorkerEvent -Event ([pscustomobject]@{
                Kind = "Internet"; Action = "InternetMonitor"; Success = $true
                Mbps = [double]($sample.Mbps); Bytes = [long]($sample.Bytes); Seconds = [double]($sample.Seconds)
                KilobytesPerSecond = [double]($sample.KilobytesPerSecond); Source = [string]$sample.Source
                MeasuredAt = [string]$sample.MeasuredAt
                Url = [string]$sample.Url; Log = $false; Level = "INFO"; Message = [string]$sample.Message
            })
        }
        else {
            $message = if ($null -ne $sample) { [string]$sample.Message } else { "No se pudo iniciar la medición." }
            $logError = ((Get-Date) - $lastErrorLog).TotalSeconds -ge 60
            if ($logError) { $lastErrorLog = Get-Date }
            Queue-WorkerEvent -Event ([pscustomobject]@{
                Kind = "Internet"; Action = "InternetMonitor"; Success = $false
                Mbps = 0.0; Bytes = 0; Seconds = 0.0; KilobytesPerSecond = 0.0
                Source = "Cloudflare/OVH/Cachefly"; Url = ($sampleUrls -join ', ')
                Log = $logError; Level = "WARN"; Message = $message
            })
        }
        Flush-WorkerEvents
        $internetLoopIteration = [int]$internetLoopIteration + 1
        if (($internetLoopIteration % 30) -eq 0) {
            try {
                $internetMemoryTrim = Invoke-WorkingSetTrim -ThresholdPrivateMB 150 -MinIntervalSeconds 600
                if ($null -ne $internetMemoryTrim -and $internetMemoryTrim.TrimApplied) {
                    Write-WorkerLog (Format-WorkingSetTrimText -Trim $internetMemoryTrim) "INFO"
                    Flush-WorkerEvents
                }
            }
            catch { }
        }
        Start-Sleep -Seconds $IntervalSeconds
    }
}

function Queue-MonitorStatus {
    param(
        [string]$State, [object]$Current, [string]$VpnText, [bool]$VpnUp,
        [double]$LinkMbps, [double]$RxMbps, [double]$TxMbps,
        [double]$VpnRxMbps, [double]$VpnTxMbps,
        [bool]$Log, [string]$Level, [string]$Message,
        [string]$VpnServer = "", [string]$VpnLocalIP = "", [double]$VpnDurationSeconds = 0.0,
        [string]$ProfileName = "", [bool]$AutoSwitch = $true,
        [bool]$InternetOnline = $false, [string]$InternetSource = "", [string]$InternetMessage = "",
        [bool]$WifiRateValid = $false, [bool]$VpnRateValid = $false
    )
    $wifiRxKBps = Convert-MbpsToKBps -Mbps $RxMbps
    $wifiTxKBps = Convert-MbpsToKBps -Mbps $TxMbps
    $vpnRxKBps = Convert-MbpsToKBps -Mbps $VpnRxMbps
    $vpnTxKBps = Convert-MbpsToKBps -Mbps $VpnTxMbps
    Queue-WorkerEvent -Event ([pscustomobject]@{
        Kind = "Monitor"; Action = "Monitor"; State = $State; SSID = [string]$Current.SSID
        ProfileName = $ProfileName; AutoSwitch = $AutoSwitch
        Signal = $Current.Signal; IPv4 = [string]$Current.IPv4; Gateway = [string]$Current.Gateway
        WifiConnected = [bool]$Current.Connected; LinkHealthy = [bool]$Current.LinkHealthy
        Vpn = $VpnText; VpnUp = $VpnUp; LinkMbps = $LinkMbps
        RxMbps = [math]::Round($RxMbps, 4); TxMbps = [math]::Round($TxMbps, 4)
        RxKBps = [math]::Round($wifiRxKBps, 3); TxKBps = [math]::Round($wifiTxKBps, 3)
        WifiRateValid = ($WifiRateValid -and [bool]$Current.Connected); VpnRateValid = $VpnRateValid
        InternetOnline = $InternetOnline; InternetSource = $InternetSource; InternetMessage = $InternetMessage
        VpnRxMbps = [math]::Round($VpnRxMbps, 4); VpnTxMbps = [math]::Round($VpnTxMbps, 4)
        VpnRxKBps = [math]::Round($vpnRxKBps, 2); VpnTxKBps = [math]::Round($vpnTxKBps, 2)
        VpnServer = $VpnServer; VpnLocalIP = $VpnLocalIP
        VpnDurationSeconds = [math]::Round($VpnDurationSeconds, 1)
        Log = $Log; Level = $Level; Message = $Message
    })
}

function Recover-VPN {
    param([string]$AdapterName)

    $changed = $false
    # Solo se reinician servicios VPN existentes. No se reinicia el adaptador
    # físico Wi-Fi ni se ejecutan reparaciones de TCP/IP automáticas.
    foreach ($serviceName in @('OpenVPNService', 'ovpnagent')) {
        $service = Get-Service -Name $serviceName -ErrorAction SilentlyContinue
        if ($null -eq $service) { continue }
        try {
            Restart-Service -Name $serviceName -Force -ErrorAction Stop
            Write-WorkerLog "Servicio VPN '$serviceName' reiniciado." "SUCCESS"
            $changed = $true
        }
        catch { Write-WorkerLog "No se pudo reiniciar '$serviceName': $($_.Exception.Message)" "WARN" }
    }

    if (-not [string]::IsNullOrWhiteSpace($AdapterName)) {
        try {
            $vpnAdapter = Get-NetAdapter -Name $AdapterName -ErrorAction SilentlyContinue
            if ($null -ne $vpnAdapter -and $vpnAdapter.Status -ne 'Up') {
                if ($vpnAdapter.Status -eq 'Disabled') {
                    Enable-NetAdapter -Name $AdapterName -Confirm:$false -ErrorAction Stop | Out-Null
                }
                else {
                    Restart-NetAdapter -Name $AdapterName -Confirm:$false -ErrorAction Stop | Out-Null
                }
                Write-WorkerLog "Adaptador VPN '$AdapterName' recuperado; el Wi-Fi no fue reiniciado." "SUCCESS"
                $changed = $true
            }
        }
        catch { Write-WorkerLog "No se pudo recuperar el adaptador VPN '$AdapterName': $($_.Exception.Message)" "WARN" }
    }

    if (-not $changed) {
        Write-WorkerLog "La VPN sigue inactiva; abre OpenVPN Connect y reconecta el perfil si el cliente no lo hace solo." "WARN"
    }
    return [pscustomobject]@{ Changed = $changed; Message = "Recuperación de VPN finalizada." }
}

function Start-MonitorWorker {
    param([string]$SSID, [string]$ProfileName, [string]$AdapterName, [bool]$AutoVPN, [bool]$AutoSwitch = $true)

    if ([string]::IsNullOrWhiteSpace($AdapterName)) {
        $adapter = Get-WiFiAdapter
        if ($null -ne $adapter) { $AdapterName = [string]$adapter.Name }
    }
    if ([string]::IsNullOrWhiteSpace($AdapterName)) { throw "No se detectó un adaptador Wi-Fi físico." }

    # Si el payload llegó incompleto, no dejamos la vigilancia muerta: recuperamos
    # el SSID actual y su perfil desde Windows. Esto es un fallback defensivo; el
    # transporte corregido debería recibir estos valores directamente.
    $recoveredMonitorPayload = $false
    $currentForMonitor = $null
    if ([string]::IsNullOrWhiteSpace($SSID) -or [string]::IsNullOrWhiteSpace($ProfileName)) {
        $currentForMonitor = Get-CurrentWiFiInfo -AdapterName $AdapterName
    }
    if ([string]::IsNullOrWhiteSpace($SSID)) {
        if ($null -ne $currentForMonitor -and -not [string]::IsNullOrWhiteSpace($currentForMonitor.SSID)) {
            $SSID = [string]$currentForMonitor.SSID
            $recoveredMonitorPayload = $true
        }
    }
    if ([string]::IsNullOrWhiteSpace($SSID)) { throw "No se pudo determinar el SSID para iniciar la vigilancia." }
    if ([string]::IsNullOrWhiteSpace($ProfileName) -and $null -ne $currentForMonitor -and
        $currentForMonitor.SSID -ceq $SSID) {
        $currentProfile = [string](Get-PayloadValue -Payload $currentForMonitor -Name 'ProfileName')
        if (-not [string]::IsNullOrWhiteSpace($currentProfile)) {
            $ProfileName = $currentProfile
            $recoveredMonitorPayload = $true
        }
    }
    if ([string]::IsNullOrWhiteSpace($ProfileName)) {
        $ProfileName = Find-WiFiProfile -SSID $SSID
        if (-not [string]::IsNullOrWhiteSpace($ProfileName)) { $recoveredMonitorPayload = $true }
    }
    if ([string]::IsNullOrWhiteSpace($ProfileName)) { throw "No se encontró el perfil de '$SSID'." }
    if ($recoveredMonitorPayload) {
        Write-WorkerLog "Payload incompleto; SSID y perfil recuperados desde la conexión actual: '$SSID' / '$ProfileName'." "WARN"
    }

    $previousStats = $null
    $previousVpnStats = $null
    $previousVpnName = ""
    $knownVpnName = ""
    $knownVpnDescription = ""
    $vpnEverUp = $false
    $failures = 0
    $reconnectAttempts = 0
    $nextReconnect = [DateTime]::MinValue
    $nextRestart = [DateTime]::MinValue
    $lastVpnUp = $false
    $vpnConnectedSince = [DateTime]::MinValue
    $vpnDetails = $null
    $nextVpnDetailsRefresh = [DateTime]::MinValue
    $lastVpnRecovery = [DateTime]::MinValue
    $lastState = "Starting"
    $lastErrorLog = [DateTime]::MinValue
    $lastStatsErrorLog = [DateTime]::MinValue
    $internetOnline = $false
    $internetSource = ""
    $internetMessage = "Comprobando acceso a Internet..."
    $internetCheckedAt = [DateTime]::MinValue
    $internetFailures = 0
    $nextInternetReconnect = [DateTime]::MinValue
    $lastInternetState = $null
    $nextRoamScan = (Get-Date).AddSeconds(10)
    $nextCredentialRequest = [DateTime]::MinValue
    $lastRoamErrorLog = [DateTime]::MinValue
    # Memoria del worker: la vigilancia puede estar activa horas o días. Se evita
    # repetir consultas CIM en cada vuelta y se libera el working set cuando crece.
    $addressCache = @{ Valid = $false; IPv4 = ""; Gateway = ""; Adapter = $null; IpError = $null; UpdatedAt = [DateTime]::MinValue }
    $addressRefreshSeconds = 9
    $internetCheckIntervalSeconds = 15
    $loopIteration = 0
    Write-WorkerLog "Vigilancia iniciada para '$SSID'. Revisa Wi-Fi, servicios VPN y tráfico cada 3 segundos; conmutación automática: $AutoSwitch." "CYAN"

    while ($true) {
        try {
            $loopIteration++
            $refreshAddress = (-not [bool]$addressCache['Valid']) -or
                (((Get-Date) - [DateTime]$addressCache['UpdatedAt']).TotalSeconds -ge $addressRefreshSeconds)
            $current = Get-CurrentWiFiInfo -AdapterName $AdapterName -AddressCache $addressCache -ForceAddressRefresh:$refreshAddress
            $currentSignalValue = if ($null -eq $current.Signal) { 0 } else { [int]$current.Signal }
            $stats = $null
            $statsAdapter = $addressCache['Adapter']
            try { $stats = Get-LinkStatistics -AdapterName $AdapterName -Adapter $statsAdapter } catch { }
            $statsAvailable = ($null -ne $stats -and [bool](Get-PayloadValue -Payload $stats -Name 'StatsAvailable'))
            if (-not $statsAvailable) {
                $previousStats = $null
                if (((Get-Date) - $lastStatsErrorLog).TotalSeconds -ge 30) {
                    Write-WorkerLog "Windows no expone los contadores RX/TX del adaptador '$AdapterName'; se mostrarán '--' hasta disponer de dos muestras válidas." "WARN"
                    $lastStatsErrorLog = Get-Date
                }
            }
            $rxMbps = 0.0
            $txMbps = 0.0
            $linkMbps = 0.0
            $wifiRateValid = $false
            if ($null -ne $stats) { $linkMbps = [double]$stats.LinkMbps }
            if ($statsAvailable) {
                $wifiRates = Get-AdapterRateDelta -Current $stats -Previous $previousStats
                $rxMbps = [double]$wifiRates.RxMbps
                $txMbps = [double]$wifiRates.TxMbps
                $wifiRateValid = [bool]$wifiRates.Valid
                $previousStats = $stats
            }

            $vpnAdapters = @(Get-VPNAdapters)
            $vpn = @($vpnAdapters | Where-Object { $_.Status -eq 'Up' } | Select-Object -First 1)
            $knownVpn = @($vpnAdapters | Select-Object -First 1)
            if ($knownVpn.Count -gt 0 -and $null -ne $knownVpn[0]) {
                $knownVpnName = [string]$knownVpn[0].Name
                $knownVpnDescription = [string]$knownVpn[0].InterfaceDescription
            }
            $vpnUp = ($vpn.Count -gt 0 -and $null -ne $vpn[0])
            if ($vpnUp) { $vpnEverUp = $true }
            $vpnName = if ($vpnUp) { [string]$vpn[0].Name } else { "" }
            if ($vpnUp) {
                if (-not $lastVpnUp -or $previousVpnName -cne $vpnName) { $vpnConnectedSince = Get-Date }
                if ($null -eq $vpnDetails -or (Get-Date) -ge $nextVpnDetailsRefresh -or $previousVpnName -cne $vpnName) {
                    try {
                        $vpnDetails = Get-VPNEndpointDetails -Adapter $vpn[0]
                        $nextVpnDetailsRefresh = (Get-Date).AddSeconds(15)
                    }
                    catch {
                        $vpnDetails = $null
                        Write-WorkerLog "No se pudieron leer los detalles del endpoint VPN: $($_.Exception.Message)" "WARN"
                    }
                }
            }
            else {
                $vpnConnectedSince = [DateTime]::MinValue
                $vpnDetails = $null
                $nextVpnDetailsRefresh = [DateTime]::MinValue
            }
            $vpnRxMbps = 0.0
            $vpnTxMbps = 0.0
            $vpnRateValid = $false
            if ($vpnUp) {
                if ($previousVpnName -cne $vpnName) { $previousVpnStats = $null }
                $previousVpnName = $vpnName
                try {
                    $vpnStats = Get-LinkStatistics -AdapterName $vpnName
                    $vpnStatsAvailable = ($null -ne $vpnStats -and [bool](Get-PayloadValue -Payload $vpnStats -Name 'StatsAvailable'))
                    if ($vpnStatsAvailable) {
                        $vpnRates = Get-AdapterRateDelta -Current $vpnStats -Previous $previousVpnStats
                        $vpnRxMbps = [double]$vpnRates.RxMbps
                        $vpnTxMbps = [double]$vpnRates.TxMbps
                        $vpnRateValid = [bool]$vpnRates.Valid
                        $previousVpnStats = $vpnStats
                    }
                    else { $previousVpnStats = $null }
                }
                catch {
                    $previousVpnStats = $null
                    Write-WorkerLog "No se pudieron leer los contadores del adaptador VPN: $($_.Exception.Message)" "WARN"
                }
            }
            else {
                $previousVpnStats = $null
                $previousVpnName = ""
            }
            $vpnText = if ($vpnUp) { "ACTIVA ($($vpn[0].Name))" }
                elseif (-not [string]::IsNullOrWhiteSpace($knownVpnName)) { "Inactiva ($knownVpnName)" }
                else { "No detectada" }
            $vpnDurationSeconds = if ($vpnUp -and $vpnConnectedSince -ne ([DateTime]::MinValue)) {
                [math]::Max(0.0, ((Get-Date) - $vpnConnectedSince).TotalSeconds)
            } else { 0.0 }
            $vpnServer = if ($null -ne $vpnDetails) { [string](Get-PayloadValue -Payload $vpnDetails -Name 'Server') } else { "" }
            $vpnLocalIP = if ($null -ne $vpnDetails) { [string](Get-PayloadValue -Payload $vpnDetails -Name 'LocalIP') } else { "" }

            # Con Internet confirmado se comprueba cada 30 s; sin Internet se
            # reintenta cada 15 s para recuperar el estado lo antes posible.
            if ($internetCheckedAt -eq [DateTime]::MinValue -or
                ((Get-Date) - $internetCheckedAt).TotalSeconds -ge $internetCheckIntervalSeconds) {
                $internetCheckedAt = Get-Date
                try {
                    $connectivity = Test-InternetConnectivity
                    $internetOnline = [bool]$connectivity.Online
                    $internetSource = [string]$connectivity.Source
                    $internetMessage = [string]$connectivity.Message
                }
                catch {
                    $internetOnline = $false
                    $internetSource = ""
                    $internetMessage = "No se pudo comprobar el acceso a Internet"
                }
                if ($internetOnline) { $internetFailures = 0; $internetCheckIntervalSeconds = 30 }
                else { $internetFailures++; $internetCheckIntervalSeconds = 15 }
                if ($lastInternetState -ne $internetOnline) {
                    $lastInternetState = $internetOnline
                    if ($internetOnline) { Write-WorkerLog "Acceso a Internet confirmado." "SUCCESS" }
                    else { Write-WorkerLog "No se confirma acceso a Internet; la asociación Wi-Fi no es suficiente." "WARN" }
                }
            }
            $wifiOk = ($current.Connected -and $current.SSID -ceq $SSID -and $current.LinkHealthy)
            $state = if ($wifiOk -and $internetOnline) { "Connected" } elseif ($wifiOk) { "NoInternet" } else { "Warning" }
            $eventLog = $false
            $eventLevel = "INFO"
            $eventMessage = ""

            if ($AutoSwitch -and (Get-Date) -ge $nextRoamScan) {
                $roamNow = Get-Date
                # Invoke-WiFiRoam ejecuta netsh de redes y perfiles: con el enlace
                # sano basta revisar cada 60 s; si falla, se busca cada 20 s.
                $roamIntervalSeconds = if ($wifiOk) { 60 } else { 20 }
                $nextRoamScan = $roamNow.AddSeconds($roamIntervalSeconds)
                $roam = $null
                try {
                    $roam = Invoke-WiFiRoam -AdapterName $AdapterName -CurrentSSID $SSID `
                        -CurrentSignal $currentSignalValue -CurrentHealthy $wifiOk -AllowUnknown $true
                }
                catch {
                    if (((Get-Date) - $lastRoamErrorLog).TotalSeconds -ge 60) {
                        Write-WorkerLog "Error al buscar alternativas Wi-Fi: $($_.Exception.Message)" "WARN"
                        $lastRoamErrorLog = Get-Date
                    }
                }
                if ($null -ne $roam -and $roam.Action -eq "Switch" -and $roam.Success) {
                    $SSID = [string]$roam.SSID
                    $ProfileName = [string]$roam.ProfileName
                    if ($null -ne $roam.Current) { $current = $roam.Current }
                    $roamInternet = Get-PayloadValue -Payload $roam -Name 'InternetOnline'
                    if ($null -ne $roamInternet) {
                        $internetOnline = [bool]$roamInternet
                        $internetSource = [string](Get-PayloadValue -Payload $roam -Name 'InternetSource')
                        $internetMessage = [string](Get-PayloadValue -Payload $roam -Name 'InternetMessage')
                    }
                    $previousStats = $null
                    $failures = 0; $reconnectAttempts = 0; $nextReconnect = [DateTime]::MinValue
                    $nextRoamScan = $roamNow.AddSeconds(45)
                    $nextCredentialRequest = $roamNow.AddSeconds(30)
                    $wifiOk = ($null -ne $current -and $current.Connected -and $current.SSID -ceq $SSID -and $current.LinkHealthy)
                    $state = if ($wifiOk) { "Connected" } else { "Warning" }
                    $eventLog = $true; $eventLevel = "SUCCESS"
                    $eventMessage = "Cambio automático completado a '$SSID' (señal $($roam.Signal)%)."
                    Queue-WorkerEvent -Event ([pscustomobject]@{
                        Kind = "Roam"; Action = "Roam"; SSID = $SSID; ProfileName = $ProfileName
                        Signal = [int]$roam.Signal; AdapterName = [string]$AdapterName
                        Current = $current; WifiConnected = [bool]$current.Connected; LinkHealthy = [bool]$current.LinkHealthy
                        InternetOnline = $internetOnline; InternetSource = $internetSource; InternetMessage = $internetMessage
                        Log = $false; Level = "INFO"; Message = $eventMessage
                    })
                    Flush-WorkerEvents
                }
                elseif ($null -ne $roam -and $roam.Action -eq "Credentials" -and (Get-Date) -ge $nextCredentialRequest) {
                    $nextCredentialRequest = (Get-Date).AddSeconds(120)
                    $nextReconnect = (Get-Date).AddSeconds(15)
                    Queue-WorkerEvent -Event ([pscustomobject]@{
                        Kind = "CredentialRequest"; Action = "Monitor"
                        SSID = [string]$roam.Network.SSID; Auth = [string]$roam.Network.Auth
                        Signal = [int]$roam.Network.Signal; AdapterName = [string]$AdapterName
                        Log = $true; Level = "WARN"; Message = $roam.Message
                    })
                    Flush-WorkerEvents
                }
                elseif ($null -ne $roam -and $roam.Action -eq "Error") {
                    $nextReconnect = (Get-Date).AddSeconds(10)
                    if (((Get-Date) - $lastRoamErrorLog).TotalSeconds -ge 60) {
                        Write-WorkerLog $roam.Message "WARN"
                        $lastRoamErrorLog = Get-Date
                    }
                }
            }

            if (-not $wifiOk) {
                $failures++
                if ($failures -eq 1) {
                    $eventLog = $true; $eventLevel = "WARN"
                    $eventMessage = "Wi-Fi no saludable (SSID='$($current.SSID)', IP='$($current.IPv4)', GW='$($current.Gateway)')."
                }
                if ($failures -ge 2 -and (Get-Date) -ge $nextReconnect) {
                    $state = "Connecting"
                    $eventLog = $true; $eventLevel = "CYAN"; $eventMessage = "Reintentando conexión dirigida a '$SSID'."
                    Queue-MonitorStatus -State $state -Current $current -VpnText $vpnText -VpnUp $vpnUp `
                        -LinkMbps $linkMbps -RxMbps $rxMbps -TxMbps $txMbps -VpnRxMbps $vpnRxMbps -VpnTxMbps $vpnTxMbps `
                        -VpnServer $vpnServer -VpnLocalIP $vpnLocalIP -VpnDurationSeconds $vpnDurationSeconds `
                        -ProfileName $ProfileName -AutoSwitch $AutoSwitch -InternetOnline $internetOnline -InternetSource $internetSource -InternetMessage $internetMessage -WifiRateValid $wifiRateValid -VpnRateValid $vpnRateValid -Log $eventLog -Level $eventLevel -Message $eventMessage
                    Flush-WorkerEvents
                    $eventLog = $false
                    $result = Connect-ToTarget -SSID $SSID -ProfileName $ProfileName -AdapterName $AdapterName
                    Flush-WorkerEvents
                    if ($result.Success) {
                        if ($null -ne $result.Current) { $current = $result.Current }
                        $resultInternet = Get-PayloadValue -Payload $result -Name 'InternetOnline'
                        $internetOnline = [bool]$resultInternet
                        $internetSource = [string](Get-PayloadValue -Payload $result -Name 'InternetSource')
                        $internetMessage = [string](Get-PayloadValue -Payload $result -Name 'InternetMessage')
                        $failures = 0; $reconnectAttempts = 0; $nextReconnect = [DateTime]::MinValue
                        $state = if ($internetOnline) { "Connected" } else { "NoInternet" }
                        $eventLog = $true
                        if ($internetOnline) {
                            $eventLevel = "SUCCESS"; $eventMessage = "Wi-Fi e Internet restablecidos."
                        }
                        else {
                            $eventLevel = "WARN"; $eventMessage = "Wi-Fi restablecido, pero Internet no está confirmado."
                        }
                    }
                    else {
                        $reconnectAttempts++
                        $nextReconnect = (Get-Date).AddSeconds(10)
                        if ($reconnectAttempts -ge 3 -and (Get-Date) -ge $nextRestart) {
                            $state = "Restarting"; $eventLog = $true; $eventLevel = "WARN"; $eventMessage = "Reintentando reiniciar solo el adaptador Wi-Fi."
                            Queue-MonitorStatus -State $state -Current $current -VpnText $vpnText -VpnUp $vpnUp `
                                -LinkMbps $linkMbps -RxMbps $rxMbps -TxMbps $txMbps -VpnRxMbps $vpnRxMbps -VpnTxMbps $vpnTxMbps `
                                -VpnServer $vpnServer -VpnLocalIP $vpnLocalIP -VpnDurationSeconds $vpnDurationSeconds `
                                -ProfileName $ProfileName -AutoSwitch $AutoSwitch -InternetOnline $internetOnline -InternetSource $internetSource -InternetMessage $internetMessage -WifiRateValid $wifiRateValid -VpnRateValid $vpnRateValid -Log $true -Level "WARN" -Message $eventMessage
                            Flush-WorkerEvents
                            $eventLog = $false
                            try {
                                Restart-NetAdapter -Name $AdapterName -Confirm:$false -ErrorAction Stop | Out-Null
                                Write-WorkerLog "Adaptador Wi-Fi '$AdapterName' reiniciado; no se tocaron los servicios VPN." "SUCCESS"
                            }
                            catch { Write-WorkerLog "No se pudo reiniciar el adaptador Wi-Fi: $($_.Exception.Message)" "ERROR" }
                            Flush-WorkerEvents
                            $nextRestart = (Get-Date).AddSeconds(60)
                            $reconnectAttempts = 0
                        }
                    }
                }
            }
            else {
                if ($failures -gt 0 -or $lastState -ne "Connected") {
                    $eventLog = $true
                    if ($internetOnline) {
                        $eventLevel = "SUCCESS"; $eventMessage = "Wi-Fi e Internet saludables con '$SSID'."
                    }
                    else {
                        $eventLevel = "WARN"; $eventMessage = "Wi-Fi asociado a '$SSID', pero Internet no está alcanzable."
                    }
                }
                $failures = 0; $reconnectAttempts = 0
                $state = if ($internetOnline) { "Connected" } else { "NoInternet" }
            }

            if ($wifiOk -and -not $internetOnline -and $internetFailures -ge 2 -and (Get-Date) -ge $nextInternetReconnect) {
                $nextInternetReconnect = (Get-Date).AddSeconds(60)
                Write-WorkerLog "Wi-Fi asociado pero sin Internet; reintentando conexión completa a '$SSID'." "CYAN"
                $result = Connect-ToTarget -SSID $SSID -ProfileName $ProfileName -AdapterName $AdapterName -ForceReconnect
                Flush-WorkerEvents
                $resultInternet = Get-PayloadValue -Payload $result -Name 'InternetOnline'
                if ($result.Success) {
                    if ($null -ne $result.Current) {
                        $current = $result.Current
                        $wifiOk = ($current.Connected -and $current.SSID -ceq $SSID -and $current.LinkHealthy)
                    }
                    $internetOnline = [bool]$resultInternet
                    $internetSource = [string](Get-PayloadValue -Payload $result -Name 'InternetSource')
                    $internetMessage = [string](Get-PayloadValue -Payload $result -Name 'InternetMessage')
                    $internetFailures = if ($internetOnline) { 0 } else { 1 }
                    $failures = 0; $reconnectAttempts = 0
                    $state = if ($internetOnline) { "Connected" } else { "NoInternet" }
                    $eventLog = $true
                    if ($internetOnline) {
                        $eventLevel = "SUCCESS"; $eventMessage = "Conexión completa restablecida: Wi-Fi e Internet."
                    }
                    else {
                        $eventLevel = "WARN"; $eventMessage = "Wi-Fi reconectado, pero Internet sigue sin confirmarse."
                    }
                }
                else {
                    $state = "NoInternet"; $eventLog = $true; $eventLevel = "WARN"
                    $eventMessage = "No se pudo restablecer la conexión completa con '$SSID'."
                }
            }

            # Si la VPN tuvo conexión y después desaparece, se recuperan solo
            # sus servicios/adaptador. No se prometen reconexiones infinitas.
            if ($AutoVPN -and $vpnEverUp -and -not $vpnUp -and ((Get-Date) - $lastVpnRecovery).TotalSeconds -ge 60) {
                $lastVpnRecovery = Get-Date
                Write-WorkerLog "La VPN se desconectó; intentando recuperación segura sin reiniciar Wi-Fi." "WARN"
                $null = Recover-VPN -AdapterName $knownVpnName
                Flush-WorkerEvents
            }
            $lastVpnUp = $vpnUp

            Queue-MonitorStatus -State $state -Current $current -VpnText $vpnText -VpnUp $vpnUp `
                -LinkMbps $linkMbps -RxMbps $rxMbps -TxMbps $txMbps -VpnRxMbps $vpnRxMbps -VpnTxMbps $vpnTxMbps `
                -VpnServer $vpnServer -VpnLocalIP $vpnLocalIP -VpnDurationSeconds $vpnDurationSeconds `
                -ProfileName $ProfileName -AutoSwitch $AutoSwitch -InternetOnline $internetOnline -InternetSource $internetSource -InternetMessage $internetMessage -WifiRateValid $wifiRateValid -VpnRateValid $vpnRateValid -Log $eventLog -Level $eventLevel -Message $eventMessage
            Flush-WorkerEvents
            $lastState = $state
        }
        catch {
            if (((Get-Date) - $lastErrorLog).TotalSeconds -ge 30) {
                Write-WorkerLog "Error de monitor: $($_.Exception.Message)" "ERROR"
                Flush-WorkerEvents
                $lastErrorLog = Get-Date
            }
        }

        # Cada ~2 minutos se evalúa la memoria del worker. Solo si supera el
        # umbral se recolecta y se devuelven al sistema las páginas inactivas;
        # la vigilancia continúa sin reiniciarse ni perder el estado.
        if (($loopIteration % 40) -eq 0) {
            try {
                $memoryTrim = Invoke-WorkingSetTrim -ThresholdPrivateMB 200 -MinIntervalSeconds 600
                if ($null -ne $memoryTrim -and $memoryTrim.TrimApplied) {
                    Write-WorkerLog (Format-WorkingSetTrimText -Trim $memoryTrim) "INFO"
                    Flush-WorkerEvents
                }
            }
            catch { }
        }
        Start-Sleep -Seconds 3
    }
}

# ============================================================================
# Modo worker: el mismo archivo se ejecuta en Start-Job con Mode != UI.
# ============================================================================
if ($Mode -ne "UI") {
    $ErrorActionPreference = "Stop"
    # netsh cambia a UTF-8 en Windows 11 24H2 (build 26100 o posterior).
    # En builds anteriores se conserva la codificación OEM de la consola.
    $currentBuild = 0
    try {
        $osInfoForBuild = Get-OSInfo
        $currentBuild = [int]($osInfoForBuild.Build)
    }
    catch { }
    if ($currentBuild -ge 26100) {
        try {
            $utf8NoBom = [System.Text.UTF8Encoding]::new($false)
            [Console]::OutputEncoding = $utf8NoBom
            $OutputEncoding = $utf8NoBom
        }
        catch { }
    }
    Import-Module NetAdapter -ErrorAction SilentlyContinue
    Import-Module NetIPAddress -ErrorAction SilentlyContinue
    Import-Module NetTCPIP -ErrorAction SilentlyContinue
    Import-Module PnpDevice -ErrorAction SilentlyContinue
    try {
        $payloadInputText = [string]$Payload
        $payloadInputType = if ($null -eq $Payload) { "null" } else { $Payload.GetType().FullName }
        Write-WorkerLog "Worker recibe Mode=$Mode; transporte=$($script:WorkerTransport); tipoEntrada=$payloadInputType; longitudEntrada=$($payloadInputText.Length)" "INFO"
        if ([string]::IsNullOrWhiteSpace($Payload)) { throw "El payload del worker está vacío." }
        $payloadJson = $payloadInputText.Trim().Trim([char]0xFEFF).Trim()
        $payloadWasEncoded = $payloadJson.StartsWith("base64:")
        if ($payloadWasEncoded) {
            $payloadJson = [System.Text.Encoding]::UTF8.GetString([System.Convert]::FromBase64String($payloadJson.Substring(7)))
            $payloadJson = $payloadJson.Trim().Trim([char]0xFEFF).Trim()
        }
        $payloadRootIsObject = $payloadJson.StartsWith('{')
        if ($payloadJson -eq '{}') {
            $payloadObject = @{}
        }
        else {
            $payloadObject = ConvertFrom-Json -InputObject $payloadJson
        }

        # PowerShell 5.1 puede devolver una cadena JSON anidada o envolver un
        # objeto en Object[]. Solo se desempaqueta si el JSON original era un
        # objeto; un array JSON real sigue siendo rechazado.
        for ($payloadPass = 0; $payloadPass -lt 5; $payloadPass++) {
            if ($payloadObject -is [string]) {
                $nestedJson = $payloadObject.Trim().Trim([char]0xFEFF).Trim()
                if ($nestedJson.StartsWith('{')) { $payloadRootIsObject = $true }
                if ($nestedJson -eq '{}') { $payloadObject = @{}; break }
                try { $payloadObject = ConvertFrom-Json -InputObject $nestedJson }
                catch { break }
                continue
            }
            if ($payloadRootIsObject -and $payloadObject -is [System.Array]) {
                if ($payloadObject.Count -eq 1) { $payloadObject = $payloadObject[0]; continue }
                if ($payloadObject.Count -eq 0) { $payloadObject = @{}; break }
            }
            break
        }

        $payloadType = if ($null -eq $payloadObject) { "null" } else { $payloadObject.GetType().FullName }
        $payloadIsObject = ($null -ne $payloadObject -and $payloadObject -isnot [string] -and $payloadObject -isnot [System.Array] -and $payloadObject -isnot [System.ValueType])
        $payloadKeys = @()
        $payloadSSID = ""
        $payloadProfile = ""
        if ($payloadIsObject) {
            try {
                if ($payloadObject -is [System.Collections.IDictionary]) { $payloadKeys = @($payloadObject.Keys) }
                else { $payloadKeys = @($payloadObject.PSObject.Properties | ForEach-Object { $_.Name }) }
            }
            catch { }
            $payloadSSID = [string](Get-PayloadValue -Payload $payloadObject -Name 'SSID')
            $payloadProfile = [string](Get-PayloadValue -Payload $payloadObject -Name 'ProfileName')
            if ([string]::IsNullOrWhiteSpace($payloadProfile)) {
                $payloadProfile = [string](Get-PayloadValue -Payload $payloadObject -Name 'TargetProfile')
            }
        }
        $encodedTransport = ($payloadWasEncoded -or $script:WorkerTransport -eq 'v1')
        Write-WorkerLog "Payload recibido: Mode=$Mode; transporte=$($script:WorkerTransport); transporteCodificado=$encodedTransport; tipo=$payloadType; longitudJSON=$($payloadJson.Length); claves=[$($payloadKeys -join ', ')]; SSID='$payloadSSID'; Perfil='$payloadProfile'." "INFO"
        if ($null -eq $payloadObject) { throw "El payload del worker es JSON null; se espera un objeto." }
        if (-not $payloadIsObject) {
            throw "El payload del worker no es un objeto JSON válido. TipoEntrada=$payloadInputType; LongitudEntrada=$($payloadInputText.Length); JSONLongitud=$($payloadJson.Length); TipoPayload=$payloadType"
        }
        switch ($Mode) {
            "Auto" {
                $adapterName = [string](Get-PayloadValue -Payload $payloadObject -Name 'AdapterName')
                $result = Invoke-AutoWorkflow -AdapterName $adapterName
                if ($null -eq (Get-PayloadValue -Payload $result -Name 'Current')) {
                    $result | Add-Member -NotePropertyName Current -NotePropertyValue (Get-CurrentWiFiInfo -AdapterName $adapterName) -Force
                }
                if ($null -eq (Get-PayloadValue -Payload $result -Name 'InternetOnline')) {
                    $connectivity = Test-InternetConnectivity
                    $result | Add-Member -NotePropertyName InternetOnline -NotePropertyValue ([bool]$connectivity.Online) -Force
                    $result | Add-Member -NotePropertyName InternetSource -NotePropertyValue ([string]$connectivity.Source) -Force
                    $result | Add-Member -NotePropertyName InternetMessage -NotePropertyValue ([string]$connectivity.Message) -Force
                }
                Flush-WorkerEvents
                Write-WorkerResult -Action "Auto" -Success $result.Success -Message $result.Message -Data $result
            }
            "Scan" {
                Write-WorkerLog "Scan: obteniendo adaptador Wi-Fi." "INFO"
                $adapter = $null
                try { $adapter = Get-WiFiAdapter }
                catch { Write-WorkerLog "Scan: no se pudo obtener el adaptador: $(Get-ErrorDiagnosticText -ErrorRecord $_)" "WARN" }
                $adapterName = ""
                if ($null -ne $adapter) {
                    try { $adapterName = [string]$adapter.Name }
                    catch { Write-WorkerLog "Scan: no se pudo leer el nombre del adaptador: $(Get-ErrorDiagnosticText -ErrorRecord $_)" "WARN" }
                }
                $networks = @()
                try { $networks = @(Get-AvailableWiFiNetworks) }
                catch { Write-WorkerLog "No se pudo enumerar redes: $(Get-ErrorDiagnosticText -ErrorRecord $_)" "WARN" }
                Write-WorkerLog "Scan: redes enumeradas=$($networks.Count); adaptador='$adapterName'." "INFO"
                $backupPath = ""
                try { $backupPath = Join-Path (Get-BackupDirectory) 'latest.json' }
                catch { Write-WorkerLog "Scan: no se pudo resolver la copia de seguridad: $(Get-ErrorDiagnosticText -ErrorRecord $_)" "WARN" }
                $currentInfo = $null
                try { $currentInfo = Get-CurrentWiFiInfo -AdapterName $adapterName }
                catch { Write-WorkerLog "Scan: no se pudo leer el estado actual: $(Get-ErrorDiagnosticText -ErrorRecord $_)" "WARN" }
                $osInfo = $null
                try { $osInfo = Get-OSInfo }
                catch { Write-WorkerLog "Scan: no se pudo leer la información del SO: $(Get-ErrorDiagnosticText -ErrorRecord $_)" "WARN" }
                $adapterGuid = ""
                $adapterDescription = ""
                $linkSpeed = ""
                if ($null -ne $adapter) {
                    try { $adapterGuid = [string](Get-PayloadValue -Payload $adapter -Name 'InterfaceGuid') } catch { }
                    try { $adapterDescription = [string]$adapter.InterfaceDescription } catch { }
                    try { $linkSpeed = [string]$adapter.LinkSpeed } catch { }
                }
                $hasBackup = $false
                if (-not [string]::IsNullOrWhiteSpace($backupPath)) {
                    try { $hasBackup = Test-Path -Path $backupPath } catch { }
                }
                $data = [pscustomobject]@{
                    AdapterName = $adapterName
                    AdapterGuid = $adapterGuid
                    AdapterDescription = $adapterDescription
                    LinkSpeed = $linkSpeed
                    Networks = $networks
                    Current = $currentInfo
                    OS = $osInfo
                    HasBackup = $hasBackup
                }
                $connectivity = $null
                try { $connectivity = Test-InternetConnectivity }
                catch { Write-WorkerLog "Scan: no se pudo comprobar Internet: $(Get-ErrorDiagnosticText -ErrorRecord $_)" "WARN" }
                if ($null -eq $connectivity) {
                    $connectivity = [pscustomobject]@{ Online = $false; Source = ""; Message = "No se pudo comprobar acceso a Internet" }
                }
                $data | Add-Member -NotePropertyName InternetOnline -NotePropertyValue ([bool]$connectivity.Online) -Force
                $data | Add-Member -NotePropertyName InternetSource -NotePropertyValue ([string]$connectivity.Source) -Force
                $data | Add-Member -NotePropertyName InternetMessage -NotePropertyValue ([string]$connectivity.Message) -Force
                Flush-WorkerEvents
                Write-WorkerResult -Action "Scan" -Success $true -Message "Escaneo completado." -Data $data
            }
            "Connect" {
                $ssid = [string](Get-PayloadValue -Payload $payloadObject -Name 'SSID')
                if ([string]::IsNullOrWhiteSpace($ssid)) {
                    throw "El payload del worker no contiene un SSID válido; no se intentará conectar."
                }
                Write-WorkerLog "SSID recibido correctamente en el worker: '$ssid'." "INFO"
                $adapterName = [string](Get-PayloadValue -Payload $payloadObject -Name 'AdapterName')
                $profileName = [string](Get-PayloadValue -Payload $payloadObject -Name 'ProfileName')
                $result = Connect-ToTarget -SSID $ssid -ProfileName $profileName -AdapterName $adapterName
                Flush-WorkerEvents
                Write-WorkerResult -Action "Connect" -Success $result.Success -Message $result.Message -Data $result
            }
            "Optimize" {
                $adapterName = [string](Get-PayloadValue -Payload $payloadObject -Name 'AdapterName')
                $result = Invoke-Optimization -AdapterName $adapterName
                Flush-WorkerEvents
                Write-WorkerResult -Action "Optimize" -Success $true -Message $result.Message -Data $result
            }
            "Restore" {
                $result = Invoke-Restore
                Flush-WorkerEvents
                Write-WorkerResult -Action "Restore" -Success $true -Message $result.Message -Data $result
            }
            "DeepRepair" {
                $result = Invoke-DeepRepair
                Flush-WorkerEvents
                Write-WorkerResult -Action "DeepRepair" -Success $result.Success -Message $result.Message -Data $result
            }
            "Disconnect" {
                $profileName = [string](Get-PayloadValue -Payload $payloadObject -Name 'TargetProfile')
                $adapterName = [string](Get-PayloadValue -Payload $payloadObject -Name 'AdapterName')
                if (-not [string]::IsNullOrWhiteSpace($profileName)) {
                    $output = & netsh wlan set profileparameter name="$profileName" autoSwitch=yes 2>&1
                    if ($LASTEXITCODE -ne 0) { Write-WorkerLog "No se pudo liberar autoSwitch: $($output -join ' ')" "WARN" }
                    $output = & netsh wlan set profileparameter name="$profileName" ConnectionMode=manual 2>&1
                    if ($LASTEXITCODE -ne 0) { Write-WorkerLog "No se pudo cambiar el modo de conexión: $($output -join ' ')" "WARN" }
                    $output = & netsh wlan set profileparameter name="$profileName" Randomization=daily 2>&1
                    if ($LASTEXITCODE -ne 0) { Write-WorkerLog "No se pudo restaurar la aleatorización de MAC: $($output -join ' ')" "WARN" }
                }
                $output = & netsh wlan disconnect 2>&1
                if ($LASTEXITCODE -ne 0) { Write-WorkerLog "netsh disconnect: $($output -join ' ')" "WARN" }
                Write-WorkerLog "Conexión desconectada y perfil liberado (autoSwitch=yes, ConnectionMode=manual, Randomization=daily)." "WARN"
                Flush-WorkerEvents
                Write-WorkerResult -Action "Disconnect" -Success $true -Message "Conexión liberada." -Data $null
            }
            "Diagnostic" {
                $adapterName = [string](Get-PayloadValue -Payload $payloadObject -Name 'AdapterName')
                $result = Invoke-Diagnostic -AdapterName $adapterName
                Flush-WorkerEvents
                Write-WorkerResult -Action "Diagnostic" -Success $true -Message $result.Message -Data $result
            }
            "Speed" {
                $result = Invoke-SpeedTest -TimeoutSeconds 20 -MinimumBytes 1048576 -MaxBytes 11534336
                Flush-WorkerEvents
                Write-WorkerResult -Action "Speed" -Success $result.Success -Message $result.Message -Data $result
            }
            "InternetMonitor" {
                $intervalSeconds = [int](Get-PayloadValue -Payload $payloadObject -Name 'IntervalSeconds')
                if ($intervalSeconds -lt 1) { $intervalSeconds = 10 }
                Start-InternetMonitorWorker -IntervalSeconds $intervalSeconds
            }
            "Monitor" {
                $ssid = [string](Get-PayloadValue -Payload $payloadObject -Name 'SSID')
                $profileName = [string](Get-PayloadValue -Payload $payloadObject -Name 'ProfileName')
                $adapterName = [string](Get-PayloadValue -Payload $payloadObject -Name 'AdapterName')
                $autoVpnValue = Get-PayloadValue -Payload $payloadObject -Name 'AutoVPN'
                $autoVpn = if ($null -eq $autoVpnValue) { $true } else { [bool]$autoVpnValue }
                $autoSwitchValue = Get-PayloadValue -Payload $payloadObject -Name 'AutoSwitch'
                $autoSwitch = if ($null -eq $autoSwitchValue) { $true } else { [bool]$autoSwitchValue }
                Start-MonitorWorker -SSID $ssid -ProfileName $profileName -AdapterName $adapterName -AutoVPN $autoVpn -AutoSwitch $autoSwitch
            }
            default { throw "Modo worker desconocido: $Mode" }
        }
    }
    catch {
        $workerErrorText = Get-ErrorDiagnosticText -ErrorRecord $_
        Write-WorkerLog "Error del worker: $workerErrorText" "ERROR"
        Flush-WorkerEvents
        Write-WorkerResult -Action $Mode -Success $false -Message $workerErrorText -Data $null
    }
    if ($FromJobWrapper) { return }
    exit 0
}

# ============================================================================
# Modo UI: Windows Forms. Los escaneos y cambios pesados usan Start-Job.
# La creación de perfiles usa la API nativa solo tras consentimiento y reutiliza
# el GUID obtenido en el escaneo; no escribe credenciales en disco.
# ============================================================================
$ErrorActionPreference = "Continue"
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
Add-Type -AssemblyName System.Net
[System.Windows.Forms.Application]::EnableVisualStyles()

$script:ScriptPath = $PSCommandPath
# Los controles estándar usan marcas ASCII para no depender de glifos de
# Segoe UI Symbol. El único icono gráfico es Draw-ConnectionIcon (GDI+).
$script:IcoDot = "*"
$script:IcoOk = "[OK]"
$script:IcoX = "[X]"
$script:IcoPlay = "[>]"
$script:IcoStop = "[_]"
$script:IcoGear = "[CFG]"
$script:IcoBolt = "[!]"
$script:IcoRefresh = "[R]"
$script:IcoInfo = "[i]"
$script:IcoSave = "[S]"
$script:IcoCopy = "[C]"

$script:LogBox = $null
$script:LogHistory = New-Object System.Collections.Generic.List[string]
$script:BackgroundJobs = @{}
$script:UiTimer = $null
$script:FormClosing = $false
$script:UiReady = $false
$script:TargetSSID = $null
$script:TargetProfile = $null
$script:AdapterName = $null
$script:AdapterGuid = $null
$script:AdapterDescription = $null
$script:Monitoring = $false
$script:MonitorState = "Idle"
$script:HasBackup = $false
$script:OSInfo = $null
$script:ListNetworks = $null
$script:StatusLabel = $null
$script:SubStatusLabel = $null
$script:SpeedLabel = $null
$script:BtnStart = $null
$script:BtnStop = $null
$script:BtnConnect = $null
$script:BtnDisconnect = $null
$script:BtnOptimize = $null
$script:BtnRestore = $null
$script:BtnDeep = $null
$script:BtnSpeed = $null
$script:BtnSpeedCancel = $null
$script:BtnInternet = $null
$script:BtnRefresh = $null
$script:BtnAddNetwork = $null
$script:BtnDiag = $null
$script:ChkAutoScroll = $null
$script:ChkAutoVPN = $null
$script:ChkAutoRoam = $null
$script:CredentialDialogOpen = $false
$script:PendingCredentialRequest = $null
$script:CredentialSuppressed = @{}
$script:ResumeMonitoringAfterConnect = $false
$script:ResumeInternetAfterConnect = $false
$script:CredentialPreviousSSID = $null
$script:CredentialPreviousProfile = $null
$script:LinkText = "Wi-Fi: --"
$script:RxText = "RX: --"
$script:TxText = "TX: --"
$script:InternetMonitoring = $false
$script:InternetText = "Internet ↓: sin medir"
$script:SpeedTestText = "Prueba: sin medir"
$script:AutoStarted = $false
$script:AutoPendingStart = $false
$script:MonitorPendingStart = $false
$script:AutoCompleted = $false
$script:AutoScanPending = $false
$script:StartupScanSucceeded = $false
$script:GraphSamples = New-Object System.Collections.Generic.List[object]
$script:GraphVersion = 0
$script:GraphPaintedVersion = -1
$script:GraphResources = $null
$script:MemoryLabel = $null
$script:MemoryTimer = $null
$script:MemoryAutoTrimEnabled = (-not $NoMemoryAutoTrim) -and ($MemoryAutoTrimMB -gt 0)
$script:MemoryAutoTrimThresholdMB = $MemoryAutoTrimMB
$script:LastUiSignature = ""
$script:GraphPanel = $null
$script:GraphSummaryLabel = $null
$script:InternetKBps = 0.0
$script:InternetSampleValid = $false
$script:VpnRxKBps = 0.0
$script:VpnTxKBps = 0.0
$script:VpnSampleValid = $false
$script:VpnStatusText = "No detectada"
$script:VpnServer = ""
$script:VpnLocalIP = ""
$script:VpnConnectedSince = [DateTime]::MinValue
$script:VpnDurationSeconds = 0.0
$script:VpnDetailsLabel = $null
$script:ConnectionIconPanel = $null
$script:ConnectionLabel = $null
$script:ConnectionState = "Checking"
$script:ConnectionChecked = $false
$script:WifiAssociated = $false
$script:LinkHealthy = $false
$script:InternetReachable = $false
$script:InternetChecked = $false
$script:VpnRateValid = $false
$script:WiFiRxKBps = 0.0
$script:WiFiTxKBps = 0.0
$script:WiFiSampleValid = $false

function Write-Log {
    param([string]$Message, [string]$Level = "INFO")
    $line = "[$(Get-Date -Format 'HH:mm:ss')] [$Level] $Message"
    [void]$script:LogHistory.Add($line)
    while ($script:LogHistory.Count -gt 2000) { $script:LogHistory.RemoveAt(0) }
    if ($null -eq $script:LogBox) { return }

    $color = [System.Drawing.Color]::FromArgb(209, 213, 219)
    if ($Level -eq "SUCCESS") { $color = [System.Drawing.Color]::FromArgb(52, 211, 153) }
    elseif ($Level -eq "ERROR") { $color = [System.Drawing.Color]::FromArgb(248, 113, 113) }
    elseif ($Level -eq "WARN") { $color = [System.Drawing.Color]::FromArgb(251, 191, 36) }
    elseif ($Level -eq "INFO") { $color = [System.Drawing.Color]::FromArgb(156, 163, 175) }
    elseif ($Level -eq "CYAN") { $color = [System.Drawing.Color]::FromArgb(34, 211, 238) }

    # Se evita Application.DoEvents(): provocaba reentrancia de ticks y clics.
    # El RichTextBox guarda formato por carácter, así que se mantiene acotado:
    # al superar 128 KB se conserva solo la cola reciente del registro.
    if ($script:LogBox.TextLength -gt 131072) {
        $keepLines = 600
        if ($script:LogHistory.Count -lt $keepLines) { $keepLines = $script:LogHistory.Count }
        $recentHistory = @($script:LogHistory.GetRange($script:LogHistory.Count - $keepLines, $keepLines))
        $script:LogBox.Clear()
        $script:LogBox.AppendText(($recentHistory -join "`r`n") + "`r`n")
    }
    else {
        $script:LogBox.SelectionStart = $script:LogBox.TextLength
        $script:LogBox.SelectionLength = 0
        $script:LogBox.SelectionColor = $color
        $script:LogBox.AppendText($line + "`r`n")
    }
    if ($null -ne $script:ChkAutoScroll -and $script:ChkAutoScroll.Checked) { $script:LogBox.ScrollToCaret() }
}

function Update-ConnectionUI {
    if (-not $script:ConnectionChecked) { $script:ConnectionState = "Checking" }
    elseif ($script:WifiAssociated -and -not $script:LinkHealthy) { $script:ConnectionState = "LinkUnhealthy" }
    elseif ($script:WifiAssociated -and $script:LinkHealthy -and -not $script:InternetChecked) { $script:ConnectionState = "CheckingInternet" }
    elseif ($script:WifiAssociated -and $script:LinkHealthy -and $script:InternetReachable) { $script:ConnectionState = "Online" }
    elseif ($script:WifiAssociated -and $script:LinkHealthy) { $script:ConnectionState = "NoInternet" }
    elseif ($script:InternetReachable) { $script:ConnectionState = "InternetOnly" }
    else { $script:ConnectionState = "Disconnected" }

    $text = "Comprobando Internet..."
    $color = [System.Drawing.Color]::FromArgb(148, 163, 184)
    if ($script:ConnectionState -eq "Online") {
        $text = "Wi-Fi saludable + Internet"; $color = [System.Drawing.Color]::FromArgb(52, 211, 153)
    }
    elseif ($script:ConnectionState -eq "NoInternet") {
        $text = "Wi-Fi saludable; sin Internet"; $color = [System.Drawing.Color]::FromArgb(251, 191, 36)
    }
    elseif ($script:ConnectionState -eq "LinkUnhealthy") {
        $text = "Wi-Fi asociado; enlace inestable"; $color = [System.Drawing.Color]::FromArgb(248, 113, 113)
    }
    elseif ($script:ConnectionState -eq "InternetOnly") {
        $text = "Internet confirmado; Wi-Fi no asociado"; $color = [System.Drawing.Color]::FromArgb(34, 211, 238)
    }
    elseif ($script:ConnectionState -eq "Disconnected") {
        $text = "Wi-Fi desconectado"; $color = [System.Drawing.Color]::FromArgb(248, 113, 113)
    }
    if ($null -ne $script:ConnectionLabel) {
        $script:ConnectionLabel.Text = $text
        $script:ConnectionLabel.ForeColor = $color
    }
    if ($null -ne $script:ConnectionIconPanel) { $script:ConnectionIconPanel.Invalidate() }
}

function Update-ConnectionFromPayload {
    param([object]$Payload)
    if ($null -eq $Payload) { return }
    $internetValue = Get-PayloadValue -Payload $Payload -Name 'InternetOnline'
    if ($null -ne $internetValue) {
        $script:InternetReachable = [bool]$internetValue
        $script:InternetChecked = $true
        $script:ConnectionChecked = $true
    }
    $current = Get-PayloadValue -Payload $Payload -Name 'Current'
    $wifiValue = $null
    $linkValue = $null
    if ($null -ne $current) {
        $wifiValue = Get-PayloadValue -Payload $current -Name 'Connected'
        $linkValue = Get-PayloadValue -Payload $current -Name 'LinkHealthy'
    }
    if ($null -eq $wifiValue) { $wifiValue = Get-PayloadValue -Payload $Payload -Name 'WifiConnected' }
    if ($null -eq $linkValue) { $linkValue = Get-PayloadValue -Payload $Payload -Name 'LinkHealthy' }
    if ($null -ne $wifiValue) {
        $script:WifiAssociated = [bool]$wifiValue
        $script:ConnectionChecked = $true
    }
    if ($null -ne $linkValue) {
        $script:LinkHealthy = [bool]$linkValue
        $script:ConnectionChecked = $true
    }
    if (-not $script:WifiAssociated) { $script:LinkHealthy = $false }
    Update-ConnectionUI
}

function Get-ConnectionStateText {
    if (-not $script:ConnectionChecked) { return "Internet: por comprobar" }
    if (-not $script:WifiAssociated) {
        if ($script:InternetChecked -and $script:InternetReachable) { return "Wi-Fi: no asociado; Internet: confirmado" }
        if ($script:InternetChecked) { return "Wi-Fi: no asociado; Internet: no confirmado" }
        return "Wi-Fi: no asociado; Internet: por comprobar"
    }
    if (-not $script:LinkHealthy) {
        $internetText = if (-not $script:InternetChecked) { "por comprobar" } elseif ($script:InternetReachable) { "confirmado" } else { "no confirmado" }
        return "Wi-Fi: asociado; enlace inestable; Internet: $internetText"
    }
    if (-not $script:InternetChecked) { return "Wi-Fi: saludable; Internet: por comprobar" }
    if (-not $script:InternetReachable) { return "Wi-Fi: saludable; Internet: no confirmado" }
    return "Wi-Fi: saludable; Internet: confirmado"
}

function Update-StatusUI {
    param([string]$MainText, [System.Drawing.Color]$MainColor, [string]$SubText = "")
    if ($null -ne $script:StatusLabel) {
        $script:StatusLabel.Text = $MainText
        $script:StatusLabel.ForeColor = $MainColor
    }
    if ($null -ne $script:SubStatusLabel) { $script:SubStatusLabel.Text = $SubText }
}

function Update-SpeedUI {
    if ($null -ne $script:SpeedLabel) {
        $script:SpeedLabel.Text = "$($script:LinkText) | $($script:RxText) | $($script:TxText)`r`n$($script:InternetText)`r`n$($script:SpeedTestText)"
    }
}

function Format-Duration {
    param([double]$Seconds)
    if ($Seconds -lt 0 -or [double]::IsNaN($Seconds) -or [double]::IsInfinity($Seconds)) { $Seconds = 0.0 }
    $span = [TimeSpan]::FromSeconds($Seconds)
    return ("{0:00}:{1:00}:{2:00}" -f [int]$span.TotalHours, $span.Minutes, $span.Seconds)
}

function Update-VpnDetailsUI {
    if ($null -eq $script:VpnDetailsLabel) { return }
    $durationSeconds = [double]$script:VpnDurationSeconds
    if ($script:VpnSampleValid -and $script:VpnConnectedSince -ne ([DateTime]::MinValue)) {
        $durationSeconds = [math]::Max($durationSeconds, ((Get-Date) - $script:VpnConnectedSince).TotalSeconds)
    }
    $status = if ([string]::IsNullOrWhiteSpace($script:VpnStatusText)) { "No detectada" } else { $script:VpnStatusText }
    $server = if ([string]::IsNullOrWhiteSpace($script:VpnServer)) { "no detectado" } else { $script:VpnServer }
    $localIP = if ([string]::IsNullOrWhiteSpace($script:VpnLocalIP)) { "no detectada" } else { $script:VpnLocalIP }
    $duration = Format-Duration -Seconds $durationSeconds
    $script:VpnDetailsLabel.Text = "VPN: $status | Duración: $duration`r`nServidor: $server | IP local: $localIP"
}

function Update-GraphSummary {
    if ($null -eq $script:GraphSummaryLabel) { return }
    $parts = New-Object System.Collections.Generic.List[string]
    if ($script:WiFiSampleValid) {
        [void]$parts.Add("Wi-Fi RX/TX: $([math]::Round($script:WiFiRxKBps, 2)) / $([math]::Round($script:WiFiTxKBps, 2)) KB/s")
    }
    if ($script:InternetSampleValid) { [void]$parts.Add("Internet ↓: $([math]::Round($script:InternetKBps, 1)) KB/s") }
    if ($script:VpnRateValid) {
        [void]$parts.Add("VPN ↓: $([math]::Round($script:VpnRxKBps, 1)) KB/s | ↑: $([math]::Round($script:VpnTxKBps, 1)) KB/s")
    }
    if ($parts.Count -eq 0) { $script:GraphSummaryLabel.Text = "Esperando mediciones reales..." }
    else { $script:GraphSummaryLabel.Text = ($parts -join " | ") }
    Update-VpnDetailsUI
}

function Add-GraphSample {
    param(
        [double]$InternetKBps = 0.0, [double]$VpnRxKBps = 0.0, [double]$VpnTxKBps = 0.0,
        [double]$WiFiRxKBps = 0.0, [double]$WiFiTxKBps = 0.0,
        [bool]$HasWiFi = $false, [bool]$HasInternet = $false, [bool]$HasVpn = $false
    )
    $sample = [pscustomobject]@{
        Timestamp = [DateTime]::UtcNow; InternetKBps = $InternetKBps
        WiFiRxKBps = $WiFiRxKBps; WiFiTxKBps = $WiFiTxKBps
        VpnRxKBps = $VpnRxKBps; VpnTxKBps = $VpnTxKBps
        HasWiFi = $HasWiFi; HasInternet = $HasInternet; HasVpn = $HasVpn
    }
    [void]$script:GraphSamples.Add($sample)
    while ($script:GraphSamples.Count -gt 120) { $script:GraphSamples.RemoveAt(0) }
    # Solo se repinta cuando entra una muestra nueva; antes bastaba con que
    # venciera el temporizador para invalidar el panel dos veces por segundo.
    $script:GraphVersion++
    Update-GraphSummary
    if ($null -ne $script:GraphPanel) { $script:GraphPanel.Invalidate() }
}

function Draw-ConnectionIcon {
    param([System.Drawing.Graphics]$Graphics, [System.Drawing.Rectangle]$Bounds, [string]$State)
    $color = [System.Drawing.Color]::FromArgb(148, 163, 184)
    if ($State -eq "Online") { $color = [System.Drawing.Color]::FromArgb(52, 211, 153) }
    elseif ($State -eq "NoInternet") { $color = [System.Drawing.Color]::FromArgb(251, 191, 36) }
    elseif ($State -eq "LinkUnhealthy") { $color = [System.Drawing.Color]::FromArgb(248, 113, 113) }
    elseif ($State -eq "Disconnected") { $color = [System.Drawing.Color]::FromArgb(248, 113, 113) }
    elseif ($State -eq "InternetOnly") { $color = [System.Drawing.Color]::FromArgb(34, 211, 238) }
    $pen = New-Object System.Drawing.Pen($color, 2)
    $pen.StartCap = [System.Drawing.Drawing2D.LineCap]::Round
    $pen.EndCap = [System.Drawing.Drawing2D.LineCap]::Round
    try {
        $centerX = $Bounds.Left + 16
        $centerY = $Bounds.Bottom - 7
        foreach ($radius in @(6, 11, 16)) {
            $Graphics.DrawArc($pen, [float]($centerX - $radius), [float]($centerY - $radius), [float]($radius * 2), [float]($radius * 2), [float]180, [float]180)
        }
        $Graphics.FillEllipse($pen.Brush, [float]($centerX - 2), [float]($centerY - 2), [float]4, [float]4)

        $markX = $Bounds.Right - 8
        $markY = $Bounds.Top + 10
        if ($State -eq "Online") {
            $Graphics.DrawLine($pen, [float]($markX - 7), [float]$markY, [float]($markX - 2), [float]($markY + 5))
            $Graphics.DrawLine($pen, [float]($markX - 2), [float]($markY + 5), [float]($markX + 6), [float]($markY - 5))
        }
        elseif ($State -eq "NoInternet") {
            $Graphics.DrawLine($pen, [float]$markX, [float]$markY, [float]$markX, [float]($markY + 8))
            $Graphics.FillEllipse($pen.Brush, [float]($markX - 1.5), [float]($markY + 11), [float]3, [float]3)
        }
        elseif ($State -eq "LinkUnhealthy") {
            $Graphics.DrawLine($pen, [float]($markX - 5), [float]$markY, [float]($markX + 5), [float]($markY + 10))
            $Graphics.DrawLine($pen, [float]($markX + 5), [float]$markY, [float]($markX - 5), [float]($markY + 10))
        }
        elseif ($State -eq "Disconnected") {
            $Graphics.DrawLine($pen, [float]($Bounds.Left + 3), [float]($Bounds.Top + 3), [float]($Bounds.Right - 3), [float]($Bounds.Bottom - 3))
        }
        elseif ($State -eq "InternetOnly") {
            $Graphics.DrawEllipse($pen, [float]($markX - 7), [float]($markY - 7), [float]14, [float]14)
            $Graphics.DrawLine($pen, [float]($markX - 7), [float]$markY, [float]($markX + 7), [float]$markY)
            $Graphics.DrawLine($pen, [float]$markX, [float]($markY - 7), [float]$markX, [float]($markY + 7))
        }
        else {
            $Graphics.DrawEllipse($pen, [float]($markX - 5), [float]($markY - 5), [float]10, [float]10)
        }
    }
    finally { $pen.Dispose() }
}

# Los recursos GDI+ del gráfico se crean una sola vez. Antes se instanciaban y
# destruían en cada repintado (dos veces por segundo durante horas), lo que
# generaba basura administrada y presión constante sobre el recolector.
function Get-GraphResources {
    if ($null -ne $script:GraphResources) { return $script:GraphResources }

    $series = @(
        @{ Name = "WiFi RX"; Color = [System.Drawing.Color]::FromArgb(96, 165, 250); Kind = "WiFiRx" },
        @{ Name = "WiFi TX"; Color = [System.Drawing.Color]::FromArgb(34, 211, 238); Kind = "WiFiTx" },
        @{ Name = "Internet"; Color = [System.Drawing.Color]::FromArgb(52, 211, 153); Kind = "Internet" },
        @{ Name = "VPN RX"; Color = [System.Drawing.Color]::FromArgb(167, 139, 250); Kind = "VpnRx" },
        @{ Name = "VPN TX"; Color = [System.Drawing.Color]::FromArgb(251, 191, 36); Kind = "VpnTx" }
    )
    $seriesPens = New-Object System.Collections.Generic.List[object]
    $seriesBrushes = New-Object System.Collections.Generic.List[object]
    foreach ($item in $series) {
        $pen = [System.Drawing.Pen]::new($item.Color, 2)
        $pen.StartCap = [System.Drawing.Drawing2D.LineCap]::Round
        $pen.EndCap = [System.Drawing.Drawing2D.LineCap]::Round
        [void]$seriesPens.Add($pen)
        [void]$seriesBrushes.Add([System.Drawing.SolidBrush]::new([System.Drawing.Color]::FromArgb(38, $item.Color)))
    }

    $gridPen = [System.Drawing.Pen]::new([System.Drawing.Color]::FromArgb(51, 65, 85), 1)
    $gridPen.DashStyle = [System.Drawing.Drawing2D.DashStyle]::Dash

    $resources = [pscustomobject]@{
        TitleFont = [System.Drawing.Font]::new("Segoe UI", 9, [System.Drawing.FontStyle]::Bold)
        ValueFont = [System.Drawing.Font]::new("Segoe UI", 10, [System.Drawing.FontStyle]::Bold)
        SmallFont = [System.Drawing.Font]::new("Segoe UI", 7, [System.Drawing.FontStyle]::Regular)
        TitleBrush = [System.Drawing.SolidBrush]::new([System.Drawing.Color]::FromArgb(226, 232, 240))
        SmallBrush = [System.Drawing.SolidBrush]::new([System.Drawing.Color]::FromArgb(148, 163, 184))
        GridPen = $gridPen
        Series = $series
        SeriesPens = $seriesPens.ToArray()
        SeriesBrushes = $seriesBrushes.ToArray()
        LegendPens = @(
            [System.Drawing.Pen]::new([System.Drawing.Color]::FromArgb(96, 165, 250), 2),
            [System.Drawing.Pen]::new([System.Drawing.Color]::FromArgb(34, 211, 238), 2),
            [System.Drawing.Pen]::new([System.Drawing.Color]::FromArgb(52, 211, 153), 2),
            [System.Drawing.Pen]::new([System.Drawing.Color]::FromArgb(167, 139, 250), 2),
            [System.Drawing.Pen]::new([System.Drawing.Color]::FromArgb(251, 191, 36), 2)
        )
    }
    $script:GraphResources = $resources
    return $resources
}

function Clear-GraphResources {
    if ($null -eq $script:GraphResources) { return }
    $resources = $script:GraphResources
    foreach ($item in @($resources.TitleFont, $resources.ValueFont, $resources.SmallFont,
                        $resources.TitleBrush, $resources.SmallBrush, $resources.GridPen)) {
        if ($null -ne $item) { try { $item.Dispose() } catch { } }
    }
    foreach ($item in $resources.SeriesPens) { if ($null -ne $item) { try { $item.Dispose() } catch { } } }
    foreach ($item in $resources.SeriesBrushes) { if ($null -ne $item) { try { $item.Dispose() } catch { } } }
    foreach ($item in $resources.LegendPens) { if ($null -ne $item) { try { $item.Dispose() } catch { } } }
    $script:GraphResources = $null
}

function Draw-Graph {
    param([System.Drawing.Graphics]$Graphics, [System.Drawing.Rectangle]$Bounds)

    $resources = Get-GraphResources
    $titleFont = $resources.TitleFont
    $valueFont = $resources.ValueFont
    $smallFont = $resources.SmallFont
    $titleBrush = $resources.TitleBrush
    $smallBrush = $resources.SmallBrush
    $gridPen = $resources.GridPen
    $Graphics.Clear([System.Drawing.Color]::FromArgb(10, 14, 23))
    $Graphics.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
    $Graphics.DrawString("Tráfico en tiempo real", $titleFont, $titleBrush, 10, 5)
    $plotLeft = 58
    $plotRight = [math]::Max($plotLeft + 20, $Bounds.Width - 12)
    $plotTop = 36
    $plotBottom = [math]::Max($plotTop + 20, $Bounds.Height - 58)
    $plotWidth = $plotRight - $plotLeft
    $plotHeight = $plotBottom - $plotTop
    if ($plotWidth -lt 20 -or $plotHeight -lt 20) { return }

    $maxValue = 10.0
    $hasValidSeries = $false
    foreach ($sample in $script:GraphSamples) {
        if ($sample.HasWiFi -or $sample.HasInternet -or $sample.HasVpn) { $hasValidSeries = $true }
        if ($sample.HasWiFi) {
            if ($sample.WiFiRxKBps -gt $maxValue) { $maxValue = [double]$sample.WiFiRxKBps }
            if ($sample.WiFiTxKBps -gt $maxValue) { $maxValue = [double]$sample.WiFiTxKBps }
        }
        if ($sample.HasInternet -and $sample.InternetKBps -gt $maxValue) { $maxValue = [double]$sample.InternetKBps }
        if ($sample.HasVpn) {
            if ($sample.VpnRxKBps -gt $maxValue) { $maxValue = [double]$sample.VpnRxKBps }
            if ($sample.VpnTxKBps -gt $maxValue) { $maxValue = [double]$sample.VpnTxKBps }
        }
    }
    $maxValue = [math]::Ceiling($maxValue / 10.0) * 10.0
    if ($maxValue -le 0) { $maxValue = 10.0 }
    for ($i = 0; $i -le 3; $i++) {
        $y = $plotBottom - (($plotHeight * $i) / 3.0)
        $Graphics.DrawLine($gridPen, [float]$plotLeft, [float]$y, [float]$plotRight, [float]$y)
        $axisValue = [math]::Round(($maxValue * $i / 3.0), 1)
        $Graphics.DrawString(("$axisValue KB/s"), $smallFont, $smallBrush, 3, [float]($y - 7))
    }

    $count = $script:GraphSamples.Count
    if (-not $hasValidSeries) {
        $Graphics.DrawString("Esperando mediciones reales; inicia la vigilancia", $smallFont, $smallBrush, $plotLeft + 8, ($plotTop + ($plotHeight / 2.0)))
    }
    else {
        $graphEnd = $script:GraphSamples[$count - 1].Timestamp
        $firstTimestamp = $script:GraphSamples[0].Timestamp
        $sampleSpan = ($graphEnd - $firstTimestamp).TotalSeconds
        if ($sampleSpan -gt 120) {
            $graphStart = $graphEnd.AddSeconds(-120); $graphSpan = 120.0
        }
        else {
            $graphStart = $firstTimestamp; $graphSpan = [math]::Max(1.0, $sampleSpan)
        }
        $series = $resources.Series
        for ($seriesIndex = 0; $seriesIndex -lt $series.Count; $seriesIndex++) {
            $item = $series[$seriesIndex]
            $points = [System.Collections.Generic.List[System.Drawing.PointF]]::new()
            for ($i = 0; $i -lt $count; $i++) {
                $sample = $script:GraphSamples[$i]
                $hasValue = $false
                $value = 0.0
                if ($item.Kind -eq "WiFiRx") {
                    $hasValue = [bool]$sample.HasWiFi; $value = [double]$sample.WiFiRxKBps
                }
                elseif ($item.Kind -eq "WiFiTx") {
                    $hasValue = [bool]$sample.HasWiFi; $value = [double]$sample.WiFiTxKBps
                }
                elseif ($item.Kind -eq "Internet") {
                    $hasValue = [bool]$sample.HasInternet; $value = [double]$sample.InternetKBps
                }
                elseif ($item.Kind -eq "VpnRx") {
                    $hasValue = [bool]$sample.HasVpn; $value = [double]$sample.VpnRxKBps
                }
                else {
                    $hasValue = [bool]$sample.HasVpn; $value = [double]$sample.VpnTxKBps
                }
                if (-not $hasValue) { continue }
                $elapsedSeconds = ($sample.Timestamp - $graphStart).TotalSeconds
                if ($elapsedSeconds -lt 0) { continue }
                $x = $plotLeft + ([math]::Min(1.0, ($elapsedSeconds / $graphSpan)) * $plotWidth)
                $y = $plotBottom - ([math]::Min(1.0, ($value / $maxValue)) * $plotHeight)
                [void]$points.Add([System.Drawing.PointF]::new([float]$x, [float]$y))
            }
            if ($points.Count -eq 0) { continue }

            # GraphicsPath evita pasar Object[] a overloads de GDI+. El lápiz y
            # el relleno son objetos reutilizados del conjunto de recursos.
            $path = [System.Drawing.Drawing2D.GraphicsPath]::new()
            $areaBrush = $resources.SeriesBrushes[$seriesIndex]
            $pen = $resources.SeriesPens[$seriesIndex]
            try {
                $firstPoint = $points[0]
                $lastPoint = $points[$points.Count - 1]
                $path.AddLine([float]($firstPoint.X), [float]$plotBottom, [float]($firstPoint.X), [float]($firstPoint.Y))
                for ($pointIndex = 1; $pointIndex -lt $points.Count; $pointIndex++) {
                    $previousPoint = $points[$pointIndex - 1]
                    $currentPoint = $points[$pointIndex]
                    $path.AddLine([float]($previousPoint.X), [float]($previousPoint.Y), [float]($currentPoint.X), [float]($currentPoint.Y))
                }
                $path.AddLine([float]($lastPoint.X), [float]($lastPoint.Y), [float]($lastPoint.X), [float]$plotBottom)
                $path.CloseFigure()
                $Graphics.FillPath($areaBrush, $path)

                if ($points.Count -eq 1) {
                    $Graphics.FillEllipse($pen.Brush, [float]($firstPoint.X - 3), [float]($firstPoint.Y - 3), 6.0, 6.0)
                }
                else {
                    for ($pointIndex = 1; $pointIndex -lt $points.Count; $pointIndex++) {
                        $previousPoint = $points[$pointIndex - 1]
                        $currentPoint = $points[$pointIndex]
                        $Graphics.DrawLine($pen, [float]($previousPoint.X), [float]($previousPoint.Y), [float]($currentPoint.X), [float]($currentPoint.Y))
                    }
                }
            }
            finally {
                # El lápiz y el relleno pertenecen al conjunto de recursos
                # compartido: no se destruyen en cada repintado.
                $path.Dispose()
            }
        }
    }

    if ($Bounds.Width -ge 500) {
        $currentText = if ($script:WiFiSampleValid) {
            "Wi-Fi RX $([math]::Round($script:WiFiRxKBps, 2)) | TX $([math]::Round($script:WiFiTxKBps, 2)) KB/s"
        }
        elseif ($script:InternetSampleValid) {
            "Internet ↓ $([math]::Round($script:InternetKBps, 1)) KB/s"
        }
        else { "Sin mediciones de tráfico" }
        $Graphics.DrawString($currentText, $valueFont, $titleBrush, [float]($Bounds.Width - 330), 6)
    }

    $legendY = $Bounds.Height - 45
    $legendX = 12
    $wifiRxLegend = if ($script:WiFiSampleValid) { [string][math]::Round($script:WiFiRxKBps, 2) } else { "--" }
    $wifiTxLegend = if ($script:WiFiSampleValid) { [string][math]::Round($script:WiFiTxKBps, 2) } else { "--" }
    $internetLegend = if ($script:InternetSampleValid) { [string][math]::Round($script:InternetKBps, 1) } else { "--" }
    $vpnRxLegend = if ($script:VpnRateValid) { [string][math]::Round($script:VpnRxKBps, 2) } else { "--" }
    $vpnTxLegend = if ($script:VpnRateValid) { [string][math]::Round($script:VpnTxKBps, 2) } else { "--" }
    $legends = @(
        @{ Text = "WiFi RX $wifiRxLegend KB/s"; Color = [System.Drawing.Color]::FromArgb(96, 165, 250) },
        @{ Text = "WiFi TX $wifiTxLegend KB/s"; Color = [System.Drawing.Color]::FromArgb(34, 211, 238) },
        @{ Text = "Internet $internetLegend KB/s"; Color = [System.Drawing.Color]::FromArgb(52, 211, 153) },
        @{ Text = "VPN RX $vpnRxLegend KB/s"; Color = [System.Drawing.Color]::FromArgb(167, 139, 250) },
        @{ Text = "VPN TX $vpnTxLegend KB/s"; Color = [System.Drawing.Color]::FromArgb(251, 191, 36) }
    )
    for ($legendIndex = 0; $legendIndex -lt $legends.Count; $legendIndex++) {
        $item = $legends[$legendIndex]
        $legendText = [string]$item.Text
        $legendWidth = 25 + [int]($Graphics.MeasureString($legendText, $smallFont).Width)
        if ($legendX -gt 12 -and ($legendX + $legendWidth -gt $plotRight)) {
            $legendX = 12
            $legendY += 15
        }
        if ($legendY + 12 -gt $Bounds.Height) { break }
        $legendPen = $resources.LegendPens[$legendIndex]
        $Graphics.DrawLine($legendPen, [float]$legendX, [float]($legendY + 7), [float]($legendX + 14), [float]($legendY + 7))
        $Graphics.DrawString($legendText, $smallFont, $smallBrush, [float]($legendX + 19), [float]$legendY)
        $legendX += $legendWidth
    }
}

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
        [int]$Width = 140
    )
    $button = New-Object System.Windows.Forms.Button
    $button.Text = $Text
    $button.AutoSize = $false
    # Dock Fill hace que un botón ocupe toda la fila disponible. En este layout
    # eso producía botones gigantes al redimensionar o al sobrar espacio vertical.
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

function Update-ControlState {
    if ($null -eq $script:BtnConnect) { return }
    # Scan y Speed también usan WLAN/red; no deben solaparse con cambios de red.
    $actionNames = @('Auto', 'Connect', 'Optimize', 'Restore', 'DeepRepair', 'Disconnect', 'Diagnostic', 'Speed', 'Scan')
    $actionBusy = @($script:BackgroundJobs.Values | Where-Object { $_.Name -in $actionNames -and $_.State -eq 'Running' }).Count -gt 0
    $speedRunning = @($script:BackgroundJobs.Values | Where-Object { $_.Name -eq 'Speed' -and $_.State -eq 'Running' }).Count -gt 0

    $script:BtnConnect.Enabled = -not $actionBusy
    $script:BtnOptimize.Enabled = -not $actionBusy
    $script:BtnRestore.Enabled = ($script:HasBackup -and -not $actionBusy)
    $script:BtnDeep.Enabled = -not $actionBusy
    $script:BtnDisconnect.Enabled = -not $actionBusy
    $script:BtnDiag.Enabled = -not $actionBusy
    $script:BtnRefresh.Enabled = -not $actionBusy
    $script:ListNetworks.Enabled = (-not $actionBusy -and -not $script:CredentialDialogOpen)
    if ($null -ne $script:BtnAddNetwork) {
        $script:BtnAddNetwork.Enabled = (-not $actionBusy -and -not $script:CredentialDialogOpen -and $null -ne $script:ListNetworks.SelectedItem)
    }
    if ($null -ne $script:ChkAutoRoam) { $script:ChkAutoRoam.Enabled = -not $script:CredentialDialogOpen }
    # El worker puede recuperar el perfil desde la interfaz actual. No bloquear
    # la vigilancia en la UI si el payload todavía no tiene ProfileName.
    $script:BtnStart.Enabled = (-not $actionBusy -and -not $script:Monitoring -and (-not [string]::IsNullOrWhiteSpace($script:TargetSSID)))
    $script:BtnStop.Enabled = $script:Monitoring
    $script:BtnSpeed.Enabled = -not $actionBusy
    $script:BtnSpeedCancel.Enabled = $speedRunning
    if ($null -ne $script:BtnInternet) {
        $script:BtnInternet.Enabled = ($script:InternetMonitoring -or -not $actionBusy)
        if ($script:InternetMonitoring) { $script:BtnInternet.Text = "Detener Internet" }
        else { $script:BtnInternet.Text = "Internet en vivo" }
    }
}

function Save-WiFiProfile {
    param([string]$SSID, [string]$AdapterName, [string]$Password, [string]$Auth, [string]$AdapterGuid = "")

    if ([string]::IsNullOrWhiteSpace($SSID)) {
        return [pscustomobject]@{ Success = $false; ProfileName = $null; Message = "El SSID está vacío." }
    }
    if ($Auth -match '(?i)802\.1X|enterprise|empresarial|\bEAP\b') {
        return [pscustomobject]@{ Success = $false; ProfileName = $null; Message = "Las redes empresariales/802.1X deben configurarse desde Windows con su certificado o credenciales." }
    }
    $isOpen = ($Auth -match '(?i)\b(open|abierta|sin autenticaci)')
    if ([string]::IsNullOrWhiteSpace($Auth)) {
        return [pscustomobject]@{ Success = $false; ProfileName = $null; Message = "No se pudo determinar el tipo de autenticación de la red." }
    }

    $isWpa3 = ($Auth -match '(?i)WPA3|SAE')
    $isHexKey = ($Password -match '^[0-9A-Fa-f]{64}$')
    if (-not $isOpen) {
        if ([string]::IsNullOrEmpty($Password)) {
            return [pscustomobject]@{ Success = $false; ProfileName = $null; Message = "Introduce la contraseña de la red." }
        }
        $asciiPassword = [System.Text.Encoding]::ASCII.GetString([System.Text.Encoding]::ASCII.GetBytes($Password))
        if ($asciiPassword -cne $Password) {
            return [pscustomobject]@{ Success = $false; ProfileName = $null; Message = "La clave debe contener caracteres ASCII; Windows no aceptó caracteres no compatibles." }
        }
        if ($isWpa3 -and $isHexKey) {
            return [pscustomobject]@{ Success = $false; ProfileName = $null; Message = "WPA3 requiere una frase de 8 a 63 caracteres, no una clave hexadecimal de 64." }
        }
        if (-not $isHexKey -and ($Password.Length -lt 8 -or $Password.Length -gt 63)) {
            return [pscustomobject]@{ Success = $false; ProfileName = $null; Message = "La frase WPA/WPA2/WPA3 debe tener entre 8 y 63 caracteres." }
        }
    }

    $guidText = [string]$AdapterGuid
    if ([string]::IsNullOrWhiteSpace($guidText)) {
        Import-Module NetAdapter -ErrorAction SilentlyContinue
        $adapter = $null
        if (-not [string]::IsNullOrWhiteSpace($AdapterName)) {
            $adapter = Get-NetAdapter -Name $AdapterName -ErrorAction SilentlyContinue | Select-Object -First 1
        }
        if ($null -eq $adapter) { $adapter = Get-WiFiAdapter }
        if ($null -eq $adapter) {
            return [pscustomobject]@{ Success = $false; ProfileName = $null; Message = "No se detectó el adaptador Wi-Fi." }
        }
        $guidText = [string](Get-PayloadValue -Payload $adapter -Name 'InterfaceGuid')
        if ([string]::IsNullOrWhiteSpace($guidText)) { $guidText = [string](Get-PayloadValue -Payload $adapter -Name 'GUID') }
    }
    $interfaceGuid = [Guid]::Empty
    try { $interfaceGuid = [Guid]$guidText }
    catch {
        return [pscustomobject]@{ Success = $false; ProfileName = $null; Message = "No se pudo obtener el GUID del adaptador Wi-Fi." }
    }
    if ($interfaceGuid -eq [Guid]::Empty) {
        return [pscustomobject]@{ Success = $false; ProfileName = $null; Message = "El adaptador no expone un GUID válido para Windows WLAN." }
    }

    try {
        if (-not ('WiFiShieldNativeMethods' -as [type])) {
            Add-Type -ErrorAction Stop -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class WiFiShieldNativeMethods
{
    [DllImport("wlanapi.dll")]
    public static extern uint WlanOpenHandle(uint clientVersion, IntPtr reserved, out uint negotiatedVersion, out IntPtr clientHandle);
    [DllImport("wlanapi.dll")]
    public static extern uint WlanCloseHandle(IntPtr clientHandle, IntPtr reserved);
    [DllImport("wlanapi.dll", CharSet = CharSet.Unicode)]
    public static extern uint WlanSetProfile(
        IntPtr clientHandle,
        [In] ref Guid interfaceGuid,
        uint flags,
        [MarshalAs(UnmanagedType.LPWStr)] string profileXml,
        IntPtr allUserProfileSecurity,
        [MarshalAs(UnmanagedType.Bool)] bool overwrite,
        IntPtr reserved,
        out uint reasonCode);
}
'@
        }
    }
    catch {
        return [pscustomobject]@{ Success = $false; ProfileName = $null; Message = "No se pudo cargar la API nativa de Windows WLAN: $($_.Exception.Message)" }
    }

    $escapedSsid = [System.Security.SecurityElement]::Escape($SSID)
    $escapedPassword = if ([string]::IsNullOrEmpty($Password)) { "" } else { [System.Security.SecurityElement]::Escape($Password) }
    $authentication = if ($isOpen) { "open" } elseif ($isWpa3) { "WPA3SAE" } else { "WPA2PSK" }
    $encryption = if ($isOpen) { "none" } else { "AES" }
    $keyType = if ($isHexKey -and -not $isWpa3 -and -not $isOpen) { "networkKey" } else { "passPhrase" }
    $transitionMode = if ($isWpa3) { '<transitionMode xmlns="http://www.microsoft.com/networking/WLAN/profile/v4">true</transitionMode>' } else { "" }
    $sharedKey = if ($isOpen) { "" } else {
        @"
<sharedKey>
<keyType>$keyType</keyType>
<protected>false</protected>
<keyMaterial>$escapedPassword</keyMaterial>
</sharedKey>
"@
    }
    $profileXml = @"
<?xml version="1.0" encoding="UTF-8"?>
<WLANProfile xmlns="http://www.microsoft.com/networking/WLAN/profile/v1">
<name>$escapedSsid</name>
<SSIDConfig><SSID><name>$escapedSsid</name></SSID></SSIDConfig>
<connectionType>ESS</connectionType>
<connectionMode>manual</connectionMode>
<autoSwitch>false</autoSwitch>
<MSM><security><authEncryption>
<authentication>$authentication</authentication>
<encryption>$encryption</encryption>
<useOneX>false</useOneX>
$transitionMode
</authEncryption>
$sharedKey
</security></MSM>
</WLANProfile>
"@

    $handle = [IntPtr]::Zero
    $negotiatedVersion = [uint32]0
    $reasonCode = [uint32]0
    try {
        $result = [WiFiShieldNativeMethods]::WlanOpenHandle(2, [IntPtr]::Zero, [ref]$negotiatedVersion, [ref]$handle)
        if ($result -ne 0) {
            return [pscustomobject]@{ Success = $false; ProfileName = $null; Message = "WlanOpenHandle falló con código $result." }
        }
        # WLAN_PROFILE_USER (2): Windows guarda el perfil para el usuario actual
        # y cifra la clave en su almacén. No se crea ningún XML en disco.
        $result = [WiFiShieldNativeMethods]::WlanSetProfile(
            $handle, [ref]$interfaceGuid, [uint32]2, $profileXml,
            [IntPtr]::Zero, $true, [IntPtr]::Zero, [ref]$reasonCode)
        if ($result -ne 0) {
            return [pscustomobject]@{ Success = $false; ProfileName = $null; Message = "Windows rechazó el perfil (código $result; razón $reasonCode)." }
        }
        return [pscustomobject]@{
            Success = $true; ProfileName = $SSID
            Message = "Perfil de '$SSID' guardado por Windows para el usuario actual."
        }
    }
    catch {
        # No se incluye el mensaje de la excepción: podría contener el XML con la clave.
        return [pscustomobject]@{ Success = $false; ProfileName = $null; Message = "No se pudo guardar el perfil con Windows (tipo de error: $($_.Exception.GetType().FullName))." }
    }
    finally {
        if ($handle -ne [IntPtr]::Zero) { [void][WiFiShieldNativeMethods]::WlanCloseHandle($handle, [IntPtr]::Zero) }
        $profileXml = $null; $sharedKey = $null; $escapedPassword = $null; $asciiPassword = $null; $Password = $null
    }
}

function Show-WiFiCredentialDialog {
    param([string]$SSID, [string]$Auth)

    $isOpen = ($Auth -match '(?i)\b(open|abierta|sin autenticaci)')
    $dialog = New-Object System.Windows.Forms.Form
    $dialog.Text = "Autorizar red Wi-Fi"
    $dialog.ClientSize = New-Object System.Drawing.Size(570, 292)
    $dialog.FormBorderStyle = 'FixedDialog'
    $dialog.MaximizeBox = $false; $dialog.MinimizeBox = $false
    $dialog.ShowInTaskbar = $false; $dialog.StartPosition = 'CenterParent'
    $dialog.BackColor = [System.Drawing.Color]::FromArgb(15, 23, 42)
    $dialog.ForeColor = [System.Drawing.Color]::FromArgb(226, 232, 240)
    $dialog.Font = New-Object System.Drawing.Font("Segoe UI", 9)

    $title = New-UILabel -Text "Guardar y conectarse a una red sin perfil" -Size 12 -Bold $true -Color ([System.Drawing.Color]::FromArgb(34, 211, 238))
    $title.AutoSize = $false; $title.Location = New-Object System.Drawing.Point(20, 14); $title.Size = New-Object System.Drawing.Size(530, 28)
    $dialog.Controls.Add($title)
    $description = New-UILabel -Text "Windows guardará el perfil de '$SSID' para el usuario actual. La clave se cifrará en el almacén de Windows; el script no la guardará, exportará ni escribirá en el registro." -Size 8.5 -Color ([System.Drawing.Color]::FromArgb(203, 213, 225))
    $description.AutoSize = $false; $description.Location = New-Object System.Drawing.Point(20, 48); $description.Size = New-Object System.Drawing.Size(530, 66)
    $dialog.Controls.Add($description)
    $passwordLabelText = if ($isOpen) { "Contraseña (no requerida)" } else { "Contraseña" }
    $passwordLabel = New-UILabel -Text $passwordLabelText -Size 9 -Color ([System.Drawing.Color]::FromArgb(226, 232, 240))
    $passwordLabel.Location = New-Object System.Drawing.Point(20, 126)
    $dialog.Controls.Add($passwordLabel)
    $passwordBox = New-Object System.Windows.Forms.TextBox
    $passwordBox.Location = New-Object System.Drawing.Point(155, 122); $passwordBox.Size = New-Object System.Drawing.Size(395, 25)
    $passwordBox.UseSystemPasswordChar = $true
    $passwordBox.Enabled = -not $isOpen
    $dialog.Controls.Add($passwordBox)
    $consent = New-Object System.Windows.Forms.CheckBox
    $consent.Text = "Autorizo crear o actualizar este perfil en Windows y conectarme"
    $consent.Location = New-Object System.Drawing.Point(20, 163); $consent.Size = New-Object System.Drawing.Size(530, 28)
    $consent.ForeColor = [System.Drawing.Color]::FromArgb(226, 232, 240)
    $dialog.Controls.Add($consent)
    $okButton = New-UIButton -Text "Guardar y conectar" -BackColor ([System.Drawing.Color]::FromArgb(5, 150, 105)) -ForeColor ([System.Drawing.Color]::White) -Height 30 -FontSize 8.5
    $okButton.Dock = 'None'; $okButton.Location = New-Object System.Drawing.Point(285, 235); $okButton.Size = New-Object System.Drawing.Size(145, 30); $okButton.Enabled = $false
    $dialog.Controls.Add($okButton)
    $cancelButton = New-UIButton -Text "Cancelar" -BackColor ([System.Drawing.Color]::FromArgb(51, 65, 85)) -ForeColor ([System.Drawing.Color]::White) -Height 30 -FontSize 8.5
    $cancelButton.Dock = 'None'; $cancelButton.Location = New-Object System.Drawing.Point(440, 235); $cancelButton.Size = New-Object System.Drawing.Size(110, 30)
    $dialog.Controls.Add($cancelButton)
    $dialog.AcceptButton = $okButton; $dialog.CancelButton = $cancelButton
    $consent.Add_CheckedChanged({ $okButton.Enabled = $consent.Checked })
    $okButton.Add_Click({
        if (-not $consent.Checked) { return }
        if (-not $isOpen -and [string]::IsNullOrEmpty($passwordBox.Text)) {
            [System.Windows.Forms.MessageBox]::Show("Introduce la contraseña antes de continuar.", "Contraseña requerida", [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Warning)
            return
        }
        $dialog.DialogResult = [System.Windows.Forms.DialogResult]::OK
        $dialog.Close()
    })
    $cancelButton.Add_Click({ $dialog.DialogResult = [System.Windows.Forms.DialogResult]::Cancel; $dialog.Close() })
    $dialog.Add_Shown({ if (-not $isOpen) { $passwordBox.Focus() } else { $consent.Focus() } })

    $approved = $false
    $password = $null
    try {
        $result = $dialog.ShowDialog($form)
        $approved = ($result -eq [System.Windows.Forms.DialogResult]::OK -and $consent.Checked)
        if ($approved) { $password = $passwordBox.Text }
    }
    finally {
        $passwordBox.Clear(); $passwordBox.Dispose(); $dialog.Dispose()
    }
    return [pscustomobject]@{ Approved = $approved; Password = $password; SSID = $SSID; Auth = $Auth }
}

function Prompt-AndSaveWiFiProfile {
    param([string]$SSID, [string]$AdapterName, [string]$Auth, [string]$AdapterGuid = "")

    $credentials = Show-WiFiCredentialDialog -SSID $SSID -Auth $Auth
    if (-not $credentials.Approved) { return $null }
    try {
        return (Save-WiFiProfile -SSID $SSID -AdapterName $AdapterName -Password $credentials.Password -Auth $Auth -AdapterGuid $AdapterGuid)
    }
    finally {
        $credentials.Password = $null
        $credentials = $null
    }
}

function Resume-WiFiAfterCredential {
    param([bool]$ConnectionSucceeded = $false)

    $resumeMonitoring = $script:ResumeMonitoringAfterConnect
    $resumeInternet = $script:ResumeInternetAfterConnect
    $previousSSID = $script:CredentialPreviousSSID
    $previousProfile = $script:CredentialPreviousProfile
    $script:ResumeMonitoringAfterConnect = $false
    $script:ResumeInternetAfterConnect = $false
    $script:CredentialPreviousSSID = $null
    $script:CredentialPreviousProfile = $null
    if (-not $ConnectionSucceeded) {
        $script:TargetSSID = $previousSSID
        $script:TargetProfile = $previousProfile
    }
    if ($resumeMonitoring -and -not [string]::IsNullOrWhiteSpace($script:TargetSSID) -and -not [string]::IsNullOrWhiteSpace($script:TargetProfile)) {
        Start-Monitoring
    }
    if ($resumeInternet) { Start-InternetMonitor }
}

function Request-WiFiConnection {
    param([string]$SSID, [string]$Auth, [int]$Signal = 0, [bool]$FromRoam = $false)

    if ([string]::IsNullOrWhiteSpace($SSID)) { return }
    if ($script:CredentialDialogOpen) {
        $script:PendingCredentialRequest = [pscustomobject]@{ SSID = $SSID; Auth = $Auth; Signal = $Signal; FromRoam = $FromRoam }
        return
    }
    $wasMonitoring = $script:Monitoring
    $wasInternet = $script:InternetMonitoring
    if (-not (Test-CanStartAction)) { return }

    $script:CredentialDialogOpen = $true
    $script:ResumeMonitoringAfterConnect = $wasMonitoring
    $script:ResumeInternetAfterConnect = $wasInternet
    $script:CredentialPreviousSSID = $script:TargetSSID
    $script:CredentialPreviousProfile = $script:TargetProfile
    try {
        if ($script:Monitoring) { Stop-Monitoring }
        Write-Log "Solicitud de credenciales para '$SSID' (señal $Signal%). La clave no se registrará." "CYAN"
        try {
            $saved = Prompt-AndSaveWiFiProfile -SSID $SSID -AdapterName $script:AdapterName -Auth $Auth -AdapterGuid $script:AdapterGuid
        }
        catch {
            $script:CredentialSuppressed[$SSID] = (Get-Date).AddMinutes(2)
            Write-Log "No se pudo abrir o procesar el diálogo de credenciales: $($_.Exception.Message)" "ERROR"
            Resume-WiFiAfterCredential -ConnectionSucceeded $false
            return
        }
        if ($null -eq $saved) {
            $script:CredentialSuppressed[$SSID] = (Get-Date).AddMinutes(5)
            Write-Log "Solicitud cancelada; no se creó ni modificó ningún perfil." "INFO"
            Resume-WiFiAfterCredential -ConnectionSucceeded $false
            return
        }
        if (-not $saved.Success) {
            $script:CredentialSuppressed[$SSID] = (Get-Date).AddMinutes(2)
            Write-Log -Message $saved.Message -Level "ERROR"
            Resume-WiFiAfterCredential -ConnectionSucceeded $false
            return
        }
        $script:CredentialSuppressed.Remove($SSID)
        $script:TargetSSID = $SSID
        $script:TargetProfile = [string]$saved.ProfileName
        $payload = @{ SSID = $SSID; ProfileName = $saved.ProfileName; AdapterName = $script:AdapterName }
        if (Start-BackgroundTask -Name 'Connect' -Mode 'Connect' -Payload $payload) {
            Write-Log "Perfil guardado. Conectando a '$SSID'..." "CYAN"
            Update-StatusUI -MainText "$($script:IcoDot) GUARDANDO Y CONECTANDO: $SSID" -MainColor ([System.Drawing.Color]::FromArgb(34, 211, 238)) -SubText "Windows conserva el perfil; la clave no aparece en el registro"
        }
        else {
            $script:CredentialSuppressed[$SSID] = (Get-Date).AddMinutes(2)
            Write-Log "El perfil se guardó, pero no se pudo iniciar la conexión." "ERROR"
            Resume-WiFiAfterCredential -ConnectionSucceeded $false
        }
    }
    finally {
        $script:CredentialDialogOpen = $false
        Update-ControlState
    }
}

function Stop-InternetMonitor {
    $wasMonitoring = $script:InternetMonitoring
    $script:InternetMonitoring = $false
    if ($script:BackgroundJobs.ContainsKey('InternetMonitor')) {
        $job = $script:BackgroundJobs['InternetMonitor']
        if ($null -ne $job -and $job.State -eq 'Running') {
            try { Stop-Job -Job $job -ErrorAction SilentlyContinue } catch { }
        }
        try { Remove-Job -Job $job -Force -ErrorAction SilentlyContinue } catch { }
        $script:BackgroundJobs.Remove('InternetMonitor')
    }
    $script:InternetText = "Internet ↓: detenido"
    $script:InternetSampleValid = $false
    if ($wasMonitoring) { Write-Log "Monitor de Internet detenido." "INFO" }
    Update-SpeedUI
    Update-GraphSummary
    Update-ControlState
}

function Start-InternetMonitor {
    if ($script:InternetMonitoring) { return }
    # Si el job existe pero el estado visual quedó desactualizado, limpiarlo antes
    # de intentar crear uno nuevo; así el botón nunca queda bloqueado.
    if ($script:BackgroundJobs.ContainsKey('InternetMonitor')) { Stop-InternetMonitor }
    if (-not (Test-CanStartAction -KeepInternetMonitor)) { return }
    $payload = @{ IntervalSeconds = 10 }
    if (Start-BackgroundTask -Name 'InternetMonitor' -Mode 'InternetMonitor' -Payload $payload) {
        $script:InternetMonitoring = $true
        $script:InternetText = "Internet ↓: midiendo fuentes alternativas..."
        $script:InternetSampleValid = $false
        Write-Log "Monitor de Internet real iniciado (Cloudflare, OVH y Cachefly como alternativas)." "CYAN"
    }
    else {
        $script:InternetText = "Internet ↓: no disponible"
    }
    Update-SpeedUI
    Update-ControlState
}

function Test-CanStartAction {
    param([switch]$KeepInternetMonitor)
    $actionNames = @('Auto', 'Connect', 'Optimize', 'Restore', 'DeepRepair', 'Disconnect', 'Diagnostic', 'Speed', 'Scan')
    $busy = @($script:BackgroundJobs.Values | Where-Object { $_.Name -in $actionNames -and $_.State -eq 'Running' }).Count -gt 0
    if ($busy) {
        Write-Log "Hay otra operación en curso. Espera a que termine antes de continuar." "WARN"
        return $false
    }
    if (-not $KeepInternetMonitor -and ($script:InternetMonitoring -or $script:BackgroundJobs.ContainsKey('InternetMonitor'))) {
        Stop-InternetMonitor
    }
    return $true
}

function Start-BackgroundTask {
    param([string]$Name, [string]$Mode, [hashtable]$Payload)
    if ($null -ne $Payload) {
        $forbiddenPayloadKeys = @($Payload.Keys | Where-Object { $_ -in @('Password', 'Passphrase', 'Credentials', 'SharedKey', 'KeyMaterial') })
        if ($forbiddenPayloadKeys.Count -gt 0) {
            Write-Log "Se rechazó un payload con campos sensibles; las credenciales solo se usan en el diálogo de Windows." "ERROR"
            return $false
        }
    }
    if ($null -eq $Payload) { $Payload = @{} }
    if ([string]::IsNullOrWhiteSpace($script:ScriptPath)) {
        Write-Log "Ejecuta el archivo .ps1 desde disco para poder crear trabajos en segundo plano." "ERROR"
        return $false
    }
    if ($script:BackgroundJobs.ContainsKey($Name)) {
        $oldJob = $script:BackgroundJobs[$Name]
        if ($null -ne $oldJob -and $oldJob.State -eq 'Running') {
            Write-Log "La tarea '$Name' ya está en curso." "WARN"
            return $false
        }
        try { Remove-Job -Job $oldJob -Force -ErrorAction SilentlyContinue } catch { }
        $script:BackgroundJobs.Remove($Name)
    }

    # Protección adicional: incluso una llamada directa no puede solapar
    # operaciones de red. Monitor queda excluido para seguir siendo reactivo.
    $actionNames = @('Auto', 'Connect', 'Optimize', 'Restore', 'DeepRepair', 'Disconnect', 'Diagnostic', 'Speed', 'Scan')
    $busyJobs = @($script:BackgroundJobs.Values | Where-Object {
        $_.Name -ne $Name -and $_.Name -in $actionNames -and $_.State -eq 'Running'
    })
    if ($busyJobs.Count -gt 0) {
        Write-Log "La tarea '$($busyJobs[0].Name)' está en curso; espera a que termine." "WARN"
        return $false
    }

    $internetJob = $null
    if ($script:BackgroundJobs.ContainsKey('InternetMonitor')) {
        $internetJob = $script:BackgroundJobs['InternetMonitor']
    }
    if ($null -ne $internetJob -and $internetJob.State -eq 'Running' -and $Name -ne 'InternetMonitor' -and $Name -ne 'Monitor') {
        Write-Log "Detén el monitor de Internet antes de iniciar '$Name'." "WARN"
        return $false
    }

    try {
        $json = if ($Payload.Count -eq 0) { '{}' } else { ConvertTo-Json -InputObject $Payload -Depth 4 -Compress }
        $json = [string]$json
        $jsonShape = if ([string]::IsNullOrEmpty($json)) { 'empty' } else { $json.Substring(0, 1) }
        Write-Log "Tarea '$Name': Mode=$Mode; jsonLongitud=$($json.Length); jsonForma=$jsonShape" "INFO"
        $payloadBytes = [System.Text.Encoding]::UTF8.GetBytes($json)
        $payloadArgument = "base64:" + [System.Convert]::ToBase64String($payloadBytes)

        # El wrapper estático recibe datos serializados con $using:, no una
        # línea de comandos nativa. Así Mode y payload no dependen de -FilePath
        # ni de la serialización de ArgumentList en Windows PowerShell 5.1.
        $jobScriptPath = $script:ScriptPath
        $jobMode = [string]$Mode
        $jobPayload = [string]$payloadArgument
        $job = Start-Job -Name $Name -ScriptBlock {
            $workerScriptPath = $using:jobScriptPath
            $workerMode = $using:jobMode
            $workerPayload = $using:jobPayload
            $ErrorActionPreference = 'Stop'
            try {
                if ([string]::IsNullOrWhiteSpace($workerMode) -or $workerMode -eq 'UI') {
                    throw "El modo del worker no es válido."
                }
                & $workerScriptPath -Mode $workerMode -Payload $workerPayload -FromJobWrapper
            }
            catch {
                $wrapperMessage = [string]$_.Exception.Message
                $wrapperErrorId = [string]$_.FullyQualifiedErrorId
                $wrapperPosition = [string]$_.InvocationInfo.PositionMessage
                if (-not [string]::IsNullOrWhiteSpace($wrapperErrorId)) { $wrapperMessage += " [ErrorId=$wrapperErrorId]" }
                if (-not [string]::IsNullOrWhiteSpace($wrapperPosition)) { $wrapperMessage += " [Origen=$($wrapperPosition -replace '[\r\n]+', ' ')]" }
                $wrapperError = [pscustomobject]@{
                    Kind = "Result"; Action = [string]$workerMode; Success = $false
                    Message = "No se pudo iniciar el worker: $wrapperMessage"; Data = $null
                }
                ConvertTo-Json -InputObject $wrapperError -Depth 4 -Compress
            }
        } -ErrorAction Stop
        $script:BackgroundJobs[$Name] = $job
        return $true
    }
    catch {
        Write-Log "No se pudo iniciar la tarea '$Name': $($_.Exception.Message)" "ERROR"
        return $false
    }
}

function Set-NetworkListItems {
    param([object]$Networks, [string]$PreferredSSID)
    if ($null -eq $script:ListNetworks) { return }
    $script:ListNetworks.SelectedIndex = -1
    $script:ListNetworks.BeginUpdate()
    try {
        $script:ListNetworks.Items.Clear()
        foreach ($network in @($Networks)) {
            if ($null -ne $network -and -not [string]::IsNullOrWhiteSpace([string]$network.SSID)) {
                [void]$script:ListNetworks.Items.Add($network)
            }
        }
    }
    finally { $script:ListNetworks.EndUpdate() }

    $selectedIndex = -1
    if (-not [string]::IsNullOrWhiteSpace($PreferredSSID)) {
        for ($i = 0; $i -lt $script:ListNetworks.Items.Count; $i++) {
            if ([string]$script:ListNetworks.Items[$i].SSID -ceq $PreferredSSID) {
                $selectedIndex = $i
                break
            }
        }
    }
    if ($selectedIndex -lt 0 -and $script:ListNetworks.Items.Count -gt 0) { $selectedIndex = 0 }
    $script:ListNetworks.SelectedIndex = $selectedIndex
}

function Handle-BackgroundResult {
    param([object]$Result)
    if ($null -eq $Result) { return }
    for ($resultPass = 0; $resultPass -lt 3 -and $Result -is [string]; $resultPass++) {
        try { $Result = ConvertFrom-Json -InputObject $Result }
        catch { break }
    }
    if ($Result -is [System.Array]) {
        foreach ($item in $Result) { Handle-BackgroundResult -Result $item }
        return
    }

    $resultKind = [string](Get-PayloadValue -Payload $Result -Name 'Kind')
    if ([string]::IsNullOrWhiteSpace($resultKind)) {
        $outputType = if ($null -eq $Result) { "null" } else { $Result.GetType().FullName }
        $outputErrorId = [string](Get-PayloadValue -Payload $Result -Name 'FullyQualifiedErrorId')
        if ($outputType -match 'ErrorRecord|RemoteException' -or -not [string]::IsNullOrWhiteSpace($outputErrorId)) {
            $outputErrorText = Get-ErrorDiagnosticText -ErrorRecord $Result
            Write-Log "Error de la tarea: $outputErrorText" "ERROR"
            return
        }
        $outputProperties = @()
        try { $outputProperties = @($Result.PSObject.Properties | ForEach-Object { $_.Name }) }
        catch { }
        $outputProperties = @($outputProperties | Where-Object { $_ -notin @('Password', 'Passphrase', 'Credentials', 'SharedKey', 'KeyMaterial') })
        $outputLength = if ($Result -is [string]) { $Result.Length } elseif ($Result -is [System.Array]) { $Result.Count } else { 0 }
        Write-Log "La tarea devolvió una salida no reconocida: tipo=$outputType; propiedades=[$($outputProperties -join ', ')]; longitud=$outputLength" "WARN"
        return
    }
    if ($resultKind -eq "Log") {
        Write-Log -Message ([string](Get-PayloadValue -Payload $Result -Name 'Message')) -Level ([string](Get-PayloadValue -Payload $Result -Name 'Level'))
        return
    }

    $resultData = Get-PayloadValue -Payload $Result -Name 'Data'
    if ($resultData -is [string]) {
        for ($dataPass = 0; $dataPass -lt 3 -and $resultData -is [string]; $dataPass++) {
            $dataText = $resultData.Trim()
            if (-not ($dataText.StartsWith('{') -or $dataText.StartsWith('[') -or $dataText.StartsWith('"'))) { break }
            try { $resultData = ConvertFrom-Json -InputObject $dataText }
            catch { break }
        }
    }
    if ($resultKind -eq "Result" -and $null -ne $resultData -and $resultData -is [string]) {
        Write-Log "La tarea '$resultKind' devolvió Data como texto JSON no válido." "WARN"
        return
    }
    $resultSuccess = [bool](Get-PayloadValue -Payload $Result -Name 'Success')
    $resultAction = [string](Get-PayloadValue -Payload $Result -Name 'Action')
    $resultMessage = [string](Get-PayloadValue -Payload $Result -Name 'Message')
    $resultLog = [bool](Get-PayloadValue -Payload $Result -Name 'Log')
    $resultLevel = [string](Get-PayloadValue -Payload $Result -Name 'Level')
    $resultState = [string](Get-PayloadValue -Payload $Result -Name 'State')

    $connectivityPayload = $Result
    if ($resultKind -eq "Result" -and $null -ne $resultData) { $connectivityPayload = $resultData }
    Update-ConnectionFromPayload -Payload $connectivityPayload

    if ($resultKind -eq "Roam") {
        $roamSSID = [string](Get-PayloadValue -Payload $Result -Name 'SSID')
        $script:TargetSSID = $roamSSID
        $script:TargetProfile = [string](Get-PayloadValue -Payload $Result -Name 'ProfileName')
        $roamAdapter = [string](Get-PayloadValue -Payload $Result -Name 'AdapterName')
        if (-not [string]::IsNullOrWhiteSpace($roamAdapter)) { $script:AdapterName = $roamAdapter }
        if ($null -ne $script:ListNetworks) {
            for ($i = 0; $i -lt $script:ListNetworks.Items.Count; $i++) {
                if ([string]$script:ListNetworks.Items[$i].SSID -ceq $roamSSID) {
                    $script:ListNetworks.SelectedIndex = $i
                    break
                }
            }
        }
        $roamMessage = [string](Get-PayloadValue -Payload $Result -Name 'Message')
        Write-Log -Message $roamMessage -Level "INFO"
        $connectionStateText = Get-ConnectionStateText
        if ($script:WifiAssociated -and $script:LinkHealthy -and $script:InternetReachable) {
            Update-StatusUI -MainText "$($script:IcoOk) RED CAMBIADA; WI-FI + INTERNET: $roamSSID" -MainColor ([System.Drawing.Color]::FromArgb(52, 211, 153)) -SubText "$connectionStateText | La vigilancia continúa"
        }
        else {
            Update-StatusUI -MainText "$($script:IcoX) RED CAMBIADA; REVISAR CONEXIÓN: $roamSSID" -MainColor ([System.Drawing.Color]::FromArgb(251, 191, 36)) -SubText "$connectionStateText | La vigilancia continúa"
        }
        return
    }

    if ($resultKind -eq "CredentialRequest") {
        if ($null -ne $script:ChkAutoRoam -and -not $script:ChkAutoRoam.Checked) { return }
        $requestSSID = [string](Get-PayloadValue -Payload $Result -Name 'SSID')
        if ($script:CredentialSuppressed.ContainsKey($requestSSID) -and $script:CredentialSuppressed[$requestSSID] -gt (Get-Date)) { return }
        $script:PendingCredentialRequest = [pscustomobject]@{
            SSID = $requestSSID
            Auth = [string](Get-PayloadValue -Payload $Result -Name 'Auth')
            Signal = [int](Get-PayloadValue -Payload $Result -Name 'Signal')
            FromRoam = $true
        }
        $requestMessage = [string](Get-PayloadValue -Payload $Result -Name 'Message')
        Write-Log -Message $requestMessage -Level "WARN"
        return
    }

    if ($resultKind -eq "Internet") {
        if (-not $script:InternetMonitoring) { return }
        $internetMbps = [double](Get-PayloadValue -Payload $Result -Name 'Mbps')
        $internetBytes = [long](Get-PayloadValue -Payload $Result -Name 'Bytes')
        $internetSeconds = [double](Get-PayloadValue -Payload $Result -Name 'Seconds')
        $internetKBps = [double](Get-PayloadValue -Payload $Result -Name 'KilobytesPerSecond')
        $internetSource = [string](Get-PayloadValue -Payload $Result -Name 'Source')
        if ([string]::IsNullOrWhiteSpace($internetSource)) { $internetSource = "Cloudflare/OVH/Cachefly" }
        if ($internetKBps -le 0 -and $internetBytes -gt 0 -and $internetSeconds -gt 0) {
            $internetKBps = ($internetBytes / 1024.0) / $internetSeconds
        }
        elseif ($internetKBps -le 0 -and $internetMbps -gt 0) { $internetKBps = (Convert-MbpsToKBps -Mbps $internetMbps) }
        $validInternet = ($resultSuccess -and $internetMbps -gt 0 -and $internetBytes -gt 0 -and $internetSeconds -gt 0 -and $internetKBps -gt 0)
        if ($validInternet) {
            $script:InternetKBps = $internetKBps
            $script:InternetSampleValid = $true
            $script:InternetText = "Internet ↓: $([math]::Round($internetKBps, 1)) KB/s ($internetMbps Mbps) | $internetSource"
            $script:InternetReachable = $true
            $script:InternetChecked = $true
            $script:ConnectionChecked = $true
            Update-ConnectionUI
        }
        else {
            $script:InternetSampleValid = $false
            $script:InternetText = "Internet ↓: error; reintentando con la fuente alternativa"
        }
        Add-GraphSample -WiFiRxKBps $script:WiFiRxKBps -WiFiTxKBps $script:WiFiTxKBps -HasWiFi $script:WiFiSampleValid -InternetKBps $script:InternetKBps -VpnRxKBps $script:VpnRxKBps -VpnTxKBps $script:VpnTxKBps -HasInternet $script:InternetSampleValid -HasVpn $script:VpnRateValid
        if ($resultLog -and -not [string]::IsNullOrWhiteSpace($resultMessage)) {
            Write-Log -Message $resultMessage -Level $resultLevel
        }
        Update-SpeedUI
        return
    }

    if ($resultKind -eq "Monitor") {
        if (-not $script:Monitoring) { return }
        $monitorSSID = [string](Get-PayloadValue -Payload $Result -Name 'SSID')
        $monitorProfile = [string](Get-PayloadValue -Payload $Result -Name 'ProfileName')
        $monitorLinkMbps = [double](Get-PayloadValue -Payload $Result -Name 'LinkMbps')
        $monitorRxMbps = [double](Get-PayloadValue -Payload $Result -Name 'RxMbps')
        $monitorTxMbps = [double](Get-PayloadValue -Payload $Result -Name 'TxMbps')
        $monitorSignal = [string](Get-PayloadValue -Payload $Result -Name 'Signal')
        $monitorIPv4 = [string](Get-PayloadValue -Payload $Result -Name 'IPv4')
        $monitorGateway = [string](Get-PayloadValue -Payload $Result -Name 'Gateway')
        if (-not [string]::IsNullOrWhiteSpace($monitorSSID)) { $script:TargetSSID = $monitorSSID }
        if (-not [string]::IsNullOrWhiteSpace($monitorProfile)) { $script:TargetProfile = $monitorProfile }
        $script:LinkText = "Wi-Fi: $([math]::Round($monitorLinkMbps, 0)) Mbps"
        $wifiRxValue = Get-PayloadValue -Payload $Result -Name 'RxKBps'
        $wifiTxValue = Get-PayloadValue -Payload $Result -Name 'TxKBps'
        if ($null -eq $wifiRxValue) { $wifiRxValue = (Convert-MbpsToKBps -Mbps $monitorRxMbps) }
        if ($null -eq $wifiTxValue) { $wifiTxValue = (Convert-MbpsToKBps -Mbps $monitorTxMbps) }
        $script:WiFiRxKBps = [double]$wifiRxValue
        $script:WiFiTxKBps = [double]$wifiTxValue
        $wifiRateValidValue = Get-PayloadValue -Payload $Result -Name 'WifiRateValid'
        $script:WiFiSampleValid = [bool]$wifiRateValidValue
        $script:LinkHealthy = [bool](Get-PayloadValue -Payload $Result -Name 'LinkHealthy')
        $script:RxText = if ($script:WiFiSampleValid) { "RX: $([math]::Round($script:WiFiRxKBps, 2)) KB/s" } else { "RX: --" }
        $script:TxText = if ($script:WiFiSampleValid) { "TX: $([math]::Round($script:WiFiTxKBps, 2)) KB/s" } else { "TX: --" }
        $vpnUp = [bool](Get-PayloadValue -Payload $Result -Name 'VpnUp')
        $vpnRateValidValue = Get-PayloadValue -Payload $Result -Name 'VpnRateValid'
        $script:VpnRateValid = [bool]$vpnRateValidValue
        $script:VpnStatusText = [string](Get-PayloadValue -Payload $Result -Name 'Vpn')
        $script:VpnServer = [string](Get-PayloadValue -Payload $Result -Name 'VpnServer')
        $script:VpnLocalIP = [string](Get-PayloadValue -Payload $Result -Name 'VpnLocalIP')
        $vpnDuration = [double](Get-PayloadValue -Payload $Result -Name 'VpnDurationSeconds')
        $script:VpnSampleValid = $vpnUp
        if ($vpnUp) {
            $script:VpnRxKBps = [double](Get-PayloadValue -Payload $Result -Name 'VpnRxKBps')
            $script:VpnTxKBps = [double](Get-PayloadValue -Payload $Result -Name 'VpnTxKBps')
            $script:VpnDurationSeconds = $vpnDuration
            $script:VpnConnectedSince = (Get-Date).AddSeconds(-$vpnDuration)
        }
        else {
            $script:VpnRxKBps = 0.0; $script:VpnTxKBps = 0.0
            $script:VpnDurationSeconds = 0.0
            $script:VpnConnectedSince = [DateTime]::MinValue
            $script:VpnServer = ""; $script:VpnLocalIP = ""
        }
        Add-GraphSample -WiFiRxKBps $script:WiFiRxKBps -WiFiTxKBps $script:WiFiTxKBps -HasWiFi $script:WiFiSampleValid -InternetKBps $script:InternetKBps -VpnRxKBps $script:VpnRxKBps -VpnTxKBps $script:VpnTxKBps -HasInternet $script:InternetSampleValid -HasVpn $script:VpnRateValid
        Update-SpeedUI

        $monitorState = [string](Get-PayloadValue -Payload $Result -Name 'State')
        $connectionStateText = Get-ConnectionStateText
        $mainColor = [System.Drawing.Color]::FromArgb(251, 191, 36)
        $mainText = "$($script:IcoDot) VIGILANDO: $monitorSSID"
        if ($monitorState -eq "Connecting") {
            $mainText = "$($script:IcoDot) RECONECTANDO A: $($script:TargetSSID)"
        }
        elseif ($monitorState -eq "Restarting") {
            $mainColor = [System.Drawing.Color]::FromArgb(248, 113, 113)
            $mainText = "$($script:IcoDot) REINICIANDO Adaptador Wi-Fi"
        }
        elseif ($monitorState -eq "Warning" -or ($script:WifiAssociated -and -not $script:LinkHealthy)) {
            $mainText = "$($script:IcoX) WI-FI ASOCIADO; ENLACE INESTABLE: $monitorSSID"
        }
        elseif ($monitorState -eq "NoInternet" -or ($script:InternetChecked -and $script:WifiAssociated -and $script:LinkHealthy -and -not $script:InternetReachable)) {
            $mainText = "$($script:IcoX) WI-FI ASOCIADO; SIN INTERNET: $monitorSSID"
        }
        elseif ($script:WifiAssociated -and $script:LinkHealthy -and -not $script:InternetChecked) {
            $mainText = "$($script:IcoDot) WI-FI ASOCIADO; COMPROBANDO INTERNET: $monitorSSID"
        }
        elseif ($script:WifiAssociated -and $script:LinkHealthy -and $script:InternetReachable) {
            $mainColor = [System.Drawing.Color]::FromArgb(52, 211, 153)
            $mainText = "$($script:IcoOk) WI-FI + INTERNET: $monitorSSID"
        }
        $subText = "Señal: $monitorSignal% | IP: $monitorIPv4 | GW: $monitorGateway | $connectionStateText | VPN: $($script:VpnStatusText)"
        if (-not [string]::IsNullOrWhiteSpace($script:VpnServer)) { $subText += " | Servidor: $($script:VpnServer)" }
        Update-StatusUI -MainText $mainText -MainColor $mainColor -SubText $subText
        if ($resultLog -and -not [string]::IsNullOrWhiteSpace($resultMessage)) { Write-Log -Message $resultMessage -Level $resultLevel }
        return
    }

    if ($resultKind -ne "Result") { return }
    $action = [string]$resultAction

    if ($action -eq "Auto") {
        $data = $resultData
        $dataNetworks = Get-PayloadValue -Payload $data -Name 'Networks'
        if ($null -ne $dataNetworks) {
            $preferredSSID = [string](Get-PayloadValue -Payload $data -Name 'SSID')
            Set-NetworkListItems -Networks $dataNetworks -PreferredSSID $preferredSSID
        }
        if (-not $resultSuccess) {
            $script:AutoPendingStart = $false
            $script:MonitorPendingStart = $false
            $script:AutoCompleted = $true
            Update-StatusUI -MainText "$($script:IcoX) ERROR EN CONFIGURACIÓN AUTOMÁTICA" -MainColor ([System.Drawing.Color]::FromArgb(248, 113, 113)) -SubText $resultMessage
            Write-Log -Message $resultMessage -Level "ERROR"
            Update-ControlState
            return
        }

        $script:TargetSSID = [string](Get-PayloadValue -Payload $data -Name 'SSID')
        $script:TargetProfile = [string](Get-PayloadValue -Payload $data -Name 'ProfileName')
        $script:AdapterName = [string](Get-PayloadValue -Payload $data -Name 'AdapterName')
        $script:AutoPendingStart = $true
        $script:AutoCompleted = $true
        $lockApplied = [bool](Get-PayloadValue -Payload $data -Name 'LockApplied')
        $optimizationError = [string](Get-PayloadValue -Payload $data -Name 'OptimizationError')
        $connectionStateText = Get-ConnectionStateText
        $mainColor = [System.Drawing.Color]::FromArgb(251, 191, 36)
        if (-not $script:WifiAssociated -or -not $script:LinkHealthy) {
            $mainText = "$($script:IcoX) REVISAR ENLACE WI-FI: $($script:TargetSSID)"
        }
        elseif (-not $script:InternetChecked) {
            $mainText = "$($script:IcoDot) WI-FI ASOCIADO; COMPROBANDO INTERNET: $($script:TargetSSID)"
        }
        elseif (-not $script:InternetReachable) {
            $mainText = "$($script:IcoX) WI-FI ASOCIADO; SIN INTERNET: $($script:TargetSSID)"
        }
        else {
            $mainColor = [System.Drawing.Color]::FromArgb(52, 211, 153)
            $mainText = "$($script:IcoOk) WI-FI + INTERNET: $($script:TargetSSID)"
        }
        if (-not $lockApplied) { $mainText += "; BLOQUEO PARCIAL" }
        if (-not [string]::IsNullOrWhiteSpace($optimizationError)) { $mainText += "; OPTIMIZACIÓN PENDIENTE" }
        $autoSubText = "$connectionStateText | $($resultMessage)"
        if (-not $lockApplied) { $autoSubText += " | Revisa el bloqueo" }
        Update-StatusUI -MainText $mainText -MainColor $mainColor -SubText $autoSubText
        $autoLogLevel = if (-not $lockApplied -or -not [string]::IsNullOrWhiteSpace($optimizationError) -or -not $script:InternetReachable -or -not $script:LinkHealthy) { "WARN" } else { "SUCCESS" }
        Write-Log -Message $resultMessage -Level $autoLogLevel
        $optimizationData = Get-PayloadValue -Payload $data -Name 'Optimization'
        $optimizationBackup = [string](Get-PayloadValue -Payload $optimizationData -Name 'BackupPath')
        if (-not [string]::IsNullOrWhiteSpace($optimizationBackup)) { $script:HasBackup = $true }
        Update-ControlState
        return
    }

    if (-not $resultSuccess) {
        if ($action -eq "Connect") { $script:MonitorPendingStart = $false }
        $resultLogLevel = if ($action -eq "DeepRepair") { "WARN" } else { "ERROR" }
        Write-Log -Message $resultMessage -Level $resultLogLevel
        $credentialFlow = ($script:ResumeMonitoringAfterConnect -or $script:ResumeInternetAfterConnect)
        if ($action -eq "Connect" -and $credentialFlow) {
            Resume-WiFiAfterCredential -ConnectionSucceeded $false
        }
        if ($action -eq "Connect" -and -not $credentialFlow -and ([string]$resultMessage -match 'No existe un perfil guardado')) {
            $selected = $script:ListNetworks.SelectedItem
            if ($null -ne $selected) {
                $script:PendingCredentialRequest = [pscustomobject]@{
                    SSID = [string]$selected.SSID; Auth = [string]$selected.Auth
                    Signal = [int]$selected.Signal; FromRoam = $false
                }
                Update-ControlState
                return
            }
        }
        if ($action -eq "DeepRepair") {
            Update-StatusUI -MainText "$($script:IcoGear) REPARACIÓN PARCIAL" -MainColor ([System.Drawing.Color]::FromArgb(251, 191, 36)) -SubText $resultMessage
        }
        elseif ($action -eq "Monitor") {
            $script:Monitoring = $false
            Update-StatusUI -MainText "$($script:IcoX) ERROR EN VIGILANCIA" -MainColor ([System.Drawing.Color]::FromArgb(248, 113, 113)) -SubText $resultMessage
        }
        elseif ($action -eq "InternetMonitor") {
            $script:InternetMonitoring = $false
            $script:InternetText = "Internet ↓: error"
            Update-SpeedUI
        }
        elseif ($action -eq "Speed") {
            $script:SpeedTestText = "Prueba: error; inténtalo de nuevo"
            $script:InternetText = "Internet ↓: error"
            Update-SpeedUI
        }
        else {
            Update-StatusUI -MainText "$($script:IcoX) ERROR: $action" -MainColor ([System.Drawing.Color]::FromArgb(248, 113, 113)) -SubText $resultMessage
        }
        Update-ControlState
        return
    }

    if ($action -eq "Scan") {
        $data = $resultData
        $script:AdapterName = [string](Get-PayloadValue -Payload $data -Name 'AdapterName')
        $script:AdapterGuid = [string](Get-PayloadValue -Payload $data -Name 'AdapterGuid')
        $script:AdapterDescription = [string](Get-PayloadValue -Payload $data -Name 'AdapterDescription')
        $dataLinkSpeed = [string](Get-PayloadValue -Payload $data -Name 'LinkSpeed')
        if (-not [string]::IsNullOrWhiteSpace($dataLinkSpeed)) {
            $script:LinkText = "Wi-Fi: $dataLinkSpeed"
            Update-SpeedUI
        }
        $script:OSInfo = Get-PayloadValue -Payload $data -Name 'OS'
        $script:HasBackup = [bool](Get-PayloadValue -Payload $data -Name 'HasBackup')
        $dataNetworks = Get-PayloadValue -Payload $data -Name 'Networks'
        $networks = @($dataNetworks | Where-Object { $null -ne $_ })
        $networkCount = $networks.Count
        $previousItem = $script:ListNetworks.SelectedItem
        $previousSelection = if ($null -ne $previousItem) { [string]$previousItem.SSID } else { $null }
        $script:ListNetworks.SelectedIndex = -1
        $script:ListNetworks.BeginUpdate()
        try {
            $script:ListNetworks.Items.Clear()
            foreach ($network in $networks) { [void]$script:ListNetworks.Items.Add($network) }
        }
        finally { $script:ListNetworks.EndUpdate() }
        $selectedSsid = $previousSelection
        if ([string]::IsNullOrWhiteSpace($selectedSsid)) { $selectedSsid = $script:TargetSSID }
        $selectedIndex = -1
        if (-not [string]::IsNullOrWhiteSpace($selectedSsid)) {
            for ($i = 0; $i -lt $script:ListNetworks.Items.Count; $i++) {
                if ([string]$script:ListNetworks.Items[$i].SSID -ceq $selectedSsid) {
                    $selectedIndex = $i
                    break
                }
            }
        }
        # Una lista nueva siempre queda con una selección válida; la más fuerte
        # aparece primero porque el escaneo ya está ordenado por señal.
        if ($selectedIndex -lt 0 -and $networkCount -gt 0) { $selectedIndex = 0 }
        $script:ListNetworks.SelectedIndex = $selectedIndex
        $scanCurrent = Get-PayloadValue -Payload $data -Name 'Current'
        $scanSSID = [string](Get-PayloadValue -Payload $scanCurrent -Name 'SSID')
        $scanProfile = [string](Get-PayloadValue -Payload $scanCurrent -Name 'ProfileName')
        if (-not [string]::IsNullOrWhiteSpace($scanSSID)) {
            if ([string]::IsNullOrWhiteSpace($script:TargetSSID)) { $script:TargetSSID = $scanSSID }
            if ($script:TargetSSID -ceq $scanSSID -and -not [string]::IsNullOrWhiteSpace($scanProfile)) {
                $script:TargetProfile = $scanProfile
            }
        }
        Write-Log "Escaneo completado: $networkCount red(es) visible(s)." "SUCCESS"
        if ($script:AutoScanPending) { $script:StartupScanSucceeded = $true }
        if (-not $script:Monitoring) {
            if ([string]::IsNullOrWhiteSpace($script:AdapterName)) {
                Update-StatusUI -MainText "$($script:IcoX) NO HAY ADAPTADOR WI-FI" -MainColor ([System.Drawing.Color]::FromArgb(248, 113, 113)) -SubText "Conecta el adaptador MediaTek y refresca"
            }
            else {
                $connectionStateText = Get-ConnectionStateText
                if ($script:WifiAssociated -and $script:LinkHealthy -and $script:InternetReachable) {
                    Update-StatusUI -MainText "$($script:IcoOk) WI-FI + INTERNET: $scanSSID" -MainColor ([System.Drawing.Color]::FromArgb(52, 211, 153)) -SubText "$connectionStateText | Selecciona otra red si lo deseas"
                }
                elseif ($script:WifiAssociated -and $script:LinkHealthy -and -not $script:InternetChecked) {
                    Update-StatusUI -MainText "$($script:IcoDot) WI-FI ASOCIADO; COMPROBANDO INTERNET: $scanSSID" -MainColor ([System.Drawing.Color]::FromArgb(34, 211, 238)) -SubText "$connectionStateText | Selecciona una red si lo deseas"
                }
                elseif ($script:WifiAssociated) {
                    Update-StatusUI -MainText "$($script:IcoX) REVISAR WI-FI: $scanSSID" -MainColor ([System.Drawing.Color]::FromArgb(251, 191, 36)) -SubText "$connectionStateText | Selecciona una red y pulsa Conectar y Bloquear"
                }
                else {
                    Update-StatusUI -MainText "$($script:IcoDot) LISTO: $($script:AdapterDescription)" -MainColor ([System.Drawing.Color]::FromArgb(34, 211, 238)) -SubText "Selecciona una red y pulsa Conectar y Bloquear"
                }
            }
        }
    }
    elseif ($action -eq "Connect") {
        $data = $resultData
        $script:TargetProfile = [string](Get-PayloadValue -Payload $data -Name 'ProfileName')
        $current = Get-PayloadValue -Payload $data -Name 'Current'
        $currentSSID = [string](Get-PayloadValue -Payload $current -Name 'SSID')
        $currentAdapter = [string](Get-PayloadValue -Payload $current -Name 'Adapter')
        if (-not [string]::IsNullOrWhiteSpace($currentSSID)) { $script:TargetSSID = $currentSSID }
        if (-not [string]::IsNullOrWhiteSpace($currentAdapter)) { $script:AdapterName = $currentAdapter }
        # Después de retirarse el trabajo Connect se puede iniciar el monitor
        # sin solaparse con la conexión; el worker completa ProfileName si falta.
        $script:MonitorPendingStart = (-not [string]::IsNullOrWhiteSpace($script:TargetSSID) -and
            $script:WifiAssociated -and $script:LinkHealthy)
        $lockApplied = [bool](Get-PayloadValue -Payload $data -Name 'LockApplied')
        $connectionStateText = Get-ConnectionStateText
        $mainColor = [System.Drawing.Color]::FromArgb(251, 191, 36)
        if (-not $script:WifiAssociated -or -not $script:LinkHealthy) {
            $mainText = "$($script:IcoX) REVISAR ENLACE WI-FI: $($script:TargetSSID)"
        }
        elseif (-not $script:InternetChecked) {
            $mainText = "$($script:IcoDot) WI-FI ASOCIADO; COMPROBANDO INTERNET: $($script:TargetSSID)"
        }
        elseif (-not $script:InternetReachable) {
            $mainText = "$($script:IcoX) WI-FI ASOCIADO; SIN INTERNET: $($script:TargetSSID)"
        }
        else {
            $mainColor = [System.Drawing.Color]::FromArgb(52, 211, 153)
            $mainText = "$($script:IcoOk) WI-FI + INTERNET: $($script:TargetSSID)"
        }
        if (-not $lockApplied) { $mainText += "; BLOQUEO PARCIAL" }
        $currentSignal = [string](Get-PayloadValue -Payload $current -Name 'Signal')
        $currentIP = [string](Get-PayloadValue -Payload $current -Name 'IPv4')
        $currentGateway = [string](Get-PayloadValue -Payload $current -Name 'Gateway')
        $subText = "Señal: $currentSignal% | IP: $currentIP | GW: $currentGateway | $connectionStateText"
        if (-not $lockApplied) { $subText += " | Bloqueo parcial; revisa el registro" }
        if ([string]::IsNullOrWhiteSpace($script:TargetProfile)) { $subText += " | Sin perfil para vigilancia" }
        Update-StatusUI -MainText $mainText -MainColor $mainColor -SubText $subText
        $logLevel = if ($lockApplied -and $script:InternetReachable -and $script:LinkHealthy) { "SUCCESS" } else { "WARN" }
        Write-Log -Message $resultMessage -Level $logLevel
    }
    elseif ($action -eq "Optimize") {
        $optimizationBackup = [string](Get-PayloadValue -Payload $resultData -Name 'BackupPath')
        $warningCount = [int](Get-PayloadValue -Payload $resultData -Name 'WarningCount')
        $optimizationChanged = [bool](Get-PayloadValue -Payload $resultData -Name 'Changed')
        if (-not [string]::IsNullOrWhiteSpace($optimizationBackup)) { $script:HasBackup = $true }
        if ($warningCount -gt 0) {
            Update-StatusUI -MainText "$($script:IcoGear) OPTIMIZACIÓN CON ADVERTENCIAS" -MainColor ([System.Drawing.Color]::FromArgb(251, 191, 36)) -SubText "Revisa el registro; la copia de seguridad está disponible"
            Write-Log -Message $resultMessage -Level "WARN"
        }
        elseif ($optimizationChanged) {
            Update-StatusUI -MainText "$($script:IcoOk) OPTIMIZACIÓN EQUILIBRADA APLICADA" -MainColor ([System.Drawing.Color]::FromArgb(52, 211, 153)) -SubText "Copia de seguridad disponible para restaurar"
            Write-Log -Message $resultMessage -Level "SUCCESS"
        }
        else {
            Update-StatusUI -MainText "$($script:IcoOk) AJUSTES YA ESTABAN OPTIMIZADOS" -MainColor ([System.Drawing.Color]::FromArgb(52, 211, 153)) -SubText $resultMessage
            Write-Log -Message $resultMessage -Level "INFO"
        }
    }
    elseif ($action -eq "Restore") {
        Update-StatusUI -MainText "$($script:IcoOk) COPIA DE SEGURIDAD RESTAURADA" -MainColor ([System.Drawing.Color]::FromArgb(52, 211, 153)) -SubText $resultMessage
        Write-Log -Message $resultMessage -Level "SUCCESS"
    }
    elseif ($action -eq "DeepRepair") {
        Update-StatusUI -MainText "$($script:IcoBolt) REPARACIÓN EJECUTADA" -MainColor ([System.Drawing.Color]::FromArgb(251, 191, 36)) -SubText "Reinicia Windows para completar la reparación"
        Write-Log -Message $resultMessage -Level "WARN"
    }
    elseif ($action -eq "Disconnect") {
        $script:TargetProfile = $null
        $script:TargetSSID = $null
        $script:WifiAssociated = $false
        $script:LinkHealthy = $false
        $script:InternetReachable = $false
        $script:InternetChecked = $true
        $script:ConnectionChecked = $true
        $script:WiFiSampleValid = $false
        $script:VpnRateValid = $false
        Update-ConnectionUI
        Update-StatusUI -MainText "$($script:IcoX) DESCONECTADO Y LIBERADO" -MainColor ([System.Drawing.Color]::FromArgb(248, 113, 113)) -SubText "Perfil en manual, autoSwitch=yes y aleatorización diaria"
        Write-Log -Message $resultMessage -Level "WARN"
    }
    elseif ($action -eq "Diagnostic") {
        if (-not $script:Monitoring) {
            Update-StatusUI -MainText "$($script:IcoInfo) DIAGNÓSTICO GENERADO" -MainColor ([System.Drawing.Color]::FromArgb(34, 211, 238)) -SubText "Revisa el registro o guárdalo en un archivo"
        }
        Write-Log -Message $resultMessage -Level "SUCCESS"
    }
    elseif ($action -eq "Speed") {
        $speedMbps = [double](Get-PayloadValue -Payload $resultData -Name 'Mbps')
        $speedBytes = [long](Get-PayloadValue -Payload $resultData -Name 'Bytes')
        $speedSeconds = [double](Get-PayloadValue -Payload $resultData -Name 'Seconds')
        $speedKBps = [double](Get-PayloadValue -Payload $resultData -Name 'KilobytesPerSecond')
        $speedSource = [string](Get-PayloadValue -Payload $resultData -Name 'Source')
        if ([string]::IsNullOrWhiteSpace($speedSource)) { $speedSource = "Cloudflare/OVH/Cachefly" }
        if ($speedKBps -le 0 -and $speedBytes -gt 0 -and $speedSeconds -gt 0) {
            $speedKBps = ($speedBytes / 1024.0) / $speedSeconds
        }
        elseif ($speedKBps -le 0 -and $speedMbps -gt 0) { $speedKBps = (Convert-MbpsToKBps -Mbps $speedMbps) }
        if ($speedMbps -le 0 -or $speedBytes -le 0 -or $speedSeconds -le 0 -or $speedKBps -le 0) {
            $script:SpeedTestText = "Prueba: resultado no válido"
            $script:InternetText = "Internet ↓: resultado no válido"
            $script:InternetSampleValid = $false
            Add-GraphSample -WiFiRxKBps $script:WiFiRxKBps -WiFiTxKBps $script:WiFiTxKBps -HasWiFi $script:WiFiSampleValid -InternetKBps 0 -VpnRxKBps $script:VpnRxKBps -VpnTxKBps $script:VpnTxKBps -HasInternet $false -HasVpn $script:VpnRateValid
            Update-SpeedUI
            Write-Log "La medición no contiene bytes, tiempo y velocidad válidos; se descarta." "ERROR"
        }
        else {
            $script:InternetKBps = $speedKBps
            $script:InternetSampleValid = $true
            $script:SpeedTestText = "Prueba: $speedMbps Mbps | $speedSource"
            $script:InternetText = "Internet ↓: $([math]::Round($speedKBps, 1)) KB/s ($speedMbps Mbps) | $speedSource"
            $script:InternetReachable = $true
            $script:InternetChecked = $true
            $script:ConnectionChecked = $true
            Update-ConnectionUI
            Add-GraphSample -WiFiRxKBps $script:WiFiRxKBps -WiFiTxKBps $script:WiFiTxKBps -HasWiFi $script:WiFiSampleValid -InternetKBps $speedKBps -VpnRxKBps $script:VpnRxKBps -VpnTxKBps $script:VpnTxKBps -HasInternet $true -HasVpn $script:VpnRateValid
            Update-SpeedUI
            $speedUrl = [string](Get-PayloadValue -Payload $resultData -Name 'Url')
            Write-Log -Message "$($resultMessage) Origen: $speedUrl" "SUCCESS"
        }
    }
    else {
        Write-Log -Message $resultMessage -Level "INFO"
    }
    if ($action -eq "Connect" -and ($script:ResumeMonitoringAfterConnect -or $script:ResumeInternetAfterConnect)) {
        Resume-WiFiAfterCredential -ConnectionSucceeded $true
    }
    Update-ControlState
}

function Check-BackgroundJobs {
    if ($script:FormClosing) { return }
    foreach ($name in @($script:BackgroundJobs.Keys)) {
        $job = $script:BackgroundJobs[$name]
        if ($null -eq $job) {
            $script:BackgroundJobs.Remove($name)
            continue
        }
        try {
            # Receive-Job sobre una tarea sin datos sigue teniendo coste de
            # serialización. Se consulta antes HasMoreData para no vaciar en balde
            # miles de veces por sesión (el temporizador pasa cada segundo).
            $hasData = $true
            try { $hasData = [bool]$job.HasMoreData } catch { $hasData = $true }
            if ($hasData) {
                $receiveErrors = @()
                $results = @($job | Receive-Job -ErrorAction Continue -ErrorVariable receiveErrors)
                foreach ($receiveError in @($receiveErrors)) {
                    if ($null -ne $receiveError) {
                        Write-Log "Error al leer la tarea '$name': $(Get-ErrorDiagnosticText -ErrorRecord $receiveError)" "WARN"
                    }
                }
                foreach ($result in $results) {
                    if ($null -ne $result) { Handle-BackgroundResult -Result $result }
                }
            }
        }
        catch { Write-Log "Error al leer la tarea '$name': $(Get-ErrorDiagnosticText -ErrorRecord $_)" "WARN" }

        if ($job.State -in @('Completed', 'Failed', 'Stopped', 'Disconnected')) {
            $terminalState = $job.State
            if ($name -eq 'Scan') {
                Write-Log "Tarea Scan finalizada: estado=$terminalState; Id=$($job.Id); instancia=$($job.InstanceId)." "INFO"
            }
            if ($terminalState -eq 'Failed') {
                $jobReason = $null
                try { $jobReason = $job.JobStateInfo.Reason } catch { }
                if ($null -ne $jobReason) {
                    Write-Log "Causa del fallo de la tarea '$name': $(Get-ErrorDiagnosticText -ErrorRecord $jobReason)" "ERROR"
                }
            }
            if ($name -eq 'InternetMonitor') {
                $script:InternetMonitoring = $false
                if ($terminalState -eq 'Failed') { $script:InternetText = "Internet ↓: error" }
                else { $script:InternetText = "Internet ↓: detenido" }
                $script:InternetSampleValid = $false
                Write-Log "El monitor de Internet terminó." "WARN"
                Update-SpeedUI
                Update-GraphSummary
            }
            if ($name -eq 'Speed' -and $terminalState -in @('Failed', 'Stopped', 'Disconnected')) {
                $stoppedByUser = $terminalState -eq 'Stopped'
                $script:SpeedTestText = if ($stoppedByUser) { "Prueba: cancelada" } else { "Prueba: error" }
                $script:InternetText = if ($stoppedByUser) { "Internet ↓: medición cancelada" } else { "Internet ↓: error" }
                $script:InternetSampleValid = $false
                Write-Log "La tarea de velocidad terminó sin un resultado válido." "WARN"
                Update-SpeedUI
                Update-GraphSummary
            }
            if ($name -eq 'Monitor' -and $script:Monitoring) {
                $script:Monitoring = $false
                $script:VpnSampleValid = $false
                $script:VpnRateValid = $false
                $script:WiFiSampleValid = $false
                $script:VpnStatusText = "Vigilancia detenida"
                $script:VpnDurationSeconds = 0.0
                $script:VpnConnectedSince = [DateTime]::MinValue
                $script:VpnServer = ""; $script:VpnLocalIP = ""
                Write-Log "El trabajo de vigilancia terminó; la vigilancia está detenida." "WARN"
                Update-StatusUI -MainText "$($script:IcoDot) VIGILANCIA DETENIDA" -MainColor ([System.Drawing.Color]::FromArgb(156, 163, 175)) -SubText "Pulsa Iniciar Vigilancia para reanudar"
            }
            if ($name -eq 'Auto' -and $terminalState -in @('Failed', 'Stopped', 'Disconnected')) {
                $script:AutoPendingStart = $false
                $script:AutoCompleted = $true
                Update-StatusUI -MainText "$($script:IcoX) ERROR EN CONFIGURACIÓN AUTOMÁTICA" -MainColor ([System.Drawing.Color]::FromArgb(248, 113, 113)) -SubText "El proceso terminó sin un resultado válido; revisa el registro"
            }
            if ($terminalState -eq 'Failed') { Write-Log "La tarea '$name' falló en el proceso de segundo plano." "ERROR" }
            try { Remove-Job -Job $job -Force -ErrorAction SilentlyContinue } catch { }
            $script:BackgroundJobs.Remove($name)
            if ($name -eq 'Scan' -and $script:AutoScanPending) {
                $script:AutoScanPending = $false
                if ($terminalState -eq 'Completed' -and $script:StartupScanSucceeded) {
                    # El escaneo inicial ya terminó y se retiró del registro de
                    # tareas; ahora sí puede arrancar el flujo Auto sin solaparse.
                    Start-AutoJob
                }
                else {
                    $script:AutoStarted = $false
                    $script:AutoCompleted = $true
                    Update-StatusUI -MainText "$($script:IcoX) ERROR EN ESCANEO INICIAL" -MainColor ([System.Drawing.Color]::FromArgb(248, 113, 113)) -SubText "Pulsa Refrescar para reintentar la búsqueda de redes"
                    Write-Log "El escaneo inicial no devolvió una lista válida; no se inició la conexión automática." "WARN"
                }
            }
            if ($name -eq 'Auto') {
                if ($script:AutoPendingStart -and $terminalState -eq 'Completed') {
                    $script:AutoPendingStart = $false
                    # El worker Auto ya terminó; ahora los monitores pueden
                    # coexistir sin solaparse con la conexión u optimización.
                    Start-Monitoring
                    Start-InternetMonitor
                }
                else { $script:AutoPendingStart = $false }
            }
            if ($name -eq 'Connect') {
                if ($script:MonitorPendingStart -and $terminalState -eq 'Completed') {
                    $script:MonitorPendingStart = $false
                    Start-Monitoring
                }
                else { $script:MonitorPendingStart = $false }
            }
        }
    }
    # El gráfico se invalida solo cuando hay muestras nuevas; el estado de los
    # controles se recalcula únicamente si cambió alguna tarea en curso.
    if ($script:GraphVersion -ne $script:GraphPaintedVersion) {
        $script:GraphPaintedVersion = $script:GraphVersion
        Update-GraphSummary
        if ($null -ne $script:GraphPanel) { $script:GraphPanel.Invalidate() }
    }
    $uiSignature = "{0}|{1}|{2}|{3}" -f $script:BackgroundJobs.Count, $script:Monitoring,
        [string]$script:TargetSSID, [bool]$script:CredentialDialogOpen
    if ($uiSignature -ne $script:LastUiSignature) {
        $script:LastUiSignature = $uiSignature
        Update-ControlState
    }
    if ($null -ne $script:PendingCredentialRequest -and -not $script:CredentialDialogOpen) {
        $credentialRequest = $script:PendingCredentialRequest
        $script:PendingCredentialRequest = $null
        if ($null -eq $script:ChkAutoRoam -or $script:ChkAutoRoam.Checked) {
            Request-WiFiConnection -SSID $credentialRequest.SSID -Auth $credentialRequest.Auth `
                -Signal $credentialRequest.Signal -FromRoam $credentialRequest.FromRoam
        }
    }
}

function Start-AutoJob {
    if ($script:AutoStarted) { return }
    $script:AutoStarted = $true
    $script:AutoPendingStart = $false
    Update-StatusUI -MainText "$($script:IcoDot) CONFIGURACIÓN AUTOMÁTICA EN CURSO" -MainColor ([System.Drawing.Color]::FromArgb(34, 211, 238)) -SubText "Buscando la mejor red visible con perfil guardado"
    if (Start-BackgroundTask -Name 'Auto' -Mode 'Auto' -Payload @{}) {
        Write-Log "Escaneo, selección, conexión y optimización automáticos iniciados." "CYAN"
    }
    else {
        $script:AutoStarted = $false
        $script:AutoCompleted = $true
        Update-StatusUI -MainText "$($script:IcoX) NO SE PUDO INICIAR EL PROCESO AUTOMÁTICO" -MainColor ([System.Drawing.Color]::FromArgb(248, 113, 113)) -SubText "Revisa el registro"
    }
    Update-ControlState
}

function Start-AutoWorkflow {
    if ($script:AutoStarted -or $script:AutoScanPending) { return }
    $script:AutoScanPending = $true
    $script:StartupScanSucceeded = $false
    $script:AutoCompleted = $false
    Update-StatusUI -MainText "$($script:IcoDot) REFRESCO INICIAL DE WI-FI" -MainColor ([System.Drawing.Color]::FromArgb(34, 211, 238)) -SubText "Buscando conexiones Wi-Fi visibles"
    if (Start-BackgroundTask -Name 'Scan' -Mode 'Scan' -Payload @{}) {
        Write-Log "Refresco inicial de conexiones Wi-Fi iniciado." "CYAN"
    }
    else {
        $script:AutoScanPending = $false
        $script:AutoCompleted = $true
        Update-StatusUI -MainText "$($script:IcoX) NO SE PUDO INICIAR EL REFRESCO" -MainColor ([System.Drawing.Color]::FromArgb(248, 113, 113)) -SubText "Pulsa Refrescar para reintentar"
    }
    Update-ControlState
}

function Refresh-NetworkList {
    if (-not (Test-CanStartAction)) { return }
    if (Start-BackgroundTask -Name 'Scan' -Mode 'Scan' -Payload @{}) {
        Write-Log "Buscando adaptador y redes en segundo plano..." "INFO"
        Update-ControlState
    }
}

function Stop-Monitoring {
    $script:Monitoring = $false
    $script:MonitorPendingStart = $false
    $script:MonitorState = "Idle"
    $script:VpnSampleValid = $false
    $script:VpnRateValid = $false
    $script:WiFiSampleValid = $false
    $script:VpnStatusText = "Vigilancia detenida"
    $script:VpnDurationSeconds = 0.0
    $script:VpnConnectedSince = [DateTime]::MinValue
    $script:VpnServer = ""; $script:VpnLocalIP = ""
    Update-GraphSummary
    if ($script:BackgroundJobs.ContainsKey('Monitor')) {
        $job = $script:BackgroundJobs['Monitor']
        if ($null -ne $job -and $job.State -eq 'Running') {
            try { Stop-Job -Job $job -ErrorAction SilentlyContinue } catch { }
        }
        try { Remove-Job -Job $job -Force -ErrorAction SilentlyContinue } catch { }
        $script:BackgroundJobs.Remove('Monitor')
    }
    Write-Log "Vigilancia detenida. La conexión actual no se ha cortado." "INFO"
    Update-StatusUI -MainText "$($script:IcoDot) VIGILANCIA DETENIDA" -MainColor ([System.Drawing.Color]::FromArgb(156, 163, 175)) -SubText "Puedes desconectar manualmente cuando quieras"
    Update-ControlState
}

function Start-Monitoring {
    if ([string]::IsNullOrWhiteSpace($script:TargetSSID)) {
        Write-Log "Primero selecciona o conecta una red desde la lista." "WARN"
        return
    }
    if ($script:Monitoring) { return }
    if (-not (Test-CanStartAction -KeepInternetMonitor)) { return }
    $payload = @{
        SSID = $script:TargetSSID; ProfileName = $script:TargetProfile
        AdapterName = $script:AdapterName; AutoVPN = $script:ChkAutoVPN.Checked
        AutoSwitch = $script:ChkAutoRoam.Checked
    }
    if (Start-BackgroundTask -Name 'Monitor' -Mode 'Monitor' -Payload $payload) {
        $script:Monitoring = $true
        $script:MonitorState = "Monitor"
        Write-Log "Vigilancia iniciada para '$($script:TargetSSID)'." "SUCCESS"
        $roamStatus = if ($script:ChkAutoRoam.Checked) { "conmutación automática activa" } else { "conmutación automática desactivada" }
        Update-StatusUI -MainText "$($script:IcoDot) VIGILANDO: $($script:TargetSSID)" -MainColor ([System.Drawing.Color]::FromArgb(34, 211, 238)) -SubText "Recuperación automática; $roamStatus; redes nuevas requieren autorización"
    }
    Update-ControlState
}

# ============================================================================
# Memoria de la interfaz: indicador, liberación y reporte bajo demanda.
# ============================================================================
function Get-WorkerProcessSummary {
    # Coste de las tareas Start-Job (cada una es un proceso aparte). Se consulta
    # solo cuando el usuario pide el reporte: no se ejecuta en el bucle de la UI.
    $summary = [pscustomobject]@{ Count = 0; WorkingSetMB = 0.0; Detail = @() }
    $detail = New-Object System.Collections.Generic.List[string]
    try {
        $children = @(Get-CimInstance -ClassName Win32_Process -Filter "ParentProcessId=$PID" -ErrorAction Stop)
        foreach ($child in $children) {
            $childProcess = $null
            try { $childProcess = Get-Process -Id ([int]$child.ProcessId) -ErrorAction Stop } catch { $childProcess = $null }
            if ($null -eq $childProcess) { continue }
            $childMB = [math]::Round($childProcess.WorkingSet64 / 1048576.0, 1)
            $summary.Count++
            $summary.WorkingSetMB += $childMB
            [void]$detail.Add(("  PID {0}: {1} MB" -f $childProcess.Id, $childMB))
        }
    }
    catch { }
    $summary.WorkingSetMB = [math]::Round($summary.WorkingSetMB, 1)
    $summary.Detail = $detail.ToArray()
    return $summary
}

function Update-MemoryLabel {
    if ($null -eq $script:MemoryLabel) { return }
    $memory = Get-CurrentProcessMemory
    if (-not $memory.Available) { $script:MemoryLabel.Text = "RAM app: no disponible"; return }
    $autoText = if ($script:MemoryAutoTrimEnabled) { "auto $($script:MemoryAutoTrimThresholdMB) MB" } else { "auto off" }
    $script:MemoryLabel.Text = ("RAM: {0} MB (privada {1} MB) | tareas: {2} | {3}" -f
        $memory.WorkingSetMB, $memory.PrivateMB, $script:BackgroundJobs.Count, $autoText)
}

function Invoke-MemoryMaintenance {
    param([switch]$Force)
    if (-not $Force -and -not $script:MemoryAutoTrimEnabled) {
        Update-MemoryLabel
        return $null
    }
    $threshold = if ($Force) { 0 } else { $script:MemoryAutoTrimThresholdMB }
    $trim = Invoke-WorkingSetTrim -ThresholdPrivateMB $threshold -MinIntervalSeconds 600 -Force:$Force
    Update-MemoryLabel
    if ($null -ne $trim -and $trim.TrimApplied) {
        Write-Log (Format-WorkingSetTrimText -Trim $trim) "INFO"
    }
    return $trim
}

function Show-MemoryReport {
    param([switch]$Trim)

    # La liberación se ejecuta antes de medir para que el reporte muestre el
    # resultado real (working set antes y después) y no una cifra intermedia.
    $trimText = ""
    if ($Trim) {
        $trim = Invoke-MemoryMaintenance -Force
        $trimText = Format-WorkingSetTrimText -Trim $trim
    }
    $memory = Get-CurrentProcessMemory -IncludeManagedHeap
    $workers = Get-WorkerProcessSummary
    $lines = New-Object System.Collections.Generic.List[string]
    [void]$lines.Add("Wi-Fi Lock & VPN Shield v4.0 - uso de memoria")
    [void]$lines.Add("")
    [void]$lines.Add("Proceso de la interfaz (PID $PID):")
    [void]$lines.Add("  Working set:            $($memory.WorkingSetMB) MB")
    [void]$lines.Add("  Memoria privada:        $($memory.PrivateMB) MB")
    [void]$lines.Add("  Montículo administrado: $($memory.ManagedMB) MB")
    [void]$lines.Add("  Subprocesos: $($memory.Threads) | identificadores: $($memory.Handles)")
    [void]$lines.Add("")
    [void]$lines.Add("Tareas en segundo plano registradas: $($script:BackgroundJobs.Count)")
    if ($workers.Count -gt 0) {
        [void]$lines.Add("Procesos de tareas (Start-Job): $($workers.Count) con $($workers.WorkingSetMB) MB en total")
        foreach ($detailLine in $workers.Detail) { [void]$lines.Add($detailLine) }
    }
    else {
        [void]$lines.Add("Sin procesos de tareas hijos de este proceso.")
    }
    [void]$lines.Add("")
    $autoText = if ($script:MemoryAutoTrimEnabled) { "activa (umbral $($script:MemoryAutoTrimThresholdMB) MB privados)" } else { "desactivada" }
    [void]$lines.Add("Liberación automática del working set: $autoText")
    [void]$lines.Add("El registro visible se limita a 128 KB y las muestras del gráfico a 120 puntos.")
    [void]$lines.Add("")
    [void]$lines.Add("Cada tarea Start-Job es un proceso PowerShell completo: detener la vigilancia")
    [void]$lines.Add("y el monitor de Internet devuelve al sistema la memoria de esos procesos.")
    if (-not [string]::IsNullOrWhiteSpace($trimText)) {
        [void]$lines.Add("")
        [void]$lines.Add($trimText)
    }
    [System.Windows.Forms.MessageBox]::Show(($lines -join "`r`n"), "Memoria del programa",
        [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Information) | Out-Null
}

# ============================================================================
# Construcción de la interfaz
# ============================================================================
$form = New-Object System.Windows.Forms.Form
$form.Text = "Wi-Fi Lock & VPN Shield v4.0 - Windows 11"
$form.Size = New-Object System.Drawing.Size(1120, 740)
$form.MinimumSize = New-Object System.Drawing.Size(960, 680)
$form.StartPosition = 'CenterScreen'
$form.BackColor = [System.Drawing.Color]::FromArgb(10, 14, 23)
$form.ForeColor = [System.Drawing.Color]::FromArgb(243, 244, 246)
$form.Font = New-Object System.Drawing.Font("Segoe UI", 9.5)

$root = New-Object System.Windows.Forms.TableLayoutPanel
$root.Dock = 'Fill'
$root.ColumnCount = 1
$root.RowCount = 5
[void]$root.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 100)))
$root.BackColor = [System.Drawing.Color]::FromArgb(10, 14, 23)
[void]$root.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Absolute, 64)))
[void]$root.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Absolute, 350)))
# 90 px: la barra de registro aloja ahora también el botón de memoria y debe
# poder envolver sus controles en ventanas estrechas sin recortarlos.
[void]$root.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Absolute, 90)))
[void]$root.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Percent, 100)))
[void]$root.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Absolute, 58)))
$form.Controls.Add($root)

$headerPanel = New-Object System.Windows.Forms.Panel
$headerPanel.Dock = 'Fill'
$headerPanel.BackColor = [System.Drawing.Color]::FromArgb(15, 23, 42)
$root.Controls.Add($headerPanel, 0, 0)
$accentBar = New-Object System.Windows.Forms.Panel
$accentBar.BackColor = [System.Drawing.Color]::FromArgb(6, 182, 212)
$accentBar.Width = 5
$accentBar.Dock = 'Left'
$headerPanel.Controls.Add($accentBar)
$headerStatus = New-Object System.Windows.Forms.Panel
$headerStatus.Dock = 'Right'
$headerStatus.Width = 280
$headerStatus.BackColor = [System.Drawing.Color]::FromArgb(15, 23, 42)
$headerPanel.Controls.Add($headerStatus)
$script:ConnectionIconPanel = New-Object System.Windows.Forms.Panel
$script:ConnectionIconPanel.Size = New-Object System.Drawing.Size(42, 42)
$script:ConnectionIconPanel.Location = New-Object System.Drawing.Point(8, 11)
$script:ConnectionIconPanel.BackColor = [System.Drawing.Color]::FromArgb(15, 23, 42)
$script:ConnectionIconPanel.Add_Paint({
    param($sender, $e)
    Draw-ConnectionIcon -Graphics $e.Graphics -Bounds $sender.ClientRectangle -State $script:ConnectionState
})
$headerStatus.Controls.Add($script:ConnectionIconPanel)
$script:ConnectionLabel = New-UILabel -Text "Comprobando Internet..." -Size 8 -Color ([System.Drawing.Color]::FromArgb(148, 163, 184))
$script:ConnectionLabel.AutoSize = $false
$script:ConnectionLabel.Location = New-Object System.Drawing.Point(54, 20)
$script:ConnectionLabel.Size = New-Object System.Drawing.Size(215, 24)
$script:ConnectionLabel.TextAlign = 'MiddleLeft'
$headerStatus.Controls.Add($script:ConnectionLabel)
$lblTitle = New-UILabel -Text "WI-FI LOCK && VPN SHIELD v4.0" -Size 14 -Bold $true -Color ([System.Drawing.Color]::FromArgb(34, 211, 238))
$lblTitle.Location = New-Object System.Drawing.Point(20, 10)
$headerPanel.Controls.Add($lblTitle)
$lblSub = New-UILabel -Text "Selección + conmutación Wi-Fi + optimización + VPN + tráfico en vivo" -Size 8.5 -Color ([System.Drawing.Color]::FromArgb(148, 163, 184))
$lblSub.Location = New-Object System.Drawing.Point(22, 42)
$headerPanel.Controls.Add($lblSub)

$main = New-Object System.Windows.Forms.TableLayoutPanel
$main.Dock = 'Fill'
$main.ColumnCount = 2
$main.RowCount = 1
$main.Padding = New-Object System.Windows.Forms.Padding(8)
[void]$main.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Percent, 100)))
[void]$main.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 55)))
[void]$main.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 45)))
$root.Controls.Add($main, 0, 1)

$netCard = New-Object System.Windows.Forms.TableLayoutPanel
$netCard.Dock = 'Fill'
$netCard.ColumnCount = 1
$netCard.RowCount = 4
$netCard.BackColor = [System.Drawing.Color]::FromArgb(17, 24, 39)
$netCard.Margin = New-Object System.Windows.Forms.Padding(0)
[void]$netCard.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 100)))
[void]$netCard.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Absolute, 26)))
[void]$netCard.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Percent, 100)))
[void]$netCard.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Absolute, 165)))
[void]$netCard.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Absolute, 30)))
$main.Controls.Add($netCard, 0, 0)
$lblNetHeader = New-UILabel -Text "REDES WI-FI VISIBLES" -Size 8.5 -Bold $true -Color ([System.Drawing.Color]::FromArgb(148, 163, 184))
$lblNetHeader.Dock = 'Fill'
$lblNetHeader.TextAlign = 'MiddleLeft'
$netCard.Controls.Add($lblNetHeader, 0, 0)
$script:ListNetworks = New-Object System.Windows.Forms.ListBox
$script:ListNetworks.Dock = 'Fill'
$script:ListNetworks.Margin = New-Object System.Windows.Forms.Padding(5)
$script:ListNetworks.BackColor = [System.Drawing.Color]::FromArgb(10, 14, 23)
$script:ListNetworks.ForeColor = [System.Drawing.Color]::White
$script:ListNetworks.BorderStyle = [System.Windows.Forms.BorderStyle]::FixedSingle
$script:ListNetworks.DrawMode = [System.Windows.Forms.DrawMode]::OwnerDrawFixed
$script:ListNetworks.ItemHeight = 30
$script:ListNetworks.IntegralHeight = $false
$netCard.Controls.Add($script:ListNetworks, 0, 1)
$graphCard = New-Object System.Windows.Forms.TableLayoutPanel
$graphCard.Dock = 'Fill'
$graphCard.ColumnCount = 1
$graphCard.RowCount = 3
$graphCard.Margin = New-Object System.Windows.Forms.Padding(0)
[void]$graphCard.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 100)))
[void]$graphCard.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Percent, 100)))
[void]$graphCard.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Absolute, 20)))
[void]$graphCard.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Absolute, 34)))
$netCard.Controls.Add($graphCard, 0, 2)
$script:GraphPanel = New-Object System.Windows.Forms.Panel
$script:GraphPanel.Dock = 'Fill'
$script:GraphPanel.BackColor = [System.Drawing.Color]::FromArgb(10, 14, 23)
$script:GraphPanel.Margin = New-Object System.Windows.Forms.Padding(5, 0, 5, 0)
$script:GraphPanel.Add_Paint({
    param($sender, $e)
    Draw-Graph -Graphics $e.Graphics -Bounds $sender.ClientRectangle
})
$graphCard.Controls.Add($script:GraphPanel, 0, 0)
$script:GraphSummaryLabel = New-UILabel -Text "Esperando mediciones reales..." -Size 7.5 -Color ([System.Drawing.Color]::FromArgb(148, 163, 184))
$script:GraphSummaryLabel.Dock = 'Fill'
$script:GraphSummaryLabel.AutoSize = $false
$script:GraphSummaryLabel.TextAlign = 'MiddleLeft'
$graphCard.Controls.Add($script:GraphSummaryLabel, 0, 1)
$script:VpnDetailsLabel = New-UILabel -Text "VPN: No detectada | Duración: 00:00:00`r`nServidor: no detectado | IP local: no detectada" -Size 7.5 -Color ([System.Drawing.Color]::FromArgb(148, 163, 184))
$script:VpnDetailsLabel.Dock = 'Fill'
$script:VpnDetailsLabel.AutoSize = $false
$script:VpnDetailsLabel.TextAlign = 'MiddleLeft'
$graphCard.Controls.Add($script:VpnDetailsLabel, 0, 2)

$networkActions = New-Object System.Windows.Forms.TableLayoutPanel
$networkActions.Dock = 'Fill'
$networkActions.ColumnCount = 3
$networkActions.RowCount = 1
$networkActions.Margin = New-Object System.Windows.Forms.Padding(0)
[void]$networkActions.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Absolute, 30)))
[void]$networkActions.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 34)))
[void]$networkActions.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 31)))
[void]$networkActions.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 35)))
$script:BtnRefresh = New-UIButton -Text "$($script:IcoRefresh) Refrescar" -BackColor ([System.Drawing.Color]::FromArgb(30, 41, 59)) -ForeColor ([System.Drawing.Color]::FromArgb(56, 189, 248)) -Height 24 -FontSize 8 -Width 110
$networkActions.Controls.Add($script:BtnRefresh, 0, 0)
$script:BtnAddNetwork = New-UIButton -Text "Red sin perfil" -BackColor ([System.Drawing.Color]::FromArgb(30, 41, 59)) -ForeColor ([System.Drawing.Color]::FromArgb(226, 232, 240)) -Height 24 -FontSize 8 -Width 120
$networkActions.Controls.Add($script:BtnAddNetwork, 1, 0)
$script:ChkAutoRoam = New-Object System.Windows.Forms.CheckBox
$script:ChkAutoRoam.Text = "Cambiar red auto"
$script:ChkAutoRoam.Checked = $true
$script:ChkAutoRoam.Dock = 'None'; $script:ChkAutoRoam.AutoSize = $true
$script:ChkAutoRoam.Anchor = ([System.Windows.Forms.AnchorStyles]::Top -bor [System.Windows.Forms.AnchorStyles]::Left)
$script:ChkAutoRoam.ForeColor = [System.Drawing.Color]::FromArgb(156, 163, 175)
$script:ChkAutoRoam.Font = New-Object System.Drawing.Font("Segoe UI", 8)
$networkActions.Controls.Add($script:ChkAutoRoam, 2, 0)
$netCard.Controls.Add($networkActions, 0, 3)

$ctrlCard = New-Object System.Windows.Forms.TableLayoutPanel
$ctrlCard.Dock = 'Fill'
$ctrlCard.Margin = New-Object System.Windows.Forms.Padding(0)
$ctrlCard.AutoScroll = $true
$ctrlCard.ColumnCount = 1
$ctrlCard.RowCount = 9
$ctrlCard.BackColor = [System.Drawing.Color]::FromArgb(17, 24, 39)
[void]$ctrlCard.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 100)))
$ctrlHeights = @(24, 28, 28, 28, 28, 28, 54, 28)
for ($i = 0; $i -lt $ctrlHeights.Count; $i++) {
    $rowHeight = $ctrlHeights[$i]
    [void]$ctrlCard.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Absolute, $rowHeight)))
}
# La última fila absorbe el espacio libre. Así ningún botón heredará una altura
# enorme cuando la ventana se maximice o se redimensionen las columnas.
[void]$ctrlCard.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Percent, 100)))
$main.Controls.Add($ctrlCard, 1, 0)
$lblCtrlHeader = New-UILabel -Text "CONTROL Y OPTIMIZACIÓN" -Size 8.5 -Bold $true -Color ([System.Drawing.Color]::FromArgb(148, 163, 184))
$lblCtrlHeader.Dock = 'Fill'
$lblCtrlHeader.TextAlign = 'MiddleLeft'
$ctrlCard.Controls.Add($lblCtrlHeader, 0, 0)

$script:BtnConnect = New-UIButton -Text "$($script:IcoOk) Conectar y Bloquear red" -BackColor ([System.Drawing.Color]::FromArgb(16, 185, 129)) -ForeColor ([System.Drawing.Color]::White) -Height 24 -Width 230
$ctrlCard.Controls.Add($script:BtnConnect, 0, 1)
$script:BtnOptimize = New-UIButton -Text "$($script:IcoGear) Optimización equilibrada (MT7921/TCP)" -BackColor ([System.Drawing.Color]::FromArgb(245, 158, 11)) -ForeColor ([System.Drawing.Color]::Black) -Height 24 -FontSize 8 -Width 280
$ctrlCard.Controls.Add($script:BtnOptimize, 0, 2)

# Restaurar y Reparación comparten una fila para que ninguna acción quede
# fuera del panel visible al reducir la ventana.
$secondaryActions = New-Object System.Windows.Forms.TableLayoutPanel
$secondaryActions.Dock = 'Fill'
$secondaryActions.Margin = New-Object System.Windows.Forms.Padding(0)
$secondaryActions.ColumnCount = 2
$secondaryActions.RowCount = 1
[void]$secondaryActions.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Absolute, 28)))
[void]$secondaryActions.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 50)))
[void]$secondaryActions.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 50)))
$script:BtnRestore = New-UIButton -Text "$($script:IcoSave) Restaurar copia" -BackColor ([System.Drawing.Color]::FromArgb(51, 65, 85)) -ForeColor ([System.Drawing.Color]::FromArgb(226, 232, 240)) -Height 24 -FontSize 8 -Width 150
$script:BtnRestore.Enabled = $false
$secondaryActions.Controls.Add($script:BtnRestore, 0, 0)
$script:BtnDeep = New-UIButton -Text "$($script:IcoBolt) Reparación profunda" -BackColor ([System.Drawing.Color]::FromArgb(51, 65, 85)) -ForeColor ([System.Drawing.Color]::FromArgb(226, 232, 240)) -Height 24 -FontSize 8 -Width 160
$secondaryActions.Controls.Add($script:BtnDeep, 1, 0)
$ctrlCard.Controls.Add($secondaryActions, 0, 3)

$startStop = New-Object System.Windows.Forms.TableLayoutPanel
$startStop.Dock = 'Fill'
$startStop.ColumnCount = 3
$startStop.RowCount = 1
[void]$startStop.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Absolute, 28)))
[void]$startStop.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 45)))
[void]$startStop.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 25)))
[void]$startStop.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 30)))
$script:BtnStart = New-UIButton -Text "$($script:IcoPlay) Iniciar vigilancia" -BackColor ([System.Drawing.Color]::FromArgb(6, 182, 212)) -ForeColor ([System.Drawing.Color]::Black) -Height 24 -FontSize 8 -Width 170
$script:BtnStart.Enabled = $false
$startStop.Controls.Add($script:BtnStart, 0, 0)
$script:BtnStop = New-UIButton -Text "$($script:IcoStop) Detener" -BackColor ([System.Drawing.Color]::FromArgb(239, 68, 68)) -ForeColor ([System.Drawing.Color]::White) -Height 24 -FontSize 8 -Width 90
$script:BtnStop.Enabled = $false
$startStop.Controls.Add($script:BtnStop, 1, 0)
$ctrlCard.Controls.Add($startStop, 0, 4)

$script:BtnDisconnect = New-UIButton -Text "$($script:IcoX) Desconectar y liberar" -BackColor ([System.Drawing.Color]::FromArgb(30, 41, 59)) -ForeColor ([System.Drawing.Color]::FromArgb(248, 113, 113)) -Height 24 -FontSize 8 -Width 190
$ctrlCard.Controls.Add($script:BtnDisconnect, 0, 5)
$script:SpeedLabel = New-Object System.Windows.Forms.Label
$script:SpeedLabel.Dock = 'Fill'
$script:SpeedLabel.AutoSize = $false
$script:SpeedLabel.TextAlign = 'MiddleLeft'
$script:SpeedLabel.Font = New-Object System.Drawing.Font("Consolas", 9)
$script:SpeedLabel.ForeColor = [System.Drawing.Color]::FromArgb(148, 163, 184)
$ctrlCard.Controls.Add($script:SpeedLabel, 0, 6)

$speedButtons = New-Object System.Windows.Forms.TableLayoutPanel
$speedButtons.Dock = 'Fill'
$speedButtons.ColumnCount = 3
$speedButtons.RowCount = 1
$speedButtons.Margin = New-Object System.Windows.Forms.Padding(0)
[void]$speedButtons.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Absolute, 28)))
[void]$speedButtons.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 40)))
[void]$speedButtons.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 25)))
[void]$speedButtons.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 35)))
$script:BtnSpeed = New-UIButton -Text "Medir Internet" -BackColor ([System.Drawing.Color]::FromArgb(2, 132, 199)) -ForeColor ([System.Drawing.Color]::White) -Height 24 -FontSize 8 -Width 120
$speedButtons.Controls.Add($script:BtnSpeed, 0, 0)
$script:BtnSpeedCancel = New-UIButton -Text "Cancelar" -BackColor ([System.Drawing.Color]::FromArgb(51, 65, 85)) -ForeColor ([System.Drawing.Color]::White) -Height 24 -FontSize 8 -Width 80
$script:BtnSpeedCancel.Enabled = $false
$speedButtons.Controls.Add($script:BtnSpeedCancel, 1, 0)
$script:BtnInternet = New-UIButton -Text "Internet en vivo" -BackColor ([System.Drawing.Color]::FromArgb(8, 145, 178)) -ForeColor ([System.Drawing.Color]::White) -Height 24 -FontSize 8 -Width 120
$speedButtons.Controls.Add($script:BtnInternet, 2, 0)
$ctrlCard.Controls.Add($speedButtons, 0, 7)
$script:ChkAutoVPN = New-Object System.Windows.Forms.CheckBox
$script:ChkAutoVPN.Text = "Auto-VPN"
$script:ChkAutoVPN.Checked = $true
$script:ChkAutoVPN.Dock = 'None'
$script:ChkAutoVPN.AutoSize = $true
$script:ChkAutoVPN.Anchor = ([System.Windows.Forms.AnchorStyles]::Top -bor [System.Windows.Forms.AnchorStyles]::Left)
$script:ChkAutoVPN.ForeColor = [System.Drawing.Color]::FromArgb(156, 163, 175)
$script:ChkAutoVPN.Font = New-Object System.Drawing.Font("Segoe UI", 8)
$startStop.Controls.Add($script:ChkAutoVPN, 2, 0)
Update-SpeedUI
Update-GraphSummary
Update-ConnectionUI

$logBar = New-Object System.Windows.Forms.FlowLayoutPanel
$logBar.Dock = 'Fill'
$logBar.FlowDirection = 'LeftToRight'
$logBar.WrapContents = $true
$logBar.AutoScroll = $false
$logBar.BackColor = [System.Drawing.Color]::FromArgb(17, 24, 39)
$logBar.Padding = New-Object System.Windows.Forms.Padding(6, 5, 6, 3)
$root.Controls.Add($logBar, 0, 2)
$btnSaveLog = New-UIButton -Text "$($script:IcoSave) Guardar log" -BackColor ([System.Drawing.Color]::FromArgb(16, 185, 129)) -ForeColor ([System.Drawing.Color]::White) -Height 24 -FontSize 8 -Width 115
$logBar.Controls.Add($btnSaveLog)
$btnCopyLog = New-UIButton -Text "$($script:IcoCopy) Copiar" -BackColor ([System.Drawing.Color]::FromArgb(30, 41, 59)) -ForeColor ([System.Drawing.Color]::White) -Height 24 -FontSize 8 -Width 80
$logBar.Controls.Add($btnCopyLog)
$script:BtnDiag = New-UIButton -Text "$($script:IcoInfo) Diagnóstico" -BackColor ([System.Drawing.Color]::FromArgb(2, 132, 199)) -ForeColor ([System.Drawing.Color]::White) -Height 24 -FontSize 8 -Width 110
$logBar.Controls.Add($script:BtnDiag)
$btnClearLog = New-UIButton -Text "$($script:IcoX) Limpiar" -BackColor ([System.Drawing.Color]::FromArgb(51, 65, 85)) -ForeColor ([System.Drawing.Color]::White) -Height 24 -FontSize 8 -Width 80
$logBar.Controls.Add($btnClearLog)
$btnFast = New-UIButton -Text "Fast.com (navegador)" -BackColor ([System.Drawing.Color]::FromArgb(8, 145, 178)) -ForeColor ([System.Drawing.Color]::White) -Height 24 -FontSize 8 -Width 140
$logBar.Controls.Add($btnFast)
$btnCloudflare = New-UIButton -Text "Cloudflare (navegador)" -BackColor ([System.Drawing.Color]::FromArgb(2, 132, 199)) -ForeColor ([System.Drawing.Color]::White) -Height 24 -FontSize 8 -Width 155
$logBar.Controls.Add($btnCloudflare)
$btnMemory = New-UIButton -Text "[RAM] Liberar memoria" -BackColor ([System.Drawing.Color]::FromArgb(71, 85, 105)) -ForeColor ([System.Drawing.Color]::White) -Height 24 -FontSize 8 -Width 150
$logBar.Controls.Add($btnMemory)
$script:ChkAutoScroll = New-Object System.Windows.Forms.CheckBox
$script:ChkAutoScroll.Text = "Auto-scroll"
$script:ChkAutoScroll.Checked = $true
$script:ChkAutoScroll.AutoSize = $true
$script:ChkAutoScroll.ForeColor = [System.Drawing.Color]::FromArgb(156, 163, 175)
$logBar.Controls.Add($script:ChkAutoScroll)

$logContainer = New-Object System.Windows.Forms.Panel
$logContainer.Dock = 'Fill'
$logContainer.BackColor = [System.Drawing.Color]::FromArgb(7, 11, 18)
$logContainer.Padding = New-Object System.Windows.Forms.Padding(10, 0, 10, 6)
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

$footerPanel = New-Object System.Windows.Forms.Panel
$footerPanel.Dock = 'Fill'
$footerPanel.BackColor = [System.Drawing.Color]::FromArgb(15, 23, 42)
$root.Controls.Add($footerPanel, 0, 4)
$script:StatusLabel = New-UILabel -Text "$($script:IcoDot) INICIANDO CONFIGURACIÓN AUTOMÁTICA" -Size 9 -Bold $true -Color ([System.Drawing.Color]::FromArgb(148, 163, 184))
$script:StatusLabel.Location = New-Object System.Drawing.Point(14, 6)
$footerPanel.Controls.Add($script:StatusLabel)
$script:SubStatusLabel = New-UILabel -Text "Perfiles guardados: conmutación automática; redes nuevas requieren autorización" -Size 8.5 -Color ([System.Drawing.Color]::FromArgb(100, 116, 139))
$script:SubStatusLabel.Location = New-Object System.Drawing.Point(14, 32)
$footerPanel.Controls.Add($script:SubStatusLabel)
# Indicador de memoria: working set y bytes privados del proceso de la interfaz.
# Se actualiza cada 20 s junto con la liberación automática del working set.
$script:MemoryLabel = New-UILabel -Text "RAM app: midiendo..." -Size 8 -Color ([System.Drawing.Color]::FromArgb(148, 163, 184))
$script:MemoryLabel.AutoSize = $false
$script:MemoryLabel.Dock = 'Right'
$script:MemoryLabel.Width = 300
$script:MemoryLabel.Padding = New-Object System.Windows.Forms.Padding(0, 0, 14, 0)
$script:MemoryLabel.TextAlign = 'MiddleRight'
$footerPanel.Controls.Add($script:MemoryLabel)

# ============================================================================
# Eventos de la UI
# ============================================================================
$script:ListNetworks.Add_DrawItem({
    param($sender, $e)
    if ($e.Index -lt 0) { return }
    $item = $sender.Items[$e.Index]
    $selected = (($e.State -band [System.Windows.Forms.DrawItemState]::Selected) -ne 0)
    $background = if ($selected) { [System.Drawing.Color]::FromArgb(8, 47, 73) } else { [System.Drawing.Color]::FromArgb(10, 14, 23) }
    $brushBackground = New-Object System.Drawing.SolidBrush($background)
    $e.Graphics.FillRectangle($brushBackground, $e.Bounds)
    $brushBackground.Dispose()

    $ssidFont = New-Object System.Drawing.Font("Segoe UI", 10, [System.Drawing.FontStyle]::Bold)
    $textBrush = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(243, 244, 246))
    $ssidText = [string]$item.SSID
    if ($ssidText.Length -gt 42) { $ssidText = $ssidText.Substring(0, 39) + "..." }
    $e.Graphics.DrawString($ssidText, $ssidFont, $textBrush, ($e.Bounds.X + 12), ($e.Bounds.Y + 5))
    $ssidFont.Dispose()
    $textBrush.Dispose()

    $signal = [int]$item.Signal
    $barWidth = [math]::Max(60, [int]($e.Bounds.Width * 0.22))
    $barX = $e.Bounds.Right - $barWidth - 62
    $barY = $e.Bounds.Y + 9
    $trackBrush = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(30, 41, 59))
    $e.Graphics.FillRectangle($trackBrush, $barX, $barY, $barWidth, 12)
    $trackBrush.Dispose()
    $signalColor = if ($signal -ge 70) { [System.Drawing.Color]::FromArgb(16, 185, 129) } elseif ($signal -ge 40) { [System.Drawing.Color]::FromArgb(245, 158, 11) } else { [System.Drawing.Color]::FromArgb(239, 68, 68) }
    $fillWidth = [int](($barWidth * $signal) / 100)
    if ($fillWidth -gt 0) {
        $fillBrush = New-Object System.Drawing.SolidBrush($signalColor)
        $e.Graphics.FillRectangle($fillBrush, $barX, $barY, $fillWidth, 12)
        $fillBrush.Dispose()
    }
    $percentFont = New-Object System.Drawing.Font("Consolas", 9.5, [System.Drawing.FontStyle]::Bold)
    $percentText = "$signal%"
    $percentWidth = [int]$e.Graphics.MeasureString($percentText, $percentFont).Width
    $percentX = $barX + $barWidth + 8
    $percentBackground = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(10, 14, 23))
    $e.Graphics.FillRectangle($percentBackground, [float]($percentX - 4), [float]($e.Bounds.Y + 3), [float]($percentWidth + 8), [float]22)
    $percentBackground.Dispose()
    $percentBrush = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::White)
    $e.Graphics.DrawString($percentText, $percentFont, $percentBrush, $percentX, ($e.Bounds.Y + 5))
    $percentFont.Dispose()
    $percentBrush.Dispose()
})

$script:BtnRefresh.Add_Click({ Refresh-NetworkList })
$script:BtnAddNetwork.Add_Click({
    $selected = $script:ListNetworks.SelectedItem
    if ($null -eq $selected) {
        Write-Log "Selecciona primero una red Wi-Fi." "WARN"
        return
    }
    Request-WiFiConnection -SSID ([string]$selected.SSID) -Auth ([string]$selected.Auth) -Signal ([int]$selected.Signal) -FromRoam $false
})
$script:ChkAutoRoam.Add_CheckedChanged({
    if (-not $script:UiReady -or -not $script:Monitoring -or $script:CredentialDialogOpen) { return }
    if (-not [string]::IsNullOrWhiteSpace($script:TargetSSID) -and -not [string]::IsNullOrWhiteSpace($script:TargetProfile)) {
        Stop-Monitoring
        Start-Monitoring
    }
})
$script:BtnConnect.Add_Click({
    if (-not (Test-CanStartAction)) { return }
    $selected = $script:ListNetworks.SelectedItem
    if ($null -eq $selected) {
        Write-Log "Selecciona primero una red Wi-Fi." "WARN"
        return
    }
    if ($script:Monitoring) { Stop-Monitoring }
    $script:TargetSSID = [string]$selected.SSID
    $script:TargetProfile = $null
    $payload = @{ SSID = $script:TargetSSID; AdapterName = $script:AdapterName }
    if (Start-BackgroundTask -Name 'Connect' -Mode 'Connect' -Payload $payload) {
        Write-Log "Conectando a '$($script:TargetSSID)' en segundo plano..." "CYAN"
        Update-StatusUI -MainText "$($script:IcoDot) CONECTANDO A: $($script:TargetSSID)" -MainColor ([System.Drawing.Color]::FromArgb(245, 158, 11)) -SubText "El perfil se bloqueará al completar la conexión"
    }
    Update-ControlState
})
$script:BtnOptimize.Add_Click({
    if (-not (Test-CanStartAction)) { return }
    if ($script:Monitoring) { Stop-Monitoring }
    $payload = @{ AdapterName = $script:AdapterName }
    if (Start-BackgroundTask -Name 'Optimize' -Mode 'Optimize' -Payload $payload) {
        Write-Log "Aplicando optimización equilibrada y creando copia de seguridad..." "CYAN"
        Update-StatusUI -MainText "$($script:IcoGear) OPTIMIZANDO EN SEGUNDO PLANO" -MainColor ([System.Drawing.Color]::FromArgb(245, 158, 11)) -SubText "No cierres el script; la UI seguirá respondiendo"
    }
    Update-ControlState
})
$script:BtnRestore.Add_Click({
    if (-not (Test-CanStartAction)) { return }
    $answer = [System.Windows.Forms.MessageBox]::Show("¿Restaurar la última copia de seguridad de optimización?", "Restaurar cambios", [System.Windows.Forms.MessageBoxButtons]::YesNo, [System.Windows.Forms.MessageBoxIcon]::Question)
    if ($answer -ne [System.Windows.Forms.DialogResult]::Yes) { return }
    if ($script:Monitoring) { Stop-Monitoring }
    if (Start-BackgroundTask -Name 'Restore' -Mode 'Restore' -Payload @{}) {
        Write-Log "Restaurando la última copia de seguridad..." "CYAN"
    }
    Update-ControlState
})
$script:BtnDeep.Add_Click({
    if (-not (Test-CanStartAction)) { return }
    $answer = [System.Windows.Forms.MessageBox]::Show("Esto restablece Winsock, TCP/IP, DNS y ARP. Se recomienda reiniciar Windows. ¿Continuar?", "Reparación profunda", [System.Windows.Forms.MessageBoxButtons]::YesNo, [System.Windows.Forms.MessageBoxIcon]::Warning)
    if ($answer -ne [System.Windows.Forms.DialogResult]::Yes) { return }
    if ($script:Monitoring) { Stop-Monitoring }
    if (Start-BackgroundTask -Name 'DeepRepair' -Mode 'DeepRepair' -Payload @{}) {
        Write-Log "Ejecutando reparación profunda en segundo plano..." "WARN"
    }
    Update-ControlState
})
$script:BtnStart.Add_Click({ Start-Monitoring })
$script:BtnStop.Add_Click({ Stop-Monitoring })
$script:BtnDisconnect.Add_Click({
    if (-not (Test-CanStartAction)) { return }
    if ($script:Monitoring) { Stop-Monitoring }
    $payload = @{ TargetProfile = $script:TargetProfile; AdapterName = $script:AdapterName }
    if (Start-BackgroundTask -Name 'Disconnect' -Mode 'Disconnect' -Payload $payload) {
        Write-Log "Desconectando y liberando el perfil..." "WARN"
    }
    Update-ControlState
})
$script:BtnSpeed.Add_Click({
    if ($script:BackgroundJobs.ContainsKey('Speed')) {
        $job = $script:BackgroundJobs['Speed']
        if ($null -ne $job -and $job.State -eq 'Running') { return }
    }
    if (-not (Test-CanStartAction)) { return }
    $script:SpeedTestText = "Prueba: descargando 4 MiB..."
    $script:InternetText = "Internet ↓: midiendo..."
    $script:InternetSampleValid = $false
    Update-SpeedUI
    Update-GraphSummary
    if (Start-BackgroundTask -Name 'Speed' -Mode 'Speed' -Payload @{}) {
        Write-Log "Medición automática con Cloudflare iniciada en segundo plano." "CYAN"
    }
    Update-ControlState
})
$script:BtnSpeedCancel.Add_Click({
    if ($script:BackgroundJobs.ContainsKey('Speed')) {
        $job = $script:BackgroundJobs['Speed']
        if ($null -ne $job -and $job.State -eq 'Running') {
            try { Stop-Job -Job $job -ErrorAction SilentlyContinue } catch { }
            try { Remove-Job -Job $job -Force -ErrorAction SilentlyContinue } catch { }
            $script:BackgroundJobs.Remove('Speed')
            $script:SpeedTestText = "Prueba: cancelada"
            $script:InternetText = "Internet ↓: medición cancelada"
            $script:InternetSampleValid = $false
            Write-Log "Medición de velocidad cancelada." "WARN"
            Update-SpeedUI
            Update-GraphSummary
        }
    }
    Update-ControlState
})
$script:BtnInternet.Add_Click({
    if ($script:InternetMonitoring -or $script:BackgroundJobs.ContainsKey('InternetMonitor')) {
        Stop-InternetMonitor
    }
    else { Start-InternetMonitor }
})
$script:BtnDiag.Add_Click({
    if (-not (Test-CanStartAction)) { return }
    $payload = @{ AdapterName = $script:AdapterName }
    if (Start-BackgroundTask -Name 'Diagnostic' -Mode 'Diagnostic' -Payload $payload) {
        Write-Log "Generando diagnóstico completo en segundo plano..." "CYAN"
    }
    Update-ControlState
})
$btnSaveLog.Add_Click({
    $dialog = New-Object System.Windows.Forms.SaveFileDialog
    try {
        $dialog.Title = "Guardar registro de Wi-Fi / VPN"
        $dialog.Filter = "Archivos de texto (*.txt)|*.txt|Todos los archivos (*.*)|*.*"
        $dialog.FileName = "WiFi-VPN_Log_$(Get-Date -Format 'yyyyMMdd_HHmmss').txt"
        if ($dialog.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) {
            $osName = if ($null -ne $script:OSInfo) { $script:OSInfo.Name } else { [Environment]::OSVersion.VersionString }
            $build = if ($null -ne $script:OSInfo) { $script:OSInfo.Build } else { [string][Environment]::OSVersion.Version }
            $header = @(
                "================================================================"
                " REPORTE WI-FI LOCK & VPN SHIELD v4.0"
                " Fecha: $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')"
                " Equipo: $env:COMPUTERNAME | Usuario: $env:USERNAME"
                " SO: $osName (Build $build)"
                " Adaptador: $($script:AdapterDescription)"
                " SSID Objetivo: $script:TargetSSID"
                "================================================================"
                ""
            ) -join "`r`n"
            $utf8Bom = New-Object System.Text.UTF8Encoding($true)
            [System.IO.File]::WriteAllText($dialog.FileName, $header + ($script:LogHistory -join "`r`n"), $utf8Bom)
            Write-Log "Registro guardado en: $($dialog.FileName)" "SUCCESS"
        }
    }
    catch { Write-Log "Error al guardar el archivo: $($_.Exception.Message)" "ERROR" }
    finally { $dialog.Dispose() }
})
$btnCopyLog.Add_Click({
    try {
        if ($script:LogHistory.Count -gt 0) {
            [System.Windows.Forms.Clipboard]::SetText($script:LogHistory -join "`r`n")
            Write-Log "Registro copiado al portapapeles." "SUCCESS"
        }
    }
    catch { Write-Log "No se pudo copiar al portapapeles: $($_.Exception.Message)" "WARN" }
})
$btnMemory.Add_Click({ Show-MemoryReport -Trim })
$btnClearLog.Add_Click({
    $script:LogBox.Clear()
    $script:LogHistory.Clear()
    Write-Log "Registro limpiado." "INFO"
})
$btnFast.Add_Click({
    try {
        # Fast.com no publica un endpoint estable para PowerShell; se abre su
        # prueba oficial en el navegador. "Medir Internet" usa Cloudflare/OVH/Cachefly.
        $null = Start-Process -FilePath 'https://fast.com/es/#'
        Write-Log "Fast.com abierto en el navegador para realizar la prueba." "INFO"
    }
    catch { Write-Log "No se pudo abrir Fast.com: $($_.Exception.Message)" "ERROR" }
})
$btnCloudflare.Add_Click({
    try {
        $null = Start-Process -FilePath 'https://speed.cloudflare.com/'
        Write-Log "Cloudflare abierto en el navegador como alternativa de prueba." "INFO"
    }
    catch { Write-Log "No se pudo abrir Cloudflare: $($_.Exception.Message)" "ERROR" }
})
$script:ListNetworks.Add_SelectedIndexChanged({
    if ($script:Monitoring) { return }
    $selected = $script:ListNetworks.SelectedItem
    if ($null -ne $selected) {
        $script:SubStatusLabel.Text = "Red seleccionada: '$($selected.SSID)' ($($selected.Signal)%) - Pulsa 'Conectar y Bloquear'"
    }
})
$form.Add_FormClosing({
    $script:FormClosing = $true
    if ($null -ne $script:UiTimer) { $script:UiTimer.Stop(); $script:UiTimer.Dispose() }
    if ($null -ne $script:MemoryTimer) { $script:MemoryTimer.Stop(); $script:MemoryTimer.Dispose() }
    # Los recursos GDI+ del gráfico viven toda la sesión: se liberan al cerrar.
    Clear-GraphResources
    foreach ($job in @($script:BackgroundJobs.Values)) {
        try {
            if ($null -ne $job -and $job.State -eq 'Running') { Stop-Job -Job $job -ErrorAction SilentlyContinue }
        } catch { }
        try { Remove-Job -Job $job -Force -ErrorAction SilentlyContinue } catch { }
    }
    $script:BackgroundJobs.Clear()
})
$form.Add_Shown({
    Write-Log "=== WI-FI LOCK & VPN SHIELD v4.0 INICIADO ===" "CYAN"
    Write-Log "Los escaneos y cambios se ejecutan en segundo plano; no uses Application.DoEvents." "INFO"
    Write-Log "Script cargado: $($script:ScriptPath)" "INFO"
    Start-AutoWorkflow
})

$script:UiTimer = New-Object System.Windows.Forms.Timer
# 1 s es suficiente para resultados de tareas y gráfico (las muestras llegan cada
# 3 s) y reduce a la mitad el trabajo del hilo de la interfaz.
$script:UiTimer.Interval = 1000
$script:UiTimer.Add_Tick({ Check-BackgroundJobs })
$script:UiTimer.Start()

$script:MemoryTimer = New-Object System.Windows.Forms.Timer
$script:MemoryTimer.Interval = 20000
$script:MemoryTimer.Add_Tick({
    try {
        Update-MemoryLabel
        if ($script:MemoryAutoTrimEnabled) { $null = Invoke-MemoryMaintenance }
    }
    catch { }
})
$script:MemoryTimer.Start()
Update-MemoryLabel
$script:UiReady = $true
Update-ControlState
[System.Windows.Forms.Application]::Run($form)
