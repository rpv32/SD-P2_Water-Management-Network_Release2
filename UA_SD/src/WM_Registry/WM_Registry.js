"use strict";
// WM_Registry - alta/baja de WS y emision de tokens caducables. Sin dependencias externas.
const http = require("http");
const https = require("https");
const fs = require("fs");
const path = require("path");
const crypto = require("crypto");

const cfg = () => ({
  port: parseInt(process.env.PORT || "4000", 10),
  secret: process.env.REGISTRY_TOKEN_SECRET,
  apiKey: process.env.REGISTRY_API_KEY,
  ttlMin: parseInt(process.env.TOKEN_TTL_MINUTES || "30", 10),
  dataFile: process.env.DATA_FILE || path.join(__dirname, "data", "registry.json"),
  certFile: process.env.CERT_FILE,
  keyFile: process.env.KEY_FILE,
});

const ID_RE = /^[A-Za-z0-9-]{1,64}$/;
const b64url = (buf) => Buffer.from(buf).toString("base64url");

// ---------- Token: base64url(payload).base64url(HMAC-SHA256(payloadB64)) ----------
function makeToken(secret, payload) {
  const p = b64url(JSON.stringify(payload));
  const sig = crypto.createHmac("sha256", secret).update(p).digest();
  return p + "." + b64url(sig);
}

// ---------- Almacen en fichero JSON (escritura atomica) ----------
function loadDb(file) {
  try { return JSON.parse(fs.readFileSync(file, "utf8")); }
  catch (e) { return { stations: {} }; }
}
function saveDb(file, db) {
  fs.mkdirSync(path.dirname(file), { recursive: true });
  const tmp = file + ".tmp";
  fs.writeFileSync(tmp, JSON.stringify(db, null, 2));
  fs.renameSync(tmp, file);
}

const hashCred = (cred, salt) => crypto.scryptSync(cred, salt, 32).toString("hex");
const safeEq = (a, b) => {
  const ha = crypto.createHash("sha256").update(String(a)).digest();
  const hb = crypto.createHash("sha256").update(String(b)).digest();
  return crypto.timingSafeEqual(ha, hb);
};

function createServer(c) {
  const send = (res, status, obj) => {
    const body = status === 204 ? "" : JSON.stringify(obj);
    res.writeHead(status, { "Content-Type": "application/json; charset=utf-8", "Cache-Control": "no-store" });
    res.end(body);
  };
  const err = (res, status, code, msg) => send(res, status, { error: msg, code });

  const readJson = (req) => new Promise((resolve, reject) => {
    let size = 0; const chunks = [];
    req.on("data", (d) => {
      size += d.length;
      if (size > 4096) { reject({ status: 413, code: "TOO_LARGE", msg: "Peticion demasiado grande" }); req.destroy(); return; }
      chunks.push(d);
    });
    req.on("end", () => {
      try { const o = JSON.parse(Buffer.concat(chunks).toString("utf8") || "{}");
        if (o === null || typeof o !== "object" || Array.isArray(o)) throw new Error();
        resolve(o);
      } catch (e) { reject({ status: 400, code: "BAD_JSON", msg: "Se esperaba un objeto JSON" }); }
    });
    req.on("error", () => reject({ status: 400, code: "BAD_REQUEST", msg: "Peticion no valida" }));
  });

  const adminOk = (req) => safeEq(req.headers["x-registry-key"] || "", c.apiKey);

  const handler = async (req, res) => {
    const url = new URL(req.url, "http://x");
    const p = url.pathname.replace(/\/+$/, "");
    const ip = req.socket.remoteAddress;
    console.log(new Date().toISOString(), ip, req.method, p);
    try {
      if (req.method === "GET" && p === "/registry/health") return send(res, 200, { status: "ok" });

      if (req.method === "POST" && p === "/registry/auth") {
        const b = await readJson(req);
        if (!ID_RE.test(String(b.stationId || "")) || typeof b.credential !== "string")
          return err(res, 400, "INVALID_FIELD", "stationId o credential no validos");
        const db = loadDb(c.dataFile);
        const st = db.stations[b.stationId];
        if (!st) return err(res, 404, "UNKNOWN_STATION", "Estacion no registrada");
        if (!safeEq(hashCred(b.credential, st.salt), st.hash)) return err(res, 401, "BAD_CREDENTIAL", "Credencial incorrecta");
        const iat = Math.floor(Date.now() / 1000);
        const exp = iat + c.ttlMin * 60;
        const token = makeToken(c.secret, { sid: b.stationId, loc: st.location, iat, exp });
        console.log("AUTH_OK", b.stationId, "desde", ip);
        return send(res, 200, { token, expiresAt: new Date(exp * 1000).toISOString() });
      }

      // Resto de operaciones: exigen la clave de acceso
      if (p === "/registry/stations" || p.startsWith("/registry/stations/")) {
        if (!adminOk(req)) return err(res, 401, "BAD_API_KEY", "Clave de acceso incorrecta");

        if (req.method === "POST" && p === "/registry/stations") {
          const b = await readJson(req);
          const loc = String(b.location || "").trim();
          if (!ID_RE.test(String(b.stationId || "")) || loc.length < 1 || loc.length > 200)
            return err(res, 400, "INVALID_FIELD", "stationId o location no validos");
          const db = loadDb(c.dataFile);
          if (db.stations[b.stationId]) return err(res, 409, "ALREADY_REGISTERED", "La estacion ya esta registrada");
          const credential = crypto.randomBytes(24).toString("hex");
          const salt = crypto.randomBytes(16).toString("hex");
          db.stations[b.stationId] = { location: loc, salt, hash: hashCred(credential, salt), registeredAt: new Date().toISOString() };
          saveDb(c.dataFile, db);
          console.log("ALTA", b.stationId, "desde", ip);
          return send(res, 201, { stationId: b.stationId, credential });
        }

        if (req.method === "GET" && p === "/registry/stations") {
          const db = loadDb(c.dataFile);
          return send(res, 200, Object.entries(db.stations).map(([stationId, s]) => ({ stationId, location: s.location, registeredAt: s.registeredAt })));
        }

        if (req.method === "DELETE" && p.startsWith("/registry/stations/")) {
          const id = decodeURIComponent(p.slice("/registry/stations/".length));
          const db = loadDb(c.dataFile);
          if (!db.stations[id]) return err(res, 404, "UNKNOWN_STATION", "Estacion no registrada");
          delete db.stations[id];
          saveDb(c.dataFile, db);
          console.log("BAJA", id, "desde", ip);
          return send(res, 204, null);
        }
      }
      return err(res, 404, "NOT_FOUND", "Ruta no encontrada");
    } catch (e) {
      if (e && e.status) return err(res, e.status, e.code, e.msg);
      console.error("ERROR", e);
      return err(res, 500, "INTERNAL", "Error interno");
    }
  };

  // Con certificado: HTTPS directo (local/lab). Sin certificado: HTTP detras del HTTPS de Railway.
  if (c.certFile && c.keyFile)
    return https.createServer({ cert: fs.readFileSync(c.certFile), key: fs.readFileSync(c.keyFile) }, handler);
  return http.createServer(handler);
}

if (require.main === module) {
  const c = cfg();
  if (!c.secret || !c.apiKey) {
    console.error("Faltan REGISTRY_TOKEN_SECRET o REGISTRY_API_KEY");
    process.exit(1);
  }
  createServer(c).listen(c.port, () =>
    console.log(`WM_Registry en puerto ${c.port} (${c.certFile ? "HTTPS" : "HTTP tras proxy"}), token ${c.ttlMin} min`));
}
module.exports = { makeToken, createServer, cfg };
