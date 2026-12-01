import json
from pathlib import Path
import subprocess

design = Path(__file__).resolve().parents[1]
html=design/'index.html'
css=design/'tokens.css'
tokens=design/'tokens.json'
command=['node',str(design/'verify-tokens.cjs')]

def rejects(name, fixtures, clue):
    original={path:path.read_bytes() for path in fixtures}
    try:
        for path, mutant in fixtures.items():
            assert path.read_bytes().decode()!=mutant
            path.write_text(mutant)
        outcome=subprocess.run(command,text=True,capture_output=True)
        assert outcome.returncode==1 and clue in (outcome.stdout+outcome.stderr), outcome.stderr
        finding=next(line.strip(" +',") for line in outcome.stderr.splitlines() if clue in line)
        print(name+' → exit 1 · '+finding,flush=True)
    finally:
        for path, data in original.items(): path.write_bytes(data)
    assert all(path.read_bytes()==data for path,data in original.items())

source=html.read_text()
assert source.count('previewOpen:50')==source.count('critical:10,attention:25')==1
rejects('Peek 50 → 950 ms',{html:source.replace('previewOpen:50','previewOpen:950')},'previewOpen esperado 50 encontrado 950')
rejects('Cuota crítica 10 → 99',{html:source.replace('critical:10,attention:25','critical:99,attention:25')},'quota-critical esperado 10 encontrado 99')
scheduler='this.nextJoinUpdate = Date.now() + uiTiming.joinRefresh;'
assert source.count(scheduler)==1
rejects('Cadencia de Unirse 15 s → 300 ms',{html:source.replace(scheduler,scheduler.replace('joinRefresh','previewClose'))},'cadencia real de Unirse')
assert source.count('perPx:0.8,')==1
rejects('Velocidad por distancia 0.8 → 0.3',{html:source.replace('perPx:0.8,','perPx:0.3,')},'travel-perPx esperado 0.8')
assert source.count('topSpeed:1,')==1
rejects('Velocidad máxima 1000 → 3000 px/s',{html:source.replace('topSpeed:1,','topSpeed:3,')},'fórmula de recorrido del puntero')
duration='const duration=travelTime(Math.hypot(aim.x-from.x,aim.y-from.y));'
assert source.count(duration)==1
rejects('Duración fija del puntero 400 ms',{html:source.replace(duration,'const duration=400;')},'const duration=travelTime')
easing="{duration,easing:travelEasing"
assert source.count(easing)==1
rejects('Duración del puntero ×2',{html:source.replace(easing,"{duration:duration*2,easing:travelEasing")},"{duration,easing:travelEasing")
assert source.count("const travelEasing = 'cubic-bezier(.45,0,.25,1)';")==1
rejects('Curva del puntero más brusca',{html:source.replace("const travelEasing = 'cubic-bezier(.45,0,.25,1)';","const travelEasing = 'cubic-bezier(.9,0,.1,1)';")},'travelEasing')
for token,bad,clue in [('tabInterval:1000,','tabInterval:450,','ritmo tabInterval'),('glide:1400,','glide:400,','ritmo glide'),
                       ('overlayPause:800,','overlayPause:100,','ritmo overlayPause'),('observe:1400,','observe:500,','ritmo observe'),('observeSurface:1400,','observeSurface:600,','ritmo observeSurface'),('settle:400,','settle:100,','ritmo settle'),
                       ('dragSpeed:450,','dragSpeed:1200,','ritmo dragSpeed'),('targetHold:1000,','targetHold:200,','ritmo targetHold')]:
    assert source.count(token)==1,token
    rejects('Ritmo '+token+' → '+bad,{html:source.replace(token,bad)},clue)
drag='const dragRamp = 0.2, dragPeak = 1/(1-dragRamp);'
assert source.count(drag)==1
rejects('Arrastre con pico sobre 450 px/s',{html:source.replace(drag,'const dragRamp = 0.2, dragPeak = 1;')},'arrastres guiados')
assert source.count('easePeak:2.625,hardCap:0.8')==1
rejects('Tope por fotograma 800 → 3000 px/s',{html:source.replace('easePeak:2.625,hardCap:0.8','easePeak:2.625,hardCap:3')},'travel-hardCap esperado 0.8')
rejects('Curva del puntero con pico mayor',{html:source.replace('easePeak:2.625,hardCap:0.8','easePeak:1.5,hardCap:0.8')},'pico de la curva del puntero')
clock='      const elapsed=this.clock()-start;'
assert source.count(clock)==1
rejects('Reloj por fotograma (33 ms por cuadro)',{html:source.replace(clock,'      const elapsed=(this.frames=(this.frames||0)+1)*33;')},'reloj del tour')
gate='    if (icon) this.schedulePreview(icon.dataset.app);'
assert source.count(gate)==1
rejects('Vista previa solo en Barra',{html:source.replace(gate,"    if (icon && this.name === 'taskbar') this.schedulePreview(icon.dataset.app);")},'schedulePreview(icon.dataset.app)')
assert source.count('previewClose:300')==1
rejects('Cierre de vista previa 300 → 1200 ms',{html:source.replace('previewClose:300','previewClose:1200')},'previewClose esperado 300 encontrado 1200')
assert source.count('stay:4000,')==1
rejects('Aviso 4 s → 1,5 s',{html:source.replace('stay:4000,','stay:1500,')},'callout.stay esperado 4000 encontrado 1500')
leave="      if (this.previewApp && !event.relatedTarget?.closest?.('.preview-panel,.bar-app')) {"
assert source.count(leave)==1
rejects('Vista previa abierta a lo largo de la barra',{html:source.replace(leave,"      if (false) {")},'.preview-panel,.bar-app')
assert source.count('widgetClose:1200')==1
rejects('Panel final abierto 5 s',{html:source.replace('widgetClose:1200','widgetClose:5000')},'cierre del último widget')
for token,bad,clue in [('previewWidth:420,','previewWidth:560,','size-previewWidth esperado 420'),('switcherMaxCard:360,','switcherMaxCard:480,','size-switcherMaxCard esperado 360'),
                       ('minScale:0.42','minScale:0.9','size-minScale esperado 0.42')]:
    assert source.count(token)==1,token
    rejects('Tamaño '+token+' → '+bad,{html:source.replace(token,bad)},clue)
t=json.loads(tokens.read_text())
del t['behavior']['behavior-previewOpen']
stylesheet=css.read_text()
rejects('Omisión simultánea CSS/JSON',{tokens:json.dumps(t,ensure_ascii=False),css:stylesheet.replace('  --behavior-previewOpen: 50;\n','',1)},'falta ficha web previewOpen')
print('Restauración de bytes verificada',flush=True)
subprocess.run(command,check=True)
