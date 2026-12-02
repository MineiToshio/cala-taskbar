import type { ReactNode } from 'react';
import { SiteDocument } from '@/document';

export default function Layout({ children }: { children: ReactNode }) {
  return <SiteDocument locale="en" analytics={false}>{children}</SiteDocument>;
}
