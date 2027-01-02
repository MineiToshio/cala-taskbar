import json
import re
from html.parser import HTMLParser
from pathlib import Path

root = Path(__file__).resolve().parents[1]
design = root.parent / 'design'
langs = ('en', 'es')


def unique(pairs):
    mapping = dict(pairs)
    assert len(pairs) == len(mapping), 'Duplicate JSON key'
    return mapping


def load(text):
    return json.loads(text, object_pairs_hook=unique)


class RenderedCopy(HTMLParser):
    # Localized text nodes contain plain text, including decoded HTML entities.
    def __init__(self, html):
        super().__init__()
        self.copy = []
        self.labels = []
        self.spain = []
        self.runtime = []
        self.commands = []
        self.target = None
        self.locale = None
        self.feed(html)

    def handle_starttag(self, tag, attrs):
        attrs = dict(attrs)
        if tag == 'html':
            self.locale = attrs['lang']
        if key := attrs.get('data-i18n-label'):
            self.labels.append((key, attrs.get('aria-label')))
        if key := attrs.get('data-i18n'):
            if 'data-es-es' in attrs:
                self.spain.append((key, attrs['data-es-es']))
            assert self.target is None, f'Nested translated node: {key}'
            self.target = (tag, self.copy, key, [])
        if tag == 'script' and attrs.get('id') == 'cala-strings':
            assert attrs['type'] == 'application/json'
            self.target = (tag, self.runtime, attrs['id'], [])
        if tag == 'code' and attrs.get('id') == 'install-command':
            self.target = (tag, self.commands, attrs['id'], [])

    def handle_data(self, data):
        if self.target:
            self.target[-1].append(data)

    def handle_endtag(self, tag):
        if self.target and self.target[0] == tag:
            _, destination, key, chunks = self.target
            destination.append((key, ''.join(chunks)))
            self.target = None


values = {lang: load((root / 'src/i18n' / f'{lang}.json').read_text()) for lang in langs}
en, es = values.values()
assert en.keys() == es.keys(), sorted(en.keys() ^ es.keys())

# Compare with the approved catalog instead of trying to infer runtime keys from JavaScript syntax.
legal = {'legal.privacy', 'legal.terms', 'legal.privacyDescription', 'legal.termsDescription'}
report_edits = {'lower.reportRedaction', 'lower.reportsOff', 'privacyCrashText', 'privacyReportsText'}
report_faq = {'reportsQ', 'reportsA'}
tour_copy = {'tour.count', 'tour.finish', 'tour.finderTitle', 'tour.switchTitle', 'tour.zonesTitle', 'tour.widgetsTitle'}
tour_controls = {'v10.back', 'demo.next', 'demo.pause', 'v10.endTour', 'v10.yourTurn', 'v10.startAgain', 'v10.allFeatures'}
# Edits after approval: the stable Cala.dmg download and later app changes.
app_sync_edits = {
    'uninstallA', 'v9.widget.user.needs', 'locationPurpose', 'lower.usageTech',
    'projectsNetwork', 'native.reviewSpace', 'native.diskAvailable',
    'v12.permNotifications',
}
music_copy = {
    'v9.widget.music.name', 'v9.widget.music.benefit', 'v9.widget.music.needs',
    'native.musicService', 'native.musicSignIn',
}
storage_copy = {'native.purgeableNote'}
install_edits = {'blockA', 'blockQ', 'unlockLink'}
retired_install = {
    'barDisplayCopy', 'dmgStep1', 'dmgStep2', 'dmgTitle', 'installIntro',
    'lower.dragCala', 'lower.unlockOnce', 'lower.welcomeSteps', 'welcome',
}
install_markup = {'install.' + key for key in (
    'cancel', 'confirmLead', 'confirmTitle', 'confirmVerb', 'copyCommand', 'dismissVerb',
    'done', 'download', 'dragAction', 'dragLead', 'finderLead', 'help', 'mac15', 'missingA',
    'missingQ', 'open', 'openAnyway', 'openLead', 'press', 'privacy', 'quoteEnd', 'quoteStart',
    'rightClick', 'settings', 'terminalTitle', 'trash', 'trashedA', 'trashedQ', 'version',
    'versionA', 'versionQ', 'warningA', 'warningHint', 'warningQ', 'warningTitle',
)}
install_copy = install_markup | {'install.copyCommandError', 'install.stepsLink'}
spain = load((root / 'src/i18n/es-ES.json').read_text())
assert spain == {
    'install.done': 'Aceptar',
    'install.missingQ': 'No aparece «Abrir igualmente»',
    'install.openAnyway': 'Abrir igualmente',
    'install.settings': 'Ajustes del Sistema',
    'install.trash': 'Trasladar a la Papelera',
    'install.trashedQ': 'Ya trasladé Cala a la Papelera',
    'install.versionA': 'En tu Mac, abre el menú Apple  → Acerca de este Mac.',
    'install.warningTitle': 'No se ha abierto Cala',
}
mac_labels = {
    'en': ('“Cala” Not Opened', 'Apple could not verify…', 'Done', 'Move to Trash', 'Open Anyway', 'System Settings'),
    'es': ('No se abrió “Cala”', 'Apple no pudo verificar…', 'Listo', 'Mover al basurero', 'Abrir de todos modos', 'Configuración del Sistema'),
}
mac_label_keys = ('warningTitle', 'warningHint', 'done', 'trash', 'openAnyway', 'settings')
neon_markup = ('v9.widget.neon.name', 'neonPrivacy')
neon_copy = set(neon_markup) | {'v9.widget.neon.benefit', 'v9.widget.neon.needs'} | {
    'native.neon' + suffix for suffix in (
        '', 'Transfer', 'Compute', 'Left', 'TransferUsage', 'ComputeUsage',
        'LastRead', 'Reset', 'Limits', 'OpenProject', 'Settings', 'Refreshed',
    )
}
weather_faq = ('weatherQ', 'weatherA', 'weatherDemoLink')
weather_copy = set(weather_faq) | {
    'v9.widget.weather.name', 'v9.widget.weather.benefit', 'v9.widget.weather.needs',
} | {
    'native.weather' + suffix for suffix in (
        'City', 'C', 'F', 'CLabel', 'FLabel', 'Unit', 'Min', 'Max', 'Today', 'Cloudy', 'Clear', 'PartlyCloudy',
        'Rain', 'Condition', 'FeelsLike', 'Hourly', 'Daily', 'Precipitation', 'UV',
        'UVVeryHigh', 'Humidity', 'Wind', 'CloudCover', 'South', 'SouthLabel', 'WindValue', 'KMH', 'MPH', 'Settings',
    )
}
changed = {
    'en': {'native.app.chrome': 'Lumen', 'native.app.slack': 'Parley',
           'copyLink': 'Copy link', 'copyError': 'Copy this link to open it on your Mac.'},
    'es': {'native.app.chrome': 'Lumen', 'native.app.slack': 'Parley',
           'copyLink': 'Copiar enlace', 'copyError': 'Copia este enlace para abrirlo en tu Mac.',
           # The app's own label for the button that opens a widget's configuration.
           'v11.settingsTitle': 'Configurar {name}'},
}
inventory = (design / 'INVENTORY-v8.md').read_text()
claim_prefixes = ('v10.', 'v11.', 'v12.')
same = {'v11.demoTag', 'v11.keyTab', 'v12.content.files.dmg'}
for key in en:
    assert isinstance(en[key], str) and isinstance(es[key], str), key
    if key in legal | report_edits | report_faq | app_sync_edits | tour_copy | weather_copy | music_copy | storage_copy | neon_copy | install_edits | install_copy:
        assert en[key].strip() and es[key].strip(), f'Empty production string: {key}'
    assert sorted(re.findall(r'\{\w+\}', en[key])) == sorted(re.findall(r'\{\w+\}', es[key])), key
    if key == 'tour.count':
        for dictionary in values.values():
            assert sorted(re.findall(r'\{\w+\}', dictionary[key])) == ['{n}', '{total}'], key
    if key.startswith(claim_prefixes):
        assert f'`{key}`' in inventory, f'Missing claim evidence: {key}'
        if key not in same and not key.startswith('v12.content.'):
            assert en[key] != es[key], key

# Disclosures the app's behaviour requires, using the labels the app shows.
disclosures = {
    'en': ('“ok”', 'Keep player ready', 'YouTube Music (Cala)', 'Sign out of YouTube Music'),
    'es': ('«ok»', 'Mantener reproductor listo', 'YouTube Music (Cala)', 'Cerrar sesión en YouTube Music'),
}
for lang, phrases in disclosures.items():
    policy = (root / 'content/legal' / f'privacy.{lang}.md').read_text()
    missing = [phrase for phrase in phrases if phrase not in policy]
    assert not missing, f'{lang} privacy policy: {missing}'
    assert phrases[0] in values[lang]['lower.usageTech'], f'{lang}: renewal request undisclosed'
    assert f'- **Neon.** {values[lang]["neonPrivacy"]}' in policy, f'{lang}: Neon disclosure'

section_pattern = re.compile(r'<section id="install"[^>]*>.*?</section>', re.S)
install_instructions = load((root / 'tests/installation-copy.json').read_text())
install_sequence = [
    'installTitle', 'install.download', 'install.version', 'install.mac15', 'install.mac15',
    # macOS 15 and later
    'lower.applications', 'install.dragLead', 'install.dragAction',
    'install.warningTitle', 'install.warningHint', 'install.trash', 'install.done',
    'install.openLead', 'install.dismissVerb', 'install.quoteStart', 'install.done', 'install.quoteEnd',
    'install.settings', 'install.privacy', 'install.openAnyway',
    'install.settings', 'install.privacy', 'install.press',
    'install.quoteStart', 'install.openAnyway', 'install.quoteEnd',
    'install.confirmTitle', 'install.cancel', 'install.openAnyway',
    'install.confirmLead', 'install.confirmVerb', 'install.quoteStart', 'install.openAnyway', 'install.quoteEnd',
    # macOS 14
    'lower.applications', 'install.dragLead', 'install.dragAction',
    'lower.applications', 'install.open', 'install.finderLead', 'install.rightClick',
    'install.confirmTitle', 'install.cancel', 'install.open',
    'install.confirmLead', 'install.confirmVerb', 'install.quoteStart', 'install.open', 'install.quoteEnd',
    # Disclosures
    'install.help', 'install.trashedQ', 'install.trashedA', 'install.missingQ', 'install.missingA',
    'install.warningQ', 'install.warningA', 'install.versionQ', 'install.versionA',
    'install.terminalTitle', 'install.copyCommand', 'readScript',
]
assert set(install_sequence) == install_markup | {'installTitle', 'lower.applications', 'readScript'}
assert set(spain) <= set(install_sequence)
approved_markup = RenderedCopy(section_pattern.sub('', (design / 'index.html').read_text()))
repo = root.parent.parent


def plain(html):
    class VisibleText(HTMLParser):
        def __init__(self):
            super().__init__()
            self.chunks = []

        def handle_starttag(self, tag, attrs):
            if tag in {'li', 'div', 'p', 'summary', 'header', 'h2', 'small'} or (
                'install-os-button' in dict(attrs).get('class', '').split()
            ):
                self.chunks.append(' ')

        def handle_data(self, data):
            self.chunks.append(data)

    parser = VisibleText()
    parser.feed(html)
    return ''.join(parser.chunks)


def count_words(text):
    return len(re.findall(r"\w+(?:[.'’\-]\w+)*", text))


for lang, dictionary in values.items():
    approved = load((design / 'i18n' / f'{lang}.json').read_text()) | changed[lang]
    assert retired_install <= approved.keys()
    expected_keys = (approved.keys() - retired_install) | legal | report_faq | tour_copy | weather_copy | music_copy | storage_copy | neon_copy | install_copy
    assert dictionary.keys() == expected_keys, f'{lang}: {sorted(dictionary.keys() ^ expected_keys)}'
    differences = [key for key, value in approved.items() if key not in retired_install and
                   dictionary[key] != value and key not in report_edits | app_sync_edits | install_edits]
    assert not differences, (lang, differences)

    deployed = (root / 'out' / lang / 'index.html').read_text()
    page = RenderedCopy(deployed)
    outside = RenderedCopy(section_pattern.sub('', deployed))
    assert page.locale == lang, page.locale
    readme = (repo / ('README.md' if lang == 'en' else 'README.es.md')).read_text()
    option = 'Option' if lang == 'en' else 'Opción'
    command = re.search(rf'^### {option} 1:.*?\n```bash\n([^\n]+)\n```', readme, re.M | re.S)[1]
    assert page.commands == [('install-command', command)], (lang, page.commands)
    assert tuple(dictionary['install.' + key] for key in mac_label_keys) == mac_labels[lang]
    section = section_pattern.search(deployed)[0]
    install = RenderedCopy(section)
    assert install.copy == [(key, dictionary[key]) for key in install_sequence]
    assert page.spain == [(key, spain[key]) for key in install_sequence if key in spain]
    assert [key for key, _ in outside.copy if key in install_copy] == ['install.stepsLink']
    assert re.search(r'<a [^>]*href="#install"[^>]*>\s*<span data-i18n="install.stepsLink">', deployed)
    assert not re.search(r'<details[^>]*\bopen\b', section)
    assert len(re.findall(r'<details(?:\s|>)', section)) == 2
    assert re.search(r'<input(?=[^>]*id="install-macos-15")(?=[^>]*\bchecked\b)', section)
    summaries = re.findall(r'<summary[^>]*>.*?</summary>', section, re.S)
    header = re.search(r'<header[^>]*>.*?</header>', section, re.S)[0]
    options = re.findall(r'<label[^>]*>.*?</label>', section, re.S)
    for variant in ([lang, 'es-ES'] if lang == 'es' else [lang]):
        localized_section = section
        if variant == 'es-ES':
            localized_section = re.sub(
                r'<(\w+)[^>]* data-es-es="([^"]*)"[^>]*>[^<]*</\1>',
                lambda match: f'<{match[1]}>{match[2]}</{match[1]}>',
                section,
            )
        for version, expected_captions in install_instructions[variant].items():
            route = re.search(rf'<ol(?=[^>]*id="install-route-{version}")([^>]*)>(.*?)</ol>', localized_section, re.S)
            assert not re.search(r'\bhidden\b', route[1]), (lang, version, 'route unavailable without JS')
            assert len(re.findall(r'<li(?:\s|>)', route[2])) == len(expected_captions)
            captions = re.findall(r'<p class="install-caption">.*?</p>', route[2], re.S)
            instructions = [
                ' '.join(plain(re.sub(r'<span class="install-number".*?</span>', '', caption)).split())
                for caption in captions
            ]
            assert instructions == expected_captions, (variant, version, instructions)
            assert max(map(count_words, instructions)) <= 12
            visible = plain(' '.join([header, *options, route[2], *summaries]))
            words = count_words(visible)
            assert words <= 90, (variant, version, words)
            print(f'{variant} / macOS {version}: {words} visible words (illustrations and numbers included)')
    for kind in ('copy', 'labels'):
        actual = [(key, value) for key, value in getattr(outside, kind)
                  if key not in legal | report_faq | tour_controls | set(weather_faq) | set(neon_markup) | install_copy]
        expected = [(key, dictionary[key]) for key, _ in getattr(approved_markup, kind) if key not in tour_controls]
        # The obsolete GitHub link was removed from the FAQ. The Privacy link is shared.
        if kind == 'copy':
            last_guide = max(index for index, (key, _) in enumerate(expected) if key == 'unlockLink')
            del expected[last_guide]
        assert actual == expected, (
            lang, kind, 'counts', len(actual), len(expected),
            [(a, b) for a, b in zip(actual, expected) if a != b],
        )
    legal_copy = sorted((key, value) for key, value in page.copy if key in legal)
    expected_legal = [(key, dictionary[key]) for key in ('legal.privacy', 'legal.terms') for _ in range(2)]
    assert legal_copy == expected_legal, (lang, legal_copy)
    assert [(key, value) for key, value in page.copy if key in report_faq] == [
        (key, dictionary[key]) for key in ('reportsQ', 'reportsA')
    ]
    assert [(key, value) for key, value in page.copy if key in weather_faq] == [
        (key, dictionary[key]) for key in weather_faq
    ]
    assert [(key, value) for key, value in page.copy if key in neon_markup] == [
        (key, dictionary[key]) for key in neon_markup
    ]
    assert [(key, value) for key, value in page.copy if key in tour_controls] == [('v10.back', dictionary['v10.back'])]
    assert [(key, value) for key, value in page.labels if key in tour_controls] == [('v10.endTour', dictionary['v10.endTour'])]
    [(key, runtime)] = page.runtime
    assert load(runtime) == values, f'{lang}: deployed runtime dictionaries differ'
    print(f'{lang}: {len(dictionary)} keys, {len(page.copy)} rendered strings, {len(page.labels)} rendered labels, claim evidence and runtime parity')

assert 'Abrir igualmente' not in (root / 'out/llms.txt').read_text()
