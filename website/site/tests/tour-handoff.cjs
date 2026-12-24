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
    const dismissOverlay = async selector => {
      const overlay = page.locator(selector);
      assert.ok(await overlay.isVisible());
      const count = await page.locator('#tour-count').textContent();
      await page.keyboard.press('Escape');
      assert.ok(await overlay.isHidden(), selector+' closes on Escape');
      assert.ok(await ready.isVisible(), 'tour stays open');
      assert.equal(await page.locator('#tour-count').textContent(), count);
    };
    const checkDragOrigin = async () => {
      assert.ok(await pointer.isHidden());
      const delta = await ready.evaluate(button => {
        const title = displays.hero.windowNodes.get('terminal').querySelector('.sample-title');
        button.click();
        const anchor = title.getBoundingClientRect();
        const p = document.querySelector('.hero-stage > .tour-pointer').getBoundingClientRect();
        return Math.hypot(p.x+2-anchor.left-anchor.width/2, p.y+1-anchor.top-anchor.height/2);
      });
      assert.ok(delta <= 1, 'drag starts at current Terminal anchor, error '+delta+' px');
    };
    const cases = {
      'pending Finder preview on handoff': async () => {
        await page.setViewportSize(desktop);
        await page.emulateMedia({reducedMotion:'no-preference'});
        await gotoHome(page, url);
        // Make the pending timer observable across the physical click.
        await page.evaluate(() => { displays.hero.previewDelay=400; });
        await page.locator('#tour-start').click();
        await page.waitForFunction(() => displays.hero.previewOpen && displays.hero.previewPanel.hidden);
        await hero.locator('.desktop-windows [data-window=notes] [data-window-action=minimize]').click();
        assert.ok(await coach.isHidden());
        assert.ok(await page.evaluate(() => displays.hero.windows.find(w => w.id==='notes').minimized));
        await page.waitForTimeout(500);
        assert.ok(await hero.locator('.preview-panel').isHidden(), 'pending Finder preview was cancelled');
      },
      'background click during guided switcher': async () => {
        await openStep(1,'no-preference');
        await ready.click();
        await hero.locator('.switcher').waitFor();
        await hero.locator('.desktop-windows [data-window=notes] .sample-title').click({position:{x:80,y:10}});
        assert.ok(await coach.isHidden());
        assert.equal(await page.evaluate(() => displays.hero.front),'notes');
        assert.ok(await hero.locator('.switcher').isHidden(), 'guided switcher closes on handoff');
      },
      'click a guided switcher option': async () => {
        await openStep(1,'no-preference');
        await ready.click();
        await hero.locator('.switcher .switch-card[data-value=terminal]').click();
        assert.ok(await coach.isHidden());
        assert.ok(await hero.locator('.switcher').isHidden());
        assert.equal(await page.evaluate(() => displays.hero.front),'terminal');
      },
      'Escape in theme picker': async () => {
        await openStep(1);
        await page.locator('#setup-theme').click();
        await page.locator('#setup-theme-popover input:checked').focus();
        await dismissOverlay('#setup-theme-popover');
        assert.equal(await page.evaluate(() => document.activeElement.id),'setup-theme');
      },
      'Escape in mobile menu': async () => {
        await openStep(1);
        await page.setViewportSize({width:375,height:812});
        await page.locator('#menu-button').click();
        await dismissOverlay('#menu-sheet');
      },
      'Escape in setup callout': async () => {
        await openStep(1);
        await page.locator('[data-setup-more=hideDock]').click();
        await dismissOverlay('#setup .cala-callout[data-kind=message]');
      },
      'Escape in tray slot menu': async () => {
        await openStep(1);
        await page.locator('#tray-sheet-open').click();
        await page.locator('#tray-settings .settings-handle').first().press('Shift+F10');
        await dismissOverlay('#tray-settings .settings-menu');
        assert.ok(await page.locator('#tray-sheet').isVisible());
      },
      'Escape without :modal selector support': async () => {
        await openStep(1);
        await page.evaluate(() => {
          for (const [prototype,method] of [[Document.prototype,'querySelector'],[Document.prototype,'querySelectorAll'],[Element.prototype,'matches']]) {
            const native = prototype[method];
            prototype[method] = function(selector,...args) {
              if (selector.includes(':modal')) throw new DOMException('Unsupported :modal','SyntaxError');
              return native.call(this,selector,...args);
            };
          }
        });
        await page.locator('#widget-grid [data-widget=calendar]').click();
        // The sheet restores focus in its native close event, after open becomes false.
        await page.locator('#widget-sheet').evaluate(el => {
          window.sheetClosed = new Promise(resolve => el.addEventListener('close', () => resolve(), {once:true}));
        });
        await dismissOverlay('#widget-sheet');
        await page.evaluate(() => window.sheetClosed);
        assert.ok(await page.locator('#widget-grid [data-widget=calendar]').evaluate(el => el === document.activeElement));
        await page.keyboard.press('Escape');
        assert.ok(await coach.isHidden(), 'Escape still exits the tour');
        assert.equal(await page.evaluate(() => document.activeElement.id),'tour-start');
      },
      'drag origin after Back': async () => {
        await openStep(3,'no-preference');
        await page.locator('#tour-back').click();
        await checkDragOrigin();
      },
      'drag origin after resize while reading': async () => {
        await openStep(2,'no-preference');
        await page.setViewportSize({width:1100,height:900});
        await checkDragOrigin();
      },
      'drag origin after scrolling while reading': async () => {
        await openStep(2,'no-preference');
        await page.evaluate(() => scrollBy({top:100,behavior:'instant'}));
        assert.ok(await page.evaluate(() => scrollY>=100));
        await checkDragOrigin();
      },
      '5 · keyboard result': async () => {
        await openStep(2, 'no-preference');
        assert.equal(await page.evaluate(() => displays.hero.front), 'terminal');
        assert.ok(await pointer.isHidden(), 'no Finder hand while reading the Terminal result');
      },
      'CPU pointer follows its ring from 1440 to 1100': async () => {
        await openStep(4, 'no-preference');
        assert.ok(await pointer.isVisible(), 'CPU has a pointer on desktop');
        const cpu = hero.locator('.bar-trailing > [data-face=system]');
        const initial = await cpu.boundingBox();
        await page.setViewportSize({width:1100, height:900});
        await page.waitForFunction(oldX => {
          const cpu = document.querySelector('[data-scene=hero] .bar-trailing > [data-face=system]').getBoundingClientRect();
          const ring = document.querySelector('.tour-highlight').getBoundingClientRect();
          return Math.abs(cpu.x-oldX)>20 && Math.abs(cpu.x-ring.x)<1 && Math.abs(cpu.y-ring.y)<1;
        },initial.x);
        const moved = await cpu.boundingBox(), p = await pointer.boundingBox();
        assert.ok(p && Math.hypot(p.x+2-moved.x-moved.width/2,p.y+1-moved.y-moved.height/2)<=1,
          'at 1100 px the visible pointer follows CPU and its ring');
        assert.ok(await panel.isVisible());
        assert.ok(await ready.isVisible());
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
      'Escape in Tray settings': () => checkModal('#tray-sheet-open', '#tray-sheet'),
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
