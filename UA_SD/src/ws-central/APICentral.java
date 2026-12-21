
import com.fasterxml.jackson.databind.JsonNode;
import com.fasterxml.jackson.databind.ObjectMapper;
import com.fasterxml.jackson.databind.node.ObjectNode;
import com.sun.net.httpserver.HttpExchange;
import com.sun.net.httpserver.HttpServer;
import java.io.IOException;
import java.io.OutputStream;
import java.nio.charset.StandardCharsets;
import java.time.Instant;
import java.util.ArrayList;
import java.util.Map;
import java.util.Set;
import java.util.concurrent.ConcurrentHashMap;
import java.util.concurrent.Executors;
import java.util.concurrent.TimeUnit;

public class APICentral {

    private static final ObjectMapper json = new ObjectMapper();
    private static final String PREFIJO = "/api/weather/alert/";
    private final DataBaseManager db;
    private final KafkaCentral kafka;
    private final String claveApi = System.getenv("WMW_API_KEY");
    //Guardamos las alertas, las estaciones en riego, y las que hemos bloqueado por clima
    private final Map<String, ObjectNode> alertas = new ConcurrentHashMap<>();
    private final Set<String> pendientes = ConcurrentHashMap.newKeySet();
    private final Set<String> porClima = ConcurrentHashMap.newKeySet();

    public APICentral(DataBaseManager db, KafkaCentral kafka) {
        this.db = db;
        this.kafka = kafka;
    }

    //Creamos las rutas para los get, que llamaran a listado
    public void registrar(HttpServer servidor) {
        servidor.createContext("/api/operators", x -> listado(x, 1));
        servidor.createContext("/api/sessions", x -> listado(x, 2));
        servidor.createContext("/api/weather/alerts", x -> listado(x, 3));
        servidor.createContext("/api/audit", this::auditoria);
        servidor.createContext("/api/keys/", this::claves);
        servidor.createContext(PREFIJO, this::alerta);

        //Ejecutamos el hilo que va ir revisando las estaciones pendientes cada segundo
        Thread hilo = new Thread(() -> {
            while (true) {
                revisarPendientes();

                try {
                    Thread.sleep(1000);
                } catch (InterruptedException e) {
                    break;
                }
            }
        },"apicentral-pendientes");

        hilo.setDaemon(true);
        hilo.start();
    }

    //Metodo para enviar las respuestas
    private void enviar(HttpExchange x, int codigo, String cuerpo) throws IOException {
        byte[] b = cuerpo.getBytes(StandardCharsets.UTF_8);

        x.getResponseHeaders().set("Content-Type", "application/json; charset=utf-8");
        x.getResponseHeaders().set("Cache-Control", "no-store");

        x.sendResponseHeaders(codigo, b.length);

        try (OutputStream o = x.getResponseBody()) {
            o.write(b);
        }
    }
    //Metodo para obtener los Json de la bd en base a lo que le hayamos pedido
    private void listado(HttpExchange x, int tipo) throws IOException {
        try {
            //Si no es un metodo get pues no nos sirve
            if (!"GET".equals(x.getRequestMethod())) {
                x.getResponseHeaders().set("Allow", "GET");
                enviar(x, 405, json.createObjectNode().put("message", "Debe utilizar GET").toString());
                return;
            }

            String resultado;

            if (tipo == 1) {
                resultado = db.listarOperariosJson();
            } else if (tipo == 2) {
                resultado = db.listarRiegosEnCursoJson();
            } else {
                resultado = json.writeValueAsString(alertas.values());
            }

            enviar(x, 200, resultado);

        } catch (Exception e) {
            System.err.println("APICENTRAL " + e.getMessage());
            enviar(x, 503, json.createObjectNode().put("message", "No se pudo consultar").toString());
        }
    }
    //Metodo para gestionar la alerta
    private void alerta(HttpExchange x) throws IOException {
        try {
            //Si la api no concide no tratamos la peticion
            if (claveApi != null && !claveApi.equals(x.getRequestHeaders().getFirst("X-Api-Key"))) {

                String ip = x.getRequestHeaders().getFirst("X-Forwarded-For");
                //Guardamos la ip del cliente py lo auditamos
                if (ip != null && !ip.isBlank()) {
                    ip = ip.split(",")[0].trim();
                } else {
                    ip = x.getRemoteAddress().getAddress().getHostAddress();
                }

                db.auditar("desconocido", ip, "WEATHER_API_DENIED", "ERROR",x.getRequestMethod() + " " + x.getRequestURI().getPath());
                enviar(x, 401, json.createObjectNode().put("message", "No autorizado").toString());
                return;
            }

            String id = x.getRequestURI().getPath().substring(PREFIJO.length());
            //Si el id no coincide con el formato, pues no nos sirve
            if (!id.matches("[A-Za-z0-9_-]{1,64}")) {
                enviar(x, 400, json.createObjectNode().put("message", "ID de estacion no valido").toString());
                return;
            }
            //Comprobamos si la estacion existe
            if (!db.existeEstacion(id)) {
                enviar(x, 404, json.createObjectNode().put("message", "La estacion no existe").toString());
                return;
            }
            //SI es put creamos la alerta
            if ("PUT".equals(x.getRequestMethod())) {
                crearAlerta(x, id);
            //Delete, pues borramos la alerta
            } else if ("DELETE".equals(x.getRequestMethod())) {
                cancelarAlerta(x, id);
            //Tiene que ser o put o delete
            } else {
                x.getResponseHeaders().set("Allow", "PUT, DELETE");
                enviar(x, 405, json.createObjectNode().put("message", "Use PUT o DELETE").toString());
            }

        } catch (IllegalArgumentException e) {
            enviar(x, 400, json.createObjectNode().put("message", e.getMessage()).toString());

        } catch (Exception e) {
            System.err.println("APICENTRAL " + e.getMessage());
            enviar(x, 503, json.createObjectNode().put("message", "No se pudo procesar la alerta. Se reintentara").toString());
        }
    }
    //Metodo para crear la alerta
    private synchronized void crearAlerta(HttpExchange x, String id) throws Exception {

        byte[] datos = x.getRequestBody().readNBytes(4097);

        if (datos.length > 4096) {
            enviar(x, 413, json.createObjectNode().put("message", "Peticion demasiado grande").toString());
            return;
        }
        //Pasamos los datos a un json
        JsonNode p = json.readTree(datos);

        if (p == null || !p.isObject()) {
            throw new IllegalArgumentException("Se esperaba un objeto JSON");
        }
        //Obtenemos el motivo de la alerta, y si no es rain o frost, pues no nos interesa
        String motivo = p.path("reason").asText();

        if (!motivo.equals("RAIN") && !motivo.equals("FROST")) {
            throw new IllegalArgumentException("reason debe ser RAIN o FROST");
        }

        String estado = "ACTUALIZADA";
        //Comprueba el estado y aplica bloqueo si toca
        if (!alertas.containsKey(id)) {
            estado = aplicarBloqueo(id);
        }

        ObjectNode a = json.createObjectNode();

        a.put("stationId", id);
        a.put("reason", motivo);
        a.put("temperature", p.path("temperature").asDouble());
        a.put("condition", p.path("condition").asText());
        a.put("city", p.path("city").asText());

        if (estado.equals("ACTUALIZADA") && alertas.containsKey(id)) {
            a.put("status", alertas.get(id).path("status").asText());
        } else {
            a.put("status", estado);
        }

        if (alertas.containsKey(id)) {
            a.put("since", alertas.get(id).path("since").asText());
        } else {
            a.put("since", Instant.now().toString());
        }
        //Guardamos la alerta
        alertas.put(id, a);

        String ip = x.getRequestHeaders().getFirst("X-Forwarded-For");

        if (ip != null && !ip.isBlank()) {
            ip = ip.split(",")[0].trim();
        } else {
            ip = x.getRemoteAddress().getAddress().getHostAddress();
        }
        //Auditoria nuevamente con la ip del cliente y enviamos la respuesta
        db.auditar("WMW", ip, "WEATHER_ALERT", "ALERT", id + " " + motivo + " en " + a.path("city").asText() + " -> " + estado);
        enviar(x, 200, json.createObjectNode().put("stationId", id).put("status", estado).toString());
    }

    //Metodo para cancelar la alerta
    private synchronized void cancelarAlerta(HttpExchange x, String id) throws Exception {

        String estado = "SIN_ALERTA";
        //Si ya habia una alerta, pues la quitamos
        if (alertas.containsKey(id)) {
            estado = "CANCELADA";

            pendientes.remove(id);

            //Si por clima la habiamos bloqueado, pues vuelve a estar activa
            if (porClima.contains(id)) {
                kafka.enviarOrden(id, "ACTIVATE_STATION");
                db.activarEstacion(id);
                porClima.remove(id);

                estado = "ACTIVADA";
            }

            alertas.remove(id);
        }

        String ip = x.getRequestHeaders().getFirst("X-Forwarded-For");

        if (ip != null && !ip.isBlank()) {
            ip = ip.split(",")[0].trim();
        } else {
            ip = x.getRemoteAddress().getAddress().getHostAddress();
        }
        //Obtenemos IP y nuevamenta auditoria y respuesta
        db.auditar("WMW", ip, "WEATHER_ALERT_CANCELLED", "OK", id + " -> " + estado);
        enviar(x, 200, json.createObjectNode().put("stationId", id).put("status", estado).toString());
    }

    //Comprueba el estado de la estacion y aplica bloqueo si toca
    private String aplicarBloqueo(String id) throws Exception {

        if (db.estaBloqueada(id)) {
            return "YA_BLOQUEADA";
        }

        //Si esta en riego, la añadimos a pendientes
        if (db.obtenerServicioActivo(id) != null) {
            pendientes.add(id);
            return "PENDIENTE_FIN_RIEGO";
        }

        //Si no se cumple nada de lo anterior, entonces la bloqueamos
        kafka.enviarOrden(id, "BLOCK_STATION");
        db.bloquearEstacion(id);
        porClima.add(id);

        return "BLOQUEADA";
    }

    //Comprueba el estado de riego de cada estacion
    private synchronized void revisarPendientes() {

        for (String id : new ArrayList<>(pendientes)) {

            try {
                //Han terminado el riego? La bloqueamos
                if (db.obtenerServicioActivo(id) == null) {

                    kafka.enviarOrden(id, "BLOCK_STATION");
                    db.bloquearEstacion(id);
                    porClima.add(id);

                    pendientes.remove(id);

                    ObjectNode a = alertas.get(id);

                    if (a != null) {
                        a.put("status", "BLOQUEADA");
                    }

                    db.auditar("CENTRAL", "apicentral", "WEATHER_BLOCK_APPLIED", "OK", id + ": riego terminado, estacion bloqueada por clima");
                }

            } catch (Exception e) {
                System.err.println("APICENTRAL pendiente " + id + ": " + e.getMessage());
            }
        }
    }

    private void auditoria(HttpExchange x) throws IOException{
        try{
            if(!"GET".equals(x.getRequestMethod())){
                x.getResponseHeaders().set("Allow", "GET");
                enviar(x, 405, json.createObjectNode().put("message", "Debe utilizar GET.").toString());
                return;
            }
            int limite = 100;
            String q = x.getRequestURI().getRawQuery();

            if (q != null && q.startsWith("limit=")){
                try{ limite = Integer.parseInt(q.substring(6));}catch(NumberFormatException e){}
            }
            enviar(x, 200, db.listarAuditoriaJson(limite));
        }catch (Exception e){
            System.err.println("APICENTRAL " + e.getMessage());
            enviar(x, 503, json.createObjectNode().put("message", "No se pudo consultar.").toString());
        }
    }

    // DELETE /api/keys/{id}: revoca las claves de una estacion (requiere X-Admin-Key = ADMIN_KEY de Central)
    private void claves(HttpExchange x) throws IOException{
        try{
            String ip = x.getRequestHeaders().getFirst("X-Forwarded-For");
            if (ip != null && !ip.isBlank()) ip = ip.split(",")[0].trim();
            else ip = x.getRemoteAddress().getAddress().getHostAddress();

            if (!"DELETE".equals(x.getRequestMethod())) {
                x.getResponseHeaders().set("Allow", "DELETE");
                enviar(x, 405, json.createObjectNode().put("message", "Use DELETE.").toString());
                return;
            }
            String admin = System.getenv("ADMIN_KEY");
            String recibida = x.getRequestHeaders().getFirst("X-Admin-Key");
            boolean autorizado = admin != null && !admin.isBlank() && recibida != null
                    && java.security.MessageDigest.isEqual(
                            admin.getBytes(StandardCharsets.UTF_8), recibida.getBytes(StandardCharsets.UTF_8));

            if (!autorizado){
                db.auditar("desconocido", ip, "KEYS_REVOKE_DENIED", "ERROR", x.getRequestURI().getPath());
                enviar(x, 403, json.createObjectNode().put("message", "No autorizado.").toString());
                return;
            }

            String id = x.getRequestURI().getPath().substring("/api/keys/".length());

            if(!id.matches("[A-Za-z0-9_-]{1,64}")){
                enviar(x, 400, json.createObjectNode().put("message", "ID de estacion no valido.").toString());
                return;
            }

            if(!db.existeEstacion(id)){
                enviar(x, 404, json.createObjectNode().put("message", "La estacion no existe.").toString());
                return;
            }

            WM_Central.restaurarClaves(id);

            enviar(x, 200, json.createObjectNode().put("stationId", id).put("status", "CLAVES_REVOCADAS").toString());
        }catch(Exception e){
            System.err.println("APICENTRAL " + e.getMessage());
            enviar(x, 503, json.createObjectNode().put("message", "No se pudo procesar la peticion.").toString());
        }
    }
}
