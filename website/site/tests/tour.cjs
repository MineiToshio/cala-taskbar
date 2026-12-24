const assert = require('node:assert/strict');
const {gotoHome, launch, run, watch} = require('./_v12lib.cjs');
const [url, engine] = process.argv.slice(2);
const lang = new URL(url).pathname.split('/')[1];
const copy = require('../src/i18n/' + lang + '.json');
const titles = ['tour.finderTitle', 'tour.switchTitle', 'tour.zonesTitle', 'tour.widgetsTitle'];
const descriptions = ['v10.tourFinder', 'v10.tourSwitch', 'v10.tourZones', 'v11.tourWidgets'];
const count = n => copy['tour.count'].replace('{n}', n).replace('{total}', 4);
const announcement = n => count(n) + '. ' + copy[titles[n - 1]] + '. ' + copy[descriptions[n - 1]];
const sceneState = page => page.evaluate(() => {
  const scene = displays.hero;
  return {front: scene.front, snap: scene.windows.find(w => w.id === 'files').snapFrame || null, panel: scene.panelId};
});
const states = [
  {front: 'files', snap: null, panel: ''},
  {front: 'terminal', snap: null, panel: ''},
  {front: 'files', snap: [.5, 0, .5, 1], panel: ''},
  {front: 'files', snap: [.5, 0, .5, 1], panel: 'system'},
];

run(async () => {
  const browser = await launch(engine);
  try {
    const page = await browser.newPage({viewport: {width: 1440, height: 900}});
    const errors = watch(page);
    const coach = page.locator('#tour-buttons:not([data-playing])');
    const button = name => page.locator('#tour-' + name);
    const pointer = page.locator('.hero-stage > .tour-pointer');
    const actionCell = page.locator('.hero-action-cell');
    const replica = page.locator('[data-scene=hero]');
    const awaitGuideDrag = () => page.waitForFunction(() => displays.hero.drag?.guided && !displays.hero.zoneOverlay.hidden);
    const focused = () => page.evaluate(() => document.activeElement.id);
    // Click Next where it is, once it has settled. locator.click() scrolls the page when it retries a moving button,
    // which no pointer click does.
    const clickNext = async () => {
      await page.evaluate(() => { window.nextBox = ''; });
      const at = await page.waitForFunction(() => {
        const el = document.querySelector('#tour-buttons:not([data-playing]) #tour-next');
        if (!el) { window.nextBox = ''; return null; }
        const r = el.getBoundingClientRect(), x = r.x + r.width / 2, y = r.y + r.height / 2, box = [x, y, r.width, r.height].join();
        const settled = window.nextBox === box; window.nextBox = box;
        return settled && el.contains(document.elementFromPoint(x, y)) ? {x, y} : null;
      });
      const {x, y} = await at.jsonValue();
      await page.mouse.click(x, y);
    };
    const checkStep = async n => {
      await coach.waitFor();
      assert.equal(await button('count').textContent(), count(n));
      assert.equal(await button('title').textContent(), copy[titles[n - 1]]);
      assert.equal(await button('progress').textContent(), copy[descriptions[n - 1]]);
      assert.equal(await button('next').textContent(), copy[n === 4 ? 'tour.finish' : 'demo.next']);
      assert.equal(await button('back').textContent(), copy['v10.back']);
      assert.equal(await button('back').isDisabled(), n === 1);
      assert.equal(await coach.locator('[data-visited]').count(), n);
      assert.equal(await focused(), 'tour-next');
      assert.equal(await button('announcement').textContent(), announcement(n));
      assert.deepEqual(await sceneState(page), states[n - 1]);
    };
    const checkExit = async () => {
      assert.ok(await button('buttons').isHidden());
      assert.equal(await focused(), 'tour-start');
      assert.equal(await button('start').textContent(), copy['demo.start']);
      assert.equal(await button('announcement').textContent(), '');
    };

    await gotoHome(page, url);
    await page.evaluate(() => {
      window.stepMessages = [];
      window.replicaMessages = [];
      window.snapsAtAnnouncement = [];
      for (const [id, messages] of [['tour-announcement', stepMessages], ['replica-announcement', replicaMessages]]) {
        new MutationObserver(changes => {
          for (const change of changes) {
            const text = change.target.textContent;
            if (text) {
              messages.push(text);
              if (id==='tour-announcement' && /^(Paso|Step) 3 /.test(text)) {
                snapsAtAnnouncement.push(displays.hero.windows.find(window => window.id==='files').snapFrame);
              }
            }
          }
        }).observe(document.getElementById(id), {childList: true});
      }
    });
    assert.equal(await button('announcement').getAttribute('aria-live'), 'polite');
    assert.equal(await button('announcement').getAttribute('aria-atomic'), 'true');
    assert.equal(await page.locator('#tour-pause').count(), 0);
    await button('start').press('Enter');
    await pointer.waitFor();
    assert.ok((await pointer.boundingBox()).width>=15);
    await checkStep(1);
    await page.keyboard.press('ArrowLeft');
    await checkStep(1);
    await page.keyboard.press('ArrowRight');
    await checkStep(2);
    await page.evaluate(() => {
      window.previousEntrance = document.querySelector('#tour-buttons').getAnimations().find(animation => animation.animationName==='tour-coach-in');
    });
    await page.keyboard.press('ArrowLeft');
    await checkStep(1);
    assert.ok(await coach.evaluate(el => {
      const entrance=el.getAnimations().find(animation => animation.animationName==='tour-coach-in');
      return entrance!==window.previousEntrance && entrance?.effect.getTiming().duration===200;
    }), 'Back starts a fresh 200 ms entrance');
    await button('next').press('Space');
    await checkStep(2);
    // Two physical clicks at the same coordinates. The outgoing coach takes the second down.
    await button('next').evaluate(el => {
      window.navigationDowns = [];
      el.ownerDocument.addEventListener('pointerdown',event => {
        navigationDowns.push({inside:Boolean(event.target.closest('#tour-buttons')), x:event.clientX, y:event.clientY});
      },true);
    });
    const {x,y,width,height} = await button('next').boundingBox();
    await page.mouse.dblclick(x+width/2,y+height/2);
    const downs=await page.evaluate(() => window.navigationDowns);
    assert.equal(downs.length,2);
    assert.ok(downs.every(down=>down.inside));
    assert.deepEqual(downs[1],downs[0]);
    await awaitGuideDrag();
    await page.waitForFunction(() => {
      const scene=displays.hero;
      return scene.drag?.guided && tour.animation && tour.x>400 && tour.x<scene.region().left+scene.region().width/2;
    });
    await page.setViewportSize({width: 375, height: 812});
    await page.waitForFunction(() => {
      const scene=displays.hero;
      return scene.drag?.guided && scene.zoneTarget===null && scene.zonePoint?.[0]>scene.region().right;
    });
    await checkStep(3);
    assert.deepEqual(await page.evaluate(() => window.snapsAtAnnouncement), [[.5,0,.5,1]]);
    await button('next').press('Enter');
    await checkStep(4);
    await page.keyboard.press('ArrowRight');
    await checkStep(4);
    await replica.locator('.bar-app[data-app=files]').hover();
    await page.waitForTimeout(400);
    assert.ok(await replica.locator('.preview-panel').isHidden(), 'Finder hover leaves System visible');
    assert.ok(await replica.locator('.flyout[data-panel=system]').isVisible());
    const other=lang==='es' ? 'en' : 'es';
    const otherCopy=require('../src/i18n/'+other+'.json');
    await page.locator('#language').selectOption(other);
    assert.equal(await button('count').textContent(),other==='es'?'Paso 4 de 4':'Step 4 of 4');
    assert.equal(await button('title').textContent(),otherCopy[titles[3]]);
    assert.equal(await button('progress').textContent(),otherCopy[descriptions[3]]);
    assert.equal(await button('next').textContent(),otherCopy['tour.finish']);
    assert.deepEqual(await page.evaluate(() => window.stepMessages), [1, 2, 1, 2, 3, 4].map(announcement));
    assert.equal(await button('announcement').textContent(),announcement(4));
    await page.locator('#language').selectOption(lang);
    assert.deepEqual(await page.evaluate(() => window.replicaMessages), []);
    await clickNext();
    await checkExit();

    // A real click hands control over while a guided drag is still in progress.
    await page.setViewportSize({width:1440,height:900});
    await gotoHome(page,url);
    const geometry=await actionCell.boundingBox();
    await button('start').click();
    await checkStep(1);
    await clickNext();
    await checkStep(2);
    await clickNext();
    await awaitGuideDrag();
    const safari=replica.locator('.bar-app[data-app=browser]');
    assert.ok(await safari.evaluate(el=>{
      const r=el.getBoundingClientRect();
      return el.contains(document.elementFromPoint(r.x+r.width/2,r.y+r.height/2));
    }));
    await safari.click();
    await page.waitForFunction(()=>displays.hero.front==='studio');
    assert.ok(await pointer.isHidden());
    assert.deepEqual(await page.evaluate(()=>({
      drag:displays.hero.drag,zones:displays.hero.zoneOverlay.hidden,picker:displays.hero.zonePicker.hidden,
      touring:displays.hero.root.hasAttribute('data-touring'),snapped:!!displays.hero.windows.find(w=>w.id==='files').snapFrame,
    })),{drag:null,zones:true,picker:true,touring:false,snapped:false});
    assert.ok(await button('buttons').isHidden());
    assert.deepEqual(await actionCell.boundingBox(),geometry);

    await button('start').press('Space');
    await pointer.waitFor();
    await page.keyboard.press('Escape');
    await checkExit();
    assert.ok(await pointer.isHidden());
    await button('start').press('Enter');
    await pointer.waitFor();
    await page.emulateMedia({reducedMotion: 'reduce'});
    await checkStep(1);
    assert.ok(await pointer.isHidden());
    await page.waitForTimeout(1500);
    await checkStep(1);
    assert.ok(await pointer.isHidden());
    await page.keyboard.press('Escape');
    await checkExit();

    await page.setViewportSize({width: 375, height: 812});
    await gotoHome(page, url);
    // Inspect within the click's task, before any paint, timer, or user action.
    const instant = await button('start').evaluate(el => {
      el.click();
      return {
        front: displays.hero.front,
        pointer: document.querySelector('.hero-stage > .tour-pointer').hidden,
        animation: getComputedStyle(document.querySelector('#tour-buttons')).animationName,
        motion: document.querySelector('#tour-buttons').getAnimations().length,
      };
    });
    assert.deepEqual(instant, {front: 'files', pointer: true, animation: 'none', motion: 0});
    for (let step = 1; step <= 4; step++) {
      await checkStep(step);
      assert.ok(await pointer.isHidden());
      if (step < 4) await clickNext();
    }
    const backMotion = await button('back').evaluate(el=>{
      el.click();
      return document.querySelector('#tour-buttons').getAnimations().length;
    });
    assert.equal(backMotion,0);
    await checkStep(3);
    assert.ok(await actionCell.evaluate(el=>el.scrollHeight<=el.clientHeight));
    await clickNext();
    await checkStep(4);
    const panelControl=replica.locator('.flyout[data-panel=system] button').first();
    await panelControl.focus();
    assert.equal(await panelControl.evaluate(el=>document.activeElement===el),true);
    await page.keyboard.press('Escape');
    await checkExit();
    assert.ok(await replica.locator('.flyout').isHidden());

    await button('start').press('Enter');
    await checkStep(1);
    await button('close').press('Enter');
    await checkExit();
    assert.deepEqual(errors, []);
    console.log(engine, lang, '→ four results, Next/Back/Finish, Esc, arrows, Enter/Space, focus, reduced motion, one polite message per completed step');
  } finally {
    await browser.close();
  }
});
