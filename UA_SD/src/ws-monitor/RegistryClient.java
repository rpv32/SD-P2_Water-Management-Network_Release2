import java.io.IOException;
import java.net.URI;
import java.net.http.*;
import java.util.regex.*;

public class RegistryClient {
    //Metodo para obtener el token en caso de que caiga central
	public static String obtenerToken(String registryUrl, String stationId, String credencial) throws IOException {
		//Cuerpo json de la peticion
		String body = "{\"stationId\":\"" + stationId + "\",\"credential\":\"" + credencial + "\"}";
		try {
			//Crear peticion http con post
			HttpRequest req = HttpRequest.newBuilder(URI.create(registryUrl + "/registry/auth")).header("Content-Type", "application/json").POST(HttpRequest.BodyPublishers.ofString(body)).build();
			//Obtener respuesta
			HttpResponse<String> r = HttpClient.newHttpClient().send(req, HttpResponse.BodyHandlers.ofString());
			if (r.statusCode() == 401) {
				throw new IllegalStateException("Registry denego la autenticacion: credencial invalida");
			}
			Matcher m = Pattern.compile("\"token\":\"([^\"]+)\"").matcher(r.body()); //Obtener el token mediante expresion regular de la respuesta json
			if (r.statusCode() != 200 || !m.find()) {
				throw new IOException("Respuesta del Registry no valida (" + r.statusCode() + ")");
			}
			return m.group(1); //Devolvemos el token
		} catch (InterruptedException e) {
			Thread.currentThread().interrupt();
			throw new IOException("Interrumpido al pedir el token");
		}
	}

    private static HttpResponse<String> enviar(String metodo, String url, String json) throws IOException {
        try {
            HttpRequest.Builder b = HttpRequest.newBuilder(URI.create(url)).header("Content-Type", "application/json");
            b.method(metodo, json == null ? HttpRequest.BodyPublishers.noBody() : HttpRequest.BodyPublishers.ofString(json));
            return HttpClient.newHttpClient().send(b.build(), HttpResponse.BodyHandlers.ofString());
        } catch (InterruptedException e) {
            Thread.currentThread().interrupt();
            throw new IOException("Interrumpido");
        }
    }

    // Devuelve la credencial asignada por el Registry
    public static String alta(String registryUrl, String stationId, String location) throws IOException {
        String loc = location.replace("\"", "").replace("\\", "");
        HttpResponse<String> r = enviar("POST", registryUrl + "/registry/stations","{\"stationId\":\"" + stationId + "\",\"location\":\"" + loc + "\"}");
        Matcher m = Pattern.compile("\"credential\":\"([^\"]+)\"").matcher(r.body());
        if (r.statusCode() != 201 || !m.find()) {
            throw new IOException("Alta rechazada (" + r.statusCode() + "): " + r.body());
        }
        return m.group(1);
    }

    public static void baja(String registryUrl, String stationId) throws IOException {
        HttpResponse<String> r = enviar("DELETE", registryUrl + "/registry/stations/" + stationId, null);
        if (r.statusCode() != 200) {
            throw new IOException("Baja rechazada (" + r.statusCode() + "): " + r.body());
        }
    }
}
