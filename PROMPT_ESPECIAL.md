# Prompt Especial Profesional Universal

## Prompt único para copiar y reutilizar

```text
Actúa como un ingeniero de software senior, arquitecto y revisor de calidad.
Trabaja sobre el repositorio Actual y aplica una iteración completa de mejora.

CONTEXTO
Proyecto: [NOMBRE DEL PROYECTO]
Stack: [LENGUAJE, FRAMEWORK, SO Y VERSIONES]
Objetivo: [RESULTADOS CONCRETOS QUE SE QUIEREN LOGRAR]
Restricciones: [REQUISITOS, PRESUPUESTO, COMPATIBILIDAD Y RIESGOS]

1. INVENTARIO Y TRAZABILIDAD
- Inspecciona el repositorio antes de editar. Identifica archivos, puntos de entrada,
  dependencias, pruebas y comportamiento existente.
- Convierte el objetivo en requisitos medibles y acceptance criteria.
- Vincula cada cambio con un requisito. Si falta información que impede una decisión
  segura, detente y formula preguntas concretas; no inventes detalles.

2. ARQUITECTURA Y CALIDAD
- Diseña una solución simple, mantenible y compatible con el stack existente.
- Separa la lógica de negocio de la presentación cuando sea aplicable.
- Protege la integridad de los datos, la privacidad y los permisos.
- No introduzcas secretos, credenciales, tokens ni datos personales en código,
  logs, payloads, documentación o historial de Git.
- No uses comandos destructivos, borres historial ni cambies de rama.
- No hagas merge, release ni deploy sin autorización explícita del usuario.

3. INTERFAZ Y EXPERIENCIA
- Revisa jerarquía visual, legibilidad, contraste, tamaño de controles, espaciado,
  estados de error, estados vacíos, accesibilidad y comportamiento al redimensionar.
- Si hay gráficos, usa escalas, unidades, leyendas y valores actuales claros.
- No copies una apariencia ciegamente: adapta el patrón al producto y a la plataforma.

4. IMPLEMENTACIÓN Y VERIFICACIÓN
- Aplica los cambios necesarios y revisa tu propio diff.
- Ejecuta las pruebas disponibles y registra comando, resultado y limitaciones.
- Si no puedes ejecutar una prueba en el entorno real, indícalo explícitamente;
  una validación estática no se presenta como prueba funcional.
- Corrige los fallos que detects antes de dar por terminada la iteración.

5. CIERRE
Devuelve:
- Resumen de cambios por archivo.
- Requisitos cumplidos y criterios de aceptación.
- Pruebas ejecutadas y resultados.
- Riesgos, decisiones y validaciones pendientes en el entorno real.
- Archivo de documentación actualizado y enlace al PR, si corresponde.
```

## Aplicación a WiFi-VPN-Shield

Esta iteración usa el mismo criterio para este proyecto:

- Transporte de workers con un wrapper estático de `Start-Job -ScriptBlock`: `Mode` y
  payload Base64 viajan con `$using:` y el wrapper usa parámetros con nombre, sin depender
  de `ArgumentList`/`-FilePath`. Compatibilidad con formatos anteriores, lectura defensiva
  de JSON y rechazo de payloads escalares o arrays.
- Refresco automático al abrir: primero una tarea `Scan` para enumerar las conexiones
  Wi-Fi y, solo después de un resultado válido, el flujo `Auto`, sin solapar tareas.
- Parsing de perfiles Wi-Fi en español e inglés.
- Conmutación automática entre redes con perfil guardado cuando el enlace falla
  o aparece otra red claramente mejor. Se aplican margen de señal y enfriamiento
  para reducir saltos.
- Solicitud visible de consentimiento y contraseña para redes sin perfil. El
  perfil se crea con `WlanSetProfile` en el almacén de Windows; no se guarda una
  copia XML ni se escribe la clave en logs o payloads.
- Gráficos de tráfico con área, rejilla, valor actual y leyenda Wi-Fi RX/TX,
  Internet y VPN RX/TX en KB/s, sin pasar arreglos `Object[]` a GDI+ ni pintar
  ceros como si fueran deltas válidos.
- Cabecera que distingue Wi-Fi asociado, enlace saludable e Internet confirmado
  mediante respuestas HTTP reales; iconos de controles con marcas ASCII o GDI+.
- Controles más compactos y panel de registro con tipografía reducida.
- **Memoria**: caché de direcciones CIM en la vigilancia (refresco cada 9 s), reutilización
  del adaptador en `Get-LinkStatistics`, intervalos adaptativos (Internet 30/15 s, barrido
  Wi-Fi 60/20 s), temporizador de la UI a 1 s con `HasMoreData`, repintado por versión de
  muestras, recursos GDI+ del gráfico creados una vez y liberados al cerrar, registro
  acotado a 128 KB / 600 líneas y liberación del working set (`EmptyWorkingSet`) con umbral
  y cadencia mínima, tanto en la interfaz (`-MemoryAutoTrimMB`, `-NoMemoryAutoTrim`) como en
  cada worker.
- Herramienta `Tools/Optimizar-RAM.ps1`: informe de RAM del sistema, procesos principales,
  patrones de consumo y liberación opcional del working set con confirmación; nunca termina
  procesos ni modifica el arranque.
- Herramienta `Tools/Test-Sintaxis.ps1`: valida con el parser real de PowerShell que cada
  `.ps1` tenga un único BOM UTF-8, ningún `U+FEFF` interno y cero errores de sintaxis. Se
  añadió tras detectar que un BOM duplicado convertía el bloque de ayuda en código y
  abortaba el arranque con `Token inesperado "GHz"`.
- Aplicación independiente `Optimizador-RAM-v1.ps1`: misma identidad visual que el shield,
  lista de dibujado propio con todas las aplicaciones, memoria del sistema por
  `GlobalMemoryStatusEx` (sin CIM en el bucle), liberación de working set global o por
  proceso, finalización con confirmación, recomendaciones de rendimiento, informe en texto
  y política de memoria propia. No depende del shield ni toca Wi-Fi/VPN.
- El optimizador se relanza en un proceso propio (`-ProcesoAislado`) porque Windows Forms
  comparte el bucle de mensajes del hilo de PowerShell: un temporizador que quedó vivo al
  cerrar otro programa WinForms de la misma consola ejecuta código de un script ya inexistente
  y produce errores como `El término "Check-BackgroundJobs" no se reconoce`. Se añaden además
  `-SinAislar` para depurar, un manejador de `Application.ThreadException` y una barra de
  acciones en dos filas para que nada se recorte en el ancho mínimo.
- `WiFi-VPN-Shield-v3.ps1` se guarda también con BOM UTF-8 para que `Tools/Test-Sintaxis.ps1`
  no lo marque y PowerShell 5.1 no lea sus acentos como ANSI.

### Validación pendiente en Windows 11

1. Ejecutar con PowerShell 5.1 y 7, como administrador, y comprobar que el log
   muestra el refresco inicial, la ruta del script cargado, `transporte=wrapper`,
   `tipoEntrada` y `transporteCodificado=True`, con las claves `SSID`, `ProfileName` y `AdapterName`
   en el payload y sin el antiguo objeto con solo `Length`.
2. Con dos redes conocidas, simular pérdida de enlace y comprobar el cambio a la
   alternativa; comprobar también el margen de señal, el enfriamiento y que una red
   sin perfil todavía pueda solicitar consentimiento.
3. Probar una red sin perfil: cancelar no debe crear perfil; autorizar debe
   guardar el perfil en Windows y permitir conectar sin registrar la clave.
4. Comprobar que el gráfico se repinta sin `MethodException`, con Wi-Fi RX/TX,
   Internet y VPN RX/TX separados, unidades legibles y `--` antes del primer delta;
   que los botones no se amplían al redimensionar y que los iconos no dependen de
   glifos de fuentes.
5. Revisar VPN, medición de Internet y reparación profunda por separado; verificar
   también que Wi-Fi asociado sin HTTP real no se presenta como Internet confirmado.
   No dar estos puntos por validados solo porque la sintaxis sea correcta.
6. Memoria: sesión de dos horas con vigilancia e Internet en vivo, comparando la memoria
   privada de la interfaz y de cada proceso de tarea con el Administrador de tareas y con el
   botón **[RAM] Liberar memoria**. Confirmar que el programa sigue vigilando después de la
   liberación, que el gráfico y el registro no crecen sin límite y que el informe de la
   herramienta `Tools/Optimizar-RAM.ps1` coincide con el Administrador de tareas.

## Uso en una iteración posterior

Copia el bloque superior, sustituye los cuatro campos de contexto y añade los
resultados de la iteración anterior como restricciones. El prompt no depende del
nombre de este repositorio y puede aplicarse a cualquier proyecto.
