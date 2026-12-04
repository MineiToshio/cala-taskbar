const assert = require('node:assert/strict');
const {gotoHome, launch, run, watch} = require('./_v12lib.cjs');
const [url, engine] = process.argv.slice(2);

run(async () => {
  const browser = await launch(engine);
  try {
    const desktop = {width: 1440, height: 900};
    const page = await browser.newPage({viewport: desktop});
    const errors = watch(page);
    const coach = page.locator('#tour-buttons');
    const ready = page.locator('#tour-buttons:not([data-playing]) #tour-next');
    const hero = page.locator('[data-scene=hero]');
    const panel = hero.locator('.flyout[data-panel=system]');
    const memory = panel.locator('.native-segments [data-value="metric:memory"]');
    const pointer = page.locator('.hero-stage > .tour-pointer');
    const openStep = async (step, motion = 'reduce') => {
      await page.setViewportSize(desktop);
      await page.emulateMedia({reducedMotion: motion});
      await gotoHome(page, url);
      await page.locator('#tour-start').click();
      for (let n = 1; n < step; n++) await ready.click();
      await ready.waitFor();
    };
    const checkModal = async (opener, dialog) => {
      await openStep(1);
      const message = await page.locator('#tour-announcement').textContent();
      await page.locator(opener).click();
      assert.ok(await page.locator(dialog).isVisible());
      await page.keyboard.press('Escape');
      await page.waitForFunction(([opener, dialog]) =>
        !document.querySelector(dialog).open && document.activeElement === document.querySelector(opener),
      [opener, dialog], {timeout: 2000});
      assert.ok(await ready.isVisible());
      assert.equal(await page.locator('#tour-announcement').textContent(), message);
    };
    const cases = {
      '5 · keyboard result': async () => {
        await openStep(2, 'no-preference');
        assert.equal(await page.evaluate(() => displays.hero.front), 'terminal');
        assert.ok(await pointer.isHidden(), 'no Finder hand while reading the Terminal result');
      },
      '5 · resize while reading System': async () => {
        await openStep(4, 'no-preference');
        assert.ok(await pointer.isVisible(), 'CPU has a pointer on desktop');
        await page.setViewportSize({width: 375, height: 812});
        await page.waitForFunction(() => {
          const ring = document.querySelector('.tour-highlight').getBoundingClientRect();
          const more = displays.hero.nativeBar.querySelector('[data-face=more]').getBoundingClientRect();
          return more.width > 0 && Math.abs(ring.left - more.left) < 1 && Math.abs(ring.top - more.top) < 1;
        });
        assert.ok(await pointer.evaluate(el => {
          if (el.hidden) return true;
          const p = el.getBoundingClientRect(), ring = document.querySelector('.tour-highlight').getBoundingClientRect();
          return p.x+2 >= ring.left && p.x+2 <= ring.right && p.y+1 >= ring.top && p.y+1 <= ring.bottom;
        }), 'resized pointer follows the ring or disappears');
        assert.ok(await panel.isVisible());
        assert.ok(await ready.isVisible());
      },
      'Option+Tab from a panel button': async () => {
        await openStep(4);
        await memory.focus();
        await page.keyboard.down('Alt');
        let chosen;
        try {
          await page.keyboard.press('Tab');
          assert.ok(await coach.isHidden(), 'shortcut takes over the replica');
          assert.ok(await hero.locator('.switcher').isVisible());
          assert.ok(await panel.isHidden());
          chosen = await hero.locator('.switch-card[aria-selected=true]').getAttribute('data-value');
        } finally {
          await page.keyboard.up('Alt');
        }
        assert.ok(await hero.locator('.switcher').isHidden());
        assert.equal(await page.evaluate(() => displays.hero.front), chosen);
      },
      'Memory remains selected and visible': async () => {
        await openStep(4);
        await memory.click();
        assert.ok(await coach.isHidden());
        assert.ok(await panel.isVisible(), 'the visitor keeps System open');
        assert.ok(await memory.isVisible());
        assert.equal(await memory.getAttribute('aria-pressed'), 'true');
      },
      'Escape in Widgets': () => checkModal('#widget-grid [data-widget=calendar]', '#widget-sheet'),
      'Escape in Reset': () => checkModal('#setup-reset', '#setup-reset-dialog'),
      'click on a window under the outgoing card': async () => {
        await openStep(2, 'no-preference');
        await page.waitForFunction(() => document.querySelector('#tour-buttons').getAnimations().every(a => a.playState === 'finished'));
        const point = await coach.evaluate(el => {
          const r = el.getBoundingClientRect(), next = el.querySelector('#tour-next').getBoundingClientRect();
          for (let y = r.top+5; y < r.bottom-5; y += 6) {
            for (let x = r.left+5; x < r.right-5; x += 6) {
              if (Math.hypot(x-next.left-next.width/2, y-next.top-next.height/2) < 40) continue;
              const stack = document.elementsFromPoint(x, y);
              const hit = stack.find(node => !el.contains(node));
              const win = hit?.closest('.desktop-windows .sample-window');
              if (win && win.dataset.window !== displays.hero.front && !hit.closest('button')) return {x, y, id:win.dataset.window};
            }
          }
        });
        assert.ok(point, 'the card covers part of a background window');
        await ready.click();
        assert.ok(await coach.evaluate(el => el.hasAttribute('data-playing')));
        await page.mouse.click(point.x, point.y);
        assert.ok(await coach.isHidden(), 'the outgoing card lets this click reach the window');
        assert.equal(await page.evaluate(() => displays.hero.front), point.id);
      },
    };
    const failures = [];
    for (const [name, exercise] of Object.entries(cases)) {
      try {
        await exercise();
        console.log('PASS', name);
      } catch (error) {
        failures.push(name);
        console.error('FAIL', name, error.message);
      }
    }
    assert.deepEqual(errors, []);
    assert.deepEqual(failures, []);
  } finally {
    await browser.close();
  }
});
