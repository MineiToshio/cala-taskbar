# Política de privacidad

Vigente desde el 28 de diciembre de 2026.

PandaTrack es el responsable del tratamiento de datos de la app y el sitio web de Cala. Puedes escribirnos a [hello@pandatrack.app](mailto:hello@pandatrack.app).

## Qué se queda en tu Mac

La app Cala no recopila estadísticas de uso. Guarda tus ajustes en tu Mac y procesa allí la información de las ventanas, sus vistas previas y las lecturas del sistema y del disco. Cala usa el permiso de Ubicación de macOS para mostrar los nombres de las redes Wi-Fi cercanas y, de forma predeterminada al activar Clima, para obtener una ubicación aproximada para el pronóstico. Desde Cala puedes conectarte a una red Wi-Fi o a un dispositivo Bluetooth enlazado.

## Informes de problemas y fallos

Si tu copia de Cala admite el envío, puedes usar **Reportar un problema** para enviar un informe por tu cuenta. Puedes revisar tu mensaje, tu correo de contacto opcional y los datos técnicos que decidas incluir. Cala envía tu mensaje y tu correo de contacto opcional tal como los escribes. Usamos los informes para investigar problemas y tu correo para responderte. Si el envío no está disponible, puedes copiar el informe y compartirlo por tu cuenta.

Los informes solo comparten datos técnicos seleccionados. Estos pueden incluir información sobre Cala, macOS y tu Mac, el estado de los permisos, algunos ajustes y actividad reciente registrada de forma estructurada. Los informes de problemas incluyen estos datos por defecto y puedes quitarlos antes de enviar el informe.

Tras un fallo, Cala te pregunta antes de enviar un informe la próxima vez que se abre. La opción predeterminada se llama **Preguntarme**. Puedes revisar el informe y decidir si lo envías. En **Configuración → Ayuda y diagnóstico → Opciones avanzadas**, dentro de **Si Cala se cierra sola**, elige **Enviar sin preguntar** para enviar automáticamente los próximos informes de fallos, o **No enviar nunca** para desactivar su envío. Los informes de fallos incluyen un resumen con datos seleccionados del fallo y actividad reciente registrada de forma estructurada. Si envías un informe de fallo por tu cuenta, puedes añadir un mensaje y un correo de contacto opcional.

Cala envía los informes de fallos y problemas solo a Sentry. Los datos técnicos excluyen los datos de Google Tasks y Google Calendar, incluidos los identificadores, los títulos y los datos de cuenta.

## Google Tasks y calendario

Para conectar Tareas, inicia sesión con Google en tu navegador. Google devuelve un código de autorización a Cala en tu Mac. Cala solicita permisos de inicio de sesión y acceso a tu dirección de correo (`openid` y `email`) para identificar tu cuenta, y permiso de lectura y escritura sobre todas tus tareas de Google (`https://www.googleapis.com/auth/tasks`). Así puedes crear listas y añadir, editar, reordenar, completar o eliminar tareas.

Mediante HTTPS, Cala obtiene los nombres e identificadores de tus listas, lee títulos, notas, fechas de vencimiento y estado de las tareas de las listas que elijas, y envía tus cambios a Google. Sincroniza los datos mientras Tareas está activa y carga las tareas completadas recientemente cuando abres esa sección. También puedes abrir una tarea en tu navegador.

Cala mantiene en memoria las listas, las tareas y el token de acceso temporal. Guarda tu correo y tu selección de listas en la configuración local y conserva el token de renovación en el Llavero de tu Mac para renovar el acceso.

Para desconectar la cuenta, elige **Configuración → Integraciones → Tareas → Desconectar**. Cala borra los datos de la cuenta y la selección de listas, intenta eliminar el token del Llavero y solicita a Google que revoque el acceso si el token de renovación está en memoria. Tus tareas permanecen en Google Tasks. Para revocar el acceso por tu cuenta, selecciona Cala en [las aplicaciones vinculadas a tu cuenta de Google](https://myaccount.google.com/linkedapps), revisa sus permisos y retira el acceso. Desconectar la cuenta no borra los registros de diagnóstico ni los informes anteriores. Puedes escribirnos para solicitar que eliminemos un informe que hayas enviado.

Calendario usa un permiso independiente de macOS. Con el permiso de acceso completo, Cala usa EventKit para leer eventos de los calendarios de tu Mac, incluidos los de Google que hayas añadido a macOS. Puedes elegir qué calendarios aparecen en Cala. Cala muestra títulos, horarios y ubicaciones, y busca enlaces de reunión en las direcciones web, las ubicaciones y las notas de los eventos. **Unirse** abre el enlace de la reunión. Puedes editar los eventos en Calendario o retirar el permiso de Cala en Configuración del Sistema de macOS. Cala no solicita permisos para la API de Google Calendar.

Cala usa los datos de Google Tasks para gestionar tus tareas. No vendemos los datos de usuarios de Google ni los usamos para publicidad. El uso y la transferencia por parte de Cala de la información recibida de las API de Google se ajustarán a la [Política de Datos de Usuario de los Servicios de API de Google](https://developers.google.com/terms/api-services-user-data-policy), incluidos los requisitos de uso limitado.

## Otras conexiones

- **Actualizaciones.** Por defecto, Cala busca actualizaciones automáticamente en GitHub, desde donde también las descarga. Las solicitudes incluyen tu versión de Cala y pueden seguir redirecciones HTTPS. La instalación automática está desactivada por defecto. Antes de instalar, Cala verifica la firma de la lista de actualizaciones y comprueba el tamaño y la suma de comprobación de la descarga. Puedes cambiar estos ajustes o buscar actualizaciones manualmente en **Configuración → Ayuda y diagnóstico**.
- **Correo.** Si conectas Gmail, Mail de iCloud o Yahoo Mail, Cala inicia sesión mediante una conexión IMAP cifrada con tu contraseña de aplicación. Sincroniza los mensajes recientes y envía al proveedor acciones como archivar un mensaje. Guarda la contraseña en el Llavero de tu Mac y almacena una copia local de los mensajes. Por defecto, al abrir un mensaje pueden cargarse imágenes externas y el remitente puede saber que lo abriste. Puedes desactivarlo en la configuración de Correo. Los enlaces de configuración y de correo web abren el sitio del proveedor. Los de Gmail pueden incluir tu dirección de correo.
- **Proyectos.** Mientras Proyectos está activo, Cala puede usar tu sesión de GitHub CLI para consultar repositorios, solicitudes de cambios y sus comprobaciones. Usa tokens guardados en el Llavero de tu Mac para consultar equipos y despliegues en Vercel, y organizaciones, proyectos e incidencias en Sentry. Para localizar una vista previa, puede enviar a Vercel el identificador de un commit de GitHub. Las consultas a Sentry pueden pasar por el servidor regional de tu organización. Abrir la configuración de un proveedor también puede iniciar una consulta. Los enlaces a las comprobaciones y las vistas previas se abren en tu navegador.
- **Neon.** Cala usa tu sesión de neonctl para consultar el consumo de Neon en modo de solo lectura. No guarda tu clave ni envía esos datos al desarrollador.
- **Uso de Claude y Codex.** Mientras las consultas de uso están activas, Cala lee datos locales de cuota, incluidos registros de las sesiones de Codex, y guarda el historial de cuotas en tu Mac. Puede consultar a Anthropic con tu token de acceso de Claude Code o pedir los datos de uso a la herramienta de Codex instalada. Si falta la herramienta o los datos de restablecimientos están incompletos, Cala puede conectarse a chatgpt.com con tu token de acceso y el identificador de tu cuenta. Cuando tu sesión de Claude Code está por caducar o ya caducó, Cala puede iniciar Claude Code en segundo plano para renovarla. Esto envía el mensaje de una palabra «ok» al modelo Haiku de Claude, sin herramientas, y puede consumir un poco de tu plan. Si la sesión sigue caducada, la fila de Claude se oculta hasta que Claude Code la renueve. Para detener las consultas de Claude y esta renovación, desactiva Claude en **Configuración → Integraciones → Claude y Codex**. Si confirmas un restablecimiento de Codex, Cala usa la herramienta instalada. Los restablecimientos de Claude se abren en claude.ai.
- **YouTube Music.** El reproductor dentro de Cala es opcional. Al usarlo, Cala abre YouTube Music en una vista web dentro de la app, donde inicias sesión con Google. Las solicitudes van a Google y YouTube, que reciben lo que enviaría un navegador, como tu dirección IP. Se aplica la [Política de Privacidad de Google](https://policies.google.com/privacy). Cala usa esa sesión para mostrar tu biblioteca, tus listas, tus Me gusta y la cola, y para enviar lo que decidas hacer, como reproducir una canción o marcarla con Me gusta. La sesión se guarda en tu Mac, en los datos web propios de Cala, aparte de tus navegadores. Mientras Música está en la barra o en Más y **Mantener reproductor listo** está activado (así viene), Cala carga YouTube Music en segundo plano al arrancar si ya iniciaste sesión, aunque no abras el reproductor. Con la opción desactivada, lo carga cuando abres o usas el reproductor y lo mantiene cargado hasta que desactives el reproductor, ocultes Música o salgas de Cala. Puedes cambiar **Mantener reproductor listo** o desactivar **YouTube Music (Cala)** en **Configuración → Bandeja → Música**. Desactivar el reproductor no cierra tu sesión. Para borrarla, usa **Cerrar sesión en YouTube Music** ahí mismo. Desinstalar Cala también la borra. Aparte, si das permiso, Cala puede leer lo que suena en una pestaña de YouTube Music de Chrome o Brave y controlarla. **YouTube Music (Chrome / Brave)** lo desactiva.
- **Clima.** Mientras Clima está habilitado, Cala envía a Open-Meteo coordenadas redondeadas a dos decimales para obtener el pronóstico. Si buscas una ciudad, Cala envía a Open-Meteo el texto de búsqueda y el idioma de la app. Open-Meteo recibe tu dirección IP con estas solicitudes. Según sus [condiciones y aviso de privacidad](https://open-meteo.com/en/terms#privacy), puede registrar direcciones IP y coordenadas y borra los registros del servidor de la API gratuita después de 90 días. En el modo predeterminado **Automática (este Mac)**, Cala solicita tu ubicación aproximada periódicamente y cuando el Mac sale del reposo. Solo envía las coordenadas redondeadas al servicio de geocodificación de Apple para identificar la ciudad. Cala guarda en tu Mac la última ubicación redondeada y la ciudad que elijas. Puedes cambiar a **Elegir una ciudad** en la configuración de Clima.
- **Docker y servidores locales.** Cala se comunica con el motor de contenedores mediante un socket local. Si eliges **Iniciar sesión en Docker Hub**, abre el comando de inicio de sesión de Docker en Terminal. Si abres un servidor o un puerto publicado por un contenedor, se abre su dirección en tu navegador.

## Estadísticas y descargas del sitio web

Vercel aloja el sitio web. Cuando la medición está activada, el sitio envía las visitas a las páginas y los clics en Descargar a PostHog, en Estados Unidos, a través del proxy `/ingest` del propio sitio. Los eventos incluyen la dirección de la página, la página de procedencia cuando está disponible y un identificador aleatorio para la visita actual. Los clics en Descargar también incluyen el idioma del sitio y la ubicación del botón en la página.

PostHog mantiene en memoria los identificadores que usa para las estadísticas y no utiliza cookies de medición. No crea perfiles de visitantes anónimos. La grabación de sesiones y la captura automática de interacciones están desactivadas. El sitio recuerda el idioma, el tema y tus preferencias de bandeja de la demostración en el almacenamiento local de tu navegador.

GitHub aloja las descargas de la app. La [Declaración de privacidad de GitHub](https://docs.github.com/en/site-policy/privacy-policies/github-general-privacy-statement) se aplica cuando visitas GitHub o descargas algo desde allí.

## Tus derechos

Según dónde vivas, puedes tener derecho a acceder a tus datos personales, corregirlos, borrarlos, recibir una copia u oponerte a su uso o limitarlo. Escribe a [hello@pandatrack.app](mailto:hello@pandatrack.app) para hacer una solicitud sobre los datos que tenemos. Puedes administrar los permisos de la app y las cuentas conectadas en tu Mac.

## Menores de edad

Cala y su sitio web están dirigidos al público general. No recopilamos a sabiendas datos personales de menores de 13 años. Si crees que un menor nos envió datos personales, escríbenos para que podamos eliminarlos.

## Cambios

Publicaremos aquí los cambios de esta política y actualizaremos la fecha de vigencia.
