import { downloadUrl, homePaths, legalPaths, origin } from '@/site';

export const dynamic = 'force-static';

export function GET() {
  return new Response(`# Cala

Cala is a free Mac taskbar for macOS 14 and later on Apple silicon and Intel. It lets you switch between open windows, arrange them with Zones, and open widgets from the tray.

Cala’s optional Weather tray widget shows current conditions, a six-hour forecast, a seven-day forecast, UV index, humidity, wind, and cloud cover. It supports Celsius with km/h and Fahrenheit with mph. From Cala 1.5.18, it uses your Mac’s approximate location by default. You can also choose a city.

The Music widget plays YouTube Music inside Cala. Browse your library, search for songs, and manage playback and the queue from the taskbar. Sign in once in Cala. Your session stays on your Mac.

The Neon widget shows remaining Free plan transfer and compute by project. To show it in the bar, sign in to Neon CLI (neonctl) and connect Neon in Cala’s Settings → Integrations.

On the first launch after a browser download, macOS shows a warning because Cala is not notarized by Apple. The installation guide explains the one-time approval for macOS 14 and 15 or later, and offers a Terminal command that skips the warning.

La primera vez que abres Cala tras descargarla desde el navegador, macOS muestra un aviso porque Apple no la ha notarizado. La guía explica cómo autorizar Cala una sola vez en macOS 14 y en macOS 15 o posterior. También ofrece un comando de Terminal que evita el aviso.

- English: ${origin}${homePaths.en}
- Español: ${origin}${homePaths.es}
- Installation guide: ${origin}${homePaths.en}#install
- Guía de instalación: ${origin}${homePaths.es}#install
- Privacy Policy: ${origin}${legalPaths.privacy.en}
- Política de privacidad: ${origin}${legalPaths.privacy.es}
- Terms: ${origin}${legalPaths.terms.en}
- Términos: ${origin}${legalPaths.terms.es}
- Source: https://github.com/MineiToshio/cala-taskbar
- Download: ${downloadUrl}
`, { headers: { 'Content-Type': 'text/plain; charset=utf-8' } });
}
