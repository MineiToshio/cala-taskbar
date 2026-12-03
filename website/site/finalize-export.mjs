import { readdirSync, readFileSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { load } from 'cheerio';

const homes = new Set(['en/index.html', 'es/index.html']);
const runtime = readFileSync('public/site.js', 'utf8');
const runtimeId = 'cala-scene';
const stylesheetLinks = 'link[rel~="stylesheet" i][href]';
const inlineStyles = 'head > style[data-cala-stylesheet]';
// Vercel appends a deployment-skew query (?dpl=…) to Next asset URLs. Match
// and resolve exported files by path only.
const assetPath = href => href?.replace(/[?#].*$/s, '');
const runtimeScripts = $ => $('script').filter((_, node) =>
  node.attribs.id === runtimeId || /(?:^|\/)site\.js(?:[?#]|$)/.test(node.attribs.src ?? ''));

function inlineHomeStyles($, file) {
  const styles = new Map();
  $(stylesheetLinks).each((_, node) => {
    const link = $(node);
    const href = link.attr('href');
    const path = assetPath(href);
    if (!link.parent().is('head') || !/^\/_next\/static\/chunks\/[\w.-]+\.css$/.test(path)) {
      throw new Error(`${file}: unexpected external stylesheet ${href}`);
    }
    const css = readFileSync(join('out', path), 'utf8');
    if (!css.trim()) throw new Error(`${file}: empty stylesheet ${href}`);
    styles.set(path, css);
    const style = $('<style>').attr('data-cala-stylesheet', path).text(css);
    const media = link.attr('media');
    if (media !== undefined) style.attr('media', media);
    link.replaceWith(style);
  });
  $('link[rel~="preload" i][as="style" i]').filter((_, node) =>
    styles.has(assetPath(node.attribs.href))).remove();
  return styles;
}

function checkPlacement($, file, scene) {
  const markup = $('body > [data-cala-markup]');
  const strings = $('[id="cala-strings"]');
  if (markup.length !== 1 || !markup.find('[data-scene=hero]').length ||
      !scene.parent().is('body') || !scene.prevAll().is(markup) ||
      markup.nextUntil(scene).not('script[type="application/json"], script[type="application/ld+json"]').length ||
      strings.length !== 1 || !strings.is('script[type="application/json"]:not([src])') ||
      !strings.prevAll().is(markup) || !scene.prevAll().is(strings)) {
    throw new Error(`${file}: expected scene markup, strings and runtime in that order in the body`);
  }
  const { en, es } = JSON.parse(strings.text());
  if (!en?.heroTitle || !es?.heroTitle) {
    throw new Error(`${file}: missing bilingual scene strings`);
  }
}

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
  const scene = runtimeScripts($);
  const home = homes.delete(file);
  let styles;
  if (home) {
    if (scene.length !== 1 || scene.attr('src') !== '/site.js' || scene.text().trim()) {
      throw new Error(`${file}: expected exactly one /site.js runtime placeholder`);
    }
    checkPlacement($, file, scene);
    scene.replaceWith($('<script>').attr('id', runtimeId).text(runtime));
    styles = inlineHomeStyles($, file);
  } else if (scene.length) {
    throw new Error(`${file}: unexpected scene runtime outside a home page`);
  }

  const html = $.html();
  if (home) {
    // Reparse the serialized HTML to detect a broken script boundary or an
    // unexpected executable script, including a future Next hydration format.
    const delivered = load(html);
    const inline = runtimeScripts(delivered);
    const executable = delivered('script').not('script:not([src])[type="application/json"], script:not([src])[type="application/ld+json"]');
    const analytics = executable.filter('head > script[id="cala-analytics"]:not([src],[type])');
    if (inline.length !== 1 || Object.keys(inline.attr()).join() !== 'id' ||
        inline.text() !== runtime || inline.next().length || analytics.length > 1 ||
        executable.not(analytics).length !== 1) {
      throw new Error(`${file}: expected one classic inline runtime as the final body element`);
    }
    checkPlacement(delivered, file, inline);
    const deliveredStyles = delivered(inlineStyles);
    if (delivered(stylesheetLinks).length || !styles.size || deliveredStyles.length !== styles.size ||
        deliveredStyles.toArray().some(node => delivered(node).text() !== styles.get(node.attribs['data-cala-stylesheet']))) {
      throw new Error(`${file}: expected complete inline stylesheets in the head`);
    }
  }
  writeFileSync(path, html);
}

if (homes.size) throw new Error(`Missing exported home pages: ${[...homes].join(', ')}`);
