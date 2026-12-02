import { LegalPage, legalMetadata } from '@/legal';

export function generateMetadata() {
  return legalMetadata('terms', 'en');
}

export default function Page() {
  return <LegalPage kind="terms" locale="en" />;
}
