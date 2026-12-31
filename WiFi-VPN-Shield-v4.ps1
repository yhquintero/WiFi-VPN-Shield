<#
.SYNOPSIS
    Wi-Fi Lock & VPN Shield v4.0 para Windows 11 / MediaTek MT7921.
.DESCRIPTION
    Versión depurada de v3. Ejecuta escaneos, conexiones, optimizaciones, diagnóstico y
    mediciones en trabajos de segundo plano para no congelar Windows Forms.

    La optimización equilibrada incluye: perfil prioritario, 5 GHz preferido, canal de
    5 GHz de 80 MHz, potencia de transmisión máxima, No SMPS, ahorro de energía desactivado,
    plan de energía de máximo rendimiento, TCP/QoS y KeepAlive para VPN. Crea una copia de
    seguridad en %LOCALAPPDATA%\WiFi-VPN-Shield antes de modificar valores y permite restaurarla.

    La medición manual descarga aproximadamente 4 MiB y calcula Mbps. El monitor Internet
    en vivo repite muestras de descarga cada 10 segundos y se muestra por separado del Wi-Fi.
    Ambas son estimaciones de extremo a extremo, no garantías del plan contratado.
    El botón Fast.com abre la prueba oficial en el navegador; la medición automática usa Cloudflare.
.EXAMPLE
    powershell.exe -ExecutionPolicy Bypass -File .\WiFi-VPN-Shield-v4.ps1
#>

param(
    [string]$Mode = "UI",
    [string]$Payload = "{}"
)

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
    if ($Mode -eq "UI") {
        Add-Type -AssemblyName System.Windows.Forms
        [System.Windows.Forms.MessageBox]::Show("Este script debe ejecutarse como Administrador.", "Permisos insuficientes", [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Error)
    }
    else {
        Write-Error "Se requieren permisos de Administrador."
    }
    exit 1
}

# ============================================================================
# Funciones compartidas. En modo UI no se ejecutan comandos pesados; en modo worker
# se usan dentro de un proceso Start-Job independiente.
# ============================================================================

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

function Flush-WorkerEvents {
    $events = $script:WorkerEventQueue.ToArray()
    $script:WorkerEventQueue.Clear()
    foreach ($event in $events) { $event }
}

function Write-WorkerResult {
    param([string]$Action, [bool]$Success, [string]$Message, [object]$Data = $null)
    [pscustomobject]@{
        Kind = "Result"; Action = $Action; Success = $Success; Message = $Message; Data = $Data
    }
}

function Get-PayloadValue {
    param([object]$Payload, [string]$Name)
    if ($null -eq $Payload) { return $null }
    if ($Payload -is [System.Collections.IDictionary]) {
        if ($Payload.Contains($Name)) { return $Payload[$Name] }
        return $null
    }
    $property = $Payload.PSObject.Properties[$Name]
    if ($null -ne $property) { return $property.Value }
    return $null
}

function Repair-NetshText {
    param([string]$Text)

    # Windows 11 24H2 puede emitir UTF-8 mientras PowerShell 5.1 usa OEM.
    # Si la captura ya contiene ese mojibake, recuperamos los bytes originales.
    if ([string]::IsNullOrEmpty($Text) -or $Text -notmatch '[├│┬┴┼─]') { return $Text }
    $utf8 = [System.Text.UTF8Encoding]::new($false, $true)
    foreach ($codePage in @(850, 437)) {
        try {
            $legacy = [System.Text.Encoding]::GetEncoding($codePage)
            $bytes = $legacy.GetBytes($Text)
            $repaired = $utf8.GetString($bytes)
            if ($repaired -notmatch '[├│┬┴┼─]') { return $repaired }
        }
        catch { }
    }
    return $Text
}

function Get-WiFiAdapter {
    $adapters = @(Get-NetAdapter -Physical -ErrorAction SilentlyContinue | Where-Object {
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

function Get-CurrentWiFiInfo {
    param([string]$AdapterName)

    if ([string]::IsNullOrWhiteSpace($AdapterName)) {
        $adapter = Get-WiFiAdapter
        if ($null -ne $adapter) { $AdapterName = [string]$adapter.Name }
    }

    $info = [pscustomobject]@{
        Adapter = $AdapterName; State = $null; SSID = $null; BSSID = $null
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

    $wifiAdapter = $null
    try { $wifiAdapter = Get-NetAdapter -Name $AdapterName -ErrorAction SilentlyContinue } catch { }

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

    $raw = & netsh wlan show profiles 2>&1 | Out-String
    $exitCode = $LASTEXITCODE
    $raw = Repair-NetshText -Text $raw
    if ($exitCode -ne 0) { throw "netsh wlan show profiles falló ($exitCode): $raw" }

    $profiles = New-Object System.Collections.Generic.List[string]
    foreach ($line in ($raw -split "`r?`n")) {
        # Windows en español suele imprimir "Perfil de usuario : nombre"; en
        # inglés puede imprimir "All User Profile : nombre" o "User Profile : nombre".
        # Se valida la etiqueta completa para no confundirla con otras líneas.
        $parts = @($line -split ':', 2)
        if ($parts.Count -ne 2) { continue }
        $label = $parts[0].Trim()
        if ($label -notmatch '(?i)(?:^|\s)(?:perfil|profile)(?:\s+de\s+usuario)?$') { continue }
        $profile = $parts[1].Trim()
        if ($profile -ne "" -and -not $profiles.Contains($profile)) { [void]$profiles.Add($profile) }
    }

    if ($profiles.Count -eq 0) {
        Write-WorkerLog "No se reconoció ningún perfil en la salida de 'netsh wlan show profiles'." "WARN"
    }
    foreach ($profile in $profiles) {
        if ($profile -eq $SSID) { return $profile }
    }

    # Si el SSID coincide con el nombre del perfil, esta consulta directa también
    # funciona cuando netsh cambia el formato de la lista de perfiles.
    $directProfile = & netsh wlan show profile name="$SSID" 2>&1 | Out-String
    if ($LASTEXITCODE -eq 0) {
        foreach ($line in ($directProfile -split "`r?`n")) {
            if ($line -match '^\s*SSID\s*:\s*(.+)$') {
                if ($matches[1].Trim() -ceq $SSID) { return $SSID }
                break
            }
        }
    }

    # Un perfil puede tener otro nombre que el SSID. En ese caso se inspecciona en worker.
    foreach ($profile in $profiles) {
        $profileRaw = & netsh wlan show profile name="$profile" 2>&1 | Out-String
        $profileExitCode = $LASTEXITCODE
        $profileRaw = Repair-NetshText -Text $profileRaw
        if ($profileExitCode -ne 0) { continue }
        foreach ($line in ($profileRaw -split "`r?`n")) {
            if ($line -match '^\s*SSID\s*:\s*(.+)$') {
                if ($matches[1].Trim() -ceq $SSID) { return $profile }
                break
            }
        }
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
    param([string]$SSID, [string]$AdapterName, [string]$ProfileName = "")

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
    # Si ya hay una conexión válida al SSID seleccionado, no es necesario
    # desconectarla ni solicitar nuevamente las credenciales a Windows.
    if ($null -ne $beforeConnect -and $beforeConnect.Connected -and $beforeConnect.SSID -ceq $SSID -and $beforeConnect.LinkHealthy) {
        $lockApplied = $false
        if ($profileFound) { $lockApplied = Set-ProfileLock -ProfileName $ProfileName -AdapterName $AdapterName }
        else { Write-WorkerLog "Ya conectado a '$SSID', pero no se encontró un perfil para configurarlo." "WARN" }
        $message = if ($lockApplied) { "Ya conectado y bloqueo aplicado." } else { "Ya conectado; revisa los parámetros de bloqueo o el perfil." }
        $logLevel = if ($lockApplied) { "SUCCESS" } else { "WARN" }
        Write-WorkerLog $message $logLevel
        return [pscustomobject]@{ Success = $true; ProfileName = $ProfileName; LockApplied = $lockApplied; Current = $beforeConnect; Message = $message }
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

    if ($null -ne $beforeConnect -and $beforeConnect.Connected -and $beforeConnect.SSID -cne $SSID) {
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
            Write-WorkerLog "Conectado a '$SSID' con IP $($current.IPv4) y gateway $($current.Gateway). $message" $logLevel
            return [pscustomobject]@{ Success = $true; ProfileName = $ProfileName; LockApplied = $lockApplied; Current = $current; Message = $message }
        }
        Start-Sleep -Milliseconds 500
    }

    $message = "Tiempo de conexión agotado."
    if ($null -ne $current -and -not [string]::IsNullOrWhiteSpace($current.Error)) { $message += " $($current.Error)" }
    Write-WorkerLog "No se completó la conexión a '$SSID' en 20 segundos. $message" "ERROR"
    return [pscustomobject]@{ Success = $false; ProfileName = $ProfileName; LockApplied = $lockApplied; Current = $current; Message = $message }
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

function Get-LinkStatistics {
    param([string]$AdapterName)
    $adapter = Get-NetAdapter -Name $AdapterName -ErrorAction SilentlyContinue
    $stats = Get-NetAdapterStatistics -Name $AdapterName -ErrorAction SilentlyContinue
    $linkMbps = 0.0
    if ($null -ne $adapter) {
        $match = [regex]::Match([string]$adapter.LinkSpeed, '(\d+(?:[.,]\d+)?)')
        if ($match.Success) {
            $linkText = $match.Groups[1].Value.Replace(',', '.')
            $linkMbps = [double]::Parse($linkText, [Globalization.CultureInfo]::InvariantCulture)
        }
    }
    $received = [long]0
    $sent = [long]0
    if ($null -ne $stats) {
        $received = [long]$stats.ReceivedBytes
        $sent = [long]$stats.SentBytes
    }
    return [pscustomobject]@{
        LinkMbps = $linkMbps; RxBytes = $received; TxBytes = $sent; Timestamp = [DateTime]::UtcNow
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
        [void]$outputs.Add("$($command.File) $($command.Args): código $code $($output -join ' ')")
        if ($code -ne 0) { $success = $false }
    }
    $level = if ($success) { 'INFO' } else { 'WARN' }
    foreach ($line in $outputs) { Write-WorkerLog -Message $line -Level $level }
    Write-WorkerLog "Reparación ejecutada. Reinicia Windows para completar Winsock/TCP/IP." "WARN"
    return [pscustomobject]@{ Success = $success; Message = "Reparación de red ejecutada; reinicia el equipo." }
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
    Write-WorkerLog "WLAN: Connected=$($current.Connected) | Healthy=$($current.LinkHealthy) | SSID='$($current.SSID)' | Señal=$($current.Signal)% | RSSI=$($current.Rssi) | Canal=$($current.Channel)" "INFO"
    Write-WorkerLog "IP: $($current.IPv4) | Gateway: $($current.Gateway) | BSSID: $($current.BSSID)" "INFO"

    $vpnAdapters = @(Get-VPNAdapters)
    if ($vpnAdapters.Count -eq 0) { Write-WorkerLog "No hay adaptadores VPN reconocidos." "INFO" }
    foreach ($vpn in $vpnAdapters) { Write-WorkerLog "VPN: $($vpn.Name) | $($vpn.InterfaceDescription) | $($vpn.Status)" "INFO" }

    if (-not [string]::IsNullOrWhiteSpace($current.IpError)) { Write-WorkerLog $current.IpError "WARN" }
    $raw = & netsh wlan show interfaces 2>&1 | Out-String
    $raw = Repair-NetshText -Text $raw
    foreach ($line in ($raw -split "`r?`n")) { Write-WorkerLog "  $line" "INFO" }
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
        $Urls = @(
            "https://speed.cloudflare.com/__down?bytes=$Bytes",
            'https://cachefly.cachefly.net/10mb.test'
        )
    }

    Add-Type -AssemblyName System.Net.Http
    [System.Net.ServicePointManager]::SecurityProtocol = [System.Net.SecurityProtocolType]::Tls12
    $client = $null
    $lastError = ""
    try {
        $handler = New-Object System.Net.Http.HttpClientHandler
        $client = [System.Net.Http.HttpClient]::new($handler)
        $client.Timeout = [TimeSpan]::FromSeconds($TimeoutSeconds)
        $client.MaxResponseContentBufferSize = $MaxBytes
        foreach ($url in $Urls) {
            $response = $null
            try {
                # Cloudflare puede responder 403 a clientes sin cabeceras de
                # navegador. Se usan valores estándar, sin ocultar errores HTTP.
                $client.DefaultRequestHeaders.Referrer = $null
                [void]$client.DefaultRequestHeaders.UserAgent.Clear()
                [void]$client.DefaultRequestHeaders.UserAgent.ParseAdd('Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 Chrome/131.0.0.0 Safari/537.36')
                if ($url -like 'https://speed.cloudflare.com/*') {
                    $client.DefaultRequestHeaders.Referrer = [System.Uri]'https://speed.cloudflare.com/'
                }
                $watch = [System.Diagnostics.Stopwatch]::StartNew()
                $response = $client.GetAsync($url, [System.Net.Http.HttpCompletionOption]::ResponseHeadersRead).GetAwaiter().GetResult()
                if (-not $response.IsSuccessStatusCode) {
                    $lastError = "$url -> $($response.StatusCode)"
                    continue
                }
                if ($null -eq $response.Content) { throw "La respuesta HTTP no contiene cuerpo." }
                $expectedBytes = $response.Content.Headers.ContentLength
                if ($null -ne $expectedBytes -and $expectedBytes.HasValue -and $expectedBytes.Value -lt $MinimumBytes) {
                    throw "Respuesta demasiado pequeña (${expectedBytes.Value} bytes); no es una medición válida."
                }
                $contentType = if ($null -ne $response.Content.Headers.ContentType) { [string]$response.Content.Headers.ContentType } else { "" }
                if ($contentType -match 'text/html|application/json') {
                    throw "La respuesta HTTP no es un archivo de prueba ($contentType)."
                }

                # Bufferizar el cuerpo evita lecturas vacías con streams en PowerShell 5.1.
                $body = $response.Content.ReadAsByteArrayAsync().GetAwaiter().GetResult()
                $watch.Stop()
                $total = [long]($body.Length)
                $elapsedSeconds = [double]($watch.Elapsed.TotalSeconds)
                if ($null -ne $expectedBytes -and $expectedBytes.HasValue -and $expectedBytes.Value -gt 0 -and $total -ne $expectedBytes.Value) {
                    throw "Descarga incompleta: se recibieron $total de $($expectedBytes.Value) bytes."
                }
                if ($total -lt $MinimumBytes) {
                    throw "Respuesta demasiado pequeña ($total bytes); no es una medición válida."
                }
                if ($elapsedSeconds -le 0) { throw "Tiempo de medición no válido." }

                $mbps = ([double]$total * 8.0 / $elapsedSeconds) / 1000000.0
                $megabytes = ([double]$total / 1048576.0) / $elapsedSeconds
                $roundedMbps = [math]::Round($mbps, 2)
                if ($roundedMbps -le 0) { throw "Velocidad calculada no válida ($roundedMbps Mbps)." }
                if (-not $Quiet) {
                    Write-WorkerLog "Descarga '$url': $total bytes en $([math]::Round($elapsedSeconds, 3)) s = $roundedMbps Mbps." "INFO"
                }
                return [pscustomobject]@{
                    Success = $true; Url = $url; Bytes = $total; Seconds = $elapsedSeconds
                    Mbps = $roundedMbps; MegabytesPerSecond = [math]::Round($megabytes, 2)
                    Message = "Medición completada: $roundedMbps Mbps ($total bytes)."
                }
            }
            catch {
                $lastError = "$url -> $($_.Exception.Message)"
            }
            finally {
                if ($null -ne $response) { $response.Dispose() }
            }
        }
        return [pscustomobject]@{ Success = $false; Message = "No se pudo completar la medición. $lastError" }
    }
    finally {
        if ($null -ne $client) { $client.Dispose() }
    }
}

function Start-InternetMonitorWorker {
    param([int]$IntervalSeconds = 10)

    if ($IntervalSeconds -lt 5) { $IntervalSeconds = 5 }
    $sampleBytes = 1048576
    $sampleUrl = "https://speed.cloudflare.com/__down?bytes=$sampleBytes"
    $lastErrorLog = [DateTime]::MinValue
    Write-WorkerLog "Monitor de Internet iniciado: descarga estimada cada $IntervalSeconds segundos." "CYAN"

    while ($true) {
        $sample = $null
        try {
            $sample = Invoke-SpeedTest -Bytes $sampleBytes -TimeoutSeconds 20 -MinimumBytes 262144 -MaxBytes 2097152 -Urls @($sampleUrl) -Quiet
        }
        catch {
            $sample = [pscustomobject]@{ Success = $false; Message = $_.Exception.Message }
        }

        if ($null -ne $sample -and $sample.Success) {
            Queue-WorkerEvent -Event ([pscustomobject]@{
                Kind = "Internet"; Action = "InternetMonitor"; Success = $true
                Mbps = [double]($sample.Mbps); Bytes = [long]($sample.Bytes); Seconds = [double]($sample.Seconds)
                Url = [string]$sample.Url; Log = $false; Level = "INFO"; Message = [string]$sample.Message
            })
        }
        else {
            $message = if ($null -ne $sample) { [string]$sample.Message } else { "No se pudo iniciar la medición." }
            $logError = ((Get-Date) - $lastErrorLog).TotalSeconds -ge 60
            if ($logError) { $lastErrorLog = Get-Date }
            Queue-WorkerEvent -Event ([pscustomobject]@{
                Kind = "Internet"; Action = "InternetMonitor"; Success = $false
                Mbps = 0.0; Bytes = 0; Seconds = 0.0; Url = $sampleUrl
                Log = $logError; Level = "WARN"; Message = $message
            })
        }
        Flush-WorkerEvents
        Start-Sleep -Seconds $IntervalSeconds
    }
}

function Start-MonitorWorker {
    param([string]$SSID, [string]$ProfileName, [string]$AdapterName, [bool]$AutoVPN)

    if ([string]::IsNullOrWhiteSpace($AdapterName)) {
        $adapter = Get-WiFiAdapter
        if ($null -ne $adapter) { $AdapterName = [string]$adapter.Name }
    }
    if ([string]::IsNullOrWhiteSpace($AdapterName)) { throw "No se detectó un adaptador Wi-Fi físico." }
    if ([string]::IsNullOrWhiteSpace($ProfileName)) { $ProfileName = Find-WiFiProfile -SSID $SSID }
    if ([string]::IsNullOrWhiteSpace($ProfileName)) { throw "No se encontró el perfil de '$SSID'." }

    $previousStats = $null
    $failures = 0
    $reconnectAttempts = 0
    $nextReconnect = [DateTime]::MinValue
    $nextRestart = [DateTime]::MinValue
    $lastVpnUp = $false
    $lastVpnDescription = ""
    $lastVpnRecovery = [DateTime]::MinValue
    $lastState = "Starting"
    $lastErrorLog = [DateTime]::MinValue
    Write-WorkerLog "Vigilancia iniciada para '$SSID'. Se revisará el enlace cada 3 segundos sin bloquear la UI." "CYAN"

    while ($true) {
        try {
            $current = Get-CurrentWiFiInfo -AdapterName $AdapterName
            $stats = $null
            try { $stats = Get-LinkStatistics -AdapterName $AdapterName } catch { }
            $rxMbps = 0.0
            $txMbps = 0.0
            $linkMbps = 0.0
            if ($null -ne $stats) {
                $linkMbps = [double]($stats.LinkMbps)
                if ($null -ne $previousStats) {
                    $elapsed = ($stats.Timestamp - $previousStats.Timestamp).TotalSeconds
                    if ($elapsed -gt 0) {
                        $rxBytesDelta = ([double]$stats.RxBytes) - ([double]$previousStats.RxBytes)
                        $txBytesDelta = ([double]$stats.TxBytes) - ([double]$previousStats.TxBytes)
                        $rxMbps = [math]::Max(0.0, ($rxBytesDelta * 8.0 / ([double]$elapsed)) / 1000000.0)
                        $txMbps = [math]::Max(0.0, ($txBytesDelta * 8.0 / ([double]$elapsed)) / 1000000.0)
                    }
                }
                $previousStats = $stats
            }

            $vpn = Get-ActiveVPNInterface
            $vpnUp = $null -ne $vpn
            $vpnText = if ($vpnUp) { "ACTIVA ($($vpn.Name))" } else { "Inactiva" }
            $wifiOk = ($current.Connected -and $current.SSID -ceq $SSID -and $current.LinkHealthy)
            $state = if ($wifiOk) { "Connected" } else { "Warning" }
            $eventLog = $false
            $eventLevel = "INFO"
            $eventMessage = ""

            if (-not $wifiOk) {
                $failures++
                if ($failures -eq 1) {
                    $eventLog = $true; $eventLevel = "WARN"
                    $eventMessage = "Wi-Fi no saludable (SSID='$($current.SSID)', IP='$($current.IPv4)', GW='$($current.Gateway)')."
                }
                if ($failures -ge 2 -and (Get-Date) -ge $nextReconnect) {
                    $state = "Connecting"
                    $eventLog = $true; $eventLevel = "CYAN"; $eventMessage = "Reintentando conexión dirigida a '$SSID'."
                    Queue-WorkerEvent -Event ([pscustomobject]@{
                        Kind = "Monitor"; Action = "Monitor"; State = $state; SSID = [string]$current.SSID
                        Signal = $current.Signal; IPv4 = [string]$current.IPv4; Gateway = [string]$current.Gateway
                        Vpn = $vpnText; LinkMbps = $linkMbps; RxMbps = [math]::Round($rxMbps, 2); TxMbps = [math]::Round($txMbps, 2)
                        Log = $eventLog; Level = $eventLevel; Message = $eventMessage
                    })
                    Flush-WorkerEvents
                    $eventLog = $false
                    $result = Connect-ToTarget -SSID $SSID -ProfileName $ProfileName -AdapterName $AdapterName
                    Flush-WorkerEvents
                    if ($result.Success) {
                        if ($null -ne $result.Current) { $current = $result.Current }
                        $failures = 0; $reconnectAttempts = 0; $nextReconnect = [DateTime]::MinValue
                        $state = "Connected"; $eventLog = $true; $eventLevel = "SUCCESS"; $eventMessage = "Conexión Wi-Fi restablecida."
                    }
                    else {
                        $reconnectAttempts++
                        $nextReconnect = (Get-Date).AddSeconds(10)
                        if ($reconnectAttempts -ge 3 -and (Get-Date) -ge $nextRestart) {
                            $state = "Restarting"; $eventLog = $true; $eventLevel = "WARN"; $eventMessage = "Reintentando reiniciar el adaptador Wi-Fi."
                            Queue-WorkerEvent -Event ([pscustomobject]@{
                                Kind = "Monitor"; Action = "Monitor"; State = $state; SSID = [string]$current.SSID
                                Signal = $current.Signal; IPv4 = [string]$current.IPv4; Gateway = [string]$current.Gateway
                                Vpn = $vpnText; LinkMbps = $linkMbps; RxMbps = [math]::Round($rxMbps, 2); TxMbps = [math]::Round($txMbps, 2)
                                Log = $true; Level = "WARN"; Message = $eventMessage
                            })
                            Flush-WorkerEvents
                            $eventLog = $false
                            try {
                                Restart-NetAdapter -Name $AdapterName -Confirm:$false -ErrorAction Stop | Out-Null
                                Write-WorkerLog "Adaptador '$AdapterName' reiniciado." "SUCCESS"
                            }
                            catch { Write-WorkerLog "No se pudo reiniciar el adaptador: $($_.Exception.Message)" "ERROR" }
                            Flush-WorkerEvents
                            $nextRestart = (Get-Date).AddSeconds(60)
                            $reconnectAttempts = 0
                        }
                    }
                }
            }
            else {
                if ($failures -gt 0 -or $lastState -ne "Connected") {
                    $eventLog = $true; $eventLevel = "SUCCESS"; $eventMessage = "Enlace Wi-Fi saludable con '$SSID'."
                }
                $failures = 0; $reconnectAttempts = 0
                $state = "Connected"
            }

            if ($lastVpnUp -and -not $vpnUp -and $AutoVPN -and $lastVpnDescription -match 'OpenVPN|TAP-Windows' -and ((Get-Date) - $lastVpnRecovery).TotalSeconds -ge 60) {
                $lastVpnRecovery = Get-Date
                Write-WorkerLog "La VPN se desconectó; intentando recuperar servicios OpenVPN (sin reiniciar Wi-Fi)." "WARN"
                foreach ($serviceName in @('OpenVPNService', 'ovpnagent')) {
                    $service = Get-Service -Name $serviceName -ErrorAction SilentlyContinue
                    if ($null -ne $service) {
                        try {
                            Restart-Service -Name $serviceName -Force -ErrorAction Stop
                            Write-WorkerLog "Servicio '$serviceName' reiniciado." "SUCCESS"
                        }
                        catch { Write-WorkerLog "No se pudo reiniciar '$serviceName': $($_.Exception.Message)" "WARN" }
                    }
                }
                Flush-WorkerEvents
            }
            $lastVpnUp = $vpnUp
            $lastVpnDescription = if ($vpnUp) { [string]$vpn.InterfaceDescription } else { "" }

            Queue-WorkerEvent -Event ([pscustomobject]@{
                Kind = "Monitor"; Action = "Monitor"; State = $state; SSID = [string]$current.SSID
                Signal = $current.Signal; IPv4 = [string]$current.IPv4; Gateway = [string]$current.Gateway
                Vpn = $vpnText; LinkMbps = $linkMbps; RxMbps = [math]::Round($rxMbps, 2); TxMbps = [math]::Round($txMbps, 2)
                Log = $eventLog; Level = $eventLevel; Message = $eventMessage
            })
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
        try { [Console]::OutputEncoding = [System.Text.UTF8Encoding]::new($false) } catch { }
    }
    Import-Module NetAdapter -ErrorAction SilentlyContinue
    Import-Module NetIPAddress -ErrorAction SilentlyContinue
    Import-Module NetTCPIP -ErrorAction SilentlyContinue
    Import-Module PnpDevice -ErrorAction SilentlyContinue
    try {
        if ([string]::IsNullOrWhiteSpace($Payload)) { throw "El payload del worker está vacío." }
        $payloadJson = [string]$Payload
        if ($payloadJson.StartsWith("base64:")) {
            $payloadJson = [System.Text.Encoding]::UTF8.GetString([System.Convert]::FromBase64String($payloadJson.Substring(7)))
        }
        $payload = ConvertFrom-Json $payloadJson
        switch ($Mode) {
            "Scan" {
                $adapter = Get-WiFiAdapter
                $networks = @()
                try { $networks = @(Get-AvailableWiFiNetworks) }
                catch { Write-WorkerLog "No se pudo enumerar redes: $($_.Exception.Message)" "WARN" }
                $backupPath = Join-Path (Get-BackupDirectory) 'latest.json'
                $data = [pscustomobject]@{
                    AdapterName = if ($null -ne $adapter) { [string]$adapter.Name } else { "" }
                    AdapterDescription = if ($null -ne $adapter) { [string]$adapter.InterfaceDescription } else { "" }
                    LinkSpeed = if ($null -ne $adapter) { [string]$adapter.LinkSpeed } else { "" }
                    Networks = $networks
                    OS = Get-OSInfo
                    HasBackup = Test-Path -Path $backupPath
                }
                Flush-WorkerEvents
                Write-WorkerResult -Action "Scan" -Success $true -Message "Escaneo completado." -Data $data
            }
            "Connect" {
                $ssid = [string](Get-PayloadValue -Payload $payload -Name 'SSID')
                $adapterName = [string](Get-PayloadValue -Payload $payload -Name 'AdapterName')
                $result = Connect-ToTarget -SSID $ssid -AdapterName $adapterName
                Flush-WorkerEvents
                Write-WorkerResult -Action "Connect" -Success $result.Success -Message $result.Message -Data $result
            }
            "Optimize" {
                $adapterName = [string](Get-PayloadValue -Payload $payload -Name 'AdapterName')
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
                $profileName = [string](Get-PayloadValue -Payload $payload -Name 'TargetProfile')
                $adapterName = [string](Get-PayloadValue -Payload $payload -Name 'AdapterName')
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
                $adapterName = [string](Get-PayloadValue -Payload $payload -Name 'AdapterName')
                $result = Invoke-Diagnostic -AdapterName $adapterName
                Flush-WorkerEvents
                Write-WorkerResult -Action "Diagnostic" -Success $true -Message $result.Message -Data $result
            }
            "Speed" {
                $result = Invoke-SpeedTest
                Flush-WorkerEvents
                Write-WorkerResult -Action "Speed" -Success $result.Success -Message $result.Message -Data $result
            }
            "InternetMonitor" {
                $intervalSeconds = [int](Get-PayloadValue -Payload $payload -Name 'IntervalSeconds')
                if ($intervalSeconds -lt 1) { $intervalSeconds = 10 }
                Start-InternetMonitorWorker -IntervalSeconds $intervalSeconds
            }
            "Monitor" {
                $ssid = [string](Get-PayloadValue -Payload $payload -Name 'SSID')
                $profileName = [string](Get-PayloadValue -Payload $payload -Name 'ProfileName')
                $adapterName = [string](Get-PayloadValue -Payload $payload -Name 'AdapterName')
                $autoVpn = [bool](Get-PayloadValue -Payload $payload -Name 'AutoVPN')
                Start-MonitorWorker -SSID $ssid -ProfileName $profileName -AdapterName $adapterName -AutoVPN $autoVpn
            }
            default { throw "Modo worker desconocido: $Mode" }
        }
    }
    catch {
        Flush-WorkerEvents
        Write-WorkerResult -Action $Mode -Success $false -Message $_.Exception.Message -Data $null
    }
    exit 0
}

# ============================================================================
# Modo UI: Windows Forms. Ningún netsh, Get-NetAdapter, powercfg o descarga se
# ejecuta directamente en el hilo de la interfaz; todos usan Start-Job.
# ============================================================================
$ErrorActionPreference = "Continue"
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
Add-Type -AssemblyName System.Net
[System.Windows.Forms.Application]::EnableVisualStyles()

$script:ScriptPath = $PSCommandPath
$script:IcoDot = [string][char]0x25CF
$script:IcoOk = [string][char]0x2713
$script:IcoX = [string][char]0x2715
$script:IcoPlay = [string][char]0x25B6
$script:IcoStop = [string][char]0x25A0
$script:IcoGear = [string][char]0x2699
$script:IcoBolt = [string][char]0x26A1
$script:IcoRefresh = [string][char]0x21BB
$script:IcoInfo = [string][char]0x2139
$script:IcoSave = [string][char]0x2193
$script:IcoCopy = [string][char]0x2261

$script:LogBox = $null
$script:LogHistory = New-Object System.Collections.Generic.List[string]
$script:BackgroundJobs = @{}
$script:UiTimer = $null
$script:FormClosing = $false
$script:TargetSSID = $null
$script:TargetProfile = $null
$script:AdapterName = $null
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
$script:BtnDiag = $null
$script:ChkAutoScroll = $null
$script:ChkAutoVPN = $null
$script:LinkText = "Enlace: --"
$script:RxText = "RX: --"
$script:TxText = "TX: --"
$script:InternetMonitoring = $false
$script:InternetText = "Internet ↓: sin medir"
$script:SpeedTestText = "Test: sin medir"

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
    if ($script:LogBox.TextLength -gt 524288) {
        $script:LogBox.Clear()
        $script:LogBox.AppendText(($script:LogHistory -join "`r`n") + "`r`n")
    }
    else {
        $script:LogBox.SelectionStart = $script:LogBox.TextLength
        $script:LogBox.SelectionLength = 0
        $script:LogBox.SelectionColor = $color
        $script:LogBox.AppendText($line + "`r`n")
    }
    if ($null -ne $script:ChkAutoScroll -and $script:ChkAutoScroll.Checked) { $script:LogBox.ScrollToCaret() }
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
    param([string]$Text, [System.Drawing.Color]$BackColor, [System.Drawing.Color]$ForeColor, [int]$Height = 34, [float]$FontSize = 9)
    $button = New-Object System.Windows.Forms.Button
    $button.Text = $Text
    $button.Height = $Height
    $button.Dock = 'Fill'
    $button.Margin = New-Object System.Windows.Forms.Padding(3)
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
    $actionNames = @('Connect', 'Optimize', 'Restore', 'DeepRepair', 'Disconnect', 'Diagnostic', 'Speed', 'Scan')
    $actionBusy = @($script:BackgroundJobs.Values | Where-Object { $_.Name -in $actionNames -and $_.State -eq 'Running' }).Count -gt 0
    $speedRunning = @($script:BackgroundJobs.Values | Where-Object { $_.Name -eq 'Speed' -and $_.State -eq 'Running' }).Count -gt 0

    $script:BtnConnect.Enabled = -not $actionBusy
    $script:BtnOptimize.Enabled = -not $actionBusy
    $script:BtnRestore.Enabled = ($script:HasBackup -and -not $actionBusy)
    $script:BtnDeep.Enabled = -not $actionBusy
    $script:BtnDisconnect.Enabled = -not $actionBusy
    $script:BtnDiag.Enabled = -not $actionBusy
    $script:BtnRefresh.Enabled = -not $actionBusy
    $script:ListNetworks.Enabled = -not $actionBusy
    $script:BtnStart.Enabled = (-not $actionBusy -and -not $script:Monitoring -and (-not [string]::IsNullOrWhiteSpace($script:TargetProfile)))
    $script:BtnStop.Enabled = $script:Monitoring
    $script:BtnSpeed.Enabled = -not $actionBusy
    $script:BtnSpeedCancel.Enabled = $speedRunning
    if ($null -ne $script:BtnInternet) {
        $script:BtnInternet.Enabled = ($script:InternetMonitoring -or -not $actionBusy)
        if ($script:InternetMonitoring) { $script:BtnInternet.Text = "Detener Internet" }
        else { $script:BtnInternet.Text = "Internet en vivo" }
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
    if ($wasMonitoring) { Write-Log "Monitor de Internet detenido." "INFO" }
    Update-SpeedUI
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
        $script:InternetText = "Internet ↓: midiendo..."
        Write-Log "Monitor de Internet iniciado (descarga estimada cada 10 s)." "CYAN"
    }
    else {
        $script:InternetText = "Internet ↓: no disponible"
    }
    Update-SpeedUI
    Update-ControlState
}

function Test-CanStartAction {
    param([switch]$KeepInternetMonitor)
    $actionNames = @('Connect', 'Optimize', 'Restore', 'DeepRepair', 'Disconnect', 'Diagnostic', 'Speed', 'Scan')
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
    $actionNames = @('Connect', 'Optimize', 'Restore', 'DeepRepair', 'Disconnect', 'Diagnostic', 'Speed', 'Scan')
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
        $json = ConvertTo-Json -InputObject $Payload -Depth 4 -Compress
        $payloadBytes = [System.Text.Encoding]::UTF8.GetBytes($json)
        $payloadArgument = "base64:" + [System.Convert]::ToBase64String($payloadBytes)
        # ArgumentList debe ser el último parámetro y pasar como arreglo explícito.
        $jobArguments = @($Mode, $payloadArgument)
        $job = Start-Job -Name $Name -FilePath $script:ScriptPath -ErrorAction Stop -ArgumentList $jobArguments
        $script:BackgroundJobs[$Name] = $job
        return $true
    }
    catch {
        Write-Log "No se pudo iniciar la tarea '$Name': $($_.Exception.Message)" "ERROR"
        return $false
    }
}

function Handle-BackgroundResult {
    param([object]$Result)
    if ($null -eq $Result) { return }

    if ($Result.Kind -eq "Log") {
        Write-Log -Message $Result.Message -Level $Result.Level
        return
    }

    if ($Result.Kind -eq "Internet") {
        if (-not $script:InternetMonitoring) { return }
        $internetMbps = [double](Get-PayloadValue -Payload $Result -Name 'Mbps')
        $internetBytes = [long](Get-PayloadValue -Payload $Result -Name 'Bytes')
        $internetSeconds = [double](Get-PayloadValue -Payload $Result -Name 'Seconds')
        if ($Result.Success -and $internetMbps -gt 0 -and $internetBytes -gt 0 -and $internetSeconds -gt 0) {
            $script:InternetText = "Internet ↓: $internetMbps Mbps (estimado)"
        }
        else {
            $script:InternetText = "Internet ↓: error; reintentando"
        }
        if ($Result.Log -and -not [string]::IsNullOrWhiteSpace($Result.Message)) {
            Write-Log -Message $Result.Message -Level $Result.Level
        }
        Update-SpeedUI
        return
    }

    if ($Result.Kind -eq "Monitor") {
        if (-not $script:Monitoring) { return }
        $script:LinkText = "Enlace: $([math]::Round([double]$Result.LinkMbps, 0)) Mbps"
        $script:RxText = "RX: $([math]::Round([double]$Result.RxMbps, 2)) Mbps"
        $script:TxText = "TX: $([math]::Round([double]$Result.TxMbps, 2)) Mbps"
        Update-SpeedUI

        $mainColor = [System.Drawing.Color]::FromArgb(52, 211, 153)
        $mainText = "$($script:IcoDot) CONECTADO Y PROTEGIDO: $($Result.SSID)"
        if ($Result.State -eq "Connecting") {
            $mainColor = [System.Drawing.Color]::FromArgb(251, 191, 36)
            $mainText = "$($script:IcoDot) RECONECTANDO A: $($script:TargetSSID)"
        }
        elseif ($Result.State -eq "Restarting") {
            $mainColor = [System.Drawing.Color]::FromArgb(248, 113, 113)
            $mainText = "$($script:IcoDot) REINICIANDO Adaptador Wi-Fi"
        }
        elseif ($Result.State -eq "Warning") {
            $mainColor = [System.Drawing.Color]::FromArgb(251, 191, 36)
            $mainText = "$($script:IcoDot) ENLACE NO ESTABLE"
        }
        $subText = "Señal: $($Result.Signal)% | IP: $($Result.IPv4) | GW: $($Result.Gateway) | VPN: $($Result.Vpn)"
        Update-StatusUI -MainText $mainText -MainColor $mainColor -SubText $subText
        if ($Result.Log -and -not [string]::IsNullOrWhiteSpace($Result.Message)) { Write-Log -Message $Result.Message -Level $Result.Level }
        return
    }

    if ($Result.Kind -ne "Result") { return }
    $action = [string]$Result.Action

    if (-not $Result.Success) {
        Write-Log -Message $Result.Message -Level "ERROR"
        if ($action -eq "Monitor") {
            $script:Monitoring = $false
            Update-StatusUI -MainText "$($script:IcoX) ERROR EN VIGILANCIA" -MainColor ([System.Drawing.Color]::FromArgb(248, 113, 113)) -SubText $Result.Message
        }
        elseif ($action -eq "InternetMonitor") {
            $script:InternetMonitoring = $false
            $script:InternetText = "Internet ↓: error"
            Update-SpeedUI
        }
        elseif ($action -eq "Speed") {
            $script:SpeedTestText = "Test: error; inténtalo de nuevo"
            $script:InternetText = "Internet ↓: error"
            Update-SpeedUI
        }
        else {
            Update-StatusUI -MainText "$($script:IcoX) ERROR: $action" -MainColor ([System.Drawing.Color]::FromArgb(248, 113, 113)) -SubText $Result.Message
        }
        Update-ControlState
        return
    }

    if ($action -eq "Scan") {
        $data = $Result.Data
        $script:AdapterName = [string]$data.AdapterName
        $script:AdapterDescription = [string]$data.AdapterDescription
        if (-not [string]::IsNullOrWhiteSpace($data.LinkSpeed)) {
            $script:LinkText = "Enlace: $($data.LinkSpeed)"
            Update-SpeedUI
        }
        $script:OSInfo = $data.OS
        $script:HasBackup = [bool]$data.HasBackup
        $networks = @($data.Networks | Where-Object { $null -ne $_ })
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
        Write-Log "Escaneo completado: $networkCount red(es) visible(s)." "SUCCESS"
        if (-not $script:Monitoring) {
            if ([string]::IsNullOrWhiteSpace($script:AdapterName)) {
                Update-StatusUI -MainText "$($script:IcoX) NO HAY ADAPTADOR WI-FI" -MainColor ([System.Drawing.Color]::FromArgb(248, 113, 113)) -SubText "Conecta el adaptador MediaTek y refresca"
            }
            else {
                Update-StatusUI -MainText "$($script:IcoDot) LISTO: $($script:AdapterDescription)" -MainColor ([System.Drawing.Color]::FromArgb(34, 211, 238)) -SubText "Selecciona una red y pulsa Conectar y Bloquear"
            }
        }
    }
    elseif ($action -eq "Connect") {
        $script:TargetProfile = [string]$Result.Data.ProfileName
        $current = $Result.Data.Current
        if ($null -ne $current -and -not [string]::IsNullOrWhiteSpace($current.SSID)) { $script:TargetSSID = [string]$current.SSID }
        if ($null -ne $current -and -not [string]::IsNullOrWhiteSpace($current.Adapter)) { $script:AdapterName = [string]$current.Adapter }
        $subText = "Señal: $($current.Signal)% | IP: $($current.IPv4) | GW: $($current.Gateway)"
        $mainText = "$($script:IcoOk) CONECTADO Y BLOQUEADO: $($script:TargetSSID)"
        if (-not $Result.Data.LockApplied) {
            $mainText = "$($script:IcoOk) CONECTADO; BLOQUEO PARCIAL: $($script:TargetSSID)"
            $subText += " | Bloqueo parcial; revisa el registro"
        }
        if ([string]::IsNullOrWhiteSpace($script:TargetProfile)) { $subText += " | Sin perfil para vigilancia" }
        Update-StatusUI -MainText $mainText -MainColor ([System.Drawing.Color]::FromArgb(52, 211, 153)) -SubText $subText
        $logLevel = if ($Result.Data.LockApplied) { "SUCCESS" } else { "WARN" }
        Write-Log -Message $Result.Message -Level $logLevel
    }
    elseif ($action -eq "Optimize") {
        if (-not [string]::IsNullOrWhiteSpace($Result.Data.BackupPath)) { $script:HasBackup = $true }
        if ($Result.Data.WarningCount -gt 0) {
            Update-StatusUI -MainText "$($script:IcoGear) OPTIMIZACIÓN CON ADVERTENCIAS" -MainColor ([System.Drawing.Color]::FromArgb(251, 191, 36)) -SubText "Revisa el registro; la copia de seguridad está disponible"
            Write-Log -Message $Result.Message -Level "WARN"
        }
        elseif ($Result.Data.Changed) {
            Update-StatusUI -MainText "$($script:IcoOk) OPTIMIZACIÓN EQUILIBRADA APLICADA" -MainColor ([System.Drawing.Color]::FromArgb(52, 211, 153)) -SubText "Copia de seguridad disponible para restaurar"
            Write-Log -Message $Result.Message -Level "SUCCESS"
        }
        else {
            Update-StatusUI -MainText "$($script:IcoOk) AJUSTES YA ESTABAN OPTIMIZADOS" -MainColor ([System.Drawing.Color]::FromArgb(52, 211, 153)) -SubText $Result.Message
            Write-Log -Message $Result.Message -Level "INFO"
        }
    }
    elseif ($action -eq "Restore") {
        Update-StatusUI -MainText "$($script:IcoOk) COPIA DE SEGURIDAD RESTAURADA" -MainColor ([System.Drawing.Color]::FromArgb(52, 211, 153)) -SubText $Result.Message
        Write-Log -Message $Result.Message -Level "SUCCESS"
    }
    elseif ($action -eq "DeepRepair") {
        Update-StatusUI -MainText "$($script:IcoBolt) REPARACIÓN EJECUTADA" -MainColor ([System.Drawing.Color]::FromArgb(251, 191, 36)) -SubText "Reinicia Windows para completar la reparación"
        Write-Log -Message $Result.Message -Level "WARN"
    }
    elseif ($action -eq "Disconnect") {
        $script:TargetProfile = $null
        $script:TargetSSID = $null
        Update-StatusUI -MainText "$($script:IcoX) DESCONECTADO Y LIBERADO" -MainColor ([System.Drawing.Color]::FromArgb(248, 113, 113)) -SubText "Perfil en manual, autoSwitch=yes y aleatorización diaria"
        Write-Log -Message $Result.Message -Level "WARN"
    }
    elseif ($action -eq "Diagnostic") {
        if (-not $script:Monitoring) {
            Update-StatusUI -MainText "$($script:IcoInfo) DIAGNÓSTICO GENERADO" -MainColor ([System.Drawing.Color]::FromArgb(34, 211, 238)) -SubText "Revisa el registro o guárdalo en un archivo"
        }
        Write-Log -Message $Result.Message -Level "SUCCESS"
    }
    elseif ($action -eq "Speed") {
        $speedMbps = [double](Get-PayloadValue -Payload $Result.Data -Name 'Mbps')
        $speedBytes = [long](Get-PayloadValue -Payload $Result.Data -Name 'Bytes')
        $speedSeconds = [double](Get-PayloadValue -Payload $Result.Data -Name 'Seconds')
        if ($speedMbps -le 0 -or $speedBytes -le 0 -or $speedSeconds -le 0) {
            $script:SpeedTestText = "Test: resultado no válido"
            $script:InternetText = "Internet ↓: resultado no válido"
            Update-SpeedUI
            Write-Log "La medición no contiene bytes, tiempo y velocidad válidos; se descarta." "ERROR"
        }
        else {
            $script:SpeedTestText = "Test: $speedMbps Mbps | $speedBytes bytes"
            $script:InternetText = "Internet ↓: $speedMbps Mbps (estimado)"
            Update-SpeedUI
            $speedUrl = [string](Get-PayloadValue -Payload $Result.Data -Name 'Url')
            Write-Log -Message "$($Result.Message) Origen: $speedUrl" "SUCCESS"
        }
    }
    else {
        Write-Log -Message $Result.Message -Level "INFO"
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
            $results = @($job | Receive-Job -ErrorAction SilentlyContinue)
            foreach ($result in $results) {
                if ($null -ne $result) { Handle-BackgroundResult -Result $result }
            }
        }
        catch { Write-Log "Error al leer la tarea '$name': $($_.Exception.Message)" "WARN" }

        if ($job.State -in @('Completed', 'Failed', 'Stopped', 'Disconnected')) {
            if ($name -eq 'InternetMonitor') {
                $script:InternetMonitoring = $false
                if ($job.State -eq 'Failed') { $script:InternetText = "Internet ↓: error" }
                else { $script:InternetText = "Internet ↓: detenido" }
                Write-Log "El monitor de Internet terminó." "WARN"
                Update-SpeedUI
            }
            if ($name -eq 'Monitor' -and $script:Monitoring) {
                $script:Monitoring = $false
                Write-Log "El trabajo de vigilancia terminó; la vigilancia está detenida." "WARN"
                Update-StatusUI -MainText "$($script:IcoDot) VIGILANCIA DETENIDA" -MainColor ([System.Drawing.Color]::FromArgb(156, 163, 175)) -SubText "Pulsa Iniciar Vigilancia para reanudar"
            }
            if ($job.State -eq 'Failed') { Write-Log "La tarea '$name' falló en el proceso de segundo plano." "ERROR" }
            try { Remove-Job -Job $job -Force -ErrorAction SilentlyContinue } catch { }
            $script:BackgroundJobs.Remove($name)
        }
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
    $script:MonitorState = "Idle"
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
    if ([string]::IsNullOrWhiteSpace($script:TargetSSID) -or [string]::IsNullOrWhiteSpace($script:TargetProfile)) {
        Write-Log "Primero conecta y bloquea una red desde la lista." "WARN"
        return
    }
    if ($script:Monitoring) { return }
    if (-not (Test-CanStartAction -KeepInternetMonitor)) { return }
    $payload = @{
        SSID = $script:TargetSSID; ProfileName = $script:TargetProfile
        AdapterName = $script:AdapterName; AutoVPN = $script:ChkAutoVPN.Checked
    }
    if (Start-BackgroundTask -Name 'Monitor' -Mode 'Monitor' -Payload $payload) {
        $script:Monitoring = $true
        $script:MonitorState = "Monitor"
        Write-Log "Vigilancia iniciada para '$($script:TargetSSID)'." "SUCCESS"
        Update-StatusUI -MainText "$($script:IcoDot) VIGILANDO: $($script:TargetSSID)" -MainColor ([System.Drawing.Color]::FromArgb(34, 211, 238)) -SubText "Monitoreo en segundo plano; VPN-safe"
    }
    Update-ControlState
}

# ============================================================================
# Construcción de la interfaz
# ============================================================================
$form = New-Object System.Windows.Forms.Form
$form.Text = "Wi-Fi Lock & VPN Shield v4.0 - Windows 11"
$form.Size = New-Object System.Drawing.Size(1200, 820)
$form.MinimumSize = New-Object System.Drawing.Size(1024, 760)
$form.StartPosition = 'CenterScreen'
$form.BackColor = [System.Drawing.Color]::FromArgb(10, 14, 23)
$form.ForeColor = [System.Drawing.Color]::FromArgb(243, 244, 246)
$form.Font = New-Object System.Drawing.Font("Segoe UI", 9.5)

$root = New-Object System.Windows.Forms.TableLayoutPanel
$root.Dock = 'Fill'
$root.ColumnCount = 1
$root.RowCount = 5
$root.BackColor = [System.Drawing.Color]::FromArgb(10, 14, 23)
[void]$root.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Absolute, 72)))
[void]$root.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Absolute, 380)))
[void]$root.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Absolute, 48)))
[void]$root.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Percent, 100)))
[void]$root.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Absolute, 64)))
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
$lblTitle = New-UILabel -Text "WI-FI LOCK & VPN SHIELD v4.0" -Size 14 -Bold $true -Color ([System.Drawing.Color]::FromArgb(34, 211, 238))
$lblTitle.Location = New-Object System.Drawing.Point(20, 10)
$headerPanel.Controls.Add($lblTitle)
$lblSub = New-UILabel -Text "Bloqueo por SSID + MT7921 equilibrado + VPN-safe + descarga Internet estimada" -Size 9 -Color ([System.Drawing.Color]::FromArgb(148, 163, 184))
$lblSub.Location = New-Object System.Drawing.Point(22, 42)
$headerPanel.Controls.Add($lblSub)

$main = New-Object System.Windows.Forms.TableLayoutPanel
$main.Dock = 'Fill'
$main.ColumnCount = 2
$main.RowCount = 1
$main.Padding = New-Object System.Windows.Forms.Padding(8)
[void]$main.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 55)))
[void]$main.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 45)))
$root.Controls.Add($main, 0, 1)

$netCard = New-Object System.Windows.Forms.TableLayoutPanel
$netCard.Dock = 'Fill'
$netCard.ColumnCount = 1
$netCard.RowCount = 3
$netCard.BackColor = [System.Drawing.Color]::FromArgb(17, 24, 39)
$netCard.Margin = New-Object System.Windows.Forms.Padding(0)
[void]$netCard.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Absolute, 30)))
[void]$netCard.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Percent, 100)))
[void]$netCard.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Absolute, 40)))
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
$script:BtnRefresh = New-UIButton -Text "$($script:IcoRefresh) Refrescar redes" -BackColor ([System.Drawing.Color]::FromArgb(30, 41, 59)) -ForeColor ([System.Drawing.Color]::FromArgb(56, 189, 248)) -Height 32
$netCard.Controls.Add($script:BtnRefresh, 0, 2)

$ctrlCard = New-Object System.Windows.Forms.TableLayoutPanel
$ctrlCard.Dock = 'Fill'
$ctrlCard.Margin = New-Object System.Windows.Forms.Padding(0)
$ctrlCard.AutoScroll = $true
$ctrlCard.ColumnCount = 1
$ctrlCard.RowCount = 9
$ctrlCard.BackColor = [System.Drawing.Color]::FromArgb(17, 24, 39)
$ctrlHeights = @(28, 38, 38, 36, 38, 34, 66, 38, 30)
for ($i = 0; $i -lt $ctrlHeights.Count; $i++) {
    $rowHeight = $ctrlHeights[$i]
    [void]$ctrlCard.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Absolute, $rowHeight)))
}
$main.Controls.Add($ctrlCard, 1, 0)
$lblCtrlHeader = New-UILabel -Text "CONTROL Y OPTIMIZACIÓN" -Size 8.5 -Bold $true -Color ([System.Drawing.Color]::FromArgb(148, 163, 184))
$lblCtrlHeader.Dock = 'Fill'
$lblCtrlHeader.TextAlign = 'MiddleLeft'
$ctrlCard.Controls.Add($lblCtrlHeader, 0, 0)

$script:BtnConnect = New-UIButton -Text "$($script:IcoOk) Conectar y Bloquear red" -BackColor ([System.Drawing.Color]::FromArgb(16, 185, 129)) -ForeColor ([System.Drawing.Color]::White) -Height 32
$ctrlCard.Controls.Add($script:BtnConnect, 0, 1)
$script:BtnOptimize = New-UIButton -Text "$($script:IcoGear) Optimización equilibrada (MT7921/TCP)" -BackColor ([System.Drawing.Color]::FromArgb(245, 158, 11)) -ForeColor ([System.Drawing.Color]::Black) -Height 32 -FontSize 8.5
$ctrlCard.Controls.Add($script:BtnOptimize, 0, 2)

# Restaurar y Reparación comparten una fila para que ninguna acción quede
# fuera del panel visible al reducir la ventana.
$secondaryActions = New-Object System.Windows.Forms.TableLayoutPanel
$secondaryActions.Dock = 'Fill'
$secondaryActions.Margin = New-Object System.Windows.Forms.Padding(0)
$secondaryActions.ColumnCount = 2
$secondaryActions.RowCount = 1
[void]$secondaryActions.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 50)))
[void]$secondaryActions.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 50)))
$script:BtnRestore = New-UIButton -Text "$($script:IcoSave) Restaurar copia" -BackColor ([System.Drawing.Color]::FromArgb(51, 65, 85)) -ForeColor ([System.Drawing.Color]::FromArgb(226, 232, 240)) -Height 28 -FontSize 8.5
$script:BtnRestore.Enabled = $false
$secondaryActions.Controls.Add($script:BtnRestore, 0, 0)
$script:BtnDeep = New-UIButton -Text "$($script:IcoBolt) Reparación profunda" -BackColor ([System.Drawing.Color]::FromArgb(51, 65, 85)) -ForeColor ([System.Drawing.Color]::FromArgb(226, 232, 240)) -Height 28 -FontSize 8.5
$secondaryActions.Controls.Add($script:BtnDeep, 1, 0)
$ctrlCard.Controls.Add($secondaryActions, 0, 3)

$startStop = New-Object System.Windows.Forms.TableLayoutPanel
$startStop.Dock = 'Fill'
$startStop.ColumnCount = 2
$startStop.RowCount = 1
[void]$startStop.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 60)))
[void]$startStop.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 40)))
$script:BtnStart = New-UIButton -Text "$($script:IcoPlay) Iniciar vigilancia" -BackColor ([System.Drawing.Color]::FromArgb(6, 182, 212)) -ForeColor ([System.Drawing.Color]::Black) -Height 32 -FontSize 8.5
$script:BtnStart.Enabled = $false
$startStop.Controls.Add($script:BtnStart, 0, 0)
$script:BtnStop = New-UIButton -Text "$($script:IcoStop) Detener" -BackColor ([System.Drawing.Color]::FromArgb(239, 68, 68)) -ForeColor ([System.Drawing.Color]::White) -Height 32 -FontSize 8.5
$script:BtnStop.Enabled = $false
$startStop.Controls.Add($script:BtnStop, 1, 0)
$ctrlCard.Controls.Add($startStop, 0, 4)

$script:BtnDisconnect = New-UIButton -Text "$($script:IcoX) Desconectar y liberar" -BackColor ([System.Drawing.Color]::FromArgb(30, 41, 59)) -ForeColor ([System.Drawing.Color]::FromArgb(248, 113, 113)) -Height 28 -FontSize 8.5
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
[void]$speedButtons.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 45)))
[void]$speedButtons.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 20)))
[void]$speedButtons.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 35)))
$script:BtnSpeed = New-UIButton -Text "Medir Cloudflare" -BackColor ([System.Drawing.Color]::FromArgb(2, 132, 199)) -ForeColor ([System.Drawing.Color]::White) -Height 28 -FontSize 8.5
$speedButtons.Controls.Add($script:BtnSpeed, 0, 0)
$script:BtnSpeedCancel = New-UIButton -Text "Cancelar" -BackColor ([System.Drawing.Color]::FromArgb(51, 65, 85)) -ForeColor ([System.Drawing.Color]::White) -Height 28 -FontSize 8.5
$script:BtnSpeedCancel.Enabled = $false
$speedButtons.Controls.Add($script:BtnSpeedCancel, 1, 0)
$script:BtnInternet = New-UIButton -Text "Internet en vivo" -BackColor ([System.Drawing.Color]::FromArgb(8, 145, 178)) -ForeColor ([System.Drawing.Color]::White) -Height 28 -FontSize 8
$speedButtons.Controls.Add($script:BtnInternet, 2, 0)
$ctrlCard.Controls.Add($speedButtons, 0, 7)
$script:ChkAutoVPN = New-Object System.Windows.Forms.CheckBox
$script:ChkAutoVPN.Text = "Recuperar OpenVPN si la VPN se cae"
$script:ChkAutoVPN.Checked = $true
$script:ChkAutoVPN.Dock = 'Fill'
$script:ChkAutoVPN.AutoSize = $false
$script:ChkAutoVPN.ForeColor = [System.Drawing.Color]::FromArgb(156, 163, 175)
$ctrlCard.Controls.Add($script:ChkAutoVPN, 0, 8)
Update-SpeedUI

$logBar = New-Object System.Windows.Forms.FlowLayoutPanel
$logBar.Dock = 'Fill'
$logBar.FlowDirection = 'LeftToRight'
$logBar.WrapContents = $false
$logBar.AutoScroll = $true
$logBar.BackColor = [System.Drawing.Color]::FromArgb(17, 24, 39)
$logBar.Padding = New-Object System.Windows.Forms.Padding(6, 5, 6, 3)
$root.Controls.Add($logBar, 0, 2)
$btnSaveLog = New-UIButton -Text "$($script:IcoSave) Guardar log" -BackColor ([System.Drawing.Color]::FromArgb(16, 185, 129)) -ForeColor ([System.Drawing.Color]::White) -Height 28 -FontSize 8.5
$btnSaveLog.Width = 125
$btnSaveLog.Dock = 'None'
$logBar.Controls.Add($btnSaveLog)
$btnCopyLog = New-UIButton -Text "$($script:IcoCopy) Copiar" -BackColor ([System.Drawing.Color]::FromArgb(30, 41, 59)) -ForeColor ([System.Drawing.Color]::White) -Height 28 -FontSize 8.5
$btnCopyLog.Width = 90
$btnCopyLog.Dock = 'None'
$logBar.Controls.Add($btnCopyLog)
$script:BtnDiag = New-UIButton -Text "$($script:IcoInfo) Diagnóstico" -BackColor ([System.Drawing.Color]::FromArgb(2, 132, 199)) -ForeColor ([System.Drawing.Color]::White) -Height 28 -FontSize 8.5
$script:BtnDiag.Width = 120
$script:BtnDiag.Dock = 'None'
$logBar.Controls.Add($script:BtnDiag)
$btnClearLog = New-UIButton -Text "$($script:IcoX) Limpiar" -BackColor ([System.Drawing.Color]::FromArgb(51, 65, 85)) -ForeColor ([System.Drawing.Color]::White) -Height 28 -FontSize 8.5
$btnClearLog.Width = 90
$btnClearLog.Dock = 'None'
$logBar.Controls.Add($btnClearLog)
$btnFast = New-UIButton -Text "Fast.com" -BackColor ([System.Drawing.Color]::FromArgb(8, 145, 178)) -ForeColor ([System.Drawing.Color]::White) -Height 28 -FontSize 8.5
$btnFast.Width = 100
$btnFast.Dock = 'None'
$logBar.Controls.Add($btnFast)
$btnCloudflare = New-UIButton -Text "Cloudflare" -BackColor ([System.Drawing.Color]::FromArgb(2, 132, 199)) -ForeColor ([System.Drawing.Color]::White) -Height 28 -FontSize 8.5
$btnCloudflare.Width = 110
$btnCloudflare.Dock = 'None'
$logBar.Controls.Add($btnCloudflare)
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
$script:LogBox.Font = New-Object System.Drawing.Font("Consolas", 9.5)
$script:LogBox.ReadOnly = $true
$script:LogBox.BorderStyle = [System.Windows.Forms.BorderStyle]::FixedSingle
$script:LogBox.WordWrap = $true
$logContainer.Controls.Add($script:LogBox)

$footerPanel = New-Object System.Windows.Forms.Panel
$footerPanel.Dock = 'Fill'
$footerPanel.BackColor = [System.Drawing.Color]::FromArgb(15, 23, 42)
$root.Controls.Add($footerPanel, 0, 4)
$script:StatusLabel = New-UILabel -Text "$($script:IcoDot) ESPERANDO SELECCIÓN DE RED" -Size 9 -Bold $true -Color ([System.Drawing.Color]::FromArgb(148, 163, 184))
$script:StatusLabel.Location = New-Object System.Drawing.Point(14, 6)
$footerPanel.Controls.Add($script:StatusLabel)
$script:SubStatusLabel = New-UILabel -Text "1) Refresca  2) Selecciona  3) Conecta y bloquea  4) Optimiza  5) Vigila" -Size 8.5 -Color ([System.Drawing.Color]::FromArgb(100, 116, 139))
$script:SubStatusLabel.Location = New-Object System.Drawing.Point(14, 32)
$footerPanel.Controls.Add($script:SubStatusLabel)

# ============================================================================
# Eventos de la UI
# ============================================================================
$script:ListNetworks.Add_DrawItem({
    param($sender, $e)
    if ($e.Index -lt 0) { return }
    $item = $sender.Items[$e.Index]
    $selected = (($e.State -band [System.Windows.Forms.DrawItemState]::Selected) -ne 0)
    $background = if ($selected) { [System.Drawing.Color]::FromArgb(14, 116, 144) } else { [System.Drawing.Color]::FromArgb(10, 14, 23) }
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
    $percentBrush = New-Object System.Drawing.SolidBrush($signalColor)
    $e.Graphics.DrawString("$signal%", $percentFont, $percentBrush, ($barX + $barWidth + 8), ($e.Bounds.Y + 5))
    $percentFont.Dispose()
    $percentBrush.Dispose()
})

$script:BtnRefresh.Add_Click({ Refresh-NetworkList })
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
    $script:SpeedTestText = "Test: descargando 4 MiB..."
    $script:InternetText = "Internet ↓: midiendo..."
    Update-SpeedUI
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
            $script:SpeedTestText = "Test: cancelada"
            Write-Log "Medición de velocidad cancelada." "WARN"
            Update-SpeedUI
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
$btnClearLog.Add_Click({
    $script:LogBox.Clear()
    $script:LogHistory.Clear()
    Write-Log "Registro limpiado." "INFO"
})
$btnFast.Add_Click({
    try {
        # Fast.com no publica una Endpoint estable para PowerShell; se abre su
        # prueba oficial en el navegador. "Medir Cloudflare" usa su endpoint.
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
    Refresh-NetworkList
})

$script:UiTimer = New-Object System.Windows.Forms.Timer
$script:UiTimer.Interval = 500
$script:UiTimer.Add_Tick({ Check-BackgroundJobs })
$script:UiTimer.Start()
Update-ControlState
[System.Windows.Forms.Application]::Run($form)
