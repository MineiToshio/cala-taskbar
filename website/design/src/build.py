from pathlib import Path
import json
import re
import subprocess
import os

here = Path(__file__).resolve().parent
root = here.parents[2]
os.chdir(root)  # repo root: git ls-files and Sources/ paths are repo-relative
design = Path('website/design')
v8 = (design / 'archive/v8-index.html').read_text().splitlines(keepends=True)
snapshot = ''.join(v8)
brief = (here / 'brief-v9.md').read_text()
v8_copy = json.loads(snapshot.split('/* translations */',1)[1].split('/* end translations */',1)[0].split('=',1)[1].strip().rstrip(';'))
entries = {code:{key:value[index] for key,value in v8_copy.items()} for index,code in enumerate(('en','es'))}
backing = {}

def lines(a,b): return ''.join(v8[a-1:b])

def pair(key,en,es):
    entries['en'][key] = en
    entries['es'][key] = es

swift = subprocess.check_output(['git','ls-files','Sources/Cala'],text=True).splitlines()
localized = {}
for file in swift:
    if not file.endswith('.swift'): continue
    source = Path(file).read_text()
    for match in re.finditer(r'(?:\btx|\bcalendarText|\blocalize)\("([^"\n]+)",\s*"([^"\n]+)"',source):
        en,es = match.groups()
        localized.setdefault(en, []).append((es,file,1+source.count('\n',0,match.start())))

def native(key,en,file='',es=None):
    candidates = [item for item in localized.get(en,[]) if not file or item[1].endswith('/' + file.split(':')[0])]
    if es is None and candidates: es = candidates[0][0]
    if es is None: print('MISSING SWIFT:',key,en)
    pair('native.'+key,en,es or en)
    backing[key] = f'{Path(candidates[0][1]).name}:{candidates[0][2]}' if candidates else file or 'Dato de sistema'

for raw in (here/'native.tsv').read_text().splitlines():
    if not raw: continue
    key,en,*rest = raw.split('|')
    native(key,en,*rest)

for key,en,es in [
    ('navWidgets','Widgets','Widgets'),('point','Point at an app in the bar','Señala una app en la barra'),
    ('taskbarTitle','A taskbar on every display','Una barra en cada pantalla'),
    ('switcherTitle','Switch windows with Option + Tab','Cambia de ventana con Opción + Tab'),
    ('zonesTitle','Snap windows into Zones','Encaja ventanas en Zonas'),
    ('trayTitle','Make the tray your own','Organiza tu bandeja'),('replay','Replay','Repetir'),
    ('trySwitcher','Try Option + Tab','Prueba Opción + Tab'),('search','Search','Buscar'),
    ('showZones','Show zones','Mostrar zonas'),('pickZone','Pick a zone','Elegir una zona'),('dropZone','Drop','Soltar'),
    ('everyWidget','See every widget','Ver todos los widgets'),('widgetsTitle','Widgets for your tray','Widgets para tu bandeja'),
    ('inBar','In the bar','En la barra'),('inMore','In More','En Más'),('always','Always there','Siempre presentes'),
    ('needs','Needs:','Necesita:'),('works','Works out of the box','Funciona sin configurar'),
    ('opens','In Cala this opens {name}.','En Cala esto abre {name}.'),
    ('joinExample','In Cala this opens the link from the event.','En Cala esto abre el enlace del evento.'),
    ('themesTitle','Nine themes for your bar','Nueve temas para tu barra'),('calaTheme','Cala theme','Tema de Cala'),
    ('meeting','Review','Revisión'),('window.studio','Studio Journal','Diario del estudio'),
    ('window.library','Component Library','Biblioteca de componentes'),('window.agenda','Design review agenda','Agenda de revisión de diseño'),
    ('window.notesTitle','Notes','Notas'),('window.console','studio-web — zsh','studio-web — zsh'),
    ('tour.preview','Point at an app to see its window previews.','Señala una app para ver las vistas previas de sus ventanas.'),
    ('tour.peek','Point at a preview to see its window come forward.','Señala una vista previa para ver su ventana en primer plano.'),
    ('tour.minimize','Click the active app to minimize its only window.','Haz clic en la app activa para minimizar su única ventana.'),
    ('tour.reopen','Choose the preview to bring the window back.','Elige la vista previa para recuperar la ventana.'),
    ('tour.reorder','Drag an app to change its place on the bar.','Arrastra una app para cambiar su posición en la barra.'),
    ('tour.autohide','Rest the pointer at the bottom edge to bring the bar back.','Deja el puntero en el borde inferior para recuperar la barra.'),
    ('tour.switcher','Hold Option after pressing Option + Tab. Press /, type to search, then release Option.','Mantén Opción después de pulsar Opción + Tab. Pulsa /, escribe para buscar y suelta Opción.'),
    ('tour.zones','Hold Shift while dragging a window and release it over a zone.','Mantén Mayús mientras arrastras una ventana y suéltala sobre una zona.'),
    ('tour.widgets','Open CPU and memory or check your Claude and Codex usage from the tray.','Abre CPU y memoria o consulta tu uso de Claude y Codex desde la bandeja.'),
    ('tour.calendar','Open the clock for upcoming events. Join appears for supported calls from five minutes before the start.','Abre el reloj para ver los próximos eventos. Unirse aparece para llamadas compatibles desde cinco minutos antes.'),
    ('tour.theme','Right-click the bar, open Theme and choose Sunset.','Haz clic derecho en la barra, abre Tema y elige Atardecer.')
]: pair('v9.'+key,en,es)

pair('v10.finderHint','Click Finder to bring Documents forward','Haz clic en Finder para traer Documentos al frente')
pair('v10.dragHint','Now drag it by its title','Ahora arrástrala por su título')
pair('v10.inFront','{window} is in front','{window} está al frente')
pair('v10.desktopVisible','Desktop is visible','El escritorio está visible')
for key,en,es in [
 ('back','Back','Atrás'),('endTour','End tour','Terminar tour'),
 ('yourTurn','Your turn. Try another window.','Te toca. Prueba con otra ventana.'),
 ('startAgain','Start again','Empezar de nuevo'),('allFeatures','See all features ↓','Ver todas las funciones ↓'),
 ('tourFinder','Click Finder to bring Documents forward.','Haz clic en Finder para traer Documentos al frente.'),
 ('tourFallback','Click Documents to bring it forward.','Haz clic en Documentos para traerla al frente.'),
 ('tourSwitch','Hold Option and press Tab to pick a window.','Mantén Opción y pulsa Tab para elegir una ventana.'),
 ('tourZones','Drag Documents with Shift held to snap it into a Zone.','Arrastra Documentos con Mayús pulsada para encajarla en una Zona.'),
 ('tourSnapped','Documents snapped to the right half','Documentos encajó en la mitad derecha')
]: pair('v10.'+key,en,es)
for key,en,es in [
 ('showDemo','Show demo','Ver demostración'),('stopDemo','Stop','Detener'),
 ('releaseOption','Release Option to pick the window','Suelta Opción para elegir la ventana'),
 ('chooseNext','Select the next window','Seleccionar la ventana siguiente'),
 ('zonesOn','Zones is turned on in this example.','Las Zonas están activadas en este ejemplo.'),
 ('zoneNumber','Zone {index}','Zona {index}'),
 ('moveDownloadsBar','Move Downloads to the bar','Mover Descargas a la barra'),
 ('moveDownloadsMore','Move Downloads to More','Mover Descargas a Más')
]: pair('v10.'+key,en,es)
for key,en,es in [
 ('catalogIntro','Each widget opens its own panel from the bar. Choose where the configurable ones appear; the clock always opens Calendar.','Cada widget abre su propio panel desde la barra. Elige dónde aparecen los configurables; el reloj siempre abre el Calendario.'),
 ('allWidgets','All widgets','Todos los widgets'),('groupDay','Your day','Tu día'),('groupDev','Development','Desarrollo'),
 ('groupMac','Your Mac','Tu Mac'),('groupQuick','Quick controls','Controles rápidos'),
 ('placementTitle','Choose where widgets appear','Elige dónde aparecen los widgets'),
 ('placementLead','Keep the ones you use in the bar and the rest in More, or hide them.','Deja en la barra los que usas, el resto en Más, u ocúltalos.'),
 ('calendarLead','The clock opens it. From five minutes before a call with a meeting link and while it’s on, Join appears in the bar; clicking it opens the call.','El reloj lo abre. Desde cinco minutos antes de una llamada con enlace y mientras dura, aparece Unirse en la barra; al pulsarlo se abre la llamada.'),
 ('calendarJoin','Calendar & Join','Calendario y Unirse'),
 ('hiddenExample','Hidden in this example.','Oculto en este ejemplo.'),
 ('showMore','Show in More','Mostrar en Más'),('fullSize','View at full size','Ver a tamaño real'),
 ('seeTray','See all Tray settings','Ver toda la configuración de Bandeja'),
 ('moveDiskMore','Move Disk to More','Mover Disco a Más'),
 ('videoCall','Video call','Videollamada'),
 ('tagMail','Needs a mail account','Necesita una cuenta de correo'),
 ('tagTasks','Google account; not in every build','Cuenta de Google; no en todas las versiones'),
 ('tagProjects','Needs GitHub CLI','Necesita GitHub CLI'),
 ('tagDocker','When Docker is installed','Si Docker está instalado'),
 ('tagBattery','Macs with a battery','Macs con batería'),
 ('tagBrightness','If the display supports it','Si la pantalla lo permite')
]: pair('v10.'+key,en,es)
for key,en,es in [
 ('demoTag','Demo','Demo'),
 ('startTitle','Opens your Mac’s app launcher','Abre el lanzador de apps del Mac'),
 ('startBody','In Cala, Start opens Apps. This demo stays on the page.','En Cala, Inicio abre Apps. Esta demo se queda en la página.'),
 ('opensTitle','Opens {app}','Abre {app}'),
 ('opensBody','In Cala this opens {app} on your Mac.','En Cala, esto abre {app} en tu Mac.'),
 ('joinTitle','Joins the call','Entra a la llamada'),
 ('joinBody','In Cala this opens the meeting link and hides Join for this call.','En Cala, esto abre el enlace de la reunión y oculta Unirse para esta llamada.'),
 ('settingsTitle','Opens {name} settings','Abre los ajustes de {name}'),
 ('clockPrompt','Click the clock to see your calendar and next call','Haz clic en el reloj para ver tu calendario y tu próxima llamada'),
 ('tourWidgets','Your tray opens widgets: your calendar, then CPU and memory.','La bandeja abre widgets: tu calendario y luego CPU y memoria.'),
 ('calendarOpened','Calendar opened','Se abrió Calendario'),
 ('systemOpened','CPU and memory opened','Se abrió CPU y memoria'),
 ('keyOption','Option','Opción'),('keyTab','Tab','Tab'),('keyShift','Shift','Mayús'),
 ('promptOptionTab','Press ⌥ Tab','Pulsa ⌥ Tab'),
 ('promptZones','Hold Shift and drag Documents to a zone','Mantén Mayús y arrastra Documentos a una zona'),
 ('promptZonesTouch','Tap Documents’ title, then a zone','Toca el título de Documentos y luego una zona'),
 ('promptTray','Right-click Downloads → Move to bar','Haz clic derecho en Descargas → Mover a la barra'),
 ('promptTrayTouch','Long-press Downloads → Move to bar','Mantén pulsado Descargas → Mover a la barra'),
 ('taskbarCopy','Point at an app to see its windows, then click the one you want.','Señala una app para ver sus ventanas y haz clic en la que quieras.'),
 ('switcherCopy','Hold Option and press Tab to see your windows as cards. Release to switch.','Mantén Opción y pulsa Tab para ver tus ventanas como tarjetas. Suelta para cambiar.'),
 ('zonesCopy','Pick halves, thirds or your own layout for each display.','Elige mitades, tercios o tu propia distribución para cada pantalla.'),
]: pair('v11.'+key,en,es)
pair('v11.trySafari','Point at Safari to see both windows','Señala Safari para ver sus dos ventanas')
pair('v11.tapSafari','Tap Safari to see both windows','Toca Safari para ver sus dos ventanas')
pair('v10.subtask','Check the empty states','Revisar los estados vacíos')
pair('v9.meeting','Design review','Revisión de diseño')
def brief_pair(key,english_start):
    m = re.search(r'^- EN: "('+re.escape(english_start)+r'[^\n]+)"\n- ES: "([^\n]+)"',brief,re.M)
    assert m,key
    pair('v9.'+key,*m.groups())
for key,start in [('taskbarCopy','Hover over an app to see up to six'),('switcherCopy','See your open windows as cards'),
                  ('zonesCopy','Pick halves, thirds or your own layout'),('trayCopy','Keep what you use in the bar'),
                  ('widgetsCopy','Each one opens its own panel')]:
    brief_pair(key,start)
pair('heroAccent','for your Mac.','para tu Mac.')
pair('v9.always','Clock','Reloj')
pair('v9.conditional','When a meeting is coming up','Cuando se acerca una reunión')
pair('v9.widgetsCopy','Choose which of the 17 configurable widgets to show in the bar or in More. Hide them in Settings → Tray. The clock opens your agenda. Join appears before and during a supported call.','Elige cuáles de los 17 widgets configurables se muestran en la barra o en Más. Ocúltalos en Configuración → Bandeja. El reloj abre tu agenda. Unirse aparece antes de una llamada compatible y mientras está en curso.')
pair('v9.workBlock','Studio afternoon','Tarde de estudio')
pair('v9.portCopy','In Cala this copies the server address.','En Cala esto copia la dirección del servidor.')
pair('v9.measured','In Cala this measures the disk again.','En Cala esto vuelve a medir el disco.')
pair('v9.download-open','In Cala this opens {name}.','En Cala esto abre {name}.')
pair('v9.download-reveal','In Cala this shows {name} in Finder.','En Cala esto muestra {name} en Finder.')
pair('v9.download-folder','In Cala this opens the Downloads folder.','En Cala esto abre la carpeta Descargas.')
pair('v9.refreshed','In Cala this refreshes the readings.','En Cala esto actualiza las lecturas.')
pair('v9.needs','Requires','Requiere')
pair('projectsPrivacy','After setup, Projects can use an existing GitHub CLI sign-in. Vercel and Sentry each use a token saved in the Mac Keychain. Hide Projects in Settings → Tray to pause its background checks. Open Settings → Integrations → GitHub to check GitHub. Open Vercel or Sentry in Integrations to test its connection or disconnect it and remove its token. Opening a provider’s screen can check its connection.','Tras la bienvenida, Proyectos puede usar una sesión de GitHub CLI existente. Vercel y Sentry usan cada uno un token guardado en el Llavero del Mac. Oculta Proyectos en Configuración → Bandeja para pausar sus consultas en segundo plano. Abre Configuración → Integraciones → GitHub para consultar GitHub. Abre Vercel o Sentry en Integraciones para probar su conexión o desconectarlo y eliminar su token. Abrir la ficha de un proveedor puede comprobar su conexión.')
pair('trayShared','System can still read disk space when Disk is hidden. The clock and Join share calendar access. Settings → Integrations → GitHub can check GitHub even when Projects is hidden.','Sistema puede seguir leyendo el espacio del disco con Disco oculto. El reloj y Unirse comparten el acceso a Calendario. Configuración → Integraciones → GitHub puede consultar GitHub aunque Proyectos esté oculto.')
for name,en,es in [
  ('inbox','Inbox','Bandeja de entrada'),('previewDoc','Studio brief.pdf','Studio brief.pdf'),
  ('reading','Reading list','Lista de lectura'),('brief','Studio brief','Notas del estudio'),
  ('schedule','Design notes','Notas de diseño'),('files','Project files','Archivos del proyecto'),
  ('review','Review the layout and collect feedback.','Revisar la distribución y reunir comentarios.')
]: pair('v9.window.'+name,en,es)
pair('demo.next','Next','Siguiente')
pair('normal','Example readings','Lecturas de ejemplo')
widget_ids = 'wifi volume claude-codex system disk docker servers projects mail tasks battery keyboard bluetooth brightness user downloads trash calendar join'.split()
widget_table = brief.split('### 3.1 Full inventory, from code',1)[1].split('### 3.2',1)[0]
for widget,raw in zip(widget_ids,[line for line in widget_table.splitlines() if re.match(r'^\| (?:[1-9][0-9]?|\(19\)) \| ',line)],strict=True):
    fields = [field.strip() for field in raw.strip('|').split('|')]
    if len(fields) != 6: raise ValueError(raw)
    title = re.sub(r' \(panel .*?\)','',fields[1])
    for kind,text in [('name',title),('benefit',fields[3]),('needs',fields[4])]:
        en,es = text.replace('`','').split(' / ',1)
        if en == 'None.': en=es=''
        if widget == 'tasks' and kind == 'needs':
            en = 'A copy of Cala with Google Tasks enabled and a Google account that can use it.'
            es = 'Una copia de Cala con Google Tasks habilitado y una cuenta de Google que pueda usarlo.'
        pair('v9.widget.'+widget+'.'+kind,en,es)

pair('v9.widget.mail.benefit','Read new messages, archive them or move them to the Trash.','Lee los mensajes nuevos, archívalos o muévelos a la Papelera.')
pair('v9.widget.servers.benefit','Open web servers, copy database addresses or stop a service.','Abre servidores web, copia direcciones de bases de datos o detén un servicio.')
pair('v9.widget.projects.benefit','See review requests, failed checks and deployments that need you.','Consulta las solicitudes de revisión, las comprobaciones fallidas y los despliegues que requieren tu atención.')
pair('v9.widget.system.benefit','See which apps use the most CPU, memory and energy, and when a restart could help.','Descubre qué apps consumen más CPU, memoria y energía, y cuándo conviene reiniciar.')

# Keep a self-contained prototype, including when opened directly or archived.
base_css = lines(1,109) + lines(253,297) + lines(1166,1184) + lines(1290,1492) + lines(1502,1507) + lines(1560,1568) + lines(1576,1583) + lines(1589,1593)
base_css = base_css.replace('scroll-padding-top: 20px','scroll-padding-top: 16px')
base_css += '''
  .section { padding-block:var(--section); }
  .site-footer { border-top:1px solid var(--line); padding-block:var(--s5); }
  .copy-status:not(:empty) { position:fixed; z-index:40; right:var(--gutter); bottom:var(--s4); padding:9px var(--s3); background:var(--card); border:1px solid var(--accent); border-radius:var(--r-control); }
  .clipboard-fallback { position:fixed; top:0; left:0; width:1px; height:1px; opacity:0; pointer-events:none; }
  @media (max-width:767px) {
    .header-inner { display:grid; grid-template-columns:1fr auto; min-height:auto; padding-block:var(--s3) var(--s2); gap:var(--s2) var(--s4); }
    .site-nav { grid-row:2; grid-column:1/-1; gap:var(--s5); }
    .site-nav a { min-height:32px; }
  }
  @media (prefers-reduced-motion:reduce) {
    *,*::before,*::after { animation:none !important; transition:none !important; scroll-behavior:auto !important; }
  }
'''
site = (here / 'site.html').read_text()
head = lines(1595,1709)
head = head.replace('      <a href="#install"', '      <a href="#widgets" data-i18n="v9.navWidgets">Widgets</a>\n      <a href="#install"')
head = head.replace('  </defs>\n</svg>', (here/'symbols.svg').read_text()+'  </defs>\n</svg>')
head = re.sub(r'^    <symbol id="i-cursor".*\n','',head,flags=re.M)
foot_html = lines(1960,2175)
for key in ('projectsPrivacy','trayShared'):
    foot_html = re.sub(r'(data-i18n="'+key+r'">).*?(</p>)',lambda m:m[1]+entries['en'][key]+m[2],foot_html)
foot_html = re.sub(r'^.*data-pending-capture="welcome".*\n','',foot_html,flags=re.M)
body = head + site + foot_html + '<p class="sr-only" id="replica-announcement" role="status"></p>\n'
open_code = '''
const languageSelect = document.querySelector('#language');
let language = 'en';
function t(key) {
  if (!Object.hasOwn(strings[language],key)) throw new Error('Missing translation: ' + key);
  return strings[language][key];
}
function translate(root) {
  for (const element of root.querySelectorAll('[data-i18n]')) element.textContent = t(element.dataset.i18n);
  for (const element of root.querySelectorAll('[data-i18n-label]')) element.setAttribute('aria-label',t(element.dataset.i18nLabel));
}
'''
end_code = '''
function setLanguage(code) {
  language = code === 'es' ? 'es' : 'en';
  languageSelect.value = language;
  document.documentElement.lang = language;
  document.title = t('title');
  translate(document);
  for (const link of document.querySelectorAll('[data-install-guide]')) link.href = installGuides[language];
  announce('');
  createPicker();
  applyTheme(theme,false);
  createWidgetList();
  updateWidget(currentWidget);
  renderTraySettings();
  refreshTour();
  refreshFeatureLabels();
  for (const scene of Object.values(displays)) {
    const menu = !scene.nativeMenu.hidden && {
      entries:scene.menuActions,target:scene.menuTarget,
      inMore:Boolean(scene.menuTarget?.closest('.more-grid')),
      focused:scene.nativeMenu.contains(document.activeElement) ? document.activeElement.dataset.menuIndex : null
    };
    const focus=document.activeElement;
    const anchor=focus?.dataset.app || focus?.dataset.face;
    const inBar=anchor && scene.nativeBar.contains(focus);
    scene.switchInput.setAttribute('aria-label',app('typeSearch'));
    scene.renderBar();
    scene.renderWindows();
    if (scene.panelId) scene.renderPanel();
    if (scene.previewApp) scene.preview(scene.previewApp);
    else scene.previewPanel.replaceChildren();
    if (!scene.panelId) scene.flyout.replaceChildren();
    if(menu) {
      let target=menu.target;
      if(menu.target?.dataset.face)target=(menu.inMore?scene.flyout:scene.nativeBar).querySelector(`[data-face="${menu.target.dataset.face}"]`);
      if(menu.target?.dataset.app)target=scene.nativeBar.querySelector(`[data-app="${menu.target.dataset.app}"]`);
      if(menu.target?.classList.contains('bar-spacer'))target=scene.nativeBar.querySelector('.bar-spacer');
      scene.showMenu(null,target,menu.entries);
      if(menu.focused!==null)scene.nativeMenu.querySelector(`[data-menu-index="${menu.focused}"]`)?.focus({preventScroll:true});
    } else if(inBar)scene.nativeBar.querySelector(`[data-app="${anchor}"]:not([hidden]),[data-face="${anchor}"]`)?.focus({preventScroll:true});
    if (scene.switchState) scene.renderSwitcher();
    if (!scene.zoneOverlay.hidden) scene.collapsePicker();
  }
}
setLanguage(preference('cala-website-language') || (navigator.language.toLowerCase().startsWith('es') ? 'es' : 'en'));
languageSelect.addEventListener('change',() => {
  setPreference('cala-website-language',languageSelect.value);
  setLanguage(languageSelect.value);
});
requestAnimationFrame(() => {
  startDisplays();
  refreshFeatureLabels();
  followHash(true);
  const platform = navigator.userAgentData?.platform || navigator.userAgent;
  document.querySelector('[data-mobile-copy]').hidden = /Mac/.test(platform) || !matchMedia('(pointer:coarse)').matches;
});
let copyTimer;
for (const permission of document.querySelectorAll('.lower-switch')) {
  const consequence = document.getElementById(permission.getAttribute('aria-controls')).firstElementChild;
  permission.addEventListener('click', () => {
    const granted = permission.getAttribute('aria-checked') === 'false';
    permission.setAttribute('aria-checked', String(granted));
    consequence.hidden = granted;
    if (permission.getAttribute('aria-labelledby').endsWith('.finder')) {
      finderAllowed = granted;
      for (const scene of Object.values(displays)) if (scene.panelId === 'trash') scene.renderPanel();
    }
  });
}
'''
old_lower = lines(2635,2641) + lines(4293,4355)
script = open_code + (here/'panels.js').read_text() + (here/'scenes.js').read_text() + (here/'tour.js').read_text() + (here/'features.js').read_text() + (here/'widgets.js').read_text() + old_lower.replace('.focus()','.focus({preventScroll:true})') + end_code
used = set(re.findall(r'data-i18n(?:-label)?="([^"]+)"',body))
used |= set(re.findall(r"\bt\(['\"]([\w.-]+)['\"]\)",script))
used |= set(re.findall(r"'(budgetFile|tripFile|receiptsFolder|calaImageFile|invoiceFile|demo\.resume|demo\.pause|files|notes|browser|terminal)'",script))
used |= {key for key in entries['en'] if key.startswith(('native.','theme-','v9.widget.','v9.window.','v10.','v11.'))}
used |= {'demo.window-close','demo.window-minimize','demo.window-maximize','demo.window-restore'}
used |= {'v9.meeting','v9.workBlock'}
used -= {key for key in used if key.startswith('v9.widget.join.') or key=='v9.window.agenda'}
assert not used - set(entries['en']), used-set(entries['en'])
copy = {code:{key:entries[code][key] for key in sorted(used)} for code in entries}
assert '// Rebuild' not in snapshot
output = base_css + (here/'replicas.css').read_text() + '</style>\n' + body + '<script>\n/* translations */\nconst strings = '
output += json.dumps(copy,ensure_ascii=False,indent=2).replace('</','<\\/') + ';\n/* end translations */\n' + script + '\n</script>\n</body>\n</html>\n'
for code,mapping in copy.items():
    (design/'i18n'/f'{code}.json').write_text(json.dumps(mapping,ensure_ascii=False,indent=2)+'\n')
(design/'index.html').write_text('\n'.join(line.rstrip() for line in output.split('\n')))
(here/'native-evidence.md').write_text('\n'.join(f'| `native.{key}` | {entries["en"]["native."+key]} | {entries["es"]["native."+key]} | `{ref}` |' for key,ref in backing.items())+'\n')
print(f'{len(copy["en"])} claves por idioma; {len(backing)} cadenas nativas')
