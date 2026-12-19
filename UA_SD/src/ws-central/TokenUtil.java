import com.fasterxml.jackson.databind.JsonNode;
import com.fasterxml.jackson.databind.ObjectMapper;
import javax.crypto.Mac;
import javax.crypto.spec.SecretKeySpec;
import java.nio.charset.StandardCharsets;
import java.security.MessageDigest;
import java.util.Base64;

public class TokenUtil {

    //Crear "clase" para almacenar los atributos
    public record TokenData(String stationId, String location, long exp) {}

    //Crear Excepción al validar el token
    public static class TokenException extends Exception {
        public final String code;
        public TokenException(String code) {
            super(code);
            this.code = code;
        }
    }

    //Mapper para tratar objetos json
    private static final ObjectMapper MAPPER = new ObjectMapper();

    //Metodo para validar el token
    public static TokenData validate(String token, String secret) throws TokenException {
        //Comprobamos si el token existe, de hacerlo lo separamos en sus respecticas partes, payload y firm
        if (token == null) throw new TokenException("TOKEN_INVALID");
        String[] parts = token.split("\\.");
        if (parts.length != 2) throw new TokenException("TOKEN_INVALID");

        try {
            Mac mac = Mac.getInstance("HmacSHA256"); //Crear algoritmo Hmac
            mac.init(new SecretKeySpec(secret.getBytes(StandardCharsets.UTF_8), "HmacSHA256")); //Inicializarlo con el secreto
            byte[] esperada = mac.doFinal(parts[0].getBytes(StandardCharsets.UTF_8)); //Calcular firma esperada
            byte[] recibida = Base64.getUrlDecoder().decode(parts[1]); //Decodificar la firma obtenida

            //Si no son la misma, excepción
            if (!MessageDigest.isEqual(esperada, recibida)){ 
                throw new TokenException("TOKEN_INVALID");
            }

            //Decodificamos el payload y obtenemos su expiracion, comprobamos si ya ha expirado
            JsonNode json = MAPPER.readTree(Base64.getUrlDecoder().decode(parts[0]));
            long exp = json.get("exp").asLong();
            if (System.currentTimeMillis() / 1000 > exp)
                throw new TokenException("TOKEN_EXPIRED");

            //Si todo ha salido bien, devolvemos el objeto con los datos
            return new TokenData(json.get("sid").asText(), json.get("loc").asText(), exp);
        } catch (TokenException e) {
            throw e;
        } catch (Exception e) {
            throw new TokenException("TOKEN_INVALID");
        }
    }
}