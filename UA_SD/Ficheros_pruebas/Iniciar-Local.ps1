<#
 Iniciar-Local.ps1 - Arranca la practica en LOCAL (sin Railway), un modulo por ventana de PowerShell.

 Uso, desde UA_SD (cada orden abre una ventana nueva):
   powershell -ExecutionPolicy Bypass -File .\Ficheros_pruebas\Iniciar-Local.ps1 -Modulo base -Compilar
   ... -Modulo monitor -Id WS-01 -PuertoEngine 6000
   ... -Modulo engine  -Id WS-01 -PuertoEngine 6000     (cuando el Monitor diga MONITOR_READY)
   ... -Modulo fo -Id OP-01 -PuertoWeb 8090             (abre http://localhost:8090)
   ... -Modulo wmw -ApiKey <OPENWEATHER_API_KEY>
#>
param(
  [Parameter(Mandatory = $true)][ValidateSet('base', 'monitor', 'engine', 'fo', 'wmw')][string]$Modulo,
  [string]$Id = '',
  [int]$PuertoEngine = 6000,
  [int]$PuertoWeb = 8090,
  [switch]$Compilar,
  [string]$ApiKey = '',
  [string]$TokenSecret = 'secreto-local-wm',
  [string]$AdminKey = 'admin-local',
  [string]$Kafka = 'localhost:9092'
)
$ErrorActionPreference = 'Continue'
$CentralPort = 5000; $RegistryPort = 8443; $WebPort = 8080; $pw = 'changeit'

$root = (Get-Location).Path
if (-not (Test-Path (Join-Path $root 'pom.xml'))) {
  $p = Split-Path -Parent $PSScriptRoot
  if (Test-Path (Join-Path $p 'pom.xml')) { $root = $p }
}
if (-not (Test-Path (Join-Path $root 'pom.xml'))) { Write-Host 'Ejecuta el script desde UA_SD (donde esta pom.xml).' -ForegroundColor Red; exit 2 }
Set-Location $root
$certs = Join-Path $root 'certs'
$cp = "$root\target\classes;$root\target\dependency\*"

# Argumentos de java ya entrecomillados (PowerShell rompe -Dnombre.con.puntos si no van entre comillas)
$q = '"'
$jvm = "${q}-Dorg.slf4j.simpleLogger.defaultLogLevel=warn${q}"
$java = "java $jvm -cp ${q}$cp${q}"

# Cada modulo se ejecuta desde un .ps1 temporal: evita problemas de comillas al abrir la ventana
function Abrir([string]$titulo, [string[]]$lineas) {
  $dir = Join-Path $root 'target\wm-local'
  New-Item -ItemType Directory -Path $dir -Force | Out-Null
  $f = Join-Path $dir (($titulo -replace '[^A-Za-z0-9_-]', '_') + '.ps1')
  $texto = @("`$Host.UI.RawUI.WindowTitle = '$titulo'", "Set-Location '$root'") + $lineas
  [IO.File]::WriteAllText($f, ($texto -join "`r`n"), (New-Object Text.UTF8Encoding($true)))
  Start-Process powershell -ArgumentList '-NoExit', '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$f`""
  Write-Host "  Ventana abierta: $titulo" -ForegroundColor Green
}
function Necesito([string]$id) {
  if (-not $id) { Write-Host 'Falta -Id (por ejemplo -Id WS-01).' -ForegroundColor Red; exit 2 }
}
function Clase([string]$nombre) {
  if (-not (Test-Path "$root\target\classes\$nombre.class")) {
    Write-Host "No existe la clase $nombre en target\classes. Compila con -Modulo base -Compilar." -ForegroundColor Red; exit 2
  }
}
$envSeg = @("`$env:TOKEN_SECRET = '$TokenSecret'", "`$env:ADMIN_KEY = '$AdminKey'")

switch ($Modulo) {

  'base' {
    if ($Compilar -or -not (Test-Path "$root\target\classes\WM_Central.class")) {
      Write-Host 'Compilando...'
      & .\mvnw.cmd clean package -DskipTests dependency:copy-dependencies "-DoutputDirectory=target/dependency" | Out-Null
      if ($LASTEXITCODE -ne 0) { Write-Host 'La compilacion ha fallado.' -ForegroundColor Red; exit 1 }
    }
    $st = "$(docker ps --filter 'name=broker' --format '{{.Status}}' 2>$null)"
    if ($st -notlike 'Up*') {
      Write-Host 'Arrancando Kafka...'
      & docker compose -f .\kafka\compose.yml up -d broker 2>&1 | Out-Null
      Start-Sleep -Seconds 12
    }
    foreach ($t in 'wm.watering.requests', 'wm.fo.queries', 'wm.station.commands', 'wm.station.telemetry', 'wm.station.results', 'wm.fo.OP-01.events', 'wm.fo.OP-02.events') {
      & docker exec broker /opt/kafka/bin/kafka-topics.sh --bootstrap-server broker:29092 --create --if-not-exists --topic $t --partitions 1 --replication-factor 1 2>&1 | Out-Null
    }
    if (-not (Test-Path "$certs\central-keystore.p12")) {
      New-Item -ItemType Directory -Path $certs -Force | Out-Null
      & keytool -genkeypair -alias central -keyalg RSA -keysize 2048 -validity 365 -storetype PKCS12 -keystore "$certs\central-keystore.p12" -storepass $pw -keypass $pw -dname 'CN=localhost, O=UA, C=ES' -ext 'SAN=dns:localhost,ip:127.0.0.1' 2>&1 | Out-Null
      & keytool -exportcert -alias central -keystore "$certs\central-keystore.p12" -storepass $pw -file "$certs\central.cer" 2>&1 | Out-Null
      & keytool -importcert -alias central -file "$certs\central.cer" -keystore "$certs\monitor-truststore.p12" -storetype PKCS12 -storepass $pw -noprompt 2>&1 | Out-Null
      Write-Host '  Certificado de Central creado en certs\'
    }
    if (-not (Test-Path "$certs\registry-truststore.p12")) {
      & keytool -importcert -alias registry -file "$root\src\WM_Registry\certs\cert.pem" -keystore "$certs\registry-truststore.p12" -storetype PKCS12 -storepass $pw -noprompt 2>&1 | Out-Null
    }
    Abrir 'WM Registry' ($envSeg + @("Set-Location '$root\src\WM_Registry'", 'node server.js'))
    Start-Sleep -Seconds 2
    Abrir 'WM Central' ($envSeg + @(
      "`$env:TLS_KEYSTORE = '$certs\central-keystore.p12'",
      "`$env:TLS_KEYSTORE_PASSWORD = '$pw'",
      "$java WM_Central $CentralPort $Kafka"))
    Write-Host ''
    Write-Host "Panel de Central: http://localhost:$WebPort   Altas: http://localhost:$WebPort/altas   Auditoria: http://localhost:$WebPort/api/audit"
  }

  'monitor' {
    Necesito $Id
    Clase 'WM_WS_M'
    $f = "$root\credencial-$Id.txt"
    $cred = 'x'
    if (Test-Path $f) { $c = (Get-Content $f -Raw).Trim(); if ($c) { $cred = $c } }
    $ts = "${q}-Djavax.net.ssl.trustStore=$certs\registry-truststore.p12${q} ${q}-Djavax.net.ssl.trustStorePassword=$pw${q} ${q}-Djavax.net.ssl.trustStoreType=PKCS12${q}"
    Abrir "Monitor $Id" @(
      "`$env:TLS_TRUSTSTORE = '$certs\monitor-truststore.p12'",
      "`$env:TLS_TRUSTSTORE_PASSWORD = '$pw'",
      "java $jvm $ts -cp ${q}$cp${q} WM_WS_M $PuertoEngine localhost $CentralPort $Id $cred https://localhost:$RegistryPort")
    Write-Host '  En su menu: 1 (alta, solo la primera vez) y 2 (autenticarse). Espera a ver MONITOR_READY.'
  }

  'engine' {
    Necesito $Id
    Clase 'WM_WS_E'
    Abrir "Engine $Id" @("$java WM_WS_E localhost $PuertoEngine $Id $Kafka")
  }

  'fo' {
    Necesito $Id
    Clase 'WM_FO'
    Abrir "FO $Id" @(
      "`$env:CENTRAL_URL = 'http://localhost:$WebPort'",
      "`$env:FO_WEB_PORT = '$PuertoWeb'",
      "$java WM_FO $Kafka $Id")
    Start-Sleep -Seconds 8
    Start-Process "http://localhost:$PuertoWeb"
  }

  'wmw' {
    Clase 'WM_WMW'
    if ($ApiKey) { $k = $ApiKey } else { $k = $env:OPENWEATHER_API_KEY }
    if (-not $k) { Write-Host 'Pasa -ApiKey <clave de OpenWeather> o define OPENWEATHER_API_KEY.' -ForegroundColor Red; exit 2 }
    Abrir 'WMW clima' @("`$env:OPENWEATHER_API_KEY = '$k'", "$java WM_WMW ciudades.properties http://localhost:$WebPort")
  }
}
