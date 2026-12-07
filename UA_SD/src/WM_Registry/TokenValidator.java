import java.nio.charset.StandardCharsets;
import java.security.MessageDigest;
import java.time.Instant;
import java.util.Base64;

import javax.crypto.Mac;
import javax.crypto.spec.SecretKeySpec;

import com.fasterxml.jackson.databind.JsonNode;
import com.fasterxml.jackson.databind.ObjectMapper;

/**
 * Valida los tokens emitidos por WM_Registry sin llamarle.
 * Formato: base64url(payload).base64url(HMAC-SHA256(secreto, texto base64url del payload))
 * payload JSON: {"sid":"WS-01","loc":"Parque...","iat":epochSegundos,"exp":epochSegundos}
 * El secreto viene de la variable de entorno REGISTRY_TOKEN_SECRET, nunca del codigo.
 */
public final class TokenValidator {

    public record Claims(String stationId, String location, long iat, long exp) {
    }

    /** code: TOKEN_INVALID o TOKEN_EXPIRED, los mismos codigos del protocolo. */
    public static class TokenException extends Exception {
        private static final long serialVersionUID = 1L;
        public final String code;

        public TokenException(String code, String message) {
            super(message);
            this.code = code;
        }
    }

    private static final ObjectMapper JSON = new ObjectMapper();
    private final byte[] secreto;

    public TokenValidator(String secreto) {
        if (secreto == null || secreto.isBlank()) {
            throw new IllegalArgumentException("Falta el secreto REGISTRY_TOKEN_SECRET");
        }
        this.secreto = secreto.getBytes(StandardCharsets.UTF_8);
    }

    public static TokenValidator desdeEntorno() {
        return new TokenValidator(System.getenv("REGISTRY_TOKEN_SECRET"));
    }

    public Claims validar(String token) throws TokenException {
        if (token == null) {
            throw new TokenException("TOKEN_INVALID", "Token vacio");
        }
        String[] partes = token.split("\\.", -1);
        if (partes.length != 2) {
            throw new TokenException("TOKEN_INVALID", "Formato de token no valido");
        }
        try {
            Mac mac = Mac.getInstance("HmacSHA256");
            mac.init(new SecretKeySpec(secreto, "HmacSHA256"));
            byte[] esperada = mac.doFinal(partes[0].getBytes(StandardCharsets.US_ASCII));
            byte[] recibida = Base64.getUrlDecoder().decode(partes[1]);
            if (!MessageDigest.isEqual(esperada, recibida)) {
                throw new TokenException("TOKEN_INVALID", "Firma no valida");
            }
            JsonNode n = JSON.readTree(Base64.getUrlDecoder().decode(partes[0]));
            Claims c = new Claims(n.path("sid").asText(""), n.path("loc").asText(""),
                    n.path("iat").asLong(0), n.path("exp").asLong(0));
            if (c.stationId().isEmpty()) {
                throw new TokenException("TOKEN_INVALID", "El token no indica estacion");
            }
            if (c.exp() <= Instant.now().getEpochSecond()) {
                throw new TokenException("TOKEN_EXPIRED", "Token caducado");
            }
            return c;
        } catch (TokenException e) {
            throw e;
        } catch (Exception e) {
            throw new TokenException("TOKEN_INVALID", "Token no valido");
        }
    }
}
