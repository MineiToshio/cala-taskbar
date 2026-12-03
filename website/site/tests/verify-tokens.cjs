// Usage is documented in ../README.md. This script does not install dependencies.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const {chromium, webkit} = require(process.env.CALA_PLAYWRIGHT_MODULE || 'playwright');

const dir = path.resolve(__dirname, '../../design');
const url = process.argv[2];
const html = fs.readFileSync(path.join(dir, 'index.html'), 'utf8');
const approvedCss = html.match(/<style>([\s\S]*?)<\/style>/)[1];
const fixtureDir = process.env.CALA_TOKEN_FIXTURES || dir;
const css = fs.readFileSync(path.join(fixtureDir, 'tokens.css'), 'utf8');
const tokens = JSON.parse(fs.readFileSync(path.join(fixtureDir, 'tokens.json'), 'utf8'));
const extension = 'com.cala.css';
const contract = require('./replica-contract.cjs');
const timingProbes = require('./timing-probes.cjs');

function flatten(group, parts = []) {
  return Object.entries(group).flatMap(([key, value]) => {
    if (key.startsWith('$')) return [];
    const names = [...parts, key];
    return value.$value !== undefined || value.$extensions?.[extension]?.value !== undefined
      ? [[names, value]]
      : flatten(value, names);
  });
}

function nonemptyCss(value) {
  if (typeof value !== 'string') return false;
  const text = value.replace(/\/\*[\s\S]*?\*\//g, '').trim();
  return text !== '' && text !== '""' && text !== "''";
}

function nonemptyTokenValue(value) {
  if (typeof value === 'string') return value.trim() !== '';
  if (value !== null && typeof value === 'object') {
    const parts = Object.values(value);
    return parts.length > 0 && parts.every(nonemptyTokenValue);
  }
  return typeof value === 'number' && Number.isFinite(value) || typeof value === 'boolean';
}

function assertNonemptyExports() {
  const emptyDeclaration = /--[\w-]+\s*:\s*(?:\/\*[\s\S]*?\*\/\s*)*(?=[;}]|$)/;
  assert.doesNotMatch(css, emptyDeclaration, 'tokens.css contiene una declaración vacía');
  for (const [parts, token] of flatten(tokens)) {
    const label = parts.join('.');
    const record = token.$extensions?.[extension];
    if (record) assert.ok(nonemptyCss(record.value), label + ' · valor CSS vacío en tokens.json');
    if (Object.hasOwn(token, '$value')) {
      assert.ok(nonemptyTokenValue(token.$value), label + ' · $value vacío en tokens.json');
    }
  }
}

function authoredValue(ref) {
  // CSSOM can lose a pending shorthand when one of its longhands is also authored.
  if (!ref.authored || !html.includes(ref.authored)) return undefined;
  const [, selector, property, value] = /^([^{}]+)\{\s*([\w-]+):\s*([^;]+);/.exec(ref.authored) || [];
  return selector?.trim() === ref.selector && property === ref.property ? value.trim() : undefined;
}

function cssValue(type, value) {
  switch (type) {
    case 'color': {
      assert.equal(value.colorSpace, 'srgb');
      return `rgba(${value.components.map(channel => channel * 255).join(', ')}, ${value.alpha ?? 1})`;
    }
    case 'number':
    case 'fontWeight':
      return String(value);
    case 'dimension':
    case 'duration':
      return value.value + value.unit;
    case 'fontFamily':
      return value.map(name => (/\s/.test(name) ? JSON.stringify(name) : name)).join(', ');
    case 'cubicBezier':
      return `cubic-bezier(${value.join(', ')})`;
    case 'shadow': {
      const layers = Array.isArray(value) ? value : [value];
      return layers.map(layer => [
        layer.inset ? 'inset' : '',
        ...['offsetX', 'offsetY', 'blur', 'spread'].map(key => cssValue('dimension', layer[key])),
        cssValue('color', layer.color),
      ].filter(Boolean).join(' ')).join(', ');
    }
    default:
      throw new Error('Tipo DTCG sin comparador: ' + type);
  }
}

async function main() {
  assertNonemptyExports();
  // CALA_ENGINE=webkit checks the same computed geometry and motion in WebKit.
  const browser = process.env.CALA_ENGINE === 'webkit'
    ? await webkit.launch({executablePath: process.env.CALA_WEBKIT || undefined})
    : await chromium.launch({
      executablePath: process.env.CALA_CHROMIUM_EXECUTABLE || undefined,
      args: JSON.parse(process.env.CALA_CHROMIUM_ARGS || '[]'),
    });
  const errors = [];
  try {
    const page = await browser.newPage({viewport: {width: 1440, height: 900}, reducedMotion: 'reduce'});
    page.on('pageerror', error => errors.push(error.message));
    page.on('console', message => {
      if (message.type() === 'error') errors.push(message.text());
    });
    if (process.env.CALA_MUTANT_SCRIPT) {
      const markup = fs.readFileSync(path.join(__dirname, '../out/en/index.html'), 'utf8');
      const mutant = fs.readFileSync(process.env.CALA_MUTANT_SCRIPT, 'utf8');
      const html = markup.replace(/(<script id="cala-scene">)[\s\S]*?(<\/script>)/, (_, open, close) => open + mutant + close);
      assert.notEqual(html, markup, 'the mutation replaces the inline scene runtime');
      await page.route(url, route => route.fulfill({ body: html, contentType: 'text/html' }));
    }
    await page.goto(url);
    await page.waitForFunction(() => !!document.querySelector('[data-scene=hero] .native-bar'));
    const inventory = await page.evaluate(({ cssText, approvedCss }) => {
      const sheet = new CSSStyleSheet();
      sheet.replaceSync(cssText);
      const approved = new CSSStyleSheet();
      approved.replaceSync(approvedCss);
      const read = (list, includeShorthands = false) => {
        const rules = [], keyframes = [], properties = [], mediaQueries = new Set();
        function visit(items, media = []) {
          for (const rule of items) {
            if (rule instanceof CSSMediaRule) {
              mediaQueries.add(rule.conditionText);
              visit(rule.cssRules, [...media, rule.conditionText]);
            } else if (rule instanceof CSSKeyframesRule) {
              keyframes.push(rule.cssText);
            } else if (rule instanceof CSSPropertyRule) {
              properties.push(rule.cssText);
            } else if (rule.selectorText && rule.style) {
              const names = new Set(rule.style);
              if (includeShorthands) {
                for (const name of ['background', 'border', 'border-top', 'outline', 'gap', 'font', 'animation', 'padding-inline']) {
                  names.add(name);
                }
              }
              // WebKit lists transform-origin as its -x/-y/-z longhands; Chromium as one property.
              if (names.has('transform-origin-x')) {
                for (const axis of ['x', 'y', 'z']) names.delete('transform-origin-' + axis);
                names.add('transform-origin');
              }
              for (const shorthand of ['font','background']) {
                if (rule.style.getPropertyValue(shorthand) && ![...rule.style].some(name=>name.startsWith(shorthand+'-') && rule.style.getPropertyValue(name).trim())) names.add(shorthand);
              }
              const declarations = Object.fromEntries([...names].map(name => [
                name, rule.style.getPropertyValue(name).trim(),
              ]).filter(([name, value]) => value || name.startsWith('--')));
              rules.push({selector: rule.selectorText, media, declarations});
            }
          }
        }
        visit(list);
        return {rules, keyframes, properties, mediaQueries: [...mediaQueries]};
      };
      return {
        source: read(approved.cssRules, true),
        extracted: read(sheet.cssRules),
        themeNames: Object.fromEntries([...document.querySelectorAll('.theme-picker input')].map(
          input => ['theme-' + input.value, [strings.en['theme-' + input.value],strings.es['theme-' + input.value]]],
        )),
      };
    }, { cssText: css, approvedCss });

    const discrepancies = [];
    const mandatory = flatten(tokens).map(([,token]) => token.$extensions?.[extension]).filter(Boolean);
    const required = (condition,message) => { if (!condition) discrepancies.push('Contrato · ' + message); };
    const live = await page.evaluate(() => ({
      timings: uiTiming, quota: quotaLimits, travel, travelSamples: [0,500,900,1500].map(travelTime),
      sizes: typeof uiSizes === 'object' ? uiSizes : {},
      tones: [0,9,10,24,25,100].map(quotaTone),
      pace: typeof tourPace === 'object' ? {...tourPace} : null,
      dragSamples: typeof dragTime === 'function' ? [100,450,900].map(d => dragTime(d,0)) : null,
      // Measured slopes of the curves actually painted: the drag profile and the travel cubic-bezier.
      dragSlope: typeof dragEase === 'function' ? Math.max(...Array.from({length:2000},(_,i) => (dragEase((i+1)/2000)-dragEase(i/2000))*2000)) : null,
      travelSlope: typeof easeFrom === 'function' ? (ease => Math.max(...Array.from({length:4000},(_,i) => (ease((i+1)/4000)-ease(i/4000))*4000)))(easeFrom(travelEasing)) : null,
      site: {callout: typeof calloutTiming === 'object' ? {...calloutTiming} : null, hud: typeof hudTiming === 'object' ? {...hudTiming} : null},
    }));
    {
      // v12: every pacing token meets its minimum (or maximum), and the estimated tour length stays in range.
      const pace = live.pace;
      required(Boolean(pace), 'ritmo del tour presente');
      if (pace) {
        for (const [key,value] of Object.entries(contract.tourPace.minimum))
          required(pace[key] >= value, 'ritmo ' + key + ' ≥ ' + value + ' ms, encontrado ' + pace[key]);
        for (const [key,value] of Object.entries(contract.tourPace.maximum))
          required(pace[key] <= value, 'ritmo ' + key + ' ≤ ' + value + ', encontrado ' + pace[key]);
        required(pace.widgetClose >= contract.tourPace.widgetClose[0] && pace.widgetClose <= contract.tourPace.widgetClose[1],
          'cierre del último widget tras la visita entre ' + contract.tourPace.widgetClose.join(' y ') + ' ms, encontrado ' + pace.widgetClose);
        // Drags ease in and out (peak = dragPeak × average), so a segment of d px lasts at least dragPeak·d/dragSpeed;
        // a peak below 1.25 would be a straight constant-speed drag, so 1.25 is the floor the estimate allows.
        required(Array.isArray(live.dragSamples) && [100,450,900].every((d,i) => live.dragSamples[i] >= Math.ceil(d * 1.25 / contract.tourPace.maximum.dragSpeed * 1000)),
          'arrastres guiados con pico ≤ ' + contract.tourPace.maximum.dragSpeed + ' px/s, encontrado ' + JSON.stringify(live.dragSamples));
        required(live.dragSlope !== null && [100,450,900].every((d,i) => live.dragSamples[i] >= Math.floor(d * live.dragSlope / contract.tourPace.maximum.dragSpeed * 1000)),
          'arrastres guiados: pendiente medida ' + live.dragSlope + ' y duraciones ' + JSON.stringify(live.dragSamples));
        required(live.travelSlope !== null && live.travelSlope <= live.travel.easePeak + .01,
          'pico de la curva del puntero ' + live.travelSlope + ' ≤ easePeak ' + live.travel.easePeak);
        const travelAt = d => Math.max(Math.max(live.travel.min,Math.min(live.travel.max,live.travel.base + live.travel.perPx * d)),Math.ceil(d * live.travel.easePeak / live.travel.topSpeed));
        const press = pace.settle + pace.press, tap = pace.keyTap;
        // Typical hops at 1440 × 900: start → Finder 250 px, Finder → Documents 500 px, window → clock 500 px, clock → CPU 200 px; glide 600 px.
        const glide = Math.max(pace.glide,Math.ceil(600 * live.dragSlope / pace.dragSpeed * 1000));
        const total = pace.appear + 4 * pace.captionLead + 3 * pace.betweenSteps
          + (travelAt(250) + pace.previewPeek + press + pace.observe)
          + (pace.optionToTab + tap + pace.tabInterval + tap + pace.holdRelease + pace.observe)
          + (travelAt(500) + press + pace.grabDwell + pace.pull + pace.overlayPause + glide + pace.targetHold + pace.observeSurface)
          + (travelAt(500) + travelAt(200) + 2 * press + 2 * pace.observeSurface);
        required(total >= contract.tourPace.total[0] && total <= contract.tourPace.total[1], 'duración estimada del tour ' + total + ' ms');
      }
    }
    {
      const clock = contract.tourPace.clock;
      const probe = await page.evaluate(async clock => {
        if (typeof Tour !== 'function') return null;
        const native = window.requestAnimationFrame;
        window.requestAnimationFrame = callback => setTimeout(() => callback(performance.now()), 1000 / clock.fps);
        const deadline = ms => new Promise(resolve => setTimeout(() => resolve('timeout'), ms));
        try {
          const cursor = document.querySelector('.hero-stage > .tour-pointer');
          const plain = new Tour(displays.hero, cursor);
          let start = performance.now();
          const first = plain.progress(clock.wait, () => {});
          first.catch(() => {});
          const waited = await Promise.race([first.then(() => performance.now() - start), deadline(clock.wait * 4)]);
          plain.abort.abort();
          const paused = new Tour(displays.hero, cursor);
          start = performance.now();
          const second = paused.progress(clock.pausedWait, () => {});
          second.catch(() => {});
          setTimeout(() => { paused.paused = true; setTimeout(() => { paused.paused = false; }, clock.pause); }, clock.pausedWait / 3);
          const resumed = await Promise.race([second.then(() => performance.now() - start), deadline((clock.pausedWait + clock.pause) * 4)]);
          paused.abort.abort();
          return {waited, resumed};
        } finally {
          window.requestAnimationFrame = native;
        }
      }, clock);
      const near = (value, want) => typeof value === 'number' && Math.abs(value - want) <= clock.tolerance;
      required(Boolean(probe) && near(probe.waited, clock.wait),
        'reloj del tour a ' + clock.fps + ' fps: espera de ' + clock.wait + ' ms, medida ' + JSON.stringify(probe?.waited));
      required(Boolean(probe) && near(probe.resumed, clock.pausedWait + clock.pause),
        'pausa del tour a ' + clock.fps + ' fps: esperados ' + (clock.pausedWait + clock.pause) + ' ms, medidos ' + JSON.stringify(probe?.resumed));
    }
    for (const [group,want] of Object.entries(contract.siteTimings))
      for (const [key,value] of Object.entries(want))
        required(live.site[group]?.[key] === value, 'tiempo del sitio ' + group + '.' + key + ' esperado ' + value + ' encontrado ' + live.site[group]?.[key]);
    required(JSON.stringify(live.tones) === JSON.stringify(['critical','critical','attention','attention','ok','ok']), 'umbrales de cuota en ejecución');
    required(JSON.stringify(live.travelSamples) === '[650,1313,2363,3938]', 'fórmula de recorrido del puntero');
    const joinCadence = await page.evaluate(() => {
      const scene = displays.hero;
      const realNow = Date.now;
      const saved = {meeting:scene.meeting,end:scene.events[0].end,next:scene.nextJoinUpdate,hidden:scene.hiddenMeeting};
      const start = realNow();
      try {
        // The meeting becomes eligible at +6 s. The periodic UI must wait until +15 s.
        Date.now = () => start;
        scene.meeting = new Date(start + 306_000);
        scene.hiddenMeeting = null;
        scene.refreshJoin(true);
        const samples = [0,6000,14999,15000].map(offset => {
          Date.now = () => start + offset;
          scene.updateClock();
          return Boolean(scene.nativeBar.querySelector('.join-pill'));
        });
        return samples;
      } finally {
        Date.now = realNow;
        scene.meeting = saved.meeting;
        scene.events[0].end = saved.end;
        scene.hiddenMeeting = saved.hidden;
        scene.refreshJoin(true);
        scene.nextJoinUpdate = saved.next;
      }
    });
    required(JSON.stringify(joinCadence) === '[false,false,false,true]',
      'cadencia real de Unirse: solo a 15 s; estados ' + JSON.stringify(joinCadence));
    for (const [key,[value,file,script]] of Object.entries(contract.behaviors)) {
      const actual = key.startsWith('quota-') ? live.quota[key.slice(6)] : key.startsWith('travel-') ? live.travel[key.slice(7)] : key.startsWith('size-') ? live.sizes[key.slice(5)] : live.timings[key];
      required(actual === value, key + ' esperado ' + value + ' encontrado ' + actual);
      const exportName = '--behavior-' + key;
      required(mandatory.some(item => item.export === exportName && +item.value === value), 'falta ficha web ' + key);
      if (file) required(mandatory.some(item => item.export === exportName + '-swift' &&
        item.native === 'Sources/Cala/' + file && item.script === script && +item.value === value), 'falta ficha Swift ' + key);
    }
    await page.emulateMedia({reducedMotion: 'no-preference'});
    // WebKit updates an existing MediaQueryList at the next rendering update.
    await page.evaluate(() => new Promise(resolve => requestAnimationFrame(() => requestAnimationFrame(resolve))));
    const effective = await timingProbes(page);
    for (const [index, sample] of effective.previews.entries()) {
      const scene = ['hero', 'taskbar', 'switcher', 'zones'][index];
      required(sample[0] === 50 && sample[2], 'vista previa por hover · ' + scene + ' ' + JSON.stringify(sample));
      required(sample[1] === 40 && sample[3] === 150 && sample[4], 'peek y restauración · ' + scene + ' ' + JSON.stringify(sample));
      required(sample[5] === 300 && sample[6], 'cierre al salir del icono en la barra · ' + scene + ' ' + JSON.stringify(sample));
    }
    required(JSON.stringify(effective.zones) === '[350,1,true,150,false]', 'dwell y cambio de Zones ' + JSON.stringify(effective.zones));
    required(JSON.stringify(effective.agenda) === '[false,false,false,true]', 'cadencia real de agenda a 60 s');
    required(JSON.stringify(effective.callout) === '[true,4000,true]', 'duración efectiva del aviso ' + JSON.stringify(effective.callout));
    required(JSON.stringify(effective.drags) === '[[120,120,true,120,false],[200,150,true,170,false]]',
      'reflow, settle y retiro al reordenar Más y la barra ' + JSON.stringify(effective.drags));
    required(JSON.stringify(effective.compactApps) === '[[389,["files","browser"]],[390,["files","browser","notes"]]]',
      'apps visibles en la barra compacta al cruzar 390 px ' + JSON.stringify(effective.compactApps));
    required(effective.quotaTracks.length === 4 && effective.quotaTracks.every(([value, fill]) =>
      fill === 'var(--status-' + (value < 10 ? 'critical' : value < 25 ? 'attention' : 'ok') + ')'),
      'color de los indicadores de cuota ' + JSON.stringify(effective.quotaTracks));
    for (const [index, move] of effective.moves.entries()) {
      const distance = [100,500][index];
      const expected = contract.pointerSamples(distance);
      const nearArray = (a, b) => a.length === b.length && a.every((value, i) => Math.abs(value - b[i]) < .001);
      required(Math.abs(move.duration - expected.duration) < .01, 'duración efectiva del puntero a ' + distance + ' px: ' + move.duration);
      required(move.easing === 'linear' && nearArray(move.positions, expected.positions) && nearArray(move.offsets, expected.offsets),
        'curva efectiva del puntero a ' + distance + ' px');
    }
    required(JSON.stringify(inventory.source.mediaQueries.sort()) === JSON.stringify([...contract.media].sort()), 'condiciones media del HTML');
    for (const query of contract.media) required(mandatory.some(item => item.condition === query), 'falta ficha media · ' + query);
    const needRule = (selector,property,media) => required(mandatory.some(item => item.rule !== undefined &&
      item.selector.split(', ').includes(selector) && item.property === property &&
      (media === undefined || item.media.includes(media))), 'falta ficha CSS · ' + selector + ' / ' + property + (media ? ' / ' + media : ''));
    for (const [selector,properties] of Object.entries(contract.requiredRules)) properties.forEach(property => needRule(selector,property));
    for (const args of contract.breakpoints) needRule(...args);
    for (const [selector,property,value,file,source] of contract.cssTimings) {
      required(inventory.source.rules.some(rule=>rule.selector === selector && rule.declarations[property] === value),
        selector + ' / ' + property + ' esperado ' + value);
      if (file) required(fs.readFileSync(path.join(dir,'../../Sources/Cala',file),'utf8').includes(source), file + ' / ' + source);
    }
    for (const [name] of Object.entries(contract.namedThemes)) {
      for (const property of ['--bar-start','--bar-end','--theme-accent']) needRule(`.replica[data-theme="${name}"]`,property);
    }

    for (const rule of inventory.extracted.rules) {
      for (const [name, value] of Object.entries(rule.declarations)) {
        assert.ok(nonemptyCss(value), name + ' · declaración CSS vacía');
      }
    }
    const unaccounted = new Set(inventory.extracted.rules.flatMap(rule =>
      Object.entries(rule.declarations).map(([prop, value]) => JSON.stringify([rule.selector, rule.media, prop, value])),
    ));
    const typedPairs = [];
    let declared = 0, aliases = 0;
    for (const [parts, token] of flatten(tokens)) {
      const ref = token.$extensions?.[extension];
      const label = parts.join('.');
      if (!ref) {
        const alias = typeof token.$value === 'string' && token.$value.match(/^\{(.+)\}$/);
        const target = alias && alias[1].split('.').reduce((group, key) => group?.[key], tokens);
        if (!target || target.$type !== token.$type) discrepancies.push(label + ' · alias');
        aliases++;
        continue;
      }
      if (token.$value !== undefined) {
        const alias = typeof token.$value === 'string' && token.$value.match(/^\{(.+)\}$/);
        if (alias) {
          const path = alias[1].split('.');
          const target = path.reduce((group, key) => group?.[key], tokens);
          if (target?.$type !== token.$type || ref.value !== 'var(--' + path.at(-1) + ')') {
            discrepancies.push(label + ' · alias CSS');
          }
        } else typedPairs.push({label, type: token.$type, value: cssValue(token.$type, token.$value), css: ref.value});
      }
      const prop = ref.export || (ref.dictionary ? '--theme-' + parts.at(-1) : ref.property || '--' + parts.at(-1));
      const selector = ref.export || ref.condition ? ':root' : ref.selector || '[data-theme="' + parts[1] + '"]';
      const media = ref.media || [];
      const exportedMedia = ref.exportMedia ?? media;
      if (!unaccounted.has(JSON.stringify([selector, exportedMedia, prop, ref.value]))) {
        // Several semantic entries may point to the same declaration.
        const found = inventory.extracted.rules.some(rule => rule.selector === selector &&
          JSON.stringify(rule.media) === JSON.stringify(exportedMedia) && rule.declarations[prop] === ref.value);
        if (!found) discrepancies.push(label + ' · tokens.css');
      }
      unaccounted.delete(JSON.stringify([selector, exportedMedia, prop, ref.value]));

      if (ref.rule !== undefined) {
        const original = inventory.source.rules[ref.rule];
        const value = original?.declarations[ref.property] || authoredValue(ref);
        if (original?.selector !== ref.selector || JSON.stringify(original.media) !== JSON.stringify(media) ||
            !nonemptyCss(value) || value !== ref.value) discrepancies.push(label + ' · CSS del HTML');
      } else if (ref.dictionary) {
        const localized = inventory.themeNames[ref.dictionary]?.[ref.locale === 'en' ? 0 : 1];
        if (JSON.stringify(localized) !== ref.value) discrepancies.push(label + ' · diccionario');
      } else if (ref.condition) {
        if (!inventory.source.mediaQueries.includes(ref.condition)) discrepancies.push(label + ' · media query');
      } else if (ref.native && ref.script) {
        const source = fs.readFileSync(path.join(dir, '..', '..', ref.native), 'utf8');
        if (!source.includes(ref.script)) discrepancies.push(label + ' · evidencia Swift');
      }
      declared++;
    }
    for (const declaration of unaccounted) discrepancies.push('CSS sin ficha JSON · ' + declaration);
    const recordedFrames = Object.values(tokens.motion.keyframes).map(group => group.$extensions[extension].keyframes);
    const recordedProperties = Object.values(tokens.motion.interpolation).map(group => group.$extensions[extension].propertyRule);
    // The recorded rules hold Chromium's serialization. Reserialize them in the engine under test.
    const reserialized = await page.evaluate(groups => groups.map(rules => rules.map(rule => {
      const sheet = new CSSStyleSheet();
      sheet.replaceSync(rule);
      return sheet.cssRules.length === 1 ? sheet.cssRules[0].cssText : rule;
    })), [recordedFrames, recordedProperties]);
    for (const [label, recorded] of [['keyframes', reserialized[0]], ['properties', reserialized[1]]]) {
      const canonical = JSON.stringify(inventory.source[label]);
      if (canonical !== JSON.stringify(inventory.extracted[label]) || canonical !== JSON.stringify(recorded)) {
        discrepancies.push(label);
      }
    }
    const typedMismatches = await page.evaluate(pairs => {
      const properties = {color: 'color', shadow: 'box-shadow', fontFamily: 'font-family', cubicBezier: 'transition-timing-function'};
      const probe = document.createElement('div');
      probe.hidden = true;
      document.body.append(probe);
      const {style} = probe;
      function normalize(pair, value) {
        const property = properties[pair.type];
        if (!property) {
          return pair.type === 'duration' ? parseFloat(value) * (value.endsWith('ms') ? 1 : 1000) :
            pair.type === 'number' || pair.type === 'fontWeight' ? Number(value) : value;
        }
        style.removeProperty(property);
        style.setProperty(property, value);
        const declared = style.getPropertyValue(property);
        if (!declared) return undefined;
        return pair.type === 'shadow' ? getComputedStyle(probe).boxShadow : declared;
      }
      const mismatches = pairs.filter(pair => {
        const fromJson = normalize(pair, pair.value);
        const fromCss = normalize(pair, pair.css);
        return fromJson === undefined || fromCss === undefined || fromJson !== fromCss;
      }).map(pair => pair.label + ' · valor DTCG');
      probe.remove();
      return mismatches;
    }, typedPairs);
    assert.deepEqual([...discrepancies, ...typedMismatches], []);

    await page.reload();
    await page.waitForFunction(() => !!document.querySelector('[data-scene=hero] .native-bar'));
    await page.emulateMedia({reducedMotion: 'no-preference'});
    const durations = await page.evaluate(selectors => {
      // Measure state styles in the real cascade. For the autohide state use an temporary attribute. v12 keeps the bar visible during the demo.
      const replica = document.querySelector('[data-scene=hero]');
      const bar = replica.querySelector('.native-bar');
      bar.setAttribute('data-autohide', '');
      const overlay = replica.querySelector('.zone-overlay');
      const dwell = document.createElementNS('http://www.w3.org/2000/svg', 'svg');
      dwell.classList.add('dwell-ring');
      dwell.innerHTML = '<circle/><circle/>';
      replica.append(dwell);
      let swapping = false;
      try {
        return selectors.map(([selector, property]) => {
          if (selector === '.zone-overlay[data-swap]') {
            overlay.setAttribute('data-swap', '');
            swapping = true;
          }
          const element = document.querySelector(selector);
          return getComputedStyle(element).getPropertyValue(property);
        });
      } finally {
        if (swapping) overlay.removeAttribute('data-swap');
        bar.removeAttribute('data-autohide');
        dwell.remove();
      }
    }, contract.cssTimings);
    assert.deepEqual(durations, contract.cssTimings.map(([, , value]) => value));

    let computed = 0;
    for (const colorScheme of ['dark', 'light']) {
      await page.emulateMedia({colorScheme, reducedMotion: 'reduce'});
      for (const [width, height] of [[1440, 900], [1280, 700], [390, 844], [375, 844]]) {
        await page.setViewportSize({width, height});
        for (const locale of ['es', 'en']) {
          await page.locator('#language').selectOption(locale);
          const scenarios = await page.evaluate(({cssText, approvedCss, requiredRules}) => {
            selectWidget('system',false,false);
            const desktop = document.querySelector('[data-scene=hero]');
            const bar = desktop.querySelector('.native-bar');
            const panel = document.querySelector('[data-scene=widgets] .flyout');
            const read = (element, props) => props.map(prop => getComputedStyle(element).getPropertyValue(prop).trim());
            const snapshot = () => ({
              root: read(document.documentElement, [
                '--navy', '--navy-deep', '--mint', '--bg', '--surface', '--card', '--line', '--control-line',
                '--text', '--muted', '--accent', '--accent-ink', '--r-control', '--r-card',
                '--r-window','--desktop-shadow','--wrap', '--gutter', '--section', '--font', '--mono',
              ]),
              theme: read(desktop, ['--bar-height', '--bar-start', '--bar-end', '--theme-accent', '--ink']),
              bar: read(bar, ['height', 'background-image', 'backdrop-filter', 'border-radius','box-shadow','color']),
              hero: read(document.querySelector('h1'), ['font-size', 'font-weight', 'line-height', 'letter-spacing']),
              heading: read(document.querySelector('h2'), ['font-size', 'line-height']),
              panel: read(panel, ['width', 'border-radius', 'padding-top','background-color']),
            });
            const geometry = () => Object.entries(requiredRules).map(([selector, props]) =>
              [...document.querySelectorAll(selector)].map(node => read(node, props)));
            const style = document.createElement('style');
            style.textContent = cssText;
            const reference = document.createElement('style');
            reference.textContent = approvedCss;
            const productionSheets = [...document.styleSheets].filter(sheet => !sheet.disabled);
            return [...document.querySelectorAll('.theme-picker input')].map(input => {
              applyTheme(input.value,false);
              const before = snapshot();
              const productionGeometry = geometry();
              document.head.append(style);
              const after = snapshot();
              style.remove();
              for (const sheet of productionSheets) sheet.disabled = true;
              document.head.append(reference);
              const referenceGeometry = geometry();
              reference.remove();
              for (const sheet of productionSheets) sheet.disabled = false;
              const mismatches = Object.keys(requiredRules).filter((_, index) =>
                JSON.stringify(productionGeometry[index]) !== JSON.stringify(referenceGeometry[index]));
              return {theme: input.value, before, after, mismatches};
            });
          }, {cssText: css, approvedCss, requiredRules: contract.requiredRules});
          for (const {theme, before, after, mismatches} of scenarios) {
            assert.deepEqual(mismatches, [], `computed geometry / ${theme} / ${locale} / ${colorScheme} / ${width}×${height}`);
            assert.deepEqual(after, before, `${theme} / ${locale} / ${colorScheme} / ${width}×${height}`);
            assert.equal(before.bar[0], '48px', 'La barra tiene la altura nativa en todas las vistas');
            assert.equal(before.bar[3], '0px');
            assert.equal(before.panel[0], '420px');
            assert.equal(before.panel[1], '18px');
            assert.equal(before.panel[2], '18px');
            const lightReplica = theme === 'candy' || theme === 'snow' || theme === 'system' && colorScheme === 'light';
            assert.equal(before.panel[3], lightReplica ? 'rgb(255, 255, 255)' : 'rgb(37, 39, 45)');
            if (theme === 'system') {
              assert.equal(before.bar[1], 'none');
              assert.match(before.bar[2], /^blur/);
              assert.equal(before.theme[3], lightReplica ? '#007aff' : '#0a84ff');
            } else {
              assert.deepEqual(before.theme.slice(1,4),contract.namedThemes[theme]);
              assert.match(before.bar[1], /^linear-gradient\(to right/);
              assert.equal(before.bar[2], 'none');
            }
            computed++;
          }
        }
      }
    }
    assert.deepEqual(errors, []);
    console.log(JSON.stringify({declared, typed: typedPairs.length, aliases, computed, keyframes: inventory.source.keyframes.length, media:contract.media.length, script:Object.keys(contract.behaviors).length, swift:Object.values(contract.behaviors).filter(([,file])=>file).length + contract.cssTimings.filter(([, , ,file])=>file).length, joinCadenceMs: 15000, discrepancies: 0, empty: 0, consoleErrors: 0}));
  } finally {
    await browser.close();
  }
}

main().catch(error => {
  console.error(error);
  process.exitCode = 1;
});
