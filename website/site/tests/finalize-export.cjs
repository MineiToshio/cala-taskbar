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
const stylesheet = '/_next/static/chunks/site.css';
const printStylesheet = '/_next/static/chunks/print.css';
const css = 'body{color:red}';
const printCss = 'body{color:black}';
const cssLink = `<link rel="stylesheet" href="${stylesheet}">`;
const home = (body, head = '') => `<!doctype html><html><head>${head}</head><body>${body}</body></html>`;
const finalize = () => spawnSync(process.execPath, [join(__dirname, '../finalize-export.mjs')], {
  cwd: root, encoding: 'utf8',
});

try {
  for (const path of ['out/en', 'out/es', 'out/en/privacy', 'out/_next/static/chunks', 'public']) {
    mkdirSync(join(root, path), { recursive: true });
  }
  writeFileSync(join(root, 'public/site.js'), runtime);
  writeFileSync(join(root, 'out', stylesheet), css);
  writeFileSync(join(root, 'out', printStylesheet), printCss);
  for (const [body, head, error] of [
    [markup + strings + placeholder + placeholder, '', /exactly one/],
    [markup + strings + placeholder + '<script src="/site.js?cache=1"></script>', '', /exactly one/],
    [markup + strings + '<script src="/site.js?cache=1"></script>', '', /exactly one/],
    [markup + strings, placeholder, /in that order/],
    [markup + placeholder + strings, '', /in that order/],
    [markup + placeholder, '', /in that order/],
    [markup + strings + placeholder, '<script async src="/future-hydration.js"></script>', /classic inline runtime/],
    [markup + strings + placeholder, '', /expected complete inline stylesheets/],
    [markup + strings + placeholder, '<link rel="stylesheet" href="https://example.com/site.css">', /unexpected external stylesheet/],
  ]) {
    writeFileSync(en, home(body, head));
    writeFileSync(es, home(markup + strings + placeholder, cssLink));
    const result = finalize();
    assert.notEqual(result.status, 0);
    assert.match(result.stderr, error);
  }

  const legal = join(root, 'out/en/privacy/index.html');
  const legalHtml = home('<p>Privacy</p>', cssLink);
  writeFileSync(legal, legalHtml);
  for (const path of [en, es]) {
    writeFileSync(path, home(markup + strings + placeholder + '<script>self.__next_f.push([])</script>',
      '<script src="/_next/static/chunks/hydration.js?dpl=dpl_test" async></script>' +
      // Vercel appends a deployment-skew query to Next asset URLs.
      `<link rel="preload" as="style" href="${stylesheet}?dpl=dpl_test">` +
      `<link rel="stylesheet" href="${stylesheet}?dpl=dpl_test">` +
      `<link rel="stylesheet" href="${printStylesheet}#print" media="print">`));
  }
  const result = finalize();
  assert.equal(result.status, 0, result.stderr);
  for (const path of [en, es]) {
    const html = readFileSync(path, 'utf8');
    assert.ok(html.endsWith(strings + '<script id="cala-scene">' + runtime + '</script></body></html>'));
    assert.doesNotMatch(html, /site\.js|__next_f|blocking=|<link|dpl=|#print/);
    assert.ok(html.includes(
      `<style data-cala-stylesheet="${stylesheet}">${css}</style>` +
      `<style data-cala-stylesheet="${printStylesheet}" media="print">${printCss}</style>`));
  }
  assert.equal(readFileSync(legal, 'utf8'), legalHtml.replace('<!doctype', '<!DOCTYPE'));
  console.log('Finalizer verifies home scripts and inline styles (including ?dpl= hrefs), and preserves the legal stylesheet link');
} finally {
  rmSync(root, { recursive: true, force: true });
}
