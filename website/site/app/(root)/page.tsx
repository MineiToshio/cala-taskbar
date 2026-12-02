import type { Metadata } from 'next';
import { alternateLanguages, homePaths, icons, metadataBase } from '@/site';

export const metadata: Metadata = {
  metadataBase,
  title: 'Cala',
  icons,
  alternates: { languages: alternateLanguages(homePaths) },
};

// Analytics treats this same-origin language hop as direct.
const redirect = `
  let calaLocale;
  try { calaLocale = localStorage.getItem('cala-website-language'); } catch {}
  if (calaLocale !== 'en' && calaLocale !== 'es') {
    calaLocale = (navigator.languages?.length ? navigator.languages : [navigator.language])
      .map(language => language.toLowerCase().split('-')[0])
      .find(language => language === 'en' || language === 'es') || 'en';
  }
  location.replace('/' + calaLocale + '/' + location.search + location.hash);
`;

export default function LanguageRedirect() {
  return (
    <>
      <script dangerouslySetInnerHTML={{ __html: redirect }} />
      <noscript>
        <main className="wrap">
          <h1>Cala</h1>
          <ul>
            <li><a href={homePaths.en} hrefLang="en" lang="en">English</a></li>
            <li><a href={homePaths.es} hrefLang="es" lang="es">Español</a></li>
          </ul>
        </main>
      </noscript>
    </>
  );
}
