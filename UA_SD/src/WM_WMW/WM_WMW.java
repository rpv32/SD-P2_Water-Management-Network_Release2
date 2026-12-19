import com.fasterxml.jackson.databind.JsonNode;
import com.fasterxml.jackson.databind.ObjectMapper;
import java.io.*;
import java.net.URI;
import java.net.URLEncoder;
import java.net.http.*;
import java.nio.charset.StandardCharsets;
import java.time.Duration;
import java.util.*;
import java.util.concurrent.*;

public class WM_WMW {
    //record para guardar la info
    record Clima(double temp, String condicion, boolean adversa, String motivo) {}

    private static final ObjectMapper json = new ObjectMapper();
    private static final HttpClient http = HttpClient.newBuilder().connectTimeout(Duration.ofSeconds(3)).build();
    private static final Map<String, String> ciudades = new ConcurrentHashMap<>();
    private static final Map<String, Boolean> alerta = new ConcurrentHashMap<>();
    private static String apiKey; //Api de openweather
    private static String fichero; //Fichero donde guardar las ciudades
    private static String centralUrl;

    //Cargar ciudades desde el fichero
    private static void cargar() throws IOException {
        Properties p = new Properties();
        try (var in = new FileInputStream(fichero)) {
            p.load(in);
        } catch (FileNotFoundException e) {
            return;
        }
        ciudades.clear();
        for (String k : p.stringPropertyNames()) {
            ciudades.put(k, p.getProperty(k));
        }
    }

    //Guardar ciudades en el fichero
    private static void guardar() {
        Properties p = new Properties();
        p.putAll(ciudades);
        try (var out = new FileOutputStream(fichero)) {
            p.store(out, "stationId=ciudad,pais");
        } catch (IOException e) {
            System.err.println("No se pudo guardar: " + e.getMessage());
        }
    }

    //Consultar a la api
    private static Clima consultar(String ciudad) throws Exception {

        String url = "https://api.openweathermap.org/data/2.5/weather?q=" + URLEncoder.encode(ciudad, StandardCharsets.UTF_8) + "&units=metric&appid=" + apiKey;

        //Peticion http
        HttpResponse<String> r = http.send(HttpRequest.newBuilder(URI.create(url)).timeout(Duration.ofSeconds(3)).GET().build(),HttpResponse.BodyHandlers.ofString()
        );

        if (r.statusCode() != 200) {
            throw new IOException("OpenWeather HTTP " + r.statusCode());
        }

        //Convertimos la respuesta en un json que podeamos leer
        JsonNode n = json.readTree(r.body());
        double temp = n.path("main").path("temp").asDouble();
        String cond = n.path("weather").path(0).path("main").asText();

        boolean llueve = false;

        if (cond.equals("Rain")) {
            llueve = true;
        }

        if (cond.equals("Drizzle")) {
            llueve = true;
        }

        if (cond.equals("Thunderstorm")) {
            llueve = true;
        }

        if (n.has("rain")) {
            llueve = true;
        }

        boolean helada = temp < 0;
        String motivo = "";

        if (helada) {
            motivo = "FROST";
        } else if (llueve) {
            motivo = "RAIN";
        }

        boolean adversa = false;

        if (helada || llueve) {
            adversa = true;
        }

        return new Clima(temp, cond, adversa, motivo);
    }

    private static void notificar(String stationId, Clima c) throws Exception {
        if (c.adversa()) {
            System.out.println("[WMW] ALERTA " + stationId + ": " + c.motivo());
        } else {
            System.out.println("[WMW] ALERTA CANCELADA " + stationId);
        }

        if (centralUrl == null) {
            return;
        }

        String url = centralUrl + "/api/weather/alert/" + stationId;

        HttpRequest.Builder b = HttpRequest.newBuilder(URI.create(url)).timeout(Duration.ofSeconds(3));

        if (c.adversa()) {
            String cuerpo = json.createObjectNode().put("reason", c.motivo()).put("temperature", c.temp()).put("condition", c.condicion()).put("city", ciudades.get(stationId)).toString();
            b.header("Content-Type", "application/json").PUT(HttpRequest.BodyPublishers.ofString(cuerpo));
        } else {
            b.DELETE();
        }

        HttpResponse<String> r = http.send(b.build(),HttpResponse.BodyHandlers.ofString());

        if (r.statusCode() / 100 != 2) {
            throw new IOException("Central HTTP " + r.statusCode());
        }
    }

    private static void ciclo() {
        for (var e : ciudades.entrySet()) {
            try {
                Clima c = consultar(e.getValue());

                System.out.printf("[WMW] %s (%s): %.1f C, %s%n",e.getKey(), e.getValue(), c.temp(), c.condicion());

                boolean antes = alerta.getOrDefault(e.getKey(), false);

                //Si ha cambiado, notificamos, si no, pues no
                if (c.adversa() != antes) {
                    notificar(e.getKey(), c);
                    alerta.put(e.getKey(), c.adversa());
                }
            } catch (Exception ex) {
                System.err.println("[WMW] " + e.getKey() + ": " + ex.getMessage());
            }
        }
    }

    public static void main(String[] args) throws Exception {
        apiKey = System.getenv("OPENWEATHER_API_KEY");

        if (apiKey == null || apiKey.isBlank()) {
            System.out.println("Defina la variable OPENWEATHER_API_KEY");
            return;
        }

        fichero = args.length > 0 ? args[0] : "ciudades.properties";
        centralUrl = args.length > 1 ? args[1] : null;

        cargar();

        //Hilo para ir haciendo las comprobaciones de forma periodica y paralela
        Thread plan = new Thread(() -> {
            while (true) {
                try {
                    ciclo();
                    Thread.sleep(4000);
                } catch (InterruptedException e) {
                    break;
                } catch (Exception e) {
                    System.err.println("[WMW] " + e);
                }
            }
        });

        plan.setDaemon(true);
        plan.start();

        Scanner sc = new Scanner(System.in);

        while (true) {
            System.out.println("\n=== WMW ===\n1. Ver ciudades\n2. Cambiar ciudad de una estacion\n3. Recargar fichero\n0. Salir");

            if (!sc.hasNextLine()) {
                break;
            }

            switch (sc.nextLine().trim()) {
                case "1" -> ciudades.forEach((k, v) -> System.out.println(k + " -> " + v));

                case "2" -> {
                    System.out.print("Estacion: ");
                    String id = sc.nextLine().trim();

                    System.out.print("Ciudad (ej. Madrid,ES): ");
                    String c = sc.nextLine().trim();

                    if (!id.isEmpty() && !c.isEmpty()) {
                        ciudades.put(id, c);
                        guardar();
                    }
                }

                case "3" -> cargar();

                case "0" -> {
                    plan.interrupt();
                    return;
                }

                default -> System.out.println("Opcion no valida");
            }
        }

        plan.interrupt();
    }
}