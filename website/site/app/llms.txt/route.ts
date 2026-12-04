import { downloadUrl, homePaths, legalPaths, origin } from '@/site';

export const dynamic = 'force-static';

export function GET() {
  return new Response(`# Cala

Cala is a free Mac taskbar for macOS 14 and later on Apple silicon and Intel. It lets you switch between open windows, arrange them with Zones, and open widgets from the tray.

Cala 1.5.17 adds an optional Weather tray widget with current conditions, yesterday’s estimate, and the forecast through the next five days in Celsius or Fahrenheit.

- English: ${origin}${homePaths.en}
- Español: ${origin}${homePaths.es}
- Privacy Policy: ${origin}${legalPaths.privacy.en}
- Política de privacidad: ${origin}${legalPaths.privacy.es}
- Terms: ${origin}${legalPaths.terms.en}
- Términos: ${origin}${legalPaths.terms.es}
- Source: https://github.com/MineiToshio/cala-taskbar
- Download: ${downloadUrl}
`, { headers: { 'Content-Type': 'text/plain; charset=utf-8' } });
}
