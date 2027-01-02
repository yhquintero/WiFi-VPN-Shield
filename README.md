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

### Comprobación de sintaxis y codificación

Los `.ps1` del repositorio se guardan en **UTF-8 con un único BOM**. Un BOM duplicado no
rompe la codificación de los acentos, pero sí el arranque: PowerShell consume el primer BOM
y el segundo queda como `U+FEFF` justo antes de `<#`, con lo que el bloque de ayuda se
interpreta como código y el error aparece en mitad de la descripción (por ejemplo
`Token inesperado "GHz"`). Ese fue exactamente el fallo de la iteración anterior.

`Tools/Test-Sintaxis.ps1` comprueba cada archivo con el parser real de PowerShell y con
reglas de codificación, sin ejecutar nada:

```powershell
.\Tools\Test-Sintaxis.ps1
.\Tools\Test-Sintaxis.ps1 -Ruta .\WiFi-VPN-Shield-v4.ps1
```

Verifica cuatro cosas por archivo: un solo BOM UTF-8 al inicio, ausencia de `U+FEFF` sueltos,
decodificación UTF-8 estricta y cero errores de `Parser::ParseFile`. Devuelve código de
salida `1` si algo falla.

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

### Uso de memoria (RAM)

La interfaz y cada tarea `Start-Job` son procesos PowerShell independientes. Una sesión
con vigilancia y monitor de Internet activos ocupa, como mínimo, tres procesos: la suma
puede superar los 300 MB y crece si el código repite consultas o conserva estado. Esta
iteración reduce ese consumo sin quitar funciones.

**Consultas de red**

- La vigilancia lee la asociación Wi-Fi con `netsh` en cada vuelta, pero las direcciones
  (`Get-NetAdapter`, `Get-NetIPConfiguration`, `Get-NetIPAddress`, `Get-NetRoute`) se
  cachean y se refrescan cada 9 segundos. Antes se repetían hasta cinco llamadas CIM cada
  3 segundos, unas 6.000 por hora.
- `Get-LinkStatistics` reutiliza el objeto de adaptador ya leído en lugar de resolverlo de
  nuevo; `Resolve-WiFiAddressInfo` concentra las consultas de direcciones en un solo lugar.
- La comprobación de Internet pasa a cada 30 segundos cuando el acceso está confirmado y
  se mantiene en 15 segundos cuando falla, para recuperar el estado rápido.
- El barrido de redes alternativas (`netsh wlan show networks` + `show profiles`) se hace
  cada 60 segundos con el enlace sano y cada 20 segundos cuando el enlace falla.

**Interfaz**

- El temporizador principal pasa de 500 ms a 1 segundo y solo llama a `Receive-Job`
  cuando la tarea informa `HasMoreData`; ya no se vacía una tarea vacía dos veces por
  segundo.
- El gráfico repinta únicamente cuando entra una muestra nueva (cada ~3 s) y reutiliza
  fuentes, lápices y rellenos GDI+ creados una sola vez; antes se creaban y destruían dos
  veces por segundo. Los pinceles se liberan al cerrar la ventana.
- El registro visible se limita a 128 KB y conserva las últimas 600 líneas; el historial
  para guardar el log sigue en 2.000 líneas.
- El estado de los controles se recalcula solo cuando cambia la firma de tareas activas.

**Liberación de memoria y medición**

- El pie de la ventana muestra `RAM: <working set> MB (privada <x> MB) | tareas: n`, y el
  botón **[RAM] Liberar memoria** abre un informe con la memoria del proceso, el montículo
  administrado, los procesos de cada tarea y el resultado de la liberación.
- `Invoke-WorkingSetTrim` ejecuta el recolector y `EmptyWorkingSet` (psapi) sobre el propio
  proceso. Nunca toca otros programas ni cierra nada: solo devuelve páginas inactivas y el
  proceso las vuelve a paginar cuando las necesita.
- La liberación automática se comprueba cada 20 segundos, actúa solo si la memoria privada
  supera el umbral (**350 MB** por defecto) y como máximo una vez cada 10 minutos para no
  provocar fallos de página continuos. Los workers aplican la misma política en su propio
  bucle (200 MB en la vigilancia, 150 MB en el monitor de Internet).
- Parámetros: `-MemoryAutoTrimMB <int>` cambia el umbral (`0` la desactiva) y
  `-NoMemoryAutoTrim` la desactiva por completo. Ambos se conservan al relanzar con UAC.

```powershell
.\WiFi-VPN-Shield-v4.ps1                      # umbral de 350 MB
.\WiFi-VPN-Shield-v4.ps1 -MemoryAutoTrimMB 500
.\WiFi-VPN-Shield-v4.ps1 -NoMemoryAutoTrim
```

**Herramienta de diagnóstico del sistema**

`Tools/Optimizar-RAM.ps1` informa del estado real de la RAM (total, en uso, disponible y
compromiso), lista los procesos que más consumen, detecta patrones habituales (navegadores
con muchas pestañas, fondos animados, indexadores, clientes Electron, procesos PowerShell
de tareas) y, solo con `-Aplicar`, libera el working set de los procesos de usuario por
encima de `-UmbralMB` tras pedir confirmación. No termina procesos, no toca servicios ni
modifica el arranque.

```powershell
.\Tools\Optimizar-RAM.ps1
.\Tools\Optimizar-RAM.ps1 -IncluirInicio -ExportarCsv "$env:TEMP\ram.csv"
.\Tools\Optimizar-RAM.ps1 -Aplicar -UmbralMB 400
```

**Qué no hace esta iteración**

- No reduce el número de tareas simultáneas: `Scan → Auto → Connect` y los monitores siguen
  siendo procesos aparte por diseño. Detener la vigilancia o el monitor de Internet desde la
  interfaz es la forma directa de recuperar esos 80–150 MB por tarea.
- No mueve el trabajo pesado a un hilo del proceso de la interfaz ni cambia el transporte de
  workers.
- La memoria de un proceso PowerShell depende del recolector: el working set puede volver a
  subir tras una liberación y estabilizarse después. La cifra válida es la de una sesión
  larga (varias horas) comparada con la versión anterior en el mismo equipo.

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

## Optimizador de RAM (aplicación independiente)

[`Optimizador-RAM-v1.ps1`](Optimizador-RAM-v1.ps1) es un programa **aparte** del shield:
no importa ni depende de `Wi-Fi-VPN-Shield-v4.ps1`, no toca Wi-Fi ni VPN y se puede copiar a
cualquier carpeta. Usa la misma identidad visual (paleta, cabecera con acento cian, tarjetas,
botones compactos, lista oscura y registro de eventos), así que se siente parte del mismo
producto sin compartir código.

```powershell
cd 'D:\Proyectos\Github\WiFi-VPN-Shield'
.\Optimizador-RAM-v1.ps1
.\Optimizador-RAM-v1.ps1 -UmbralMB 200 -IntervaloActualizacionSegundos 5
.\Optimizador-RAM-v1.ps1 -OcultarSistema
```

### Por qué se abre en un proceso propio

Windows Forms comparte el bucle de mensajes del hilo de la sesión de PowerShell. Si antes se
abrió y cerró otro programa WinForms en la misma consola (por ejemplo `WiFi-VPN-Shield-v4.ps1`
interrumpido con Ctrl+C o cerrado de forma anormal), su temporizador puede seguir registrado y
disparar código de un script que ya no existe. El síntoma es una excepción dentro de esta
aplicación que habla de funciones ajenas:

```
El término "Check-BackgroundJobs" no se reconoce como nombre de un cmdlet...
```

Ese error no proviene del optimizador: lo hereda del otro programa. Para eliminarlo de raíz,
`Optimizador-RAM-v1.ps1` se **relanza en un proceso propio** con la consola oculta y devuelve el
control al terminal; así la interfaz arranca siempre con un estado limpio. Si el proceso hijo no
sobrevive al arranque (política de ejecución, ruta con permisos, etc.), el lanzador continúa en
la consola en lugar de dejar al usuario sin ventana. Con `-SinAislar` se ejecuta en el proceso
actual, útil solo para depurar.

Además se registra un manejador de `Application.ThreadException`: cualquier excepción no
controlada del bucle de mensajes se anota en el registro de la ventana y la aplicación sigue
funcionando en lugar de mostrar el diálogo de bloqueo de .NET.

### Qué muestra

- **Todas las aplicaciones y procesos** con memoria de trabajo, memoria privada, CPU
  aproximada por intervalo, si responden y si son procesos del sistema (marcados `[S]`).
  La lista es de dibujado propio: nombre, datos y barra proporcional al mayor consumidor,
  con color verde/ámbar/rojo según el tamaño.
- **Memoria del sistema** en tiempo real: total, en uso, disponible y compromiso, leídos con
  `GlobalMemoryStatusEx` (sin consultas CIM en el bucle). La cabecera muestra el porcentaje y
  una barra de estado.
- **Mayor consumo** (cinco procesos principales) y **recomendaciones** recalculadas cada
  15 segundos: navegadores con muchas pestañas, fondos animados, indexadores, clientes
  Electron, consolas PowerShell y aplicaciones que no responden.

### Qué permite hacer

| Acción | Efecto |
| --- | --- |
| **Liberar RAM** | Libera el working set de las aplicaciones de usuario por encima del umbral, con confirmación previa y resumen de cuánto se devolvió. |
| **Liberar seleccionada** | Ajusta solo el proceso elegido y registra el antes/después. |
| **Finalizar app** | Cierra la aplicación seleccionada con confirmación explícita; los procesos del sistema, el antivirus y el shell están bloqueados. |
| **Recomendaciones** | Explica el consumo detectado y ofrece abrir *Configuración > Aplicaciones > Inicio*. |
| **Guardar informe** | Exporta memoria, procesos y recomendaciones a un `.txt` en UTF-8. |
| **Refrescar / Ordenar** | Ordena por memoria, CPU, nombre o PID; la actualización automática (3 s por defecto) se puede pausar. |

La barra de acciones usa dos filas fijas (acciones y opciones) para que ningún botón se recorte
cuando la ventana está en su ancho mínimo.

Además, el programa libera **su propia** memoria cuando supera 250 MB y aplica la misma
política de registro acotado (128 KB) que el shield.

### Límites, dichos claramente

- Liberar memoria **no reduce el consumo de fondo**: devuelve páginas inactivas y los procesos
  las vuelven a paginar cuando las necesitan. El consumo real solo baja cerrando aplicaciones
  o reiniciando.
- Sin elevación, algunos procesos de otros usuarios no se pueden ajustar; el registro lo
  avisa al iniciar.
- No desactiva el archivo de paginación, no cambia servicios ni el arranque: solo permite
  abrir esa página de Configuración para que el usuario decida.
- La herramienta de consola `Tools/Optimizar-RAM.ps1` sigue existiendo para diagnóstico
  rápido sin interfaz.

### Validación pendiente en Windows 11

1. Abrir `Optimizador-RAM-v1.ps1` con PowerShell 5.1 y con PowerShell 7 (sin y con
   administrador); comprobar que aparece una sola ventana (el proceso aislado), que la
   consola queda libre y que la lista, las barras y el porcentaje de cabecera se actualizan
   sin parpadeos ni excepciones.
2. Repetir la prueba después de abrir y cerrar `WiFi-VPN-Shield-v4.ps1` en la misma consola
   (incluso interrumpiéndolo con Ctrl+C): no debe aparecer ningún error de
   `Check-BackgroundJobs` ni de funciones de otro script.
3. Comparar la memoria de trabajo que muestra la lista con la del Administrador de tareas
   para tres aplicaciones conocidas (Edge, Explorador, WhatsApp).
4. Pulsar **Liberar RAM** y verificar que el resumen coincide con la diferencia de memoria
   disponible antes y después, y que ninguna aplicación se cierra.
5. Finalizar una aplicación de prueba y confirmar que el proceso desaparece y que los
   procesos protegidos no se pueden cerrar.
6. Dejar la ventana abierta 10 minutos y comprobar que la memoria del propio optimizador
   (`RAM app:` en el pie) se mantiene estable.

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

0. Ejecuta `.\Tools\Test-Sintaxis.ps1` y confirma que todos los scripts dan `[OK]`. Si
   aparece `BOM UTF-8 duplicado`, vuelve a guardar el archivo en UTF-8 con un solo BOM antes
   de probarlo.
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
9. Memoria: durante una sesión de al menos dos horas con vigilancia y monitor de Internet
   activos, anota en el Administrador de tareas (pestaña Detalles, columna Memoria privada)
   el consumo de la interfaz y de cada proceso `pwsh`/`powershell`. Abre **[RAM] Liberar
   memoria** y comprueba que el informe muestra el antes/después y que el programa sigue
   vigilando tras la liberación. La cifra inicial de referencia en este equipo fue 1,31 GB
   para la interfaz y 1,14 GB en un worker; ambas deben quedar muy por debajo al repetir la
   prueba con la misma carga y sin reiniciar Windows.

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
