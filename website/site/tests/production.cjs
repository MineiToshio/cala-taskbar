const assert = require('node:assert/strict');
const { launch, run, watch } = require('./_v12lib.cjs');

const base = process.argv[2];
const origin = 'https://cala.pandatrack.app';
const download = 'https://github.com/MineiToshio/cala-taskbar/releases/latest';
const paths = {
  home: { en: '/en/', es: '/es/' },
  privacy: { en: '/en/privacy/', es: '/es/privacidad/' },
  terms: { en: '/en/terms/', es: '/es/terminos/' },
};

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
  const browser = await launch('chromium');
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
      window.captures = [];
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
      await assertAlternates(page, paths.home);
      const app = JSON.parse(await page.locator('script[type="application/ld+json"]').textContent());
      assert.deepEqual([app['@type'], app.name, app.inLanguage, app.downloadUrl],
        ['SoftwareApplication', 'Cala', locale, download]);
      assert.ok(!Object.hasOwn(app, 'softwareVersion'));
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
        const icon = await page.request.get(base + src);
        assert.equal(icon.status(), 200);
        assert.match(await icon.text(), /<svg\b/);
      }

      assert.ok(await page.locator('[data-mobile-copy]').isVisible(), 'mobile copy control');
      await page.locator('[data-mobile-copy]').tap();
      await page.waitForFunction(() => window.copied.length === 1);
      assert.deepEqual(await page.evaluate(() => window.copied), [origin + paths.home[locale]]);

      const other = locale === 'en' ? 'es' : 'en';
      await page.locator('#language').selectOption(other);
      assert.equal(page.url(), base + paths.home[other] + '?ref=tests#install');
      assert.equal(await page.locator('html').getAttribute('lang'), other);
      assert.equal(await page.locator('#privacy a[data-legal-page=privacy]').getAttribute('href'), paths.privacy[other]);
      await page.locator('[data-mobile-copy]').tap();
      await page.waitForFunction(() => window.copied.length === 2);
      assert.deepEqual(await page.evaluate(() => window.copied), [origin + paths.home[locale], origin + paths.home[other]]);
      await page.locator('#language').selectOption(locale);
      assert.equal(page.url(), base + paths.home[locale] + '?ref=tests#install');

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

      assert.equal(await page.evaluate(() => typeof window.posthog), 'undefined', 'no-key build');
      const links = page.locator('[data-download]');
      assert.ok(await links.count() >= 2, 'hero and install download links');
      assert.deepEqual(await links.evaluateAll(nodes => [...new Set(nodes.map(node => node.href))]), [download]);
      // Stub the SDK after observing no-key navigation and interactions.
      await page.evaluate(() => { window.posthog = { capture: (...args) => window.captures.push(args) }; });
      // The desktop download links are present in the mobile layout's HTML but hidden by CSS.
      await links.evaluateAll(nodes => nodes.forEach(node => node.click()));
      const placements = await links.evaluateAll(nodes => nodes.map(node => node.closest('section[id]').id));
      assert.ok(placements.includes('intro') && placements.includes('install'));
      assert.deepEqual(await page.evaluate(() => window.captures),
        placements.map(placement => ['download_clicked', { locale, placement }]));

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
      const response = await page.request.get(base + '/' + filename);
      assert.equal(response.status(), 200, filename);
      files[filename] = await response.text();
    }
    for (const localized of Object.values(paths)) {
      for (const path of Object.values(localized)) {
        assert.ok(files['sitemap.xml'].includes('<loc>' + origin + path + '</loc>'), path);
        assert.ok(files['llms.txt'].includes(origin + path), path);
      }
    }
    assert.ok(files['robots.txt'].includes('Sitemap: ' + origin + '/sitemap.xml'));
    assert.ok(files['llms.txt'].includes(download));
    assert.deepEqual(analytics, []);
    assert.deepEqual(errors, []);
    console.log('EN/ES routes, hash and query, legal alternates and links, JSON-LD, SVGs, copy, download capture, no-key traffic and indexing files');
  } finally {
    await browser.close();
  }
});
