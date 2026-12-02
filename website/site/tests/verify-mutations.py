import json
import os
import sys
import tempfile
from pathlib import Path
import subprocess

site = Path(__file__).resolve().parents[1]
design = site.parent / 'design'
script = site / 'out/site.js'
css = design / 'tokens.css'
tokens = design / 'tokens.json'
command = ['node', str(site / 'tests/verify-tokens.cjs'), sys.argv[1]]


def rejects(name, fixtures, clue):
    # Playwright serves the mutant JS to its page only. Export fixtures are disposable copies.
    with tempfile.TemporaryDirectory(prefix='cala-mutation-', dir=os.getenv('CALA_TEST_TMPDIR')) as directory:
        env = os.environ.copy()
        for path, mutant in fixtures.items():
            assert path.read_text() != mutant, path
            target = Path(directory) / path.name
            target.write_text(mutant)
            if path == script:
                env['CALA_MUTANT_SCRIPT'] = str(target)
            else:
                env['CALA_TOKEN_FIXTURES'] = directory
        outcome = subprocess.run(command, text=True, capture_output=True, env=env)
        assert outcome.returncode == 1 and clue in (outcome.stdout + outcome.stderr), (name, outcome.stderr)
        print(f'{name} → rejected ({clue})', flush=True)


source = script.read_text()
assert source.count('previewOpen:50')==source.count('critical:10,attention:25')==1
rejects('Apertura de vista previa 50 → 950 ms',{script:source.replace('previewOpen:50','previewOpen:950')},'previewOpen esperado 50 encontrado 950')
rejects('Cuota crítica 10 → 99',{script:source.replace('critical:10,attention:25','critical:99,attention:25')},'quota-critical esperado 10 encontrado 99')
scheduler='this.nextJoinUpdate = Date.now() + uiTiming.joinRefresh;'
assert source.count(scheduler)==1
rejects('Cadencia de Unirse 15 s → 300 ms',{script:source.replace(scheduler,scheduler.replace('joinRefresh','previewClose'))},'cadencia real de Unirse')
assert source.count('perPx:0.8,')==1
rejects('Velocidad por distancia 0.8 → 0.3',{script:source.replace('perPx:0.8,','perPx:0.3,')},'travel-perPx esperado 0.8')
assert source.count('topSpeed:1,')==1
rejects('Velocidad máxima 1000 → 3000 px/s',{script:source.replace('topSpeed:1,','topSpeed:3,')},'fórmula de recorrido del puntero')
duration='const duration=travelTime(Math.hypot(aim.x-from.x,aim.y-from.y));'
assert source.count(duration)==1
rejects('Duración fija del puntero 400 ms',{script:source.replace(duration,'const duration=400;')},'duración efectiva del puntero')
playback="{duration:total,easing:'linear',fill:'forwards'}"
assert source.count(playback)==1
rejects('Duración del puntero ×2',{script:source.replace(playback,playback.replace('duration:total','duration:total*2'))},'duración efectiva del puntero')
assert source.count("const travelEasing = 'cubic-bezier(.45,0,.25,1)';")==1
rejects('Curva del puntero más brusca',{script:source.replace("const travelEasing = 'cubic-bezier(.45,0,.25,1)';","const travelEasing = 'cubic-bezier(.9,0,.1,1)';")},'curva efectiva del puntero')
for token,bad,clue in [('tabInterval:1000,','tabInterval:450,','ritmo tabInterval'),('glide:1400,','glide:400,','ritmo glide'),
                       ('overlayPause:800,','overlayPause:100,','ritmo overlayPause'),('observe:1400,','observe:500,','ritmo observe'),('observeSurface:1400,','observeSurface:600,','ritmo observeSurface'),('settle:400,','settle:100,','ritmo settle'),
                       ('dragSpeed:450,','dragSpeed:1200,','ritmo dragSpeed'),('targetHold:1000,','targetHold:200,','ritmo targetHold')]:
    assert source.count(token)==1,token
    rejects('Ritmo '+token+' → '+bad,{script:source.replace(token,bad)},clue)
drag='const dragRamp = 0.2, dragPeak = 1/(1-dragRamp);'
assert source.count(drag)==1
rejects('Arrastre con pico sobre 450 px/s',{script:source.replace(drag,'const dragRamp = 0.2, dragPeak = 1;')},'arrastres guiados')
assert source.count('easePeak:2.625,hardCap:0.7')==1
rejects('Tope por tramo 700 → 3000 px/s',{script:source.replace('easePeak:2.625,hardCap:0.7','easePeak:2.625,hardCap:3')},'travel-hardCap esperado 0.7')
rejects('Curva del puntero con pico mayor',{script:source.replace('easePeak:2.625,hardCap:0.7','easePeak:1.5,hardCap:0.8')},'pico de la curva del puntero')
clock='      const elapsed=this.clock()-start;'
assert source.count(clock)==1
rejects('Reloj por fotograma (33 ms por cuadro)',{script:source.replace(clock,'      const elapsed=(this.frames=(this.frames||0)+1)*33;')},'reloj del tour')
gate='    if (icon) this.schedulePreview(icon.dataset.app);'
assert source.count(gate)==1
rejects('Vista previa solo en Barra',{script:source.replace(gate,"    if (icon && this.name === 'taskbar') this.schedulePreview(icon.dataset.app);")},'vista previa por hover · hero')
assert source.count('previewClose:300')==1
rejects('Cierre de vista previa 300 → 1200 ms',{script:source.replace('previewClose:300','previewClose:1200')},'previewClose esperado 300 encontrado 1200')
assert source.count('stay:4000,')==1
rejects('Aviso 4 s → 1,5 s',{script:source.replace('stay:4000,','stay:1500,')},'duración efectiva del aviso')
leave="      if (this.previewApp && !event.relatedTarget?.closest?.('.preview-panel,.bar-app')) {"
assert source.count(leave)==1
rejects('Vista previa abierta a lo largo de la barra',{script:source.replace(leave,"      if (false) {")},'cierre al salir del icono en la barra')
assert source.count('widgetClose:1200')==1
rejects('Panel final abierto 5 s',{script:source.replace('widgetClose:1200','widgetClose:5000')},'cierre del último widget')
for token,bad,clue in [('previewWidth:420,','previewWidth:560,','size-previewWidth esperado 420'),('switcherMaxCard:360,','switcherMaxCard:480,','size-switcherMaxCard esperado 360'),
                       ('minScale:0.42','minScale:0.9','size-minScale esperado 0.42')]:
    assert source.count(token)==1,token
    rejects('Tamaño '+token+' → '+bad,{script:source.replace(token,bad)},clue)
t=json.loads(tokens.read_text())
del t['behavior']['behavior-previewOpen']
stylesheet=css.read_text()
rejects('Omisión simultánea CSS/JSON',{tokens:json.dumps(t,ensure_ascii=False),css:stylesheet.replace('  --behavior-previewOpen: 50;\n','',1)},'falta ficha web previewOpen')
assert script.read_text() == source and css.read_text() == stylesheet
assert 'behavior-previewOpen' in json.loads(tokens.read_text())['behavior']
print('Approved fixtures and deployed script left intact', flush=True)
