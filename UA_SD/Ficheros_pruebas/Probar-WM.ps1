<#
 Probar-WM.ps1 - Pruebas automaticas de Registry + Kafka + Central (Release 2)

 Requisitos antes de ejecutarlo:
   - Registry arrancado (TOKEN_SECRET y ADMIN_KEY definidos).
   - Kafka (broker) arrancado con los topics creados.
   - Central arrancado con el MISMO TOKEN_SECRET que el Registry.
 Uso (desde UA_SD):
   powershell -ExecutionPolicy Bypass -File .\Ficheros_pruebas\Probar-WM.ps1
   (opciones: -CrearTopics, -TokenCorto, -Secciones registry,kafka,central,socket,e2e,api)
   Separador de tramas de socket por defecto: '#'
#>
param(
  [string]$RegistryUrl = 'https://localhost:8443',
  [string]$CentralUrl  = 'http://localhost:8080',
  [string]$CentralHost = 'localhost',
  [int]$CentralPort    = 5000,
  [string]$AdminKey    = 'admin-prueba',
  [string]$ApiKey      = '',
  [string]$StationId   = 'WS-03',
  [string]$OperatorId  = 'OP-02',
  [string]$KafkaContainer = 'broker',
  [string]$Sep = '#',
  [switch]$CrearTopics,
  [switch]$TokenCorto,
  [string[]]$Secciones = @('registry','kafka','central','socket','e2e','api')
)

$script:ok = 0; $script:fail = 0; $script:skip = 0

function Check([string]$name, [bool]$cond, [string]$detail = '') {
  if ($cond) { $script:ok++; Write-Host "  [ OK ] $name" -ForegroundColor Green }
  else {
    $script:fail++; Write-Host "  [FAIL] $name" -ForegroundColor Red
    if ($detail) { Write-Host "         $detail" -ForegroundColor DarkYellow }
  }
}
function Skip([string]$name, [string]$why) { $script:skip++; Write-Host "  [SKIP] $name ($why)" -ForegroundColor Yellow }
function Title([string]$t) { Write-Host ""; Write-Host "== $t ==" -ForegroundColor Cyan }
function J([string]$s) { try { $s | ConvertFrom-Json } catch { $null } }

function Http([string]$Method, [string]$Url, [string]$Json = '', [string]$Form = '', [string[]]$Headers = @()) {
  $out = [IO.Path]::GetTempFileName()
  $a = @('-s', '-k', '-o', $out, '-w', '%{http_code}', '-X', $Method, $Url)
  foreach ($h in $Headers) { $a += @('-H', $h) }
  $tmp = $null
  if ($Json) {
    $tmp = [IO.Path]::GetTempFileName()
    [IO.File]::WriteAllText($tmp, $Json, (New-Object Text.UTF8Encoding($false)))
    $a += @('-H', 'Content-Type: application/json', '--data-binary', "@$tmp")
  } elseif ($Form) {
    $a += @('--data-raw', $Form)
  }
  $code = & curl.exe @a 2>$null
  $body = ''
  if (Test-Path $out) { $body = [IO.File]::ReadAllText($out) }
  Remove-Item $out -ErrorAction SilentlyContinue
  if ($tmp) { Remove-Item $tmp -ErrorAction SilentlyContinue }
  $c = 0; [void][int]::TryParse("$code", [ref]$c)
  [pscustomobject]@{ Code = $c; Body = $body }
}

function FromB64Url([string]$s) {
  $s = $s.Replace('-', '+').Replace('_', '/')
  switch ($s.Length % 4) { 2 { $s += '==' } 3 { $s += '=' } }
  [Convert]::FromBase64String($s)
}

function Registry-Alta([string]$id, [string]$loc = 'Prueba script') {
  Http POST "$RegistryUrl/registry/stations" -Json ('{"stationId":"' + $id + '","location":"' + $loc + '"}')
}
function Registry-Auth([string]$id, [string]$cred) {
  Http POST "$RegistryUrl/registry/auth" -Json ('{"stationId":"' + $id + '","credential":"' + $cred + '"}')
}
function Registry-Baja([string]$id) { Http DELETE "$RegistryUrl/registry/stations/$id" }

function Get-Token([string]$id) {
  [void](Registry-Baja $id)
  $al = Registry-Alta $id
  $cred = [string](J $al.Body).credential
  $au = Registry-Auth $id $cred
  [string](J $au.Body).token
}

# ---- sockets (DataOutputStream.writeUTF / DataInputStream.readUTF) ----
function Write-UTF($stream, [string]$text) {
  $b = [Text.Encoding]::UTF8.GetBytes($text); $len = $b.Length
  $stream.WriteByte([byte](($len -shr 8) -band 0xFF))
  $stream.WriteByte([byte]($len -band 0xFF))
  $stream.Write($b, 0, $b.Length); $stream.Flush()
}
function Read-UTF($stream) {
  try {
    $h = New-Object byte[] 2; $n = 0
    while ($n -lt 2) { $r = $stream.Read($h, $n, 2 - $n); if ($r -le 0) { return $null }; $n += $r }
    $len = ($h[0] -shl 8) -bor $h[1]
    $buf = New-Object byte[] $len; $n = 0
    while ($n -lt $len) { $r = $stream.Read($buf, $n, $len - $n); if ($r -le 0) { return $null }; $n += $r }
    [Text.Encoding]::UTF8.GetString($buf)
  } catch { $null }
}
function Open-Central {
  $c = New-Object Net.Sockets.TcpClient
  $c.ReceiveTimeout = 5000; $c.SendTimeout = 5000
  $c.Connect($CentralHost, $CentralPort)
  $c
}
function Send-Frame([string]$frame) {
  $c = Open-Central
  $cb = [System.Net.Security.RemoteCertificateValidationCallback]{ param($a,$b,$ch,$e) $true }
  $s = New-Object System.Net.Security.SslStream($c.GetStream(), $false, $cb)
  $s.AuthenticateAsClient("localhost")
  Write-UTF $s $frame
  $resp = Read-UTF $s
  $f = @(); if ($resp) { $f = $resp.Split([char]$Sep) }
  [pscustomobject]@{ Client = $c; Stream = $s; Resp = $resp; F = $f }
}
function Register([string]$token) {
  $id = [guid]::NewGuid().ToString()
  Send-Frame ('REGISTER{0}{1}{0}{2}' -f $Sep, $id, $token)
}
function Is-Err($r, [string]$pattern) {
  ($r.F.Count -ge 4) -and ($r.F[0] -eq 'REGISTER_RESULT') -and ($r.F[2] -eq 'ERROR') -and ($r.F[3] -match $pattern)
}
function Station-Line([string]$id) {
  $s = Http GET "$CentralUrl/api/stations"
  $m = [regex]::Match($s.Body, '\{[^{}]*"stationId":"' + $id + '"[^{}]*\}')
  $m.Value
}

# ---- comprobaciones previas ----
if (-not (Get-Command curl.exe -ErrorAction SilentlyContinue)) { Write-Host 'Falta curl.exe' -ForegroundColor Red; exit 2 }
$hayDocker = [bool](Get-Command docker -ErrorAction SilentlyContinue)
$registryUp = $false

# =============== 1. REGISTRY ===============
if ($Secciones -contains 'registry') {
  Title "1. Registry ($RegistryUrl)"
  $h = Http GET "$RegistryUrl/registry/health"
  $registryUp = ($h.Code -eq 200)
  Check 'GET /registry/health -> 200' $registryUp "codigo $($h.Code). Esta arrancado el Registry?"
  if ($registryUp) {
    [void](Registry-Baja $StationId)
    $a = Registry-Alta $StationId
    Check 'alta -> 201' ($a.Code -eq 201) "codigo $($a.Code): $($a.Body)"
    $cred = [string](J $a.Body).credential
    Check 'credencial de 48 caracteres' ($cred.Length -eq 48)
    $d = Registry-Alta $StationId
    Check 'alta repetida -> 409' ($d.Code -eq 409) "codigo $($d.Code)"
    $m = Http POST "$RegistryUrl/registry/stations" -Json '{"stationId":"X"}'
    Check 'alta sin location -> 400' ($m.Code -eq 400) "codigo $($m.Code)"

    $au = Registry-Auth $StationId $cred
    $tok = [string](J $au.Body).token
    Check 'auth correcta -> 200 con token' (($au.Code -eq 200) -and ($tok.Length -gt 10)) "codigo $($au.Code): $($au.Body)"
    $parts = $tok.Split('.')
    Check 'token con formato payload.firma' ($parts.Count -eq 2)
    if ($parts.Count -eq 2) {
      $p = [Text.Encoding]::UTF8.GetString((FromB64Url $parts[0])) | ConvertFrom-Json
      Check "payload: sid = $StationId" ($p.sid -eq $StationId)
      Check 'payload: exp en el futuro' ([int64]$p.exp -gt [DateTimeOffset]::UtcNow.ToUnixTimeSeconds())
    }
    $bad = Registry-Auth $StationId 'credencial-mala'
    Check 'auth con credencial mala -> 401' ($bad.Code -eq 401) "codigo $($bad.Code)"

    $l = Http GET "$RegistryUrl/registry/stations" -Headers @("X-Admin-Key: $AdminKey")
    Check 'listado con clave admin -> 200 y contiene la estacion' (($l.Code -eq 200) -and ($l.Body -match $StationId)) "codigo $($l.Code)"
    Check 'listado no expone la credencial' ($l.Body -notmatch $cred)
    $l2 = Http GET "$RegistryUrl/registry/stations" -Headers @('X-Admin-Key: otra-clave')
    Check 'listado con clave mala -> 403' ($l2.Code -eq 403) "codigo $($l2.Code)"

    $b1 = Registry-Baja $StationId
    Check 'baja -> 200' ($b1.Code -eq 200) "codigo $($b1.Code)"
    $b2 = Registry-Baja $StationId
    Check 'baja repetida -> 404' ($b2.Code -eq 404) "codigo $($b2.Code)"
    $a3 = Registry-Auth $StationId $cred
    Check 'auth tras la baja -> 401' ($a3.Code -eq 401) "codigo $($a3.Code)"
  }
}

# =============== 2. KAFKA ===============
if ($Secciones -contains 'kafka') {
  Title '2. Kafka'
  if (-not $hayDocker) { Skip 'Kafka' 'docker no esta en el PATH' }
  else {
    $st = "$(docker ps --filter "name=$KafkaContainer" --format '{{.Status}}' 2>$null)"
    Check "contenedor '$KafkaContainer' en marcha" ($st -like 'Up*') "estado: '$st'. docker compose -f .\kafka\compose.yml up -d broker"
    if ($st -like 'Up*') {
      $needed = @('wm.watering.requests', 'wm.fo.queries', 'wm.station.commands', 'wm.station.telemetry', 'wm.station.results', 'wm.fo.OP-01.events', 'wm.fo.OP-02.events')
      $list = @(docker exec $KafkaContainer /opt/kafka/bin/kafka-topics.sh --bootstrap-server broker:29092 --list 2>$null | ForEach-Object { "$_".Trim() })
      foreach ($t in $needed) {
        if (($list -notcontains $t) -and $CrearTopics) {
          [void](docker exec $KafkaContainer /opt/kafka/bin/kafka-topics.sh --bootstrap-server broker:29092 --create --if-not-exists --topic $t --partitions 1 --replication-factor 1 2>$null)
          $list += $t
        }
        Check "topic $t" ($list -contains $t) 'falta: ejecuta el script con -CrearTopics'
      }
    }
  }
}

# =============== 3. CENTRAL HTTP ===============
if ($Secciones -contains 'central') {
  Title "3. Central HTTP ($CentralUrl)"
  $s = Http GET "$CentralUrl/api/stations"
  Check 'GET /api/stations -> 200' ($s.Code -eq 200) "codigo $($s.Code). Esta arrancado Central?"
  if ($s.Code -eq 200) {
    foreach ($id in 'WS-01', 'WS-02', 'WS-03') {
      Check "estacion $id presente" ($s.Body -match ('"stationId":"' + $id + '"'))
    }
    $r = Http GET "$CentralUrl/api/registros"
    Check '/api/registros contiene estaciones y operarios' (($r.Code -eq 200) -and ($r.Body -match 'WS-01') -and ($r.Body -match 'OP-01'))
    $t = Http GET "$CentralUrl/api/registro?tipo=station&id=WS-01"
    Check '/api/registro WS-01 -> true' (($t.Code -eq 200) -and ($t.Body.Trim() -eq 'true')) "respuesta: $($t.Body)"
    $f = Http GET "$CentralUrl/api/registro?tipo=station&id=WS-99"
    Check '/api/registro WS-99 -> false' ($f.Body.Trim() -eq 'false') "respuesta: $($f.Body)"

    $al = Http POST "$CentralUrl/altas" -Form 'accion=alta&tipo=station&id=WS-97&nombre=Prueba+script'
    Check 'alta de WS-97 por /altas -> 303' ($al.Code -eq 303) "codigo $($al.Code): $($al.Body)"
    $t2 = Http GET "$CentralUrl/api/registro?tipo=station&id=WS-97"
    Check 'WS-97 activa tras el alta' ($t2.Body.Trim() -eq 'true')
    $ba = Http POST "$CentralUrl/altas" -Form 'accion=baja&tipo=station&id=WS-97'
    Check 'baja de WS-97 -> 303' ($ba.Code -eq 303) "codigo $($ba.Code): $($ba.Body)"
    $t3 = Http GET "$CentralUrl/api/registro?tipo=station&id=WS-97"
    Check 'WS-97 inactiva tras la baja' ($t3.Body.Trim() -eq 'false')

    $lg = Http GET "$CentralUrl/api/logs"
    Check '/api/logs -> 200' ($lg.Code -eq 200)
  }
}

# =============== 4. SOCKET MONITOR <-> CENTRAL ===============
if ($Secciones -contains 'socket') {
  Title "4. Registro del Monitor en Central por socket ($CentralHost`:$CentralPort)"
  try {
    $probe = Open-Central; $probe.Close(); $centralSocketUp = $true
  } catch { $centralSocketUp = $false }
  if (-not $centralSocketUp) { Skip 'socket' 'no se puede conectar al puerto de Central' }
  elseif (-not $registryUp) {
    $h = Http GET "$RegistryUrl/registry/health"; $registryUp = ($h.Code -eq 200)
  }
  if ($centralSocketUp -and -not $registryUp) { Skip 'socket' 'el Registry no responde (hace falta para pedir tokens)' }
  elseif ($centralSocketUp) {
    $tok = Get-Token $StationId
    Check "token obtenido del Registry para $StationId" ($tok.Length -gt 10)

    $r1 = Register $tok
    Check 'REGISTER con token valido -> OK' (($r1.F.Count -eq 6) -and ($r1.F[0] -eq 'REGISTER_RESULT') -and ($r1.F[2] -eq 'OK')) "respuesta: $($r1.Resp)"
    if (Is-Err $r1 'TOKEN_?INVALID') {
      Write-Host '         Pista: Central sin TOKEN_SECRET o con un valor distinto al del Registry.' -ForegroundColor DarkYellow
    }
    if ($r1.F.Count -eq 6 -and $r1.F[2] -eq 'OK') {
      try { $key = [Convert]::FromBase64String($r1.F[5]); Check 'clave simetrica de 32 bytes (AES-256)' ($key.Length -eq 32) } catch { Check 'clave simetrica en Base64' $false $r1.F[5] }
      Start-Sleep -Milliseconds 500
      Check 'Central marca monitorConnected = 1' ((Station-Line $StationId) -match '"monitorConnected":1') (Station-Line $StationId)

      $tok2 = Get-Token $StationId
      $r2 = Register $tok2
      Check 'segundo Monitor con el mismo ID -> ALREADY_CONNECTED' (Is-Err $r2 'ALREADY_?CONNECTED') "respuesta: $($r2.Resp)"
      $r2.Client.Close()

      $r1.Client.Close()
      Start-Sleep -Seconds 2
      Check 'al cerrar el Monitor, monitorConnected = 0' ((Station-Line $StationId) -match '"monitorConnected":0') (Station-Line $StationId)
    }

    $r3 = Register 'token.invalido'
    Check 'token basura -> TOKEN_INVALID' (Is-Err $r3 'TOKEN_?INVALID') "respuesta: $($r3.Resp)"; $r3.Client.Close()

    $tokX = Get-Token $StationId
    $pp = $tokX.Split('.')
    $r4 = Register ($pp[0] + '.' + ('A' * $pp[1].Length))
    Check 'firma manipulada -> TOKEN_INVALID' (Is-Err $r4 'TOKEN_?INVALID') "respuesta: $($r4.Resp)"; $r4.Client.Close()

    $tok98 = Get-Token 'WS-98'
    $r5 = Register $tok98
    Check 'token valido de estacion inexistente en Central -> UNKNOWN_STATION' (Is-Err $r5 'UNKNOWN_?STATION') "respuesta: $($r5.Resp)"; $r5.Client.Close()
    [void](Registry-Baja 'WS-98')

    $r6 = Send-Frame ('REGISTER{0}solo-un-campo' -f $Sep)
    Check 'trama REGISTER incompleta -> ERROR' (($r6.F.Count -ge 3) -and ($r6.F[0] -eq 'ERROR')) "respuesta: $($r6.Resp)"; $r6.Client.Close()

    $hb = Send-Frame ('MONITOR_HEARTBEAT{0}m1{0}{1}{0}OK{0}2026-01-01T00:00:00Z' -f $Sep, $StationId)
    Check 'heartbeat sin registrarse -> NOT_REGISTERED' (($hb.F.Count -ge 3) -and ($hb.F[0] -eq 'ERROR') -and ($hb.F[2] -match 'NOT_?REGISTERED')) "respuesta: $($hb.Resp)"; $hb.Client.Close()

    if ($TokenCorto) {
      Write-Host '  (esperando 8 s: el Registry debe estar arrancado con TOKEN_TTL_SECONDS=5)'
      $tokC = Get-Token $StationId; Start-Sleep -Seconds 8
      $r7 = Register $tokC
      Check 'token caducado -> rechazado' (Is-Err $r7 'TOKEN_') "respuesta: $($r7.Resp)"; $r7.Client.Close()
    } else { Skip 'token caducado' 'usa -TokenCorto con el Registry en TOKEN_TTL_SECONDS=5' }

    [void](Registry-Baja $StationId)
  }
}

# =============== 5. KAFKA EXTREMO A EXTREMO ===============
if ($Secciones -contains 'e2e') {
  Title '5. Kafka extremo a extremo (solicitud -> Central -> respuesta al operario)'
  if (-not $hayDocker) { Skip 'e2e' 'docker no esta en el PATH' }
  else {
    $req = [guid]::NewGuid().ToString(); $ev = [guid]::NewGuid().ToString()
    $now = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
    $json = '{"schemaVersion":1,"eventId":"' + $ev + '","eventType":"WATERING_REQUESTED","occurredAt":"' + $now + '","requestId":"' + $req + '","stationId":"' + $StationId + '","operatorId":"' + $OperatorId + '","durationSeconds":5}'
    $json | docker exec -i $KafkaContainer /opt/kafka/bin/kafka-console-producer.sh --bootstrap-server broker:29092 --topic wm.watering.requests 2>$null
    Start-Sleep -Seconds 4
    $topicOp = "wm.fo.$OperatorId.events"
    $out = (docker exec $KafkaContainer /opt/kafka/bin/kafka-console-consumer.sh --bootstrap-server broker:29092 --topic $topicOp --from-beginning --timeout-ms 8000 2>$null | Out-String)
    $lines = @($out -split "`r?`n" | Where-Object { $_ -match $req })
    Check "Central responde en $topicOp a la solicitud" ($lines.Count -gt 0) 'sin respuesta: estan Central y el topic en marcha? (Central: log "KAFKA solicitud ...")'
    if ($lines.Count -gt 0) {
      Check 'respuesta WATERING_DENIED (estacion sin Monitor conectado)' ($lines[0] -match 'WATERING_DENIED') $lines[0]
      Check 'codigo STATION_NOT_AVAILABLE' ($lines[0] -match 'STATION_NOT_AVAILABLE') $lines[0]
    }
  }
}

# =============== 6. API_CENTRAL ===============
function Is-Json($r) { $r.Body.TrimStart() -match '^[\[{]' }
function Short([string]$s) { if ($s.Length -gt 200) { $s.Substring(0, 200) + '...' } else { $s } }
if ($Secciones -contains 'api') {
  Title '6. API de Central (/api/operators, /api/sessions, /api/weather/...)'
  $hdr = @(); if ($ApiKey) { $hdr = @("X-Api-Key: $ApiKey") }
  $o = Http GET "$CentralUrl/api/operators"
  $registrada = Is-Json $o
  Check 'APICentral registrada (/api/operators devuelve JSON)' $registrada 'Central devuelve la pagina HTML: falta new APICentral(db, kafka).registrar(servidor) en iniciarWeb de WM_Central'
  if ($registrada) {
    Check 'GET /api/operators -> 200 con OP-01' (($o.Code -eq 200) -and ($o.Body -match '"operatorId":"OP-01"')) (Short $o.Body)
    $se = Http GET "$CentralUrl/api/sessions"
    Check 'GET /api/sessions -> 200 con JSON' (($se.Code -eq 200) -and (Is-Json $se)) (Short $se.Body)
    $wa = Http GET "$CentralUrl/api/weather/alerts"
    Check 'GET /api/weather/alerts -> 200 con JSON' (($wa.Code -eq 200) -and (Is-Json $wa)) (Short $wa.Body)

    $alertaJson = '{"reason":"FROST","temperature":-3,"condition":"Snow","city":"Prueba"}'
    $p = Http PUT "$CentralUrl/api/weather/alert/$StationId" -Json $alertaJson -Headers $hdr
    if ($p.Code -eq 401) { Write-Host '         Pista: Central tiene WMW_API_KEY; pasa -ApiKey <valor>.' -ForegroundColor DarkYellow }
    Check 'PUT alerta FROST -> 200 con JSON' (($p.Code -eq 200) -and ($p.Body -match '"stationId"')) "codigo $($p.Code): $(Short $p.Body)"
    $wa2 = Http GET "$CentralUrl/api/weather/alerts"
    Check 'la alerta aparece en /api/weather/alerts' ($wa2.Body -match ('"stationId":"' + $StationId + '"')) (Short $wa2.Body)
    $px = Http PUT "$CentralUrl/api/weather/alert/$StationId" -Json '{"reason":"SNOW"}' -Headers $hdr
    Check 'PUT con reason no valido -> 400' ($px.Code -eq 400) "codigo $($px.Code): $(Short $px.Body)"
    $dl = Http DELETE "$CentralUrl/api/weather/alert/$StationId" -Headers $hdr
    Check 'DELETE alerta -> 200 con JSON (estacion reactivada)' (($dl.Code -eq 200) -and ($dl.Body -match '"stationId"')) "codigo $($dl.Code): $(Short $dl.Body)"
    $wa3 = Http GET "$CentralUrl/api/weather/alerts"
    Check 'la alerta ya no aparece' ((Is-Json $wa3) -and ($wa3.Body -notmatch ('"stationId":"' + $StationId + '"'))) (Short $wa3.Body)
    $p404 = Http PUT "$CentralUrl/api/weather/alert/WS-99" -Json $alertaJson -Headers $hdr
    Check 'PUT en estacion inexistente -> 404' ($p404.Code -eq 404) "codigo $($p404.Code): $(Short $p404.Body)"
  }
}

Write-Host ""
Write-Host "RESUMEN: $($script:ok) OK, $($script:fail) FAIL, $($script:skip) SKIP" -ForegroundColor $(if ($script:fail -eq 0) { 'Green' } else { 'Red' })
if ($script:fail -gt 0) { exit 1 } else { exit 0 }
