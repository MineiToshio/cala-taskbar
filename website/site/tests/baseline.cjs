const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const zlib = require('node:zlib');
const { launch, run, watch } = require('./_v12lib.cjs');

run(async () => {
  const [url, files, output] = process.argv.slice(2);
  const origin = new URL(url).origin;
  const browser = await launch('chromium');
  try {
    const page = await browser.newPage({viewport: {width: 1440, height: 900}});
    const errors = watch(page);
    const cdp = await page.context().newCDPSession(page);
    await cdp.send('Network.enable');
    await cdp.send('Network.setCacheDisabled', {cacheDisabled: true});
    await cdp.send('Emulation.setCPUThrottlingRate', {rate: 4});
    await cdp.send('Network.emulateNetworkConditions', {
      offline: false, latency: 400, downloadThroughput: 50000,
      uploadThroughput: 50000, connectionType: 'cellular3g',
    });
    await page.addInitScript(() => {
      window.longTasks = [];
      window.intervals = [];
      window.cls = 0;
      if (PerformanceObserver.supportedEntryTypes.includes('longtask')) {
        new PerformanceObserver(list => longTasks.push(...list.getEntries().map(
          entry => ({start: entry.startTime, ms: entry.duration})))).observe({type: 'longtask'});
      }
      new PerformanceObserver(list => {
        for (const entry of list.getEntries()) if (!entry.hadRecentInput) cls += entry.value;
      }).observe({type: 'layout-shift', buffered: true});
      let last;
      const frame = time => {
        if (last) intervals.push(time - last);
        last = time;
        requestAnimationFrame(frame);
      };
      requestAnimationFrame(frame);
    });

    await page.goto(url, {timeout: 90000, waitUntil: 'domcontentloaded'});
    const control = page.locator('[data-scene=hero] .bar-app[data-app=files]');
    await control.click();
    assert.equal(await page.evaluate(() => displays.hero.front), 'files', 'the first click activates Finder');
    const measurements = await page.evaluate(() => ({
      firstClickMs: Math.round(performance.now()),
      lastFrames: intervals.slice(-30),
      longTasks,
      cls,
    }));
    assert.ok(measurements.firstClickMs > 0 && measurements.lastFrames.length > 0);
    assert.ok(measurements.cls < .02, 'cold navigation CLS: ' + measurements.cls);

    // Capture the first response above. Resource Timing records the icons only
    // after the independent requests complete on the throttled connection.
    await page.waitForFunction(() => {
      const images = [...document.querySelectorAll('[data-scene=hero] img.app-image')];
      return images.length > 0 && images.every(image => image.complete && image.naturalWidth > 0);
    });
    measurements.loaded = await page.evaluate(() =>
      performance.getEntriesByType('resource').map(entry => entry.name));
    const relative = new Set();
    for (const resource of [url, ...measurements.loaded]) {
      const loaded = new URL(resource);
      if (loaded.origin !== origin) continue;
      let file = decodeURIComponent(loaded.pathname).slice(1);
      if (file.endsWith('/')) file += 'index.html';
      assert.ok(fs.statSync(path.join(files, file)).isFile(), file);
      relative.add(file);
    }
    assert.equal(await page.locator('body > script#cala-scene:not([src])').count(), 1);
    assert.ok(!relative.has('site.js'), 'the inline scene needs no separate request');
    assert.ok(await page.locator('head > style[data-cala-stylesheet]').count(), 'the home has inline styles');
    assert.ok(![...relative].some(file => file.startsWith('_next/static/') && file.endsWith('.css')),
      'the inline styles need no separate request');
    assert.ok([...relative].some(file => file.startsWith('app-icons/') && file.endsWith('.svg')));
    const resources = Object.fromEntries([...relative].map(file =>
      [file, zlib.gzipSync(fs.readFileSync(path.join(files, file))).length]));
    const result = {cpu: 4, latency: 400, bytesPerSecond: 50000,
      gzipBytes: Object.values(resources).reduce((sum, size) => sum + size, 0),
      resources, ...measurements};
    fs.writeFileSync(output, JSON.stringify(result, null, 2) + '\n');

    await cdp.send('Emulation.setCPUThrottlingRate', {rate: 1});
    await cdp.send('Network.emulateNetworkConditions', {
      offline: false, latency: 0, downloadThroughput: -1, uploadThroughput: -1,
    });
    // The historical depth checks apply to the current feature and Setup stages.
    for (const width of [1024, 1440, 1920]) {
      await page.setViewportSize({width, height: 900});
      await page.goto(url + '?layout=' + width);
      for (const name of ['hero', 'taskbar', 'switcher', 'zones', 'themes']) {
        const stage = page.locator('[data-scene=' + name + ']');
        await stage.evaluate(node => node.scrollIntoView({block: 'center', behavior: 'instant'}));
        await stage.locator('.native-bar').waitFor();
        const blocked = await stage.evaluate(node =>
          [...node.querySelectorAll('.native-bar button:not([hidden])')].flatMap(button => {
            const rect = button.getBoundingClientRect();
            if (!rect.width || !rect.height) return [];
            const hit = document.elementFromPoint(rect.x + rect.width / 2, rect.y + rect.height / 2);
            if (!hit || button.contains(hit) || hit.closest('.flyout,.switcher')) return [];
            return [button.dataset.face || button.dataset.app || button.className];
          }));
        assert.deepEqual(blocked, [], name + ' at ' + width);
      }
      await page.evaluate(() => scrollTo({top: document.documentElement.scrollHeight, behavior: 'smooth'}));
      await page.waitForTimeout(800);
      const cls = await page.evaluate(() => window.cls);
      assert.ok(cls < .02, width + ' px CLS: ' + cls);
      console.log(width + ' px → control hit testing, CLS ' + cls.toFixed(4));
    }
    assert.deepEqual(errors, []);
    console.log(JSON.stringify({gzipBytes: result.gzipBytes, firstClickMs: result.firstClickMs,
      resources: relative.size, longTasks: result.longTasks.length}));
  } finally {
    await browser.close();
  }
});
