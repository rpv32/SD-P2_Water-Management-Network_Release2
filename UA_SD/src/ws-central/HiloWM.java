import java.lang.Exception;
import java.net.Socket;
import java.io.*;
import java.net.SocketTimeoutException;
import java.sql.SQLException;
import java.time.Instant;

public class HiloWM extends Thread {

    private Socket skCliente;
    private DataBaseManager db;
    private String stationId;
    private boolean registrada;
    private int timeoutMonitor;
    private final String ip;

    private boolean cifrado = false;          // true cuando el canal ya va cifrado
    private boolean cifrarDesdeAhora = false; // se activa al registrar; "cifrado" se enciende tras enviar REGISTER_RESULT
    private boolean commError = false;        // true mientras no podamos descifrar sus mensajes

    private static final String TOKEN_SECRET = System.getenv("TOKEN_SECRET");

    public HiloWM(Socket p_cliente, int TimeoutMon, DataBaseManager db)
    {
        this.db = db;
        this.skCliente = p_cliente;
        this.stationId = "";
        this.registrada = false;
        this.timeoutMonitor = TimeoutMon;
        this.ip = (p_cliente.getInetAddress() != null) ? p_cliente.getInetAddress().getHostAddress() : "desconocida";
    }

    // Registro de auditoria: quien (actor), desde donde (IP de la estacion), que accion y resultado
    private void auditar(String actor, String evento, String resultado, String detalle) {
        db.auditar(actor, ip, evento, resultado, detalle);
    }

    /*
	* Lee datos del socket. Supone que se le pasa un buffer con hueco 
	*	suficiente para los datos. Devuelve el numero de bytes leidos o
	* 	null si hay error.
	*/
	public String leeSocket (Socket p_sk, String p_Datos) throws SocketTimeoutException
    {
        try
        {
            InputStream aux = p_sk.getInputStream();
            DataInputStream flujo = new DataInputStream( aux );
            p_Datos = new String();
            p_Datos = flujo.readUTF();
        }
        catch(EOFException e)
        {
            p_Datos = null;
        }
        catch (SocketTimeoutException e)
        {
            throw e;
        }
        catch (Exception e)
        {
            System.out.println("Error al leer del socket: " + e.toString());
            p_Datos = null;
        }
        return p_Datos;
    }

    /*
	* Escribe dato en el socket cliente. Devuelve numero de bytes escritos,
	* o -1 si hay error.
	*/
	public void escribeSocket (Socket p_sk, String p_Datos)
    {
        try
        {
            OutputStream aux = p_sk.getOutputStream();
            DataOutputStream flujo= new DataOutputStream( aux );
            flujo.writeUTF(p_Datos);
            flujo.flush();
        }
        catch (Exception e)
        {
            System.out.println("Error al escribir en el socket: " + e.toString());
        }
        return;
    }

    //Recibe la trama enviada por una estación y la valida
    //Formato de la trama: REGISTER_RESULT#correlationId#OK|ERROR#errorCode#message
    public String realizarRegistro(String p_Cadena){
        //Divido la trama
		String[] registro = p_Cadena.split("#", -1);
        String respuesta = "";

        //Compruebo que la trama sea válida
		if((registro.length == 3) && (registro[0].compareTo("REGISTER") == 0) &&
            (registro[1].compareTo("") != 0 && registro[2].compareTo("") != 0)){

            //Validamos el token del Registry (firma y caducidad)
            String idEstacion;
            try {
                idEstacion = TokenUtil.validate(registro[2], TOKEN_SECRET).stationId();
            } catch (Exception e) {
                auditar("desconocido", "AUTH_FAIL", "ERROR", "TOKEN_INVALID: token no valido o caducado");
                return "REGISTER_RESULT#" + registro[1] + "#ERROR#TOKEN_INVALID#Token no valido o caducado";
            }

            try{
                if(!db.existeEstacion(idEstacion)){
                    auditar(idEstacion, "AUTH_FAIL", "ERROR", "UNKNOWN_STATION: la estacion no existe en Central");
                    return "REGISTER_RESULT#" + registro[1] + "#ERROR#UNKNOWN_STATION#La estacion no existe en la base de datos";
                }

                //Compruebo que la estación no esté ya conectada
                if(WM_Central.registrarConexion(idEstacion)){
                    //Registro correcto
                    this.stationId = idEstacion;
                    this.registrada = true;
                    db.marcarMonitorConectado(this.stationId);

                    System.out.println("SRV: ID de la estación " + stationId);
                    byte[] clave = WM_Central.generarClave(this.stationId, skCliente);
                    respuesta = "REGISTER_RESULT#" + registro[1] + "#OK##Estación registrada correctamente#" + java.util.Base64.getEncoder().encodeToString(clave);
                    cifrarDesdeAhora = true;

                    auditar(stationId, "AUTH_OK", "OK", "Autenticacion correcta; clave simetrica nueva entregada");
                    // Si sus claves estaban revocadas, la estacion vuelve a servicio
                    WM_Central.renovarServicioTrasRevocacion(stationId, ip);
                }else{
                    auditar(idEstacion, "AUTH_FAIL", "ERROR", "ALREADY_CONNECTED: la estacion ya tiene un Monitor conectado");
                    //La estación ya estaba conectada
					respuesta = "REGISTER_RESULT#" + registro[1] + "#ERROR#ALREADY_CONNECTED#La estación ya tiene un Monitor conectado";
                }
            }catch(Exception e){
                respuesta = "REGISTER_RESULT#" + registro[1] + "#ERROR#PERSISTENCE_ERROR#Error al validar o registrar la estacion";
            }

        }else{
            String correlationId = "";

            if(registro.length > 1){
                correlationId = registro[1];
            }
            auditar("desconocido", "AUTH_FAIL", "ERROR", "INVALID_FIELD: trama de registro no valida");
            respuesta = "ERROR#" + correlationId + "#INVALID_FIELD#Registro no válido";
        }

        return respuesta;
    }

    //Recibe la trama enviada por una estación y la valida
	public String crearError(String[] p_Campos,String p_Codigo,String p_Mensaje){
        String correlationId = "";

        if (p_Campos.length > 1){
            correlationId = p_Campos[1];
        }

        return "ERROR#"+ correlationId + "#" + p_Codigo + "#" + p_Mensaje;
    }

    /*
     * Procesa los mensajes recibidos desde el Monitor.
     */
    public String procesarMensaje(String p_Cadena){
        String[] campos = p_Cadena.split("#", -1);
        String respuesta = "";

        //Si el mensaje está vacío
		if(campos.length == 0 || campos[0].compareTo("") == 0){
            return "ERROR##MALFORMED_MESSAGE#Mensaje no valido";
        }

        if (!"MONITOR_HEARTBEAT".equals(campos[0])) {
            System.out.println("SRV: El mensaje recibido es: " + campos[0]);
        }

        //Mensaje de registro.
		if(campos[0].compareTo("REGISTER") == 0){
            //Si está registrado, no se puede registrar de nuevo.
			if(registrada){
                String correlationId = "";

                if(campos.length > 1){
                    correlationId = campos[1];
                }

                respuesta = "ERROR#" + correlationId + "#ALREADY_REGISTERED#La conexion ya esta registrada";
            }else{
                if (campos.length != 3) {
                    respuesta = crearError(campos, "BAD_FIELD_COUNT", "Numero incorrecto de campos");
                } else {
                    respuesta = realizarRegistro(p_Cadena);
                }
            }
        }else if(campos[0].compareTo("MONITOR_HEARTBEAT") == 0){
            //Mensaje de vida del Monitor.
			//MONITOR_HEARTBEAT#messageId#stationId#engineHealth#occurredAt
            if(campos.length != 5){
                //Si mensaje no tiene campos correctos
				respuesta = crearError(campos,"BAD_FIELD_COUNT","Numero incorrecto de campos");

            }else if(!registrada){
                //Si el Monitor no está registrado
				respuesta = crearError(campos,"NOT_REGISTERED","El Monitor debe registrarse primero");

            }else if(campos[2].compareTo(stationId) != 0){
                //Si el ID del heartbeat no corresponde con el de la estación registrada
				respuesta = crearError(campos,"UNKNOWN_STATION","La estacion no corresponde con esta conexion");

            }else if(campos[1].compareTo("") == 0 || campos[3].compareTo("") == 0 || campos[4].compareTo("") == 0){
                //Si algún campo del mensaje está vacío
				respuesta = crearError(campos,"INVALID_FIELD","El mensaje contiene campos vacios");

            }else if(campos[3].compareTo("OK") != 0 && campos[3].compareTo("KO") != 0 && campos[3].compareTo("UNKNOWN") != 0){
                //Si el estado del Engine no es válido
				respuesta = crearError(campos,"INVALID_FIELD","El estado del Engine no es valido");

            }
            else{
                try
                {
                    Instant.parse(campos[4]);
                }
                catch (Exception e)
                {
                    respuesta = crearError(campos,"INVALID_FIELD","Fecha no valida");
                    return respuesta;
                }

                try{
                    db.registrarHeartbeat(stationId, campos[3]);
                } catch (SQLException e) {
                    System.out.println("Error BD al registrar heartbeat: " + e.getMessage());

                    return crearError(campos,"PERSISTENCE_ERROR","No se pudo registrar el heartbeat");
                }

                //System.out.println("SRV: Heartbeat de " + stationId + ". Estado del Engine: " + campos[3]);
				//Heartbeat correcto no necesita respuesta.
                respuesta = "";
            }
        } else if(campos[0].compareTo("INCIDENT") == 0){
            //Aviso de incidencia.
			//INCIDENT#messageId#stationId#cause#sessionId#occurredAt
            if (campos.length != 6){
                //Si mensaje no tiene campos correctos
				respuesta = crearError(campos, "BAD_FIELD_COUNT", "Numero incorrecto de campos");

            }else if(!registrada){
                //Si el Monitor no está registrado
				respuesta = crearError(campos, "NOT_REGISTERED", "El Monitor debe registrarse primero");

            }else if(campos[2].compareTo(stationId) != 0){
                //Si el ID de la incidencia no corresponde con el de la estación registrada
				respuesta = crearError(campos, "UNKNOWN_STATION", "La estacion no corresponde con esta conexion");

            }else if(campos[1].compareTo("") == 0 || campos[3].compareTo("") == 0 || campos[5].compareTo("") == 0){
                //Si algún campo del mensaje está vacío
				respuesta = crearError(campos, "INVALID_FIELD", "La incidencia contiene campos vacios");

            }else if (campos[3].compareTo("ENGINE_KO") != 0 && campos[3].compareTo("ENGINE_TIMEOUT") != 0){
                respuesta = crearError(campos, "INVALID_FIELD", "La causa de la incidencia no es valida");
            }
            else
            {
                try
                {
                    Instant.parse(campos[5]);
                    db.abrirIncidencia(campos[2], campos[3], campos[4], campos[1]);
                }
                catch (Exception e)
                {
                    respuesta = crearError(campos, "INVALID_FIELD", "Fecha no valida");
                    return respuesta;
                }
                auditar(stationId, "ENGINE_INCIDENT", "ALERT", "causa=" + campos[3] + " sesion=" + campos[4]);
                try {
                    WM_Central.notificarIncidencia(stationId, campos[3]);
                } catch (InterruptedException e) {
                    Thread.currentThread().interrupt();
                    System.err.println("SRV: envio del aviso al operario interrumpido");
                } catch (Exception e) {
                    System.err.println( "SRV: incidencia registrada, pero no se pudo confirmar el aviso al operario: " + e.getMessage());
                }

                System.out.println( "SRV: Incidencia en " + stationId + ". Causa: " + campos[3]);

                respuesta = "";
            }
        }else if(campos[0].compareTo("RECOVERY") == 0){
            //Aviso de recuperación.
			//RECOVERY#messageId#stationId#occurredAt
            if(campos.length != 4){
                //Si mensaje no tiene campos correctos
				respuesta = crearError(campos, "BAD_FIELD_COUNT", "Numero incorrecto de campos");

            }else if(!registrada){
                //Si el Monitor no está registrado
				respuesta = crearError(campos, "NOT_REGISTERED", "El Monitor debe registrarse primero");

            }else if(campos[2].compareTo(stationId) != 0){
                //Si el ID de la recuperación no corresponde con el de la estación registrada
				respuesta = crearError(campos, "UNKNOWN_STATION", "La estacion no corresponde con esta conexion");

            }else if(campos[1].compareTo("") == 0 || campos[3].compareTo("") == 0){
                //Si algún campo del mensaje está vacío
				respuesta = crearError(campos, "INVALID_FIELD", "La recuperacion contiene campos vacios");

            }else
            {
                try
                {
                    Instant.parse(campos[3]);
                    db.cerrarIncidencia(campos[2]);
                }
                catch (Exception e)
                {
                    respuesta = crearError(campos, "INVALID_FIELD", "Fecha no valida");
                    return respuesta;
                }
                auditar(stationId, "ENGINE_RECOVERY", "OK", "El Engine vuelve a responder OK");

                System.out.println("SRV: La estacion " + stationId + " vuelve a estar operativa");

                respuesta = "";
            }
        }else{
			//Operación no reconocida.
            respuesta = crearError(campos, "UNKNOWN_OPERATION", "Operacion desconocida");
        }

        return respuesta;
    }

    // Envia una trama a la estacion, cifrada si el canal ya va cifrado
    private void enviar(String trama) {
        try {
            if (cifrado) {
                byte[] clave = WM_Central.obtenerClave(stationId);
                if (clave == null) return;                         // claves revocadas
                trama = "ENC#" + CryptoUtil.cifrar(clave, trama);
            }
            escribeSocket(skCliente, trama);
        } catch (Exception e) {
            System.out.println("SRV: no se pudo cifrar la respuesta: " + e.getMessage());
        }
    }

    // Descifra "ENC#...". Devuelve null si no se puede: clave distinta, trama alterada o sin cifrar
    private String descifrar(String trama) {
        if (!trama.startsWith("ENC#")) return null;
        byte[] clave = WM_Central.obtenerClave(stationId);
        if (clave == null) return null;
        try { return CryptoUtil.descifrar(clave, trama.substring(4)); }
        catch (Exception e) { return null; }
    }

    public void run() {
        String respuesta = "";
        String Cadena="";
		/*
    	* Se leen mensajes hasta que el Monitor cierra la conexión.
        */
        try {
            skCliente.setSoTimeout(timeoutMonitor);

            while(true){
				//Leo el mensaje enviado por el cliente
                Cadena = this.leeSocket (skCliente, Cadena);

                if(Cadena == null){
                    break;
                }

                // Con el canal cifrado, toda trama debe llegar como ENC#...
                if(cifrado){
                    String claro = descifrar(Cadena);
                    if(claro == null){
                        if(!commError){            // avisamos solo al empezar el problema
                            commError = true;
                            db.marcarErrorComunicacion(stationId, true);
                            System.out.println("SRV: [COMM_ERROR] Mensajes no comprensibles de la estacion " + stationId);
                            auditar(stationId, "COMM_ERROR", "ERROR", "Mensajes no comprensibles (clave distinta o trama alterada)");
                            escribeSocket(skCliente, "ERROR##DECRYPT_FAILED#Mensajes no comprensibles"); // en claro, sin secretos
                        }
                        continue;
                    }
                    if (commError) {
                        commError = false;
                        db.marcarErrorComunicacion(stationId, false);
                        System.out.println("SRV: [COMM_OK] Comunicacion restaurada con la estacion " + stationId);
                        auditar(stationId, "COMM_OK", "OK", "Comunicacion cifrada restaurada");
                    }
                    Cadena = claro;
                }

                respuesta = this.procesarMensaje(Cadena);

                if(respuesta.compareTo("") != 0){
                    this.enviar(respuesta);
                }

                // El REGISTER_RESULT acaba de salir en claro: a partir de ahora, todo cifrado
                if(cifrarDesdeAhora){
                    cifrado = true; cifrarDesdeAhora = false;
                }
            }
        }catch (SocketTimeoutException e){
            System.out.println("SRV: Timeout de la estacion " + stationId);
            auditar(registrada ? stationId : "desconocido", "MONITOR_TIMEOUT", "ERROR", "Sin mensajes del Monitor durante el timeout configurado");
        } catch (Exception e) {
            System.out.println("Error: " + e.toString());
        } finally{
            //Si la conexión se había registrado se elimina de la lista de estaciones conectadas
			if(registrada){
                db.marcarErrorComunicacion(stationId, false);
                try{
                    db.marcarMonitorDesconectado(stationId);
                }catch(Exception e){
                    System.out.println("Error en la base de datos al marcar la desconexion de "+stationId+":"+e.toString());
                }

                WM_Central.cerrarConexion(stationId);
                auditar(stationId, "MONITOR_DISCONNECTED", "OK", "Conexion del Monitor cerrada");
                System.out.println("SRV: Conexión cerrada con la estación " + stationId);
            }else{
                System.out.println("SRV: Conexión cerrada sin estación registrada");
            }

            //Se intenta cerrar siempre el socket con el cliente si se ha producido error como si no
			try {
                skCliente.close();
            } catch (Exception e) {
                System.out.println("Error al cerrar socket: " + e.toString());
            }
        }
    }
}