# Sitio de Cala

Desde `website/site`, ejecuta `npm install` y `npm run dev` para desarrollar. `npm run build` genera el sitio en `out/`. Para revisar la exportación en local, usa `python3 -m http.server 8790 --directory out`.

El build lee las cuatro páginas legales de `content/legal/`. En Vercel, configura `website/site` como directorio raíz y añade `cala.pandatrack.app` al proyecto. `vercel.json` selecciona el despliegue estático, instala con `npm ci`, ejecuta `npm run build` y publica `out/` directamente. Crea en la zona DNS de `pandatrack.app` el registro que indique Vercel.

`NEXT_PUBLIC_POSTHOG_KEY` es opcional. Si se configura, el sitio envía visitas, orígenes de referencia y clics en Descargar a PostHog en EE. UU. mediante `POST /ingest/i/v0/e/`. Vercel también admite la ruta sin barra final. La normalización de URLs del deploy se deja desactivada para que el POST llegue directo al proxy. El script envía solo el origen y la ruta pública de la página y omite la cabecera `Referer`. El identificador dura una visita y el script prescinde de cookies y de almacenamiento del navegador.

Vercel sirve `/` como HTML estático. La página redirige según la preferencia guardada o, si no hay una, el primer idioma compatible de `navigator.languages`. Así se respeta el orden de idiomas del navegador. Las rutas `/en/` y `/es/` fijan su propio idioma. Si la página de destino recibe la raíz del propio sitio como referente, registra `$direct`. La redirección prescinde de transferir la atribución en la URL, el almacenamiento o las cookies.

`npm run build` finaliza el export después de Next. Las páginas publicadas usan enlaces HTML y los scripts del sitio. El finalizador retira la hidratación y coloca el script clásico de la demo en línea después del marcado y sus diccionarios en las dos portadas; también incluye en el `<head>` de esas portadas sus hojas de estilo. El build falla si la exportación no cumple esas condiciones.
