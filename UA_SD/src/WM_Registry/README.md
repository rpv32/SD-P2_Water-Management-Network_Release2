# WM_Registry

Servicio REST de alta/baja de estaciones y emision de tokens caducables (Release 2). Sin dependencias: solo Node.js >= 18.

## Arrancar en local con HTTPS (certificado autofirmado, como en el tutorial)

```bash
openssl req -x509 -nodes -days 365 -newkey rsa:2048 -keyout key.pem -out cert.pem \
  -subj "/C=ES/ST=Comunidad Valenciana/L=Alicante/O=UA/OU=SD/CN=localhost"

export REGISTRY_TOKEN_SECRET=un-secreto-largo
export REGISTRY_API_KEY=clave-admin
export CERT_FILE=./cert.pem KEY_FILE=./key.pem
node server.js
```

En PowerShell: `$env:REGISTRY_TOKEN_SECRET="..."` y ejecutar `node server.js`.

## Probar con curl (-k acepta el certificado autofirmado)

```bash
# Alta (devuelve la credencial, solo se muestra una vez)
curl -k -X POST https://localhost:4000/registry/stations -H "Content-Type: application/json" \
  -H "X-Registry-Key: clave-admin" -d '{"stationId":"WS-01","location":"Parque El Palmeral"}'

# Token
curl -k -X POST https://localhost:4000/registry/auth -H "Content-Type: application/json" \
  -d '{"stationId":"WS-01","credential":"LA_CREDENCIAL"}'

# Listado y baja
curl -k https://localhost:4000/registry/stations -H "X-Registry-Key: clave-admin"
curl -k -X DELETE https://localhost:4000/registry/stations/WS-01 -H "X-Registry-Key: clave-admin"
```

## Railway
- No definas CERT_FILE ni KEY_FILE: Railway ofrece HTTPS en su dominio y reenvia a este servicio por HTTP.
- Variables: REGISTRY_TOKEN_SECRET, REGISTRY_API_KEY, TOKEN_TTL_MINUTES. El mismo REGISTRY_TOKEN_SECRET debe estar en WM_Central.
- Para que el registro sobreviva a un redespliegue, monta un volumen en /app/data.
- Ruta de comprobacion: GET /registry/health.
