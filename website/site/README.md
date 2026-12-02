# Sitio de Cala

Desde `website/site`, ejecuta `npm install` y `npm run dev` para desarrollar. `npm run build` genera el sitio en `out/`. Para revisar la exportación en local, usa `python3 -m http.server 8790 --directory out`.

El build lee las cuatro páginas legales de `content/legal/`. En Vercel, configura `website/site` como directorio raíz y añade `cala.pandatrack.app` al proyecto. Crea en la zona DNS de `pandatrack.app` el registro que indique Vercel.

`NEXT_PUBLIC_POSTHOG_KEY` es opcional. Usa la clave del proyecto web de Cala si quieres activar la medición. En Vercel, `/ingest` reenvía los eventos a PostHog. La redirección de Vercel usa el idioma del navegador. Cuando el alojamiento sirve el HTML de `/`, la página también puede leer la preferencia guardada en el navegador.
