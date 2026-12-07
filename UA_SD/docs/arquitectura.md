# Arquitectura de Water Management - Release 2

El sistema permite:

- Registrar estaciones de forma segura mediante un servicio REST (WM_Registry)
- Autenticar estaciones con tokens caducables y cifrar sus mensajes
- Monitorizar su estado
- Solicitar y autorizar riegos
- Simular caudal y volumen
- Detectar fugas
- Suspender el riego cuando hay helada o lluvia (WM_W)
- Bloquear y reactivar estaciones, y revocar sus claves
- Consultar la información desde una aplicación de operarios y desde un Front web
- Auditar los eventos de seguridad y de operación

## 1. Componentes

### WM_Central

Núcleo del sistema. Gestiona las estaciones, consulta SQLite, procesa solicitudes de riego, publica y consume eventos Kafka, valida los tokens de las estaciones, genera y guarda una clave simétrica por estación, gestiona los bloqueos (manual, climático y por revocación de claves) y registra la auditoría. Expone una interfaz HTTP interna, protegida con clave, que solo consume API_Central.

### WM_Registry (nuevo)

Servicio REST sobre HTTPS donde las estaciones se dan de alta y de baja con su ID y su localización. Guarda las credenciales (hasheadas) en su propia base de datos y emite tokens firmados con caducidad. Puede consumirlo cualquier aplicación que se autentique (WM_WS_M, Postman, ...).

### API_Central (nuevo)

Servicio REST sobre HTTPS, independiente de WM_Central. Ofrece el estado de estaciones, operarios, riegos, clima, alertas y auditoría. Lo consumen el Front y WM_W. Obtiene los datos de la interfaz interna de WM_Central. Si WM_Central no responde, devuelve un error controlado.

### WM_W - Weather Control Office (nuevo)

Cada 4 segundos consulta OpenWeather para las ciudades de las estaciones. Si la temperatura baja de 0 ºC o llueve, notifica la alerta a API_Central. Cuando el clima vuelve a ser favorable, notifica la cancelación. Las ciudades se pueden cambiar en ejecución mediante un menú o un fichero, sin reiniciar.

### Front (nuevo)

Página web que consulta API_Central y muestra el panel de control: estaciones (registro, activación, token, localización, estado), riegos en curso, operarios, clima, alertas y errores. Se puede abrir desde varios navegadores a la vez.

### WM_WS_M

Se autentica en WM_Central, supervisa el Engine y notifica problemas de salud. Dispone de un menú para registrarse en WM_Registry, autenticarse y reautenticarse (por ejemplo, tras una revocación de claves).

### WM_WS_E

Es el Engine de una estación. Simula la electroválvula, el caudalímetro, el riego, el volumen acumulado y los fallos de la estación. Cifra y descifra sus mensajes Kafka con la clave de su estación.

### WM_FO

Aplicación utilizada por los operarios para solicitar y supervisar los riegos. No cambia su funcionalidad ni cifra sus mensajes con Central.

### SQLite

Base de datos de WM_Central: estaciones, operarios, sesiones de riego, incidencias, claves por estación, estado del clima y registro de auditoría. WM_Registry tiene su propia base SQLite con las estaciones registradas y sus credenciales.

### Apache Kafka

Sistema de streaming de eventos utilizado para desacoplar las solicitudes, las respuestas, la telemetría, las incidencias y las órdenes de riego.

## 2. Comunicaciones

### Sockets TCP

- WM_WS_M con WM_Central: socket seguro (TLS). Autenticación con token y, después, tramas cifradas con la clave simétrica de la estación.
- WM_WS_M con WM_WS_E: identificación del Engine, entrega de la clave simétrica y comprobación de salud.

### Kafka

Se utiliza para transmitir eventos:

- Solicitudes de riego.
- Autorizaciones y denegaciones.
- Telemetría durante riego.
- Órdenes de inicio, parada, bloqueo y activación.
- Resultados de los servicios.
- Avisos al operario sobre incidencias de su riego.

Los mensajes entre WM_Central y WM_WS_E van cifrados. Los de WM_FO no.

### API REST sobre HTTPS

| Origen | Destino | Uso |
|---|---|---|
| WM_WS_M | WM_Registry | Alta, baja y obtención del token |
| WM_W | API_Central | Notificar clima y alertas |
| Front | API_Central | Consultar el estado global |
| API_Central | WM_Central (interna) | Leer estado y enviar alertas |
| Postman u otras apps | WM_Registry y API_Central | Consumo externo con autenticación |

## 3. Flujo de registro y autenticación

1. WM_WS_M llama a `POST /registry/stations` con su ID y su localización.
2. WM_Registry guarda la estación y devuelve una credencial. El Monitor la guarda en un fichero local.
3. WM_WS_M llama a `POST /registry/auth` con el ID y la credencial. Si la estación no está registrada, recibe una denegación.
4. WM_Registry devuelve un token firmado con fecha de caducidad.
5. WM_WS_M abre un socket TLS con WM_Central y envía `AUTH` con el token.
6. WM_Central comprueba la firma y la caducidad. Si son correctas, crea o actualiza la estación con los datos del token, genera una clave simétrica nueva y la devuelve en `AUTH_RESULT`.
7. WM_WS_M entrega la clave a WM_WS_E cuando este se identifica.
8. A partir de aquí, las tramas del socket y los mensajes Kafka con el Engine van cifrados.
9. La estación queda `AVAILABLE` cuando el Monitor confirma que el Engine responde correctamente.

Si WM_Registry no responde pero el token sigue siendo válido, la estación puede autenticarse igualmente. Si el token ha caducado, el Monitor muestra "WM_Registry no responde".

## 4. Flujo de riego

1. WM_FO solicita un riego.
2. La solicitud se publica en Kafka.
3. WM_Central recibe la solicitud.
4. WM_Central comprueba el estado de la estación.
5. Si está disponible, autoriza el riego.
6. La orden, cifrada, llega a la estación.
7. WM_WS_E descifra la orden e inicia la simulación del riego.
8. La estación envía caudal y volumen periódicamente, cifrados.
9. WM_Central actualiza SQLite y expone los datos a API_Central.
10. El riego termina por tiempo, orden manual o incidencia.
11. Se envía un resumen al operario.

## 5. Flujo de alerta climática

1. WM_W consulta OpenWeather cada 4 segundos para cada ciudad.
2. Si hay helada o lluvia, envía `PUT /api/v1/weather/{stationId}` a API_Central con la alerta activa.
3. API_Central reenvía la alerta a WM_Central.
4. Si la estación no está regando, WM_Central la bloquea y envía la orden de parada.
5. Si está regando, WM_Central marca la alerta como pendiente, deja terminar el riego y la bloquea al guardar su resultado.
6. Cuando el clima vuelve a ser favorable, WM_W cancela la alerta. WM_Central retira el bloqueo climático y reactiva la estación si no queda otro motivo de bloqueo.

## 6. Flujo de revocación de claves

1. Desde el menú de WM_Central se elige una estación y se pulsa restaurar claves.
2. WM_Central ordena el bloqueo, borra la clave de la estación y la deja fuera de servicio.
3. El Monitor y el Engine detectan que sus mensajes ya no son válidos y lo muestran.
4. Desde el menú del Monitor se elige reautenticar: obtiene un token nuevo, se autentica y recibe una clave nueva.
5. El Monitor entrega la clave nueva al Engine y WM_Central retira el bloqueo por revocación.

## 7. Estados de una estación

- `AVAILABLE`: DISPONIBLE.
- `WATERING`: REGANDO.
- `LEAK`: FUGA.
- `OUT_OF_SERVICE`: FUERA_SERVICIO.
- `DISCONNECTED`: DESCONECTADA.

Además, una estación puede tener un indicador de error de comunicación cuando WM_Central o el Engine no pueden descifrar sus mensajes. Los detalles están en `estados-ws.md`.

## 8. Despliegue previsto

| Lugar | Módulos |
|---|---|
| Cloud (Railway) | WM_Central, SQLite, Kafka, WM_Registry, API_Central, Front |
| PC de laboratorio 1 | WM_FO y WM_W |
| PC de laboratorio 2 | WM_WS_M y WM_WS_E |

Todos los módulos se despliegan mediante Docker. Los parámetros (API key de OpenWeather, direcciones de WM_Registry y API_Central, secretos y claves) se pasan por variables de entorno o ficheros, nunca en el código. El código se organiza en carpetas WM_Central, WM_WS, WM_FO, WM_Registry, API_Central, WM_Front y WM_W, más los prompts y los ficheros `Readme.md` y `Nombres.txt`.
