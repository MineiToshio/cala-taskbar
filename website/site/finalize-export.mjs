import { readdirSync, readFileSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { load } from 'cheerio';

// The export uses ordinary links and has no React client UI. Remove Next's
// hydration payload so it cannot overwrite the demo's URL or delay startup.
for (const file of readdirSync('out', { recursive: true }).filter(file => file.endsWith('.html'))) {
  const path = join('out', file);
  const $ = load(readFileSync(path, 'utf8'));
  $('script[src^="/_next/"], link[as="script"][href^="/_next/"]').remove();
  $('script:not([src],[type])').each((_, node) => {
    if (node.attribs.id === '_R_' || /^\s*\(?(?:self|window)\.__next_f\b/.test($(node).text())) {
      $(node).remove();
    }
  });
  const scene = $('script[src="/site.js"]');
  if (scene.length) {
    // Discover the runtime from the head and render after it initializes the
    // parsed scenes. Deferred script execution finishes before DOMContentLoaded.
    $('head').append(scene.attr({ defer: '', blocking: 'render' }));
  }
  writeFileSync(path, $.html());
}
