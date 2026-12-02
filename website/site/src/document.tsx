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
  return (
    <html lang={locale}>
      <body>
        {children}
        {analytics && process.env.NEXT_PUBLIC_POSTHOG_KEY && <PostHogAnalytics />}
      </body>
    </html>
  );
}
