import java.nio.charset.StandardCharsets;
import java.security.GeneralSecurityException;
import java.security.SecureRandom;
import java.util.Base64;
import javax.crypto.Cipher;
import javax.crypto.spec.GCMParameterSpec;
import javax.crypto.spec.SecretKeySpec;

/** AES-256-GCM. Formato: Base64( iv(12) + texto cifrado + etiqueta(16) ). */
public final class CryptoUtil {
    private static final SecureRandom RNG = new SecureRandom();
    private CryptoUtil() { }

    public static String cifrar(byte[] clave, String texto) throws GeneralSecurityException {
        byte[] iv = new byte[12];
        RNG.nextBytes(iv);                                   // iv nuevo en cada mensaje
        Cipher c = Cipher.getInstance("AES/GCM/NoPadding");
        c.init(Cipher.ENCRYPT_MODE, new SecretKeySpec(clave, "AES"), new GCMParameterSpec(128, iv));
        byte[] ct = c.doFinal(texto.getBytes(StandardCharsets.UTF_8));
        byte[] todo = new byte[iv.length + ct.length];
        System.arraycopy(iv, 0, todo, 0, iv.length);
        System.arraycopy(ct, 0, todo, iv.length, ct.length);
        return Base64.getEncoder().encodeToString(todo);
    }

    public static String descifrar(byte[] clave, String base64) throws GeneralSecurityException {
        byte[] todo;
        try { todo = Base64.getDecoder().decode(base64); }
        catch (IllegalArgumentException e) { throw new GeneralSecurityException("Base64 no valido"); }
        if (todo.length < 12 + 16) throw new GeneralSecurityException("Mensaje demasiado corto");
        Cipher c = Cipher.getInstance("AES/GCM/NoPadding");
        c.init(Cipher.DECRYPT_MODE, new SecretKeySpec(clave, "AES"), new GCMParameterSpec(128, todo, 0, 12));
        return new String(c.doFinal(todo, 12, todo.length - 12), StandardCharsets.UTF_8);
    }
}