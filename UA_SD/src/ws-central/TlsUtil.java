import java.io.*;
import java.net.*;
import java.security.KeyStore;
import java.util.Base64;
import javax.net.ssl.*;

/** Crea sockets TLS. Rutas y contrasenas por variables de entorno, nunca en el codigo. */
public final class TlsUtil {
    private TlsUtil() { }

    private static String entorno(String nombre) {
        String v = System.getenv(nombre);
        if (v == null || v.isBlank()) throw new IllegalStateException("Falta la variable de entorno " + nombre);
        return v;
    }

    // Abre un almacen de claves: desde NOMBRE_B64 (Railway) o desde la ruta NOMBRE (local / laboratorio)
    private static KeyStore cargar(String nombre) throws Exception {
        char[] clave = entorno(nombre + "_PASSWORD").toCharArray();
        String b64 = System.getenv(nombre + "_B64");
        String ruta = System.getenv(nombre);
        InputStream in = (b64 != null && !b64.isBlank())
                ? new ByteArrayInputStream(Base64.getDecoder().decode(b64.trim()))
                : new FileInputStream(entorno(nombre));
        KeyStore ks = KeyStore.getInstance(ruta != null && ruta.endsWith(".jks") ? "JKS" : "PKCS12");
        try (InputStream is = in) { ks.load(is, clave); }
        return ks;
    }

    /** Lado Central: servidor TLS. Usa su certificado y su clave privada. */
    public static ServerSocket crearServidor(int puerto) throws Exception {
        KeyManagerFactory kmf = KeyManagerFactory.getInstance(KeyManagerFactory.getDefaultAlgorithm());
        kmf.init(cargar("TLS_KEYSTORE"), entorno("TLS_KEYSTORE_PASSWORD").toCharArray());
        SSLContext ctx = SSLContext.getInstance("TLS");
        ctx.init(kmf.getKeyManagers(), null, null);
        return ctx.getServerSocketFactory().createServerSocket(puerto);
    }

    /** Lado Monitor: conecta por TLS confiando solo en el certificado de Central. */
    public static Socket conectar(String host, int puerto, int timeoutMs) throws IOException {
        try {
            TrustManagerFactory tmf = TrustManagerFactory.getInstance(TrustManagerFactory.getDefaultAlgorithm());
            tmf.init(cargar("TLS_TRUSTSTORE"));
            SSLContext ctx = SSLContext.getInstance("TLS");
            ctx.init(null, tmf.getTrustManagers(), null);
            SSLSocket s = (SSLSocket) ctx.getSocketFactory().createSocket();
            s.connect(new InetSocketAddress(host, puerto), timeoutMs);
            s.setSoTimeout(timeoutMs);      // por si el servidor no habla TLS
            s.startHandshake();
            return s;
        } catch (IOException | IllegalStateException e) {
            throw e instanceof IOException io ? io : new IOException(e.getMessage(), e);
        } catch (Exception e) {
            throw new IOException("TLS: " + e.getMessage(), e);
        }
    }
}