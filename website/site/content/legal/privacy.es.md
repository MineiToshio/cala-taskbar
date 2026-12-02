# Política de privacidad

Vigente desde el 1 de diciembre de 2026.

PandaTrack es el responsable del tratamiento de datos de la app y el sitio web de Cala. Puedes escribirnos a [hello@pandatrack.app](mailto:hello@pandatrack.app).

## Qué se queda en tu Mac

La app Cala no recopila estadísticas de uso. Guarda tus ajustes en tu Mac y procesa allí la información de las ventanas, sus vistas previas y las lecturas del sistema y del disco. Cala usa el permiso de Ubicación de macOS para mostrar los nombres de las redes Wi-Fi cercanas. No lee tu ubicación geográfica. Desde Cala puedes conectarte a una red Wi-Fi o a un dispositivo Bluetooth enlazado.

## Informes de problemas y fallos

Si tu copia de Cala admite el envío de informes, **Reportar un problema** abre un formulario. Al pulsar **Enviar**, se envían a Sentry tu mensaje, su categoría y el correo que indiques para recibir una respuesta. Usamos los informes para investigar problemas y tu correo para responderte.

Todos los informes incluyen la versión y la compilación de Cala, la versión de macOS, el modelo del Mac, la arquitectura del procesador, la memoria, el idioma y la región, el número de pantallas, el estado de los permisos y algunos ajustes de Cala. Los informes de problemas también adjuntan por defecto registros recientes de Cala. Puedes revisar el adjunto o quitarlo antes del envío.

Si Cala vuelve a abrirse y encuentra un registro de fallo nuevo, la opción predeterminada es **Preguntarme**. Puedes revisar el informe y decidir si lo envías. En **Configuración → Ayuda y diagnóstico → Opciones avanzadas**, elige **Enviar sin preguntar** para enviar automáticamente a Sentry los próximos informes de fallos, o **No enviar nunca** para desactivar su envío. Cada informe de fallo incluye el registro del fallo, el diagnóstico y la actividad reciente, que puede mencionar apps. Cala añade un resumen cuando puede leer la secuencia de llamadas que provocó el fallo.

Cala oculta identificadores habituales, como las direcciones de correo y tu nombre de usuario local, en el texto técnico. Sus registros pueden contener identificadores de tareas o listas en las rutas de las solicitudes y fragmentos de las respuestas de error de Google. Estos datos pueden llegar a Sentry en un informe de problemas con registros adjuntos o en un informe de fallo, incluso si se envía automáticamente.

## Google Tasks y calendario

Al conectar Google Tasks, se abre la página de inicio de sesión de Google en tu navegador. Google devuelve un código de acceso a Cala en tu Mac. Cala solicita permisos de inicio de sesión y acceso a tu dirección de correo (`openid` y `email`) para identificar tu cuenta, y permiso de lectura y escritura sobre todas tus tareas de Google (`https://www.googleapis.com/auth/tasks`). Así puedes crear listas y añadir, editar, reordenar, completar o eliminar tareas.

Cala usa HTTPS para sincronizar con Google los nombres e identificadores de tus listas y cargar las tareas de las listas que elijas. Lee los títulos, las notas, las fechas de vencimiento y el estado de las tareas. Actualiza los datos mientras Tareas está activa, carga las tareas completadas recientemente cuando abres esa sección y envía tus cambios a Google. **Abrir en Google Tasks** abre el enlace de la tarea en tu navegador.

Cala mantiene en memoria las listas y tareas con las que trabajas. Guarda tu correo de Google y tu selección de listas en un archivo de configuración local. Guarda el token de renovación en el Llavero de tu Mac y lo usa para renovar el token de acceso temporal que mantiene en memoria.

Para desconectar la cuenta, elige **Configuración → Integraciones → Tareas → Desconectar**. Cala borra los datos de la cuenta y la selección de listas, intenta eliminar el token del Llavero y solicita a Google que revoque el acceso si el token de renovación está en memoria. Tus tareas permanecen en Google Tasks. Para revocar el acceso por tu cuenta, selecciona Cala en [las aplicaciones vinculadas a tu cuenta de Google](https://myaccount.google.com/linkedapps), revisa sus permisos y retira el acceso. Desconectar la cuenta no borra los registros de diagnóstico ni los informes anteriores. Puedes escribirnos para solicitar que eliminemos un informe que hayas enviado.

Calendario usa un permiso independiente de macOS. Con el permiso de acceso completo, Cala lee mediante EventKit los eventos de los calendarios de macOS que elijas, incluidos los calendarios de Google que hayas añadido allí. Muestra títulos, horarios y ubicaciones, y busca enlaces de reunión en las direcciones web, las ubicaciones y las notas de los eventos. **Unirse** abre el enlace de la reunión. Puedes editar los eventos en Calendario o retirar el permiso de Cala en Configuración del Sistema de macOS. Cala no solicita permisos para la API de Google Calendar.

Cala usa los datos de Google Tasks para ofrecer la función Tareas y los datos de diagnóstico descritos arriba para investigar problemas. No vendemos los datos de usuarios de Google ni los usamos para publicidad. El uso y la transferencia por parte de Cala de la información recibida de las API de Google se ajustarán a la [Política de Datos de Usuario de los Servicios de API de Google](https://developers.google.com/terms/api-services-user-data-policy), incluidos los requisitos de uso limitado.

## Otras conexiones

- **Actualizaciones.** Por defecto, Cala consulta GitHub automáticamente. Las solicitudes incluyen tu versión de Cala y pueden seguir redirecciones HTTPS. La instalación automática está desactivada por defecto. Antes de instalar, Cala verifica la firma de la lista de actualizaciones y comprueba el tamaño y la suma de comprobación de la descarga. Puedes cambiar estos ajustes o buscar actualizaciones manualmente en **Configuración → Ayuda y diagnóstico**.
- **Correo.** Cala inicia sesión en Gmail, Mail de iCloud o Yahoo Mail mediante una conexión IMAP cifrada con tu contraseña de aplicación. Sincroniza los mensajes recientes y envía al proveedor acciones como archivar un mensaje. Guarda la contraseña en el Llavero de tu Mac y almacena una copia local de los mensajes. Por defecto, al abrir un mensaje pueden cargarse imágenes externas y el remitente puede saber que lo abriste. Puedes desactivarlo en la configuración de Correo. Los enlaces de configuración y de correo web abren el sitio del proveedor. Los de Gmail pueden incluir tu dirección de correo.
- **Proyectos.** Cala puede usar tu sesión de GitHub CLI para consultar repositorios, solicitudes de cambios y sus comprobaciones. Usa tokens guardados en el Llavero de tu Mac para consultar equipos y despliegues en Vercel, y organizaciones, proyectos e incidencias en Sentry. Para localizar una vista previa, puede enviar a Vercel el identificador de un commit de GitHub. Puede consultar el servidor regional de Sentry de tu organización. Estas consultas se realizan mientras Proyectos está activo o cuando abres la configuración de un proveedor. Los enlaces de proyectos abren el destino que elijas.
- **Uso de Claude y Codex.** Cala lee datos locales de cuota, incluidos registros de uso de los archivos de sesión de Codex, y guarda el historial de cuotas en tu Mac. Puede consultar a Anthropic con tu token de acceso de Claude Code o pedir los datos de uso a la herramienta de Codex instalada. Si falta la herramienta o los datos de restablecimientos están incompletos, Cala puede conectarse a chatgpt.com con tu token de acceso y el identificador de tu cuenta. Fuera de las consultas programadas, Cala puede pedir a Claude Code que envíe un mensaje breve para renovar una sesión caducada, lo que puede consumir parte de tu cuota. Si confirmas un restablecimiento de Codex, Cala usa la herramienta instalada. Los restablecimientos de Claude se abren en claude.ai.
- **Docker y servidores locales.** Cala se comunica con el motor de contenedores mediante un socket local. Si eliges **Iniciar sesión en Docker Hub**, abre el comando de inicio de sesión de Docker en Terminal. Si abres un servidor o un puerto publicado por un contenedor, se abre su dirección en tu navegador.

## Estadísticas y descargas del sitio web

Vercel aloja el sitio web. Cuando la medición está activada, el sitio envía las visitas a las páginas y los clics en Descargar a PostHog, en Estados Unidos, a través del proxy `/ingest` del propio sitio. Los eventos incluyen la dirección de la página, la página de procedencia cuando está disponible y datos como el navegador, el sistema operativo y el tamaño de la pantalla. Los clics en Descargar también incluyen el idioma del sitio y la ubicación del botón en la página.

PostHog mantiene en memoria los identificadores que usa para las estadísticas y no utiliza cookies de medición. La grabación de sesiones y la captura automática de interacciones están desactivadas. El sitio recuerda el idioma, el tema y tus preferencias de bandeja de la demostración en el almacenamiento local de tu navegador.

GitHub aloja las descargas de la app. La [Declaración de privacidad de GitHub](https://docs.github.com/en/site-policy/privacy-policies/github-general-privacy-statement) se aplica cuando visitas GitHub o descargas algo desde allí.

## Tus derechos

Según dónde vivas, puedes tener derecho a acceder a tus datos personales, corregirlos, borrarlos, recibir una copia u oponerte a su uso o limitarlo. Escribe a [hello@pandatrack.app](mailto:hello@pandatrack.app) para hacer una solicitud sobre los datos que tenemos. Puedes administrar los permisos de la app y las cuentas conectadas en tu Mac.

## Menores de edad

Cala y su sitio web están dirigidos al público general. No recopilamos a sabiendas datos personales de menores de 13 años. Si crees que un menor nos envió datos personales, escríbenos para que podamos eliminarlos.

## Cambios

Publicaremos aquí los cambios de esta política y actualizaremos la fecha de vigencia.
