import { LegalPage, legalMetadata } from '@/legal';

export function generateMetadata() {
  return legalMetadata('terms', 'es');
}

export default function Page() {
  return <LegalPage kind="terms" locale="es" />;
}
