//Librerias y frameworks
const express = require('express');
const https = require('https');
const fs = require('fs');
const crypto = require('crypto');
const Database = require('better-sqlite3');

//Creamos la base de dato para los registros
const db = new Database(process.env.DB_PATH || 'registry.db');
db.exec(`CREATE TABLE IF NOT EXISTS stations(
  station_id TEXT PRIMARY KEY,
  location TEXT NOT NULL,
  cred_hash TEXT NOT NULL,
  created_at TEXT NOT NULL
)`);

//Creamos la funcion Hash
const sha = s => crypto.createHash('sha256').update(s).digest('hex');

//Creacion del token secret y su ttl de 300 segundos
const TOKEN_SECRET = process.env.TOKEN_SECRET;
const TTL = parseInt(process.env.TOKEN_TTL_SECONDS || '300');
//Comprobar si existe el secreto
if (!TOKEN_SECRET) {
  console.error('Falta la variable de entorno TOKEN_SECRET');
  process.exit(1);
}

//Establecemos una contraseña de admin para que solo nosotros podamos obtener estaciones
const ADMIN_KEY = process.env.ADMIN_KEY;
if (!ADMIN_KEY) {
  console.error('Falta la variable de entorno ADMIN_KEY');
  process.exit(1);
}

//Creamos funciones para codificar en b64 y otra para genera la firma criptográfica del token
const b64 = b => Buffer.from(b).toString('base64url');
const sign = p => b64(crypto.createHmac('sha256', TOKEN_SECRET).update(p).digest());

//Puerto en funcionamiento o por defecto 8443
const PORT = process.env.PORT || 8443;

//Guardar express en una constante
const app = express();
//Que la app pueda usar funciones para json
app.use(express.json());

//Crear ruta request response a peticion get y saber si el servicio esta activo
app.get('/registry/health', (req, res) => {res.json({ status: 'ok', service: 'WM_Registry' })});

//Ruta post para crear las estaciones en la base de dato
app.post('/registry/stations', (req, res) => {const { stationId, location } = req.body || {};
  //No hay station y location en el mensaje
  if (!stationId || !location){
    return res.status(400).json({ error: 'stationId y location son obligatorios' });
  }

  //Comprobamos si ya existe
  const existe = db.prepare('SELECT 1 FROM stations WHERE station_id = ?').get(stationId);
  if (existe){ 
    return res.status(409).json({ error: 'La estación ya está registrada' });
  }

  //No existe, creamos las credential y la guardamos en la base de datos
  const credential = crypto.randomBytes(24).toString('hex');
  db.prepare('INSERT INTO stations VALUES (?,?,?,?)').run(stationId, location, sha(credential), new Date().toISOString());

  //Devolvemos la credential asignada a la estacion
  res.status(201).json({ stationId, location, credential });
});

app.post('/registry/auth', (req, res) => {
  const stationId = req.body.stationId;
  const credential = req.body.credential;
  const st = db.prepare('SELECT * FROM stations WHERE station_id = ?').get(stationId);

  if (!st || st.cred_hash !== sha(credential || '')){ 
    return res.status(401).json({ error: 'Credenciales inválidas' }); //Comprueba si la credential corresponde a la que teniamos calculada
  }

  const exp = Math.floor(Date.now() / 1000) + TTL; //Calculamos cuando expirara el token
  const payload = b64(JSON.stringify({ sid: st.station_id, loc: st.location, exp }));
  res.json({ token: `${payload}.${sign(payload)}`, expiresAt: exp }); //Creamos el json
});

//Borrar estacion de la base
app.delete('/registry/stations/:id', (req, res) => {
  const r = db.prepare('DELETE FROM stations WHERE station_id = ?').run(req.params.id);
  if (r.changes === 0){ 
    return res.status(404).json({ error: 'La estación no existe' });
  }
  res.json({ deleted: req.params.id });
});

//Obtener listado de estaciones
app.get('/registry/stations', (req, res) => {
  if (req.get('X-Admin-Key') !== ADMIN_KEY){ 
    return res.status(403).json({ error: 'No autorizado' });
  }
  res.json(db.prepare('SELECT station_id, location, created_at FROM stations').all());
});

//Crear servidor https con su clave y certificado guardados en cert
https.createServer({
  key: fs.readFileSync(process.env.KEY_PATH || 'certs/key.pem'),
  cert: fs.readFileSync(process.env.CERT_PATH || 'certs/cert.pem')
}, app).listen(PORT, () => console.log(`WM_Registry HTTPS en puerto ${PORT}`)); //Escuchar en el perto y poner mensaje en consola