# WiFi-VPN-Shield

## Wi-Fi Lock & VPN Shield v4

Ejecuta el script desde Windows PowerShell 5.1 o PowerShell 7. Si abres la interfaz sin
permisos de administrador, el programa solicita confirmación para relanzarla mediante UAC;
no cambia la directiva de ejecución global ni amplía permisos más allá de esa elevación:

```powershell
cd 'D:\Proyectos\Github\WiFi-VPN-Shield'
.\WiFi-VPN-Shield-v4.ps1
```

Si ya abriste con `powershell.exe -ExecutionPolicy Bypass -File`, la copia elevada conserva
ese modo solamente para su proceso. La elevación siempre requiere confirmación en la solicitud
UAC; los workers no se relanzan automáticamente y no se modifican los permisos globales del sistema.

Al abrir la ventana se inicia automáticamente el siguiente proceso:

1. Escanea el adaptador Wi-Fi y las redes visibles.
2. Prioriza la red con mayor señal que tenga un perfil guardado en Windows.
3. Conecta y bloquea ese perfil; si la mejor red falla, prueba las siguientes con perfil.
4. Aplica la optimización equilibrada con copia de seguridad.
5. Inicia la vigilancia de Wi-Fi/VPN y la medición periódica de Internet.

El refresco inicial se ejecuta como una tarea `Scan` independiente y, cuando termina
correctamente, continúa con el flujo `Auto`; las dos tareas no se solapan. Si `Scan`
encuentra una conexión activa, también puede recuperar su SSID y perfil desde la
interfaz sin reemplazar una selección manual posterior.

La vigilancia de Wi-Fi y sus contadores RX/TX no depende de que Internet responda.
Si HTTP falla, la interfaz muestra el estado “sin Internet” y el monitor Wi-Fi puede
seguir midiendo el tráfico real; no se presenta esa situación como Internet confirmado.

Si no hay una red con perfil guardado, el programa lo indica y no intenta adivinar
credenciales. La opción **Red sin perfil** permite autorizar la introducción de la
contraseña y crear el perfil mediante Windows.

### Conmutación automática de redes

- La casilla **Cambiar red auto** activa la conmutación durante la vigilancia.
- Solo se conectan automáticamente redes que ya tienen un perfil guardado.
- Si el enlace deja de ser saludable, el worker busca una alternativa conocida.
- Si el enlace está bien, cambia solo cuando otra red supera la señal actual por
  un margen y cumple un mínimo de señal. El enfriamiento evita cambios continuos.
- Una red mejor pero sin perfil genera una solicitud en la UI. No se conecta ni se
  guarda su contraseña sin consentimiento.
- El diálogo solicita autorización explícita y contraseña. `WlanSetProfile` crea o
  actualiza el perfil para el usuario actual y Windows cifrará la clave en su
  almacén. El script no exporta perfiles, no crea XML en disco y no registra la clave.
- Las redes empresariales/802.1X deben configurarse desde Windows con sus
  certificados o credenciales. WPA2, WPA3 y redes abiertas tienen rutas distintas.

El worker actualiza SSID y perfil después de un cambio para que la vigilancia no
intente reconectar a la red anterior. Si el listado de perfiles tiene un formato que
el parser no reconoce, se usa como fallback el perfil que `netsh wlan show interfaces`
muestra para la conexión actual. El botón **Diagnóstico** incluye el listado de
perfiles y la salida de interfaces sin `key=clear`, para poder revisar las etiquetas
reales sin exportar ni registrar la clave Wi-Fi. La conmutación puede interrumpir
temporalmente la VPN; no se garantiza una conexión permanente.

### Transporte de workers

Los trabajos usan `Start-Job -ScriptBlock` con un wrapper estático. `Mode` y el payload
Base64 se capturan con `$using:` y el wrapper invoca el mismo `.ps1` con parámetros con
nombre y `-FromJobWrapper`; así no dependen de `ArgumentList` ni de la línea de comandos
de `-FilePath` en Windows PowerShell 5.1. El parser conserva compatibilidad con `v1`,
`Modo|base64:...` y parámetros normales para workers directos o antiguos. El wrapper es
estático y no interpola JSON en código. El worker admite una decodificación JSON adicional
si PowerShell deserializa el objeto como texto y rechaza escalares o arrays como payload.
Los payloads con campos `Password`, `Passphrase`, `Credentials`, `SharedKey` o
`KeyMaterial` se rechazan. El diagnóstico muestra tipo, claves, SSID y perfil, pero
nunca el contenido completo ni la cadena Base64.

### Gráficos y velocidad

- **Tráfico en tiempo real**: área bajo la curva, rejilla, valor actual y leyenda con
  Wi-Fi RX/TX, Internet, VPN RX y VPN TX en KB/s. Los puntos se dibujan con tipos GDI+
  explícitos; la primera muestra sin delta de bytes se marca `--`, no como cero real.
- **Internet real**: descarga medida desde bytes y tiempo, con Cloudflare, OVH y Cachefly
  como fuentes automáticas. La alcanzabilidad se comprueba además con respuestas HTTP
  reales (`generate_204` o `connecttest.txt`), no con IP, gateway o asociación Wi-Fi.
- **VPN RX/TX**: diferencias de los contadores del adaptador VPN activo; no son la
  velocidad nominal del Wi-Fi.
- **Estados separados**: la cabecera distingue Wi-Fi asociado, enlace saludable e
  Internet confirmado. “Wi-Fi + Internet” solo aparece cuando los tres estados son
  compatibles; una descarga correcta también confirma Internet.
- **Duración y detalles VPN**: cronómetro desde la detección de la VPN, estado del
  adaptador, IP local y endpoint remoto cuando Windows expose conexiones de los
  procesos VPN. Si no se detecta el servidor, se muestra “no detectado”.
- **Wi-Fi nominal/RX/TX**: información del adaptador y deltas de bytes, separada de la
  medición de descarga de Internet. La conversión usa 1 Mbps = 1.000.000 bits/s. Si
  Windows no expone los contadores de estadísticas, la tasa se marca como no válida.

Fast.com se mantiene como primera opción oficial en el navegador. No se incluye una
implementación inestable de scraping de su token/API no documentada; la medición
automática utiliza Cloudflare, OVH y, si falla, Cachefly. Las descargas usan
`HttpWebRequest`, con el proxy del sistema y sin suplantar cabeceras de navegador.
Respuestas `Forbidden`, HTML/JSON, cuerpos pequeños, descargas incompletas o tiempos
superados se rechazan; cuando todas fallan, el resultado conserva el detalle de cada
endpoint para distinguir HTTP, DNS, conexión o timeout. No se cambian endpoints ni se
ejecutan resets de TCP/IP como parte de una medición.

La vigilancia puede reconectar Wi-Fi y recuperar servicios o adaptadores VPN existentes
sin reiniciar TCP/IP automáticamente. No garantiza que la VPN nunca se desconecte ni que
la velocidad supere el ancho de banda contratado.

### Interfaz compacta

La iteración aplicada según `PROMPT_ESPECIAL.md` corrige el estiramiento de los
botones sin eliminar ninguna acción:

- `New-UIButton` fija ancho, alto y `AutoSize = false`; ya no usa `Dock = Fill`
  para los botones, por lo que no ocupan toda la celda disponible.
- Los paneles de control declaran filas de tamaño `Absolute` y una última fila
  `Percent` que absorbe el espacio libre al maximizar o redimensionar.
- Los botones de redes, conexión, vigilancia, medición y registro conservan sus
  eventos y tienen tamaños compactos; las casillas también conservan su texto.
- Los controles estándar usan marcas ASCII legibles; el icono de conexión se dibuja
  con GDI+ y no depende de fuentes de símbolos. El porcentaje de señal tiene fondo
  contraste incluso cuando la red está seleccionada.
- La comprobación visual debe incluir Windows 11, escala de pantalla y ventana
  maximizada. La validación estática no demuestra el aspecto renderizado.

## Prompt profesional reutilizable

[`PROMPT_ESPECIAL.md`](PROMPT_ESPECIAL.md) contiene un único prompt para aplicar en
cualquier proyecto, junto con el registro de esta iteración y sus criterios de aceptación.

## Validación requerida antes de fusionar

La validación visual, de Wi-Fi, VPN y de medición debe hacerse en un Windows 11 real con
el adaptador MT7921; la validación de sintaxis en otro entorno no sustituye esa prueba.
En ese equipo, con sesión de administrador, pulsa **Diagnóstico** antes de `Auto` y conserva
la salida de `netsh wlan show profiles` y `netsh wlan show interfaces` sin `key=clear`.
Si las mediciones fallan, conserva también el detalle de cada endpoint y las comprobaciones
de solo lectura `Resolve-DnsName` y `Test-NetConnection -Port 443` para esos hosts, sin
incluir credenciales ni datos de proxy. Estas evidencias son necesarias para diagnosticar
DNS, TCP y proxy antes de cambiar cualquier endpoint.

Ejecuta las siguientes comprobaciones:

1. Ejecuta `.\WiFi-VPN-Shield-v4.ps1` desde `D:\Proyectos\Github\WiFi-VPN-Shield` con
   Windows PowerShell 5.1 y repite con PowerShell 7.
2. Confirma que el log muestra `Script cargado` con la ruta de este archivo,
   `Refresco inicial de conexiones Wi-Fi iniciado` y, en el worker,
   `transporte=wrapper`, `tipoEntrada` y `transporteCodificado=True`. Debe mostrar las claves `SSID`,
   `ProfileName` y `AdapterName`, sin el antiguo `tipo=System.String; claves=[Length]`.
   Para `Scan`, un payload vacío `{}` es válido si se recibe como objeto; `JSON=2`
   por sí solo no indica fallo.
3. Con dos redes conocidas, comprueba la reconexión ante falla y el cambio preventivo
   cuando aparece una alternativa claramente mejor.
4. Prueba una red sin perfil: cancelar no crea perfil; autorizar guarda el perfil en
   Windows y permite conectarse sin mostrar o registrar la contraseña.
5. Abre OpenVPN Connect, conecta un perfil y comprueba RX/TX, duración, estado, IP local
   y servidor (o el aviso honesto “no detectado”).
6. Repite la medición de Internet y verifica que los cuerpos incompletos, HTML/JSON y
   respuestas `Forbidden` no se presentan como velocidad válida. Comprueba que Wi-Fi
   asociado sin respuesta HTTP se muestra como “sin Internet”, y que una respuesta
   HTTP real cambia el estado a confirmado.
7. Redimensiona la ventana y comprueba que el gráfico no emite `MethodException`, que
   Wi-Fi RX/TX, Internet y VPN RX/TX aparecen por separado y que los botones permanecen
   compactos. La primera muestra debe mostrar `--` hasta disponer de un delta válido.
8. Prueba la elevación automática abriendo la interfaz sin administrador con
   `powershell.exe -ExecutionPolicy Bypass -File .\WiFi-VPN-Shield-v4.ps1`; confirma la
   solicitud UAC y comprueba que se abre una sola instancia, que la directiva global no
   cambia y que no hay un bucle de elevación. Repite con `pwsh.exe` en PowerShell 7.

Para considerar resueltos estos fallos se requiere el recorrido completo `Scan → Auto →
Connect`, el inicio de los monitores y dos muestras consecutivas con RX/TX medidos. La
medición de Internet debe probar el fallback Cloudflare/OVH/Cachefly y mostrar un valor
real o el error concreto de cada fuente; no basta con que cambie el texto de la interfaz.

Las comprobaciones estáticas no sustituyen esta prueba. Si el worker recibe un payload
incompleto, revisa la línea `Payload recibido`: debe mostrar el tipo y las claves reales.
`Monitor` puede recuperar SSID y perfil desde la conexión actual como fallback, pero
`Connect` debe recibir el SSID explícitamente.

Si un comando de la reparación profunda devuelve `Acceso denegado`, el programa la informa
como **reparación parcial**, no como un éxito; repite esa operación desde una sesión
elevada si Windows lo solicita.
