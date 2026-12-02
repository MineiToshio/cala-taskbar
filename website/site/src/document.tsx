import type { ReactNode } from 'react';
import { PostHogAnalytics } from './posthog';
import type { Locale } from './site';
import './prototype/site.css';

export function SiteDocument({
  children,
  locale,
  analytics = true,
}: {
  children: ReactNode;
  locale: Locale;
  analytics?: boolean;
}) {
  const analyticsKey = analytics && process.env.NEXT_PUBLIC_POSTHOG_KEY;
  return (
    <html lang={locale}>
      {analyticsKey && <head><PostHogAnalytics analyticsKey={analyticsKey} /></head>}
      <body>{children}</body>
    </html>
  );
}
