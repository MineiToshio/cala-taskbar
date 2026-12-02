import type { Metadata } from 'next';
import en from './i18n/en.json';
import es from './i18n/es.json';

export const strings = { en, es };
export const locales = ['en', 'es'] as const;
export type Locale = (typeof locales)[number];
export type LegalPageKind = 'privacy' | 'terms';

export const origin = 'https://cala.pandatrack.app';
export const downloadUrl = 'https://github.com/MineiToshio/cala-taskbar/releases/latest';
export const licenseUrl = 'https://polyformproject.org/licenses/noncommercial/1.0.0/';

export const homePaths = { en: '/en/', es: '/es/' };
export const legalPaths = {
  privacy: { en: '/en/privacy/', es: '/es/privacidad/' },
  terms: { en: '/en/terms/', es: '/es/terminos/' },
};

export const metadataBase = new URL(origin);
export const icons = {
  icon: { url: '/favicon.png', type: 'image/png', sizes: '32x32' },
  apple: { url: '/apple-touch-icon.png', type: 'image/png', sizes: '180x180' },
};

export function alternateLanguages(paths: Record<Locale, string>) {
  return { ...paths, 'x-default': paths.en };
}

export function pageMetadata(
  locale: Locale,
  paths: Record<Locale, string>,
  title: string,
  description: string,
): Metadata {
  const url = paths[locale];
  const image = { url: '/og.png', width: 1200, height: 630, alt: 'Cala' };

  return {
    metadataBase,
    title,
    description,
    icons,
    alternates: { canonical: url, languages: alternateLanguages(paths) },
    openGraph: {
      type: 'website',
      siteName: 'Cala',
      url,
      title,
      description,
      locale: locale === 'es' ? 'es_ES' : 'en_US',
      alternateLocale: locale === 'es' ? 'en_US' : 'es_ES',
      images: [image],
    },
    twitter: { card: 'summary_large_image', title, description, images: [image] },
  };
}

export function serializeScriptData(value: unknown) {
  return JSON.stringify(value).replace(/</g, '\\u003c');
}
