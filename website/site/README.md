# Sitio de Cala

Desde `website/site`, ejecuta `npm install` y `npm run dev` para desarrollar. `npm run build` genera el sitio en `out/`. Para revisar la exportación en local, usa `python3 -m http.server 8790 --directory out`.

El build lee las cuatro páginas legales de `content/legal/`. En Vercel, configura `website/site` como directorio raíz y añade `cala.pandatrack.app` al proyecto. Crea en la zona DNS de `pandatrack.app` el registro que indique Vercel.

`NEXT_PUBLIC_POSTHOG_KEY` es opcional. Si se configura, el sitio envía visitas, referencias y clics en Descargar al proxy `/ingest` de PostHog en EE. UU. Un script en el HTML empieza a capturar antes que la demo y usa solicitudes que pueden terminar al salir de la página. El identificador dura una visita y el script prescinde de cookies y de almacenamiento del navegador.

Vercel sirve `/` como HTML estático. La página redirige según la preferencia guardada o, si no hay una, el primer idioma compatible de `navigator.languages`. Así se respeta el orden de idiomas del navegador sin intentar interpretar los pesos de `Accept-Language` con expresiones regulares. Las rutas `/en/` y `/es/` fijan su propio idioma.

`npm run build` finaliza el export después de Next. Las páginas publicadas usan enlaces HTML y los scripts del sitio, por lo que se omiten los recursos de hidratación. El script de la demo se solicita desde el encabezado y se ejecuta tras leer el cuerpo, antes de `DOMContentLoaded`.
