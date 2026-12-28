# Cala · Sistema visual del prototipo v12

**Estado de aprobación:** v12 aprobada por el owner el 2026-12-01.

[HANDOFF.md](HANDOFF.md) es el punto de partida para implementar la web. [index.html](index.html) y su [copia archivada](archive/v12-approved-index.html) fijan la apariencia y las interacciones aprobadas. Este documento conserva el sistema visual y su evolución: los cambios de v12 prevalecen sobre las medidas, los componentes y los recorridos de rondas anteriores.

## Cambios de v12

- **§1 Pantalla representada.** Todos los escenarios dibujan una pantalla de 1512 × 982 a escala s = clamp(0,42, min(ancho/1512, alto/934), 1). Vista previa 420 × s (cabecera de 28 px a 1:1) y tarjetas del selector 360 × s.
- **§2 Móvil.** Cabecera de 56 px con botón de menú, H1 de 32/1,05 (30 por debajo de 380 px), barra real estrecha y avisos compactos (≤ 48 px, 3 s).
- **§7 Movimiento.** Trayecto `clamp(650, 400 + 0,8·d, 1500)` ms con `cubic-bezier(.45,0,.25,1)`, muestreado cada 16 ms con tope de 700 px/s por tramo (≤ 1000 medido desde fuera); arrastres con rampa del 20 % y pico ≤ 450 px/s; aviso 600 ms antes de moverse, 400 ms de asentamiento, 140 ms de pulsación, 1,4 s de observación y 300 ms entre pasos. Visita de unos 25 s.
- **§9 Componentes.**
  - **Widgets.** En la web publicada, 21 cuadrados iguales (sustituyen a los mosaicos de 104 px del prototipo), en 7 columnas y 3 filas cuando el catálogo tiene al menos 600 px, y en 3 columnas y 7 filas por debajo: símbolo en `--accent` arriba, dato y nombre abajo a la izquierda, ⓘ en la esquina. Filtro segmentado de radio 8. Hoja modal de 760 × min(680, 90svh) y hoja inferior al 92svh en el teléfono.
  - **Configuración.** Tarjeta «Taskbar style and previews» de 460 px y escenario de 760 × 440; segmentado Izquierda/Centro y una línea con tres opciones que abren avisos.
  - **Permisos y privacidad.** Fichas de 40 px y radio 8, tarjeta con frase, demo Con/Sin (≤ 320 × 160) y detalle desplegable; filas de privacidad con chevrón.

## Cambios de v11

- **§1 Hero.** Una banda centrada arriba, con H1 de una línea (`clamp(52px, min(5,4vw, 9,5vh), 96px)` y × 0,86 en ES), entradilla de hasta 60ch y celda de 88 px con los CTA de 44 px. Debajo, la pantalla a todo el ancho (24 px a cada lado, 16 px bajo la banda). Ninguna ventana sube por encima de ella.
- **§7 Movimiento.** La vista previa vuelve al hero (0,05 s y 0,30 s). Los avisos entran en 140 ms y duran 4 s, con pausa al pasar el puntero. Las teclas entran en 120 ms y se van 500 ms después de la última. La visita dura unos 16,6 s, con 1,6 s de lectura por widget.
- **§9 Componentes.**
  - **Aviso.** Panel #25272D o #FFFFFF de 12 px de radio, borde de 0,5 px y sombra ST. Glifo de 28 px, título de 14/600, cuerpo de 12,5, etiqueta «Demo» y cola hacia la causa.
  - **Teclas.** Cara #F4F6F9, borde #C9D1DC con canto inferior de 4 px #AEB8C6 y texto #10192B a 24/650. Miden 60 px (48 en móvil). Llevan el rótulo debajo y, al pulsarlas, se vuelven menta con un desplazamiento de 3 px.
  - **Capítulo de Funciones.** Título de 32 px, frase de 17 px, «Ver demostración» sin relleno y escenario de 1240 × 600 con radio de 12 px y borde de 1 px. Hay 120 px entre capítulos.

## Cambios de v10

- El hero vuelve a ser un escritorio operativo a toda la altura inicial. La cabecera mide 65 px en escritorio y 56 en la vista apilada. La barra conserva 48 px y queda al pie. El copy es hermano de la réplica y deja visible el título de Documentos.
- La guía comparte la celda de 88/80 px del hero. Encadena Finder, Opción + Tab y encaje en Zonas. Peek pertenece al capítulo Barra.
- Funciones usa cuatro encuadres y controles directos. La exploración de widgets va desde Calendario al catálogo por propósito y a la ubicación compartida de la bandeja. El panel completo de Configuración se despliega bajo la muestra.
- El sitio conserva navy, menta, fondo de horizonte y controles de radio 8 px. Las medidas de la bandeja y sus paneles se toman de SB, ST y REF.

## Ronda de corrección de v10

- Las ventanas de muestra siguen el modo claro u oscuro de la página. Usan las variables `--win-*` sobre `.replica`.
- Correo, Vista Previa, Notas y la Biblioteca de Safari tienen contenido propio. Se ven tres columnas de buzón, una hoja de PDF con miniaturas, una lista de notas y una cuadrícula de componentes.
- La cabecera móvil usa una sola fila, con códigos EN/ES, enlaces de 13 px y FAQ oculto por debajo de 420 px. «Lecturas de ejemplo» va bajo el copy en escritorio y sobre el fondo, detrás de las ventanas, en vista apilada.

## Componentes v10

| Componente | Anatomía y tokens | Interacción y respuesta al ancho |
| --- | --- | --- |
| HeroStage y HeroCopy | Escenario al pie de la cabecera. Composición de hasta 1600 px y región de ventanas separada. Fondo `--scene`, CTA `--mint` y controles `--r-control`. | ≥1024 px en dos zonas. Por debajo, el copy se apila y abre paso al escritorio. |
| SampleWindow | Nodos estables, título con tres controles de 20 × 20 y marcos libre, ampliado y encajado. | Arrastre con captura, zoom, minimizar, restaurar y cierre. Devuelve el foco a un control visible. |
| GuidePointer y TourCell | Puntero 18 × 24 con origen en la punta. Recorrido `clamp(320, 200 + 0.45 × distancia, 750)` ms. Al llegar, un deslizamiento único de unos 1,5 s hacia Finder, sin él con movimiento reducido. Visita de unos 11 s de reloj (pausas descontadas, igual a 2 fps) con `tourPace`: pausa de lectura de 600 ms por paso, 1 s tras cada resultado, selector unos 2 s con dos Tab y Zonas 1,65 s antes del encaje. Teclas de 40 px en un panel sobre el escenario y de 22 px en la narración. Controles de radio 8 px. | Pausa de movimiento y tiempos, cierre y entrega al visitante. El selector y Zonas se centran en la zona de ventanas, nunca bajo el copy. Con movimiento reducido usa Atrás y Siguiente. |
| FeatureChapter | Tarjeta v7 única por capítulo: cabecera `--card` con mosaico de icono de 40 px al 16 % de acento, título de 26 px, texto de 15 px y herramientas a la derecha. Debajo, el escenario a sangre. Botones v7 de 38 px con icono, «Ver demostración» sin relleno. Escenario `clamp(420px, 100svh − 300px, 580px)`. | Cada capítulo cabe en 1280 × 800 con sus controles. Si el escenario queda cortado, un control o la demostración lo desplazan a la vista. Las herramientas pasan bajo el texto cuando no caben. |
| WidgetCatalog | 18 filas de una línea (40 px: icono, nombre y requisito), cuatro grupos y cuatro accesos rápidos. El beneficio aparece al pasar o enfocar y completo en la fila elegida. Visor `clamp(560px, 100svh − 64px, 760px)`. | Pestañas verticales en escritorio. Un panel más alto que el visor se reduce hasta 0,8 en vez de cortarse. Acordeón con región hermana del botón y hoja ampliada en móvil estrecho. |
| TrayPlacement | Panel de bandeja con filas de 44 px, cabeceras de 36 px, asas de 42 px y carcasa de radio 12 px. Más mide `42 × columnas + 36`. | Ubicación compartida. Menú, arrastre, selección por toque, contador 3–10 y confirmación de reset. |

Las referencias nuevas son `settings-tray-all-*` y `tray-calendar-join-*`. El respaldo está en [INVENTORY-v8.md](INVENTORY-v8.md#filas-v10).

## Referencia histórica · v9

La [v8 revisada](archive/v8-index.html) conserva la composición anterior. La revisión de v9 sigue el brief del owner y el respaldo de [INVENTORY-v8.md §13](INVENTORY-v8.md#13-filas-v9).

## Cambios de v9 frente a v8

- El hero abre una vista previa de ventanas reales dentro de la escena. Las miniaturas salen del mismo contenido que el escritorio de ejemplo. Al pasar por una tarjeta, su ventana pasa temporalmente al frente. La apertura inicial ocurre en torno a 1,5 s y el puntero permanece sobre Safari hasta que interviene el visitante.
- Funciones tiene cuatro capítulos alternados. Son Barra, Opción + Tab, Zonas y Bandeja. El explorador reúne los 18 widgets y Unirse, con requisitos por widget.
- Barra, Más, Sistema, vistas previas, selector, Zonas y Temas comparten su representación entre escenas. El tour usa el puntero y los estados de interacción de esos componentes.
- Instalación, Permisos, Privacidad, FAQ y pie conservan las condiciones y el contenido revisados de v8.

## 1. Dirección visual

Navy, menta, tipografía del sistema y el mismo horizonte de v8. Los controles del sitio conservan radio de 8 px y las tarjetas 12 px. Los radios, colores y cápsulas propios de Cala se aplican dentro de sus réplicas. Los textos breves de cada capítulo y la lista de widgets permanecen en la interfaz del sitio.

## 2. Color y contraste

El sitio sigue el modo claro u oscuro del navegador. Los escenarios usan la semántica nativa por tema. Las réplicas usan Sistema con azul de macOS por defecto. Las dos apariencias de panel tienen base opaca #25272D y #FFFFFF, respectivamente. Sus tarjetas usan #2D3037 y #F4F5F7. Los tonos de control son #0A84FF y #007AFF. El estado de alerta usa los tres pares de `Theme.swift:49–55`. El borde interior es de 0.5 px y el radio de 18 px. El sombreado es 0 4px 12px con opacidad .24 en oscuro y .12 en claro. [SB, «Theme tokens»; ST, «Shared bar and flyout geometry»](#fuentes).

## 3. Temas de la barra

| Tema | Fondo horizontal | Acento |
| --- | --- | --- |
| Sistema | Material neutro sobre el fondo | #0A84FF oscuro, #007AFF claro |
| Grafito | #2B2D31 → #1E1F22 | #5B9DFF |
| Medianoche | #141B3A → #0B1026 | #7C9CFF |
| Océano | #0E7490 → #1D4ED8 | #7DF9FF |
| Atardecer | #F97316 → #DB2777 | #FFF1B8 |
| Bosque | #14532D → #365314 | #A3E635 |
| Lavanda | #7C3AED → #C026D3 | #F5D0FE |
| Chicle | #FBCFE8 → #BAE6FD | #DB2777 |
| Nieve | #F8FAFC → #E2E8F0 | #2563EB |

Chicle y Nieve se pintan en claro. Los otros temas nombrados tienen apariencia oscura. Sus paneles reciben un lavado diagonal al 8 %. Su barra usa el gradiente horizontal directo. Sistema sigue el esquema de la página con una aproximación CSS de `regularMaterial`. El selector aplica tema al instante y lo conserva entre visitas. Transparencia ajusta solo el fondo de la barra, del 0 al 80 % en pasos de 2. [SB, «Theme tokens»; ST, «Settings that change appearance»](#fuentes).

## 4. Tipografía

Pila principal de v8 para el sitio, con espaciado de −0,03 em en el titular. En las réplicas, `-apple-system, BlinkMacSystemFont, system-ui, sans-serif`, interlineado normal y pesos nativos 300–700. Las cifras de medidores usan dígitos tabulares. El reloj usa 11 px regular en dos líneas a la derecha. [SB, «Rendering conventions»](#fuentes).

## 5. Espaciado y rejilla

Una barra de 48 px ocupa todo el ancho de cada display. Inicio mide 40 px, la celda de app mide 44 y su icono 28. Tiene una regla superior de 0.5 px al 12 %. Las caras de bandeja tienen 8 px laterales, lecturas de 9.5 y símbolos SF de referencia de 14. En la barra web, los SVG tienen caja de 18 px para igualar la superficie pintada, incluido el espacio interno del dibujo. El trazo SVG de la barra es 2,12. Las lecturas usan blanco opaco en Atardecer y Lavanda. En pantallas estrechas se reduce el número de iconos visibles y el explorador pasa a una columna. En 375 px la escena de Widgets ocupa todo el ancho y sus paneles de 380/420 px escalan hasta el margen de 8 px. Las escenas de capítulos mantienen escala de barra 1, con 343 px de ancho a 375. [SB, «Bar and appearance»; ST, «Shared bar and flyout geometry»](#fuentes).

## 6. Radios, bordes y materiales

Los paneles usan un borde interior único y su propia sombra. Los controles del sitio mantienen borde y foco accesible. El desenfoque se reserva para la barra Sistema y el aviso HUD de Zonas. La hoja exportada no se necesita al abrir la maqueta. `tokens.css` y `tokens.json` conservan la correspondencia de valores calculados para la implementación posterior.

## 7. Movimiento

| Interacción | Valores |
| --- | --- |
| Barra automática | Traslación 180 ms, banda de 2 px, reposo 250 ms, empuje 100 ms |
| Reordenar apps | Umbral 5 px, elevación 1.12, reflujo 200 ms, asentado 150 ms |
| Reordenar Más | Umbral 3 px, elevación 1.08, reflujo 120 ms |
| Vista previa | Demora 50 ms, cierre 300 ms, vista temporal 40 ms y vuelta 150 ms |
| Abrir paneles, buscar y elegir tema | Cambio directo |
| Zonas | Superposición 120 ms, cambio 150 ms, espera 350 ms, aviso 1.2 s, ajuste tras 40 ms |
| Toggle y muestra del tema | 120 ms. La marca de tema usa la aproximación de resorte documentada en el brief |
| Calendario | Reloj cada segundo, cara Unirse cada 15 s y agenda abierta cada minuto |
| Puntero de la guía | Traslado `clamp(320, 200 + 0,45 × d, 750)` ms y ritmo de lectura `tourPace` (unos 11 s en total). El destino recibe el hover que usaría el visitante |

Los capítulos se reproducen una vez a partir del 45 % de visibilidad. El primer gesto propio detiene la reproducción. Con movimiento reducido se pinta un estado útil inicial y el tour avanza con Siguiente. [SB «Edge reveal», «Window hover preview» y «Zones»; ST «More panel»](#fuentes).

## 8. Iconografía

El SVG de la página contiene los símbolos del sitio y sus equivalentes de bandeja. Los iconos de aplicación se cargan desde `assets/app-icons/` para la revisión interna. Las siluetas de sistema se ajustan a la familia de SF Symbols y conservan tamaños nativos. Claude y Codex mantienen sus marcas del código, la ballena usa la forma de `DockerViews.swift:4–30`. Los iconos de Finder, Safari, Correo, Notas, Terminal, Vista Previa, Chrome y Slack provienen de los bundles instalados. El permiso de uso en una publicación queda en [NOTES.md](NOTES.md#decisiones-provisionales).

## 9. Componentes y estados

| Componente | Anatomía y valores | Estados y respuesta al ancho |
| --- | --- | --- |
| Display / Bar / TrayFace | Horizonte, ventanas de ejemplo, Inicio, apps, espacio flexible, bandeja, reloj y franja de escritorio. Comparte tokens de material, acento y altura | App activa, hover, indicador y dispositivo sin ventana. Una fila a todos los anchos. Prioriza los controles de bandeja al reducir la cantidad de apps |
| PreviewPanel | Capa opaca sobre la barra, encabezado de 28, miniatura viva con relación .62 y acción de cierre | Regla de ancho de SB, hasta seis, acercamiento por puntero y confirmación por clic. En el ejemplo compacto se muestran hasta dos tarjetas y se eligen con toque |
| Flyout / Header / Row | Panel centrado en el control, separación 6 px, límite 8 px. Header 14 semibold, Row 13/11 con icono 18 y radio 7 | Anchuras 316, 380 y 420. Admite selección y navegación de detalle. Escala uniformemente en el explorador estrecho |
| MoreGrid | Panel 288, slots 42 × 48, seis columnas, separador y fila de Configuración | Sin nombres visibles bajo los iconos. Arrastre, menú contextual y orden por teclado comparten la lista. El contenido vuelve a la barra o a Más |
| Selector de Proyectos | Dos segmentos de 25 px, separados por 2 px. Marco de radio 9 px, relleno de 3 px y bordes de un píxel. | Usa tinta secundaria en el segmento inactivo y una superficie elevada con borde propio en el activo. Los dos segmentos se reparten el ancho del panel. |
| SystemMeter / Details | Tres medidores, números 20 semibold, trazados de 130 × 26, selector de métricas, filas de consumo, pie de navegación y detalle | Datos visibles de entrada, métricas seleccionables. Conserva geometría de 420 al escalar |
| Switcher | Capa centrada con relleno 14, espacio 8, pie de 34, imágenes de proporción .625 | Ancho y columnas calculados por escena. Selección 2.5 px. Búsqueda pintada y entrada de teclado oculta. Se puede abrir con controles fuera de la réplica |
| ZonesOverlay / LayoutStrip | Rectángulos de zona, separación 8, trazo idle 1 y seleccionado 3. Selector compacto de 28, mosaicos de 88 × 74 con marco, separaciones estrechas, dibujo de acento y fondo al pasar el puntero. | Arrastre con Mayús o clic derecho, destino, celdas conectadas por lados con ⌘ y cambio por espera. La marca y el encaje usan el mismo marco. El paso táctil usa Show/Pick/Drop |
| WidgetExplorer | Display a la izquierda y lista de pestañas a la derecha. Encabezados por origen y requisitos en la fila activa | Sincroniza barra y pestañas, con flechas y Escape. En móvil la lista queda debajo y el display puede volver a la vista |
| ThemePicker | Tres columnas, 350 px, relleno 16, muestra 58 con motivo inferior y marca de selección | Radios con flechas. Ajusta al ancho disponible en móvil y aplica el tema a todos los escenarios |
| GuidePointer | SVG de puntero sobre el display y controles debajo | Reproducir, pausa, reanudar, siguiente, cerrar. Escape o Tab fuera termina la guía y restaura la muestra |

IDs de capítulos: `#feature-taskbar`, `#feature-switcher`, `#feature-zones`, `#feature-tray`. `#widgets?w=<id>` abre un widget con un enlace directo. Los hashes anteriores llevan a su capítulo, widget o sección de Temas.

## 10. Contenido e i18n

El diccionario de [index.html](index.html) permite abrir el archivo sin servidor y coincide con los JSON planos EN/ES. V8 cubre las secciones conservadas. Los rótulos de Cala se distinguen de los datos de ejemplo y de los controles web. Los corpus y su fuente están en [INVENTORY-v8.md §13](INVENTORY-v8.md#13-filas-v9). macOS genera imágenes de apps, fechas y nombres de fuentes de entrada según el equipo e idioma.

## 11. Accesibilidad

Los controles de la web tienen un foco visible. El explorador permite seleccionar por flechas, Inicio y Fin. Más permite Shift + F10 y Opción + flecha. Los paneles con deslizadores reciben el foco directamente al activarlos por teclado. Los enlaces y destinos del sistema se describen en la región de estado sin abrir aplicaciones externas desde la muestra.

## 12. Discrepancias y pendientes

La geometría y el material de referencia sustituyen los paneles antiguos, las tarjetas de Más, las cápsulas de estado del mockup Sistema, la barra en varias filas y los resaltados del tour. Quedan por cotejar los píxeles que dependen del compositor de macOS, símbolos y menús del sistema, y la captura de bienvenida real. La página muestra los pasos de bienvenida mientras la captura queda pendiente. La relación con la auditoría de v8 y las verificaciones de publicación queda registrada en [NOTES.md](NOTES.md).

## Fuentes

Las siglas y los nombres de archivo a continuación identifican material histórico externo al repositorio. En un clon limpio, consulta el respaldo versionado del producto y las pruebas del prototipo. [Inventario](INVENTORY-v8.md#10-tabla-de-respaldo) · [Pruebas](tests/)

- **SB** · `spec-bar.md.out`, derivado de `33edb65`, «Bar and appearance», «Window hover preview», «Option-Tab window switcher» y «Zones».
- **ST** · `spec-tray.md.out`, «Shared bar and flyout geometry», cada panel de bandeja, «Themes» y «Settings that change appearance».
- **Renders 2×** · `render-refs/INDEX.md`, PNGs de las vistas de producción con datos sintéticos. Su fondo neutro sustituye al compositor en vivo y sus iconos de aplicación pueden venir vacíos.
