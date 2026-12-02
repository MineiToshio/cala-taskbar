// Used by run-all when the sandbox denies a loopback socket.
const { readFile } = require('node:fs/promises');
const { extname, resolve, sep } = require('node:path');
const playwright = require(process.env.CALA_PLAYWRIGHT_PACKAGE);
const directory = resolve(process.env.CALA_STATIC_EXPORT);
const origin = 'http://127.0.0.1:8765';
const types = {
  '.css': 'text/css',
  '.html': 'text/html',
  '.js': 'text/javascript',
  '.png': 'image/png',
  '.svg': 'image/svg+xml',
  '.txt': 'text/plain',
  '.xml': 'application/xml',
};

async function serve(route) {
  const path = new URL(route.request().url()).pathname;
  const file = resolve(directory, '.' + decodeURIComponent(path), ...(path.endsWith('/') ? ['index.html'] : []));
  if (!file.startsWith(directory + sep)) return route.fulfill({ status: 404 });
  const body = await readFile(file).catch(error => {
    if (error.code !== 'ENOENT' && error.code !== 'EISDIR') throw error;
    return null;
  });
  if (!body) return route.fulfill({ status: 404 });
  await route.fulfill({ body, contentType: types[extname(file)] || 'application/octet-stream' });
}

function intercepted(browserType) {
  return {
    async launch(options) {
      const browser = await browserType.launch(options);
      const newContext = browser.newContext.bind(browser);
      browser.newContext = async (...args) => {
        const context = await newContext(...args);
        await context.route(origin + '/**', serve);
        return context;
      };
      return browser;
    },
  };
}

module.exports = {
  ...playwright,
  chromium: intercepted(playwright.chromium),
  webkit: intercepted(playwright.webkit),
};
