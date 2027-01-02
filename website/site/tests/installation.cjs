const assert = require('node:assert/strict');
const { launch, run } = require('./_v12lib.cjs');

const base = process.argv[2];
const engine = process.argv[3] || 'chromium';
const download = 'https://github.com/MineiToshio/cala-taskbar/releases/latest/download/Cala.dmg';

run(async () => {
  for (const javaScriptEnabled of [true, false]) {
    const browser = await launch(engine);
    try {
      const context = await browser.newContext({ javaScriptEnabled, reducedMotion: 'reduce' });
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
        assert.equal(await page.locator('#install [data-i18n=dmgStep2]').innerText(), copy.dmgStep2);
        const steps = page.locator('#unlock ol');
        assert.equal(await steps.count(), 2);
        for (const [index, keys] of [
          [0, ['openApplications', 'chooseDone restoreFromDmg', 'findSettings', 'allow', 'reopen']],
          [1, ['rightClick', 'confirmOpen']],
        ]) {
          const items = steps.nth(index).locator(':scope > li');
          assert.deepEqual(await items.allTextContents(), keys.map(group =>
            group.split(' ').map(key => copy['install.' + key]).join(' ')));
          for (const item of await items.all()) assert.ok(await item.isVisible(), locale + ' visible steps');
          assert.equal(await steps.nth(index).evaluate(list => getComputedStyle(list).listStyleType), 'decimal');
        }
        const warning = page.locator('#unlock figure');
        assert.ok(await warning.isVisible());
        assert.equal(await warning.locator('figcaption').innerText(), copy['install.warningExample']);
        assert.equal(await warning.locator('.install-warning-done').innerText(), copy['install.done']);
        assert.equal(await warning.locator('.install-warning-trash').innerText(), copy['install.trash']);
        const faq = page.locator('#faq details').filter({ hasText: copy.blockQ });
        await faq.locator('summary').click();
        assert.equal(await faq.locator('a').first().getAttribute('href'), '#unlock');
        assert.match(await faq.locator('a').last().getAttribute('href'), /github\.com.*README/);
        assert.match(await page.locator('[data-install-script]').getAttribute('href'), /github\.com.*get-cala\.sh$/);

        const button = page.getByRole('button', { name: copy['install.copyCommand'] });
        const command = page.locator('#install-command');
        assert.equal(await command.evaluate(node => getComputedStyle(node).userSelect), 'text');
        if (javaScriptEnabled) {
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
  console.log('Bilingual first-launch steps, keyboard copy and fallback, native DMG downloads, and motion-aware jumps for plain clicks and keyboard activation');
});
