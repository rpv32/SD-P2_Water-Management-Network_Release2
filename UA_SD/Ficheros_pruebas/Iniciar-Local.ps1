<#
 Iniciar-Local.ps1 - Arranca la practica en LOCAL (sin Railway), un modulo por ventana de PowerShell.

 Uso, desde UA_SD (cada orden abre una ventana nueva):
   powershell -ExecutionPolicy Bypass -File .\Ficheros_pruebas\Iniciar-Local.ps1 -Modulo base -Compilar
   ... -Modulo monitor -Id WS-01 -PuertoEngine 6000
   ... -Modulo engine  -Id WS-01 -PuertoEngine 6000     (cuando el Monitor diga MONITOR_READY)
   ... -Modulo fo -Id OP-01 -PuertoWeb 8090             (abre http://localhost:8090)
   ... -Modulo wmw -ApiKey <OPENWEATHER_API_KEY>
 El modulo base prepara solo lo que falta: keytool, certificados y dependencias del Registry (npm ci).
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
$regDir = Join-Path $root 'src\WM_Registry'
$cp = "$root\target\classes;$root\target\dependency\*"

# Argumentos de java ya entrecomillados (PowerShell rompe -Dnombre.con.puntos si no van entre comillas)
$q = '"'
$jvm = "${q}-Dorg.slf4j.simpleLogger.defaultLogLevel=warn${q}"
$java = "java $jvm -cp ${q}$cp${q}"

function Fallo([string]$m) { Write-Host "ERROR: $m" -ForegroundColor Red; exit 2 }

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
  if (-not $id) { Fallo 'Falta -Id (por ejemplo -Id WS-01).' }
}
function Clase([string]$nombre) {
  if (-not (Test-Path "$root\target\classes\$nombre.class")) {
    Fallo "No existe la clase $nombre en target\classes. Compila con -Modulo base -Compilar."
  }
}

# keytool no siempre esta en el PATH (en los PCs del laboratorio suele faltar): lo buscamos
function Buscar-Keytool {
  $c = Get-Command keytool -ErrorAction SilentlyContinue
  if ($c) { return $c.Source }
  $candidatos = @()
  if ($env:JAVA_HOME) { $candidatos += (Join-Path $env:JAVA_HOME 'bin\keytool.exe') }
  $j = Get-Command java -ErrorAction SilentlyContinue
  if ($j) { $candidatos += (Join-Path (Split-Path -Parent $j.Source) 'keytool.exe') }
  foreach ($base in 'C:\Program Files\Java', 'C:\Program Files\Eclipse Adoptium', 'C:\Program Files\Microsoft', 'C:\Program Files\Amazon Corretto', 'C:\Program Files\Zulu', 'C:\Program Files (x86)\Java') {
    if (Test-Path $base) {
      Get-ChildItem $base -Directory -ErrorAction SilentlyContinue | ForEach-Object { $candidatos += (Join-Path $_.FullName 'bin\keytool.exe') }
    }
  }
  foreach ($k in $candidatos) { if ($k -and (Test-Path $k)) { return $k } }
  return $null
}
# openssl solo hace falta si faltan key.pem y cert.pem del Registry (viene con Git for Windows)
function Buscar-Openssl {
  $c = Get-Command openssl -ErrorAction SilentlyContinue
  if ($c) { return $c.Source }
  foreach ($k in 'C:\Program Files\Git\usr\bin\openssl.exe', 'C:\Program Files\Git\mingw64\bin\openssl.exe', 'C:\Program Files (x86)\Git\usr\bin\openssl.exe') {
    if (Test-Path $k) { return $k }
  }
  return $null
}
$envSeg = @("`$env:TOKEN_SECRET = '$TokenSecret'", "`$env:ADMIN_KEY = '$AdminKey'")

switch ($Modulo) {

  'base' {
    foreach ($cmd in 'java', 'node', 'docker') {
      if (-not (Get-Command $cmd -ErrorAction SilentlyContinue)) { Fallo "No se encuentra '$cmd' en el PATH." }
    }
    $keytool = Buscar-Keytool
    if (-not $keytool) { Fallo 'No encuentro keytool (viene con el JDK). Instala un JDK 17 o define JAVA_HOME.' }
    Write-Host "  keytool: $keytool"

    if ($Compilar -or -not (Test-Path "$root\target\classes\WM_Central.class")) {
      Write-Host 'Compilando...'
      & .\mvnw.cmd clean package -DskipTests dependency:copy-dependencies "-DoutputDirectory=target/dependency" | Out-Null
      if ($LASTEXITCODE -ne 0) { Fallo 'La compilacion ha fallado.' }
    }

    # Dependencias del Registry
    if (-not (Test-Path "$regDir\node_modules\express")) {
      Write-Host 'Instalando dependencias del Registry (npm ci, necesita internet)...'
      Push-Location $regDir
      & cmd.exe /c 'npm ci' 2>&1 | Out-Null
      Pop-Location
      if (-not (Test-Path "$regDir\node_modules\express")) { Fallo 'npm ci ha fallado. Ejecutalo a mano en src\WM_Registry y revisa el error.' }
    }

    # Certificado HTTPS del Registry (PEM)
    if (-not (Test-Path "$regDir\certs\key.pem") -or -not (Test-Path "$regDir\certs\cert.pem")) {
      $openssl = Buscar-Openssl
      if (-not $openssl) { Fallo 'Faltan src\WM_Registry\certs\key.pem y cert.pem y no encuentro openssl (viene con Git for Windows). Copia esa carpeta desde tu otro PC.' }
      New-Item -ItemType Directory -Path "$regDir\certs" -Force | Out-Null
      & $openssl req -x509 -newkey rsa:2048 -nodes -keyout "$regDir\certs\key.pem" -out "$regDir\certs\cert.pem" -days 365 -subj '/CN=localhost' -addext 'subjectAltName=DNS:localhost,IP:127.0.0.1' 2>&1 | Out-Null
      if (-not (Test-Path "$regDir\certs\cert.pem")) { Fallo 'No se pudo generar el certificado del Registry con openssl.' }
      Write-Host '  Certificado del Registry creado en src\WM_Registry\certs\'
    }

    # Kafka
    $st = "$(docker ps --filter 'name=broker' --format '{{.Status}}' 2>$null)"
    if ($st -notlike 'Up*') {
      Write-Host 'Arrancando Kafka...'
      & docker compose -f .\kafka\compose.yml up -d broker 2>&1 | Out-Null
      Start-Sleep -Seconds 12
      $st = "$(docker ps --filter 'name=broker' --format '{{.Status}}' 2>$null)"
      if ($st -notlike 'Up*') { Fallo 'Kafka no arranca. Abre Docker Desktop y repite.' }
    }
    foreach ($t in 'wm.watering.requests', 'wm.fo.queries', 'wm.station.commands', 'wm.station.telemetry', 'wm.station.results', 'wm.fo.OP-01.events', 'wm.fo.OP-02.events') {
      & docker exec broker /opt/kafka/bin/kafka-topics.sh --bootstrap-server broker:29092 --create --if-not-exists --topic $t --partitions 1 --replication-factor 1 2>&1 | Out-Null
    }

    # Certificados de Central y almacenes de confianza (carpeta certs\, no se sube a GitHub)
    New-Item -ItemType Directory -Path $certs -Force | Out-Null
    if (-not (Test-Path "$certs\central-keystore.p12") -or -not (Test-Path "$certs\monitor-truststore.p12")) {
      Remove-Item "$certs\central-keystore.p12", "$certs\central.cer", "$certs\monitor-truststore.p12" -ErrorAction SilentlyContinue
      & $keytool -genkeypair -alias central -keyalg RSA -keysize 2048 -validity 365 -storetype PKCS12 -keystore "$certs\central-keystore.p12" -storepass $pw -keypass $pw -dname 'CN=localhost, O=UA, C=ES' -ext 'SAN=dns:localhost,ip:127.0.0.1' 2>&1 | Out-Null
      & $keytool -exportcert -alias central -keystore "$certs\central-keystore.p12" -storepass $pw -file "$certs\central.cer" 2>&1 | Out-Null
      & $keytool -importcert -alias central -file "$certs\central.cer" -keystore "$certs\monitor-truststore.p12" -storetype PKCS12 -storepass $pw -noprompt 2>&1 | Out-Null
      Write-Host '  Certificado de Central creado en certs\'
    }
    # El truststore del Registry se rehace siempre: asi coincide con el cert.pem actual
    Remove-Item "$certs\registry-truststore.p12" -ErrorAction SilentlyContinue
    & $keytool -importcert -alias registry -file "$regDir\certs\cert.pem" -keystore "$certs\registry-truststore.p12" -storetype PKCS12 -storepass $pw -noprompt 2>&1 | Out-Null
    foreach ($f in 'central-keystore.p12', 'monitor-truststore.p12', 'registry-truststore.p12') {
      if (-not (Test-Path "$certs\$f")) { Fallo "No se ha podido crear certs\$f. No se abre nada hasta arreglarlo." }
    }

    Abrir 'WM Registry' ($envSeg + @("Set-Location '$regDir'", 'node server.js'))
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
    foreach ($f in 'monitor-truststore.p12', 'registry-truststore.p12') {
      if (-not (Test-Path "$certs\$f")) { Fallo "Falta certs\$f. Ejecuta primero -Modulo base." }
    }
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
    if (-not $k) { Fallo 'Pasa -ApiKey <clave de OpenWeather> o define OPENWEATHER_API_KEY.' }
    Abrir 'WMW clima' @("`$env:OPENWEATHER_API_KEY = '$k'", "$java WM_WMW ciudades.properties http://localhost:$WebPort")
  }
}
