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
assert source.count('perPx:0.45')==1
rejects('Velocidad por distancia 0.45 → 1.45',{html:source.replace('perPx:0.45','perPx:1.45')},'fórmula de recorrido del puntero')
duration='const duration=travelTime(Math.hypot(aim.x-from.x,aim.y-from.y));'
assert source.count(duration)==1
rejects('Duración fija del puntero 400 ms',{html:source.replace(duration,'const duration=400;')},'const duration=travelTime')
easing="{duration,easing:'cubic-bezier(.3,0,.2,1)'"
assert source.count(easing)==1
rejects('Duración del puntero ×2',{html:source.replace(easing,"{duration:duration*2,easing:'cubic-bezier(.3,0,.2,1)'")},"{duration,easing:")
pace='tabHold:800,'
assert source.count(pace)==1
rejects('Selector del tour 800 → 300 ms',{html:source.replace(pace,'tabHold:300,')},'selector visible')
glide='glide:1300,'
assert source.count(glide)==1
rejects('Zonas del tour 1300 → 400 ms',{html:source.replace(glide,'glide:400,')},'Zonas visible antes del encaje')
clock='      const elapsed=this.clock()-start;'
assert source.count(clock)==1
rejects('Reloj por fotograma (33 ms por cuadro)',{html:source.replace(clock,'      const elapsed=(this.frames=(this.frames||0)+1)*33;')},'reloj del tour')
t=json.loads(tokens.read_text())
del t['behavior']['behavior-previewOpen']
stylesheet=css.read_text()
rejects('Omisión simultánea CSS/JSON',{tokens:json.dumps(t,ensure_ascii=False),css:stylesheet.replace('  --behavior-previewOpen: 50;\n','',1)},'falta ficha web previewOpen')
print('Restauración de bytes verificada',flush=True)
subprocess.run(command,check=True)
