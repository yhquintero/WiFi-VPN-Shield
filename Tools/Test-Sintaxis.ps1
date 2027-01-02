<#
.SYNOPSIS
    Comprueba la codificación y la sintaxis de todos los scripts del repositorio.

.DESCRIPTION
    Un BOM UTF-8 duplicado (o ausente) rompe el arranque de un .ps1: PowerShell
    consume el primer BOM y el segundo queda como carácter U+FEFF antes de `<#`,
    por lo que el bloque de ayuda se interpreta como código y el error aparece en
    mitad de la descripción. Este script verifica, para cada archivo .ps1:

      1. Que exista exactamente un BOM UTF-8 al inicio.
      2. Que no haya caracteres U+FEFF sueltos dentro del archivo.
      3. Que el archivo se decodifique como UTF-8 válido.
      4. Que el parser real de PowerShell no devuelva errores de sintaxis.

    No ejecuta los scripts ni necesita permisos de administrador.

.PARAMETER Ruta
    Carpeta o archivo a comprobar. Por defecto, el repositorio completo.

.EXAMPLE
    .\Tools\Test-Sintaxis.ps1

.EXAMPLE
    .\Tools\Test-Sintaxis.ps1 -Ruta .\WiFi-VPN-Shield-v4.ps1
#>

#Requires -Version 5.1

[CmdletBinding()]
param(
    [string]$Ruta = ""
)

Set-StrictMode -Version 1.0
$ErrorActionPreference = "Stop"

$repoRoot = Split-Path -Parent $PSScriptRoot
if ([string]::IsNullOrWhiteSpace($Ruta)) {
    $Ruta = $repoRoot
}

function Test-ArchivoScript {
    param([string]$Path)

    $problems = New-Object System.Collections.Generic.List[string]
    $bytes = [System.IO.File]::ReadAllBytes($Path)

    # 1. BOM UTF-8 exacto
    $bomIndex = 0
    $bomCount = 0
    while (($bomIndex + 2) -lt $bytes.Length -and
           $bytes[$bomIndex] -eq 0xEF -and $bytes[$bomIndex + 1] -eq 0xBB -and $bytes[$bomIndex + 2] -eq 0xBF) {
        $bomCount++
        $bomIndex += 3
    }
    if ($bomCount -eq 0) {
        [void]$problems.Add("Falta el BOM UTF-8 al inicio (PowerShell 5.1 leería los acentos como ANSI).")
    }
    elseif ($bomCount -gt 1) {
        [void]$problems.Add("BOM UTF-8 duplicado ($bomCount veces): el segundo U+FEFF se interpreta como código y rompe el bloque de comentarios.")
    }

    # 2 y 3. Decodificación estricta y caracteres U+FEFF internos
    $text = ""
    try {
        $strictUtf8 = New-Object System.Text.UTF8Encoding($false, $true)
        $text = $strictUtf8.GetString($bytes, $bomIndex, $bytes.Length - $bomIndex)
    }
    catch {
        [void]$problems.Add("El archivo no es UTF-8 válido: $($_.Exception.Message)")
    }
    if (-not [string]::IsNullOrEmpty($text)) {
        $strayCount = ([regex]::Matches($text, [string][char]0xFEFF)).Count
        if ($strayCount -gt 0) {
            [void]$problems.Add("Contiene $strayCount carácter(es) U+FEFF dentro del texto.")
        }
    }

    # 4. Parser real de PowerShell
    $tokens = $null
    $parseErrors = $null
    try {
        $null = [System.Management.Automation.Language.Parser]::ParseFile($Path, [ref]$tokens, [ref]$parseErrors)
    }
    catch {
        [void]$problems.Add("El parser no pudo abrir el archivo: $($_.Exception.Message)")
    }
    if ($null -ne $parseErrors -and $parseErrors.Count -gt 0) {
        foreach ($parseError in $parseErrors) {
            $lineText = ""
            try { $lineText = [System.IO.File]::ReadAllLines($Path)[$parseError.Extent.StartLineNumber - 1].Trim() } catch { }
            [void]$problems.Add(("Error de sintaxis en linea {0}, columna {1}: {2} | {3}" -f
                $parseError.Extent.StartLineNumber, $parseError.Extent.StartColumnNumber,
                $parseError.Message, $lineText))
        }
    }

    return [pscustomobject]@{
        Path = $Path
        Problems = $problems.ToArray()
        Ok = ($problems.Count -eq 0)
    }
}

Write-Host "Comprobacion de scripts PowerShell" -ForegroundColor White
Write-Host "Ruta: $Ruta" -ForegroundColor DarkGray
Write-Host ("PowerShell: {0}" -f $PSVersionTable.PSVersion) -ForegroundColor DarkGray
Write-Host ""

$targets = @()
if (Test-Path -LiteralPath $Ruta -PathType Container) {
    $targets = @(Get-ChildItem -LiteralPath $Ruta -Recurse -File -Filter '*.ps1' |
        Where-Object { $_.FullName -notmatch '[\\/]\.git[\\/]' } | Sort-Object FullName)
}
elseif (Test-Path -LiteralPath $Ruta -PathType Leaf) {
    $targets = @(Get-Item -LiteralPath $Ruta)
}
else {
    Write-Host "No existe la ruta indicada: $Ruta" -ForegroundColor Red
    exit 2
}

if ($targets.Count -eq 0) {
    Write-Host "No se encontraron archivos .ps1." -ForegroundColor Yellow
    exit 2
}

$failed = 0
foreach ($target in $targets) {
    $relative = $target.FullName
    if ($target.FullName.StartsWith($repoRoot, [System.StringComparison]::OrdinalIgnoreCase)) {
        $relative = $target.FullName.Substring($repoRoot.Length).TrimStart('\', '/')
    }
    $result = Test-ArchivoScript -Path $target.FullName
    if ($result.Ok) {
        Write-Host ("[OK]    {0}" -f $relative) -ForegroundColor Green
    }
    else {
        $failed++
        Write-Host ("[ERROR] {0}" -f $relative) -ForegroundColor Red
        foreach ($problem in $result.Problems) {
            Write-Host ("        - " + $problem) -ForegroundColor Yellow
        }
    }
}

Write-Host ""
if ($failed -eq 0) {
    Write-Host ("Correcto: {0} archivo(s) verificados." -f $targets.Count) -ForegroundColor Green
    exit 0
}

Write-Host ("Fallaron {0} de {1} archivo(s)." -f $failed, $targets.Count) -ForegroundColor Red
exit 1
