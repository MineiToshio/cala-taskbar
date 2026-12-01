# Cala · Notas del prototipo v12

**Estado de aprobación:** v12 aprobada por el owner el 2026-12-01.

See [Owner decisions (2026-12-01)](HANDOFF.md#owner-decisions-2026-12-01) for the final implementation and launch decisions.

[HANDOFF.md](HANDOFF.md) recoge el alcance vigente y los pendientes para implementar la web. Las secciones por ronda conservan el historial, incluidos los resultados y los comandos de versiones anteriores. «How to build and test» documenta el generador v12 y el punto de partida de sus pruebas versionadas.

La [v11 archivada](archive/v11-index.html) conserva `f62d044`. La [v9 archivada](archive/v9-index.html) conserva el estado de `b7cce95`. Sus PNG se resuelven desde `../assets/` y el diccionario sigue embebido.

## Ronda de corrección de v12

Responde a los 13 hallazgos del red team. Las capturas de `v12-redteam/` son material histórico externo al repositorio. La tabla recoge los resultados y las pruebas. [Pruebas versionadas](tests/)

| # | Cambio | Prueba |
| --- | --- | --- |
| 1 | La frase del permiso se pinta en el idioma activo al cargar y al cambiar de idioma. | `v12-privacy-permissions.cjs` |
| 2 | Las escenas montadas antes del arranque (enlace a una hoja) reciben tema, tamaño y preparación: la hoja sigue el esquema de la página. | `v12-widgets.cjs` |
| 3 | La hoja muestra siempre el panel de su widget, con su cara en la franja (Correo incluido). Se retira «Oculto en este ejemplo». Los paneles quedan a 8 px del borde y sin desbordar de lado (columna única encogible en `.flyout` y `.mail-list`). | `v12-widgets.cjs` (los 18 paneles dentro del escenario) |
| 4 | Rejilla densa de columnas de 112 px (2 filas de 10 a 1440), relleno de sección de 48–72 px y filtro deslizable en el teléfono. 587 px a 1440 y 1050 a 390. | `v12-widgets.cjs` (alto de la sección completa, sin huecos, filtro en una fila) |
| 5 | Cada trayecto muestrea la curva cada 16 ms y frena los tramos que superan 0,7 px/ms; el compositor lo reproduce, así la posición depende solo del tiempo de fotograma. Arrastres con rampa del 20 % (pico 1,25×). Ritmo: 600 ms de aviso, 400 de asentamiento, 1,4 s de observación, 300 entre pasos, 450 de vista previa de Finder; salida junto a Finder. Visita de unos 25,2 s, Finder a 2,75 s, pico medido ≤ 862 px/s (857 en WebKit; el script del red team mide 846). | `v12-pacing.cjs` (pico con reloj de pared, Finder ≤ 3,2 s, visita ≤ 26 s), `verify-tokens.cjs` (pendientes medidas), mutaciones |
| 6 | El aviso «Arrastra los iconos» se aparta mientras hay vista previa o panel. | `v12-setup.cjs` |
| 7 | Notas se coloca justo bajo Terminal y oculta los elementos de la lista que no caben enteros. | `v12-content.cjs` en 1024, 1280, 1440 y 1920 |
| 8 | `dragTo` y los destinos de la franja aceptan «sin destino visible»: se salta el tramo y se usa `chooseLayout`. | `v12-zones-demo.cjs` (franja oculta en 1440 y 375) |
| 9 | La cara grande de la hoja usa el color de texto de la página. | `v12-widgets.cjs` (contraste ≥ 4,5:1) |
| 10 | Reloj, fecha y Calendario usan un solo locale: el idioma del sitio con la región del visitante si coincide (es-ES → 14:40, si no es-PE → 2:40 p. m.), como `Locale.current` en la app. | `v12-content.cjs` |
| 11 | «Haz clic en uno» con ratón y «Toca uno» en pantallas táctiles (`hover: none` y `pointer: coarse`). | `v12-content.cjs`, `v12-widgets.cjs`, `v12-mobile.cjs` |
| 12 | Zonas en el teléfono: Documentos a todo el ancho y una franja de Notas encima, sin encajar Notas a la mitad. | Capturas `fix1/` |
| 13 | «Desk Diaries» en ES pasa a «Rincones de trabajo» (`rinconesdetrabajo.example`). | `v12-content.cjs` |

## Iteración v12

La tabla resume FB12-1…11. `owner-feedback-v11.md` y `brief-v12.md` son material histórico externo al repositorio. Consulta el respaldo y las pruebas versionadas para reproducir la revisión. [Inventario v12](INVENTORY-v8.md#filas-v12) · [Pruebas](tests/) · [v11 archivada](archive/v11-index.html)

| Punto | Cambio | Prueba |
| --- | --- | --- |
| FB12-1 La barra se ocultaba | «Hide bar automatically» abre un aviso sobre el punto del clic y la barra nunca se oculta (V12-01). | `v12-autohide.cjs` en 5 escenas |
| FB12-2 Móvil | Cabecera de 56 px con menú, banda de 237 px (183 a 375×667), barra real estrecha (cuatro apps y Más), sin Unirse. Mantener 450 ms muestra la vista previa y 600 ms más el menú de la app. | `v12-mobile.cjs` (Chromium con CDP táctil; WebKit con `touchscreen` y PointerEvent táctiles), `v11-hero-frames.cjs` |
| FB12-3 Contenido | Correo, Notas, Finder, Safari, Terminal y Calendario con contenido de Cala bajo `v12.content.*`, ≤ 60 palabras por ventana. | `v12-content.cjs` |
| FB12-4 Tamaños | Pantalla representada de 1512 × 982 y escala s (V12-03). Vista previa 420 × s, tarjeta del selector 360 × s con `SwitcherLayout`. | `v12-sizes.cjs`, contrato `size-*` |
| FB12-5 Teclas | Las teclas del capítulo viven dentro del escenario, a 20 px de la barra. | `v12-keys.cjs` en 1280, 1440, 390 y 375 |
| FB12-6 Ritmo | Trayecto `clamp(650, 400 + 0,8·d, 1500)` con tope de 1000 px/s, arrastres con pico ≤ 450 px/s y los tiempos de `tourPace`. | `v12-pacing.cjs` (cada fotograma), `verify-tokens.cjs`, mutaciones |
| FB12-7…9 Widgets | Rejilla de 18 caras con filtro y una hoja por widget. La demo de ubicación pasa a la hoja «Configuración → Bandeja». `#feature-tray` lleva a `#widgets`. | `v12-widgets.cjs` |
| FB12-10 Configuración | `#setup` (alias `#themes`): tarjeta «Taskbar style and previews» con escenario vivo, alineación y reordenación. | `v12-setup.cjs` |
| FB12-11 Privacidad y permisos | Selector de 7 permisos con demo Con/Sin y filas de privacidad desplegables. | `v12-privacy-permissions.cjs` |

**Decisiones y desviaciones de v12**
- **Tamaño de letra (D1).** No existe ese ajuste en `Sources` (ni en `Config.swift` ni en `Settings/*`). Se omite; el control más cercano es el tamaño de iconos.
- **Referencia de la tarjeta.** El paso 0 se hizo: `settings-taskbar-style-{light,dark}.png` en `refs-out/` del worktree de render (sin commits). Sigue pendiente volver a comprobar `tray-projects` frente a 1.5.2.
- **Columnas del selector.** El brief pide 2 × 2 con 4 ventanas, pero `SwitcherLayout.layout` empata 2 y 3 columnas a 360 y elige más columnas: 3 en escritorio. En el teléfono, la pantalla representada mide 390 ÷ s y la misma fórmula da 2 columnas a 151 px.
- **Selector en pantallas bajas.** A 1280 × 720 la tabla pide tarjetas de 151 px, pero la rejilla de 2 filas no cabe en los 340 px de la pantalla. Como `byH` de `SwitcherLayout`, las tarjetas se reducen hasta caber (139 px).
- **Duración de la visita.** Tras la ronda de corrección dura unos 25 s (antes 32 s).
- **Unirse en el teléfono (D3).** Oculto: la barra estrecha no tiene sitio.
- **Correo.** La lista muestra remitente y hora (sin asunto) para quedar en ≤ 60 palabras con el mensaje 1 abierto.
- **Disco en la hoja de Bandeja.** La muestra de la página tiene Disco en Más; la prueba lo sube a la barra, lo devuelve a Más y comprueba que «Restablecer» lo trae de vuelta (orden de la app).
- **Errores corregidos al probar.** Un menú contextual ya no se cierra por una vista previa pendiente; Esc cierra la hoja aunque el foco esté en su panel; cambiar la ubicación ya no reabre la hoja; el popover de temas se cierra con Esc o clic fuera; un puntero ya terminado no rompe el arrastre (`capturePointer`); el puntero guiado parte de donde está dibujado aunque la página se haya desplazado; los paneles altos (Calendario) se reducen en la hoja (mínimo 0,8) en lugar de cortarse; los iconos del escenario de Configuración siguen el tamaño elegido; ese escenario ya no abre el panel de CPU de v9 al montarse; las demos de permisos y el panel de Bandeja siguen el esquema claro u oscuro de la página; Grabación de pantalla muestra la miniatura real de Safari.
- **Pruebas retiradas y ajustadas.** `widgets.cjs` (catálogo y visor de v11) se retira; la sustituyen `v12-widgets.cjs` y el resto de `v12-*.cjs`. `webkit-locked.cjs` usa ahora la demo de Barra y la hoja de Calendario; `tour-pace.cjs` y `v11-tour-widgets.cjs` esperan Calendario → Más → CPU en el teléfono. `matrix.cjs` añade 390 × 844 (12 combinaciones).

## Iteración v11

Responde a FB11-1…7 (`owner-feedback-v10.md`) según `brief-v11.md`. La v10 está archivada en [archive/v10-index.html](archive/v10-index.html).

| Punto | Cambio | Prueba |
| --- | --- | --- |
| FB11-1 Texto pequeño en una esquina | Banda centrada arriba. El H1 va en una línea (`clamp(52px, min(5,4vw, 9,5vh), 96px)`, × 0,86 en ES). La entradilla tiene un máximo de 60ch y los CTA miden 44 px. «Lecturas de ejemplo» va arriba a la derecha. | `v11-hero-frames.cjs`: banda, celda, pantalla y barra ±1 en 1280, 1440, 1920, 1024 y 390, en EN/ES y claro/oscuro. |
| FB11-2 Demo solo en la mitad derecha | Pantalla a todo el ancho bajo la banda. Finder, Safari, Terminal y Notas cubren el 96 % del ancho. El cambio de ventanas, Zonas, el zoom y los paneles usan esa pantalla. | El mismo test: tras arrastrar cada ventana 600 px hacia arriba, el zoom y las 8 distribuciones de Zonas, ninguna ventana sube y los CTA siguen accesibles. |
| FB11-3 Sin vistas previas | Hay vista previa en todas las barras con apps: hero, Barra, Opción + Tab y Zonas. El clic primero oculta la vista y luego actúa. En táctil, el primer toque abre la vista y el segundo actúa. | `v11-preview.cjs`: 60 ms, 4 px, centrado, puente, peek y vuelta, 250/350 ms y un clic. |
| FB11-4 Widgets nunca usados | Visita de 4 pasos (unos 16,6 s). El paso 4 abre Calendario desde el reloj y luego CPU y memoria, pasando por Más si está allí. Tercera indicación al llegar: el reloj. | `v11-tour-widgets.cjs`, `tour-pace.cjs` (también a 2 fps y con pausa). |
| FB11-5 Mensajes pequeños | Componente `.cala-callout`: panel nativo de 12 px de radio, glifo de 28 px, título de 14 px, etiqueta «Demo», cola hacia la causa, 4 s con pausa al pasar el puntero y Esc. Sustituye a los avisos y a las etiquetas de gesto. | `v11-callouts.cjs`: cola ±0 px, separación de 10 px y contraste de 13,4 y 16,8:1. |
| FB11-6 Teclas poco visibles | Teclas claras de 60 px con rótulo debajo, centradas en la pantalla a 20 px de la barra, en todos los anchos. El selector se centra por encima de ellas. | `v11-keys.cjs`: contraste de 11,8:1 y ningún solape con el selector. El ⌥Tab real también se refleja. |
| FB11-7 Funciones saturadas | Cada capítulo tiene título, una frase y «Ver demostración» sobre un escenario limpio de 12 px. Hay un solo aviso por capítulo, anclado al objeto que hay que usar, y barras reducidas. Se quitan rail, botones, casillas, «Probar» y tarjeta. | `v11-features.cjs`: resultados con ratón, toque y teclado, avisos que se ocultan y escenarios de 1240 y 343 px. |

**Red team de v11 (OK con cambios)**

| Problema | Cambio | Prueba |
| --- | --- | --- |
| 1. La vista previa seguía abierta por la barra | Ahora se cierra 0,3 s después de salir del icono, aunque el puntero siga en la barra. También se cierra con cualquier clic en la barra fuera de las apps. | `v11-preview.cjs`: abierta a 250 ms y cerrada a 360 ms. El clic en Inicio la cierra. |
| 2. La indicación tapaba la vista previa | La indicación del hero se aparta mientras hay una vista previa o un panel abiertos y vuelve al cerrarse. Abrir un panel ya no cancela las indicaciones de Finder y de arrastre, solo la del reloj. | `v11-preview.cjs` |
| 3. El aviso del capítulo 4 no estaba unido a Descargas | Ahora se abre bajo Descargas, dentro de Más, con la cola apuntando a ella. | `v11-features.cjs`: cola a ±1 px. |
| 4. El capítulo 2 no cabía a 720 px | Escenarios de `min(600px, max(420px, 100svh − 300px))`. | `v11-features.cjs`: 674 px de 720. |
| 5. El panel de CPU tapaba Documentos | Se cierra 1,2 s después de la tarjeta final (`tourPace.widgetClose`, contrato de 600 a 1500 ms). | `v11-tour-widgets.cjs` y mutación |
| 6. Safari tocaba la barra a 720 px | En pantallas de menos de 420 px de alto, la proporción es 0,55 y hay un margen de 20 px. | `v11-hero-frames.cjs`: ninguna ventana a menos de 16 px de la barra. |

**Desviaciones de v11**
- **Avisos en la barra.** El brief pide el centro del aviso sobre Inicio ±2 px y el aviso entero dentro de la pantalla. Inicio está bajo el margen lateral de 24 px, así que las dos cosas no caben a la vez. Se cumple con la cola: apunta a la causa con ±2 px. Los avisos anclados a la barra se limitan de lado al escenario y en vertical a la pantalla. La indicación del reloj sigue la misma regla.
- **Paso 2 de la visita.** Dos pulsaciones de Tab llevan a Terminal (v10).
- **Nota de Zonas.** «Las Zonas están activadas en este ejemplo» queda como pie bajo el escenario, porque en reposo Notas ocupa la esquina inferior izquierda.
- **Inicio en el hero.** Ya no lleva una etiqueta aparte: su aviso dice qué haría Cala.
- **Barra del hero en el móvil.** Muestra Inicio, Finder, Safari, Unirse, CPU y memoria y el reloj, sin el chevrón de Más, para que quepan la app activa y el widget del paso 4. En táctil, el primer toque en una app abre su vista previa y el segundo actúa.
- **Avisos durante Zonas.** Con la superposición de Zonas a la vista, la indicación del capítulo se aparta para no tapar el destino.
- **Pruebas retiradas.** `hero-frames.cjs`, `features.cjs` y `features-fit.cjs` comprobaban la geometría y los controles de v10. Los sustituyen los `v11-*.cjs`.

## Pulido final de v10

Segunda pasada del red team, con veredicto «OK con cambios». Se trabaja en `src/` y se prueba en `tests/`.

| Pedido | Estado | Cambio y prueba |
| --- | --- | --- |
| 1 · Movimiento al llegar | Corregido | 1,4 s después de cargar, el puntero entra, se desliza unos 1,5 s hasta Finder y se desvanece. Ocurre una vez y no pulsa. No aparece con movimiento reducido, con la página desplazada ni tras un gesto del visitante. La visita sigue empezando solo al pulsar. `tour-pace.cjs` lo comprueba. |
| 2 · Tiempo de reloj | Corregido | `Tour.clock()` usa `performance.now()` menos el tiempo en pausa. Cada espera termina en el siguiente fotograma o en su plazo, lo que llegue antes. A 2 fps la visita dura 11,1 s, y una pausa de 1,5 s la alarga 1,5 s. `verify-tokens.cjs` mide una espera de 1200 ms y una pausa de 400 ms a 2 fps (`tourPace.clock`). La mutación «reloj por fotograma» falla. |
| 3 · «Lecturas de ejemplo» bajo la etiqueta a 375 | Corregido | La nota se oculta mientras se ve la etiqueta de Finder. `tour-pace.cjs` comprueba que no se solapen. |
| 4 · Contraste de la descripción en oscuro | Corregido | Las descripciones ocultas usan `visibility:hidden` en lugar de opacidad 0. La descripción desplegada se ve con 10,4:1 en oscuro y 9,6:1 en claro. |
| 5 · Notas reaparece en el arrastre guiado | Corregido | La ventana de Notas del hero empieza minimizada en todos los anchos, con su punto en la barra. Ninguna ventana aparece al mover Documentos. Se mide en reposo y durante toda la visita. |

## Ronda de corrección de v10

Responde a los tres informes de la v10: red team, auditoría y WebKit. Todo se reconstruye desde `v10-tools/build.py` y `export-tokens.cjs`. Las capturas de los nueve recorridos están en `v10-shots/fix-round/`.

| Hallazgo | Estado | Cambio y prueba |
| --- | --- | --- |
| RT1 · El selector del tour se dibuja bajo el copy | Corregido | El selector, la tira de Zonas y su aviso se centran en la zona de ventanas. `tour-pace.cjs` mide 0 fotogramas bajo el copy. |
| RT2 · Tour demasiado rápido | Corregido | Ritmo `tourPace` de unos 11,3 s. El selector se ve unos 2,1 s con Opción mantenida y dos Tab. Zonas se ve 1,73 s antes del encaje y queda al menos 1 s tras cada resultado. Lo verifican `replica-contract.cjs` (`tourPace`) y `verify-tokens.cjs`. El paso 2 termina en Terminal, la ventana que eligen dos Tab. |
| RT2 · El texto cambiaba a la variante de reserva | Corregido | El destino se vuelve a resolver al pulsar, así que un nuevo render de la barra no fuerza la reserva. |
| RT3 · La etiqueta de arrastre tapa los semáforos | Corregido | Va a la derecha del título, encima o bajo la barra de título por la derecha. No vuelve tras la visita. Lo comprueba `tour-pace.cjs`. |
| RT4 · El aviso de Inicio queda bajo la etiqueta | Corregido | La etiqueta se oculta mientras dura el aviso. |
| RT5 · Control y resultado no caben a la vez | Corregido | Cada capítulo es una tarjeta v7 con cabecera de controles y escenario a sangre. A 1280 × 800 miden entre 528 y 678 px. Si el escenario está cortado, los controles y «Ver demostración» lo desplazan antes de actuar. Lo comprueba `features-fit.cjs`. |
| RT6 · El capítulo 1 copia el hero | Corregido | Escena propia con dos ventanas de Safari (Biblioteca de componentes y Diario) y Notas, sin la escena de Finder. Peek y ocultación automática siguen en este capítulo. |
| RT7 · Catálogo pesado y Calendario cortado | Corregido | Una línea por widget, con beneficio al pasar, enfocar o elegir. El visor mide hasta 760 px y escala el panel hasta 0,8. Configurar Calendario y Notificaciones quedan visibles. |
| RT8 · Reunión a medianoche | Corregido | `dayMeeting` mantiene los 30 minutos dentro del mismo día. V10-16. |
| RT9 · Ventanas claras en modo oscuro | Corregido | Variables `--win-*` por esquema en ventanas, miniaturas y selector. |
| RT10 · Detalles | Corregido | «Lecturas de ejemplo» va bajo el copy en escritorio y detrás de las ventanas en móvil. La cabecera móvil usa EN/ES y oculta FAQ por debajo de 420 px. La narración móvil limita el texto a dos líneas sobre los botones. Se quita la barra de menús falsa de Zonas. |
| RT · Arrastrar el cuerpo selecciona texto | Corregido | El contenido de las ventanas no es seleccionable y usa el cursor por defecto. |
| RT · Semana desde lunes frente a domingo | Se mantiene | Cala usa `Calendar.current.firstWeekday` (`Flyout.swift:620–625`). La muestra usa la región del navegador. REF se generó con una región que empieza en domingo. V10-15. |
| RT · Más con 7 iconos frente a 9 | Corregido | La muestra inicial copia REF `tray-more-*`: nueve en Más y Correo oculto. V10-13. |
| RT · Unirse sin cara de Correo | Se mantiene | Correo sigue oculto, como en REF `tray-more-*` y `settings-tray-all-*`. Unirse depende de la reunión. |
| RT · Correo y Vista Previa genéricos | Corregido | Buzón de tres columnas con mensajes de muestra, PDF con miniaturas, Notas en dos paneles y cuadrícula de componentes. |
| Panel de Tareas frente a REF | Corregido | Cápsulas de fecha, «1 ›» con subtarea, chevron en Completadas y flecha de salida. V10-14. Papelera ya coincidía. |
| AU · Duración del puntero sin contrato | Corregido | `requiredUses` incluye la fórmula y `{duration,easing:…}`. Las mutaciones de 400 ms y ×2 fallan. |
| AU · `calendarLead` sin «mientras dura» | Corregido | Nuevo texto en EN y ES. |
| AU · V10-08 sin el matiz de escenografía | Corregido | Se añade «comportamiento de macOS, no funciones de Cala», el doble clic y elevar. |
| AU · Citas de `trayOn`, `trayOff`, V10-03 y V10-11 | Corregido | `ModuleSettings.swift:226` y `:181,184`, `BarModule.swift:634–635` y `TasksService.swift:61`. |
| AU · «Zonas está activado» | Corregido | «Las Zonas están activadas en este ejemplo». |
| WK · Foco en Safari al pulsar | Corregido | El hero enfoca la app pulsada. `webkit-locked.cjs` lo confirma con un clic sintético. |
| WK · 8 px de desbordamiento a 320 px | Corregido | Las filas del acordeón parten nombre y requisito. `matrix.cjs` pasa en WebKit. |
| WK · Pruebas que asumían inglés | Corregido | Todas las pruebas fijan `locale:"en-US"` y eligen el idioma de la página. |

**WebKit.** Durante esta ronda la pantalla del Mac estaba bloqueada (`CGSSessionScreenIsLocked=Yes`). WebKit de Playwright descarta entonces toda entrada sintética, incluso en una página con un solo botón. Con esa limitación pasan `matrix.cjs`, el bucle de medidas de `hero-frames.cjs` (7 tamaños × EN/ES con impactos), `tour-pace.cjs` y `features-fit.cjs` con `CALA_DOM_INPUT=1`, y `webkit-locked.cjs`. `windows`, `edges`, `tour`, `scroll`, `features` y `widgets` dependen del ratón del sistema. Quedan pendientes de una sesión desbloqueada.

**D1** sigue abierta.

## Decisiones provisionales de v10

- **D1.** «Y no has puesto la…» · pendiente de decisión del owner. Se incluye el panel desplegable de Configuración → Bandeja. La celda de actualización queda reservada para la respuesta.
- **D2.** El hero usa selección, arrastre y semáforos. Desde v11 su barra muestra también las vistas previas al pasar el puntero, como la app · resuelta por el owner (FB11-3).
- **D3.** Configuración → Bandeja muestra el panel de contenido · pendiente de decisión del owner.
- **D4.** Se incluye el fantasma y el pulso al abrir Correo. Movimiento reducido muestra directamente el resultado · pendiente de decisión del owner.
- **D5.** «Widgets», con Tu día, Desarrollo, Tu Mac y Controles rápidos · pendiente de decisión del owner.
- **D6. Bloqueo de publicación.** Confirmar derechos y marcas de Apple, Google Chrome y Slack · pendiente de decisión del owner. Ambos iconos de terceros se usan en las muestras nativas de Sistema (`SystemFixtures.swift:45,66–67,122–127`). La alternativa de publicación son pictogramas propios de igual tamaño para apps ficticias.

## Desviaciones y escenografía

- La pantalla del hero ocupa todo el ancho bajo la banda del texto: de 24 px a ancho − 24 px, desde 16 px bajo la banda hasta la barra. Ninguna ventana sube por encima de su borde superior. En móvil la pantalla es todo el escenario sobre la barra.
- La altura de los paneles del hero se limita a esa pantalla (alto − 6 px, para no tocar nunca la celda de acciones). El contenido más alto se desplaza dentro del panel, como en la app en pantallas bajas. El brief da 334 px a 1280 × 720, y la fórmula `min(max(300, alto − 12), …)` daría 328. Se usa el tope de la celda, que da 334.
- La pose inicial de Opción + Tab muestra la tecla Opción retenida. En la muestra, reabrir Vista Previa siempre crea una ventana. En Cala es una solicitud a la app.
- Los semáforos, el arrastre y el zoom ilustran el escritorio de macOS. Cada semáforo tiene un blanco de 20 × 20 px con una separación de centros de 20 px. Se puede cerrar desde el selector con W, minimizar desde la barra o con M en el selector y ampliar con doble clic en el título.
- Las reuniones, lecturas, archivos y montajes son datos de ejemplo. Las operaciones que salen del navegador se representan con su destino. La distribución de inicio para la bandeja es la de REF (7/7/3). Restablecer usa el orden de Cala y conserva el número de columnas.
- Las referencias 2× se usan en QA. El prototipo usa UI HTML y los ocho iconos provisionales de 64 px.

## Registro por paso

| Paso | Resultado |
| --- | --- |
| 0. Preparación | Línea base extraída de `b7cce95` con `git archive` para evitar escrituras de Git. Confirmados los PNG de Bandeja y Agenda con Unirse. Medición Chromium en frío con CPU 4× y red limitada, en `v10-baseline.json`. |
| 1. Corte vertical | Chromium recuperó el primer clic y el arrastre capturado. Sistema abrió y los nodos de ventanas permanecieron estables. Pasaron las seis medidas y 1024 × 768 en EN/ES. El criterio de cambio de shell no se activó. |
| 2. Gestor | Acciones de Finder, Correo, Vista Previa, zoom, semáforos, franja de escritorio, Inicio y Calendario. En el hero, pasar sobre Safari conserva el escritorio. |
| 3. Visita | Tres resultados, puntero visible, pausa, cesión de control y avance reducido en español. Narración en la misma celda. |
| 4. Scroll | Offset de 16 px. Se prueban enlace, alias, historial, enlace de Calendario con Unirse y estabilidad en ambos sentidos del acordeón. |
| 5. Capítulos | Barra, selector, Zonas y Más con resultados manuales. Zonas tiene botón, toque y teclado. Parten de estados distintos. |
| 6. Profundidad | Tarjetas con sombra y solape lateral corto en Barra. Parallax del fondo de capítulo de ±16 px en motores compatibles, con movimiento reducido excluido. El scroll no activa demostraciones. Paso por los centros de controles y CLS 0,0000 a 1024, 1440 y 1920 px. |
| 7. Widgets | Catálogo antes del editor, visor de Calendario, 18 filas, cuatro grupos y ubicación compartida. Bandeja detrás de un desplegable y visor recolocable para el acordeón. |
| 8. Contrato | Se añade el recorrido por distancia, medidas de hero y Bandeja y declaraciones de Unirse. Se conservan controles de media, script y fuentes Swift, más las mutaciones de Peek, cuota y cadencia. |
| 9. Entrega | Respaldo V10-01 a V10-12 y mapa por clave. Secuencias FB1 a FB9 en `v10-shots/`. |

## Repetición de la verificación

Desde la raíz, con `python3 -m http.server 49435 --bind 127.0.0.1 --directory website/design` para las pruebas de navegador. Los scripts están en `/private/tmp/claude-501/-Users-sergio--claude-spares-spare-BH0A7t/fa4cc666-cb4c-4cec-a109-2243553c2d66/scratchpad/v10-tools/`.

```sh
CALA_PLAYWRIGHT_MODULE=/Users/sergio/.npm/_npx/9833c18b2d85bc59/node_modules/playwright CALA_CHROMIUM_ARGS='["--single-process","--no-zygote"]' node website/design/verify-tokens.cjs
```

Para las pruebas Playwright y negativas:

```sh
export CALA_PLAYWRIGHT_MODULE=/Users/sergio/.npm/_npx/9833c18b2d85bc59/node_modules/playwright
export CALA_CHROMIUM_ARGS='["--single-process","--no-zygote"]'
cala_v10='/private/tmp/claude-501/-Users-sergio--claude-spares-spare-BH0A7t/fa4cc666-cb4c-4cec-a109-2243553c2d66/scratchpad'
for suite in hero-frames windows edges tour tour-pace scroll features features-fit widgets matrix; do
  node "$cala_v10/v10-tools/$suite.cjs" http://127.0.0.1:49435/ chromium "$cala_v10/v10-shots" || break
done
python3 "$cala_v10/v10-tools/verify-strings.py"
python3 "$cala_v10/v10-tools/verify-mutations.py"
```

### Resultados de Chromium

| Ventana | Cabecera | Área arrastrable X × Y | Barra Y |
| --- | --- | --- | --- |
| 1280 × 720 | 65 | 467–1256 × 65–672 | 672–720 |
| 1366 × 768 | 65 | 496–1342 × 65–720 | 720–768 |
| 1440 × 900 | 65 | 522–1416 × 65–852 | 852–900 |
| 1920 × 1080 | 65 | 708–1736 × 65–1032 | 1032–1080 |
| 1024 × 768 | 65 | 423–1000 × 65–720 | 720–768 |
| 390 × 844 | 56 | 0–390 × 310–796 | 796–844 |
| 375 × 667 | 56 | 0–375 × 249–619 | 619–667 |

En las ocho combinaciones de idioma, tema y tamaño, 0 errores de consola y 0 desbordamientos. La paridad de v8 cubre elevar, arrastrar, minimizar, restaurar la posición, cerrar y devolver foco. El cambio de anchura al elevar una ventana de v8 pertenece a sus reglas de composición. Se midieron 0,86 px de deriva máxima al cambiar el acordeón y 0 px en Calendario y al iniciar el tour. Las capturas FB1–FB9 y 78 comparativas están en `v10-shots/`.

El arrastre con CPU 4× dio p95 de 16,7 ms y 0 tareas largas de más de 50 ms. El informe en frío mide el gzip equivalente de los archivos solicitados por Chromium. V9 114 187 bytes, v10 123 441 bytes (+8,1 %). Los informes también registran la latencia al primer clic y los intervalos de fotogramas. No se hizo una pasada manual de VoiceOver.

WebKit 27.2 (Playwright 2395) está en `v10-browsers/`. Se ejecuta con `CALA_WEBKIT=…/webkit-2395/pw_run.sh` y el argumento `webkit`. El estado de esta ronda figura en «Ronda de corrección de v10».

## Historial de v9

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

- Se consultaron `spec-bar.md.out` (SB), `spec-tray.md.out` (ST) y los renders 2× de `.claude/worktrees/render-refs/refs-out/`, material histórico externo al repositorio. Los PNG se generan con vistas de producción, datos sintéticos y un fondo neutro. La bienvenida conserva su texto. La captura permanece pendiente fuera de la página. [Respaldo versionado](INVENTORY-v8.md#10-tabla-de-respaldo)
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

## How to build and test

See [HANDOFF.md](HANDOFF.md#build-and-verify-the-prototype) for the current commands and per-suite arguments. Sources live in `src/` (build inputs, including `brief-v9.md` and `native.tsv`); checks live in `tests/`. Run everything from the repo root. `src/build.py` reads `Sources/Cala` (via `git ls-files`) and `archive/v8-index.html`.

```sh
export CALA_PLAYWRIGHT_MODULE=/path/to/node_modules/playwright
export CALA_CHROMIUM_ARGS='["--single-process","--no-zygote"]'   # CALA_WEBKIT=<webkit executable> for WebKit runs

python3 website/design/src/build.py            # writes index.html, i18n/{en,es}.json, src/native-evidence.md
node website/design/src/export-tokens.cjs      # writes tokens.css, tokens.json (needs the new index.html)
node website/design/verify-tokens.cjs          # expect 0 discrepancies

python3 website/design/tests/verify-strings.py
python3 website/design/tests/verify-mutations.py

(cd website/design && python3 -m http.server 8765) &   # then stop it with kill %1
node website/design/tests/matrix.cjs http://localhost:8765/index.html chromium
# suites with the `<url> <chromium|webkit> [screenshot-dir]` form (screenshot directory where supported):
# tests/{v11-hero-frames,v11-preview,v11-tour-widgets,v11-callouts,v11-keys,v11-features,scroll,tour,tour-pace,windows,edges}.cjs
# tests/{v12-autohide,v12-mobile,v12-content,v12-sizes,v12-keys,v12-pacing,v12-widgets,v12-setup,v12-privacy-permissions,v12-zones-demo}.cjs
# performance, v8-parity, baseline and webkit-locked use the arguments listed in HANDOFF.md.
# depth and references are historical checks for the older Tray scene.
```
