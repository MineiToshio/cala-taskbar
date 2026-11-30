# Cala · Notas del prototipo v8

Prototipo de Cala 1.5.0 actualizado tras las revisiones de respaldo y de navegador. El alcance parte de la [revisión del inventario](INVENTORY-v8.md#12-cambios-para-el-prototipo). La [v7 aprobada](archive/v7-index.html) conserva el HTML de `c20b3b0`. La versión nueva funciona desde [index.html](index.html) y usa las decisiones provisionales de [INVENTORY-v8.md §8](INVENTORY-v8.md#8-decisiones-para-el-owner).

## Decisiones provisionales

- Hero con barra como entrada, Zonas en la bajada y un encaje guiado después del selector (V8-01, V8-48, V8-101) · pendiente de decisión del owner.
- Cuotas entre las primeras funciones. Servidores locales lidera la tarjeta de desarrollo y Docker queda como detalle (V8-05, V8-108, V8-109) · pendiente de decisión del owner.
- Mail y Google Tasks se explican en Privacidad. La mención de Mail en Funciones queda condicionada a una captura actual. La tarjeta de bandeja menciona que ocultar Correo pausa la sincronización, conforme a V8-105. La tarjeta de Tasks espera confirmar el acceso del build distribuido y el estado de Google (V8-107, V8-110, V8-111) · pendiente de decisión del owner.
- Proyectos tiene una mención secundaria con requisitos en la tarjeta de desarrollo y un flujo en Privacidad. Una escena propia requeriría una captura actual (V8-76, V8-119, V8-120) · pendiente de decisión del owner.
- «Gratis» para la app y «Código disponible» junto a la licencia PolyForm Noncommercial 1.0.0 (V8-40, V8-49, V8-69) · pendiente de decisión del owner.
- El CTA principal lleva a la ficha del DMG en GitHub. Instalación enlaza el script del tag. Terminal muestra una salida rotulada. El aviso de primer arranque es condicional (V8-13, V8-14, V8-43, V8-44) · pendiente de decisión del owner.
- El CTA móvil copia la URL de GitHub. La URL pública y el formato del favicon y la imagen social están por confirmar (V8-45) · pendiente de decisión del owner.
- Privacidad muestra los controles en las tarjetas y deja condiciones de cuenta, credenciales y contexto de informes en Detalles técnicos. El envío de informes se describe condicionado a la copia (V8-22 a V8-33, V8-107, V8-120) · pendiente de decisión del owner.

## Capturas pendientes

Preparar a 2× en EN y ES, en claro y oscuro, con cuentas, eventos y archivos de prueba. Los siguientes marcadores tienen texto localizado y `data-pending-capture`.

| Marcador | Captura y uso |
| --- | --- |
| `desktop` | Barra y escritorio 1.5.0 con apps fijadas y ventanas ficticias. Sirve de referencia para el hero y la tarjeta de temas. Añadir miniaturas aparte si el recorte las vuelve ilegibles (V8-50, V8-55, V8-106) |
| `switcher` | Selector con búsqueda y una ventana minimizada (V8-04, V8-103) |
| `zones` | Diseño visible durante el encaje (V8-101) |
| `zones-editor` | Recorte del editor al dibujar una distribución propia (V8-101, V8-117) |
| `more` | Cuadrícula actual de Más y ajuste de organización de Bandeja (V8-57, V8-105) |
| `system` | CPU, memoria e impacto energético, uso por app y un consejo si aparece (V8-08, V8-46, V8-60, V8-114) |
| `calendar` | Calendario con un evento de prueba y Unirse en la barra (V8-11, V8-12, V8-62, V8-115) |
| `quotas` | Claude y Codex con lecturas, renovación y estimación disponibles. Al mostrar datos, usar «About {percent}% left at reset · quick estimate» / «Quedará aproximadamente un {percent} % al reinicio · estimación rápida» y «Resets {time} · {relative}» / «Se reinicia {time} · {relative}», o «Reset time unavailable» / «Hora de reinicio no disponible» si falta el dato (V8-05 a V8-07, V8-10, V8-59, V8-75) |
| `disk` | Disco de prueba con desglose usado, purgable y libre. Verificar cómo se presenta el espacio disponible (V8-09, V8-61) |
| `welcome` | Elección de módulos, pantalla de permisos y pantalla final «Todo listo» (V8-15, V8-65, V8-102) |
| `servers` | Servidores locales y bases de datos de prueba. La misma captura cubre la tarjeta de desarrollo con Docker y Proyectos como menciones (V8-108, V8-109, V8-119) |

Si se aprueban escenas propias de Docker, Mail, Tasks o Proyectos, preparar sus capturas con datos ficticios. Ilustrar el aviso del DMG solo después de reproducir el primer arranque por versión. Referencias históricas y condiciones en [INVENTORY-v8.md §9](INVENTORY-v8.md#9-capturas-pendientes).

## Trazabilidad y pendientes de verificación

| Área | Respaldo del copy y de la demo |
| --- | --- |
| Hero, barra y pie | V8-01, V8-44, V8-45, V8-47 a V8-55, V8-69, V8-72 a V8-74, V8-80, V8-83, V8-101, V8-103, V8-105, V8-106 |
| Funciones y paneles | V8-02 a V8-12, V8-41, V8-42, V8-46, V8-51 a V8-62, V8-101 a V8-103, V8-105, V8-108, V8-109, V8-113 a V8-115, V8-117, V8-119 |
| Instalación y permisos | V8-13 a V8-21, V8-43, V8-44, V8-47, V8-49, V8-54, V8-58, V8-62 a V8-66, V8-76, V8-78, V8-79, V8-81, V8-82, V8-102, V8-118 |
| Privacidad y FAQ | V8-22 a V8-40, V8-47, V8-49, V8-62, V8-64, V8-67 a V8-71, V8-77, V8-79, V8-82, V8-104, V8-107, V8-116, V8-120 |

- [INVENTORY-v8.md §7](INVENTORY-v8.md#7-contradicciones-de-docs-frente-a-código) registra las contradicciones para corregir después. Esta iteración corrige las cadenas web de actualización, rutas de cuotas, primer inicio y privacidad. Quedan las referencias del README y la ayuda sobre borde, Unirse, destinos de bandeja, icono de estado, Tasks, fases de arranque, Mail, firma y detalle de informes.
- En `docs/setup.md` y `README.md` queda conciliar la comparación por versión y luego build. En `docs/features.md` quedan los tres medidores de Sistema. En ambos README queda acotar la entrega inmediata de Correo a una conexión con IMAP IDLE.
- Verificar el activo publicado de v1.5.0, su firma, su notarización y su primer inicio en instalaciones limpias de macOS 14 y macOS 15 o posterior. Verificar el destino de informes del paquete público y el acceso a Google Tasks con una cuenta fuera de pruebas. Confirmar la URL de producción y los derivados del icono.
- Completar la auditoría de contraste en los nueve temas y la navegación con VoiceOver. Probar los tamaños de 360 × 740 y 390 × 844 de la lista de accesibilidad con tacto real y zoom.
- Cuotas muestra «Sin estimación por ahora» por proveedor. El formato con lecturas se comprueba con datos inyectados. Sistema y Disco esperan capturas para completar estados y accesos. Más conserva el arrastre y su alternativa de teclado y tacto. Queda cotejar el ajuste de ubicación y ocultación con la captura. La mejora del menú contextual de Más corresponde a v1.5.0. La demo permite mover u ocultar un elemento y cierra el panel cuando queda vacío (V8-121).
- V8-107 y R09 ya distinguen la credencial de renovación de Tasks en el Llavero y la temporal de acceso en memoria. Las correcciones de la reauditoría se apoyan en filas existentes del inventario.

## Verificación del prototipo

La prueba reproducible está incluida al final de este documento. Lee los archivos del proyecto, acepta la URL local como parámetro y no usa el scratchpad ni datos de cuentas reales.

Comando del entorno de revisión en este Mac con Chromium Headless Shell 1255. Ejecutarlo desde la raíz del repositorio.

```sh
CALA_PLAYWRIGHT_MODULE=/Users/sergio/.npm/_npx/9833c18b2d85bc59/node_modules/playwright CALA_CHROMIUM_ARGS='["--single-process","--no-zygote"]' node website/design/verify-tokens.cjs
```

Para reproducir desde otra instalación, instalar la misma versión de Playwright en un directorio temporal. Los argumentos adicionales de Chromium se usaron en el sandbox del Mac. En un entorno normal se pueden omitir.

```sh
cala_qa_deps=$(mktemp -d)
npm install --prefix "$cala_qa_deps" --no-audit --no-fund --no-package-lock playwright@1.66.0-alpha-2026-11-18
export PLAYWRIGHT_BROWSERS_PATH="$cala_qa_deps/chromium"
node "$cala_qa_deps/node_modules/playwright/cli.js" install chromium --only-shell
export CALA_PLAYWRIGHT_MODULE="$cala_qa_deps/node_modules/playwright"
node website/design/verify-tokens.cjs
```

En un segundo Terminal, servir el prototipo desde la raíz. Si el puerto está ocupado, elegir uno libre y ajustar la URL del comando siguiente.

```sh
python3 -m http.server 8765 --bind 127.0.0.1 --directory website/design
```

Ejecutar la prueba en el Terminal con Playwright configurado. Detener el servidor con Ctrl+C al terminar.

```sh
awk '/^<!-- BEGIN CALA V8 QA -->$/ { take=1; next }
     /^<!-- END CALA V8 QA -->$/ { exit }
     take && !/^```/ { print }' website/design/NOTES.md |
  node - http://127.0.0.1:8765/index.html
```

La prueba verifica EN, ES y el catálogo incrustado, claves usadas, copy auditado y el archivo v7. Abre ocho combinaciones de 1440 y 375 px, claro y oscuro, EN y ES. Inyecta ventanas Mail y Word, un mapa de teclado no estadounidense, reloj, ventanas de cuota por proveedor y recuentos de Papelera. Reproduce el descarte y vencimiento de Unirse, el menú de Más y el fallo de ambos métodos de copia. A 1280 px comprueba que la vista previa deja pulsar Pausa y Cerrar. Queda probar Opción con un teclado físico de Mac y distintas distribuciones.

Resultado de la reauditoría: la instalación temporal de Playwright y Chromium ejecutó esta prueba directamente desde NOTES. Las ocho combinaciones pasaron con cero errores de consola y cero desbordamiento a 375 px. Hay 346 claves activas y la revisión de tokens dio cero discrepancias.

La reauditoría final pasó la misma matriz con tres reproducciones añadidas. Se probó «/» con y sin Mayús, el retorno tras mover los siete elementos a la barra y el ajuste de Brillo con flechas tras abrir con Intro.

## Resolución de los hallazgos

| Hallazgo | Resultado |
| --- | --- |
| B1 | Corregido. Solo va al Llavero la credencial de renovación. Se distinguen memoria, inicio de sesión, renovación y revocación. |
| S1 | Corregido. El menú y los clics de barra solo afectan al botón de barra. La agenda conserva su enlace. |
| S2 | Corregido. Las dos agendas muestran el estado vacío al vencer. El recorrido crea otra cita y restaura la anterior. |
| S3 | Corregido. Permisos identifica las muestras independientes y la excepción de Finder. |
| S4 | Corregido. Papelera distingue sin permiso, cero, singular, plural y recuento pendiente. |
| S5 | Corregido en la reauditoría. Cada proveedor admite varias ventanas por ID. La duración y el título son propios de la lectura. La diaria queda sin pronóstico. |
| S6 | Corregido. El tiempo restante conserva los días, horas, minutos y segundos completos según la duración. |
| S7 | Corregido. La narración indica que faltan las capturas y se retiró el pie que daba a entender que había lecturas. |
| S8 | Corregido en la reauditoría. La apertura con `/` y la escritura con Opción consultan la distribución. También acepta el carácter lógico `/` con o sin Mayús, aunque el mapa base indique otro carácter. Se probó con un mapa alternativo y una tecla muerta. Sin mapa se ofrece la búsqueda normal. |
| S9 | Corregido. Los avisos indican la preferencia de Proyectos, los PR propios, la rama predeterminada y los despliegues fallidos de Vercel. |
| S10 | Corregido. El texto atribuye al CLI la conexión con GitHub y conserva los destinos verificados de Vercel y Sentry. |
| S11 | Corregido. Código disponible, cuenta y primer inicio van en filas de texto. |
| S12 | Corregido. El fallo de copia mantiene la URL completa seleccionada en un campo de solo lectura. |
| S13 | Corregido. La descripción indica que fijar y arrastrar son funciones de Cala. El recorrido indica el movimiento de Notas. |
| S14 | Corregido. Terminal muestra un nombre de DMG de ejemplo y el enlace al script. |
| S15 | Corregido. El texto condiciona el tiempo en marcha y distingue servidores web y bases de datos. |
| N1 | Corregido. Cuotas y Sistema coinciden entre el hero y sus tarjetas, Correo usa su rótulo y Disco indica que falta captura. |
| N2 | Corregido. Proyectos deja un resumen y requisitos visibles y lleva límites y avisos a un desplegable. |
| N3 | Corregido. El DMG se identifica por extensión y la guía de primer inicio apunta a las líneas 72–78 del tag. |
| N4 | Corregido en la reauditoría. Ocultar el Dock vuelve a quedar condicionado a elegir la barra. Abrir al iniciar sesión se explica por separado. |
| N5 | Corregido. Diseño y exports reflejan v8, los umbrales de disponible y las escenas actuales. |
| N6 | Corregido en la reauditoría. La prueba viaja en este documento y acepta una URL por parámetro. La instalación de Playwright está documentada. |
| N7 | Corregido. Diseño recoge los estados y roles de cuotas, Sistema y Disco. El estado deshabilitado usa colores existentes. |
| N8 | Corregido. Los tres destinos de la agenda son explícitos. |
| N9 | Corregido. Los marcadores incluyen permisos de bienvenida y el recorte del editor de Zonas. |
| Visual 1 | Corregido. Pasos del DMG en dos columnas, con aprobación debajo del paso de copia. |
| Visual 2 | Corregido. Los párrafos de bienvenida tienen espacio entre sí. |
| Visual 3 | Corregido. El enlace al script queda dentro del bloque del DMG. |
| Visual 4 | Corregido. Diseño explica el tratamiento dentro y fuera de una escena. |
| Visual 5 | Corregido. Cuotas y Sistema coinciden entre el hero y las tarjetas en ambos idiomas. |
| Visual 6 | Corregido. Los títulos de miniaturas usan una sola línea y puntos suspensivos cuando hace falta. |
| Visual 7 | Corregido. Pausa y Cerrar quedan por encima de la vista previa durante el recorrido. |
| Visual 8 | Corregido. Se conserva el efecto de ocultar Correo, respaldado por V8-105, y se documenta en las decisiones. |


### Hallazgos de la reauditoría

| Hallazgo | Resultado |
| --- | --- |
| A1 | Corregido. Proyectos exige activar sus avisos y conceder el permiso de macOS (V8-76, V8-119). |
| A2 | Corregido. El resumen nombra solicitudes de revisión. Privacidad incluye los PR propios y los que se pidió revisar en ambos idiomas (V8-119, V8-120). |
| A3 | Corregido. Con el panel abierto, el instante de reinicio cambia el cupo a 100 % y muestra «Reiniciándose…» (V8-59, V8-75). |
| A4 | Corregido. Se limita y redondea la estimación como en Cala. Al 10 % o menos se muestra uso alto en vez de un número (V8-06, V8-75). |
| A5 | Corregido. Clic secundario, Mayús+F10 y Opciones abren las acciones de un elemento en Más. Descartarlas conserva el panel. Mover u ocultar el último elemento lo cierra (V8-57, V8-121). |
| A6 | Corregido. El recorrido repone la cita si vence antes de enseñar Unirse y restaura la original al salir (V8-74). |
| A7 | Corregido. Al vencer la cita, el foco pasa al mensaje vacío de la agenda o al reloj (V8-50, V8-62, V8-72). |
| A8 | Corregido. Esc devuelve el foco al control que abrió el menú. El reloj recibe el foco cuando la cita ya venció (V8-50, V8-62, V8-72). |
| A9 | Corregido. Diseño documenta el orden de términos y explicaciones, la rejilla desde 711 px y los títulos vigentes (V8-34–36, V8-59, V8-60, V8-69). |
| Español | Corregido. `SettingsWindow.swift:254` del tag v1.5.0 llama «Configuración» a la interfaz de Cala. «Ajustes del Sistema» se conserva para macOS. |
| Bienvenida a 375 px | Corregido. El título bajo el marcador usa el espacio estándar `--s2`. |

### Reauditoría final

| Hallazgo | Resultado |
| --- | --- |
| S8 · Mayús y `/` | Corregido. El selector abre con el carácter lógico `/` con o sin Mayús, o con la tecla que el mapa asigna a `/`. Una tecla física Slash asignada a «-» conserva esa asignación (V8-04, V8-103). |
| Retorno a Más | Corregido. «Mover a Más» está disponible en los elementos trasladados mediante clic secundario o Mayús+F10. Devolver el primero rehabilita el botón Más (V8-105, V8-121). |
| Foco de Brillo | Corregido. Al abrir Brillo desde la barra con Intro, el foco entra al deslizador. Esc lo devuelve al botón de Brillo (V8-50, V8-54, V8-72). |

<details>
<summary>Código de la prueba reproducible</summary>

<!-- BEGIN CALA V8 QA -->
```javascript
const assert = require('node:assert/strict');
const fs = require('node:fs');
const {execFileSync} = require('node:child_process');
const {chromium} = require(process.env.CALA_PLAYWRIGHT_MODULE || 'playwright');
const url = new URL(process.argv[2]);
const design = 'website/design/';
const html = fs.readFileSync(design+'index.html','utf8');
const [markup,rest] = html.split('/* translations */');
const [dictionary,code] = rest.split('/* end translations */');
const embedded = JSON.parse(dictionary.slice(dictionary.indexOf('{'),dictionary.lastIndexOf('}')+1));
const en = JSON.parse(fs.readFileSync(design+'i18n/en.json','utf8'));
const es = JSON.parse(fs.readFileSync(design+'i18n/es.json','utf8'));
assert.deepEqual(Object.keys(en).sort(),Object.keys(es).sort());
assert.deepEqual(embedded,Object.fromEntries(Object.keys(en).map(k=>[k,[en[k],es[k]]])));
const staticKeys = new Set([...markup.matchAll(/data-i18n(?:-label)?="([^"]+)"/g)].map(m=>m[1]));
const controls = [...markup.matchAll(/data-calendar-destination="([^"]+)"/g)].map(m=>m[1]);
const guide = code.split('const guideSteps = [')[1].split('let tourSnapshot')[0];
const steps = [...guide.matchAll(/\['([a-z-]+)',\(\) =>/g)].map(m=>m[1]).concat('usage','system','disk');
const literal = [...code.matchAll(/['"]([a-zA-Z][\w.-]*)['"]/g)].map(m=>m[1]).filter(k=>Object.hasOwn(en,k));
const used = new Set([...staticKeys,...controls,...literal,...steps.map(k=>'demo.tour-'+k),
  ...['close','minimize','maximize','restore'].map(k=>'demo.window-'+k)]);
assert.deepEqual([...used].sort(),Object.keys(en).sort());
assert.doesNotMatch(html,/curl\s+-fsSL|terminal-command|data-remaining|Claude Max|Codex Plus|Open Anyway|Apple Developer ID|credentials to access and renew the session|credenciales de acceso y renovación/);
assert.match(es.tasksNetwork,/La credencial temporal de acceso queda en memoria\. La de renovación se guarda/);
assert.match(es.projectsPrivacy,/Abrir la configuración de Proyectos/);
assert.doesNotMatch(es.projectsPrivacy,/ajustes/i);
assert.match(es.barDisplayCopy,/Si eliges la barra, la bienvenida también te permite ocultar el Dock/);
assert.match(en.projectsDetails,/turn on Projects alerts and allow notifications in macOS/);
assert.match(es.projectsDetails,/activas los avisos de Proyectos y permites las notificaciones en macOS/);
assert.match(en.projectsNetwork,/authored or were asked to review/);
assert.match(es.projectsNetwork,/creaste o que te pidieron revisar/);

const archive = fs.readFileSync(design+'archive/v7-index.html');
assert.deepEqual(archive,execFileSync('git',['show','c20b3b0:'+design+'index.html']));
const archiveHTML = archive.toString().split('<script>',1)[0];
const archiveIds = new Set([...archiveHTML.matchAll(/\bid="([^"]+)"/g)].map(m=>m[1]));
const refs = new Set([...archiveHTML.matchAll(/(?:href|src)="(#[^"]+)"/g)].map(m=>m[1].slice(1)));
assert.equal([...refs].filter(id=>!archiveIds.has(id)).length,0);
console.log('i18n: '+used.size+' claves, '+staticKeys.size+' de marcado; 0 faltantes o sin uso. Copy auditado y archivo v7 válidos.');

(async()=>{
  const browser = await chromium.launch({args:JSON.parse(process.env.CALA_CHROMIUM_ARGS || '[]')});
  try {
    const page = await browser.newPage({reducedMotion:'reduce'});
    const errors = [];
    page.on('pageerror',error=>errors.push(error.message));
    page.on('console',message=>{ if (message.type()==='error') errors.push(message.text()); });
    page.on('response',response=>{ if (response.status()>=400) errors.push(response.url()+' '+response.status()); });
    const $ = selector=>page.locator(selector);
    const tray = name=>$('[data-tray="'+name+'"]');
    const panel = '#demo-popover ';
    const action = name=>$(panel+'[data-panel-action="'+name+'"]');
    const active = selector=>page.evaluate(selector=>document.activeElement.matches(selector),selector);
    const clock = year=>page.clock.setFixedTime(new Date(year)).then(()=>page.evaluate(()=>updateClock()));
    const initial = Date.parse('2026-11-30T12:00:00Z');
    const join = $('[data-demo-bar-join]');
    const switcher = $('#switcher-open');
    const search = $('[data-switcher-search]');
    const featureEvent = $('#feature-calendar [data-example-event]');
    async function load(width,colorScheme,lang) {
      await page.setViewportSize({width,height:width===375?812:900});
      await page.emulateMedia({colorScheme,reducedMotion:'reduce'});
      await page.clock.setFixedTime(new Date(initial));
      await page.goto(url.href);
      await $('#language').selectOption(lang);
    }
    async function optionSearch(layout) {
      await page.keyboard.down('Alt');
      await page.keyboard.press('Tab');
      await page.evaluate(entries=>{ switcherKeyboardLayout=entries ? new Map(entries) : null; },layout);
    }
    async function glyph(code,key='∑',shiftKey=false) {
      await page.evaluate(([code,key,shiftKey])=>document.activeElement.dispatchEvent(
        new KeyboardEvent('keydown',{key,code,shiftKey,altKey:true,bubbles:true,cancelable:true})),[code,key,shiftKey]);
    }

    for (const width of [1440,375]) for (const scheme of ['light','dark']) for (const lang of ['en','es']) {
      const msg = lang==='en' ? en : es;
      await load(width,scheme,lang);
      assert.equal(await $('html').getAttribute('lang'),lang);
      assert.equal(await page.evaluate(()=>getComputedStyle(document.documentElement).colorScheme),scheme);
      assert.equal(await page.evaluate(()=>document.documentElement.scrollWidth),width);
      assert.equal(await $('[data-i18n="heroLead"]').textContent(),msg.heroLead);
      assert.equal(await $('main [data-pending-capture]').count(),11);
      const gap = await $('.lower-dmg-steps .pending-capture + h4').evaluate(node=>parseFloat(getComputedStyle(node).marginTop));
      assert.ok(gap>0);

      // S8: physical positions from a non-US map, Alt-modified keystrokes and no-map input.
      await page.evaluate(()=>{
        Object.defineProperty(navigator,'keyboard',{configurable:true,value:undefined});
        strings['hero.why']=['Mail','Mail'];
        strings['hero.feature-title']=['Word','Word'];
      });
      const layout=[['KeyQ','/'],['Slash','-'],['Quote','\u0301'],...Array.from('MAILWORDX',ch=>['Key'+ch,ch.toLowerCase()])];
      await optionSearch(layout);
      await glyph('Slash');
      assert.ok(await search.isHidden());
      await glyph('KeyQ');
      assert.ok(await search.isVisible());
      await glyph('Quote','Dead');
      assert.equal(await search.inputValue(),'');
      for (const ch of 'MAIL') await glyph('Key'+ch);
      assert.equal(await search.inputValue(),'mail');
      assert.equal(await $(panel+'[data-choose-app="notes"]').count(),1);
      await search.fill('');
      for (const ch of 'WORD') await glyph('Key'+ch);
      assert.equal(await search.inputValue(),'word');
      await page.keyboard.press('ArrowLeft');
      assert.ok(await active(panel+'[data-choose-app="files"]'));
      await page.keyboard.up('Alt');
      assert.ok(await $('#demo-popover').isHidden());
      await optionSearch(layout);
      await glyph('KeyQ');
      await glyph('KeyX');
      assert.equal(await $(panel+'.demo-window-empty').textContent(),msg.switcherNoMatches);
      await page.keyboard.up('Alt');
      assert.ok(await $('#demo-popover').isHidden());
      for (const shiftKey of [true,false]) {
        await optionSearch([...layout,['Digit7','7']]);
        await glyph('Digit7','/',shiftKey);
        assert.ok(await search.isVisible());
        await page.keyboard.press('Escape');
        await page.keyboard.press('Escape');
        await page.keyboard.up('Alt');
      }
      await optionSearch(null);
      await glyph('KeyQ','å');
      assert.ok(await search.isHidden());
      assert.equal(await $('[data-switcher-layout-hint]').textContent(),msg.switcherLayoutHint);
      await action('switcher-search').click();
      await page.keyboard.up('Alt');
      await search.pressSequentially('Word');
      assert.equal(await search.inputValue(),'Word');
      await page.keyboard.press('Escape');
      assert.ok(await search.isHidden());
      await page.keyboard.press('Escape');
      assert.ok(await $('#demo-popover').isHidden());

      // S1/S2/S3/A7/A8: distinct Join surfaces, named focus destinations and sample permissions.
      const clockButton = '[data-tray="calendar"]';
      await join.press('Shift+F10');
      await page.keyboard.press('Escape');
      assert.ok(await active('[data-demo-bar-join]'));
      await tray('join-options').click();
      await action('hide-join').focus();
      await page.keyboard.press('Escape');
      assert.ok(await active('[data-tray="join-options"]'));
      await join.click({button:'right'});
      await action('hide-join').click();
      assert.ok(await join.isHidden());
      await tray('calendar').click();
      assert.ok(await action('join-call').isVisible());
      const previous = await page.evaluate(()=>+exampleMeeting.end);
      const range = await $(panel+'[data-example-event-time]').textContent();
      assert.equal(range,await $('#feature-calendar [data-example-event-time]').textContent());
      await action('join-call').focus();
      await clock(previous+2);
      assert.ok(await active(panel+'[data-calendar-empty]'));
      assert.ok(await featureEvent.isHidden());
      await page.keyboard.press('Tab');
      assert.ok(await active(panel+'[data-calendar-destination="openCalendarDemo"]'));
      await page.keyboard.press('Escape');
      await page.evaluate(()=>{ barJoinDismissed=false; });
      await clock(initial);
      await tray('calendar').click();
      for (const key of ['openCalendarDemo','configureCalendarDemo','notificationSettingsDemo']) {
        await $(panel+'[data-calendar-destination="'+key+'"]').click();
        assert.equal(await $(panel+'[data-calendar-feedback]').textContent(),msg[key]);
      }
      await action('join-call').click();
      assert.ok(await join.isVisible());
      await join.focus();
      await clock(previous+2);
      assert.ok(await active(clockButton));
      await clock(initial);
      await tray('join-options').focus();
      await clock(previous+2);
      assert.ok(await active(clockButton));
      await clock(initial);
      await join.press('Shift+F10');
      await clock(previous+2);
      assert.ok(await active(clockButton));
      await clock(initial);
      await join.click();
      assert.ok(await join.isHidden());
      assert.ok(await action('join-call').isVisible());
      for(const key of ['calendar','location','bluetooth','record','access']) {
        const control=$('[aria-labelledby="lower.permission.'+key+'"]');
        await control.click();
        assert.equal(await control.getAttribute('aria-checked'),'false');
      }
      assert.equal(await $('[data-i18n="lower.permissionHint"]').textContent(),msg['lower.permissionHint']);
      assert.ok(await featureEvent.isVisible());
      await tray('wifi').click();
      assert.equal(await $(panel+'[data-i18n="homeNet"]').textContent(),msg.homeNet);

      // S4 and A5: explicit sample counts and contextual placement of More items.
      const picker = $('[data-more-order]');
      const finder = $('[aria-labelledby="lower.permission.finder"]');
      await finder.click();
      async function trash(expected) {
        await tray('more').click();
        await action('more-trash').click();
        assert.equal(await $(panel+'.panel-item').textContent(),expected);
        await page.keyboard.press('Escape');
      }
      await trash(msg.trashNeedsPermission);
      await finder.click();
      for (const [count,key] of [[0,'trashEmpty'],[1,'trashItemCount'],[2,'trashItemsCount'],[null,'trashChecking']]) {
        await page.evaluate(count=>{trashExampleCount=count;},count);
        await trash(msg[key].replace('{count}',count));
      }
      await tray('more').click();
      await action('more-bluetooth').click();
      assert.equal(await $(panel+'[data-i18n="headphones"]').textContent(),msg.headphones);
      await action('back').click();
      await action('more-keyboard').click({button:'right'});
      assert.equal(await action('more-keyboard').getAttribute('aria-expanded'),'true');
      await page.keyboard.press('Escape');
      assert.ok(await $(panel+'[data-more-context]').isHidden());
      assert.ok(await action('more-keyboard').isVisible());
      await action('more-keyboard').press('Shift+F10');
      await action('more-to-bar').click();
      assert.ok(await $('[data-moved-tray] [data-tray="keyboard"]').isVisible());
      assert.equal(await action('more-keyboard').count(),0);
      while (await picker.isVisible()) {
        await action('more-options').click();
        await action('more-to-bar').click();
      }
      const moved = $('[data-moved-tray] button');
      assert.equal(await moved.count(),7);
      assert.ok(await $('#demo-popover').isHidden());
      assert.ok(await tray('more').isDisabled());

      const brightness = tray('brightness');
      const slider = $(panel+'[data-demo-range="brightness"]');
      await brightness.press('Enter');
      assert.ok(await active(panel+'[data-demo-range="brightness"]'));
      const value = Number(await slider.inputValue());
      await slider.press('ArrowRight');
      assert.equal(Number(await slider.inputValue()),value+1);
      await page.keyboard.press('Escape');
      assert.ok(await active('[data-moved-tray] [data-tray="brightness"]'));

      await brightness.scrollIntoViewIfNeeded();
      await brightness.click({button:'right'});
      assert.equal(await action('move-to-more').textContent(),msg.moreMoveBack);
      await action('move-to-more').click();
      assert.equal(await brightness.count(),0);
      assert.ok(await tray('more').isEnabled());
      await tray('more').click();
      assert.ok(await action('more-brightness').isVisible());
      await action('more-options').click();
      await action('more-hide').click();
      assert.ok(await $('#demo-popover').isHidden());
      assert.ok(await tray('more').isDisabled());

      await tray('keyboard').press('Shift+F10');
      assert.ok(await active(panel+'[data-panel-action="move-to-more"]'));
      await page.keyboard.press('Enter');
      assert.ok(await tray('more').isEnabled());
      await tray('more').click();
      assert.ok(await action('more-keyboard').isVisible());
      await tray('more').click();

      // S5/S6/A3/A4: two windows of one provider, daily, stale, resets and native quick estimate limits.
      await tray('usage').click();
      assert.equal(await $(panel+'[data-quota-window]').count(),0);
      assert.match(await $(panel+'[data-quota-provider="Claude"]').textContent(),new RegExp(msg.quotaNoEstimate));
      await page.evaluate(now=>{
        const forecast={observedAt:new Date(now-1000),validUntil:new Date(now+60_000),expectedUsed:85};
        const sample={resetAt:new Date(now+61*60_000),used:66,forecast};
        quotaSamples.set('Claude',new Map([
          ['session',{...sample,durationSeconds:18_000}],
          ['weekly',{...sample,durationSeconds:604_800}],
          ['daily',{...sample,durationSeconds:86_400}]
        ]));
        renderPopover();
      },initial);
      const quota = (id,attr)=>$(panel+'[data-quota-window="'+id+'"] '+attr);
      const pace = id=>quota(id,'[data-quota-pace]');
      const getReset = id=>quota(id,'[data-quota-reset]');
      assert.equal(await $(panel+'[data-quota-window]').count(),3);
      assert.equal(await $(panel+'[data-quota-window="daily"]').getAttribute('aria-label'),'Claude · '+msg.quotaDaily);
      assert.equal(await pace('daily').textContent(),msg.quotaNoEstimate);
      assert.equal(await pace('session').textContent(),msg['lower.paceOkay'].replace('{percent}','15'));
      await page.evaluate(()=>{
        const sample=quotaSamples.get('Claude').get('session');
        sample.forecast.expectedUsed=90;
        renderQuotaSample(popover,new Date());
      });
      assert.equal(await pace('session').textContent(),msg.quotaHighUse);
      for (const [delay,display] of [[1000,'1 s'],[3540000,'59 min'],[3660000,'1 h 1 min'],[184320000,'2 d 3 h 12 min']]) {
        await page.evaluate(([now,delay])=>{
          quotaSamples.get('Claude').get('weekly').resetAt=new Date(now+delay);
          renderQuotaSample(popover,new Date(now));
        },[initial,delay]);
        assert.ok((await getReset('weekly').textContent()).endsWith(msg.quotaRelative.replace('{duration}',display)));
      }
      await page.evaluate(()=>{
        const sample=quotaSamples.get('Claude').get('session');
        sample.forecast.expectedUsed=95;
        sample.resetAt=new Date(+new Date()+1_000);
        updateClock();
      });
      assert.equal(await pace('session').textContent(),msg.quotaHighUse);
      assert.equal(await quota('session','[data-quota-remaining]').textContent(),msg.quotaRemaining.replace('{percent}','34'));
      await clock(initial+1_001);
      assert.equal(await getReset('session').textContent(),msg.quotaResetting);
      assert.equal(await quota('session','[data-quota-remaining]').textContent(),msg.quotaRemaining.replace('{percent}','100'));
      await clock(initial+60_001);
      assert.equal(await pace('weekly').textContent(),msg.quotaNoEstimate);
      await page.keyboard.press('Escape');

      // A6: expire a running guide, then demonstrate Join and restore the previous sample.
      await $('#tour-start').click();
      for (let i=0;i<13;i++) await $('#tour-next').click();
      const endOfGuideSample = await page.evaluate(()=>+exampleMeeting.end);
      await clock(endOfGuideSample+2);
      assert.ok(await join.isHidden());
      await $('#tour-next').click();
      assert.ok(await $(panel+'#demo-meeting').isVisible());
      await $('#tour-next').click();
      await $('#tour-next').click();
      assert.equal(await page.evaluate(()=>+exampleMeeting.end),previous);
      assert.ok(await featureEvent.isHidden());

      // S12: force Clipboard API and execCommand to fail, then manually copy or close.
      if(width===375) {
        await page.evaluate(()=>{
          Object.defineProperty(navigator,'clipboard',{configurable:true,value:{writeText:async()=>{throw new Error('denied');}}});
          document.execCommand=()=>false;
        });
        const copy=$('[data-copy="#repo-link"]');
        const field=$('#manual-github-url');
        await copy.click();
        assert.ok(await field.evaluate(input=>input.readOnly&&input.selectionStart===0&&input.selectionEnd===input.value.length));
        assert.equal(await field.inputValue(),'https://github.com/MineiToshio/cala-taskbar');
        assert.equal(await page.evaluate(()=>document.documentElement.scrollWidth),width);
        await $('[data-close-copy]').click();
        assert.ok(await active('[data-copy="#repo-link"]'));
        await copy.click();
        await field.dispatchEvent('copy');
        await field.waitFor({state:'hidden'});
      }
      assert.deepEqual(errors,[]);
      console.log(width+'px '+scheme+' '+lang.toUpperCase()+' → 0 errores, sin desbordamiento, reproducciones OK');
    }

    await load(1280,'light','en');
    await page.emulateMedia({reducedMotion:'no-preference'});
    await page.evaluate(()=>{startTour();advanceTour();advanceTour();});
    await $(panel+'.preview-card').waitFor();
    assert.ok(await $('#tour-pause,#tour-stop').evaluateAll(nodes=>nodes.every(node=>{
      const rect=node.getBoundingClientRect();
      return node.contains(document.elementFromPoint(rect.x+rect.width/2,rect.y+rect.height/2));
    })));
    await page.goto(new URL('archive/v7-index.html',url).href);
    await $('#language').selectOption('es');
    assert.equal(await $('html').getAttribute('lang'),'es');
    assert.deepEqual(errors,[]);
    console.log('1280px: Pausa y Cerrar accesibles; archivo v7 abre y traduce sin errores.');
  } finally { await browser.close(); }
})().catch(error=>{ console.error(error.stack); process.exitCode=1; });
```
<!-- END CALA V8 QA -->

</details>
