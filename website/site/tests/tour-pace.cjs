const assert = require('node:assert/strict');
const {gotoHome, launch, run, watch} = require('./_v12lib.cjs');
const {tourPace} = require('./replica-contract.cjs');
const [url, engine] = process.argv.slice(2);
const press = locator => process.env.CALA_DOM_INPUT ? locator.evaluate(el => el.click()) : locator.click();

run(async () => {
  const browser = await launch(engine);
  try {
    const page = await browser.newPage({viewport: {width: 1280, height: 800}});
    const errors = watch(page);
    const pointer = page.locator('.hero-stage > .tour-pointer');
    const coach = page.locator('#tour-buttons:not([data-playing])');
    const next = coach.locator('#tour-next');

    // Sample the original arrival hint through its whole glide and fade.
    await gotoHome(page, url);
    const finder = await page.locator('[data-scene=hero] .bar-app[data-app=files]').boundingBox();
    const samples = [];
    for (let i = 0; i < 24; i++) {
      samples.push(await pointer.evaluate(el => {
        const r = el.getBoundingClientRect();
        return {on: !el.hidden && +getComputedStyle(el).opacity > .05, x: r.x + 2, y: r.y + 1};
      }));
      await page.waitForTimeout(200);
    }
    const shown = samples.filter(sample => sample.on);
    assert.ok(shown.length >= 4, 'arrival hint visible');
    const nearFinder = sample => Math.hypot(sample.x - finder.x - finder.width / 2, sample.y - finder.y - finder.height / 2);
    assert.ok(nearFinder(shown.at(-1)) < nearFinder(shown[0]) - 80, 'arrival hint travels toward Finder');
    assert.equal(samples.at(-1).on, false, 'arrival hint ends');
    assert.equal(await page.evaluate(() => displays.hero.front), 'studio');
    await page.emulateMedia({reducedMotion: 'reduce'});
    await gotoHome(page, url);
    await page.waitForTimeout(3000);
    assert.ok(await pointer.isHidden(), 'no arrival hint with reduced motion');
    await page.emulateMedia({reducedMotion: 'no-preference'});

    const runs = [
      [1440, 900, 'en', false], [375, 812, 'es', false],
      [1280, 800, 'en', false], [1280, 720, 'es', false], [375, 667, 'en', false],
      [1280, 800, 'en', true],
    ];
    for (const [width, height, lang, slow] of runs) {
      const route = new URL('/' + lang + '/', url).href;
      const copy = require('../src/i18n/' + lang + '.json');
      const label = width + '×' + height + ' ' + lang + (slow ? ' 2 fps' : '');
      await page.setViewportSize({width, height});
      await gotoHome(page, route);
      if (width < 1024) {
        const clash = await page.evaluate(() => {
          const note = document.querySelector('.desktop-note'), hint = displays.hero.callout.node;
          if (hint.hidden || getComputedStyle(note).visibility === 'hidden' || getComputedStyle(note).display === 'none')return false;
          const a = note.getBoundingClientRect(), b = hint.getBoundingClientRect();
          return a.left<b.right && a.right>b.left && a.top<b.bottom && a.bottom>b.top;
        });
        assert.equal(clash, false, label + ' readings note under the Finder hint');
      }
      await press(page.locator('[data-scene=hero] .bar-app[data-app=files]'));
      const trafficClear = await page.evaluate(() => {
        const hint = displays.hero.callout.node;
        if (hint.hidden)return false;
        const h = hint.getBoundingClientRect();
        return [...displays.hero.windowNodes.get('files').querySelectorAll('.traffic button')].every(button=>{
          const r = button.getBoundingClientRect();
          return r.right<=h.left || r.left>=h.right || r.bottom<=h.top || r.top>=h.bottom;
        });
      });
      assert.equal(trafficClear, true, label + ' drag hint over traffic lights');

      await gotoHome(page, route);
      await page.evaluate(slow => {
        if (slow) {
          const raf = window.requestAnimationFrame.bind(window);
          window.requestAnimationFrame = callback => setTimeout(() => raf(callback), 500);
        }
        const scene = displays.hero, card = document.querySelector('#tour-buttons'), copy = document.querySelector('.hero-copy');
        const cursor = document.querySelector('.hero-stage > .tour-pointer');
        const notesVisible = () => {
          const notes = scene.windowNodes.get('notes');
          return Boolean(notes && !notes.hidden);
        };
        const log = window.pace = {samples: [], tabs: 0, intervals: [], notesAtRest: notesVisible()};
        let started, lastTab = false;
        const tick = () => {
          const tab = document.querySelector('.key-hud [data-key=tab]').hasAttribute('data-down');
          if (tab && !lastTab) log.tabs++;
          lastTab = tab;
          const copyBox = copy.getBoundingClientRect();
          const underCopy = node => {
            if (node.hidden || innerWidth < 1024) return false;
            const r = node.getBoundingClientRect();
            return r.width>0 && r.left<copyBox.right && r.right>copyBox.left && r.top<copyBox.bottom && r.bottom>copyBox.top;
          };
          log.samples.push({
            time: performance.now(), switcher: !scene.switcher.hidden, zones: !scene.zoneOverlay.hidden,
            pointer: !cursor.hidden, pointerExpected: !(tour?.step===1 && tour.ready),
            finished: log.intervals.length===4,
            snapped: Boolean(scene.windows.find(w=>w.id==='files').snapFrame),
            notes: notesVisible(),
            under: [scene.switcher,scene.zoneOverlay,scene.zonePicker,scene.flyout,scene.previewPanel].some(underCopy),
            flyout: scene.flyout.hidden ? '' : scene.flyout.dataset.panel,
          });
        };
        document.addEventListener('click',event => {
          if (event.target.closest('#tour-start') || event.target.closest('#tour-next') && log.intervals.length<4) {
            started = performance.now();
            log.timer ??= setInterval(tick, 40);
          }
        },true);
        new MutationObserver(() => {
          if (started!==undefined && !card.hidden && !card.hasAttribute('data-playing')) {
            log.intervals.push(performance.now()-started);
            started = undefined;
          }
        }).observe(card,{attributes:true,attributeFilter:['data-playing','hidden']});
      }, slow);

      const current = () => page.evaluate(() => ({
        step: document.querySelector('#tour-count').textContent,
        message: document.querySelector('#tour-announcement').textContent,
        front: displays.hero.front,
        windows: JSON.stringify(displays.hero.windows),
        panel: displays.hero.panelId,
        cursor: document.querySelector('.hero-stage > .tour-pointer').style.cssText,
      }));
      await press(page.locator('#tour-start'));
      for (let step = 1; step <= 4; step++) {
        await coach.waitFor();
        assert.equal(await coach.locator('#tour-count').textContent(), (lang === 'es' ? 'Paso '+step+' de 4' : 'Step '+step+' of 4'));
        await page.waitForFunction(() => document.querySelector('#tour-buttons').getAnimations().every(animation => animation.playState === 'finished'));
        const geometry = await page.evaluate(() => {
          const coach = document.querySelector('#tour-buttons');
          const scene = displays.hero;
          const result = scene.panelId ? scene.flyout : scene.windowNodes.get(scene.front);
          const c = coach.getBoundingClientRect(), r = result.getBoundingClientRect();
          const bar = scene.nativeBar.getBoundingClientRect(), bounds = scene.region();
          const ring = document.querySelector('.tour-highlight');
          const mark = ring.getBoundingClientRect();
          const overlaps = (a, b) => a.left < b.right && a.right > b.left && a.top < b.bottom && a.bottom > b.top;
          const style = getComputedStyle(coach);
          const angle = parseFloat(style.getPropertyValue('--tour-tip-angle'));
          const fromX = c.left+1+parseFloat(style.getPropertyValue('--tour-tip-x'));
          const fromY = c.top+1+parseFloat(style.getPropertyValue('--tour-tip-y'));
          const towardMark = Math.atan2(mark.top+mark.height/2-fromY,mark.left+mark.width/2-fromX);
          const cursor = document.querySelector('.hero-stage > .tour-pointer');
          const pointer = cursor.getBoundingClientRect();
          // Keyboard navigation has no click point. Its ring marks the selected window's title.
          const action = tour.step===1 ? scene.windowNodes.get(scene.front).querySelector('.sample-title').getBoundingClientRect() :
            {left:pointer.x+2,top:pointer.y+1};
          // The transient CPU button has disappeared. Keep the prior More click on its visible control.
          const more = tour.step===3 && scene.fromMore ? scene.nativeBar.querySelector('[data-face=more]').getBoundingClientRect() : null;
          const atAction = more ? cursor.hidden && Math.abs(more.left-mark.left)<1 && Math.abs(more.top-mark.top)<1 &&
            Math.abs(more.width-mark.width)<1 && Math.abs(more.height-mark.height)<1 :
            action.left>=mark.left-1 && action.left<=mark.right+1 && action.top>=mark.top-1 && action.top<=mark.bottom+1;
          return {
            side: coach.dataset.side || '',
            visible: c.left >= 0 && c.right <= innerWidth && c.top >= 0 && c.bottom <= innerHeight,
            inside: c.left >= bounds.left && c.right <= bounds.right && c.top >= bounds.top && c.bottom <= bounds.bottom,
            below: c.top >= scene.root.getBoundingClientRect().bottom,
            clear: !overlaps(c, r) && !overlaps(c, bar),
            ring: !ring.hidden,
            aim: Math.abs(Math.sin(angle-towardMark))<.03 && Math.cos(angle-towardMark)>.99,
            atAction,
          };
        });
        assert.ok(geometry.visible && geometry.clear && geometry.ring && geometry.aim && geometry.atAction, label+' step '+step+' '+JSON.stringify(geometry));
        assert.ok(width < 1024 ? !geometry.side && geometry.below : geometry.side && geometry.inside, label+' step '+step+' '+JSON.stringify(geometry));
        if (step===2) assert.ok(await pointer.isHidden(), label+' keyboard result has no Finder hand');
        const hold = width===1440 && step===1 || height===812 && step===4 ? 5000 : step===1 || step===3 ? 1000 : 0;
        if (hold) {
          const settled = await current();
          await page.waitForTimeout(hold);
          assert.deepEqual(await current(), settled, label+' result stays while reading');
          assert.ok(await next.isVisible());
        }
        if (step < 4) await press(next);
      }
      const metrics = await page.evaluate(() => {
        const {samples, intervals, tabs, notesAtRest, timer} = window.pace;
        clearInterval(timer);
        const first = test => samples.find(test)?.time;
        const switcher = samples.filter(sample => sample.switcher);
        return {
          intervals, tabs, notesAtRest,
          switcher: switcher.at(-1)?.time-switcher[0]?.time,
          zoneDwell: first(sample=>sample.snapped)-first(sample=>sample.zones),
          pointerMismatches: samples.filter(sample=>!sample.finished && sample.pointer!==sample.pointerExpected).length,
          overlaps: samples.filter(sample=>sample.under).length,
          notesChanges: samples.filter(sample=>sample.notes!==notesAtRest).length,
          widgets: [...new Set(samples.map(sample=>sample.flyout).filter(Boolean))].join('>'),
        };
      });
      assert.equal(metrics.intervals.length,4);
      assert.ok(metrics.intervals.reduce((total,ms)=>total+ms,0)<=tourPace.activeMax, label+' active time '+metrics.intervals.join(','));
      assert.ok(metrics.switcher>=1500,label+' switcher '+metrics.switcher);
      assert.ok(metrics.tabs>=2,label+' Tab presses '+metrics.tabs);
      assert.ok(metrics.zoneDwell>=1000,label+' Zones before snap '+metrics.zoneDwell);
      assert.equal(metrics.pointerMismatches,0,label+' pointer visibility during actions and reading');
      assert.equal(metrics.overlaps,0,label+' tour layers under hero copy');
      assert.equal(metrics.notesAtRest,width>=1024,label+' Notes at rest');
      assert.equal(metrics.notesChanges,0,label+' Notes visibility changed');
      assert.equal(metrics.widgets,width<768?'calendar>more>system':'calendar>system',label+' widget order');
      await press(next);
      const dragHint = await page.locator('[data-scene=hero] .cala-callout').evaluate((hint,copy)=>!hint.hidden && hint.textContent.includes(copy),copy['v10.dragHint']);
      assert.equal(dragHint,false,label+' drag hint after Finish');
      console.log(engine, label, '→ four placements, two Tab presses, steady Notes, no overlaps, correct widget order and no auto-advance');
    }
    assert.deepEqual(errors, []);
  } finally {
    await browser.close();
  }
});
