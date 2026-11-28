# Publicar GLPI con Cloudflare Tunnel

Esta guía muestra cómo crear un túnel remoto en Cloudflare y dirigir un hostname público a una instancia de GLPI-Autobox. Los nombres y dominios de los ejemplos son ficticios.

> **Aviso de seguridad:** publicar una ruta hace que el hostname sea accesible desde Internet. El túnel evita abrir puertos entrantes en el servidor, pero no restringe quién visita el sitio. Mantén GLPI actualizado, usa una contraseña fuerte y protege el acceso con Cloudflare Access si el sitio debe ser privado. Nunca compartas ni publiques el token del túnel.

## Requisitos

- Un dominio activo y gestionado en Cloudflare.
- El instalador de GLPI-Autobox y acceso de administrador al panel de Cloudflare.
- Un hostname de ejemplo, como `glpi.example.com`; reemplázalo por uno de tu dominio.

## 1. Crear el túnel en Cloudflare

1. Abre **Networking → Tunnels** en el panel de Cloudflare.
2. Pulsa **Create Tunnel** y escribe un nombre descriptivo, por ejemplo `glpi-autobox`.
3. Crea el túnel y selecciona el conector **Docker** para mostrar sus instrucciones.

![Formulario para crear un túnel en Cloudflare](https://github.com/user-attachments/assets/d6890f26-f84d-4675-9cce-32f6602bd300)

4. Cloudflare mostrará el token del túnel dentro de un comando. **No copies ni publiques el comando completo.** Copia solo el token y pégalo en `TUNNEL_TOKEN` dentro del `.env` de GLPI-Autobox.
5. Guarda el `.env` con permisos privados y continúa el despliegue con `sudo ./autoinstaller.sh`. GLPI-Autobox ejecuta `cloudflared` como parte del stack; no es necesario crear otro conector Docker aparte.
6. Espera a que el túnel aparezca como **Healthy** o conectado en Cloudflare. No compartas capturas de la pantalla que muestra el token.

> El token equivale a una credencial: quien lo obtiene puede conectar un conector a ese túnel. Si se expone, rótalo desde el panel y actualiza `TUNNEL_TOKEN` en `.env`.

## 2. Añadir el hostname público

Cuando el stack esté iniciado, abre el túnel en **Networking → Tunnels**, entra en **Routes** y pulsa **Add route → Published application**.

![Formulario para añadir una aplicación publicada](https://github.com/user-attachments/assets/f7fbb5d1-d056-40b5-a780-5f5dbef01dc9)

Completa el formulario así:

- **Subdomain:** el subdominio que quieras, por ejemplo `glpi`.
- **Domain:** selecciona tu dominio gestionado en Cloudflare. El hostname final del ejemplo sería `glpi.example.com`.
- **Path:** déjalo vacío para publicar toda la aplicación.
- **Service URL:** usa el destino local que indica GLPI-Autobox. En la configuración estándar es `http://127.0.0.1:8080`.

Pulsa **Add route** para guardar. Cloudflare crea automáticamente el registro DNS que apunta al túnel. No introduzcas la URL pública de GLPI como Service URL: ese campo debe apuntar al servicio local alcanzable desde `cloudflared`.

## 3. Terminar y comprobar

1. En el `.env`, configura `GLPI_URL` con el hostname público y HTTPS, por ejemplo `https://glpi.example.com`.
2. Espera a que el túnel indique que está conectado.
3. Abre el hostname en una ventana privada y comprueba que aparece la página de acceso de GLPI.
4. Si no carga, revisa que el túnel esté conectado, que el hostname apunte al servicio local correcto y que el contenedor GLPI esté saludable.

La conexión entre el visitante y Cloudflare usa HTTPS. Cloudflare Tunnel conecta con el servicio local por la URL indicada en la ruta; no cambies el protocolo a HTTPS salvo que el servicio local realmente ofrezca HTTPS.

## Importante sobre acceso público

Un **Published application** publica el hostname para cualquier visitante de Internet, salvo que añadas una política de acceso. Si GLPI es solo para tu organización, protege el hostname con Cloudflare Access y prueba también las integraciones que necesiten acceso externo. No publiques el token, el dominio real, el ID del túnel ni capturas que los muestren.

## Documentación oficial

- [Cloudflare Tunnel: configuración inicial](https://developers.cloudflare.com/tunnel/get-started/)
- [Cloudflare Tunnel: rutas](https://developers.cloudflare.com/tunnel/concepts/routing/)
- [Cloudflare: orígenes HTTPS](https://developers.cloudflare.com/tunnel/troubleshooting/https-origins/)
