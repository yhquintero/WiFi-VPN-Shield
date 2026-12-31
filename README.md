# WiFi-VPN-Shield

## Wi-Fi Lock & VPN Shield v4

Ejecuta el script como administrador desde Windows PowerShell 5.1 o PowerShell 7:

```powershell
cd 'D:\Proyectos\Github\WiFi-VPN-Shield'
.\WiFi-VPN-Shield-v4.ps1
```

Al abrir la ventana se inicia automáticamente el siguiente proceso:

1. Escanea el adaptador Wi-Fi y las redes visibles.
2. Prioriza la red con mayor señal que tenga un perfil guardado en Windows.
3. Conecta y bloquea ese perfil; si la mejor red falla, prueba las siguientes con perfil.
4. Aplica la optimización equilibrada con copia de seguridad.
5. Inicia la vigilancia de Wi-Fi/VPN y la medición periódica de Internet.

Si no hay una red con perfil guardado, el programa lo indica y no intenta adivinar credenciales. Conéctate una vez desde Windows y vuelve a ejecutarlo.

### Gráficos y velocidad

- **Internet real**: descarga medida desde bytes y tiempo, con Cloudflare y Cachefly como fuentes automáticas.
- **VPN RX/TX**: diferencias de los contadores del adaptador VPN activo; no son la velocidad nominal del Wi-Fi.
- **Duración y detalles VPN**: cronómetro desde la detección de la VPN, estado del adaptador, IP local y endpoint remoto cuando Windows expose conexiones de los procesos VPN. Si no se detecta el servidor, se muestra “no detectado”.
- **Wi-Fi nominal/RX/TX**: información del adaptador, separada de la medición de Internet.

Fast.com se mantiene como primera opción oficial en el navegador. No se incluye una implementación inestable de scraping de su token/API no documentada; la medición automática utiliza Cloudflare y, si falla, Cachefly. Respuestas `Forbidden`, HTML/JSON, cuerpos pequeños o descargas incompletas se rechazan.

La vigilancia puede reconectar Wi-Fi y recuperar servicios o adaptadores VPN existentes sin reiniciar TCP/IP automáticamente. No garantiza que la VPN nunca se desconecte ni que la velocidad supere el ancho de banda contratado.

## Validación requerida antes de fusionar

La validación visual, de Wi-Fi, VPN y de medición debe hacerse en un Windows 11 real con el adaptador MT7921; la validación de sintaxis en otro entorno no sustituye esa prueba. En ese equipo, con sesión de administrador:

1. Ejecuta `.\WiFi-VPN-Shield-v4.ps1` desde `D:\Proyectos\Github\WiFi-VPN-Shield` con Windows PowerShell 5.1.
2. Confirma que el registro muestra el SSID recibido por el worker, que se selecciona una red con perfil y que el modo automático conecta, optimiza e inicia los monitores.
3. Si la mejor red falla, comprueba que se prueban las siguientes redes con perfil y que se informa cuando ninguna es útil.
4. Abre OpenVPN Connect, conecta un perfil y comprueba RX/TX, duración, estado, IP local y servidor (o el aviso honesto “no detectado”).
5. Repite la medición de Internet y verifica que los cuerpos incompletos, HTML/JSON y respuestas `Forbidden` no se presentan como velocidad válida.

Las comprobaciones estáticas no sustituyen esta prueba. Si el worker recibe un payload incompleto, revisa la línea `Payload recibido` del registro: la nueva versión muestra el SSID y el perfil que llegan al worker. `Monitor` puede recuperarlos desde la conexión actual como fallback, pero `Connect` debe recibir el SSID explícitamente.

Si un comando de la reparación profunda devuelve `Acceso denegado`, el programa la informa como **reparación parcial**, no como un éxito; repite esa operación desde una sesión elevada si Windows lo solicita.
