# Estados de una Watering Station - Release 2

## 1. Estados

| Estado | Texto mostrado | Color | Significado |
|---|---|---|---|
| `AVAILABLE` | Disponible | Verde | El Monitor y el Engine funcionan, la estación no está bloqueada y no hay ningún riego activo. |
| `WATERING` | Regando | Verde parpadeante o similar | Hay un riego autorizado y el Engine ha confirmado que está regando. |
| `LEAK` | Fuga / Averiada | Rojo | El Engine responde `KO`, no responde o se ha detectado una fuga. |
| `OUT_OF_SERVICE` | Fuera de servicio | Naranja | La estación está bloqueada: por orden de Central, por alerta climática o por revocación de claves. |
| `DISCONNECTED` | Desconectada | Gris | Central no recibe mensajes de vida del Monitor. |

La causa de una avería se guarda por separado, por ejemplo `ENGINE_KO`, `ENGINE_TIMEOUT` o `LEAK_SENSOR`. Estas causas no son estados nuevos.

La causa de un bloqueo también se guarda por separado y no es un estado nuevo: `MANUAL`, `WEATHER` o `KEY_REVOKED`. Una estación puede tener varias causas a la vez.

## 2. Información necesaria

Central calculará el estado visible a partir de estos datos:

- `monitorConnected`: indica si Central recibe mensajes del Monitor.
- `engineHealth`: puede ser `OK`, `KO` o `UNKNOWN`.
- `manualBlock`: bloqueo ordenado desde Central.
- `weatherBlock`: bloqueo por alerta climática activa.
- `keyRevoked`: las claves de la estación han sido revocadas.
- `blocked`: es verdadero si hay alguna de las tres causas anteriores.
- `weatherPending`: hay una alerta climática recibida durante un riego, a la espera de que termine.
- `activeSessionId`: sesión de riego activa, si existe.
- `incidentCause`: causa de la incidencia actual, si existe.
- `commError`: indicador de que Central o el Engine no pueden descifrar los mensajes de la estación.

Cuando Central arranca, carga las estaciones de SQLite y las muestra como `DISCONNECTED` hasta que sus Monitores se autentiquen. Las estaciones ya no se precargan: se crean o actualizan cuando el Monitor presenta un token válido emitido por WM_Registry.

## 3. Prioridad de estados

Si coinciden varias situaciones, se aplicará este orden:

1. Si el Monitor no está conectado: `DISCONNECTED`.
2. Si está conectado pero hay algún bloqueo (`manualBlock`, `weatherBlock` o `keyRevoked`): `OUT_OF_SERVICE`.
3. Si está conectada, no está bloqueada y el Engine está averiado: `LEAK`.
4. Si todo está correcto y existe un riego activo: `WATERING`.
5. Si todo está correcto y no hay riego: `AVAILABLE`.

El indicador `commError` no cambia el estado visible, pero se muestra junto a él y bloquea nuevas solicitudes de riego mientras exista.

Por ejemplo, si una estación bloqueada también tiene el Engine en `KO`, seguirá mostrando `OUT_OF_SERVICE`. Al activarla, pasará a `LEAK`, no a `AVAILABLE`, ya que la avería todavía existe. Si la estación tiene un bloqueo manual y además una alerta climática, al cancelarse la alerta seguirá en `OUT_OF_SERVICE` por el bloqueo manual.

## 4. Transiciones

| Estado actual | Evento | Estado nuevo | Acción |
|---|---|---|---|
| Inicio de Central | La estación está guardada pero el Monitor no ha conectado | `DISCONNECTED` | Mostrarla en gris y rechazar nuevos riegos. |
| `DISCONNECTED` | Monitor se autentica con token válido y Engine responde `OK` | `AVAILABLE` | Crear o actualizar la estación, generar la clave, actualizar la última conexión y permitir solicitudes. |
| `DISCONNECTED` | Monitor se autentica y Engine responde `KO` o no responde | `LEAK` | Guardar la incidencia y rechazar solicitudes. |
| `DISCONNECTED` | Monitor presenta un token caducado o inválido | `DISCONNECTED` | Rechazar la autenticación y registrarla en la auditoría. |
| `AVAILABLE` | Central autoriza y Engine confirma el inicio | `WATERING` | Abrir la sesión y mostrar operario, caudal y volumen. |
| `AVAILABLE` | Central ordena bloquear | `OUT_OF_SERVICE` | Activar `manualBlock`, guardar el bloqueo y rechazar solicitudes. |
| `AVAILABLE` | Llega una alerta climática | `OUT_OF_SERVICE` | Activar `weatherBlock`, ordenar el bloqueo al Engine y rechazar solicitudes. |
| `AVAILABLE` | Central restaura las claves | `OUT_OF_SERVICE` | Activar `keyRevoked`, ordenar el bloqueo, borrar la clave y rechazar solicitudes. |
| `WATERING` | Termina el tiempo o se solicita una parada manual | `AVAILABLE` | Cerrar la electroválvula y guardar el resumen. |
| `WATERING` | Engine responde `KO`, hay timeout o se detecta fuga | `LEAK` | Parar el riego, guardar la incidencia y avisar a Central y al FO. |
| `WATERING` | Central ordena bloquear | `OUT_OF_SERVICE` | Parar el riego y guardar el resultado con motivo `BLOCKED`. |
| `WATERING` | Llega una alerta climática | `WATERING` | Activar `weatherPending`. El riego termina con normalidad. |
| `WATERING` | Termina el riego con `weatherPending` activo | `OUT_OF_SERVICE` | Guardar el resultado, activar `weatherBlock` y ordenar el bloqueo. |
| `WATERING` | Se cancela la alerta antes de que acabe el riego | `WATERING` | Desactivar `weatherPending`. No se bloquea. |
| `WATERING` | Central restaura las claves | `OUT_OF_SERVICE` | Parar el riego con motivo `BLOCKED`, activar `keyRevoked` y borrar la clave. |
| Cualquier estado conectado | Se pierde el Monitor | `DISCONNECTED` | No aceptar nuevos riegos y conservar la sesión y los últimos datos. |
| `LEAK` | Engine se recupera y no existe bloqueo | `AVAILABLE` | Cerrar la incidencia. |
| `OUT_OF_SERVICE` | Central activa (solo quita `manualBlock`) y no queda otro bloqueo y Engine está sano | `AVAILABLE` | Quitar el bloqueo manual y ordenar la activación. |
| `OUT_OF_SERVICE` | Central activa pero Engine sigue averiado y no queda otro bloqueo | `LEAK` | Quitar el bloqueo, pero mantener la avería. |
| `OUT_OF_SERVICE` | Central activa pero queda `weatherBlock` o `keyRevoked` | `OUT_OF_SERVICE` | Quitar solo el bloqueo manual. |
| `OUT_OF_SERVICE` | Se cancela la alerta climática y no queda otro bloqueo | `AVAILABLE` o `LEAK` | Quitar `weatherBlock`, ordenar la activación y recalcular. |
| `OUT_OF_SERVICE` | Se cancela la alerta climática pero queda otro bloqueo | `OUT_OF_SERVICE` | Quitar solo `weatherBlock`. |
| `OUT_OF_SERVICE` con `keyRevoked` | El Monitor se reautentica y obtiene una clave nueva | `AVAILABLE` o `LEAK` o `OUT_OF_SERVICE` | Quitar `keyRevoked`, entregar la clave nueva al Engine y recalcular según los demás bloqueos. |
| `DISCONNECTED` | Central intenta activar sin Monitor | `DISCONNECTED` | Registrar la intención si procede, pero esperar al Monitor. |
| Cualquiera | Central no puede descifrar un mensaje de la estación | Sin cambio | Activar `commError`, registrar la auditoría y mostrar el error. |
| Cualquiera con `commError` | Central descifra correctamente un mensaje de la estación | Sin cambio | Desactivar `commError` y mostrar el mensaje de restauración. |

## 5. Reglas del riego

- Solo se puede iniciar un riego desde `AVAILABLE` y sin `commError`.
- La estación pasa a `WATERING` cuando Central lo autoriza y el Engine confirma que ha comenzado.
- `LEAK`, `OUT_OF_SERVICE` y `DISCONNECTED` rechazan nuevas solicitudes.
- Una fuga durante un riego obliga a detenerlo inmediatamente.
- Un bloqueo manual o una revocación de claves durante un riego obligan a detenerlo.
- Una alerta climática durante un riego no lo detiene: el riego termina con normalidad y después la estación pasa a `OUT_OF_SERVICE`.
- Al terminar un riego se guarda su duración, volumen y motivo de finalización.
- Un mensaje repetido no puede crear una segunda sesión ni guardar dos veces el mismo resultado.
- La orden de activación al Engine solo se envía cuando no queda ninguna causa de bloqueo.

## 6. Caídas y recuperación

### Caída del Monitor

Si Central deja de recibir mensajes del Monitor, muestra la estación como `DISCONNECTED` y no admite nuevos riegos.

Si había un riego activo y el Engine sigue funcionando, este puede terminar el servicio que ya tenía autorizado. Cuando el Monitor y Central recuperen la comunicación, se reconciliará el estado y se guardará el resultado. Si también ha caído el Engine, se conserva la última información disponible hasta su recuperación.

Al volver, el Monitor se autentica de nuevo. Si su token ha caducado, pide uno nuevo a WM_Registry.

### Caída del Engine

El Monitor detecta el fallo porque recibe `KO` o porque vence el timeout. Entonces informa a Central, la estación pasa a `LEAK` y el riego activo se considera interrumpido. El volumen medido hasta ese momento no se borra.

Cuando el Engine vuelve a responder `OK`, el Monitor informa de la recuperación. La estación pasa a `AVAILABLE` solamente si no está bloqueada y no mantiene otra incidencia. Al reconectar, el Monitor le entrega de nuevo la clave.

### Caída de Central

Las estaciones que ya estén regando continúan hasta finalizar el servicio. Mientras Central esté caída no se aceptan nuevos riegos. Al recuperarse, Central consulta SQLite y los eventos pendientes para reconstruir el estado, incluidas las claves guardadas y los bloqueos. API_Central y el Front muestran "Imposible conectar con WM_Central".

### Caída de WM_Registry

No afecta al riego. Las estaciones ya autenticadas siguen funcionando. No se pueden dar altas ni bajas, y una estación cuyo token haya caducado no puede reautenticarse hasta que vuelva. El Monitor muestra "WM_Registry no responde".

### Caída de API_Central o del Front

No afecta al riego ni a Central. El Front muestra el error de conexión y se recupera solo cuando vuelve API_Central.

### Caída de WM_W

No afecta al riego. No llegan nuevas alertas, pero las alertas ya activas se mantienen hasta que WM_W las cancele. El Front muestra "Imposible acceder al clima".

### Claves distintas en los dos extremos

Si la clave de una estación cambia en un solo extremo, los mensajes no se pueden descifrar. Central y el Engine lo detectan, activan `commError` y lo muestran ("Mensajes no comprensibles" en Central y el Front, y "Mensajes con WM_Central no comprensibles" en el Engine). Cuando las claves vuelven a coincidir, el siguiente mensaje válido restaura el estado y se muestra el mensaje de restauración.

## 7. Casos que no cambian el estado

Los siguientes mensajes no deben cambiar el estado por sí solos:

- Un heartbeat repetido.
- Un evento Kafka duplicado.
- Una recuperación antigua recibida después de una avería más reciente.
- Una respuesta relacionada con una sesión que ya ha finalizado.
- Una alerta climática repetida para una estación que ya tiene `weatherBlock` o `weatherPending`.
- Una cancelación climática para una estación sin alerta.

Para detectar mensajes repetidos o antiguos utilizaremos: `messageId`, `eventId`, `requestId`, `sessionId` y la fecha del evento.

## 8. Pruebas previstas

1. Arrancar Central con una estación guardada y el Monitor apagado: aparece `DISCONNECTED`.
2. Conectar Monitor y Engine sanos con token válido: pasa a `AVAILABLE`.
3. Intentar autenticar una estación no registrada en WM_Registry: se deniega.
4. Intentar autenticar con un token caducado: se rechaza y queda en la auditoría.
5. Solicitar un riego válido: pasa a `WATERING`.
6. Solicitar riego en `LEAK`, `OUT_OF_SERVICE` o `DISCONNECTED`: se deniega.
7. Simular `KO` durante un riego: pasa a `LEAK` y se detiene.
8. Bloquear durante un riego: pasa a `OUT_OF_SERVICE` y se detiene.
9. Finalizar normalmente: vuelve a `AVAILABLE` y guarda un único resumen.
10. Recuperar un Engine averiado: vuelve a `AVAILABLE` si no está bloqueada.
11. Activar una estación bloqueada con Engine averiado: pasa a `LEAK`.
12. Cerrar el Monitor: Central muestra `DISCONNECTED`.
13. Recuperar el Monitor: Central calcula de nuevo el estado real.
14. Repetir mensajes: no se crean sesiones ni resultados duplicados.
15. Alerta climática con la estación libre: pasa a `OUT_OF_SERVICE` al instante.
16. Alerta climática durante un riego: el riego termina y después pasa a `OUT_OF_SERVICE`.
17. Cancelar la alerta: la estación se restaura si no tiene otro bloqueo.
18. Alerta climática con bloqueo manual previo: al cancelar la alerta sigue en `OUT_OF_SERVICE`.
19. Cambiar la clave en un solo extremo: aparece `commError` en Central, Front y Engine, y desaparece al corregirla.
20. Restaurar las claves de una estación: queda en `OUT_OF_SERVICE` hasta que el Monitor se reautentique desde su menú.
21. Parar por separado WM_Registry, API_Central, WM_W y el Front con un riego en curso: el riego no se interrumpe.
