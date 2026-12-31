<#
.SYNOPSIS
    Wi-Fi Lock & VPN Shield v3.0 para Windows 11 (26H2) - MediaTek MT7921.
.DESCRIPTION
    Selecciona un SSID concreto, lo bloquea (autoSwitch=no, MAC fija), aplica optimizacion
    total del adaptador MediaTek MT7921 y del plan de energia, desactiva Wi-Fi Sense / OEM
    hotspots, y vigila la salud real del enlace Wi-Fi (SSID + IP valida + Gateway + TCP)
    sin depender de ICMP ni de pings al adaptador TAP de OpenVPN.
    Incluye recuperacion opcional de OpenVPN sin forzar reconexiones innecesarias del Wi-Fi.
#>

# --- 1. Verificacion de Administrador ---
if (-not ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    Add-Type -AssemblyName System.Windows.Forms
    [System.Windows.Forms.MessageBox]::Show("Este script debe ejecutarse como Administrador.", "Permisos insuficientes", [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Error)
    exit
}

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
Add-Type -AssemblyName System.Net

# --- 2. Iconos Unicode seguros construidos en runtime (evita problemas de encoding ANSI/UTF-8 sin BOM) ---
$script:IcoDot     = [string][char]0x25CF  # ●
$script:IcoOk      = [string][char]0x2713  # ✓
$script:IcoX       = [string][char]0x2715  # ✕
$script:IcoPlay    = [string][char]0x25B6  # ▶
$script:IcoStop    = [string][char]0x25A0  # ■
$script:IcoGear    = [string][char]0x2699  # ⚙
$script:IcoBolt    = [string][char]0x26A1  # ⚡
$script:IcoRefresh = [string][char]0x21BB  # ↻
$script:IcoInfo    = [string][char]0x2139  # ℹ
$script:IcoSave    = [string][char]0x2193  # ↓
$script:IcoCopy    = [string][char]0x2261  # ≡

# --- 3. Variables globales ---
$script:LogBox = $null
$script:LogHistory = New-Object System.Collections.Generic.List[string]
$script:TargetSSID = $null
$script:TargetProfile = $null
$script:Monitoring = $false
$script:Timer = $null
$script:ListNetworks = $null
$script:StatusLabel = $null
$script:SubStatusLabel = $null
$script:BtnStart = $null
$script:BtnStop = $null
$script:BtnConnect = $null
$script:BtnDisconnect = $null
$script:ChkAutoScroll = $null
$script:ChkAutoVPN = $null
$script:MonitorState = "Idle"   # Idle, Monitor, Connecting, WaitResult, WaitAfterRestart
$script:Attempts = 0
$script:WaitUntil = [DateTime]::MinValue
$script:LastConnected = $false
$script:WasVPNUp = $false
$script:LastVPNRecovery = [DateTime]::MinValue
$script:ConsecutiveWiFiFailures = 0

# --- 4. Logging ---
function Write-Log {
    param([string]$Message, [string]$Level = "INFO")
    $timestamp = Get-Date -Format "HH:mm:ss"
    $line = "[$timestamp] [$Level] $Message"
    $script:LogHistory.Add($line)
    if ($null -eq $script:LogBox) { return }

    $color = [System.Drawing.Color]::FromArgb(209, 213, 219)
    switch ($Level) {
        "SUCCESS" { $color = [System.Drawing.Color]::FromArgb(52, 211, 153) }
        "ERROR"   { $color = [System.Drawing.Color]::FromArgb(248, 113, 113) }
        "WARN"    { $color = [System.Drawing.Color]::FromArgb(251, 191, 36) }
        "INFO"    { $color = [System.Drawing.Color]::FromArgb(156, 163, 175) }
        "CYAN"    { $color = [System.Drawing.Color]::FromArgb(34, 211, 238) }
    }
    $script:LogBox.SelectionStart = $script:LogBox.TextLength
    $script:LogBox.SelectionLength = 0
    $script:LogBox.SelectionColor = $color
    $script:LogBox.AppendText("$line`r`n")
    if ($script:ChkAutoScroll -and $script:ChkAutoScroll.Checked) {
        $script:LogBox.ScrollToCaret()
    }
    [System.Windows.Forms.Application]::DoEvents()
}

# --- 5. Adaptador fisico Wi-Fi ---
function Get-WiFiAdapter {
    return (Get-NetAdapter -Physical -ErrorAction SilentlyContinue | Where-Object {
        $_.MediaType -eq '802.11' -or $_.InterfaceDescription -match 'Wireless|Wi-Fi|WLAN|MT7921'
    } | Select-Object -First 1)
}

# --- 6. Info actual del Wi-Fi (robusto ES/EN + RSSI fallback + IP/Gateway) ---
function Get-CurrentWiFiInfo {
    $info = [PSCustomObject]@{
        Adapter     = $null
        State       = $null
        SSID        = $null
        BSSID       = $null
        Signal      = $null
        Rssi        = $null
        IPv4        = $null
        Gateway     = $null
        Connected   = $false
        LinkHealthy = $false
    }

    $raw = netsh wlan show interfaces 2>$null | Out-String
    foreach ($line in ($raw -split "`r?`n")) {
        if ($line -match '^\s*(?:Nombre|Name)\s*:\s*(.+)$') { $info.Adapter = $matches[1].Trim() }
        elseif ($line -match '^\s*(?:Estado|State)\s*:\s*(.+)$') { $info.State = $matches[1].Trim() }
        elseif ($line -match '^\s*SSID\s*:\s*(.+)$') { $info.SSID = $matches[1].Trim() }
        elseif ($line -match '^\s*(?:AP\s+)?BSSID\s*:\s*(.+)$') { $info.BSSID = $matches[1].Trim() }
        elseif ($line -match '^\s*(?:Se.{1,6}al|Signal)\s*:\s*(\d+)\s*%') { $info.Signal = [int]$matches[1] }
        elseif ($line -match '^\s*Rssi\s*:\s*(-?\d+)') { $info.Rssi = [int]$matches[1] }
    }

    if ($null -eq $info.Signal -and $null -ne $info.Rssi) {
        $calc = 2 * ($info.Rssi + 100)
        if ($calc -lt 0) { $calc = 0 }
        if ($calc -gt 100) { $calc = 100 }
        $info.Signal = [int]$calc
    }

    $info.Connected = ($info.State -match 'conectado|connected') -and (-not [string]::IsNullOrWhiteSpace($info.SSID))

    # Obtener IPv4 y Gateway del adaptador fisico
    if ($info.Adapter) {
        try {
            $ipCfg = Get-NetIPConfiguration -InterfaceAlias $info.Adapter -ErrorAction SilentlyContinue | Select-Object -First 1
            if ($ipCfg) {
                $ipv4 = $ipCfg.IPv4Address | Where-Object { $_.IPAddress -notlike '169.254.*' } | Select-Object -First 1
                if ($ipv4) { $info.IPv4 = $ipv4.IPAddress }
                $gw = $ipCfg.IPv4DefaultGateway | Select-Object -First 1
                if ($gw) { $info.Gateway = $gw.NextHop }
            }
        } catch { }
    }

    $hasValidIp = (-not [string]::IsNullOrWhiteSpace($info.IPv4)) -and ($info.IPv4 -notlike '169.254.*')
    $info.LinkHealthy = ($info.Connected -and $hasValidIp -and (-not [string]::IsNullOrWhiteSpace($info.Gateway)))
    return $info
}

# --- 7. Listar redes visibles (ES/EN) ---
function Get-AvailableWiFiNetworks {
    $raw = netsh wlan show networks mode=bssid 2>$null | Out-String
    $map = @{}
    $currentSSID = $null
    $currentMaxSignal = -1
    $currentAuth = ""

    foreach ($line in ($raw -split "`r?`n")) {
        if ($line -match '^\s*SSID\s+\d+\s*:\s*(.*)$') {
            if ($null -ne $currentSSID -and $currentSSID.Trim() -ne '') {
                $clean = $currentSSID.Trim()
                if (-not $map.ContainsKey($clean) -or $currentMaxSignal -gt $map[$clean].Signal) {
                    $map[$clean] = [PSCustomObject]@{ SSID = $clean; Signal = $currentMaxSignal; Auth = $currentAuth }
                }
            }
            $currentSSID = $matches[1]
            $currentMaxSignal = -1
            $currentAuth = ""
        } elseif ($line -match '^\s*(?:Autenticaci.{1,8}n|Authentication)\s*:\s*(.+)$') {
            $currentAuth = $matches[1].Trim()
        } elseif ($line -match '(?:Signal|Se.{1,6}al)\s*:\s*(\d+)\s*%') {
            $sig = [int]$matches[1]
            if ($sig -gt $currentMaxSignal) { $currentMaxSignal = $sig }
        }
    }
    if ($null -ne $currentSSID -and $currentSSID.Trim() -ne '') {
        $clean = $currentSSID.Trim()
        if (-not $map.ContainsKey($clean) -or $currentMaxSignal -gt $map[$clean].Signal) {
            $map[$clean] = [PSCustomObject]@{ SSID = $clean; Signal = $currentMaxSignal; Auth = $currentAuth }
        }
    }

    $list = @()
    foreach ($k in $map.Keys) {
        $sigVal = if ($map[$k].Signal -lt 0) { 0 } else { $map[$k].Signal }
        $list += [PSCustomObject]@{ SSID = $k; Signal = $sigVal; Auth = $map[$k].Auth }
    }
    return ($list | Sort-Object Signal -Descending)
}

# --- 8. Perfil guardado ---
function Find-WiFiProfileName {
    param([string]$SSID)
    $raw = netsh wlan show profiles 2>$null | Out-String
    foreach ($line in ($raw -split "`r?`n")) {
        if ($line -match ':\s*(.+)$') {
            $prof = $matches[1].Trim()
            if ($prof -eq $SSID) { return $prof }
        }
    }
    return $null
}

# --- 9. Conectar y bloquear SSID ---
function Connect-ToSSID {
    param([string]$SSID, [switch]$Silent)

    $adapter = Get-WiFiAdapter
    $adapterName = if ($adapter) { $adapter.Name } else { "Wi-Fi" }

    $profileName = Find-WiFiProfileName -SSID $SSID
    if (-not $profileName) {
        if (-not $Silent) {
            Write-Log "No existe perfil guardado para '$SSID'. Conectate manualmente UNA vez desde el icono de Wi-Fi de Windows para crear el perfil y vuelve a intentarlo." "ERROR"
        }
        return $false
    }
    $script:TargetProfile = $profileName

    netsh wlan set autoconfig enabled=yes interface="$adapterName" 2>$null | Out-Null
    $out = netsh wlan connect name="$profileName" ssid="$SSID" interface="$adapterName" 2>&1
    Start-Sleep -Milliseconds 800

    $ok = $false
    for ($i = 0; $i -lt 8; $i++) {
        Start-Sleep -Milliseconds 700
        $cur = Get-CurrentWiFiInfo
        if ($cur.Connected -and $cur.SSID -eq $SSID) {
            $ok = $true
            break
        }
    }

    if ($ok) {
        netsh wlan set profileparameter name="$profileName" autoSwitch=no 2>$null | Out-Null
        netsh wlan set profileparameter name="$profileName" MACRandomization=disabled 2>$null | Out-Null
        if (-not $Silent) {
            Write-Log "Conectado a '$SSID' y perfil bloqueado (autoSwitch=no, MAC fija)." "SUCCESS"
        }
        return $true
    } else {
        if (-not $Silent) {
            Write-Log "No se pudo completar la conexion a '$SSID'." "ERROR"
        }
        return $false
    }
}

# --- 10. Optimizacion total: MT7921 + energia + VPN + Wi-Fi Sense ---
function Apply-SystemFixes {
    Write-Log "Aplicando optimizacion total para MediaTek MT7921, energia, VPN y Wi-Fi Sense..." "CYAN"

    # 10.1 PnPCapabilities = 24
    $classKey = "HKLM:\SYSTEM\CurrentControlSet\Control\Class\{4d36e972-e325-11ce-bfc1-08002be10318}"
    $adapterKey = $null
    Get-ChildItem -Path $classKey -ErrorAction SilentlyContinue | ForEach-Object {
        $desc = (Get-ItemProperty -Path $_.PSPath -Name 'DriverDesc' -ErrorAction SilentlyContinue).DriverDesc
        if ($desc -match 'MediaTek.*MT7921|Wireless|Wi-Fi|WLAN') {
            if (-not $adapterKey) { $adapterKey = $_.PSPath }
        }
    }
    if ($adapterKey) {
        try {
            New-ItemProperty -Path $adapterKey -Name 'PnPCapabilities' -Value 24 -PropertyType DWord -Force | Out-Null
            Write-Log "PnPCapabilities = 24 aplicado (ahorro de energia del adaptador deshabilitado)." "SUCCESS"
        } catch {
            Write-Log "No se pudo escribir PnPCapabilities: $($_.Exception.Message)" "WARN"
        }
    } else {
        Write-Log "No se localizo la clave de registro del adaptador inalambrico." "WARN"
    }

    # 10.2 Propiedades avanzadas del adaptador (dinamico ES/EN)
    $adapter = Get-WiFiAdapter
    if ($adapter) {
        try {
            $props = Get-NetAdapterAdvancedProperty -Name $adapter.Name -ErrorAction SilentlyContinue
            $changed = 0
            foreach ($p in $props) {
                $key = "$($p.DisplayName) $($p.RegistryKeyword)"
                $targetVal = $null

                if ($key -match '(?i)power.*save|ahorro.*energ|energy.*save|cam|eco') {
                    $targetVal = "Disabled"
                } elseif ($key -match '(?i)target.*wake|twt') {
                    $targetVal = "Disabled"
                } elseif ($key -match '(?i)u-apsd|apsd') {
                    $targetVal = "Disabled"
                } elseif ($key -match '(?i)mimo.*power|smps') {
                    $targetVal = "No SMPS"
                } elseif ($key -match '(?i)packet.*coalesc|coalesc') {
                    $targetVal = "Disabled"
                } elseif ($key -match '(?i)roam|itiner') {
                    $targetVal = "Lowest"
                }

                if ($targetVal) {
                    $validVals = @()
                    if ($p.ValidDisplayValues) { $validVals = $p.ValidDisplayValues }
                    elseif ($p.ValidRegistryValues) { $validVals = $p.ValidRegistryValues }

                    if ($validVals.Count -gt 0) {
                        $match = $validVals | Where-Object { $_ -match "(?i)^$([regex]::Escape($targetVal))" } | Select-Object -First 1
                        if (-not $match) {
                            if ($targetVal -eq "Lowest") { $match = $validVals | Where-Object { $_ -match '(?i)low|min|1|disable' } | Select-Object -First 1 }
                            elseif ($targetVal -eq "Disabled") { $match = $validVals | Where-Object { $_ -match '(?i)disab|off|none|0' } | Select-Object -First 1 }
                        }
                        if ($match -and $p.DisplayValue -ne $match) {
                            try {
                                Set-NetAdapterAdvancedProperty -Name $adapter.Name -DisplayName $p.DisplayName -DisplayValue $match -ErrorAction Stop
                                Write-Log "MT7921 propiedad '$($p.DisplayName)' -> '$match'." "SUCCESS"
                                $changed++
                            } catch { }
                        }
                    }
                }
            }
            if ($changed -eq 0) {
                Write-Log "Propiedades avanzadas del adaptador ya estaban en valores optimos o no son modificables." "INFO"
            }
        } catch {
            Write-Log "No se pudieron inspeccionar propiedades avanzadas: $($_.Exception.Message)" "WARN"
        }
    }

    # 10.3 Deshabilitar Wi-Fi Sense / hotspots OEM (evita saltos en redes abiertas)
    try {
        $wcmKey = 'HKLM:\SOFTWARE\Microsoft\WcmSvc\wifinetworkmanager\config'
        if (-not (Test-Path $wcmKey)) { New-Item -Path $wcmKey -Force | Out-Null }
        New-ItemProperty -Path $wcmKey -Name 'AutoConnectAllowedOEM' -Value 0 -PropertyType DWord -Force | Out-Null
        New-ItemProperty -Path $wcmKey -Name 'WiFiSenseAllowed' -Value 0 -PropertyType DWord -Force | Out-Null
        Write-Log "Wi-Fi Sense y AutoConnect OEM deshabilitados (evita secuestro por hotspots cercanos)." "SUCCESS"
    } catch {
        Write-Log "No se pudo deshabilitar Wi-Fi Sense/OEM: $($_.Exception.Message)" "WARN"
    }

    # 10.4 Plan de energia: maximo rendimiento inalambrico
    try {
        $subGroup = '19cbb8fa-5279-450e-9fac-8a3d5fedd0c1'
        $setting  = '12bbebe6-58d6-4636-95bb-3217ef867c1a'
        powercfg /setacvalueindex SCHEME_CURRENT $subGroup $setting 0 | Out-Null
        powercfg /setdcvalueindex SCHEME_CURRENT $subGroup $setting 0 | Out-Null
        powercfg /setactive SCHEME_CURRENT
        Write-Log "Plan de energia inalambrico fijado a maximo rendimiento (AC y bateria)." "SUCCESS"
    } catch {
        Write-Log "No se pudo ajustar el plan de energia: $($_.Exception.Message)" "WARN"
    }

    # 10.5 KeepAliveTime para VPN
    try {
        $tcpKey = 'HKLM:\SYSTEM\CurrentControlSet\Services\Tcpip\Parameters'
        Set-ItemProperty -Path $tcpKey -Name 'KeepAliveTime' -Value 300000 -Type DWord -Force -ErrorAction Stop
        Set-ItemProperty -Path $tcpKey -Name 'KeepAliveInterval' -Value 1000 -Type DWord -Force -ErrorAction Stop
        Write-Log "KeepAliveTime = 300000 ms y KeepAliveInterval = 1000 ms configurados para VPN." "SUCCESS"
    } catch {
        Write-Log "No se pudo configurar KeepAliveTime: $($_.Exception.Message)" "WARN"
    }

    # 10.6 Inicio rapido
    try {
        Set-ItemProperty -Path 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager\Power' -Name 'HiberbootEnabled' -Value 0 -Type DWord -Force -ErrorAction Stop
        Write-Log "Inicio rapido deshabilitado (HiberbootEnabled = 0)." "SUCCESS"
    } catch { }

    # 10.7 Servicio WLAN AutoConfig
    try {
        $svc = Get-Service -Name WlanSvc -ErrorAction Stop
        if ($svc.StartType -ne 'Automatic') { Set-Service -Name WlanSvc -StartupType Automatic }
        if ($svc.Status -ne 'Running') { Start-Service -Name WlanSvc }
        Write-Log "Servicio WLAN AutoConfig activo y en inicio automatico." "SUCCESS"
    } catch {
        Write-Log "No se pudo verificar WlanSvc: $($_.Exception.Message)" "WARN"
    }

    Write-Log "Optimizacion total aplicada. Reinicia el equipo cuando puedas para consolidar los cambios de registro." "INFO"
}

# --- 11. Reparacion profunda de red ---
function Invoke-DeepNetworkRepair {
    Write-Log "Ejecutando reparacion profunda de pila de red (Winsock, TCP/IP, DNS, ARP)..." "WARN"
    netsh winsock reset 2>$null | Out-Null
    netsh int ip reset 2>$null | Out-Null
    ipconfig /flushdns 2>$null | Out-Null
    arp -d * 2>$null | Out-Null
    Write-Log "Winsock, TCP/IP, cache DNS y tabla ARP restablecidos. Reinicia el equipo para completar." "SUCCESS"
}

# --- 12. Adaptadores VPN (TAP / DCO / Wintun / WireGuard) ---
function Get-VPNAdapters {
    return (Get-NetAdapter -ErrorAction SilentlyContinue | Where-Object {
        $_.InterfaceDescription -match 'TAP-Windows|OpenVPN|Wintun|WireGuard|DCO'
    })
}

function Get-ActiveVPNInterface {
    $vpn = Get-VPNAdapters | Where-Object { $_.Status -eq 'Up' } | Select-Object -First 1
    if ($vpn) { return $vpn }
    return $null
}

# --- 13. Diagnostico completo ---
function Invoke-FullDiagnostic {
    Write-Log "--- GENERANDO DIAGNOSTICO COMPLETO ---" "CYAN"
    $adapter = Get-WiFiAdapter
    if ($adapter) {
        Write-Log "Adaptador: $($adapter.Name) | Desc: $($adapter.InterfaceDescription) | Estado: $($adapter.Status) | Vel: $($adapter.LinkSpeed)" "INFO"
        try {
            $drv = Get-CimInstance Win32_PnPSignedDriver -ErrorAction SilentlyContinue | Where-Object { $_.DeviceName -eq $adapter.InterfaceDescription } | Select-Object -First 1
            if ($drv) {
                Write-Log "Driver Version: $($drv.DriverVersion) | Fecha: $($drv.DriverDate) | Proveedor: $($drv.DriverProviderName)" "INFO"
            }
        } catch { }
    } else {
        Write-Log "No se detecto adaptador Wi-Fi fisico." "ERROR"
    }

    $cur = Get-CurrentWiFiInfo
    Write-Log "Estado WLAN: Connected=$($cur.Connected) | LinkHealthy=$($cur.LinkHealthy) | SSID='$($cur.SSID)' | Senal=$($cur.Signal)% | RSSI=$($cur.Rssi) | BSSID=$($cur.BSSID)" "INFO"
    Write-Log "Red IP: IPv4='$($cur.IPv4)' | Gateway='$($cur.Gateway)'" "INFO"

    if ($script:TargetSSID) {
        $prof = Find-WiFiProfileName -SSID $script:TargetSSID
        Write-Log "SSID objetivo bloqueado en app: '$($script:TargetSSID)' | Perfil Windows: '$prof'" "INFO"
    }

    $vpnAdapters = Get-VPNAdapters
    if ($vpnAdapters) {
        foreach ($v in $vpnAdapters) {
            Write-Log "Adaptador VPN: $($v.Name) | Desc: $($v.InterfaceDescription) | Estado: $($v.Status)" "INFO"
        }
    } else {
        Write-Log "No hay adaptadores VPN virtuales detectados." "INFO"
    }

    $rawIf = (netsh wlan show interfaces 2>$null | Out-String).Trim()
    $script:LogHistory.Add("--- RAW netsh wlan show interfaces ---")
    foreach ($l in ($rawIf -split "`r?`n")) { $script:LogHistory.Add("  $l") }
    $script:LogHistory.Add("--- FIN DIAGNOSTICO ---")
    Write-Log "Diagnostico completo agregado al log. Pulsa 'Guardar Log' para exportarlo." "SUCCESS"
}

# --- 14. Guardar log (UTF-8 con BOM para evitar caracteres corruptos al abrir en Notepad) ---
function Save-LogFile {
    $dlg = New-Object System.Windows.Forms.SaveFileDialog
    $dlg.Title = "Guardar registro de Wi-Fi / VPN"
    $dlg.Filter = "Archivos de texto (*.txt)|*.txt|Todos los archivos (*.*)|*.*"
    $dlg.FileName = "WiFi-VPN_Log_$(Get-Date -Format 'yyyyMMdd_HHmmss').txt"
    if ($dlg.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) {
        try {
            $os = Get-CimInstance Win32_OperatingSystem -ErrorAction SilentlyContinue
            $header = @(
                "================================================================"
                " REPORTE WI-FI LOCK & VPN SHIELD v3.0"
                " Fecha: $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')"
                " Equipo: $env:COMPUTERNAME | Usuario: $env:USERNAME"
                " SO: $($os.Caption) (Build $($os.BuildNumber))"
                " SSID Objetivo: $script:TargetSSID"
                "================================================================"
                ""
            ) -join "`r`n"
            $utf8Bom = New-Object System.Text.UTF8Encoding($true)
            [System.IO.File]::WriteAllText($dlg.FileName, $header + ($script:LogHistory -join "`r`n"), $utf8Bom)
            Write-Log "Registro guardado correctamente en: $($dlg.FileName)" "SUCCESS"
        } catch {
            Write-Log "Error al guardar el archivo: $($_.Exception.Message)" "ERROR"
        }
    }
}

# --- 15. UI Estado ---
function Update-StatusUI {
    param([string]$MainText, [System.Drawing.Color]$MainColor, [string]$SubText = "")
    if ($script:StatusLabel) {
        $script:StatusLabel.Text = $MainText
        $script:StatusLabel.ForeColor = $MainColor
    }
    if ($script:SubStatusLabel) {
        $script:SubStatusLabel.Text = $SubText
    }
}

# --- 16. Prueba TCP rapida (no bloqueante) al Gateway o 1.1.1.1 ---
function Test-FastTcpProbe {
    param([string]$TargetHost, [int]$Port = 80, [int]$TimeoutMs = 600)
    if ([string]::IsNullOrWhiteSpace($TargetHost)) { return $false }
    $client = $null
    try {
        $client = New-Object System.Net.Sockets.TcpClient
        $iar = $client.BeginConnect($TargetHost, $Port, $null, $null)
        $wait = $iar.AsyncWaitHandle.WaitOne($TimeoutMs, $false)
        if ($wait -and $client.Connected) {
            $client.EndConnect($iar)
            return $true
        }
        return $false
    } catch {
        return $false
    } finally {
        if ($client) { try { $client.Close() } catch { } }
    }
}

# --- 17. Iniciar vigilancia fija ---
function Start-Monitoring {
    if (-not $script:TargetSSID) {
        Write-Log "Selecciona primero una red y pulsa 'Conectar y Bloquear'." "WARN"
        return
    }
    if ($script:Monitoring) { return }

    $script:Monitoring = $true
    $script:MonitorState = "Monitor"
    $script:Attempts = 0
    $script:LastConnected = $true
    $script:ConsecutiveWiFiFailures = 0

    $activeVpn = Get-ActiveVPNInterface
    if ($activeVpn) {
        $script:WasVPNUp = $true
        Write-Log "VPN activa detectada: '$($activeVpn.Name)' ($($activeVpn.InterfaceDescription)). No se hara ping ICMP al TAP; se monitoriza su estado de enlace." "CYAN"
    } else {
        $script:WasVPNUp = $false
        Write-Log "No hay VPN activa en este momento. El Wi-Fi se vigilara igualmente y no se produciran falsos errores de VPN." "INFO"
    }

    if (-not $script:Timer) {
        $script:Timer = New-Object System.Windows.Forms.Timer
        $script:Timer.Interval = 5000
        $script:Timer.Add_Tick({ Invoke-MonitorTick })
    }
    $script:Timer.Start()

    $script:BtnStart.Enabled = $false
    $script:BtnStop.Enabled = $true
    Write-Log "Vigilancia fija iniciada. Solo se permitira el SSID '$($script:TargetSSID)'." "SUCCESS"
    Update-StatusUI -MainText "$($script:IcoDot) VIGILANDO: $($script:TargetSSID)" -MainColor ([System.Drawing.Color]::FromArgb(34, 211, 238)) -SubText "Proteccion anti-caida Wi-Fi activa (VPN-safe)"
}

# --- 18. Tick del monitor (salud real Wi-Fi + estado VPN sin falsos positivos) ---
function Invoke-MonitorTick {
    if (-not $script:Monitoring) { return }

    # FASE 1: Esperando resultado de reconexion o reinicio
    if ($script:MonitorState -eq "WaitResult" -or $script:MonitorState -eq "WaitAfterRestart") {
        if ((Get-Date) -lt $script:WaitUntil) { return }
        $cur = Get-CurrentWiFiInfo
        if ($cur.Connected -and $cur.SSID -eq $script:TargetSSID -and $cur.LinkHealthy) {
            $script:Attempts = 0
            $script:ConsecutiveWiFiFailures = 0
            $script:MonitorState = "Monitor"
            $script:LastConnected = $true
            Write-Log "Conexion Wi-Fi restablecida y saludable en '$($script:TargetSSID)' (Senal: $($cur.Signal)%, IP: $($cur.IPv4))." "SUCCESS"
            Update-StatusUI -MainText "$($script:IcoDot) CONECTADO Y PROTEGIDO: $($cur.SSID)" -MainColor ([System.Drawing.Color]::FromArgb(52, 211, 153)) -SubText "Senal: $($cur.Signal)% | IP: $($cur.IPv4) | GW: $($cur.Gateway)"
            return
        }
        if ($script:MonitorState -eq "WaitAfterRestart") {
            $script:MonitorState = "Connecting"
        } elseif ($script:Attempts -lt 3) {
            $script:MonitorState = "Connecting"
        } else {
            Write-Log "Reintentos agotados. Reiniciando adaptador Wi-Fi como recuperacion..." "WARN"
            $adapter = Get-WiFiAdapter
            if ($adapter) {
                [System.Windows.Forms.Application]::DoEvents()
                try {
                    Restart-NetAdapter -Name $adapter.Name -Confirm:$false -ErrorAction Stop
                    Write-Log "Adaptador '$($adapter.Name)' reiniciado." "SUCCESS"
                } catch {
                    Write-Log "Fallo al reiniciar adaptador: $($_.Exception.Message)" "ERROR"
                }
            }
            $script:Attempts = 0
            $script:MonitorState = "WaitAfterRestart"
            $script:WaitUntil = (Get-Date).AddSeconds(6)
            return
        }
    }

    # FASE 2: Reconectando al SSID objetivo
    if ($script:MonitorState -eq "Connecting") {
        $script:Attempts++
        Write-Log "Intento de reconexion #$($script:Attempts) hacia '$($script:TargetSSID)'..." "CYAN"
        Connect-ToSSID -SSID $script:TargetSSID -Silent | Out-Null
        $script:MonitorState = "WaitResult"
        $script:WaitUntil = (Get-Date).AddSeconds(6)
        return
    }

    # FASE 3: Monitorizacion normal
    if ($script:MonitorState -eq "Monitor") {
        $cur = Get-CurrentWiFiInfo
        $wifiOk = ($cur.Connected -and $cur.SSID -eq $script:TargetSSID -and $cur.LinkHealthy)

        if (-not $wifiOk) {
            $script:ConsecutiveWiFiFailures++
            $actual = if ($cur.SSID) { $cur.SSID } else { "Desconectado" }
            Write-Log "Wi-Fi no saludable (SSID actual: '$actual', IP: '$($cur.IPv4)', GW: '$($cur.Gateway)'). Fallo #$($script:ConsecutiveWiFiFailures). Iniciando reconexion dirigida..." "ERROR"
            Update-StatusUI -MainText "$($script:IcoDot) RECONECTANDO A: $($script:TargetSSID)" -MainColor ([System.Drawing.Color]::FromArgb(251, 191, 36)) -SubText "Estado actual: $actual | IP: $($cur.IPv4)"
            $script:MonitorState = "Connecting"
            $script:Attempts = 0
            Invoke-MonitorTick
            return
        }

        # Wi-Fi OK
        $script:ConsecutiveWiFiFailures = 0
        if (-not $script:LastConnected) {
            Write-Log "Enlace Wi-Fi estable con '$($script:TargetSSID)' (Senal: $($cur.Signal)%)." "SUCCESS"
            $script:LastConnected = $true
        }

        # Comprobacion pasiva de salud TCP al Gateway (no bloquea ni fuerza Wi-Fi si falla)
        $tcpOk = Test-FastTcpProbe -TargetHost $cur.Gateway -Port 80 -TimeoutMs 500
        $tcpText = if ($tcpOk) { "TCP-GW:OK" } else { "TCP-GW:Timeout/ICMP-filtered" }

        # Estado de VPN (solo por estado de adaptador, nunca por ICMP al TAP)
        $activeVpn = Get-ActiveVPNInterface
        $vpnText = "VPN:Inactiva"
        if ($activeVpn) {
            $script:WasVPNUp = $true
            $vpnText = "VPN:ACTIVA ($($activeVpn.Name))"
        } else {
            if ($script:WasVPNUp) {
                $script:WasVPNUp = $false
                Write-Log "La VPN se desconecto (ningun adaptador TAP/DCO/Wintun en estado Up). El Wi-Fi sigue estable y protegido." "WARN"

                if ($script:ChkAutoVPN -and $script:ChkAutoVPN.Checked) {
                    if (((Get-Date) - $script:LastVPNRecovery).TotalSeconds -ge 60) {
                        $script:LastVPNRecovery = Get-Date
                        Write-Log "Intentando recuperacion automatica de servicios OpenVPN..." "CYAN"
                        foreach ($svcName in @('OpenVPNService', 'ovpnagent')) {
                            try {
                                $s = Get-Service -Name $svcName -ErrorAction SilentlyContinue
                                if ($s) {
                                    Restart-Service -Name $svcName -Force -ErrorAction Stop
                                    Write-Log "Servicio '$svcName' reiniciado." "SUCCESS"
                                }
                            } catch {
                                Write-Log "No se pudo reiniciar '$svcName': $($_.Exception.Message)" "WARN"
                            }
                        }
                    }
                }
            }
        }

        Update-StatusUI -MainText "$($script:IcoDot) CONECTADO Y PROTEGIDO: $($cur.SSID)" -MainColor ([System.Drawing.Color]::FromArgb(52, 211, 153)) -SubText "Senal: $($cur.Signal)% | IP: $($cur.IPv4) | $vpnText | $tcpText"
    }
}

# --- 19. Detener vigilancia ---
function Stop-Monitoring {
    $script:Monitoring = $false
    $script:MonitorState = "Idle"
    if ($script:Timer) { $script:Timer.Stop() }
    $script:BtnStart.Enabled = $true
    $script:BtnStop.Enabled = $false
    Write-Log "Vigilancia detenida. La conexion actual no se ha cortado." "INFO"
    Update-StatusUI -MainText "$($script:IcoDot) VIGILANCIA DETENIDA" -MainColor ([System.Drawing.Color]::FromArgb(156, 163, 175)) -SubText "Puedes desconectar manualmente cuando quieras"
}

# --- 20. Desconectar y liberar manualmente ---
function Disconnect-Manual {
    if ($script:Monitoring) { Stop-Monitoring }
    if ($script:TargetProfile) {
        netsh wlan set profileparameter name="$($script:TargetProfile)" autoSwitch=yes 2>$null | Out-Null
    }
    netsh wlan disconnect 2>$null | Out-Null
    Write-Log "Desconexion manual ejecutada. Perfil liberado (autoSwitch=yes)." "WARN"
    Update-StatusUI -MainText "$($script:IcoDot) DESCONECTADO MANUALMENTE" -MainColor ([System.Drawing.Color]::FromArgb(248, 113, 113)) -SubText "Red liberada por el usuario"
}

# =====================================================================
#  21. INTERFAZ GRAFICA FUTURISTA
# =====================================================================
$form = New-Object System.Windows.Forms.Form
$form.Text = "Wi-Fi Lock & VPN Shield v3.0 - Windows 11 26H2"
$form.Size = New-Object System.Drawing.Size(1060, 800)
$form.MinimumSize = New-Object System.Drawing.Size(980, 720)
$form.StartPosition = 'CenterScreen'
$form.BackColor = [System.Drawing.Color]::FromArgb(10, 14, 23)
$form.ForeColor = [System.Drawing.Color]::FromArgb(243, 244, 246)
$form.Font = New-Object System.Drawing.Font("Segoe UI", 9.5)

$root = New-Object System.Windows.Forms.TableLayoutPanel
$root.Dock = 'Fill'
$root.ColumnCount = 1
$root.RowCount = 5
$root.BackColor = [System.Drawing.Color]::FromArgb(10, 14, 23)
$root.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Absolute, 68)))
$root.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Absolute, 270)))
$root.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Absolute, 42)))
$root.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Percent, 100)))
$root.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Absolute, 30)))
$form.Controls.Add($root)

# ---------- Header ----------
$headerPanel = New-Object System.Windows.Forms.Panel
$headerPanel.Dock = 'Fill'
$headerPanel.BackColor = [System.Drawing.Color]::FromArgb(15, 23, 42)
$root.Controls.Add($headerPanel, 0, 0)

$accentBar = New-Object System.Windows.Forms.Panel
$accentBar.BackColor = [System.Drawing.Color]::FromArgb(6, 182, 212)
$accentBar.Width = 5
$accentBar.Dock = 'Left'
$headerPanel.Controls.Add($accentBar)

$lblTitle = New-Object System.Windows.Forms.Label
$lblTitle.Text = "WI-FI LOCK & VPN SHIELD v3.0"
$lblTitle.Font = New-Object System.Drawing.Font("Segoe UI", 14, [System.Drawing.FontStyle]::Bold)
$lblTitle.ForeColor = [System.Drawing.Color]::FromArgb(34, 211, 238)
$lblTitle.Location = New-Object System.Drawing.Point(20, 10)
$lblTitle.AutoSize = $true
$headerPanel.Controls.Add($lblTitle)

$lblSub = New-Object System.Windows.Forms.Label
$lblSub.Text = "Bloqueo fijo por SSID + Endurecimiento MediaTek MT7921 + OpenVPN Safe + Anti Wi-Fi Sense"
$lblSub.Font = New-Object System.Drawing.Font("Segoe UI", 9)
$lblSub.ForeColor = [System.Drawing.Color]::FromArgb(148, 163, 184)
$lblSub.Location = New-Object System.Drawing.Point(22, 40)
$lblSub.AutoSize = $true
$headerPanel.Controls.Add($lblSub)

# ---------- Main ----------
$mainPanel = New-Object System.Windows.Forms.Panel
$mainPanel.Dock = 'Fill'
$mainPanel.BackColor = [System.Drawing.Color]::FromArgb(10, 14, 23)
$mainPanel.Padding = New-Object System.Windows.Forms.Padding(12, 8, 12, 8)
$root.Controls.Add($mainPanel, 0, 1)

# Tarjeta izquierda: redes
$cardNet = New-Object System.Windows.Forms.Panel
$cardNet.Location = New-Object System.Drawing.Point(12, 8)
$cardNet.Size = New-Object System.Drawing.Size(600, 250)
$cardNet.BackColor = [System.Drawing.Color]::FromArgb(17, 24, 39)
$cardNet.Anchor = 'Top,Left'
$mainPanel.Controls.Add($cardNet)

$lblNetHeader = New-Object System.Windows.Forms.Label
$lblNetHeader.Text = "REDES WI-FI VISIBLES (selecciona tu red objetivo)"
$lblNetHeader.Font = New-Object System.Drawing.Font("Segoe UI", 8.5, [System.Drawing.FontStyle]::Bold)
$lblNetHeader.ForeColor = [System.Drawing.Color]::FromArgb(148, 163, 184)
$lblNetHeader.Location = New-Object System.Drawing.Point(14, 10)
$lblNetHeader.AutoSize = $true
$cardNet.Controls.Add($lblNetHeader)

$script:ListNetworks = New-Object System.Windows.Forms.ListBox
$script:ListNetworks.Location = New-Object System.Drawing.Point(14, 34)
$script:ListNetworks.Size = New-Object System.Drawing.Size(570, 170)
$script:ListNetworks.BackColor = [System.Drawing.Color]::FromArgb(10, 14, 23)
$script:ListNetworks.ForeColor = [System.Drawing.Color]::White
$script:ListNetworks.BorderStyle = [System.Windows.Forms.BorderStyle]::FixedSingle
$script:ListNetworks.DrawMode = [System.Windows.Forms.DrawMode]::OwnerDrawFixed
$script:ListNetworks.ItemHeight = 28
$cardNet.Controls.Add($script:ListNetworks)

$btnRefresh = New-Object System.Windows.Forms.Button
$btnRefresh.Text = "$($script:IcoRefresh) Refrescar Redes"
$btnRefresh.Location = New-Object System.Drawing.Point(14, 210)
$btnRefresh.Size = New-Object System.Drawing.Size(175, 30)
$btnRefresh.BackColor = [System.Drawing.Color]::FromArgb(30, 41, 59)
$btnRefresh.ForeColor = [System.Drawing.Color]::FromArgb(56, 189, 248)
$btnRefresh.FlatStyle = 'Flat'
$btnRefresh.FlatAppearance.BorderColor = [System.Drawing.Color]::FromArgb(56, 189, 248)
$btnRefresh.FlatAppearance.BorderSize = 1
$cardNet.Controls.Add($btnRefresh)

# Tarjeta derecha: controles
$cardCtrl = New-Object System.Windows.Forms.Panel
$cardCtrl.Location = New-Object System.Drawing.Point(625, 8)
$cardCtrl.Size = New-Object System.Drawing.Size(405, 250)
$cardCtrl.BackColor = [System.Drawing.Color]::FromArgb(17, 24, 39)
$cardCtrl.Anchor = 'Top,Left'
$mainPanel.Controls.Add($cardCtrl)

$lblCtrlHeader = New-Object System.Windows.Forms.Label
$lblCtrlHeader.Text = "CONTROL DE CONEXION Y PROTECCION"
$lblCtrlHeader.Font = New-Object System.Drawing.Font("Segoe UI", 8.5, [System.Drawing.FontStyle]::Bold)
$lblCtrlHeader.ForeColor = [System.Drawing.Color]::FromArgb(148, 163, 184)
$lblCtrlHeader.Location = New-Object System.Drawing.Point(14, 10)
$lblCtrlHeader.AutoSize = $true
$cardCtrl.Controls.Add($lblCtrlHeader)

$script:BtnConnect = New-Object System.Windows.Forms.Button
$script:BtnConnect.Text = "$($script:IcoOk) Conectar y Bloquear Red Seleccionada"
$script:BtnConnect.Location = New-Object System.Drawing.Point(14, 34)
$script:BtnConnect.Size = New-Object System.Drawing.Size(375, 34)
$script:BtnConnect.BackColor = [System.Drawing.Color]::FromArgb(16, 185, 129)
$script:BtnConnect.ForeColor = [System.Drawing.Color]::White
$script:BtnConnect.Font = New-Object System.Drawing.Font("Segoe UI", 9.5, [System.Drawing.FontStyle]::Bold)
$script:BtnConnect.FlatStyle = 'Flat'
$script:BtnConnect.FlatAppearance.BorderSize = 0
$cardCtrl.Controls.Add($script:BtnConnect)

$btnFixes = New-Object System.Windows.Forms.Button
$btnFixes.Text = "$($script:IcoGear) Optimizacion Total (MT7921 / VPN / Wi-Fi Sense)"
$btnFixes.Location = New-Object System.Drawing.Point(14, 74)
$btnFixes.Size = New-Object System.Drawing.Size(375, 32)
$btnFixes.BackColor = [System.Drawing.Color]::FromArgb(245, 158, 11)
$btnFixes.ForeColor = [System.Drawing.Color]::Black
$btnFixes.Font = New-Object System.Drawing.Font("Segoe UI", 9, [System.Drawing.FontStyle]::Bold)
$btnFixes.FlatStyle = 'Flat'
$btnFixes.FlatAppearance.BorderSize = 0
$cardCtrl.Controls.Add($btnFixes)

$btnDeep = New-Object System.Windows.Forms.Button
$btnDeep.Text = "$($script:IcoBolt) Reparacion Profunda Red (Winsock / DNS / ARP)"
$btnDeep.Location = New-Object System.Drawing.Point(14, 112)
$btnDeep.Size = New-Object System.Drawing.Size(375, 28)
$btnDeep.BackColor = [System.Drawing.Color]::FromArgb(51, 65, 85)
$btnDeep.ForeColor = [System.Drawing.Color]::FromArgb(226, 232, 240)
$btnDeep.FlatStyle = 'Flat'
$btnDeep.FlatAppearance.BorderSize = 0
$cardCtrl.Controls.Add($btnDeep)

$script:BtnStart = New-Object System.Windows.Forms.Button
$script:BtnStart.Text = "$($script:IcoPlay) Iniciar Vigilancia Fija"
$script:BtnStart.Location = New-Object System.Drawing.Point(14, 150)
$script:BtnStart.Size = New-Object System.Drawing.Size(183, 34)
$script:BtnStart.BackColor = [System.Drawing.Color]::FromArgb(6, 182, 212)
$script:BtnStart.ForeColor = [System.Drawing.Color]::Black
$script:BtnStart.Font = New-Object System.Drawing.Font("Segoe UI", 9, [System.Drawing.FontStyle]::Bold)
$script:BtnStart.FlatStyle = 'Flat'
$script:BtnStart.FlatAppearance.BorderSize = 0
$script:BtnStart.Enabled = $false
$cardCtrl.Controls.Add($script:BtnStart)

$script:BtnStop = New-Object System.Windows.Forms.Button
$script:BtnStop.Text = "$($script:IcoStop) Detener"
$script:BtnStop.Location = New-Object System.Drawing.Point(205, 150)
$script:BtnStop.Size = New-Object System.Drawing.Size(184, 34)
$script:BtnStop.BackColor = [System.Drawing.Color]::FromArgb(239, 68, 68)
$script:BtnStop.ForeColor = [System.Drawing.Color]::White
$script:BtnStop.Font = New-Object System.Drawing.Font("Segoe UI", 9, [System.Drawing.FontStyle]::Bold)
$script:BtnStop.FlatStyle = 'Flat'
$script:BtnStop.FlatAppearance.BorderSize = 0
$script:BtnStop.Enabled = $false
$cardCtrl.Controls.Add($script:BtnStop)

$script:ChkAutoVPN = New-Object System.Windows.Forms.CheckBox
$script:ChkAutoVPN.Text = "Auto-recuperar servicios OpenVPN si la VPN se desconecta"
$script:ChkAutoVPN.Checked = $true
$script:ChkAutoVPN.Location = New-Object System.Drawing.Point(14, 190)
$script:ChkAutoVPN.AutoSize = $true
$script:ChkAutoVPN.ForeColor = [System.Drawing.Color]::FromArgb(156, 163, 175)
$cardCtrl.Controls.Add($script:ChkAutoVPN)

$script:BtnDisconnect = New-Object System.Windows.Forms.Button
$script:BtnDisconnect.Text = "$($script:IcoX) Desconectar y Liberar Manualmente"
$script:BtnDisconnect.Location = New-Object System.Drawing.Point(14, 214)
$script:BtnDisconnect.Size = New-Object System.Drawing.Size(375, 28)
$script:BtnDisconnect.BackColor = [System.Drawing.Color]::FromArgb(30, 41, 59)
$script:BtnDisconnect.ForeColor = [System.Drawing.Color]::FromArgb(248, 113, 113)
$script:BtnDisconnect.FlatStyle = 'Flat'
$script:BtnDisconnect.FlatAppearance.BorderColor = [System.Drawing.Color]::FromArgb(248, 113, 113)
$script:BtnDisconnect.FlatAppearance.BorderSize = 1
$cardCtrl.Controls.Add($script:BtnDisconnect)

# ---------- Barra de herramientas del Log ----------
$logBar = New-Object System.Windows.Forms.Panel
$logBar.Dock = 'Fill'
$logBar.BackColor = [System.Drawing.Color]::FromArgb(17, 24, 39)
$logBar.Margin = New-Object System.Windows.Forms.Padding(12, 0, 12, 0)
$root.Controls.Add($logBar, 0, 2)

$lblLogTitle = New-Object System.Windows.Forms.Label
$lblLogTitle.Text = "REGISTRO DE EVENTOS EN TIEMPO REAL"
$lblLogTitle.Font = New-Object System.Drawing.Font("Segoe UI", 8.5, [System.Drawing.FontStyle]::Bold)
$lblLogTitle.ForeColor = [System.Drawing.Color]::FromArgb(34, 211, 238)
$lblLogTitle.Location = New-Object System.Drawing.Point(6, 11)
$lblLogTitle.AutoSize = $true
$logBar.Controls.Add($lblLogTitle)

$script:ChkAutoScroll = New-Object System.Windows.Forms.CheckBox
$script:ChkAutoScroll.Text = "Auto-scroll"
$script:ChkAutoScroll.Checked = $true
$script:ChkAutoScroll.Location = New-Object System.Drawing.Point(310, 10)
$script:ChkAutoScroll.AutoSize = $true
$script:ChkAutoScroll.ForeColor = [System.Drawing.Color]::FromArgb(156, 163, 175)
$logBar.Controls.Add($script:ChkAutoScroll)

$btnSaveLog = New-Object System.Windows.Forms.Button
$btnSaveLog.Text = "$($script:IcoSave) Guardar Log (.txt)"
$btnSaveLog.Size = New-Object System.Drawing.Size(160, 28)
$btnSaveLog.Location = New-Object System.Drawing.Point(500, 6)
$btnSaveLog.BackColor = [System.Drawing.Color]::FromArgb(16, 185, 129)
$btnSaveLog.ForeColor = [System.Drawing.Color]::White
$btnSaveLog.FlatStyle = 'Flat'
$btnSaveLog.FlatAppearance.BorderSize = 0
$btnSaveLog.Anchor = 'Top,Right'
$logBar.Controls.Add($btnSaveLog)

$btnCopyLog = New-Object System.Windows.Forms.Button
$btnCopyLog.Text = "$($script:IcoCopy) Copiar Log"
$btnCopyLog.Size = New-Object System.Drawing.Size(110, 28)
$btnCopyLog.Location = New-Object System.Drawing.Point(666, 6)
$btnCopyLog.BackColor = [System.Drawing.Color]::FromArgb(30, 41, 59)
$btnCopyLog.ForeColor = [System.Drawing.Color]::White
$btnCopyLog.FlatStyle = 'Flat'
$btnCopyLog.FlatAppearance.BorderSize = 0
$btnCopyLog.Anchor = 'Top,Right'
$logBar.Controls.Add($btnCopyLog)

$btnDiag = New-Object System.Windows.Forms.Button
$btnDiag.Text = "$($script:IcoInfo) Diagnostico Completo"
$btnDiag.Size = New-Object System.Drawing.Size(170, 28)
$btnDiag.Location = New-Object System.Drawing.Point(782, 6)
$btnDiag.BackColor = [System.Drawing.Color]::FromArgb(2, 132, 199)
$btnDiag.ForeColor = [System.Drawing.Color]::White
$btnDiag.FlatStyle = 'Flat'
$btnDiag.FlatAppearance.BorderSize = 0
$btnDiag.Anchor = 'Top,Right'
$logBar.Controls.Add($btnDiag)

$btnClearLog = New-Object System.Windows.Forms.Button
$btnClearLog.Text = "$($script:IcoX) Limpiar"
$btnClearLog.Size = New-Object System.Drawing.Size(90, 28)
$btnClearLog.Location = New-Object System.Drawing.Point(958, 6)
$btnClearLog.BackColor = [System.Drawing.Color]::FromArgb(51, 65, 85)
$btnClearLog.ForeColor = [System.Drawing.Color]::White
$btnClearLog.FlatStyle = 'Flat'
$btnClearLog.FlatAppearance.BorderSize = 0
$btnClearLog.Anchor = 'Top,Right'
$logBar.Controls.Add($btnClearLog)

# ---------- RichTextBox del Log ----------
$logContainer = New-Object System.Windows.Forms.Panel
$logContainer.Dock = 'Fill'
$logContainer.BackColor = [System.Drawing.Color]::FromArgb(7, 11, 18)
$logContainer.Padding = New-Object System.Windows.Forms.Padding(12, 0, 12, 6)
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

# ---------- Footer ----------
$footerPanel = New-Object System.Windows.Forms.Panel
$footerPanel.Dock = 'Fill'
$footerPanel.BackColor = [System.Drawing.Color]::FromArgb(15, 23, 42)
$root.Controls.Add($footerPanel, 0, 4)

$script:StatusLabel = New-Object System.Windows.Forms.Label
$script:StatusLabel.Text = "$($script:IcoDot) ESPERANDO SELECCION DE RED"
$script:StatusLabel.Font = New-Object System.Drawing.Font("Segoe UI", 9, [System.Drawing.FontStyle]::Bold)
$script:StatusLabel.ForeColor = [System.Drawing.Color]::FromArgb(148, 163, 184)
$script:StatusLabel.Location = New-Object System.Drawing.Point(14, 4)
$script:StatusLabel.AutoSize = $true
$footerPanel.Controls.Add($script:StatusLabel)

$script:SubStatusLabel = New-Object System.Windows.Forms.Label
$script:SubStatusLabel.Text = "1) Refresca  2) Selecciona tu Wi-Fi  3) Conecta y Bloquea  4) Optimizacion Total  5) Inicia Vigilancia"
$script:SubStatusLabel.Font = New-Object System.Drawing.Font("Segoe UI", 8.5)
$script:SubStatusLabel.ForeColor = [System.Drawing.Color]::FromArgb(100, 116, 139)
$script:SubStatusLabel.Location = New-Object System.Drawing.Point(380, 6)
$script:SubStatusLabel.AutoSize = $true
$footerPanel.Controls.Add($script:SubStatusLabel)

# =====================================================================
#  22. EVENTOS
# =====================================================================
$script:ListNetworks.Add_DrawItem({
    param($sender, $e)
    if ($e.Index -lt 0) { return }
    $item = $sender.Items[$e.Index]
    $isSelected = (($e.State -band [System.Windows.Forms.DrawItemState]::Selected) -ne 0)
    $bgColor = if ($isSelected) { [System.Drawing.Color]::FromArgb(14, 116, 144) } else { [System.Drawing.Color]::FromArgb(10, 14, 23) }
    $brushBg = New-Object System.Drawing.SolidBrush($bgColor)
    $e.Graphics.FillRectangle($brushBg, $e.Bounds)
    $brushBg.Dispose()

    $ssidFont = New-Object System.Drawing.Font("Segoe UI", 10, [System.Drawing.FontStyle]::Bold)
    $brushText = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(243, 244, 246))
    $e.Graphics.DrawString($item.SSID, $ssidFont, $brushText, ($e.Bounds.X + 12), ($e.Bounds.Y + 4))
    $ssidFont.Dispose()
    $brushText.Dispose()

    $sig = [int]$item.Signal
    $barX = $e.Bounds.X + 370
    $barY = $e.Bounds.Y + 8
    $barW = 120
    $barH = 12

    $brushTrack = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(30, 41, 59))
    $e.Graphics.FillRectangle($brushTrack, $barX, $barY, $barW, $barH)
    $brushTrack.Dispose()

    $sigColor = if ($sig -ge 70) { [System.Drawing.Color]::FromArgb(16, 185, 129) }
                elseif ($sig -ge 40) { [System.Drawing.Color]::FromArgb(245, 158, 11) }
                else { [System.Drawing.Color]::FromArgb(239, 68, 68) }
    $fillW = [int](($barW * $sig) / 100)
    if ($fillW -gt 0) {
        $brushFill = New-Object System.Drawing.SolidBrush($sigColor)
        $e.Graphics.FillRectangle($brushFill, $barX, $barY, $fillW, $barH)
        $brushFill.Dispose()
    }

    $pctFont = New-Object System.Drawing.Font("Consolas", 9.5, [System.Drawing.FontStyle]::Bold)
    $brushPct = New-Object System.Drawing.SolidBrush($sigColor)
    $e.Graphics.DrawString("$sig%", $pctFont, $brushPct, ($barX + $barW + 8), ($e.Bounds.Y + 4))
    $pctFont.Dispose()
    $brushPct.Dispose()
})

function Refresh-NetworkList {
    $script:ListNetworks.Items.Clear()
    $nets = Get-AvailableWiFiNetworks
    foreach ($n in $nets) {
        $script:ListNetworks.Items.Add($n) | Out-Null
    }
    Write-Log "Lista actualizada: $($nets.Count) red(es) visible(s)." "INFO"
}

$btnRefresh.Add_Click({ Refresh-NetworkList })

$script:BtnConnect.Add_Click({
    $sel = $script:ListNetworks.SelectedItem
    if (-not $sel) {
        Write-Log "Selecciona una red Wi-Fi de la lista primero." "WARN"
        return
    }
    $ssid = $sel.SSID
    $script:TargetSSID = $ssid
    Write-Log "Red objetivo seleccionada: '$ssid'" "CYAN"
    Update-StatusUI -MainText "$($script:IcoDot) CONECTANDO A: $ssid" -MainColor ([System.Drawing.Color]::FromArgb(245, 158, 11)) -SubText "Forzando perfil y bloqueo anti-salto..."

    $ok = Connect-ToSSID -SSID $ssid
    if ($ok) {
        $script:BtnStart.Enabled = $true
        $cur = Get-CurrentWiFiInfo
        Update-StatusUI -MainText "$($script:IcoDot) CONECTADO Y BLOQUEADO: $ssid" -MainColor ([System.Drawing.Color]::FromArgb(52, 211, 153)) -SubText "Senal: $($cur.Signal)% | IP: $($cur.IPv4) | Listo para iniciar vigilancia fija"
    } else {
        Update-StatusUI -MainText "$($script:IcoDot) ERROR AL CONECTAR: $ssid" -MainColor ([System.Drawing.Color]::FromArgb(248, 113, 113)) -SubText "Revisa el log o crea el perfil manualmente una vez"
    }
})

$btnFixes.Add_Click({ Apply-SystemFixes })
$btnDeep.Add_Click({ Invoke-DeepNetworkRepair })
$script:BtnStart.Add_Click({ Start-Monitoring })
$script:BtnStop.Add_Click({ Stop-Monitoring })
$script:BtnDisconnect.Add_Click({ Disconnect-Manual })
$btnDiag.Add_Click({ Invoke-FullDiagnostic })
$btnSaveLog.Add_Click({ Save-LogFile })
$btnCopyLog.Add_Click({
    if ($script:LogBox.TextLength -gt 0) {
        [System.Windows.Forms.Clipboard]::SetText($script:LogHistory -join "`r`n")
        Write-Log "Registro copiado al portapapeles." "SUCCESS"
    }
})
$btnClearLog.Add_Click({
    $script:LogBox.Clear()
    $script:LogHistory.Clear()
    Write-Log "Registro limpiado." "INFO"
})

$script:ListNetworks.Add_SelectedIndexChanged({
    $sel = $script:ListNetworks.SelectedItem
    if ($sel) {
        $script:SubStatusLabel.Text = "Red seleccionada: '$($sel.SSID)' ($($sel.Signal)%) - Pulsa 'Conectar y Bloquear'"
    }
})

$form.Add_FormClosing({
    if ($script:Timer) { $script:Timer.Stop(); $script:Timer.Dispose() }
})

# --- 23. Arranque ---
$form.Add_Shown({
    Write-Log "=== WI-FI LOCK & VPN SHIELD v3.0 INICIADO ===" "CYAN"
    $ad = Get-WiFiAdapter
    if ($ad) { Write-Log "Adaptador detectado: $($ad.InterfaceDescription)" "INFO" }
    Refresh-NetworkList
    Write-Log "Flujo recomendado: 1) Refrescar  2) Seleccionar red  3) Conectar y Bloquear  4) Optimizacion Total  5) Iniciar Vigilancia Fija." "INFO"
    Write-Log "v3.0 elimina los falsos fallos de VPN (no hace ping ICMP al TAP) y corrige la lectura de Senal y acentos." "INFO"
})

[System.Windows.Forms.Application]::EnableVisualStyles()
[System.Windows.Forms.Application]::Run($form)