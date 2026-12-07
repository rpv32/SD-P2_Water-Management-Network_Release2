# Protocolo de comunicación - Release 2

## 1. Reparto de comunicaciones

Usaremos cada tecnología para una función distinta:

| Comunicación | Tecnología | Motivo |
|---|---|---|
| `WM_WS_M` <--> `WM_Registry` | API REST sobre HTTPS | Alta, baja y obtención de un token de autenticación. |
| `WM_WS_M` <--> `WM_Central` | Socket TCP seguro (TLS) | Autenticación con token, entrega de la clave, mensajes de vida y aviso de averías. |
| `WM_WS_M` <--> `WM_WS_E` | Socket TCP | Identificación del Engine, entrega de la clave y comprobación de salud cada segundo. |
| `WM_FO` <--> `WM_Central` | Kafka | Solicitudes de riego, respuestas y consulta de estaciones disponibles. |
| `WM_Central` --> `WM_WS_E` | Kafka (cifrado) | Órdenes de inicio, parada, bloqueo y activación. |
| `WM_WS_E` --> `WM_Central` | Kafka (cifrado) | Telemetría, resultado final y solicitudes manuales. |
| `WM_W` --> `API_Central` | API REST sobre HTTPS | Clima y alertas. |
| `Front` --> `API_Central` | API REST sobre HTTPS | Consulta del estado global. |
| `API_Central` <--> `WM_Central` | HTTP interno con clave | Lectura del estado y reenvío de alertas. |

Los sockets se utilizan para las comunicaciones directas entre componentes que deben conocerse y comprobar su estado. Kafka se utiliza para las solicitudes y los eventos del sistema, ya que permite desacoplar los módulos. REST se utiliza para los servicios que deben poder consumirse desde cualquier aplicación externa.

## 2. Identificadores comunes

Los mensajes utilizarán estos campos cuando sean necesarios:

- `stationId`: identificador de la estación, por ejemplo `WS-01`.
- `operatorId`: identificador del operario, por ejemplo `OP-01`.
- `requestId`: UUID de una solicitud de riego.
- `sessionId`: UUID asignado al riego cuando se autoriza.
- `messageId`: UUID de un mensaje de socket.
- `eventId`: UUID de un evento Kafka.
- `occurredAt`: fecha y hora UTC en formato ISO-8601.

`requestId` permite detectar una solicitud repetida y `sessionId` relaciona todos los mensajes de un mismo riego.

Las unidades serán:

- Duración: segundos.
- Caudal: litros por minuto.
- Volumen: litros.
- Temperatura: grados Celsius.

## 3. Tramas de socket

Los mensajes enviados mediante sockets serán cadenas de texto con los campos separados por el carácter `#`.

El formato general será:

```text
OPERACION#campo1#campo2#...#campoN
```

Para enviar y recibir los mensajes utilizaremos:

- `DataOutputStream.writeUTF()`
- `DataInputStream.readUTF()`

Cada tipo de mensaje tendrá un número concreto de campos.

El receptor comprobará:

1. Que la operación sea conocida.
2. Que el número de campos sea correcto.
3. Que los campos obligatorios no estén vacíos.
4. Que los valores numéricos tengan un formato válido.
5. Que los identificadores correspondan con una estación, solicitud o sesión conocida.

Los campos de texto no podrán contener el carácter `#`, porque se utiliza como separador. Si un texto introducido por el usuario contiene ese carácter, se rechazará o se sustituirá antes de enviarlo.

En Java se utilizará:

```java
String[] campos = mensaje.split("#", -1);
```

El segundo parámetro permite conservar los campos vacíos situados al final del mensaje ya que algunos campos son opcionales.

Cuando un mensaje sea incorrecto, el receptor responderá:

```text
ERROR#correlationId#errorCode#message
```

Por ejemplo:

```text
ERROR#msg-01#BAD_FIELD_COUNT#Número incorrecto de campos
```

Si no se puede obtener el identificador del mensaje recibido, `correlationId` se enviará vacío:

```text
ERROR##MALFORMED_MESSAGE#Mensaje no válido
```

### Trama cifrada

Una vez autenticada la estación, todas las tramas del socket entre Monitor y Central se envían envueltas en una trama cifrada:

```text
ENC#base64
```

El valor `base64` contiene `iv (12 bytes) + texto cifrado + etiqueta GCM (16 bytes)`. El texto cifrado es la trama original completa, por ejemplo `MONITOR_HEARTBEAT#msg-02#WS-01#OK#2026-12-07T12:00:00Z`. Base64 no contiene el carácter `#`, por lo que la trama sigue teniendo dos campos.

Si el receptor no puede descifrar una trama `ENC`, no la procesa y la trata como mensaje no comprensible (ver el apartado 12).

## 4. Monitor y Central

`WM_WS_M` abre una conexión TLS con `WM_Central` y la mantiene mientras está funcionando. Central usa un certificado guardado en un keystore, cuya ruta y contraseña se pasan por configuración. El Monitor confía en ese certificado mediante su truststore.

| Mensaje | Sentido | Campos de `DATA` | Función |
|---|---|---|---|
| `AUTH` | Monitor --> Central | `messageId#stationId#token#localIp` | Solicita la autenticación de una estación con el token de WM_Registry. |
| `AUTH_RESULT` | Central --> Monitor | `correlationId#OK/ERROR#errorCode#message#claveBase64` | Acepta o rechaza la autenticación y devuelve la clave simétrica. |
| `MONITOR_HEARTBEAT` | Monitor --> Central | `messageId#stationId#engineHealth#occurredAt` | Informa de que el Monitor sigue conectado y del último estado del Engine. |
| `INCIDENT` | Monitor --> Central | `messageId#stationId#cause#sessionId#occurredAt` | Notifica que el Engine responde `KO` o no responde. |
| `RECOVERY` | Monitor --> Central | `messageId#stationId#occurredAt` | Notifica que el Engine vuelve a responder `OK`. |

`AUTH` y `AUTH_RESULT` viajan sin la envoltura `ENC`, pero dentro del canal TLS, que protege el token y la clave. El resto de las tramas, en ambos sentidos, van como `ENC`.

`localIp` es la dirección del Monitor. Se envía porque el proxy de Railway oculta la IP real de la estación, y se usa en la auditoría.

Ejemplos de `DATA` (antes de cifrar, salvo `AUTH` y `AUTH_RESULT`):

```text
AUTH#550-e29b#WS-01#eyJzaWQiOi...c2ln#192.168.1.20
AUTH_RESULT#550-e29b#OK##Estación autenticada#qWx0...
MONITOR_HEARTBEAT#msg-02#WS-01#OK#2026-12-07T12:00:00Z
INCIDENT#msg-03#WS-01#ENGINE_TIMEOUT#session-01#2026-12-07T12:01:00Z
RECOVERY#msg-04#WS-01#2026-12-07T12:02:00Z
```

### Autenticación

Central comprueba, por este orden:

1. Que el token tenga un formato válido y su firma sea correcta (`TOKEN_INVALID`).
2. Que no haya caducado (`TOKEN_EXPIRED`).
3. Que el `stationId` de la trama coincida con el del token (`TOKEN_INVALID`).
4. Que no haya otro Monitor conectado con el mismo ID.
5. Que la estación no tenga las claves revocadas sin que se haya pedido una nueva autenticación completa.

Si todo es correcto, Central crea o actualiza la estación con el `stationId` y la localización del token, genera una clave simétrica nueva de 256 bits con `SecureRandom`, la guarda en SQLite y la devuelve en `AUTH_RESULT`. Cada autenticación sustituye a la clave anterior.

La localización procede del alta en WM_Registry. El Monitor no puede cambiarla en la trama `AUTH`, solo al darse de alta de nuevo.

Una estación no registrada en WM_Registry no puede obtener token y, por tanto, no puede autenticarse.

### Detección de desconexión

El Monitor enviará un `MONITOR_HEARTBEAT` periódicamente, si Central supera ese tiempo sin recibir mensajes, marcará la estación como `DISCONNECTED`.

### Revocación de claves

Cuando Central restaura las claves de una estación, borra su clave y responde con `ERROR#correlationId#KEY_REVOKED#Claves revocadas` a la siguiente trama que reciba de ella, sin cifrar. El Monitor muestra el aviso y espera a que el usuario elija reautenticar en su menú. Esa opción obtiene un token nuevo y repite `AUTH`.

## 5. Monitor y Engine

`WM_WS_M` crea un servidor socket y `WM_WS_E` se conecta a él. El Monitor envía una comprobación de salud cada segundo.

| Mensaje | Sentido | Campos de `DATA` | Función |
|---|---|---|---|
| `ENGINE_HELLO` | Engine --> Monitor | `messageId#stationId` | Identifica el Engine que intenta conectarse. |
| `ENGINE_HELLO_RESULT` | Monitor --> Engine | `correlationId#OK/ERROR#errorCode#claveBase64` | Acepta o rechaza al Engine y le entrega la clave simétrica de la estación. |
| `ENGINE_KEY_UPDATE` | Monitor --> Engine | `messageId#claveBase64` | Entrega una clave nueva tras una reautenticación. |
| `HEALTH_CHECK` | Monitor --> Engine | `messageId#occurredAt` | Pregunta si el Engine está funcionando. |
| `HEALTH_RESULT` | Engine --> Monitor | `correlationId#OK/KO#sessionId` | Devuelve su estado y la sesión activa, si existe. |

Ejemplos:

```text
ENGINE_HELLO#msg-10#WS-01
ENGINE_HELLO_RESULT#msg-10#OK##qWx0...
ENGINE_KEY_UPDATE#msg-12#nUy1...
HEALTH_CHECK#msg-11#2026-12-07T12:00:00Z
HEALTH_RESULT#msg-11#OK#session-01
```

La clave solo existe en memoria del Engine. Si el Monitor aún no tiene clave (por ejemplo, porque no se ha autenticado), responde `ENGINE_HELLO_RESULT` con `ERROR` y el código `NO_KEY`, y el Engine no arranca el servicio.

Si el Engine responde `KO` o no responde antes del timeout, el Monitor envía un `INCIDENT` a Central y cuando vuelve a responder `OK`, envía `RECOVERY`.

Las órdenes de riego no se enviarán por este socket, el Engine las recibe mediante Kafka, así se mantiene separada la comprobación de salud de los eventos de negocio.

## 6. Eventos Kafka

Los valores de Kafka se enviarán en JSON UTF-8. Todos los eventos incluirán:

```json
{
  "schemaVersion": 1,
  "eventId": "uuid",
  "eventType": "TIPO_DEL_EVENTO",
  "occurredAt": "2026-12-07T12:00:00Z"
}
```

### Topics

| Topic | Productor | Consumidor | Clave | Uso |
|---|---|---|---|---|
| `wm.watering.requests` | `WM_FO`, `WM_WS_E` o `WM_Central` | `WM_Central` | `stationId` | Solicitudes de riego. |
| `wm.fo.queries` | `WM_FO` | `WM_Central` | `operatorId` | Consulta de estaciones disponibles. |
| `wm.station.commands` | `WM_Central` | `WM_WS_E` | `stationId` | Inicio, parada, bloqueo y activación. |
| `wm.station.telemetry` | `WM_WS_E` | `WM_Central` | `stationId` | Caudal y volumen durante el riego. |
| `wm.station.results` | `WM_WS_E` | `WM_Central` | `stationId` | Confirmación de órdenes y resumen final. |
| `wm.fo.<operatorId>.events` | `WM_Central` | `WM_FO` indicado | `requestId` o `sessionId` | Respuestas y eventos dirigidos a un operario concreto. |

Se usará un topic de eventos por operario. De esta forma, cada `WM_FO` consume solamente sus mensajes.

### Mensajes cifrados

Los mensajes entre Central y Engine (`wm.station.commands`, `wm.station.telemetry`, `wm.station.results` y las solicitudes publicadas por el Engine en `wm.watering.requests`) se envían dentro de un sobre:

```json
{
  "schemaVersion": 1,
  "stationId": "WS-01",
  "enc": "base64"
}
```

`enc` contiene `iv (12 bytes) + JSON cifrado + etiqueta GCM (16 bytes)` en Base64. El JSON cifrado es el evento completo tal y como se describe en este documento. El `stationId` queda en claro porque el receptor necesita saber qué clave usar, y coincide con la clave del registro Kafka.

Las solicitudes de `WM_FO` y los topics `wm.fo.*` no se cifran. Central acepta en `wm.watering.requests` tanto el formato en claro (FO) como el sobre cifrado (Engine).

Los ejemplos siguientes muestran el contenido del evento antes de cifrar.

### Solicitud de riego

```json
{
  "schemaVersion": 1,
  "eventId": "event-01",
  "eventType": "WATERING_REQUESTED",
  "occurredAt": "2026-12-07T12:00:00Z",
  "requestId": "request-01",
  "stationId": "WS-01",
  "operatorId": "OP-01",
  "durationSeconds": 120,
  "sourceIp": "192.168.1.10"
}
```

`sourceIp` es la dirección del FO y se usa en la auditoría.

Central comprueba que el operario existe y que la estación está `AVAILABLE` y sin `commError`. Después publica `WATERING_AUTHORIZED` o `WATERING_DENIED` en el topic del operario.

### Orden para la estación

```json
{
  "schemaVersion": 1,
  "eventId": "event-02",
  "eventType": "START_WATERING",
  "occurredAt": "2026-12-07T12:00:01Z",
  "requestId": "request-01",
  "sessionId": "session-01",
  "stationId": "WS-01",
  "operatorId": "OP-01",
  "durationSeconds": 120
}
```

Otros valores posibles de `eventType` serán:

- `STOP_WATERING`
- `BLOCK_STATION`
- `ACTIVATE_STATION`

`BLOCK_STATION` se envía cuando aparece la primera causa de bloqueo (manual, climática o revocación de claves). `ACTIVATE_STATION` solo se envía cuando desaparece la última.

### Telemetría

```json
{
  "schemaVersion": 1,
  "eventId": "event-03",
  "eventType": "WATERING_TELEMETRY",
  "occurredAt": "2026-12-07T12:00:02Z",
  "stationId": "WS-01",
  "operatorId": "OP-01",
  "requestId": "request-01",
  "sessionId": "session-01",
  "sequence": 1,
  "flowLitresPerMinute": 12.5,
  "volumeLitres": 0.21
}
```

El Engine enviará telemetría cada segundo mientras esté regando. Central actualizará su estado y reenviará los datos, sin cifrar, al topic del operario que inició ese riego.

### Resultado final

Al terminar, el Engine publicará `WATERING_FINISHED` con:

- `sessionId`
- `stationId`
- `operatorId`
- `reason`
- `durationSeconds`
- `volumeLitres`

Los motivos de finalización serán, como mínimo:

- `TIME_LIMIT`
- `MANUAL_STOP`
- `LEAK`
- `BLOCKED`

## 7. API REST de WM_Registry

Se publica sobre HTTPS. En Railway se usa el certificado del dominio y, en pruebas locales, un certificado autofirmado generado con OpenSSL. Los datos de la estación nunca viajan en claro.

Las operaciones de alta, baja y listado exigen la cabecera `X-Registry-Key`, con una clave de acceso configurada en el servidor. La obtención del token exige la credencial de la estación.

| Método y ruta | Cuerpo | Respuesta | Función |
|---|---|---|---|
| `POST /registry/stations` | `{"stationId","location"}` | `201 {"stationId","credential"}` | Da de alta una estación. La credencial se muestra una sola vez. |
| `POST /registry/auth` | `{"stationId","credential"}` | `200 {"token","expiresAt"}` | Devuelve un token. |
| `DELETE /registry/stations/{id}` | - | `204` | Da de baja una estación. |
| `GET /registry/stations` | - | `200 [{"stationId","location","registeredAt"}]` | Lista las estaciones registradas. |

Errores: `400` (datos inválidos), `401` (credencial o clave de acceso incorrecta), `404` (estación no registrada), `409` (la estación ya está registrada). Todas las respuestas de error tienen la forma `{"error":"mensaje","code":"CODIGO"}`.

La credencial se guarda hasheada en la base de datos del Registry.

### Token

El token tiene la forma `base64url(payload).base64url(firma)`:

```json
{ "sid": "WS-01", "loc": "Parque El Palmeral", "iat": 1796640000, "exp": 1796641800 }
```

La firma es `HMAC-SHA256(secreto, payload)`. El secreto (`REGISTRY_TOKEN_SECRET`) lo comparten WM_Registry y WM_Central mediante una variable de entorno, no está en el código. La duración (`TOKEN_TTL_MINUTES`) es configurable. Central valida el token sin llamar al Registry.

## 8. API REST de API_Central

Se publica sobre HTTPS. Las consultas (`GET`) son públicas para que las use el Front. Las operaciones que modifican datos exigen la cabecera `X-Api-Key`.

| Método y ruta | Función |
|---|---|
| `GET /api/v1/stations` | Estado de todas las estaciones. |
| `GET /api/v1/stations/{id}` | Estado de una estación. |
| `GET /api/v1/operators` | Operarios y su actividad. |
| `GET /api/v1/sessions?active=true` | Riegos en curso o recientes. |
| `GET /api/v1/audit` | Últimos eventos de auditoría. |
| `GET /api/v1/logs` | Últimos mensajes de Central. |
| `GET /api/v1/health` | Estado de API_Central y de su conexión con Central. |
| `PUT /api/v1/weather/{stationId}` | WM_W informa del clima y de la alerta. |
| `DELETE /api/v1/weather/{stationId}/alert` | WM_W cancela la alerta. |

Ejemplo de estación:

```json
{
  "stationId": "WS-01",
  "location": "Parque El Palmeral",
  "status": "WATERING",
  "registered": true,
  "active": true,
  "tokenExpiresAt": "2026-12-07T12:30:00Z",
  "flowLpm": 12.5,
  "volumeLitres": 3.2,
  "operatorId": "OP-01",
  "commError": false,
  "blockReasons": [],
  "weather": { "city": "Alicante", "tempC": 14.2, "condition": "Clear", "alert": false }
}
```

Ejemplo de `PUT /api/v1/weather/WS-01`:

```json
{ "city": "Alicante", "tempC": -1.5, "condition": "Snow", "alert": true, "reason": "TEMP_BELOW_ZERO" }
```

Si WM_Central no responde, API_Central contesta `503 {"error":"Imposible conectar con WM_Central","code":"CENTRAL_UNAVAILABLE"}`.

## 9. Interfaz interna de WM_Central

WM_Central mantiene un servidor HTTP interno, no pensado para el público, que solo atiende peticiones con la cabecera `X-Internal-Key`. Sirve para que API_Central lea el estado y reenvíe las alertas.

| Método y ruta | Función |
|---|---|
| `GET /internal/stations` | Estado de las estaciones. |
| `GET /internal/operators` | Operarios. |
| `GET /internal/sessions` | Riegos. |
| `GET /internal/audit` | Auditoría. |
| `GET /internal/logs` | Mensajes recientes. |
| `POST /internal/weather` | Alerta o cancelación de una estación (`stationId`, `alert`, `city`, `tempC`, `condition`). |

Desaparecen las páginas HTML, `/altas` y `/api/registro` de la Release 1.

## 10. Cifrado simétrico

- Algoritmo: AES-256 en modo GCM. Cifra y autentica el mensaje: si la clave es distinta o el mensaje se ha modificado, el descifrado falla, lo que permite detectar claves incorrectas y manipulaciones.
- Una clave distinta por estación, generada por Central en cada autenticación.
- `iv` aleatorio de 12 bytes para cada mensaje.
- Las claves no están en el código: viven en SQLite (Central) y en memoria (Monitor y Engine).
- Al revocar, se borra la clave de la estación en Central.

## 11. Grupos de consumidores

- Central usará un grupo propio para solicitudes, consultas, telemetría y resultados.
- Cada `WM_FO` usará un grupo basado en su identificador, por ejemplo `wm-fo-OP-01`.
- Los Engine no deben compartir un grupo si eso puede hacer que una orden para una estación sea recibida únicamente por otra. En la implementación se decidirá entre asignar particiones o filtrar por `stationId`.

## 12. Duplicados y errores

Kafka puede volver a entregar un evento. Por tanto:

- Central guardará los `requestId` ya procesados.
- Una solicitud repetida no creará otro riego, sino que devolverá la respuesta anterior.
- Los resultados finales se guardarán una sola vez por `sessionId`.
- Los consumidores confirmarán el offset después de procesar correctamente el evento.

Errores principales:

| Código | Significado |
|---|---|
| `MALFORMED_MESSAGE` | El mensaje recibido no se puede interpretar. |
| `UNKNOWN_OPERATION` | La operación indicada no existe. |
| `BAD_FIELD_COUNT` | Faltan campos en el mensaje. |
| `INVALID_FIELD` | Un campo no tiene un valor válido. |
| `UNKNOWN_STATION` | La estación no está registrada. |
| `UNKNOWN_OPERATOR` | El operario no está registrado. |
| `STATION_NOT_AVAILABLE` | La estación no puede empezar otro riego. |
| `DUPLICATE_REQUEST` | La solicitud ya se había procesado. |
| `ENGINE_KO` | El Engine ha informado de un fallo. |
| `ENGINE_TIMEOUT` | El Engine no ha respondido a tiempo. |
| `UNKNOWN_SESSION` | No existe la sesión indicada. |
| `PERSISTENCE_ERROR` | No se ha podido guardar la operación en SQLite. |
| `KAFKA_UNAVAILABLE` | No se puede conectar con Kafka. |
| `TOKEN_INVALID` | El token no tiene formato o firma válidos. |
| `TOKEN_EXPIRED` | El token ha caducado. |
| `KEY_REVOKED` | Las claves de la estación han sido revocadas. |
| `NO_KEY` | La estación aún no dispone de clave. |
| `DECRYPT_FAILED` | No se puede descifrar el mensaje: clave distinta o mensaje alterado. |
| `REGISTRY_UNAVAILABLE` | WM_Registry no responde. |
| `CENTRAL_UNAVAILABLE` | WM_Central no responde. |
| `WEATHER_UNAVAILABLE` | No se puede consultar OpenWeather. |

Un mensaje que no se puede descifrar no se descarta en silencio: se registra en la auditoría, se activa `commError` para la estación y se muestra en Central, el Front y el Engine. El siguiente mensaje que se descifre correctamente limpia `commError` y muestra un mensaje de restauración. Los mensajes Kafka no descifrables se descartan confirmando su offset de forma explícita.

## 13. Auditoría

Central guarda un registro estructurado de eventos en la tabla `audit_log`. Cada registro tiene:

- `ts`: fecha y hora del evento (UTC).
- `actor`: quién lo origina, por ejemplo `WS-01`, `OP-01`, `CENTRAL` o `WM_W`.
- `sourceIp`: IP de la estación (la enviada en `AUTH`) o del FO (`sourceIp`).
- `action`: qué ocurre.
- `detail`: parámetros o descripción.

Acciones registradas, como mínimo: `AUTH_OK`, `AUTH_FAIL` (con el código de error), `KEY_REVOKED`, `KEY_REISSUED`, `DECRYPT_FAILED`, `COMM_RESTORED`, `STATION_STATE_CHANGED`, `WATERING_REQUESTED`, `WATERING_DENIED`, `WATERING_STARTED`, `WATERING_FINISHED`, `LEAK_DETECTED`, `LEAK_RECOVERED`, `STATION_BLOCKED`, `STATION_ACTIVATED`, `WEATHER_ALERT`, `WEATHER_CLEARED` y `ERROR`.

Ejemplo:

```text
2026-12-07T12:03:10Z | WS-01 | 192.168.1.20 | AUTH_FAIL | TOKEN_EXPIRED
```

Además, se escribe cada registro en el log de Central en formato de una línea.

## 14. Recuperación

Para no perder las operaciones importantes:

- Las solicitudes tendrán `requestId` y las sesiones `sessionId`.
- Central guardará en SQLite las solicitudes, sesiones, incidencias, claves y bloqueos antes de darlos por procesados.
- Si un FO se desconecta, el riego continuará y al volver podrá consultar o recibir el resultado.
- Si Central se reinicia, recuperará de SQLite las estaciones, claves y sesiones conocidas.
- Si cae WM_Registry, API_Central, WM_W o el Front, el riego continúa.
- La telemetría pendiente y los reintentos se concretarán en las tareas de Kafka y resiliencia.

## 15. Decisiones tomadas

1. Los mensajes de socket utilizarán campos separados por `#` y se enviarán mediante `readUTF()` y `writeUTF()`.
2. El socket Monitor-Central usa TLS y, después de `AUTH`, tramas `ENC` con AES-256-GCM.
3. Las estaciones se dan de alta en WM_Registry, que devuelve una credencial y, al autenticarse, un token firmado y caducable.
4. Central valida el token con un secreto compartido por variable de entorno, sin llamar al Registry.
5. Central genera una clave simétrica distinta por estación en cada autenticación y la devuelve en `AUTH_RESULT`.
6. El Monitor entrega la clave al Engine por el socket Monitor-Engine.
7. Los mensajes Kafka entre Central y Engine van en un sobre cifrado con el `stationId` en claro. Los de FO no se cifran.
8. Central solo acepta operarios previamente registrados en SQLite.
9. Las solicitudes, órdenes, telemetría y resultados se enviarán mediante Kafka.
10. Se usará un topic de respuesta por operario para que no reciba mensajes de otros.
11. La alerta climática no detiene un riego en curso: se aplica el bloqueo cuando este termina.
12. API_Central es un servicio independiente que consulta la interfaz interna de Central.
13. Los tiempos de heartbeat, timeout y caducidad del token serán configurables.
14. Los secretos y las claves no se guardan en el código.

## 16. Decisiones pendientes

1. Valor exacto del timeout Monitor-Central.
2. Valor exacto del timeout Monitor-Engine.
3. Duración del token (`TOKEN_TTL_MINUTES`).
4. Número de particiones de cada topic.
5. Forma definitiva de repartir órdenes Kafka entre varios Engine.
6. Política de retención y reintentos.
7. Mecanismo de almacenamiento temporal si Kafka no está disponible.
8. Valorar si se añade STX/ETX/LRC.
9. Valorar mecanismos de seguridad de Kafka (SSL/TLS, SASL, ACL) como extra.
10. Valorar identificar las estaciones ante WM_Registry mediante un certificado autofirmado como extra.
