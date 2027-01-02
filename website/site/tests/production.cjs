const assert = require('node:assert/strict');
const { readFileSync } = require('node:fs');
const { join } = require('node:path');
const { launch, run, watch } = require('./_v12lib.cjs');
const { devices } = require(process.env.CALA_PLAYWRIGHT_MODULE);

const base = process.argv[2];
// WebKit has no CDP: touch drags there use touch PointerEvents on the hit element (as in v12-mobile).
const engine = process.argv[3] || 'chromium';
const origin = 'https://cala.pandatrack.app';
const download = 'https://github.com/MineiToshio/cala-taskbar/releases/latest/download/Cala.dmg';
const license = 'https://github.com/MineiToshio/cala-taskbar/blob/HEAD/LICENSE';
const paths = {
  home: { en: '/en/', es: '/es/' },
  privacy: { en: '/en/privacy/', es: '/es/privacidad/' },
  terms: { en: '/en/terms/', es: '/es/terminos/' },
};

const headSnapshot = markup => {
  const doc = markup ? new DOMParser().parseFromString(markup, 'text/html') : document;
  return {
    title: doc.title,
    canonical: doc.querySelector('link[rel=canonical]').getAttribute('href'),
    description: doc.querySelector('meta[name=description]').content,
    social: [...doc.querySelectorAll('meta[property^="og:"], meta[name^="twitter:"]')]
      .map(node => [node.getAttribute('property') || node.name, node.content]),
    application: JSON.parse(doc.querySelector('script[type="application/ld+json"]').textContent),
  };
};

async function textResponse(page, url) {
  const response = await page.evaluate(async url => {
    const response = await fetch(url);
    return { status: response.status, text: await response.text() };
  }, url);
  assert.equal(response.status, 200, url);
  return response.text;
}

async function assertAnalytics(page) {
  const { analyticsScript } = await import('../src/posthog.mjs');
  const key = 'phc_cala_test';
  const endpoint = '/ingest/i/v0/e/';
  const suffix = '?analytics-test&email=sample%40example.invalid#private-fragment';
  const landing = base + '/en/index.html' + suffix;
  const early = base + '/en/' + suffix.replace('analytics-test', 'analytics-test=early');
  const source = 'https://cala-referrer.example';
  const captured = [];
  await page.route(/^https?:\/\/[^/]+\/(en|es)\/(?:index\.html)?\?analytics-test/, route => {
    const requested = new URL(route.request().url());
    const locale = requested.pathname.split('/')[1];
    const html = readFileSync(join(__dirname, '../out', locale, 'index.html'), 'utf8')
      .replace('<head>', () => '<head><script>' + analyticsScript(key) + '</script>')
      .replace('<script id="cala-scene">', scene => requested.searchParams.get('analytics-test') === 'early'
        ? '<script src="/analytics-test-gate.js"></script>' + scene : scene);
    return route.fulfill({ contentType: 'text/html', body: html });
  });
  await page.route(source + '/**', route => route.fulfill({
    contentType: 'text/html',
    body: `<a href="${base}/${suffix.replaceAll('&', '&amp;')}">Cala</a>`,
  }));
  let releaseRuntime;
  const pending = new Promise(resolve => { releaseRuntime = resolve; });
  await page.route(base + '/analytics-test-gate.js', async route => {
    await pending;
    await route.fulfill({ contentType: 'text/javascript', body: '' });
  });
  await page.route(base + '/ingest/**', async route => {
    const request = route.request();
    captured.push({ url: request.url(), method: request.method(), headers: request.allHeaders(),
      data: request.postDataJSON() });
    await route.fulfill({ json: { status: 1 } });
  });
  const nextIngestion = () => page.waitForResponse(base + endpoint);
  async function assertEvents(expected) {
    assert.equal(captured.length, expected.length);
    for (const [i, [locale, placement, referrer]] of expected.entries()) {
      const { url, method, headers, data } = captured[i];
      assert.equal(url, base + endpoint);
      assert.equal(method, 'POST');
      const actualHeaders = await headers;
      assert.equal(actualHeaders.cookie, undefined);
      assert.equal(actualHeaders.referer, undefined);
      const pathname = paths.home[locale];
      assert.equal(data.api_key, key);
      assert.equal(data.distinct_id, captured[0].data.distinct_id);
      assert.equal(data.event, placement ? 'download_clicked' : '$pageview');
      assert.deepEqual(data.properties, {
        $current_url: base + pathname,
        $pathname: pathname,
        $referrer: referrer,
        $process_person_profile: false,
        ...(placement && { locale, placement }),
      });
    }
    captured.length = 0;
  }
  try {
    const earlyPageview = nextIngestion();
    await page.goto(early, { waitUntil: 'commit', referer: base + '/en/terms/?ticket=private' });
    // The scene runtime is still blocked, so only the head listener can see this click.
    const earlyDownload = page.waitForRequest(request =>
      request.url() === base + endpoint && request.postDataJSON().event === 'download_clicked');
    const state = await page.locator('#intro [data-download]').evaluate(link => {
      const ready = !!document.querySelector('[data-scene=hero] .native-bar');
      link.click();
      return { ready, writes: window.storageWrites, test: localStorage.getItem('test'),
        requests: window.analyticsRequests };
    });
    assert.deepEqual(state, {
      ready: false, writes: [], test: 'preserve',
      requests: Array.from({ length: 2 }, () =>
        ({ keepalive: true, credentials: 'omit', referrerPolicy: 'no-referrer' })),
    });
    // Leave immediately, before initialization and without waiting for ingestion.
    await page.goto(base + '/en/privacy/');
    await Promise.all([earlyPageview, earlyDownload]);
    await assertEvents([['en', null, base], ['en', 'intro', base]]);

    await Promise.all([nextIngestion(), page.goto(landing, { referer: source + '/private?ticket=secret' })]);
    const matrix = [['en', null, source]];
    for (const locale of ['en', 'es']) {
      await page.locator('#language').selectOption(locale);
      for (const section of ['intro', 'install']) {
        const link = page.locator('#' + section + ' [data-download]');
        await Promise.all([nextIngestion(), link.click()]);
        matrix.push([locale, section, source]);
      }
    }
    await assertEvents(matrix);

    await page.goto(source + '/landing?private=1');
    await Promise.all([nextIngestion(), page.getByRole('link', { name: 'Cala' }).click()]);
    await page.waitForURL(base + '/es/' + suffix);
    assert.equal(await page.evaluate(() => new URL(document.referrer).pathname), '/');
    await assertEvents([['es', null, '$direct']]);
    assert.deepEqual(await page.evaluate(() => window.storageWrites), []);
  } finally {
    releaseRuntime();
  }
}

async function assertPhoneControls(page) {
  const cdp = engine === 'chromium' ? await page.context().newCDPSession(page) : null;
  const synth = (type, x, y) => page.evaluate(([type, x, y]) => {
    document.elementFromPoint(x, y).dispatchEvent(new PointerEvent(type, {
      bubbles: true, cancelable: true, composed: true, pointerId: 7, pointerType: 'touch', isPrimary: true,
      clientX: x, clientY: y, buttons: type === 'pointerup' ? 0 : 1,
    }));
  }, [type, x, y]);
  const touch = (type, x, y) => cdp
    ? cdp.send('Input.dispatchTouchEvent', { type, touchPoints: type === 'touchEnd' ? [] : [{ x, y }] })
    : synth({ touchStart: 'pointerdown', touchMove: 'pointermove', touchEnd: 'pointerup' }[type], x, y);
  for (const width of [375, 320]) {
    await page.setViewportSize({ width, height: 812 });
    await page.goto(base + '/es/#widgets?w=calendar');
    const title = page.locator('#sheet-title');
    const calendar = await title.textContent();
    for (const id of ['sheet-prev', 'sheet-next', 'sheet-close']) {
      assert.ok(await page.locator('#' + id).evaluate(button => {
        const rect = button.getBoundingClientRect();
        return rect.top >= 0 && rect.bottom <= innerHeight &&
          button.contains(document.elementFromPoint(rect.x + rect.width / 2, rect.y + rect.height / 2));
      }), width + ' px calendar: ' + id);
    }
    await page.locator('#sheet-prev').tap();
    assert.notEqual(await title.textContent(), calendar);
    await page.locator('#sheet-next').tap();
    assert.equal(await title.textContent(), calendar);
    await page.locator('#sheet-close').tap();
    assert.ok(await page.locator('#widget-sheet').isHidden());

    await page.goto(base + '/es/');
    const copy = page.locator('[data-mobile-copy]');
    assert.ok(await copy.evaluate(button => {
      const specs = document.querySelector('#hero-rest .specs').getBoundingClientRect();
      const rect = button.getBoundingClientRect();
      const desktop = document.querySelector('.hero-display').getBoundingClientRect();
      return Math.max(specs.bottom, rect.bottom) <= desktop.top &&
        button.contains(document.elementFromPoint(rect.x + rect.width / 2, rect.y + rect.height / 2));
    }), width + ' px hero actions have room');
    await copy.tap();
    assert.deepEqual(await page.evaluate(() => window.copied), [origin + '/es/']);

    await page.locator('#setup [data-scene=themes]').scrollIntoViewIfNeeded();
    const pins = page.locator('[data-scene=themes] .bar-app:not([hidden])');
    await pins.nth(1).waitFor();
    // At the largest icon size, the compact bar must still support a touch reorder.
    await page.locator('#setup-icon').evaluate(input => {
      input.value = input.max;
      input.dispatchEvent(new Event('input', { bubbles: true }));
    });
    await pins.nth(1).scrollIntoViewIfNeeded();
    const order = () => pins.evaluateAll(buttons => buttons.map(button => button.dataset.app));
    const before = await order();
    assert.equal(before.length, 2, width + ' px Setup pins');
    const first = await pins.first().boundingBox();
    const second = await pins.nth(1).boundingBox();
    const y = second.y + second.height / 2;
    const start = second.x + second.width / 2;
    const end = first.x + first.width / 4;
    await touch('touchStart', start, y);
    for (let step = 1; step <= 6; step++) await touch('touchMove', start + (end - start) * step / 6, y);
    await touch('touchEnd', end, y);
    assert.deepEqual(await order(), before.reverse(), width + ' px Setup touch reorder');
  }
}

async function assertCopyDevices() {
  const mac = 'Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 Version/18.1 Safari/605.1.15';
  const ipad = devices['iPad (gen 7)'];
  for (const [name, options, visible] of [
    ['iPhone SE', devices['iPhone SE'], true],
    ['iPad', ipad, true],
    ['iPadOS desktop UA', { ...ipad, userAgent: mac, isMobile: false }, true],
    ['Android', devices['Pixel 7'], true],
    ['desktop Mac', { userAgent: mac, viewport: { width: 1440, height: 900 } }, false],
  ]) {
    const browser = await launch(engine);
    try {
      const page = await browser.newPage({ ...options, reducedMotion: 'reduce' });
      await page.addInitScript(desktopIpad => {
        Object.defineProperty(navigator, 'userAgentData', { value: undefined });
        if (desktopIpad) Object.defineProperty(navigator, 'maxTouchPoints', { value: 5 });
      }, name === 'iPadOS desktop UA');
      await page.goto(base + '/es/');
      assert.equal(await page.locator('[data-mobile-copy]').isVisible(), visible, name + ' Copy link');
      assert.ok(await page.locator('#intro [data-download]').isVisible(), name + ' Download');
    } finally {
      await browser.close();
    }
  }
}

async function assertSetupBar(page) {
  const faces = ['wifi', 'system', 'volume', 'battery', 'calendar'];
  for (const [width, pins, expectedFaces] of [
    [1440, 4, faces], [1024, 3, faces], [500, 3, faces],
    [375, 2, ['system']], [320, 2, ['system']],
  ]) {
    await page.setViewportSize({ width, height: 812 });
    await page.goto(base + '/en/?setup-width=' + width + '#setup');
    const bar = page.locator('[data-scene=themes] .native-bar');
    await bar.waitFor();
    const visibleFaces = bar.locator('[data-face]');
    assert.deepEqual(await visibleFaces.evaluateAll(nodes => nodes.map(node => node.dataset.face)), expectedFaces, width + ' px faces');
    assert.equal(await bar.locator('.bar-app:not([hidden])').count(), pins, width + ' px pins');
    if (width === 320) {
      await bar.locator('[data-face=system]').click({ button: 'right' });
      await page.locator('[data-scene=themes]').getByRole('menuitem', { name: 'Hide', exact: true }).click();
      assert.equal(await visibleFaces.count(), 0, '320 px Hide removes System');
    }
  }
}

async function assertRootLanguage(page) {
  const config = require('../vercel.json');
  assert.ok(!config.redirects?.some(rule => rule.source === '/'));
  assert.equal(config.framework, null);
  assert.equal(config.buildCommand, 'npm run build');
  assert.equal(config.installCommand, 'npm ci');
  assert.equal(config.outputDirectory, 'out');
  assert.equal(config.trailingSlash, undefined, 'Vercel must leave POST paths intact');
  assert.deepEqual(config.rewrites.map(rule => rule.source),
    ['/ingest/i/v0/e/', '/ingest/i/v0/e', '/ingest/static/:path*', '/ingest/array/:path*', '/ingest/:path*']);
  for (const rule of config.rewrites.slice(0, 2)) {
    assert.equal(rule.destination, 'https://us.i.posthog.com/i/v0/e/');
  }
  await page.addInitScript(() => {
    if (location.pathname !== '/') return;
    const browser = new URLSearchParams(location.search).get('browser');
    if (!browser) return;
    localStorage.removeItem('cala-website-language');
    Object.defineProperty(navigator, 'languages', { value: browser.split(',') });
  });
  for (const [languages, selected] of [['fr,es,en', 'es'], ['fr,en,es', 'en'], ['fr', 'en']]) {
    const suffix = '?browser=' + languages + '#install';
    const destination = base + paths.home[selected] + suffix;
    await page.goto(base + '/' + suffix, { waitUntil: 'commit' });
    await page.waitForURL(destination);
    assert.equal(await page.locator('#language').inputValue(), selected);
  }
}

async function assertAlternates(page, localized) {
  const links = await page.locator('link[rel=alternate][hreflang]').evaluateAll(nodes =>
    Object.fromEntries(nodes.map(node => [node.hreflang, node.href])));
  assert.deepEqual(links, {
    en: origin + localized.en,
    es: origin + localized.es,
    'x-default': origin + localized.en,
  });
}

run(async () => {
  await assertCopyDevices();
  const browser = await launch(engine);
  try {
    // Use English system settings and an Android viewport for both routes.
    const page = await browser.newPage({
      locale: 'en-US', isMobile: true, hasTouch: true,
      viewport: { width: 390, height: 844 }, userAgent: 'Mozilla/5.0 (Linux; Android 13)',
      reducedMotion: 'reduce',
    });
    const errors = watch(page);
    const analytics = [];
    page.on('request', request => {
      const url = new URL(request.url());
      if (/(^|\.)posthog\.(com|io)$/.test(url.hostname) || /^\/ingest(?:\/|$)/.test(url.pathname)) {
        analytics.push(url.href);
      }
    });
    await page.addInitScript(() => {
      window.copied = [];
      document.addEventListener('DOMContentLoaded', () => {
        window.initialScene = {
          desktop: document.querySelectorAll('[data-scene=hero] .sample-window').length,
          tiles: document.querySelectorAll('.widget-tile').length,
          permission: document.querySelector('#perm-sentence')?.textContent,
        };
      }, { once: true });
      if (location.search.startsWith('?analytics-test')) {
        localStorage.setItem('test', 'preserve');
        window.storageWrites = [];
        window.analyticsRequests = [];
        for (const method of ['setItem', 'removeItem']) {
          const original = Storage.prototype[method];
          Storage.prototype[method] = function (...args) {
            window.storageWrites.push([method, ...args]);
            return original.apply(this, args);
          };
        }
        const cookie = Object.getOwnPropertyDescriptor(Document.prototype, 'cookie');
        Object.defineProperty(Document.prototype, 'cookie', {
          ...cookie,
          set(value) {
            window.storageWrites.push(['cookie', value]);
            cookie.set.call(this, value);
          },
        });
        const fetchOriginal = window.fetch;
        window.fetch = (url, options) => {
          if (url.startsWith('/ingest/')) window.analyticsRequests.push({
            keepalive: options.keepalive,
            credentials: options.credentials,
            referrerPolicy: options.referrerPolicy,
          });
          return fetchOriginal(url, options);
        };
      }
      Object.defineProperty(navigator.clipboard, 'writeText', {
        configurable: true,
        value: async value => { window.copied.push(value); },
      });
      // Keep the browser on the page while the real download listeners run.
      document.addEventListener('click', event => {
        if (event.target.closest('[data-download]')) event.preventDefault();
      });
    });

    for (const locale of ['es', 'en']) {
      const response = await page.goto(base + paths.home[locale] + '?ref=tests#install');
      assert.equal(response.status(), 200);
      await page.locator('[data-scene=hero] .native-bar').waitFor({state: 'attached'});
      const copy = require('../src/i18n/' + locale + '.json');
      assert.equal(await page.locator('html').getAttribute('lang'), locale);
      assert.equal(await page.locator('#language').inputValue(), locale);
      assert.equal(await page.title(), copy.title);
      assert.equal(await page.locator('[data-i18n=heroTitle]').innerText(), copy.heroTitle);
      const initial = await page.evaluate(() => window.initialScene);
      assert.ok(initial.desktop > 0, 'sample desktop at DOMContentLoaded');
      assert.equal(initial.tiles, 21, 'widgets at DOMContentLoaded');
      assert.equal(initial.permission, copy.accessPurpose, 'localized permission at DOMContentLoaded');
      assert.equal(await page.locator('meta[name=color-scheme]').getAttribute('content'), 'dark light');
      await assertAlternates(page, paths.home);
      const app = JSON.parse(await page.locator('script[type="application/ld+json"]').textContent());
      assert.deepEqual([app['@type'], app.name, app.inLanguage, app.downloadUrl],
        ['SoftwareApplication', 'Cala', locale, download]);
      assert.ok(!Object.hasOwn(app, 'softwareVersion'));
      assert.equal(app.license, license);
      assert.deepEqual(await page.locator('[data-license]').evaluateAll(links => links.map(link => link.href)),
        [license, license]);
      assert.doesNotMatch(await page.locator('body').innerText(), /\bCala\s+v?\d+\.\d+\.\d+\b/i);

      for (const section of ['#privacy', 'footer.site-footer']) {
        for (const kind of ['privacy', 'terms']) {
          const link = page.locator(section + ' a[data-legal-page=' + kind + ']');
          assert.equal(await link.getAttribute('href'), paths[kind][locale]);
          assert.equal(await link.innerText(), copy['legal.' + kind]);
        }
      }

      const svgs = await page.locator('.bar-app .app-image').evaluateAll(images =>
        [...new Set(images.map(image => image.getAttribute('src')))]);
      assert.ok(svgs.length >= 4, svgs.join(', '));
      const fictionalApps = await page.evaluate(() => ['chrome', 'slack'].map(id => {
        const node = document.createElement('template');
        node.innerHTML = appImage(id);
        return [appName(id), node.content.firstElementChild.getAttribute('src')];
      }));
      assert.deepEqual(fictionalApps, [['Lumen', '/app-icons/chrome.svg'], ['Parley', '/app-icons/slack.svg']]);
      for (const src of [...svgs, ...fictionalApps.map(([, src]) => src)]) {
        assert.match(src, /^\/app-icons\/[a-z]+\.svg$/);
        assert.match(await textResponse(page, base + src), /<svg\b/);
      }

      assert.ok(await page.locator('[data-mobile-copy]').isVisible(), 'mobile copy control');
      await page.locator('[data-mobile-copy]').tap();
      await page.waitForFunction(() => window.copied.length === 1);
      assert.deepEqual(await page.evaluate(() => window.copied), [origin + paths.home[locale]]);

      const other = locale === 'en' ? 'es' : 'en';
      const snapshot = await page.evaluate(headSnapshot);
      const otherMarkup = await textResponse(page, base + paths.home[other]);
      const otherSnapshot = await page.evaluate(headSnapshot, otherMarkup);
      await page.evaluate(() => {
        displays.hero.toggleDesktop();
        history.pushState(null, '', '#faq');
      });
      await page.locator('#language').selectOption(other);
      assert.equal(page.url(), base + paths.home[other] + '?ref=tests#faq');
      assert.equal(await page.locator('html').getAttribute('lang'), other);
      assert.equal(await page.locator('#privacy a[data-legal-page=privacy]').getAttribute('href'), paths.privacy[other]);
      assert.deepEqual(await page.evaluate(headSnapshot), otherSnapshot);
      await assertAlternates(page, paths.home);
      await page.locator('[data-mobile-copy]').tap();
      await page.waitForFunction(() => window.copied.length === 2);
      assert.deepEqual(await page.evaluate(() => window.copied), [origin + paths.home[locale], origin + paths.home[other]]);
      await page.goBack();
      assert.equal(page.url(), base + paths.home[locale] + '?ref=tests#install');
      assert.equal(await page.locator('#language').inputValue(), locale);
      assert.equal(await page.locator('html').getAttribute('lang'), locale);
      assert.equal(await page.locator('#privacy a[data-legal-page=privacy]').getAttribute('href'), paths.privacy[locale]);
      assert.deepEqual(await page.evaluate(headSnapshot), snapshot);
      assert.ok(await page.evaluate(() => displays.hero.desktopSnapshot?.windows.size > 0), 'Back preserves desktop state');
      await page.goForward();
      assert.equal(await page.locator('#language').inputValue(), other);
      assert.deepEqual(await page.evaluate(headSnapshot), otherSnapshot);
      await page.locator('#language').selectOption(locale);

      await page.evaluate(() => {
        Object.defineProperty(navigator.clipboard, 'writeText', {
          value: async () => { throw new Error('Clipboard unavailable'); },
        });
        document.execCommand = () => false;
      });
      await page.locator('[data-mobile-copy]').tap();
      const fallback = page.locator('[data-manual-copy] input');
      await fallback.waitFor();
      assert.equal(await fallback.inputValue(), origin + paths.home[locale]);
      assert.ok(await fallback.evaluate(input => document.activeElement === input &&
        input.selectionStart === 0 && input.selectionEnd === input.value.length));
      await page.locator('[data-close-copy]').tap();
      assert.ok(await fallback.isHidden());

      assert.equal(await page.locator('#cala-analytics').count(), 0, 'no-key build');
      const links = page.locator('[data-download]');
      assert.ok(await links.count() >= 2, 'hero and install download links');
      assert.deepEqual(await links.evaluateAll(nodes => [...new Set(nodes.map(node => node.href))]), [download]);
      await links.evaluateAll(nodes => nodes.forEach(node => node.click()));

      for (const kind of ['privacy', 'terms']) {
        const legal = await page.goto(base + paths[kind][locale]);
        assert.equal(legal.status(), 200);
        assert.equal(await page.locator('html').getAttribute('lang'), locale);
        assert.ok((await page.locator('main').innerText()).includes(copy['legal.' + kind]));
        await assertAlternates(page, paths[kind]);
      }
    }

    const files = {};
    for (const filename of ['sitemap.xml', 'robots.txt', 'llms.txt']) {
      files[filename] = await textResponse(page, base + '/' + filename);
    }
    for (const localized of Object.values(paths)) {
      for (const path of Object.values(localized)) {
        assert.ok(files['sitemap.xml'].includes('<loc>' + origin + path + '</loc>'), path);
        assert.ok(files['llms.txt'].includes(origin + path), path);
      }
    }
    assert.ok(files['robots.txt'].includes('Sitemap: ' + origin + '/sitemap.xml'));
    assert.ok(files['llms.txt'].includes(download));
    for (const path of Object.values(paths.home)) assert.ok(files['llms.txt'].includes(origin + path + '#install'));
    const weatherSummary=files['llms.txt'].split('\n').find(line=>line.includes('Weather tray widget'));
    assert.match(weatherSummary,/six-hour forecast, a seven-day forecast/);
    assert.doesNotMatch(weatherSummary,/yesterday|five days/i);
    await assertPhoneControls(page);
    await assertSetupBar(page);
    await assertRootLanguage(page);
    assert.deepEqual(analytics, []);
    await assertAnalytics(page);
    assert.deepEqual(errors, []);
    console.log('Localized head and history, first render at DOMContentLoaded, copy on iPhone/iPad/Android, Setup controls and Hide, EN/ES × Intro/Install downloads, storage-free keepalive and sanitized attribution');
  } finally {
    await browser.close();
  }
});
