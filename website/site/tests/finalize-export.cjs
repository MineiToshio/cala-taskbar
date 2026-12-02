const assert = require('node:assert/strict');
const { spawnSync } = require('node:child_process');
const { mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } = require('node:fs');
const { tmpdir } = require('node:os');
const { join } = require('node:path');

const root = mkdtempSync(join(tmpdir(), 'cala-finalizer-'));
const en = join(root, 'out/en/index.html');
const es = join(root, 'out/es/index.html');
const markup = '<div data-cala-markup><section data-scene="hero"></section></div>';
const strings = '<script id="cala-strings" type="application/json">{"en":{"heroTitle":"Cala"},"es":{"heroTitle":"Cala"}}</script>';
const placeholder = '<script src="/site.js"></script>';
const runtime = 'window.calaSceneReady = true;';
const home = (body, head = '') => `<!doctype html><html><head>${head}</head><body>${body}</body></html>`;
const finalize = () => spawnSync(process.execPath, [join(__dirname, '../finalize-export.mjs')], {
  cwd: root, encoding: 'utf8',
});

try {
  for (const path of ['out/en', 'out/es', 'public']) mkdirSync(join(root, path), { recursive: true });
  writeFileSync(join(root, 'public/site.js'), runtime);
  for (const [body, head, error] of [
    [markup + strings + placeholder + placeholder, '', /exactly one/],
    [markup + strings + placeholder + '<script src="/site.js?cache=1"></script>', '', /exactly one/],
    [markup + strings + '<script src="/site.js?cache=1"></script>', '', /exactly one/],
    [markup + strings, placeholder, /in that order/],
    [markup + placeholder + strings, '', /in that order/],
    [markup + placeholder, '', /in that order/],
    [markup + strings + placeholder, '<script async src="/future-hydration.js"></script>', /classic inline runtime/],
  ]) {
    writeFileSync(en, home(body, head));
    writeFileSync(es, home(markup + strings + placeholder));
    const result = finalize();
    assert.notEqual(result.status, 0);
    assert.match(result.stderr, error);
  }

  for (const path of [en, es]) {
    writeFileSync(path, home(markup + strings + placeholder + '<script>self.__next_f.push([])</script>',
      '<script src="/_next/static/chunks/hydration.js" async></script>'));
  }
  const result = finalize();
  assert.equal(result.status, 0, result.stderr);
  for (const path of [en, es]) {
    const html = readFileSync(path, 'utf8');
    assert.ok(html.endsWith(strings + '<script id="cala-scene">' + runtime + '</script></body></html>'));
    assert.doesNotMatch(html, /site\.js|_next|__next_f|blocking=/);
  }
  console.log('Finalizer accepts both valid homes and rejects duplicate, variant, misplaced, missing and unexpected scripts');
} finally {
  rmSync(root, { recursive: true, force: true });
}
