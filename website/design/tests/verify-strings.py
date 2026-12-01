import json
import re
from html.parser import HTMLParser
from pathlib import Path
root = Path(__file__).resolve().parents[1]
html = (root/'index.html').read_text()
markup, translations = html.split('/* translations */',1)
dictionary, code = translations.split('/* end translations */',1)
langs = ('en','es')
def unique(pairs):
    mapping = dict(pairs)
    assert len(pairs) == len(mapping)
    return mapping
load = lambda text: json.loads(text,object_pairs_hook=unique)
values = {lang:load((root/'i18n'/f'{lang}.json').read_text()) for lang in langs}
assert load(dictionary.split('=',1)[1].strip().rstrip(';')) == values
en,es=values.values()
assert en.keys()==es.keys()
static=set(re.findall(r'data-i18n(?:-[\w-]+)?="([\w.-]+)"',markup))
literal=set(re.findall(r"\bt\(['\"]([\w.-]+)['\"]\)",code))
symbols=set(re.findall(r"['\"]([\w.-]+)['\"]",code))
used=static|literal|(symbols&en.keys())
used|={'native.'+key for key in symbols if 'native.'+key in en}
used|={'v9.'+key for key in symbols if 'v9.'+key in en}
window_chunk=code.split('const windowSeed = {',1)[1].split('\n};',1)[0]
# v12: Safari, Terminal and Preview titles come from v12.content.* (windowTitle's map), not v9.window.*
used|={'v9.window.'+key for key in re.findall(r"\['[\w-]+','([\w-]+)'",window_chunk) if key not in ('documents','studio','library','console','previewDoc')}
used|={'v9.window.'+key for key in re.findall(r"cardTitle\('([\w-]+)'\)",code)}
layouts=code.split('const layouts = [',1)[1].split('function layoutIcon',1)[0]
used|={'native.zone.'+layout for layout in re.findall(r"\['([\w-]+)',\[",layouts)}
widget_ids=re.findall(r"\['([\w-]+)','[^']+',\d+\]",code.split('const widgets = [',1)[1].split('\n];',1)[0])
used|={'v9.widget.'+id+'.'+field for id in widget_ids if id!='join' for field in ('name','benefit','needs')}
used|={key for key in en if key.startswith(('theme-','native.app.'))}
# v12 sample content is read through small helpers (c('notes.item1'), mailText(key,'subject')); every key must have
# a row in INVENTORY's content table, checked below.
used|={key for key in en if key.startswith('v12.content.')}
used|={'demo.window-'+action for action in ('close','minimize','maximize','restore')}
missing=used-en.keys()
orphan=en.keys()-used
for key in en:
    assert sorted(re.findall(r'\{\w+\}',en[key]))==sorted(re.findall(r'\{\w+\}',es[key])),key
assert not missing,sorted(missing)
assert not orphan,sorted(orphan)
for key in en:
    assert not (key.startswith('v10.') and en[key]==es[key]),key
inventory=(root/'INVENTORY-v8.md').read_text()
v10={key for key in en if key.startswith('v10.')}
assert all('`'+key+'`' in inventory for key in v10)
v11={key for key in en if key.startswith('v11.')}
content={key for key in en if key.startswith('v12.content.')}
assert all('`'+key+'`' in inventory for key in content),sorted(key for key in content if '`'+key+'`' not in inventory)
v12={key for key in en if key.startswith('v12.')}
assert all('`'+key+'`' in inventory for key in v12),sorted(key for key in v12 if '`'+key+'`' not in inventory)
assert all('`'+key+'`' in inventory for key in v11),sorted(key for key in v11 if '`'+key+'`' not in inventory)
same={'v11.demoTag','v11.keyTab','v12.content.files.dmg'}  # «Demo» and «Tab» read the same in Spanish
for key in (v11|v12)-same-{k for k in v12 if en[k]==es[k] and k.startswith('v12.content.')}:
    assert en[key]!=es[key],key
print(f'EN={len(en)} ES={len(es)} estáticas={len(static)} V10={len(v10)} V11={len(v11)}, 0 claves ausentes/huérfanas, 0 parámetros divergentes')
archive=(root/'archive/v9-index.html').read_text()
assert '../assets/app-icons/' in archive
assert '../assets/app-icons/' not in html
assert re.findall(r"[a-zA-Z]+:'([a-z]+)'",archive.split('const appIcons = {',1)[1].split('};',1)[0])
assets=re.findall(r"[a-zA-Z]+:'([a-z]+)'",archive.split('const appIcons = {',1)[1].split('};',1)[0])
assert all((root/'archive'/'..'/'assets/app-icons'/f'{asset}.png').is_file() for asset in assets)
print(f'v9-index: {len(assets)} iconos relativos y diccionario EN/ES embebido')
archive10=(root/'archive/v10-index.html').read_text()
assert '../assets/app-icons/' in archive10 and 'src="assets/app-icons/' not in archive10
print('v10-index: iconos relativos a archive/ y diccionario EN/ES embebido')
