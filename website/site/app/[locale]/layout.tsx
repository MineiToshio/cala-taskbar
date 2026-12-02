import { notFound } from 'next/navigation';
import type { ReactNode } from 'react';
import { SiteDocument } from '@/document';
export { siteViewport as viewport } from '@/site';

export default async function LocaleLayout({
  children,
  params,
}: {
  children: ReactNode;
  params: Promise<{ locale: string }>;
}) {
  const { locale } = await params;
  if (locale !== 'en' && locale !== 'es') notFound();
  return <SiteDocument locale={locale}>{children}</SiteDocument>;
}
