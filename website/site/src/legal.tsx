import { readFileSync } from 'node:fs';
import { join } from 'node:path';
import { marked } from 'marked';
import { localizedMarkup } from './prototype/markup';
import { homePaths, legalPaths, pageMetadata, strings, type LegalPageKind, type Locale } from './site';
import './legal.css';

function readLegalMarkdown(kind: LegalPageKind, locale: Locale) {
  const relativePath = `content/legal/${kind}.${locale}.md`;
  try {
    return readFileSync(join(process.cwd(), relativePath), 'utf8');
  } catch (error) {
    if ((error as NodeJS.ErrnoException).code === 'ENOENT') {
      throw new Error(`Missing Cala legal page: ${relativePath}`, { cause: error });
    }
    throw error;
  }
}

export function legalMetadata(kind: LegalPageKind, locale: Locale) {
  const copy = strings[locale];
  return pageMetadata(locale, legalPaths[kind], `${copy[`legal.${kind}`]} · Cala`, copy[`legal.${kind}Description`]);
}

export function LegalPage({ kind, locale }: { kind: LegalPageKind; locale: Locale }) {
  const prose = marked.parse(readLegalMarkdown(kind, locale), { async: false });
  const otherLocale = locale === 'en' ? 'es' : 'en';
  const $ = localizedMarkup(locale);
  const header = $('.site-header');
  header.find('.language, .site-nav, .menu-button, .menu-sheet').remove();
  header.find('.brand').attr('href', homePaths[locale]);
  $('<a class="button legal-language"></a>')
    .attr({ href: legalPaths[kind][otherLocale], lang: otherLocale, hreflang: otherLocale })
    .text(otherLocale === 'es' ? 'Español' : 'English')
    .appendTo(header.find('.header-inner'));

  const footer = $('.site-footer');
  footer.find('.brand').attr('href', homePaths[locale]);
  footer.find(`[data-legal-page="${kind}"]`).attr('aria-current', 'page');

  return (
    <>
      <div dangerouslySetInnerHTML={{ __html: $.html($.root().children('svg').first()) + $.html($('.skip')) + $.html(header) }} />
      <main id="main" tabIndex={-1} className="wrap legal-main">
        <article className="legal-prose" dangerouslySetInnerHTML={{ __html: prose }} />
      </main>
      <div dangerouslySetInnerHTML={{ __html: $.html(footer) }} />
    </>
  );
}
