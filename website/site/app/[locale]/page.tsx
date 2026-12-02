import Script from 'next/script';
import { localizedMarkup } from '@/prototype/markup';
import {
  downloadUrl, homePaths, licenseUrl, locales, pageMetadata, serializeScriptData, strings, type Locale,
} from '@/site';

type PageProps = { params: Promise<{ locale: Locale }> };

export const dynamicParams = false;

export function generateStaticParams() {
  return locales.map((locale) => ({ locale }));
}

export async function generateMetadata({ params }: PageProps) {
  const { locale } = await params;
  const copy = strings[locale];
  return pageMetadata(locale, homePaths, copy.title, copy.heroLead);
}

// Keep the bilingual runtime data distinct from the locale's pre-rendered copy.
const runtimeStrings = serializeScriptData(strings).replaceAll(' ', '\\u0020');

export default async function Home({ params }: PageProps) {
  const { locale } = await params;
  const markup = localizedMarkup(locale).html();
  const application = {
    '@context': 'https://schema.org',
    '@type': 'SoftwareApplication',
    name: 'Cala',
    operatingSystem: 'macOS 14 or later',
    applicationCategory: 'UtilitiesApplication',
    offers: { '@type': 'Offer', price: 0, priceCurrency: 'USD' },
    downloadUrl,
    license: licenseUrl,
    publisher: { '@type': 'Organization', name: 'PandaTrack' },
    inLanguage: locale,
  };

  return (
    <>
      <div suppressHydrationWarning dangerouslySetInnerHTML={{ __html: markup }} />
      <script type="application/ld+json" dangerouslySetInnerHTML={{ __html: serializeScriptData(application) }} />
      <script id="cala-strings" type="application/json" dangerouslySetInnerHTML={{ __html: runtimeStrings }} />
      {/* The demo canonicalizes initial deep links after Next has restored its URL. */}
      <Script src="/site.js" strategy="afterInteractive" />
    </>
  );
}
