/**
 * Prueba rapida (sin JUnit): java -cp ".;jackson-*.jar" PruebaSeguridad
 * Los vectores se han generado con WM_Registry (Node) y con AES-GCM de Python: si todo da OK,
 * Java y Node/Python son compatibles.
 */
public class PruebaSeguridad {
    public static void main(String[] args) throws Exception {
        TokenValidator tv = new TokenValidator("test-secret");
        var c = tv.validar("eyJzaWQiOiJXUy0wMSIsImxvYyI6IlBhcnF1ZSBFbCBQYWxtZXJhbCIsImlhdCI6MTc5NjYwMjAwNiwiZXhwIjo0MTAyNDQ0ODAwfQ.HtnRx4pqV8o94i3-S1rx9BysdAPcyUI_e6Anf7FD9bE");
        System.out.println("Token valido: " + c.stationId() + " / " + c.location()); // WS-01 / Parque El Palmeral

        try { tv.validar("eyJzaWQiOiJXUy0wMSIsImxvYyI6IlBhcnF1ZSBFbCBQYWxtZXJhbCIsImlhdCI6MTcwMDAwMDAwMCwiZXhwIjoxNzAwMDAxODAwfQ.181GoxtbQSkwEi05_ApokoasOUOfyI2lLGU6PmSyucc"); System.out.println("FALLO: deberia estar caducado"); }
        catch (TokenValidator.TokenException e) { System.out.println("Caducado -> " + e.code); } // TOKEN_EXPIRED

        try { new TokenValidator("otro-secreto").validar("eyJzaWQiOiJXUy0wMSIsImxvYyI6IlBhcnF1ZSBFbCBQYWxtZXJhbCIsImlhdCI6MTc5NjYwMjAwNiwiZXhwIjo0MTAyNDQ0ODAwfQ.HtnRx4pqV8o94i3-S1rx9BysdAPcyUI_e6Anf7FD9bE"); System.out.println("FALLO: firma"); }
        catch (TokenValidator.TokenException e) { System.out.println("Secreto distinto -> " + e.code); } // TOKEN_INVALID

        String clave = "AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8=";
        String claro = CryptoUtil.descifrar(clave, "AAECAwQFBgcICQoLCk2YUpGqkETFBNbZ5as9LNf16keXVm9OGzC2qC1YI/1KM5zMnfc/qUaJT9rcthoC3mlavWqMu+zvbuLjVlwc41vDSf/OWg==");
        System.out.println("Descifrado de Python: " + claro);
        System.out.println(claro.equals("MONITOR_HEARTBEAT#msg-02#WS-01#OK#2026-12-07T12:00:00Z") ? "AES OK" : "FALLO AES");

        String k2 = CryptoUtil.generarClaveBase64();
        String ida = CryptoUtil.cifrar(k2, "hola#mundo");
        System.out.println("Ida y vuelta: " + CryptoUtil.descifrar(k2, ida));
        try { CryptoUtil.descifrar(CryptoUtil.generarClaveBase64(), ida); System.out.println("FALLO: clave distinta"); }
        catch (java.security.GeneralSecurityException e) { System.out.println("Clave distinta -> falla (" + e.getClass().getSimpleName() + ")"); }
    }
}
