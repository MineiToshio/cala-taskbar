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
    'dmgStep1', 'uninstallA', 'v9.widget.user.needs', 'locationPurpose', 'lower.usageTech',
    'projectsNetwork', 'native.reviewSpace', 'native.diskAvailable',
    'v12.permNotifications',
}
music_copy = {
    'v9.widget.music.name', 'v9.widget.music.benefit', 'v9.widget.music.needs',
    'native.musicService', 'native.musicSignIn',
}
storage_copy = {'native.purgeableNote'}
install_edits = {'blockA', 'blockQ', 'dmgStep2', 'lower.unlockOnce', 'unlockLink'}
install_markup = tuple('install.' + key for key in (
    'warningExplanation', 'officialSource', 'warningExample', 'warningTitle', 'warningText',
    'trash', 'done', 'mac15', 'openApplications', 'chooseDone', 'restoreFromDmg',
    'findSettings', 'allow', 'reopen', 'mac14', 'rightClick', 'confirmOpen', 'once',
    'terminalTitle', 'terminalHow', 'terminalWhat', 'copyCommand', 'stepsLink',
))
install_copy = set(install_markup) | {'install.copyCommandError'}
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

approved_markup = RenderedCopy((design / 'index.html').read_text())
repo = root.parent.parent
for lang, dictionary in values.items():
    approved = load((design / 'i18n' / f'{lang}.json').read_text()) | changed[lang]
    expected_keys = approved.keys() | legal | report_faq | tour_copy | weather_copy | music_copy | storage_copy | neon_copy | install_copy
    assert dictionary.keys() == expected_keys, f'{lang}: {sorted(dictionary.keys() ^ expected_keys)}'
    differences = [key for key, value in approved.items() if dictionary[key] != value and key not in report_edits | app_sync_edits | install_edits]
    assert not differences, (lang, differences)

    page = RenderedCopy((root / 'out' / lang / 'index.html').read_text())
    assert page.locale == lang, page.locale
    readme = (repo / ('README.md' if lang == 'en' else 'README.es.md')).read_text()
    option = 'Option' if lang == 'en' else 'Opción'
    command = re.search(rf'^### {option} 1:.*?\n```bash\n([^\n]+)\n```', readme, re.M | re.S)[1]
    assert page.commands == [('install-command', command)], (lang, page.commands)
    assert [(key, value) for key, value in page.copy if key in install_copy] == [
        (key, dictionary[key]) for key in install_markup
    ]
    for kind in ('copy', 'labels'):
        actual = [(key, value) for key, value in getattr(page, kind)
                  if key not in legal | report_faq | tour_controls | set(weather_faq) | set(neon_markup) | install_copy]
        expected = [(key, dictionary[key]) for key, _ in getattr(approved_markup, kind) if key not in tour_controls]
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
