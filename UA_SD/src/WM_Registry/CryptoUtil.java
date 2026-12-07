import java.nio.ByteBuffer;
import java.nio.charset.StandardCharsets;
import java.security.GeneralSecurityException;
import java.security.SecureRandom;
import java.util.Base64;

import javax.crypto.Cipher;
import javax.crypto.spec.GCMParameterSpec;
import javax.crypto.spec.SecretKeySpec;

/**
 * Cifrado simetrico AES-256-GCM.
 * Formato del mensaje cifrado (Base64 estandar): iv (12 bytes) + texto cifrado + etiqueta GCM (16 bytes).
 * Si la clave es distinta o el mensaje esta alterado, descifrar() lanza una excepcion (AEADBadTagException).
 */
public final class CryptoUtil {

    private static final SecureRandom RNG = new SecureRandom();
    private static final int IV_BYTES = 12;
    private static final int TAG_BITS = 128;

    private CryptoUtil() {
    }

    /** Genera una clave nueva de 256 bits codificada en Base64. */
    public static String generarClaveBase64() {
        byte[] clave = new byte[32];
        RNG.nextBytes(clave);
        return Base64.getEncoder().encodeToString(clave);
    }

    public static String cifrar(String claveBase64, String texto) throws GeneralSecurityException {
        byte[] iv = new byte[IV_BYTES];
        RNG.nextBytes(iv);
        Cipher cipher = Cipher.getInstance("AES/GCM/NoPadding");
        cipher.init(Cipher.ENCRYPT_MODE, clave(claveBase64), new GCMParameterSpec(TAG_BITS, iv));
        byte[] cifrado = cipher.doFinal(texto.getBytes(StandardCharsets.UTF_8));
        return Base64.getEncoder().encodeToString(
                ByteBuffer.allocate(iv.length + cifrado.length).put(iv).put(cifrado).array());
    }

    public static String descifrar(String claveBase64, String mensajeBase64) throws GeneralSecurityException {
        byte[] todo;
        try {
            todo = Base64.getDecoder().decode(mensajeBase64);
        } catch (IllegalArgumentException e) {
            throw new GeneralSecurityException("Base64 no valido");
        }
        if (todo.length < IV_BYTES + TAG_BITS / 8) {
            throw new GeneralSecurityException("Mensaje demasiado corto");
        }
        Cipher cipher = Cipher.getInstance("AES/GCM/NoPadding");
        cipher.init(Cipher.DECRYPT_MODE, clave(claveBase64),
                new GCMParameterSpec(TAG_BITS, todo, 0, IV_BYTES));
        byte[] claro = cipher.doFinal(todo, IV_BYTES, todo.length - IV_BYTES);
        return new String(claro, StandardCharsets.UTF_8);
    }

    private static SecretKeySpec clave(String claveBase64) throws GeneralSecurityException {
        byte[] k;
        try {
            k = Base64.getDecoder().decode(claveBase64);
        } catch (IllegalArgumentException e) {
            throw new GeneralSecurityException("Clave no valida");
        }
        if (k.length != 32) {
            throw new GeneralSecurityException("La clave debe tener 256 bits");
        }
        return new SecretKeySpec(k, "AES");
    }
}
