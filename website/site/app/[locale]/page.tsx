import Script from 'next/script';
import { localizedMarkup } from '@/prototype/markup';
import {
  downloadUrl, homeMetadata, licenseUrl, locales, serializeScriptData, strings, type Locale,
} from '@/site';

type PageProps = { params: Promise<{ locale: Locale }> };

export const dynamicParams = false;

export function generateStaticParams() {
  return locales.map((locale) => ({ locale }));
}

export async function generateMetadata({ params }: PageProps) {
  const { locale } = await params;
  return homeMetadata[locale];
}

// Keep the bilingual runtime data distinct from the locale's pre-rendered copy.
const runtimeStrings = serializeScriptData(strings);
const runtimeHead = serializeScriptData(homeMetadata);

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
      <div data-cala-markup="" suppressHydrationWarning dangerouslySetInnerHTML={{ __html: markup }} />
      <script id="cala-application" type="application/ld+json" dangerouslySetInnerHTML={{ __html: serializeScriptData(application) }} />
      <script id="cala-strings" type="application/json" dangerouslySetInnerHTML={{ __html: runtimeStrings }} />
      <script id="cala-head" type="application/json" dangerouslySetInnerHTML={{ __html: runtimeHead }} />
      {process.env.NODE_ENV === 'development'
        ? <Script src="/site.js" strategy="afterInteractive" />
        : <script src="/site.js" />}
    </>
  );
}
