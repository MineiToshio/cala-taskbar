const assert = require('node:assert/strict');
const { launch, run } = require('./_v12lib.cjs');
const instructions = require('./installation-copy.json');

const base = process.argv[2];
const engine = process.argv[3] || 'chromium';
const download = 'https://github.com/MineiToshio/cala-taskbar/releases/latest/download/Cala.dmg';

const labels = {
  en: ['“Cala” Not Opened', 'Apple could not verify…', 'Done', 'Move to Trash', 'System Settings', 'Open Anyway'],
  es: ['No se abrió “Cala”', 'Apple no pudo verificar…', 'Listo', 'Mover al basurero', 'Configuración del Sistema', 'Abrir de todos modos'],
  'es-ES': ['No se ha abierto Cala', 'Apple no pudo verificar…', 'Aceptar', 'Trasladar a la Papelera', 'Ajustes del Sistema', 'Abrir igualmente'],
};
const countWords = text => (text.match(/[\p{L}\p{N}]+(?:[.'’\-][\p{L}\p{N}]+)*/gu) || []).length;
const viewports = [
  { width: 390, height: 844, maxHeight: 760 },
  { width: 768, height: 900 },
  { width: 861, height: 900 },
  { width: 940, height: 900 },
  { width: 961, height: 900 },
  { width: 1440, height: 960, maxHeight: 560 },
];

async function assertLabels(page, locale) {
  const install = page.locator('#install');
  for (const [index, key] of ['warningTitle', 'warningHint', 'done', 'trash', 'settings', 'openAnyway'].entries()) {
    const labelsInMarkup = await install.locator(`[data-i18n="install.${key}"]`).allTextContents();
    assert.ok(labelsInMarkup.length, key);
    assert.deepEqual([...new Set(labelsInMarkup)], [labels[locale][index]], locale + ' ' + key);
  }
  assert.equal(await page.locator('#unlock .install-os-primary [data-i18n]').textContent(), labels[locale][2]);
  assert.equal(await page.locator('#unlock .install-os-muted [data-i18n]').textContent(), labels[locale][3]);
  assert.equal(await page.locator('#unlock .install-os-primary .install-cursor').count(), 1);
}

async function assertInstructions(route, locale, version, visible) {
  const captions = route.locator(':scope > li > .install-caption > span:last-child');
  const actual = (await captions.allTextContents()).map(text => text.replace(/\s+/g, ' ').trim());
  assert.deepEqual(actual, instructions[locale][version], `${locale} macOS ${version}`);
  for (const [index, caption] of (await captions.all()).entries()) {
    assert.equal(await caption.isVisible(), visible, `${locale} macOS ${version} step ${index + 1}`);
  }
}

async function assertRoutes(page, locale, javaScriptEnabled) {
  const modern = page.locator('#install-route-15');
  const sonoma = page.locator('#install-route-14');
  const selector = page.locator('.install-versions');
  assert.equal(await modern.locator(':scope > li').count(), 4);
  assert.equal(await sonoma.locator(':scope > li').count(), 3);
  assert.deepEqual(await modern.locator('.install-number').allTextContents(), ['1', '2', '3', '4']);
  assert.deepEqual(await sonoma.locator('.install-number').allTextContents(), ['1', '2', '3']);
  assert.ok(await modern.isVisible());
  assert.equal(await sonoma.isVisible(), !javaScriptEnabled);
  assert.equal(await selector.isVisible(), javaScriptEnabled);
  assert.equal(await page.locator('#install details[open]').count(), 0);
  await assertLabels(page, locale);
  await assertInstructions(modern, locale, '15', true);
  await assertInstructions(sonoma, locale, '14', !javaScriptEnabled);
  if (!javaScriptEnabled) {
    assert.ok(await page.locator('#install-heading-15').isVisible());
    assert.ok(await page.locator('#install-heading-14').isVisible());
    return;
  }

  const radio15 = page.locator('#install-macos-15');
  const radio14 = page.locator('#install-macos-14');
  assert.equal(await radio15.isChecked(), true);
  await radio15.focus();
  await radio15.press('ArrowRight');
  assert.equal(await radio14.isChecked(), true);
  assert.ok(await modern.isHidden());
  assert.ok(await sonoma.isVisible());

  for (const { width, height, maxHeight } of viewports) {
    await page.setViewportSize({ width, height });
    for (const colorScheme of ['light', 'dark']) {
      await page.emulateMedia({ colorScheme });
      for (const [version, route] of [['15', modern], ['14', sonoma]]) {
        await page.locator(`label[for="install-macos-${version}"]`).click();
        assert.ok(await route.isVisible());
        const other = version === '15' ? sonoma : modern;
        assert.ok(await other.isHidden());
        await assertInstructions(route, locale, version, true);
        await assertInstructions(other, locale, version === '15' ? '14' : '15', false);
        const scope = `${locale}, ${width}px, ${colorScheme}, macOS ${version}`;
        const visible = await page.locator('#install').locator(
          '.install-header, .install-versions label, .install-steps:not([hidden]), .install-more summary'
        ).allInnerTexts();
        const words = countWords(visible.join(' '));
        assert.ok(words <= 90, `${scope}: ${words} words`);
        for (const line of await route.locator('.install-caption > span:last-child').allInnerTexts()) {
          assert.ok(countWords(line) <= 12, line);
        }
        const layout = await page.locator('#install').evaluate(section => {
          const bounds = section.getBoundingClientRect();
          const route = section.querySelector('.install-steps:not([hidden])');
          const steps = [...route.children];
          const visualLabels = route.querySelectorAll('.install-drop > span, .install-os-button [data-i18n]');
          const textRects = node => {
            const range = document.createRange();
            range.selectNodeContents(node);
            return [...range.getClientRects()];
          };
          const inside = (rect, containing) => rect.left >= containing.left - 1 && rect.right <= containing.right + 1 &&
            rect.top >= containing.top - 1 && rect.bottom <= containing.bottom + 1;
          const settingsPath = route.querySelector('.install-settings-path');
          const settingsButton = route.querySelector('.install-security .install-os-primary');
          const settingsCursor = settingsButton?.querySelector('.install-cursor').getBoundingClientRect();
          return {
            height: bounds.height,
            stacked: steps[0].getBoundingClientRect().top < steps[1].getBoundingClientRect().top - 1,
            overflow: [...section.querySelectorAll('.install-header, .install-versions, .install-steps:not([hidden]) *, .install-more summary')]
              .some(node => [...node.getClientRects()].some(rect => rect.right > bounds.right + 1 || rect.left < bounds.left - 1)),
            brokenLabel: [...visualLabels].some(node => textRects(node).length !== 1),
            clippedButton: [...route.querySelectorAll('.install-os-button')].some(button => {
              const buttonBounds = button.getBoundingClientRect();
              const windowBounds = button.closest('.install-window').getBoundingClientRect();
              const label = button.querySelector('[data-i18n]');
              return !inside(buttonBounds, windowBounds) ||
                textRects(label).some(rect => !inside(rect, buttonBounds));
            }),
            separatePath: !settingsPath || (getComputedStyle(settingsPath).display === 'block' &&
              settingsPath.getBoundingClientRect().bottom <= textRects(settingsPath.nextElementSibling.firstElementChild)[0].top + 1),
            cursorOverlapsLabel: settingsButton ? textRects(settingsButton.querySelector('[data-i18n]'))
              .some(rect => rect.left < settingsCursor.right && rect.right > settingsCursor.left &&
                rect.top < settingsCursor.bottom && rect.bottom > settingsCursor.top) : false,
            captionSize: parseFloat(getComputedStyle(route.querySelector('.install-caption')).fontSize),
            targets: [...section.querySelectorAll('.install-header .button, .install-versions label, .install-more summary')]
              .map(node => node.getBoundingClientRect().height),
          };
        });
        if (maxHeight) assert.ok(layout.height <= maxHeight, `${scope}: ${layout.height}px tall`);
        assert.equal(layout.stacked, width <= 960, `${scope}: breakpoint`);
        assert.equal(layout.overflow, false, `${scope}: horizontal overflow`);
        assert.equal(layout.brokenLabel, false, `${scope}: broken label`);
        assert.equal(layout.clippedButton, false, `${scope}: clipped button`);
        assert.equal(layout.separatePath, true, `${scope}: settings path and action run together`);
        assert.equal(layout.cursorOverlapsLabel, false, `${scope}: cursor overlaps the settings button label`);
        assert.ok(layout.captionSize >= 15, scope);
        assert.ok(layout.targets.every(size => size >= 44), scope);
      }
    }
  }
  await page.setViewportSize({ width: 1440, height: 960 });
  await page.locator('label[for=install-macos-15]').click();
}

run(async () => {
  for (const javaScriptEnabled of [true, false]) {
    const browser = await launch(engine);
    try {
      const context = await browser.newContext({ javaScriptEnabled, locale: 'es-MX', reducedMotion: 'reduce' });
      const page = await context.newPage();
      await context.route(download, route => route.fulfill({
        contentType: 'application/octet-stream',
        headers: { 'content-disposition': 'attachment; filename="Cala.dmg"' },
        body: 'DMG fixture',
      }));
      await page.addInitScript(() => {
        window.installScroll = [];
        const scrollIntoView = Element.prototype.scrollIntoView;
        Element.prototype.scrollIntoView = function (options) {
          if (this.id === 'install') window.installScroll.push(options.behavior);
          return scrollIntoView.call(this, options);
        };
        Object.defineProperty(navigator.clipboard, 'writeText', {
          configurable: true,
          value: async value => { window.installCopied = value; },
        });
      });

      for (const locale of ['en', 'es']) {
        const url = base + '/' + locale + '/';
        const copy = require('../src/i18n/' + locale + '.json');
        await page.goto(url);
        await assertRoutes(page, locale, javaScriptEnabled);
        const faq = page.locator('#faq details').filter({ hasText: copy.blockQ });
        await faq.locator('summary').click();
        assert.equal(await faq.locator('[data-i18n=blockA]').innerText(), copy.blockA);
        assert.equal(await faq.locator('a').count(), 1);
        assert.equal(await faq.locator('a').getAttribute('href'), '#install');
        if (javaScriptEnabled) {
          await page.locator('label[for=install-macos-14]').click();
        }
        await faq.locator('a').click();
        await page.waitForURL(url + '#install');
        await assertInstructions(page.locator('#install-route-14'), locale, '14', true);
        await assertInstructions(page.locator('#install-route-15'), locale, '15', !javaScriptEnabled);
        if (javaScriptEnabled) assert.ok(await page.locator('#install-macos-14').isChecked());
        await page.goto(url + '#unlock');
        if (javaScriptEnabled) await page.locator('#install-macos-15:checked').waitFor({ state: 'attached' });
        assert.ok(await page.locator('#unlock .install-warning').isVisible(), 'deep link points to the warning');
        await page.goto(url);
        await page.goto(url + '#unlock');
        await page.waitForFunction(() => Math.abs(document.querySelector('#unlock').getBoundingClientRect().top -
          parseFloat(getComputedStyle(document.documentElement).scrollPaddingTop)) <= 2);
        assert.ok(await page.locator('#unlock .install-warning').isVisible(), 'direct link points to the warning');
        assert.match(await page.locator('[data-install-script]').getAttribute('href'), /github\.com.*get-cala\.sh$/);

        const button = page.locator('[data-copy-command]');
        const terminal = page.locator('#install details').nth(1);
        assert.equal(await terminal.getAttribute('open'), null);
        await terminal.locator('summary').click();
        const command = page.locator('#install-command');
        assert.equal(await command.evaluate(node => getComputedStyle(node).userSelect), 'text');
        if (javaScriptEnabled) {
          assert.equal(await page.getByRole('button', { name: copy['install.copyCommand'] }).count(), 1);
          await button.focus();
          await button.press('Enter');
          const status = page.locator('#install-copy-status[role=status]');
          await page.waitForFunction(() => window.installCopied);
          assert.equal(await page.evaluate(() => window.installCopied), await command.textContent());
          assert.equal(await status.innerText(), copy.copied);
          assert.ok(await status.isVisible(), locale + ' visible copy confirmation');
          await page.evaluate(() => {
            Object.defineProperty(navigator.clipboard, 'writeText', {
              value: async () => { throw new Error('Clipboard unavailable'); },
            });
            document.execCommand = () => false;
          });
          await button.press('Enter');
          await page.waitForFunction(() => document.activeElement.id === 'install-command');
          assert.equal(await page.evaluate(() => getSelection().toString()), await command.textContent());
          assert.equal(await status.innerText(), copy['install.copyCommandError']);
        } else {
          assert.ok(await button.isHidden(), locale + ' command can be selected without JS');
        }

        for (const [placement, reducedMotion, activateWithKeyboard] of [
          ['intro', 'reduce', false],
          ['install', 'no-preference', false],
          ['intro', 'reduce', true],
        ]) {
          await page.emulateMedia({ reducedMotion });
          await page.goto(url);
          const link = page.locator('#' + placement + ' [data-download]');
          assert.equal(await link.getAttribute('href'), download);
          const [file] = await Promise.all([
            page.waitForEvent('download'),
            activateWithKeyboard ? link.press('Enter') : link.click(),
          ]);
          assert.equal(file.suggestedFilename(), 'Cala.dmg');
          assert.equal(page.url(), url + (javaScriptEnabled ? '#install' : ''));
          if (javaScriptEnabled) {
            const behavior = reducedMotion === 'reduce' ? 'instant' : 'smooth';
            assert.deepEqual(await page.evaluate(() => window.installScroll), [behavior]);
            assert.equal(await page.evaluate(() => document.activeElement.id), 'install-title');
            await page.waitForFunction(() => Math.abs(document.querySelector('#install').getBoundingClientRect().top -
              parseFloat(getComputedStyle(document.documentElement).scrollPaddingTop)) <= 2);
          }
        }

        if (javaScriptEnabled) {
          await page.goto(url);
          for (const placement of ['intro', 'install']) {
            const link = page.locator('#' + placement + ' [data-download]');
            for (const options of [
              { metaKey: true }, { ctrlKey: true }, { shiftKey: true }, { altKey: true },
              { button: 1 }, { button: 2 },
            ]) {
              const eventCanceled = await link.evaluate((node, options) => {
                let canceled;
                // Observe the page's handlers first, then suppress the browser action in the fixture.
                window.addEventListener('click', event => {
                  canceled = event.defaultPrevented;
                  event.preventDefault();
                }, { once: true });
                node.dispatchEvent(new MouseEvent('click', { bubbles: true, cancelable: true, ...options }));
                return canceled;
              }, options);
              assert.equal(eventCanceled, false);
              assert.equal(page.url(), url);
              assert.deepEqual(await page.evaluate(() => window.installScroll), []);
            }
          }
        }
      }
    } finally {
      await browser.close();
    }
  }
  const browser = await launch(engine);
  try {
    const page = await browser.newPage({ locale: 'es-ES', reducedMotion: 'reduce' });
    await page.goto(base + '/es/');
    await assertRoutes(page, 'es-ES', true);
    await page.locator('label[for=install-macos-14]').click();
    await page.locator('#language').selectOption('en');
    assert.ok(await page.locator('#install-route-14').isVisible());
    assert.ok(await page.locator('#install-route-15').isHidden());
    await assertLabels(page, 'en');
    await assertInstructions(page.locator('#install-route-14'), 'en', '14', true);
    await page.locator('#language').selectOption('es');
    assert.ok(await page.locator('#install-route-14').isVisible());
    await assertLabels(page, 'es-ES');
    await assertInstructions(page.locator('#install-route-14'), 'es-ES', '14', true);
    await page.reload();
    await assertRoutes(page, 'es-ES', true);
  } finally {
    await browser.close();
  }
  console.log('Version selector, locales, budgets, deep links, keyboard copy and fallback, and native DMG downloads');
});
