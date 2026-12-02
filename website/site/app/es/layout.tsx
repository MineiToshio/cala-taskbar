import type { ReactNode } from 'react';
import { SiteDocument } from '@/document';

export default function Layout({ children }: { children: ReactNode }) {
  return <SiteDocument locale="es">{children}</SiteDocument>;
}
