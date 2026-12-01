# Cala · Notas del prototipo v9

La [v8 revisada](archive/v8-index.html) quedó archivada íntegra antes de la iteración. La v9 usa las recomendaciones provisionales del brief y el respaldo de [INVENTORY-v8.md §13](INVENTORY-v8.md#13-filas-v9).

## Decisiones provisionales

- Hero con Peek. La vista previa abre en torno a 1,5 s y el puntero permanece sobre Safari hasta la primera intervención del visitante. En el tour, al recorrer las miniaturas cambia temporalmente la ventana del ejemplo que queda al frente · pendiente de decisión del owner.
- **Bloqueo de publicación.** Revisar derechos y marcas de Apple y de los iconos de Chrome y Slack antes de publicar. La maqueta usa provisionalmente PNG de 64 px extraídos con `sips` de los bundles locales de Finder, Safari, Correo, Notas, Terminal, Vista Previa, Google Chrome y Slack. Se conservan esos dos iconos de terceros porque aparecen en las muestras nativas de Sistema (`SystemFixtures.swift:45,66–67,122–127`). Xcode no está instalado y conserva un martillo de respaldo. Si el permiso no se confirma, retirar los PNG del paquete público y usar pictogramas propios de igual medida para apps ficticias · pendiente de decisión del owner.
- Lecturas en las caras y los paneles, con el rótulo «Lecturas de ejemplo» fuera de la réplica · pendiente de decisión del owner.
- Nombre «Widgets» en navegación y sección. El ajuste de Cala se llama «Configuración → Bandeja» · pendiente de decisión del owner.
- Correo, Tareas y Proyectos tienen entrada propia. Tareas queda condicionada al paquete de Cala y a la cuenta de Google · pendiente de decisión del owner.
- Sistema sigue el modo del sitio con material neutro y azul por defecto de macOS. El compositor web aproxima el material de macOS · pendiente de decisión del owner.
- El tour termina con clic derecho en la barra y Tema → Atardecer · pendiente de decisión del owner.
- Sistema abre directamente con datos de ejemplo · pendiente de decisión del owner.
- Zonas muestra encaje y cambio de distribución durante el arrastre. El editor se reserva para una revisión con captura · pendiente de decisión del owner.
- Barra alineada a la izquierda, la opción predeterminada · pendiente de decisión del owner.

## Referencias y límites de fidelidad

- Se consultaron `spec-bar.md.out` (SB), `spec-tray.md.out` (ST) y los renders 2× de `.claude/worktrees/render-refs/refs-out/`. Los PNG se generan con vistas de producción, datos sintéticos y un fondo neutro. La bienvenida conserva su texto. La captura permanece pendiente fuera de la página.
- Los renders y la web comparten medidas, rellenos, orden y composición. Los renders muestran dos miniaturas y una ventana minimizada, mientras el hero usa tres para enseñar Peek. Más muestra los nueve elementos de la configuración del render, incluidos Disco, Docker y Tareas. Las palabras propias de Cala siguen el código. Por ejemplo, Disco usa «Xcode and simulators» / «Xcode y simuladores», aunque el render de prueba dice «Developer tools».
- Sistema y sus gráficos, Más, el selector y el explorador contienen datos ficticios. Los símbolos, tipos de letra, menús de AppKit, puntero, reloj y material de Sistema quedan sujetos a la diferencia de rasterización y compositor de macOS. El teclado usa nombres de fuente del sistema. Formatos y datos de cuentas, procesos, archivos y eventos son ejemplos, con evidencia en §13.
- A 375 px se muestran dos iconos de apps cuando tres celdas con Inicio, Más, Wi-Fi, Batería, reloj y franja excederían el ancho. La geometría interna de 48 px se conserva. Los paneles con contenido más alto que el display tienen desplazamiento vertical. Las capturas incluyen el final del contenido cuando corresponde.
- El lector de Correo y la subpágina de reinicio de Sistema son extensiones opcionales del brief. Se mantiene el buzón y Detalles de Sistema. Las acciones externas muestran su destino mediante aviso accesible. La demo no abre aplicaciones, concede permisos, usa cuentas ni realiza operaciones del sistema.

## Revisión de v8 y verificaciones pendientes

- Sigue vigente la auditoría de [INVENTORY-v8.md §§7–8](INVENTORY-v8.md#7-contradicciones-de-docs-frente-a-código). Quedan pendientes las correcciones de documentación sobre el Dock, el borde de pantalla, avisos, conectores y permisos. La v9 conserva el texto revisado del bloque público sobre primer arranque, Tasks, informes y credenciales.
- La firma y notarización del activo de v1.5.0, un primer inicio real en macOS limpios, el destino del informe del paquete y el acceso público de Google Tasks no se han verificado. La comprobación de fidelidad del navegador cubre Chromium. Quedan también la URL de producción, los derivados de marca y la revisión con VoiceOver y dispositivos reales.
- Se conservan las resoluciones del ciclo v8 para Opción+Tab y Mayús+/ durante la búsqueda, mover y devolver una cara a Más, y el foco del deslizador de Brillo. Se prueban sobre los componentes v9.

## Verificación del prototipo

Ejecutar desde la raíz del repositorio con Node y Playwright. Comando usado en esta máquina:

```sh
CALA_PLAYWRIGHT_MODULE=/Users/sergio/.npm/_npx/9833c18b2d85bc59/node_modules/playwright CALA_CHROMIUM_ARGS='["--single-process","--no-zygote"]' node website/design/verify-tokens.cjs
```

La exportación v9 actualiza el contrato de CSS y JSON para los 48 px, los nueve temas y los paneles nativos. El verificador compara los valores declarados, los tipos, las animaciones y el efecto de aplicar la exportación. Comprueba tamaño, material, radio y apariencia calculados. Si falta Chromium para el módulo indicado, instalarlo con el CLI del mismo paquete antes de repetir:

```sh
node /Users/sergio/.npm/_npx/9833c18b2d85bc59/node_modules/playwright/cli.js install chromium --only-shell
```

La prueba de navegador sirve `website/design` con `python3 -m http.server 49433 --bind 127.0.0.1 --directory website/design`. Los comandos de navegador usan las variables del verificador de tokens. La ruta del scratchpad en esta revisión es `/private/tmp/claude-501/-Users-sergio--claude-spares-spare-BH0A7t/fa4cc666-cb4c-4cec-a109-2243553c2d66/scratchpad`.

```sh
export CALA_PLAYWRIGHT_MODULE=/Users/sergio/.npm/_npx/9833c18b2d85bc59/node_modules/playwright
export CALA_CHROMIUM_ARGS='["--single-process","--no-zygote"]'
cala_v9_scratch='/private/tmp/claude-501/-Users-sergio--claude-spares-spare-BH0A7t/fa4cc666-cb4c-4cec-a109-2243553c2d66/scratchpad'
python3 "$cala_v9_scratch/v9-tools/verify-i18n.py"
node "$cala_v9_scratch/v9-tools/verify-browser.cjs" http://127.0.0.1:49433/ "$cala_v9_scratch/v9-shots"
node "$cala_v9_scratch/v9-tools/verify-review.cjs" http://127.0.0.1:49433/
node "$cala_v9_scratch/v9-tools/verify-reaudit.cjs" http://127.0.0.1:49433/ "$cala_v9_scratch/v9-shots"
node "$cala_v9_scratch/v9-tools/verify-polish.cjs" http://127.0.0.1:49433/ "$cala_v9_scratch/v9-shots"
python3 "$cala_v9_scratch/v9-tools/verify-mutations.py"
python3 "$cala_v9_scratch/v9-tools/make-comparisons.py" "$cala_v9_scratch"
```


Resultado de la segunda revisión. El verificador pasa con 420 declaraciones, nueve condiciones media, 27 entradas de comportamiento, 30 referencias Swift y 144 escenarios calculados. Cero discrepancias. Las mutaciones de Peek 50 a 950 ms, cuota crítica 10 a 99 y del uso real de la cadencia de Unirse de 15 s a 300 ms fallan con diagnósticos separados. La prueba de cadencia controla el reloj y comprueba presencia de Unirse a 0, 6000, 14 999 y 15 000 ms. También se comprueba la omisión simultánea de una ficha de CSS y JSON. La prueba restaura los bytes y vuelve a ejecutar el verificador.

EN y ES tienen 509 claves, con cero ausentes y cero huérfanas. Se revisan las ocho combinaciones de Chromium y se prueban los bloqueantes con el panel de Agenda abierto y arrastre con teclado y ratón en Zonas. Las 110 capturas a 2× quedan en `v9-shots/` y las 40 hojas `v9-reviewed-*.png` en `cmp/`. Cada hoja muestra el render nativo y las dos anchuras de la maqueta. El recorte de Peek y del selector quita dos píxeles superiores a 2× que Chromium toma del fondo en la captura de un elemento.

## Resolución de los tres informes

### Auditoría de código y respaldo

| ID | Estado | Resolución |
| --- | --- | --- |
| B1 | Corregido | Contrato independiente para media queries, CSS de disposición y capas, valores en ejecución, usos del script y citas Swift. Sonda de 144 estados, incluidos 375 y 390. Pruebas negativas de Peek, cuota y omisión conjunta de CSS/JSON. |
| B2 | Corregido | Memoria en bytes, cocientes por métrica, decimales por idioma, total en Detalles y expansión booleana. |
| B3 | Corregido | Reinicio del ancla al cambiar diseño, destinos y miembros recalculados y selección suspendida bajo la tira. |
| B4 | Corregido | Permiso ilustrativo de Finder conectado a Papelera. Estado, acción deshabilitada y confirmación con Cancelar por defecto. |
| B5 | Corregido | 17 configurables, reloj y Unirse contextual. La agenda muestra enlace y estado según el evento. La pestaña Unirse enfoca la cara, sin abrir una réplica ficticia. |
| B6 | Corregido | Configuración → Integraciones → GitHub, Vercel o Sentry. Respaldo de V8-120 y fallbacks revisados. |
| S1 | Corregido | Muestra Sistema fija, marca circular y espacio antes de %. |
| S2 | Corregido | Tipo de puntero determina el toque. Peek usa todas las ventanas hasta seis y calcula el ancho. Minimizar considera las ventanas visibles. |
| S3 | Corregido | Selección estable durante M, salida al cerrar la última ventana, procesos separados y escritorio con restauración de ventanas minimizadas. |
| S4 | Corregido | Más se oculta al quedar vacío, la bandeja admite reordenar y las apps se anclan o desanclan desde menú. |
| S5 | Corregido | Intención del borde, tiempo efectivo de uso, asentado y retirada de elevación. Notes pasa por delante de Finder en la guía. |
| S6 | Corregido | Capas antigua y nueva durante el cambio. La guía muestra Finder mientras espera sobre la tira. Tacto y movimiento reducido conservan controles equivalentes. |
| S7 | Corregido | Redes por catálogo y estado, red protegida dirige a Ajustes, glifos de potencia y delta de rueda. |
| S8 | Corregido | Puerto con URL abre, puerto de base de datos copia. Memoria de procesos visibles, confirmación integrada y medición diferenciada. |
| S9 | Corregido | Apagado del motor, acciones de contenedor y etiquetas de uso de volúmenes por estado. Menú incluye Reiniciar. |
| S10 | Corregido | Diferencias y CI por tipo de PR. Selección múltiple por avatar y cuerpo de mensaje separado en la muestra de Correo. |
| S11 | Corregido | Menú de listas, ⌘N, Escape, fecha y detalles de edición. |
| S12 | Corregido | Iniciales de semana y posición de fechas derivadas del mismo locale del calendario. |
| S13 | Corregido | Citas de edad, cierre accesible web, nombre fijo de carpeta y origen de duración de cuota. |
| S14 | Corregido | × y clic central cierran la ventana y ocultan el panel. |
| S15 | Corregido | Fechas de muestra persistentes, actualizaciones temporizadas y subtítulo de Unirse visible en móvil. |
| S16 | Corregido | Hover al llegar y los mismos temporizadores de Peek que con puntero real. |
| N1 | Corregido | Mensajes nuevos, solicitudes de revisión, consumo de CPU y avisos de permisos sin prefijo. |
| V9-04 adicional | Corregido | Marcas en ocultación automática, tema y transparencia. Incluye Reportar un problema… |

### Fidelidad

| Vista | Estado | Resolución |
| --- | --- | --- |
| Barra y temas | Corregido | Extremos cuadrados, seis iconos de app en escritorio, insignia de Correo, orden de bandeja, reloj secundario y contraste de Océano, Atardecer y Lavanda revisado con comparativas. |
| Peek | Corregido | Safari real en encabezados, vistas de mayor escala y X semibold. Abre inmediatamente después del plazo nativo, sin fundido. |
| Más | Corregido | Disco, Docker y Tareas con lecturas y símbolos de 17 px. |
| Sistema CPU | Corregido | Traza con variación, separadores, chevrón derecho y pie compacto. |
| Sistema memoria | Corregido con respaldo | Valores y barras en bytes. Chrome, Xcode, Slack, Vista Previa y Notas. Xcode usa el martillo por falta del bundle. |
| Sistema energía | Corregido | Valores con un decimal. |
| Sistema detalles | Corregido | Símbolos específicos, onda y memoria usada de total. |
| Calendario | Corregido | Iniciales, tiempo ligero, Siguiente, fila siguiente y grupo Mañana. Inicio y fin compactos. Los controles del pie siguen dentro de la vista desplazable. |
| Cuotas | Corregido | Día de semana antes del número y reinicio a partir de una fecha fija. |
| Disco | Corregido salvo etiqueta rechazada | Dibujos de filas y pie ajustados. Se mantiene «Xcode and simulators» porque es la cadena literal de `Disk.swift:70`. «Developer tools» pertenece a los datos del render. |
| Selector | Corregido | Iconos de app y contenido de miniatura a mayor tamaño, contenedor limpio. |
| Zonas y tira | Corregido | Mosaico con bloques rellenos, tira opaca, truncado, permanencia y anillo. |
| Correo | Corregido | Hora sin leer con acento, resumen de una línea, flecha diagonal y engranaje. |
| Docker | Corregido | Menú por contenedor y footer según motor. |
| Proyectos | Corregido | Chevrón derecho. |
| Servidores locales | Corregido | Grupo redondeado, rayo, triángulo y stop.circle. |
| Wi-Fi y símbolos de ajustes | Corregido | Engranaje simple donde corresponde, dos engranajes solo en categorías de sistema. |
| Primera pantalla | Corregido | Titular con «Mac.» unido a su frase, barra dentro de 900 px, contenido diferenciado y Peek inicial con temporizadores nativos. |

### Recorrido de navegador

| Hallazgo | Estado | Resolución |
| --- | --- | --- |
| 1. Widgets a 375 | Corregido | La selección devuelve el panel a la vista sin depender de la animación de scroll. |
| 2. Captura de bienvenida | Corregido | Retirado el placeholder público y conservados los pasos. Captura real pendiente. |
| 3. Muestra Sistema | Corregido | Gradiente neutro fijado para los nueve temas. |
| 4. Archivos en Zonas | Corregido | Finder compacto oculta su barra lateral para dejar espacio a los nombres. |
| 5. Pie de Docker | Rechazado | La altura acotada y el desplazamiento interno forman parte de la vista nativa. El pie permanece accesible con scroll y tiene captura de fin si queda fuera del primer plano. |
| 6. Texto compacto | Corregido | La ayuda de Switcher puede ocupar dos líneas a 375 y Finder deja espacio al contenido. En un display de demostración estrecho el selector permite miniaturas inferiores a 120 px para mantener todas las tarjetas visibles. Los títulos conservan truncado nativo cuando se agota el ancho. |
| 7. Idioma residual | Corregido | Limpiadas vistas ocultas y anuncio anterior al cambiar idioma. |
| 8. Bandeja inicial | Corregido | Más aparece de entrada y la escena conserva esa vista hasta que se interactúa con ella. |


## Segunda revisión de v9

| Informe e ID | Estado | Resolución |
| --- | --- | --- |
| Reauditoría B1 | Corregido | Sonda de la cara Unirse que falla si se cambia la programación efectiva aunque el valor exportado siga en 15 s. Se conserva el contrato de constantes, media, CSS y Swift. |
| Reauditoría B2 | Corregido | Formato de Memoria coherente en EN y ES. Detalles muestra usado de total en memoria principal y swap. Los 461 MB de 1,0 GB de swap proceden del render de Detalles. |
| Reauditoría B3 | Corregido | Unión de celdas contenidas conectadas por lados. Diagonal de la cuadrícula 4/4 y tercios 3/3. La marca y el encaje usan el mismo rectángulo. Se despejan las marcas al soltar ⌘ y el ancla al cambiar el diseño. |
| Reauditoría B5 | Corregido | Al avanzar la Agenda, la fila vencida desaparece con Unirse. El primer evento futuro recibe Siguiente. Antes, durante y al terminar se prueban con el mismo panel abierto. |
| Reauditoría S5 | Corregido | La guía compacta coloca temporalmente Finder y Notas en el paso 5 y devuelve el orden anterior al salir del paso. Una pulsación desarma el borde hasta que salga el puntero. El arrastre de archivos del Finder pertenece a Cala, fuera de las acciones web. |
| Reauditoría S8 | Corregido | Abrir, mostrar por nombre en Finder y abrir la carpeta Descargas anuncian destinos distintos en EN y ES. |
| Reauditoría S9 | Corregido | Reiniciar para el activo, Eliminar para el detenido, con confirmación inline y actualización de la lista simulada. |
| Reauditoría S11 | Corregido | Fecha inicial persistida, borrado explícito y recuento desde tareas abiertas para hoy o vencidas. |
| Reauditoría S12 | Corregido | El navegador determina semana y formatos de Agenda, con el idioma del sitio aplicado a los controles. Se comprueban lunes en-GB y domingo en-US en la página inglesa. |
| Reauditoría S15 | Corregido | Duración sin unidades en cero, estado de solicitud separado de recepción de cuota y Agenda cada 60 s con reloj cada segundo. |
| Reauditoría V9-04 y Unirse | Corregido | Citas vigentes `BarModule.swift:885–907` y `790–796`. |
| Reauditoría insignia de Correo | Corregido | Leer el mismo mensaje dos veces es idempotente y el valor de muestra del Dock se conserva tras volver a pintar la barra. Respaldo V9-11. |
| Reauditoría iconos | Conservados por evidencia | Google Chrome y Slack figuran en `SystemFixtures.swift`. Derechos de Apple, Google Chrome y Slack pendientes y bloqueantes para publicación. |
| Fidelidad P1 Energía | Corregido | Medidor entero, total de memoria 16 GB y filas de apps ordenadas por impacto, con una décima. La fila residual Sistema y otros queda tras las apps. |
| Fidelidad P2 Zonas | Corregido | Marco, relleno y contorno por apariencia según `ZoneThumbnailRenderer.swift`. Separaciones estrechas y relleno de hover de 14 % en el mosaico. |
| Fidelidad P2 bandeja | Corregido | Mayor superficie pintada y peso de glifos de barra. El tamaño de Más se mantiene. |
| Fidelidad P2 primera pantalla | Corregido | Titular a −0,03 em, ayuda junto a la barra y puntero sobre Safari con Peek abierto hasta la interacción. |
| Fidelidad P3 regla superior | Corregido en capturas | Los dos píxeles claros pertenecían a ventanas del fondo. Se corrige el recorte de Peek y el selector y se conserva el borde del panel. |
| Fidelidad P3 Proyectos | Corregido | Chevrones secundarios y autor en las solicitudes para revisar, de acuerdo con `ProjectsViews.swift:412–431`. |
| Fidelidad P3 Servidores | Corregido | Glifo de red junto al nombre del servidor accesible en red. |
| Fidelidad P3 Gmail | Corregido | Icono ↗. La rotación de la flecha del botón Detalles se aplica solo en Sistema. |
| Fidelidad P3 Vista Previa | Corregido | La app en ejecución sin ventanas de la escena inicial muestra un punto de 4 × 4. |


## Pulido final de v9

| Informe e ID | Estado | Resolución |
| --- | --- | --- |
| Reauditoría S5 · Borde | Corregido | Pulsar el botón izquierdo, derecho o central cancela la espera. Entrar con un botón pulsado también desarma el borde hasta que el puntero sale. `EdgeIntent.swift:91–104`. |
| Reauditoría S9 · Volúmenes Docker | Corregido | Los nombres de usuarios de un volumen salen de los montajes de los contenedores que quedan. Cancelar conserva «En uso por db». Confirmar cambia a «Sin uso». `DockerCore.swift:411–414`, `DockerViews.swift:597–603`. |
| Reauditoría S15 · Reinicio de cuota | Corregido | El vencimiento se comprueba antes de truncar segundos. Con 500 ms o 1 ms pendientes se ve «0 s». «Reiniciándose…» aparece al vencer. `UsageWindow.swift:72,94–102`, `Flyout.swift:731–738`. |
| Visual · Peek | Corregido | La apertura inicial arranca en torno a 1,5 s. El puntero permanece sobre Safari hasta una acción del visitante. Se conservan el recorrido de miniaturas del tour y movimiento reducido. |
| Visual · Bandeja | Corregido | El trazo de los SVG de la barra pasa de 2,35 a 2,12. Las lecturas de Atardecer y Lavanda son blanco opaco. |
| Visual · Servidores locales | Corregido | La fila de PostgreSQL usa el cilindro dividido de la referencia. `ServersCore.swift:45–46,125`. |
| Visual · Proyectos | Corregido | El selector incorpora un marco, relleno interior de 3 px y un segmento activo elevado de 25 px con borde propio. `ProjectsViews.swift:121–125,204–227`. |
