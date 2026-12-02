import { LegalPage, legalMetadata } from '@/legal';

export function generateMetadata() {
  return legalMetadata('privacy', 'es');
}

export default function Page() {
  return <LegalPage kind="privacy" locale="es" />;
}
