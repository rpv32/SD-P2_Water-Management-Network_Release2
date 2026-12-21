<#
 Probar-Todo.ps1 - Prueba automatica de TODO lo de seguridad de la Release 2 (TLS, token, cifrado,
 error de comunicacion, revocacion de claves y auditoria) con procesos reales.

 Lo que hace solo:
   1. Compila con Maven (salvo -SinCompilar).
   2. Arranca Kafka (Docker) si no esta en marcha.
   3. Genera certificados TLS temporales para Central (no toca los vuestros).
   4. Arranca Registry y Central en puertos de prueba (18443, 15000, 18080) con una BD temporal.
   5. Ejecuta Probar-WM.ps1 (Registry, Central, sockets TLS, API, revocacion, auditoria).
   6. Arranca un Monitor REAL y comprueba el canal cifrado AES, el error de comunicacion y la revocacion.
   7. Para todo y deja los logs en target\wm-test.

 Antes de ejecutarlo: Docker Desktop abierto y cerrar vuestros Central / Registry / Monitor / Engine / FO
 (si no, comparten Kafka con el de la prueba y los resultados salen mal).

 Uso, desde UA_SD:
   powershell -ExecutionPolicy Bypass -File .\Ficheros_pruebas\Probar-Todo.ps1
   Opciones: -SinCompilar (reutiliza target\), -ScriptPruebas <ruta de Probar-WM.ps1>
#>
param(
  [switch]$SinCompilar,
  [string]$ScriptPruebas = '',
  [string]$RegistryCert = 'src\WM_Registry\certs\cert.pem',
  [string]$AdminKey = 'admin-prueba',
  [string]$TokenSecret = 'secreto-de-prueba-wm',
  [string]$Kafka = 'localhost:9092'
)
$ErrorActionPreference = 'Continue'
$RegPort = 18443; $CenPort = 15000; $WebPort = 18080; $MonPort = 16000
$script:ok = 0; $script:fail = 0
$script:procs = @()

function Step([string]$t) { Write-Host ""; Write-Host "== $t ==" -ForegroundColor Cyan }
function Check([string]$name, [bool]$cond, [string]$detail = '') {
  if ($cond) { $script:ok++; Write-Host "  [ OK ] $name" -ForegroundColor Green }
  else {
    $script:fail++; Write-Host "  [FAIL] $name" -ForegroundColor Red
    if ($detail) { Write-Host "         $detail" -ForegroundColor DarkYellow }
  }
}
function Stop-All {
  foreach ($p in $script:procs) {
    try { if (-not $p.Proc.HasExited) { & taskkill /PID $p.Proc.Id /T /F 2>&1 | Out-Null } } catch { }
  }
}
function Abort([string]$m) { Write-Host "ERROR: $m" -ForegroundColor Red; Stop-All; exit 2 }
function Port-Busy([int]$p) { try { $c = New-Object Net.Sockets.TcpClient; $c.Connect('127.0.0.1', $p); $c.Close(); $true } catch { $false } }

function Read-Text([string]$f) {
  if (-not (Test-Path $f)) { return '' }
  try {
    $fs = [IO.File]::Open($f, 'Open', 'Read', 'ReadWrite'); $sr = New-Object IO.StreamReader($fs)
    $t = $sr.ReadToEnd(); $sr.Close(); $t
  } catch { '' }
}
function Tail([string]$f, [int]$n = 8) { ((Read-Text $f) -split "`r?`n" | Where-Object { $_ } | Select-Object -Last $n) -join ' | ' }
function Count-Match([string]$f, [string]$rx) { ([regex]::Matches((Read-Text $f), $rx)).Count }
function Wait-Match([string]$f, [string]$rx, [int]$sec = 15, [int]$min = 1) {
  $end = (Get-Date).AddSeconds($sec)
  while ((Get-Date) -lt $end) {
    if ((Count-Match $f $rx) -ge $min) { return $true }
    Start-Sleep -Milliseconds 300
  }
  $false
}
function Send-Line($p, [string]$l) { $p.Proc.StandardInput.WriteLine($l); $p.Proc.StandardInput.Flush() }
function Api([string]$path) { (& curl.exe -s "http://localhost:$WebPort$path") -join "`n" }
function Line([string]$id) { ([regex]::Match((Api '/api/stations'), '\{[^{}]*"stationId":"' + $id + '"[^{}]*\}')).Value }

function Start-Proc([string]$name, [string]$cmdline, [string]$dir, [hashtable]$envs) {
  $log = Join-Path $work "$name.log"
  $psi = New-Object Diagnostics.ProcessStartInfo
  $psi.FileName = 'cmd.exe'
  $psi.Arguments = '/s /c "' + $cmdline + ' > "' + $log + '" 2>&1"'
  $psi.WorkingDirectory = $dir
  $psi.UseShellExecute = $false
  $psi.RedirectStandardInput = $true
  $psi.CreateNoWindow = $true
  foreach ($k in $envs.Keys) { $psi.EnvironmentVariables[$k] = [string]$envs[$k] }
  $p = [Diagnostics.Process]::Start($psi)
  $o = [pscustomobject]@{ Name = $name; Proc = $p; Log = $log }
  $script:procs += $o
  $o
}

# ---------- raiz del proyecto ----------
$root = (Get-Location).Path
if (-not (Test-Path (Join-Path $root 'pom.xml'))) {
  $p = Split-Path -Parent $PSScriptRoot
  if (Test-Path (Join-Path $p 'pom.xml')) { $root = $p }
}
if (-not (Test-Path (Join-Path $root 'pom.xml'))) { Abort 'Ejecuta el script desde la carpeta UA_SD (donde esta pom.xml).' }
Set-Location $root

# ---------- 1. comprobaciones previas ----------
Step '1. Comprobaciones previas'
foreach ($cmd in 'java', 'keytool', 'node', 'docker', 'curl.exe') {
  if (-not (Get-Command $cmd -ErrorAction SilentlyContinue)) { Abort "No se encuentra '$cmd' en el PATH." }
}
foreach ($pt in $RegPort, $CenPort, $WebPort, $MonPort) {
  if (Port-Busy $pt) { Abort "El puerto $pt esta ocupado: cerrad Central/Registry/Monitor que tengais abiertos." }
}
$regDir = Join-Path $root 'src\WM_Registry'
if (-not (Test-Path (Join-Path $regDir 'server.js'))) { Abort "No existe $regDir\server.js" }
if (-not (Test-Path (Join-Path $regDir 'certs\key.pem')) -or -not (Test-Path (Join-Path $root $RegistryCert))) {
  Abort 'Faltan src\WM_Registry\certs\key.pem y cert.pem (los del Registry HTTPS).'
}
if (-not (Test-Path (Join-Path $regDir 'node_modules'))) {
  Write-Host '  Instalando dependencias del Registry (npm ci)...'
  Push-Location $regDir; & cmd.exe /c 'npm ci --silent' 2>&1 | Out-Null; Pop-Location
}
if (-not $ScriptPruebas) {
  foreach ($c in @((Join-Path $PSScriptRoot 'Probar-WM.ps1'), (Join-Path $root 'Ficheros_pruebas\Probar-WM.ps1'), (Join-Path $root 'Probar-WM.ps1'))) {
    if (Test-Path $c) { $ScriptPruebas = $c; break }
  }
}
if (-not $ScriptPruebas -or -not (Test-Path $ScriptPruebas)) { Abort 'No encuentro Probar-WM.ps1. Pasa su ruta con -ScriptPruebas.' }
Write-Host "  Probar-WM.ps1: $ScriptPruebas"

# ---------- 2. compilar ----------
if (-not $SinCompilar) {
  Step '2. Compilando con Maven (puede tardar un minuto)'
  $mvnLog = Join-Path $env:TEMP 'wm-mvn.log'
  & .\mvnw.cmd clean package -DskipTests dependency:copy-dependencies "-DoutputDirectory=target/dependency" *> $mvnLog
  if ($LASTEXITCODE -ne 0) {
    Get-Content $mvnLog -Tail 30 | ForEach-Object { Write-Host "  $_" }
    Abort 'La compilacion ha fallado (arriba, el final del log). Cerrad lo que tenga abierto target\.'
  }
}
foreach ($c in 'WM_Central', 'HiloWM', 'WM_WS_M', 'TlsUtil', 'APICentral') {
  if (-not (Test-Path (Join-Path $root "target\classes\$c.class"))) { Abort "Falta target\classes\$c.class: compila sin -SinCompilar." }
}
Check 'compilacion correcta' $true

# ---------- carpeta de trabajo ----------
$work = Join-Path $root 'target\wm-test'
if (Test-Path $work) { Remove-Item $work -Recurse -Force -ErrorAction SilentlyContinue }
New-Item -ItemType Directory -Path $work | Out-Null
$tls = Join-Path $work 'tls'; New-Item -ItemType Directory -Path $tls | Out-Null

# ---------- 3. Kafka ----------
Step '3. Kafka'
$st = "$(docker ps --filter 'name=broker' --format '{{.Status}}' 2>$null)"
if ($st -notlike 'Up*') {
  Write-Host '  Arrancando el broker...'
  & docker compose -f .\kafka\compose.yml up -d broker 2>&1 | Out-Null
  Start-Sleep -Seconds 12
  $st = "$(docker ps --filter 'name=broker' --format '{{.Status}}' 2>$null)"
}
if ($st -notlike 'Up*') { Abort 'El contenedor broker no arranca. Abre Docker Desktop.' }
Check 'broker de Kafka en marcha' $true

# ---------- 4. certificados temporales ----------
Step '4. Certificados TLS temporales'
$pw = 'changeit'
& keytool -genkeypair -alias central -keyalg RSA -keysize 2048 -validity 30 -storetype PKCS12 -keystore "$tls\central-keystore.p12" -storepass $pw -keypass $pw -dname 'CN=localhost, O=UA, C=ES' -ext 'SAN=dns:localhost,ip:127.0.0.1' 2>&1 | Out-Null
& keytool -exportcert -alias central -keystore "$tls\central-keystore.p12" -storepass $pw -file "$tls\central.cer" 2>&1 | Out-Null
& keytool -importcert -alias central -file "$tls\central.cer" -keystore "$tls\monitor-truststore.p12" -storetype PKCS12 -storepass $pw -noprompt 2>&1 | Out-Null
& keytool -importcert -alias registry -file (Join-Path $root $RegistryCert) -keystore "$tls\registry-truststore.p12" -storetype PKCS12 -storepass $pw -noprompt 2>&1 | Out-Null
Check 'keystore de Central y truststores creados' ((Test-Path "$tls\central-keystore.p12") -and (Test-Path "$tls\monitor-truststore.p12") -and (Test-Path "$tls\registry-truststore.p12"))

# ---------- 5. arrancar Registry y Central ----------
Step '5. Arrancando Registry y Central'
$cp = "$root\target\classes;$root\target\dependency\*"
$reg = Start-Proc 'registry' 'node server.js' $regDir @{ PORT = $RegPort; TOKEN_SECRET = $TokenSecret; ADMIN_KEY = $AdminKey; DB_PATH = "$work\registry.db" }
$okReg = $false
for ($i = 0; $i -lt 40; $i++) {
  $code = & curl.exe -sk -o NUL -w '%{http_code}' "https://localhost:$RegPort/registry/health"
  if ("$code" -eq '200') { $okReg = $true; break }
  Start-Sleep -Milliseconds 500
}
Check 'Registry HTTPS responde' $okReg (Tail $reg.Log)
if (-not $okReg) { Stop-All; exit 1 }

$cenCmd = "java -Dorg.slf4j.simpleLogger.defaultLogLevel=warn -cp `"$cp`" WM_Central $CenPort $Kafka"
$cen = Start-Proc 'central' $cenCmd $root @{
  TOKEN_SECRET = $TokenSecret; ADMIN_KEY = $AdminKey
  TLS_KEYSTORE = "$tls\central-keystore.p12"; TLS_KEYSTORE_PASSWORD = $pw
  CENTRAL_PORT = $CenPort; WEB_PORT = $WebPort; DB_PATH = "$work\wm-test.db"; KAFKA_BOOTSTRAP_SERVERS = $Kafka
}
$okCen = Wait-Match $cen.Log 'Esperando conexiones' 40
Check 'Central arrancado' $okCen (Tail $cen.Log)
if (-not $okCen) { Stop-All; exit 1 }
Check 'Central usa TLS en el socket' ((Count-Match $cen.Log 'TLS: activo') -ge 1) (Tail $cen.Log)
Start-Sleep -Seconds 2
Check 'API de Central responde en el puerto de prueba' ((Api '/api/stations') -match 'stationId') 'Central no usa WEB_PORT/DB_PATH: revisad los nombres de variables en WM_Central.main'

# ---------- 6. bateria de Probar-WM.ps1 ----------
Step '6. Probar-WM.ps1 (Registry, Central, sockets TLS, API, revocacion y auditoria)'
& powershell -NoProfile -ExecutionPolicy Bypass -File $ScriptPruebas `
  -RegistryUrl "https://localhost:$RegPort" -CentralUrl "http://localhost:$WebPort" `
  -CentralPort $CenPort -AdminKey $AdminKey -CrearTopics
$rcWm = $LASTEXITCODE
Check 'Probar-WM.ps1 sin fallos' ($rcWm -eq 0) 'revisa los [FAIL] de arriba'

# ---------- 7. Monitor real ----------
Step '7. Monitor real: canal cifrado, error de comunicacion y revocacion (WS-01)'
$monCmd = "java -Dorg.slf4j.simpleLogger.defaultLogLevel=warn -Djavax.net.ssl.trustStore=`"$tls\registry-truststore.p12`" -Djavax.net.ssl.trustStorePassword=$pw -Djavax.net.ssl.trustStoreType=PKCS12 -cp `"$cp`" WM_WS_M $MonPort localhost $CenPort WS-01 x https://localhost:$RegPort"
$mon = Start-Proc 'monitor' $monCmd $work @{ TLS_TRUSTSTORE = "$tls\monitor-truststore.p12"; TLS_TRUSTSTORE_PASSWORD = $pw }
Start-Sleep -Seconds 2
Send-Line $mon '1'; Send-Line $mon 'Invernadero de prueba'
$alta = Wait-Match $mon.Log 'Alta correcta' 15
Check 'Monitor: alta en el Registry por HTTPS (opcion 1)' $alta (Tail $mon.Log)
if ($alta) {
  Send-Line $mon '2'
  $ready = Wait-Match $mon.Log 'MONITOR_READY' 20
  Check 'Monitor: autenticado en Central por TLS con token (MONITOR_READY)' $ready (Tail $mon.Log)
  if ($ready) {
    Check 'Monitor: recibe la clave simetrica de 32 bytes' ((Count-Match $mon.Log 'Clave simetrica recibida \(32 bytes\)') -ge 1)
    Start-Sleep -Seconds 4
    $l = Line 'WS-01'
    Check 'canal cifrado: heartbeats aceptados, sin COMM_ERROR' (($l -match '"monitorConnected":1') -and ($l -match '"commError":false') -and ((Count-Match $cen.Log 'COMM_ERROR\] Mensajes no comprensibles de la estacion WS-01') -eq 0)) "$l"

    # clave cambiada solo en el Monitor
    Send-Line $mon '4'
    $cerr = Wait-Match $cen.Log 'COMM_ERROR\] Mensajes no comprensibles de la estacion WS-01' 10
    if (-not $cerr -and (Count-Match $mon.Log 'Opcion no valida') -ge 1) { Write-Host '         Pista: falta la opcion 4 del menu en WM_WS_M.' -ForegroundColor DarkYellow }
    Check 'clave distinta solo en el Monitor -> Central muestra COMM_ERROR' $cerr (Tail $cen.Log)
    Start-Sleep -Seconds 1
    Check 'API: commError = true' ((Line 'WS-01') -match '"commError":true') (Line 'WS-01')
    Check 'Monitor: muestra el error de comunicacion' (Wait-Match $mon.Log 'COMM_ERROR|DECRYPT_FAILED' 5) (Tail $mon.Log)

    # clave restaurada
    Send-Line $mon '4'
    Check 'clave restaurada -> Central muestra COMM_OK' (Wait-Match $cen.Log 'COMM_OK\] Comunicacion restaurada con la estacion WS-01' 10) (Tail $cen.Log)
    Start-Sleep -Seconds 1
    Check 'API: commError = false' ((Line 'WS-01') -match '"commError":false') (Line 'WS-01')

    # revocacion desde el menu de Central (opcion 5)
    Send-Line $cen '5'; Send-Line $cen 'WS-01'
    Check 'revocar claves en Central: el Monitor pierde la sesion' (Wait-Match $mon.Log 'ha cerrado la conexion' 10) (Tail $mon.Log)
    Start-Sleep -Seconds 1
    $l = Line 'WS-01'
    Check 'API: keysRevoked = true y Monitor desconectado' (($l -match '"keysRevoked":true') -and ($l -match '"monitorConnected":0')) $l
    Check 'Monitor: pide reautenticarse (opcion 2)' (Wait-Match $mon.Log 'Sesion terminada' 10) (Tail $mon.Log)

    # reautenticacion desde el menu del Monitor
    Send-Line $mon '2'
    Check 'reautenticacion desde el menu -> MONITOR_READY otra vez' (Wait-Match $mon.Log 'MONITOR_READY' 20 2) (Tail $mon.Log)
    Start-Sleep -Seconds 2
    $l = Line 'WS-01'
    Check 'API: keysRevoked = false y Monitor conectado' (($l -match '"keysRevoked":false') -and ($l -match '"monitorConnected":1')) $l
    Check 'sin nuevos COMM_ERROR tras reautenticar' ((Count-Match $cen.Log 'COMM_ERROR\] Mensajes no comprensibles de la estacion WS-01') -eq 1) 'la clave nueva no coincide en ambos extremos'

    # auditoria de todo lo anterior
    $au = Api '/api/audit?limit=500'
    foreach ($ev in 'AUTH_OK', 'COMM_ERROR', 'COMM_OK', 'KEYS_REVOKED', 'KEYS_RENEWED') {
      Check "auditoria de WS-01: $ev" ($au -match ('"actor":"(WS-01|CENTRAL)","ip":"[^"]*","event":"' + $ev + '"')) 'no aparece en /api/audit'
    }
  }
}

# ---------- resumen ----------
Stop-All
Write-Host ""
$tot = $script:fail + $(if ($rcWm -ne 0) { 1 } else { 0 })
Write-Host "RESUMEN: $($script:ok) OK, $($script:fail) FAIL (mas Probar-WM.ps1: $(if ($rcWm -eq 0) { 'OK' } else { 'con fallos' }))" -ForegroundColor $(if ($tot -eq 0) { 'Green' } else { 'Red' })
Write-Host "Logs de la prueba en: $work (central.log, registry.log, monitor.log)"
if ($tot -gt 0) { exit 1 } else { exit 0 }
