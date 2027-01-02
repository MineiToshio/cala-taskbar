import { readFileSync } from 'node:fs';
import { join } from 'node:path';
import { load } from 'cheerio';
import { downloadUrl, homePaths, latestReleaseUrl, legalPaths, licenseUrl, origin, strings, type LegalPageKind, type Locale } from '@/site';
import spain from '@/i18n/es-ES.json';

const template = readFileSync(join(process.cwd(), 'src/prototype/body.html'), 'utf8');

export function localizedMarkup(locale: Locale) {
  const $ = load(template, null, false);
  const dictionary: Record<string, string> = strings[locale];
  const spanishLabels: Record<string, string> = spain;
  const translate = (key: string) => {
    if (!Object.hasOwn(dictionary, key)) {
      throw new Error(`Missing Cala translation for ${locale}: ${key}`);
    }
    return dictionary[key];
  };

  $('[data-i18n]').each((_, element) => {
    const node = $(element);
    const key = node.attr('data-i18n')!;
    node.text(translate(key));
    if (Object.hasOwn(spanishLabels, key)) node.attr('data-es-es', spanishLabels[key]);
  });
  $('[data-i18n-label]').each((_, element) => {
    const node = $(element);
    node.attr('aria-label', translate(node.attr('data-i18n-label')!));
  });
  $('[data-legal-page]').each((_, element) => {
    const node = $(element);
    const paths = legalPaths[node.attr('data-legal-page') as LegalPageKind];
    node.attr({ href: paths[locale], 'data-en-href': paths.en, 'data-es-href': paths.es });
  });
  $('[data-license]').attr('href', licenseUrl);
  $('[data-download]').attr('href', downloadUrl);
  $('[data-latest-release]').attr('href', latestReleaseUrl);
  $('#language').find(`option[value="${locale}"]`).attr('selected', '');
  $('[data-manual-copy] input').attr('value', new URL(homePaths[locale], origin).href);
  const guide = locale === 'es'
    ? 'README.es.md#opción-2-descargando-el-archivo'
    : 'README.md#option-2-download-the-file';
  $('[data-install-guide]').attr('href', `https://github.com/MineiToshio/cala-taskbar/blob/HEAD/${guide}`);
  return $;
}
