# Entender y «optimizar» la Mac desde Cala: research y propuesta

**Fecha:** 19 de diciembre de 2026 · **Mac de referencia:** macOS 27.2.1 (Golden Gate, build 26B131, Darwin 27.2.0), Apple silicon, 16 GB de RAM · **Cala:** 1.5.57, revisión declarada `ce7b7f4`.
**Estado:** propuesta para decidir, versión 2. Corrige la versión 1 según una verificación adversarial independiente (41 hallazgos, §8 apéndice E). No cambia código. Las decisiones del owner están en §6.6.

**Convenciones.**
- Cada afirmación factual lleva enlace. Lo que no se pudo confirmar se marca **[no verificado]**.
- Las rutas de Cala son relativas a la raíz del repo, con línea de `ce7b7f4`.
- Los datos de esta Mac remiten a filas del [apéndice B](#apéndice-b-lecturas-de-esta-mac).
- Las páginas de manual locales (`man 1 launchctl`, `man 5 launchd.plist`, `man 1 memory_pressure`) se citan como texto porque no tienen URL.
- Siglas: **root** = administrador del sistema · **FDA** = acceso total al disco · **SIP** = protección de integridad del sistema · **TCC** = control de permisos de privacidad · **BTM** = registro de tareas de fondo de macOS.

---

## 0. Resumen ejecutivo

**Recomendación.** No construir un «optimizador» con botones de acelerar. Casi todo lo que venden los optimizadores es placebo o dañino en macOS, o ya lo resuelve el sistema o Cala (§4). Hay otras mejoras medibles (cerrar apps pesadas bajo presión, reducir la carga que genera swap, la carga de batería, liberar espacio dirigido), pero Cala ya cubre la mayoría ([`SystemAdvice.swift:17`](../../Sources/Cala/SystemAdvice.swift#L17), [`RestartRules.swift:49`](../../Sources/Cala/RestartRules.swift#L49), [`Cleanup.swift:949`](../../Sources/Cala/Cleanup.swift#L949)).

**Primer incremento: explicar qué arranca solo.** Cala ya mide procesos y no tiene ningún inventario de arranque ([`Lifecycle.swift:4`](../../Sources/Cala/Lifecycle.swift#L4)). Además, es lo primero que busca alguien que viene de Windows (Task Manager → Inicio, Services.msc). En esta Mac, la carga pesada observada fue de apps y desarrollo, no de agentes de inicio ([apéndice B](#apéndice-b-lecturas-de-esta-mac)). Por eso el valor está en **entender y vigilar**, no en una promesa de velocidad. La ventaja a validar es reunir en una ventana la configuración, la explicación y, cuando se pueda, el consumo observado.

**MVP en dos fases.** Lo pone en marcha una fila nueva del panel System. No necesita root, FDA, Automatización, entitlements nuevos ni escribir fuera de `Application Support/Cala`.
- **Inventario de configuraciones**, solo de las 3 carpetas de terceros. Separa las definiciones válidas, los **marcadores vacíos** (en esta Mac, 5 de Google) y los archivos ilegibles. Avisa de que la lista no cubre todo lo que macOS abre al iniciar sesión.
- **Cuándo pide arrancar**, traducido según las reglas de `launchd.plist`: «Al cargarse», «Se reinicia si se cierra con error», «Intervalo solicitado: 1 h». Si hay ambigüedad, «No se puede saber».
- **Quién firmó el ejecutable**, con la firma **validada**, separado de «App asociada (probable)» y de «En tu cuenta, autor desconocido». Si el programa es un intérprete (`/bin/bash`, `python`…) se avisa de que la firma de Apple no dice quién escribió el script.
- **Estado del destino**: «Programa presente», «Destino no encontrado» (solo con la ausencia confirmada en una ruta local comprobable), «Sin acceso», «Volumen no disponible». Ningún estado autoriza a borrar.
- **Acciones solo de lectura o de navegación**: Mostrar en Finder (`NSWorkspace`, sin Automatización), Abrir Ajustes y una ficha «¿Qué es esto?».
- **Guía «Mac para quien viene de Windows»** con textos de ayuda en Detalles de Memoria.
- **Fase 1b (opcional):** «Proceso observado ahora», si el owner acepta depender de libproc, que Apple marca como **interfaz privada** (§3.1). Estados: «Coincidencia probable», «Proceso compartido», «Sin proceso observado» y «Sin datos». Nunca estima ahorro.

**Fase 2:** auxiliares empaquetados en apps, comparación con el escaneo anterior y, si el owner decide, pausar agentes **propios de la cuenta** con registro completo y deshacer (§6.6, pregunta 2).

---

## 1. Matriz de features

Columna macOS: **Existe** (hay equivalente y tiene sentido mostrarlo o construirlo), **macOS ya lo resuelve** y **No aplica**.

| Capacidad | Herramientas Windows | Equivalente macOS | Herramientas Mac | ¿Ya en Cala? |
|---|---|---|---|---|
| **Arranque (ítems de inicio)** | Startup Apps y Task Manager ([MS](https://support.microsoft.com/en-us/windows/experience/startup-boot/configure-startup-applications-in-windows)), Autoruns ([MS](https://learn.microsoft.com/sysinternals/downloads/autoruns)), msconfig ([MS](https://support.microsoft.com/en-us/windows/experience/startup-boot/how-to-perform-a-clean-boot-in-windows)) | **Existe**: General → Ítems de inicio y extensiones, y BTM ([Apple 27](https://support.apple.com/es-es/guide/mac-help/mtusr003/27/mac/27), [Apple Deployment](https://support.apple.com/guide/deployment/depdca572563/web)) | Ajustes, KnockKnock ([OS](https://objective-see.org/products/knockknock.html)), CleanMyMac ([MacPaw](https://cms-static.macpaw.com/support/cleanmymac/knowledgebase/manage-background-items)), Lingon ([PB](https://www.peterborgapps.com/lingon/)) | Solo su propio inicio con `SMAppService.mainApp` ([`Lifecycle.swift:13`](../../Sources/Cala/Lifecycle.swift#L13)) y un enlace a Ajustes ([`Lifecycle.swift:101`](../../Sources/Cala/Lifecycle.swift#L101)). **Sin inventario de terceros** |
| **Servicios** | Services.msc y msconfig ([MS](https://support.microsoft.com/en-us/windows/experience/system-configuration-tools-in-windows)) | **Existe** con otra forma: `launchd`, LaunchAgents y LaunchDaemons ([Apple](https://developer.apple.com/library/archive/documentation/MacOSX/Conceptual/BPSystemStartup/Chapters/DesigningDaemons.html)). Los de Apple están en el volumen sellado ([Apple SSV](https://support.apple.com/guide/security/secd698747c9/web)) | Lingon Pro, KnockKnock, BlockBlock ([OS](https://objective-see.org/products/blockblock.html)) | No. Docker y Servidores cubren sus propios procesos ([`ServersService.swift:87`](../../Sources/Cala/ServersService.swift#L87)) |
| **Procesos y consumo** | Task Manager, Process Explorer ([MS](https://learn.microsoft.com/en-us/sysinternals/downloads/process-explorer)), RAMMap ([MS](https://learn.microsoft.com/sysinternals/downloads/rammap)) | **Existe**: Monitor de Actividad ([Apple](https://support.apple.com/guide/activity-monitor/welcome/mac)) | Monitor de Actividad, Stats ([GH](https://github.com/exelban/stats)), iStat Menus ([Bjango](https://bjango.com/mac/istatmenus/)), TaskExplorer ([OS](https://objective-see.org/products/taskexplorer.html)) | **Sí**: System con CPU, memoria, energía, «Lo que más usa» y Cerrar… ([`SystemMonitor.swift:230`](../../Sources/Cala/SystemMonitor.swift#L230), [`SystemAdvice.swift:17`](../../Sources/Cala/SystemAdvice.swift#L17)) |
| **Memoria (presión, swap)** | Task Manager, RAMMap | **Existe**, con otra métrica: la presión, no la «RAM libre» ([Apple](https://support.apple.com/en-euro/guide/activity-monitor/actmntr1004/mac)) | Monitor de Actividad, Stats, iStat | **Sí**: presión, comprimida, swap y avisos ([`SystemMonitor.swift:165`](../../Sources/Cala/SystemMonitor.swift#L165), [`SystemDetails.swift:65`](../../Sources/Cala/SystemDetails.swift#L65)) |
| **Energía y batería** | Modo de energía ([MS](https://support.microsoft.com/en-us/windows/experience/change-the-power-mode-for-your-windows-pc)), `powercfg` ([MS](https://learn.microsoft.com/en-us/windows-hardware/design/device-experiences/powercfg-command-line-options)), modo de eficiencia ([MS](https://devblogs.microsoft.com/performance-diagnostics/reduce-process-interference-with-task-manager-efficiency-mode/)) | **Existe**: Batería, Bajo consumo ([Apple 101613](https://support.apple.com/en-us/101613)), carga optimizada y límite de carga (Apple silicon, 26.4+) ([Apple 102338](https://support.apple.com/en-us/102338)) | Monitor de Actividad (Impacto energético), Stats, iStat, Sensei ([Cindori](https://cindori.com/sensei)) | **Parcial**: impacto estimado ([`SystemRules.swift:849`](../../Sources/Cala/SystemRules.swift#L849)), estado térmico y Bajo consumo con contraseña ([`Flyout.swift:796`](../../Sources/Cala/Flyout.swift#L796)). Sin ciclos ni desgaste |
| **Temperatura** | — (ninguna herramienta de los insumos) | **Existe en parte**: el estado térmico es público y el crítico implica una reducción importante de rendimiento ([Apple](https://developer.apple.com/documentation/foundation/processinfo/thermalstate-swift.enum/critical)). Los sensores van por SMC/IOReport, privados ([Stats](https://raw.githubusercontent.com/exelban/stats/master/Modules/Sensors/readers.swift)) | Stats, iStat, Sensei, MenuBar Stats ([seense](https://www.seense.com/menubarstats/)) | **Sí, el estado** ([`SystemMonitor.swift:108`](../../Sources/Cala/SystemMonitor.swift#L108), [`SystemRules.swift:503`](../../Sources/Cala/SystemRules.swift#L503)). Sin grados |
| **Debloat** | Win11Debloat ([GH](https://github.com/Raphire/Win11Debloat)), WinUtil ([GH](https://github.com/ChrisTitusTech/winutil)), Optimizer Duck ([docs](https://optimizerduck.app/docs/features/bloatware)) | **No aplica como en Windows**: las apps esenciales están protegidas y no se pueden borrar desde Finder; las opcionales se revisan una a una ([Apple 102610](https://support.apple.com/102610), [Apple SSV](https://support.apple.com/guide/security/secd698747c9/web)) | — | No, ni debe |
| **Privacidad y telemetría** | O&O ShutUp10++ ([O&O](https://manuals.oo-software.com/ooshutup10/en/docs/features/overview/)), privacy.sexy ([GH](https://github.com/undergroundwires/privacy.sexy)) | **macOS ya lo resuelve**: Análisis configurable en Privacidad y seguridad ([Apple 27](https://support.apple.com/en-au/guide/mac-help/mh27990/27/mac/27)) | Ajustes, OverSight ([OS](https://objective-see.org/products/oversight.html)), LuLu | Solo los permisos **de Cala** ([`Permissions.swift:12`](../../Sources/Cala/Permissions.swift#L12)) |
| **Limpieza de temporales y cachés** | BleachBit ([GH](https://github.com/bleachbit/bleachbit)), Storage Sense ([MS](https://learn.microsoft.com/en-us/windows/configuration/storage/storage-sense?tabs=settings)) | **macOS lo resuelve en gran parte**: purga cachés cuando hace falta espacio ([Oakley 2026](https://eclecticlight.co/2026/09/02/caches-and-purging-in-macos-tahoe/), [Apple](https://support.apple.com/guide/mac-help/sysp4ee93ca4/mac)) | CleanMyMac, OnyX ([Titanium](https://www.titanium-software.fr/en/onyx.html)), Mole ([GH](https://github.com/tw93/Mole)) | **Sí, dirigido**: «Liberar espacio» ([`Cleanup.swift:949`](../../Sources/Cala/Cleanup.swift#L949)). **El borrado es permanente** (§6.6, pregunta 3) |
| **Desinstalación y restos** | BCU ([web](https://www.bcuninstaller.com/)), Revo ([manual](https://www.revouninstaller.com/online-manual/uninstaller/)) | **Existe**: Papelera o el desinstalador del proveedor; los restos se buscan por heurística ([Apple 102610](https://support.apple.com/102610)) | AppCleaner ([FMS](https://freemacsoft.net/appcleaner/)), Pearcleaner ([GH](https://github.com/alienator88/Pearcleaner)), Mole | Solo «Desinstalar Cala» ([`Lifecycle.swift:209`](../../Sources/Cala/Lifecycle.swift#L209)) |
| **Red por proceso y firewall** | Resource Monitor, Defender Firewall ([MS](https://support.microsoft.com/en-us/windows/security/windows-security/firewall-and-network-protection-in-the-windows-security-app)) | **Existe**: Monitor de Actividad → Red ([Apple](https://support.apple.com/en-euro/guide/activity-monitor/actmntr1006/mac)) y firewall **entrante** ([Apple](https://support.apple.com/en-gb/guide/mac-help/-mh11783/mac)). El firewall saliente requiere una extensión de red ([TN3134](https://developer.apple.com/documentation/technotes/tn3134-network-extension-provider-deployment)) | LuLu ([OS](https://objective-see.org/products/lulu.html)), Little Snitch ([OD](https://www.obdev.at/en/products/littlesnitch/download.html)), Stats (bytes) | Solo puertos en escucha TCP ([`ServersService.swift:223`](../../Sources/Cala/ServersService.swift#L223)) |
| **Tweaks ocultos** | Winaero Tweaker ([TechSpot](https://www.techspot.com/downloads/6911-winaero-tweaker.html)), WinUtil | **Existe**: `defaults` sobre preferencias, no documentado y cambiante entre versiones ([TinkerTool](https://www.bresink.com/osx/0TinkerTool/history.html)) | TinkerTool ([Bresink](https://www.bresink.com/osx/TinkerTool.html)), OnyX | **Sí, acotado**: Dock e iconos de la barra de menús, con respaldo y restauración ([`MenuBarControl.swift:158`](../../Sources/Cala/MenuBarControl.swift#L158)) |
| **Actualizaciones** | Windows Update ([MS](https://support.microsoft.com/en-us/windows/deployment/updates-lifecycle/pause-updates-in-windows)) | **macOS ya lo resuelve** ([Apple 108382](https://support.apple.com/en-us/108382)) | Latest ([web](https://max.codes/latest/)) | **Sí**: Mantenimiento lee una actualización pendiente que requiere reinicio de un plist del sistema (formato frágil) y abre Actualización de software ([`RestartAdvisor.swift:35`](../../Sources/Cala/RestartAdvisor.swift#L35), [`RestartAdvisor.swift:108`](../../Sources/Cala/RestartAdvisor.swift#L108)) |
| **Tareas programadas** | Task Scheduler ([MS](https://learn.microsoft.com/en-us/windows/win32/taskschd/about-the-task-scheduler)) | **Existe**: `StartCalendarInterval`/`StartInterval` en `launchd` ([Apple](https://developer.apple.com/library/archive/documentation/MacOSX/Conceptual/BPSystemStartup/Chapters/ScheduledJobs.html)) y Atajos ([Apple](https://support.apple.com/guide/shortcuts-mac/add-automations-apdfbdbd7123/mac)) | Lingon | No |
| **Persistencia y seguridad** | Autoruns | **Existe**: Gatekeeper, XProtect ([Apple](https://support.apple.com/guide/security/gatekeeper-and-runtime-protection-sec5599b66df/web), [Apple](https://support.apple.com/en-lamr/guide/security/-sec469d47bd8/web)) y avisos de BTM | KnockKnock, BlockBlock, Santa ([GH](https://github.com/northpolesec/santa)) | No |
| **Espacio en disco** | Storage Sense | **Existe**: Almacenamiento («Datos del sistema» es una estimación) ([Apple](https://support.apple.com/guide/mac-help/change-storage-settings-mchl3d437fbc/mac), [Oakley](https://eclecticlight.co/2025/02/11/what-is-system-data-in-storage-settings/)) | DaisyDisk ([web](https://daisydiskapp.com/)), GrandPerspective ([SF](https://grandperspectiv.sourceforge.net/)) | **Sí**: Storage, «Dónde va el espacio» y archivos grandes ([`Disk.swift:182`](../../Sources/Cala/Disk.swift#L182), [`CleanupLargeFiles.swift:6`](../../Sources/Cala/CleanupLargeFiles.swift#L6)) |
| **Mantenimiento** | Optimizer Duck ([docs](https://optimizerduck.app/docs/features/optimize)), puntos de restauración ([MS](https://support.microsoft.com/en-us/windows/experience/backup-recovery/system-protection)) | **macOS ya lo resuelve en gran parte**: retiró `periodic` en 15 y programa sus tareas de fondo con DAS/CTS ([Oakley](https://eclecticlight.co/2024/11/06/sequoia-catches-periodic-and-vms/), [Oakley](https://eclecticlight.co/2023/01/21/how-macos-schedules-background-activities/)). Spotlight se reconstruye solo ante fallos ([Apple 102321](https://support.apple.com/en-us/102321)) | OnyX, Maintenance ([Titanium](https://www.titanium-software.fr/en/maintenance.html)) | **Sí**: fila Mantenimiento ([`RestartRules.swift:49`](../../Sources/Cala/RestartRules.swift#L49)) |
| **Registro de eventos** | Event Viewer | **Existe**: Consola ([Apple](https://support.apple.com/guide/console/log-messages-cnsl1012/1.1/mac/27)) | Consola | No hace falta más que un enlace |
| **Hardware y extensiones** | Device Manager ([MS](https://support.microsoft.com/en-au/windows/hardware/drivers/update-drivers-through-device-manager-in-windows)) | **Distinto**: la información de hardware va en Información del sistema y las extensiones se aprueban en Ajustes ([Apple](https://developer.apple.com/documentation/systemextensions)) | KnockKnock (las lista) | No |

---

## 2. Guía para quien viene de Windows

### 2.1 Tabla de equivalencias

| En Windows | En macOS 27 (UI) | En Terminal (solo lectura) | Notas |
|---|---|---|---|
| **Services.msc** | No hay UI equivalente. Para apps de terceros: General → Ítems de inicio y extensiones → la sección de actividad en segundo plano de las apps; el nombre varía según el idioma ([Apple 27](https://support.apple.com/es-es/guide/mac-help/mtusr003/27/mac/27)) | `launchctl print system`, `launchctl print gui/$(id -u)` (`man 1 launchctl`) | Los servicios de Apple viven en el volumen sellado. No hay garantía de poder reconstruir el estado original si se desactivan ([red team §4a](#apéndice-c-no-verificado-y-huecos)) |
| **msconfig / Task Manager → Inicio** | Ítems de inicio y extensiones → **Abrir al iniciar sesión** ([Apple 27](https://support.apple.com/es-es/guide/mac-help/mtusr003/27/mac/27)). Mantener Mayúsculas al iniciar sesión omite temporalmente los ítems de inicio de esa sesión, sin aislar todos los servicios ([Apple](https://support.apple.com/es-es/guide/mac-help/mh15189/27/mac/27)) | `ls ~/Library/LaunchAgents /Library/LaunchAgents /Library/LaunchDaemons` | «Abrir al iniciar sesión» también admite documentos, carpetas y servidores |
| **Autoruns** | No hay. Lo más cercano: KnockKnock ([OS](https://objective-see.org/products/knockknock.html)) | `sfltool dumpbtm`, diagnóstico documentado ([Apple Deployment](https://support.apple.com/guide/deployment/depdca572563/web)) | Hueco que Cala puede reducir (§6) |
| **Task Manager** | **Monitor de Actividad** ([Apple](https://support.apple.com/guide/activity-monitor/welcome/mac)) | `top -l 2 -o cpu -n 10`, `ps -axo pid,pcpu,rss,comm` | Panel System de Cala para el día a día |
| **Resource Monitor** | Monitor de Actividad → Ventana → Historial de CPU/GPU ([Apple](https://support.apple.com/en-euro/guide/activity-monitor/actmntr43452/mac)) | `vm_stat`, `memory_pressure` **sin opciones**, `iostat`, `nettop` | Según su manual local, `memory_pressure -l` o `-p` aplica presión real (`man 1 memory_pressure`) |
| **Event Viewer** | **Consola** ([Apple](https://support.apple.com/guide/console/log-messages-cnsl1012/1.1/mac/27)) | `log show --last 30m` | No borres el Unified Log ([Oakley](https://eclecticlight.co/2025/01/28/please-dont-delete-your-logs/)) |
| **Task Scheduler** | **Atajos → Automatización** para lo tuyo ([Apple](https://support.apple.com/guide/shortcuts-mac/add-automations-apdfbdbd7123/mac)) | `plutil -p archivo.plist` | Los agentes de terceros con intervalo o calendario son sus «tareas programadas» |
| **Programs & Features** | Finder → Aplicaciones, o Almacenamiento → Aplicaciones. Usa el desinstalador del proveedor si existe ([Apple 102610](https://support.apple.com/102610)) | `pkgutil --pkgs` | No hay un registro central de programas |
| **Windows Update** | **Actualización de software** y App Store ([Apple 108382](https://support.apple.com/en-us/108382)) | `softwareupdate --list` | Cala avisa si hay una actualización pendiente ([`RestartRules.swift:54`](../../Sources/Cala/RestartRules.swift#L54)) |
| **Defender / SmartScreen** | **Gatekeeper** y **XProtect**, automáticos ([Apple](https://support.apple.com/guide/security/gatekeeper-and-runtime-protection-sec5599b66df/web), [Apple](https://support.apple.com/en-lamr/guide/security/-sec469d47bd8/web)) | `spctl --assess --type execute --verbose /ruta/App.app` | Sin escaneo XProtect a demanda documentado ([Apple](https://support.apple.com/en-lamr/guide/security/-sec469d47bd8/web)) |
| **Defender Firewall** | Red → **Firewall**: controla las **entrantes** por app o servicio ([Apple](https://support.apple.com/en-gb/guide/mac-help/-mh11783/mac)) | `socketfilterfw --getglobalstate` | Para las salientes, LuLu o Little Snitch |
| **Registro (`regedit`)** | No hay registro. Cada app guarda sus preferencias en plists que se leen con `defaults` ([Apple](https://developer.apple.com/documentation/foundation/userdefaults)) | `defaults read <dominio>` | Borrar un plist con la app abierta no sirve: `cfprefsd` lo reescribe ([Oakley](https://eclecticlight.co/2023/07/28/how-preferences-do-and-dont-work/)) |
| **Pagefile** | **Swap**, automático y cifrado | `sysctl vm.swapusage` | No se desactiva (§4, idea 20) |
| **Punto de restauración** | **Time Machine**: con copias automáticas suele conservar instantáneas locales horarias unas 24 h si hay espacio ([Apple 102154](https://support.apple.com/en-us/102154)) | `tmutil listlocalsnapshots /` | Una lista vacía no excluye otras instantáneas APFS |
| **Device Manager** | Información del sistema (hardware); Ítems de inicio y extensiones → Extensiones | `systemextensionsctl list` | |

### 2.2 Las piezas que no tienen nombre en Windows

- **`launchd`** hace a la vez de Services.msc, Startup y Task Scheduler. Lee *plists* que dicen qué lanzar y cuándo: `RunAtLoad` lo lanza **al cargarse el trabajo** (habitualmente al iniciar sesión o arrancar); `KeepAlive` lo mantiene vivo siempre o **bajo condiciones**; `StartInterval` pide un intervalo y puede saltarse ejecuciones si el Mac duerme; `StartCalendarInterval` fija horas y agrupa en una sola ejecución las que se perdieron durante el reposo ([Apple](https://developer.apple.com/library/archive/documentation/MacOSX/Conceptual/BPSystemStartup/Chapters/CreatingLaunchdJobs.html), [launchd.plist(5)](https://github.com/apple-oss-distributions/launchd/blob/main/man/launchd.plist.5)).
- **LaunchDaemon ≈ servicio de Windows.** Funciona en el dominio `system`, puede arrancar antes de iniciar sesión, sin interfaz. Está en `/Library/LaunchDaemons` si es de terceros ([Apple](https://developer.apple.com/library/archive/documentation/MacOSX/Conceptual/BPSystemStartup/Chapters/DesigningDaemons.html)).
- **LaunchAgent ≈ programa de inicio sin ventana.** Funciona con tu identidad mientras tienes sesión (`gui/<uid>`). Está en `~/Library/LaunchAgents` (tu cuenta) o `/Library/LaunchAgents` (todas las cuentas) ([Apple](https://developer.apple.com/library/archive/documentation/MacOSX/Conceptual/BPSystemStartup/Chapters/CreatingLaunchdJobs.html)).
- **Auxiliares modernos.** Desde macOS 13, las apps los empaquetan dentro de su bundle (`Contents/Library/LaunchAgents`, `LaunchDaemons`, `LoginItems`), usan `BundleProgram` relativo al paquete y los registran con `SMAppService`. Que estén en el bundle no significa que estén registrados ni aprobados ([Apple](https://developer.apple.com/documentation/servicemanagement/updating-helper-executables-from-earlier-versions-of-macos)).
- **«Abrir al iniciar sesión»** reúne apps, documentos, carpetas o servidores que se abren al entrar, como la carpeta Inicio de Windows ([Apple 27](https://support.apple.com/es-es/guide/mac-help/mtusr003/27/mac/27)).
- **Actividad en segundo plano** es el interruptor por app o desarrollador. Apagarlo equivale a «Deshabilitar» en Task Manager. Un interruptor puede abarcar varios componentes; algunas entradas se reactivan solas o las gestiona un perfil de la organización ([Apple Deployment](https://support.apple.com/guide/deployment/depdca572563/web), [Oakley](https://eclecticlight.co/2025/12/03/manage-login-and-background-items/)).
- **BTM** registra y atribuye todo lo anterior a su app y desarrollador, y avisa con «Ítem en segundo plano añadido». Desde 26 también puede preguntar si una tarea sigue al salir de su app ([Apple Deployment](https://support.apple.com/guide/deployment/depdca572563/web)). Su base no tiene formato público.
- **Cinco datos distintos:** quién firmó el ejecutable, quién instaló el plist, si está autorizado en Ajustes, si está cargado en `launchd` y si se está ejecutando. Un plist en disco prueba una **configuración**, no un arranque ([Apple](https://developer.apple.com/documentation/servicemanagement/updating-helper-executables-from-earlier-versions-of-macos)).
- **SIP y el volumen sellado** protegen el sistema incluso frente a root ([Apple SIP](https://support.apple.com/guide/security-pdf/system-integrity-protection-secb7ea06b49/1/web/1), [Apple SSV](https://support.apple.com/guide/security/secd698747c9/web)). El sistema también ocupa espacio del disco: los volúmenes APFS comparten el contenedor ([Apple](https://support.apple.com/guide/disk-utility/add-delete-or-erase-apfs-volumes-dskua9e6a110/mac)).

### 2.3 Dónde se ve cada cosa hoy

| Qué | Dónde mirar | Cómo leerlo |
|---|---|---|
| **RAM** | Monitor de Actividad → Memoria: **Presión**, **Comprimida**, **Intercambio usado** ([Apple](https://support.apple.com/en-euro/guide/activity-monitor/actmntr1004/mac)) · Cala → System → Memoria → Detalles ([`SystemDetails.swift:65`](../../Sources/Cala/SystemDetails.swift#L65)) | **Primero la presión**: verde, la RAM alcanza; amarillo, podría faltar; rojo, falta ([Apple](https://support.apple.com/en-ca/guide/activity-monitor/actmntr34865/mac)). La «memoria libre» baja no indica escasez ([Quinn, DTS](https://developer.apple.com/forums/thread/118867)). El porcentaje de `memory_pressure` no es ese color |
| **CPU** | Monitor de Actividad → CPU ([Apple](https://support.apple.com/en-euro/guide/activity-monitor/actmntr43452/mac)) · Cala → System → Procesador | El 100 % equivale al tiempo activo de un núcleo y puede superarse con varios. El rendimiento efectivo depende de la frecuencia y el tipo de núcleo; en una prueba concreta, Oakley estimó un 27 % de la capacidad real ([Oakley](https://eclecticlight.co/2024/11/08/why-cpu-in-activity-monitor-isnt-what-you-think/)) |
| **Energía** | Monitor de Actividad → Energía ([Apple](https://support.apple.com/en-euro/guide/activity-monitor/actmntr43697/mac)) · Batería · Cala → System → Energía | Impacto energético relativo, sin unidades. El de Cala es una puntuación propia: CPU más despertares ([`SystemRules.swift:849`](../../Sources/Cala/SystemRules.swift#L849)) |
| **Disco (espacio)** | Almacenamiento · Utilidad de Discos (espacio libre del **contenedor**) ([Oakley](https://eclecticlight.co/2025/02/11/what-is-system-data-in-storage-settings/)) · Cala → Storage | Las instantáneas locales cuentan como disponibles ([Apple 102154](https://support.apple.com/en-us/102154)). A veces no se recuperan a tiempo ([Oakley](https://eclecticlight.co/2026/08/24/arent-snapshots-purgeable/)) |
| **Disco (actividad)** | Monitor de Actividad → Disco ([Apple](https://support.apple.com/en-euro/guide/activity-monitor/actmntr1005/mac)) | Bytes leídos y escritos por proceso |
| **Red** | Monitor de Actividad → Red ([Apple](https://support.apple.com/en-euro/guide/activity-monitor/actmntr1006/mac)) · Cala → Servidores locales | Un total acumulado no dice quién usa la red **ahora** |
| **Qué arranca solo** | Ítems de inicio y extensiones ([Apple 27](https://support.apple.com/es-es/guide/mac-help/mtusr003/27/mac/27)) | Agrupa por desarrollador; algunas entradas muestran información de ubicación con el botón (i). No muestra el consumo |

### 2.4 Ejemplos reales de esta Mac (solo lectura, 19-12-2026)

Detalle y origen de cada dato: [apéndice B](#apéndice-b-lecturas-de-esta-mac). Los agentes personales del owner no se nombran.

- **`launchctl list`:** 553 filas de trabajos cargados más la cabecera. Unas 15 filas no contienen `com.apple`. **No se verificó el firmante de cada trabajo**, y el prefijo no basta: una de esas filas es `com.openssh.ssh-agent`, que viene con macOS. Esta lista muestra trabajos **cargados**, no lo que arrancó ni lo que consume.
- **Plists en las 3 carpetas de terceros: 21 archivos**, pero solo **16 definen un trabajo**:
  - **Google: 7 archivos.** 2 son definiciones de GoogleUpdater con un intervalo de 3600 s y sin `RunAtLoad`. Los otros **5** (`keystone.agent` y `keystone.xpcservice` en ambas carpetas de agentes, y `keystone.daemon`) son **diccionarios vacíos** de 181 bytes, sin `Label` ni programa. El código del actualizador de Chromium los crea para impedir que se reinstale el actualizador antiguo ([Chromium, keystone.mm](https://chromium.googlesource.com/chromium/src/%2B/4a8573cb240df29b0e4d9820303538fb28e31d84/chrome/updater/mac/setup/keystone.mm#142)). Son **marcadores**, no arranques.
  - **Logitech: 5**, dos de ellos con `KeepAlive` condicional (se reinician si se cierran con error).
  - **Docker: 2** daemons.
  - **Brother: 2** agentes.
  - **ChatGPT Atlas: 1** actualizador.
  - **Cala: 1**, el helper opcional `local.cala.login-focus` ([`LoginFocusHelper.swift:23`](../../Sources/Cala/LoginFocusHelper.swift#L23)).
  - **3 agentes creados por el owner.** Uno usa `/bin/bash` como programa: el ejecutable está firmado por Apple, pero el script no.
  - Lección para el diseño: **contar archivos engaña**. Hay que distinguir archivos, definiciones válidas y procesos.
- **Memoria:** 16 GB de RAM. En la lectura prioritaria, swap de **4644 MB usados de 6144 MB**, cifrado. Otras horas dieron cifras distintas (el swap crece y encoge). `memory_pressure` informó un 31 % de memoria libre, que no equivale al color de presión. En una ventana de carga atípica (2,35 días con muchos agentes en paralelo) se estimó que el swap supuso ≈30 % de las escrituras al SSD: ≈205,8 GB de 676 GB ([Oakley, método](https://eclecticlight.co/2022/12/02/tracking-swap-space-is-it-wearing-out-your-ssd/)). La carga observada procedía de apps y desarrollo, no de agentes de inicio.
- **Spotlight:** `mdutil -s /` → «Indexing enabled.».
- **Energía:** `hibernatemode 3`. Bajo consumo se vio activado en una lectura y desactivado en otra: es un ajuste que cambia.
- **Instantáneas locales de Time Machine:** ninguna en esa consulta, lo que no excluye otras instantáneas APFS.
- **`periodic`:** no existe, como corresponde a macOS 15 y posteriores ([Oakley](https://eclecticlight.co/2024/11/06/sequoia-catches-periodic-and-vms/)).
- **Cala:** firmada **ad hoc** (`adhoc,runtime`, sin Team ID), sin App Sandbox, con los entitlements de Apple Events, calendarios y ubicación ([`packaging/Cala.entitlements`](../../packaging/Cala.entitlements)).

---

## 3. Factibilidad técnica en Cala

### 3.1 Punto de partida

**Lo que Cala ya tiene y puede reutilizar:**
- **Sin App Sandbox.** Las 3 carpetas de terceros son legibles sin permisos adicionales. Las carpetas protegidas por TCC siguen pidiendo permiso ([`Permissions.swift:12`](../../Sources/Cala/Permissions.swift#L12)).
- **Firmas.** Ya usa la validación de firma de Security en su helper de Llavero ([docs/architecture.md, Code signing](../architecture.md)). Para terceros sirven `SecStaticCodeCreateWithPath` + `SecStaticCodeCheckValidity` para **validar** y `SecCodeCopySigningInformation` para **leer** datos ([Apple](https://developer.apple.com/documentation/security/secstaticcodecreatewithpath(_:_:_:)), [validar](https://developer.apple.com/documentation/security/secstaticcodecheckvalidity%28_%3A_%3A_%3A%29), [leer](https://developer.apple.com/documentation/security/seccodecopysigninginformation%28_%3A_%3A_%3A%29)). Leer datos de firma sin validarla no prueba nada ([TN3127](https://developer.apple.com/documentation/technotes/tn3127-inside-code-signing-requirements)).
- **Mostrar en Finder sin Automatización.** Ya usa `NSWorkspace.activateFileViewerSelecting` ([`BarModule.swift:884`](../../Sources/Cala/BarModule.swift#L884), [Apple](https://developer.apple.com/documentation/appkit/nsworkspace/activatefileviewerselecting%28_%3A%29)).
- **Administrador puntual sin helper:** `osascript … with administrator privileges` para Bajo consumo ([`Flyout.swift:796`](../../Sources/Cala/Flyout.swift#L796)).
- **Daemon opcional por la vía heredada:** plist en `/Library/LaunchDaemons` y diálogo de administrador, no `SMAppService.daemon` ([`LoginFocusHelper.swift:23`](../../Sources/Cala/LoginFocusHelper.swift#L23)).

**Medir procesos usa una interfaz privada.** El encabezado `libproc.h` del SDK dice literalmente que contiene *«private interfaces to obtain process information. These interfaces are subject to change in future releases»* (SDK local `usr/include/libproc.h` L42–43; [código en XNU](https://github.com/apple-oss-distributions/xnu/blob/main/libsyscall/wrappers/libproc/libproc.h)). Eso incluye `proc_pidpath`, `proc_pid_rusage` y `proc_pidfdinfo`. Cala ya depende de ellas en System y en Servidores ([`SystemMonitor.swift:437`](../../Sources/Cala/SystemMonitor.swift#L437), [`ServersService.swift:223`](../../Sources/Cala/ServersService.swift#L223)), así que el riesgo de mantenimiento ya existe; una función nueva lo amplía.

**Alternativas públicas, con menos datos:**
- `NSRunningApplication` para apps con interfaz (PID y bundle, sin consumo) ([Apple](https://developer.apple.com/documentation/appkit/nsrunningapplication)).
- `sysctl(KERN_PROC_ALL)` para PID, usuario y nombre corto, que Cala ya usa ([`SystemMonitor.swift:230`](../../Sources/Cala/SystemMonitor.swift#L230)).
- `/bin/ps` (CLI documentada, `man 1 ps`) para RSS y %CPU, sin huella física ni despertares; Cala ya lo usa para «Sistema y otros».

**Recomendación:** inventario y firma con Foundation y Security, que son públicas. El consumo (fase 1b) **opcional** y degradable a «Sin medir» si libproc falla.

**El muestreo por proceso depende del panel.** La sesión de muestreo se abre al abrir el panel System y se cierra al desaparecer la vista ([`SystemMonitor.swift:426`](../../Sources/Cala/SystemMonitor.swift#L426), [`SystemMonitor.swift:799`](../../Sources/Cala/SystemMonitor.swift#L799)). La ventana nueva necesita **su propia sesión** mientras esté abierta. CPU y energía requieren dos lecturas válidas del mismo PID e inicio; la RAM, una ([`SystemRules.swift:849`](../../Sources/Cala/SystemRules.swift#L849)). System agrupa por app y suma procesos, así que el consumo de un auxiliar aislado no tiene por qué coincidir con la fila de su app.

**Qué impiden la firma ad hoc y no ser miembro del programa de desarrolladores:**

| Capacidad | Qué requiere | ¿Con Cala tal como está? | Fuente |
|---|---|---|---|
| **Endpoint Security** (vigilar ejecuciones o altas en BTM en tiempo real) | Entitlement restringido que el desarrollador solicita a Apple, más perfil de aprovisionamiento, root y FDA | **No**: la firma ad hoc no admite un perfil que autorice entitlements restringidos | [Apple, entitlement ES](https://developer.apple.com/documentation/BundleResources/Entitlements/com.apple.developer.endpoint-security.client) · [daemon con entitlement restringido](https://developer.apple.com/documentation/xcode/signing-a-daemon-with-a-restricted-entitlement.md) · [es_new_client](https://developer.apple.com/documentation/endpointsecurity/es_new_client_result_t) · [DTS 776087](https://developer.apple.com/forums/thread/776087) |
| **Network Extension** (filtro de contenido como el de LuLu) | Activar la capacidad y generar el perfil (no hace falta una concesión manual caso por caso), instalar una extensión de sistema y la aprobación del usuario. Para distribuirla directamente: Developer ID y notarización | **No** con la firma actual | [Apple NE](https://developer.apple.com/documentation/BundleResources/Entitlements/com.apple.developer.networking.networkextension) · [TN3134](https://developer.apple.com/documentation/technotes/tn3134-network-extension-provider-deployment) · [entitlements de LuLu](https://raw.githubusercontent.com/objective-see/LuLu/master/LuLu/App/App.entitlements) · [notarización de extensiones](https://developer.apple.com/videos/play/wwdc2019/702/) |
| **`SMAppService.daemon`** | Daemon empaquetado con aprobación de un administrador. DTS aconseja que app y helper usen la misma identidad emitida por Apple y advierte de problemas con ad hoc, sin afirmar que todo daemon exija Developer ID | **[no verificado]**: no se ha probado con Cala. La vía heredada ya funciona en Cala | [Apple, register()](https://developer.apple.com/documentation/servicemanagement/smappservice/register%28%29) · [DTS 799910](https://developer.apple.com/forums/thread/799910) · [`LoginFocusHelper.swift:23`](../../Sources/Cala/LoginFocusHelper.swift#L23) |
| **Notarización** | Certificado Developer ID y sello de tiempo | **No** con ad hoc. El build está preparado con `CALA_SIGN_IDENTITY` y `scripts/notarize.sh`. Para el owner, que instala con `install.sh`, no cambia nada | [Apple](https://developer.apple.com/documentation/security/notarizing-macos-software-before-distribution) · [docs/architecture.md, Code signing](../architecture.md) |
| **Inventario BTM** (`sfltool dumpbtm`) | Diagnóstico documentado, sin formato estable prometido | En el sandbox del trabajador falló al pedir autorización administrativa. Requisitos en una sesión normal y efecto de FDA: **[no verificado]**. **Se descarta como dependencia** porque su salida, y la base privada que lee KnockKnock, pueden cambiar entre versiones | [Apple Deployment](https://support.apple.com/guide/deployment/depdca572563/web) · [KnockKnock BTM.m](https://raw.githubusercontent.com/objective-see/KnockKnock/master/Plugins/BTM.m) |

Coste de referencia del programa de desarrolladores: USD 99 al año o el equivalente local, según Apple ([Apple](https://developer.apple.com/programs/whats-included/)).

**Conclusión.** El MVP vive en lo que Cala ya puede hacer: leer archivos y firmas, y llevar a Ajustes. Medir procesos es opcional y depende de una interfaz privada ya usada. La vigilancia en tiempo real y el filtrado de red quedan para herramientas firmadas que ya existen (§6.4).

### 3.2 Tabla por capacidad candidata

| Capacidad | API / mecanismo | Sin root | SIP / sandbox / TCC | Helper | Pública o frágil (macOS 28) | Fuente |
|---|---|---|---|---|---|---|
| Listar plists de terceros | `FileManager` + `PropertyListSerialization` en las 3 carpetas | **Sí** | Escribir en `/System` lo impide SIP. Un plist es una configuración, no un arranque | No | **Pública** | [Apple](https://developer.apple.com/documentation/foundation/propertylistserialization) · `man 5 launchd.plist` |
| Clasificar definición, marcador vacío o ilegible | Validar `Label` y `Program`/`ProgramArguments`/`BundleProgram` | **Sí** | — | No | **Pública** | [launchd.plist(5)](https://github.com/apple-oss-distributions/launchd/blob/main/man/launchd.plist.5) · [Chromium](https://chromium.googlesource.com/chromium/src/%2B/4a8573cb240df29b0e4d9820303538fb28e31d84/chrome/updater/mac/setup/keystone.mm#142) |
| Resolver el ejecutable | `Program`; si no, `ProgramArguments[0]`; `BundleProgram` relativo a su paquete | **Sí** | — | No | **Pública** (claves documentadas) | [launchd.plist(5)](https://github.com/apple-oss-distributions/launchd/blob/main/man/launchd.plist.5) · [Apple](https://developer.apple.com/documentation/servicemanagement/updating-helper-executables-from-earlier-versions-of-macos) |
| Auxiliares empaquetados (fase 2) | Recorrer `/Applications/*.app/Contents/Library/{LaunchAgents,LaunchDaemons,LoginItems}` | **Sí** | Las apps de otras cuentas quedan fuera. Estar empaquetado ≠ estar registrado | No | **Pública** | [Apple](https://developer.apple.com/documentation/servicemanagement/updating-helper-executables-from-earlier-versions-of-macos) · [statusForLegacyPlist](https://developer.apple.com/documentation/servicemanagement/smappservice/statusforlegacyplist%28at%3A%29) |
| Validar la firma del ejecutable | `SecStaticCodeCheckValidity` + `SecCodeCopySigningInformation` | **Sí** | — | No | **Pública** | [Apple](https://developer.apple.com/documentation/security/secstaticcodecheckvalidity%28_%3A_%3A_%3A%29) · [TN3127](https://developer.apple.com/documentation/technotes/tn3127-inside-code-signing-requirements) |
| Estado del destino | `stat`/`lstat` y su errno: `ENOENT` frente a `EACCES`/`EPERM`; volumen montado o no | **Sí** | Las rutas protegidas por TCC **no se siguen** | No | **Pública** | [Apple, fileExists (no distingue la causa)](https://developer.apple.com/documentation/foundation/filemanager/fileexists%28atpath%3A%29) |
| Proceso observado ahora (fase 1b) | Cruzar el ejecutable resuelto con `proc_pidpath` y `proc_pid_rusage` | **Sí** en la cuenta; parcial en otras | PIDs protegidos sin datos; `proc_pidpath` puede devolver vacío | No | **Privada en el SDK** (libproc). Alternativa pública: `ps` (RSS, %CPU) | SDK `libproc.h` L42–43 · [`SystemMonitor.swift:437`](../../Sources/Cala/SystemMonitor.swift#L437) |
| ¿Cargado o desactivado? | `launchctl print`, `print-disabled` | **Sí** (lectura) | Visibilidad según el dominio | No | **CLI con salida no estable** según su manual | `man 1 launchctl` |
| Mostrar en Finder | `NSWorkspace.activateFileViewerSelecting` | **Sí** | Sin Automatización | No | **Pública** | [Apple](https://developer.apple.com/documentation/appkit/nsworkspace/activatefileviewerselecting%28_%3A%29) |
| Abrir Ajustes en Ítems de inicio | `SMAppService.openSystemSettingsLoginItems()` | **Sí** | — | No | **Pública** (ya en uso) | [`Lifecycle.swift:101`](../../Sources/Cala/Lifecycle.swift#L101) |
| Vigilar las carpetas mientras Cala funciona (fase 2) | FSEvents sobre las 3 carpetas | **Sí** | No equivale al evento de alta en BTM ni permite bloquear | No | **Pública** | [Apple FSEvents](https://developer.apple.com/documentation/coreservices/file_system_events) |
| Pausar un agente propio de la cuenta (D1) | `launchctl bootout` + `disable`; revertir con `enable` + `bootstrap` | **Sí** en `gui/<uid>` para agentes de la cuenta | **No** equivale al interruptor de BTM; algunas apps lo reinstalan. Son dos operaciones independientes: un fallo entre ambas deja un estado parcial | No | CLI documentada; interacción con BTM **[no verificado]** | `man 1 launchctl` |
| Daemon de terceros en `/Library` | Lo mismo en `system` | **No** | Daemons de VPN, licencias o drivers | Administrador | CLI; riesgo funcional alto | `man 1 launchctl` |
| Servicios de Apple | `launchctl disable` en `system` | No | SIP y SSV | — | **Descartado**: no hay garantía de reconstruir el estado original | [red team §4a](#apéndice-c-no-verificado-y-huecos) |
| Presión y swap | `host_statistics64`, `sysctl` (`vm.swapusage`, `kern.memorystatus_vm_pressure_level`) | **Sí** | — | No | Ya en uso ([`SystemMonitor.swift:185`](../../Sources/Cala/SystemMonitor.swift#L185)). `DispatchSourceMemoryPressure` sería una alternativa de eventos pública, **no usada hoy** | [Apple](https://developer.apple.com/documentation/dispatch/dispatchsourcememorypressure) |
| Bytes de swap y escrituras | `vm_stat` y «Bytes (Write)» de `IOBlockStorageDriver` | **Sí** | — | No | Claves de IORegistry no documentadas, **frágiles** | [Oakley](https://eclecticlight.co/2022/12/02/tracking-swap-space-is-it-wearing-out-your-ssd/) |
| Salud de batería | IOKit `AppleSmartBattery` (ciclos, capacidad) | **Sí** | — | No | Claves no documentadas, **frágiles** | [Stats Battery](https://raw.githubusercontent.com/exelban/stats/master/Modules/Battery/readers.swift) |
| Qué impide el reposo | `IOPMCopyAssertionsByProcess`, agrupado por PID | **Sí** | Distinguir «mantiene la pantalla» de «impide el reposo por inactividad» | No | **Pública** en el SDK de IOKit (`IOPMLib.h` L694–711) | [IOPMLib.h](https://raw.githubusercontent.com/apple-oss-distributions/IOKitUser/main/pwr_mgt.subproj/IOPMLib.h) · [uso en pmset](https://github.com/apple-oss-distributions/PowerManagement/blob/main/pmset/pmset.m) |
| Bytes de red por proceso | `nettop` (Stats lo invoca por proceso con una lectura). Cala probaría dos muestras para calcular tasas | Previsto sin root; **sin probar desde Cala** | — | No | CLI; la API subyacente es privada | [Stats Net](https://raw.githubusercontent.com/exelban/stats/master/Modules/Net/readers.swift) · `man 1 nettop` |
| Instantáneas locales | `tmutil listlocalsnapshots /` | **Sí** | Borrarlas requiere otros permisos y elimina puntos de restauración | No | CLI documentada | [Apple 102154](https://support.apple.com/en-us/102154) |
| Logs de terceros en `~/Library/Logs` | `FileManager` | **Sí** | — | No | Pública | [Oakley](https://eclecticlight.co/2025/01/28/please-dont-delete-your-logs/) |
| Restos de apps | Búsqueda por bundle ID en `~/Library/*` | Parcial | Gestión de apps permite actualizar o eliminar **apps**. Los **datos** de otras apps en contenedores están protegidos desde 14 y los contenedores de grupo desde 15. Desde 27.3 algunas solicitudes permiten elegir carpetas o apps concretas | No | Heurística; falsos positivos conocidos | [Apple, Gestión de apps](https://support.apple.com/en-lk/guide/mac-help/mchl211c911f/mac) · [Apple, 14](https://developer.apple.com/documentation/security/accessing-files-from-the-macos-app-sandbox) · [Apple, 15](https://developer.apple.com/documentation/xcode/protecting-local-app-data-using-containers) · [Apple, 27.3](https://support.apple.com/en-us/149699) · [Pearcleaner #203](https://github.com/alienator88/Pearcleaner/issues/203) |
| Firewall entrante (estado) | `socketfilterfw --getglobalstate` | **Sí** | Cambiarlo requiere administrador | No | CLI textual | [Apple](https://support.apple.com/en-gb/guide/mac-help/-mh11783/mac) |

Esta Mac sigue en 27.2.1. Apple ya publicó 27.3 ([Apple](https://developer.apple.com/news/releases/release-20261214e)). La ausencia de diálogos de permiso debe probarse en ambas versiones.

---

## 4. Red team: qué es útil y qué es placebo

Resumen del informe de red team (insumo `out-redteam`), con los matices de la verificación. **Medible** = hay una métrica antes y después.

| # | Idea | Veredicto | Por qué y métrica real | Fuente |
|---|---|---|---|---|
| 1 | Liberar RAM (`purge`) | **Placebo / Dañino leve** | Vacía la caché de disco y luego todo va más lento hasta recalentarla. Métrica: presión | [Oakley](https://eclecticlight.co/2015/05/22/qa-pointless-purges/) · [Quinn](https://developer.apple.com/forums/thread/118867) |
| 2 | Borrar cachés en masa | **Placebo o Dañino** | macOS purga solo; útil solo con una caché concreta y anómala | [Oakley 2026](https://eclecticlight.co/2026/09/02/caches-and-purging-in-macos-tahoe/) · [Tsai](https://mjtsai.com/blog/2025/07/07/fixing-mediaanalysisd-storage-and-cpu-use/) |
| 3 | Borrar el Unified Log | **Dañino** | Es el diagnóstico. Los logs viejos de terceros sí son útiles en casos | [Oakley](https://eclecticlight.co/2025/01/28/please-dont-delete-your-logs/) |
| 4 | «Scripts de mantenimiento» | **Placebo** | `periodic` y sus rutinas clásicas se retiraron en 15; macOS conserva otros mecanismos | [Oakley](https://eclecticlight.co/2024/11/06/sequoia-catches-periodic-and-vms/) |
| 5 | Reconstruir cachés dyld o kext | **Placebo** (con kexts, dañino) | Volumen sellado | [Oakley](https://eclecticlight.co/2024/12/03/managing-kernel-extensions/) |
| 6 | Desactivar servicios de Apple, SIP o Spotlight | **Dañino** | Pierde protección o funcionalidad sin mejora general demostrada. SIP y las exclusiones de Spotlight se revierten por vías documentadas, pero el estado de los servicios de Apple quizá no se pueda reconstruir | [Apple SIP](https://developer.apple.com/documentation/security/disabling-and-enabling-system-integrity-protection) · [Apple 102321](https://support.apple.com/en-us/102321) · [red team §4a](#apéndice-c-no-verificado-y-huecos) |
| 7 | Matar `photoanalysisd` / `mediaanalysisd` | **Placebo** | `launchd` los relanza; vale la pena diagnosticar un bucle de días | [Tsai](https://mjtsai.com/blog/2025/07/07/fixing-mediaanalysisd-storage-and-cpu-use/) |
| 8 | Reindexar Spotlight | **Útil en casos** | Solo ante fallos persistentes de búsqueda | [Apple 102321](https://support.apple.com/en-us/102321) |
| 9 | Reparar permisos, reset SMC/NVRAM | **Placebo** | En Apple silicon el SMC se restablece solo y el procedimiento de NVRAM para Intel no aplica | [Apple 102605](https://support.apple.com/en-us/102605) · [Apple 102539](https://support.apple.com/en-gb/102539) |
| 10 | **Quitar ítems de inicio y agentes de terceros** | **Útil en casos concretos** | Cuando el ítem tiene huella o CPU sostenida relevante, despierta la CPU o hace E/S, o se relanza siendo huérfano. Medir antes; no prometer ahorro | [Oakley 2025](https://eclecticlight.co/2025/12/03/manage-login-and-background-items/) · [Oakley 2023](https://eclecticlight.co/2023/07/04/how-to-diagnose-and-control-login-and-background-items/) |
| 11 | Cerrar apps pesadas o con fugas | **Útil en casos** | Bajo presión o con alto consumo de energía; como ritual, placebo | [Apple](https://support.apple.com/guide/mac-help/if-your-mac-runs-slowly-mchlp1731/mac) · [Oakley 2026](https://eclecticlight.co/2026/06/19/what-can-you-do-when-an-app-uses-too-much-memory/) |
| 12 | Desactivar animaciones y transparencias | **Útil en casos** (efecto **[no verificado]**) | Son ajustes de accesibilidad | [Apple](https://support.apple.com/en-mo/guide/mac-help/unac089/mac) |
| 13 | Borrar instantáneas locales | **Útil en casos** | Solo si el purgado falla y falta espacio; pierdes puntos de restauración | [Oakley](https://eclecticlight.co/2026/08/24/arent-snapshots-purgeable/) |
| 14 | Apagar Análisis o Siri «para ir más rápido» | **Placebo** para el rendimiento, legítimo por privacidad | Sin medición de mejora | [Apple 27](https://support.apple.com/en-au/guide/mac-help/mh27990/27/mac/27) |
| 15 | Desinstalación «completa» | **Útil en casos** | Restos grandes o agentes que se relanzan; riesgo con carpetas compartidas | [Apple 102610](https://support.apple.com/102610) |
| 16 | Limpiadores y antivirus de terceros | **Innecesario aquí** para un uso doméstico; con riesgo | Antecedentes: fallos de escalada de privilegio en el helper de CleanMyMac X en 2018 y 2019 ([Talos](https://blog.talosintelligence.com/vulnerability-spotlight-cleanmymac-x/), [NVD CVE-2019-5011](https://nvd.nist.gov/vuln/detail/cve-2019-5011)), MacKeeper clasificado como PUP en 2016 ([Malwarebytes](https://www.malwarebytes.com/blog/news/2016/08/pup-friday-mackeeper)). Son antecedentes: no prueban nada sobre las versiones actuales. XProtect cubre la base | [Apple XProtect](https://support.apple.com/en-lamr/guide/security/-sec469d47bd8/web) |
| 17 | Carga optimizada, límite de carga, Bajo consumo | **Útil medible** | Límite de carga en Apple silicon con 26.4+. En una prueba mixta con M4 Pro, Bajo consumo usó cerca de un cuarto de la potencia con la mitad del rendimiento frente a Alta potencia | [Apple 102338](https://support.apple.com/en-us/102338) · [Oakley](https://eclecticlight.co/2025/01/22/m4-pro-full-on-when-cpu-and-gpu-draw-over-50-w-and-how-low-power-mode-changes-that/) |
| 18 | Swap y desgaste del SSD | **Real a veces** | Se compara con contadores lógicos; no hay un umbral de diagnóstico validado | [Oakley](https://eclecticlight.co/2022/12/02/tracking-swap-space-is-it-wearing-out-your-ssd/) |
| 19 | Desfragmentar o forzar TRIM | **Placebo / Dañino** | En el SSD interno, TRIM opera sin ajuste manual | [Oakley](https://eclecticlight.co/2025/11/13/does-that-ssd-trim-and-why-is-it-important/) |
| 20 | Desactivar el swap | **Dañino** | Sin swap, quedarse sin memoria significa cierres. Que sea posible en 27: **[no verificado]** (la guía citada es de 14) | [guía de terceros](https://github.com/davidldennison/disable-swap-memory-macos14) |
| 21 | «Limpiar el registro» (borrar plists) | **Placebo o Dañino** | `cfprefsd` reescribe la copia | [Oakley](https://eclecticlight.co/2022/11/25/changing-preferences-isnt-so-simple/) |
| 22 | Debloat de apps de Apple | **No aplica / Dañino** | Las esenciales están protegidas | [Apple 102610](https://support.apple.com/102610) · [Apple SSV](https://support.apple.com/guide/security/secd698747c9/web) |
| 23 | Desactivar Gatekeeper o SIP para abrir apps antes | **Dañino** (pierde protección) **sin mejora general demostrada** | El seguimiento de Oakley midió resultados distintos según la condición, en una máquina virtual | [Oakley](https://eclecticlight.co/2025/04/22/why-some-apps-launch-very-slowly/) · [seguimiento](https://eclecticlight.co/2025/04/27/last-week-on-my-mac-gone-to-launch/) |
| 24 | Borrar `sleepimage` / `hibernatemode 0` | **Placebo / Dañino leve** | Efecto en Apple silicon **[no verificado]** | [TechRadar](https://www.techradar.com/how-to/computing/apple/how-to-remove-the-disk-hogging-sleepimage-file-from-your-mac-1305738) |
| 25 | Reiniciar periódicamente | **Útil en casos** | Ante fugas que no vuelven al cerrar apps | [Oakley 2026](https://eclecticlight.co/2026/06/19/what-can-you-do-when-an-app-uses-too-much-memory/) |
| 26 | Decidir por «% CPU» o «RAM usada» | **Engañoso** | Usar presión, energía y uso sostenido | [Oakley](https://eclecticlight.co/2024/11/08/why-cpu-in-activity-monitor-isnt-what-you-think/) |
| 27 | «Optimizar todo» o planes de energía generales | **Evitar** como patrón | En Optimizer Duck hay reportes de lectura constante del 100 % de CPU en Task Manager tras aplicar un plan, con una posible causa identificada (una configuración de reposo del procesador) y la carga efectiva por contrastar, y otro de pérdida de métricas de red al tocar diagnósticos | [#124](https://github.com/itsfatduck/optimizerDuck/issues/124) · [#29](https://github.com/itsfatduck/optimizerDuck/issues/29) · [PR 126](https://github.com/itsfatduck/optimizerDuck/pull/126) · [#23](https://github.com/itsfatduck/optimizerDuck/issues/23) |

**Medible frente a sensación de control.**
- **Mueve una métrica:** quitar un ítem concreto **con coste observado**, cerrar una app con fuga bajo presión, reducir la carga que genera swap o añadir RAM, liberar espacio dirigido, gestionar la batería, reindexar un índice dañado, borrar logs viejos de terceros.
- **Solo sensación de control:** liberar RAM, vaciar todas las cachés, scripts de mantenimiento, reparar permisos, reset de SMC/NVRAM, reconstruir cachés del sistema, matar daemons, desfragmentar.
- **Regla para Cala:** una lectura favorable de memoria **no** prueba que un ítem no cueste (puede gastar CPU, despertares o E/S). Cala no promete aceleración ni ahorro a partir de una sola muestra.

---

## 5. Herramientas de referencia

Formato: **Versión documentada · Precio y canal · Permisos según función**. Datos a 19-12-2026.

### 5.1 Windows

- **Sysinternals Autoruns.** v14.31, gratis, licencia propietaria ([índice](https://learn.microsoft.com/en-us/sysinternals/downloads/), [licencia](https://learn.microsoft.com/en-us/sysinternals/license-terms)). Inventario de arranque por pestañas con editor, ruta, filtro «ocultar Microsoft» y exportación a CSV. Desmarcar deshabilita ([MS](https://learn.microsoft.com/sysinternals/downloads/autoruns)). Crítica: entradas que dependen de la cuenta ([Q&A](https://learn.microsoft.com/en-us/answers/questions/2156193/how-where-does-autoruns-get-startup-info-for-a-spe)). **Inspiración del MVP.**
- **Task Manager / Startup Apps.** Incluidos en Windows. Interruptor reversible en la misma lista. El «impacto de inicio» mide CPU y disco **durante el arranque** ([MS](https://support.microsoft.com/en-us/windows/experience/startup-boot/configure-startup-applications-in-windows), [criterio](https://learn.microsoft.com/en-us/windows/compatibility/startup-apps)). Cala no puede medir eso y no debe prometerlo.
- **Optimizer Duck.** v2.30.0, gratis, GPL-3.0, unas 14,5 mil estrellas ([repo](https://github.com/itsfatduck/optimizerDuck), [release](https://github.com/itsfatduck/optimizerDuck/releases/tag/v2.30.0)). 62 ajustes con riesgo, estados «Already optimal» y «Changed externally» y reversión JSON por ajuste ([catálogo](https://optimizerduck.app/docs/features/optimize), [RevertManager.cs](https://raw.githubusercontent.com/itsfatduck/optimizerDuck/v2.30.0/optimizerDuck/Services/Revert/RevertManager.cs)). Pide administrador al iniciar y el ejecutable no está firmado ([SmartScreen](https://optimizerduck.app/docs/faq/troubleshooting/smartscreen)). Críticas: §4, idea 27. **Copiar su modelo de ficha y reversión, no su catálogo.**
- **WinUtil.** 26.12.13, script con licencia MIT ([release](https://github.com/ChrisTitusTech/winutil/releases/tag/26.12.13), [repo](https://github.com/ChrisTitusTech/winutil)); edición de pago con tarifa **[no verificado]**. Recetas con `InvokeScript`/`UndoScript` ([tweaks.json](https://github.com/ChrisTitusTech/winutil/blob/26.12.13/config/tweaks.json)). Crítica: reactivar las actualizaciones ([#5196](https://github.com/ChrisTitusTech/winutil/issues/5196)).
- **Win11Debloat.** 2026.12.09, MIT; respalda el Registro por defecto desde 2026.05.10 ([release](https://github.com/Raphire/Win11Debloat/releases/tag/2026.12.09), [reversión](https://github.com/Raphire/Win11Debloat/wiki/Reverting-Changes)).
- **O&O ShutUp10++.** Free 3.8.1146 del 14-12-2026, freeware ([descarga](https://www.oo-software.com/en/download/current/ooshutup10)). Premium anunciado a USD 19,90 la licencia individual ([anuncio](https://www.oo-software.com/en/press_releases/ooshutup10_prem)). Tres niveles de recomendación ([manual](https://manuals.oo-software.com/ooshutup10/en/docs/first-steps/)). **Patrón para separar privacidad de rendimiento.**
- **BleachBit.** 6.0.6 estable, GPL ([news](https://www.bleachbit.org/news/bleachbit-606)). Ofrece una **vista previa recomendable**, no obligatoria: permite limpiar directamente ([manual](https://docs.bleachbit.org/doc/command-line-interface/)). El borrado es irreversible.
- **BCU / Revo.** BCU v6.3, Apache-2.0 ([release](https://github.com/BCUninstaller/Bulk-Crap-Uninstaller/releases/tag/v6.3)); Revo Free 2.7.5 y Pro de pago ([versiones](https://www.revouninstaller.com/version-history/)). Restos con **nivel de confianza** (BCU usa `VeryGood` por defecto) ([Program.cs](https://github.com/BCUninstaller/Bulk-Crap-Uninstaller/blob/v6.3/source/BCU-console/Program.cs#L317-L343)). Crítica: falsos positivos ([#949](https://github.com/BCUninstaller/Bulk-Crap-Uninstaller/issues/949)).

### 5.2 Mac

- **Monitor de Actividad.** Incluido en macOS ([Apple](https://support.apple.com/guide/activity-monitor/welcome/mac)). La referencia para CPU, memoria, energía, disco y red. Distingue Salir de Forzar salida ([Apple](https://support.apple.com/guide/activity-monitor/quit-a-process-actmntr1002/mac)).
- **Ítems de inicio y extensiones.** Incluido. Interruptores por desarrollador, sin consumo ([Apple 27](https://support.apple.com/es-es/guide/mac-help/mtusr003/27/mac/27)). **Cala lo enlaza, no lo sustituye.**
- **KnockKnock.** 4.1.0, gratis, GPL-3.0, compatible con 27 ([release](https://github.com/objective-see/KnockKnock/releases/tag/v4.1.0)). Puede pedir FDA para ampliar el escaneo ([OS](https://objective-see.org/products/knockknock.html)). Inventario de persistencia amplio, con firma y VirusTotal opcional. Su lector de BTM omite los ítems deshabilitados ([BTM.m](https://raw.githubusercontent.com/objective-see/KnockKnock/master/Plugins/BTM.m)).
- **BlockBlock.** 2.5.2, GPL-3.0 ([release](https://github.com/objective-see/BlockBlock/releases/tag/v2.5.2)). Daemon con Endpoint Security, administrador y FDA. Al bloquear retira el archivo ([OS](https://objective-see.org/products/blockblock.html)). **Recomendarlo en lugar de competir.**
- **LuLu.** 4.6.0, gratis, GPL-3.0 ([OS](https://objective-see.org/products/lulu.html)). Firewall saliente con Network Extension.
- **Little Snitch 7.** Anunciado el 7-12-2026 a USD 59 por licencia nueva; la descarga 7.0 declara macOS 15.4–27 ([anuncio](https://www.obdev.at/press/pr/2026-12-07-Objective-Development-Releases-Little-Snitch-7.html), [descarga](https://www.obdev.at/en/products/littlesnitch/download.html)). Network Monitor tiene 30 días de prueba para usuarios nuevos.
- **Stats.** 3.1.4, MIT, gratis ([release](https://github.com/exelban/stats/releases/tag/v3.1.4)). Su código es una referencia de lectura: `nettop` para red y `AppleSmartBattery` para batería ([Net](https://raw.githubusercontent.com/exelban/stats/master/Modules/Net/readers.swift), [Battery](https://raw.githubusercontent.com/exelban/stats/master/Modules/Battery/readers.swift)). Crítica: sensores ausentes en algunos modelos ([#212](https://github.com/exelban/stats/issues/212)).
- **iStat Menus.** 7.5, de pago, 14 días de prueba ([Bjango](https://bjango.com/mac/istatmenus/)); USD 11,99 en la App Store de EE. UU. ([App Store](https://apps.apple.com/us/app/istat-menus-7/id6499559693?mt=12)); precio directo **[no verificado]**.
- **Lingon / Lingon Pro.** Lingon gratis; Pro USD 23,99 en pago único ([PB](https://www.peterborgapps.com/lingon/)), 10.3.1 según Homebrew ([brew](https://formulae.brew.sh/cask/lingon-pro)). Editor de trabajos de `launchd`. Referencia para explicar horarios.
- **CleanMyMac.** 5.7.7 según las notas del 16-12, con 5.7.6 aún en la tienda consultada ([notas](https://macpaw.com/cleanmymac/whats-new)). Para un Mac, USD 39,95 al año de lista o USD 119,95 por compra, con promociones ([tienda](https://macpaw.com/store/cleanmymac)). Su módulo Performance permite revisar y retirar ítems de fondo ([MacPaw](https://cms-static.macpaw.com/support/cleanmymac/knowledgebase/manage-background-items)) y pide FDA ([MacPaw](https://macpaw.com/support/cleanmymac/knowledgebase/full-disk-access)). Antecedentes: §4, idea 16. En 2026 hubo una web fraudulenta que lo suplantaba ([Malwarebytes](https://www.malwarebytes.com/blog/threat-intel/2026/03/fake-cleanmymac-site-installs-shub-stealer-and-backdoors-crypto-wallets)). Ninguno de estos antecedentes valora la versión actual.
- **OnyX / Maintenance.** Gratis. OnyX 5.1.4 desde el 15-12 para 27 ([Titanium](https://www.titanium-software.fr/en/onyx.html)); Maintenance 3.6.3 para 27 en Apple silicon ([Titanium](https://www.titanium-software.fr/en/maintenance.html)). Hay una versión por cada macOS.
- **AppCleaner.** 3.7, gratis, con soporte de 27 en sus notas ([notas](https://freemacsoft.net/appcleaner/releasenotes.html)). Revisa los candidatos y los envía a la Papelera ([reseña](https://www.drbuho.com/review/appcleaner-review)). **Recomendación para desinstalar.**
- **Pearcleaner.** 5.4.3, gratis, Apache 2.0 + Commons Clause, **desarrollo en pausa indefinida** ([README](https://raw.githubusercontent.com/alienator88/Pearcleaner/main/README.md), [licencia](https://github.com/alienator88/Pearcleaner/blob/main/LICENSE.md)). Pide FDA para buscar y un helper privilegiado para actuar en carpetas del sistema. Tiene `FileManagerUndo` ([código](https://raw.githubusercontent.com/alienator88/Pearcleaner/main/Pearcleaner/Logic/UndoManager.swift)) y un reporte de falsos huérfanos ([#203](https://github.com/alienator88/Pearcleaner/issues/203)).
- **DaisyDisk.** 4.34.5, USD 9,99 ([notas](https://daisydiskapp.com/releases), [precio](https://daisydiskapp.com/)). Borra de forma permanente tras 5 s para cancelar ([guía](https://web.daisydiskapp.com/guide/deleting-files)).
- **GrandPerspective.** 3.8.2, gratis por descarga o USD 2,99 en App Store ([SF](https://grandperspectiv.sourceforge.net/)). Elimina a la Papelera ([guía](https://grandperspectiv.sourceforge.net/HelpDocumentation/Settings.html)).
- **TinkerTool.** 11.72, gratis, sin administrador. Restaura el estado previo o los valores de Apple ([Bresink](https://www.bresink.com/osx/TinkerTool.html)). **Modelo de reversión para `defaults`.**
- **Mole.** CLI V1.77.0, GPL-3.0 ([releases](https://github.com/tw93/Mole/releases)); app aparte a USD 19 según su autor ([FAQ](https://github.com/tw93/tw93.github.io/blob/main/llms-full.txt)). Tiene `--dry-run`.
- **Santa.** 2026.10, Apache 2.0 ([release](https://github.com/northpolesec/santa/releases/tag/2026.10)). Control de ejecución por política para flotas. Fuera de alcance.

---

## 6. Propuesta

### 6.1 Forma: ampliar System con una ventana, no un widget nuevo

**Recomendación:** una fila **«Al iniciar y en segundo plano»** en el panel System que abra una **ventana «Qué arranca en tu Mac»**, con el mismo patrón que Storage → «Revisar y liberar espacio…» ([`Disk.swift:390`](../../Sources/Cala/Disk.swift#L390), [`Cleanup.swift:3340`](../../Sources/Cala/Cleanup.swift#L3340)).

Por qué:
- **El panel no cabe un inventario.** Tiene un tope de 640 pt (o menos según la pantalla) y hasta 6 filas de procesos; la fila de mantenimiento reserva 24 pt ([`SystemRules.swift:130`](../../Sources/Cala/SystemRules.swift#L130), [`SystemRules.swift:142`](../../Sources/Cala/SystemRules.swift#L142), [`Flyout.swift:162`](../../Sources/Cala/Flyout.swift#L162)). La documentación aún dice 520 pt y está desactualizada ([docs/architecture.md, System panel](../architecture.md)). La fila nueva necesita **su propia reserva en `SystemPanelLayout`**, en una sola línea, junto al slot de mantenimiento que compone `SystemMonitor.swift` ([`SystemMonitor.swift:1087`](../../Sources/Cala/SystemMonitor.swift#L1087)). Hay que probarla con y sin tarjeta de consejo, con mantenimiento, con la lista expandida, en pantalla corta y a la altura máxima.
- **Es donde busca un ex-usuario de Windows**: el panel System ya hace de Task Manager.
- **Un widget nuevo** añadiría un icono a la barra para algo que se mira de vez en cuando.

### 6.2 Funcionalidad por prioridad

#### MVP, fase 1: inventario de configuraciones (APIs públicas)

| # | Pieza | Qué ve el usuario | Acción | Reversión | Permisos | Inspiración | Archivo de Cala |
|---|---|---|---|---|---|---|---|
| M1 | **Inventario de las 3 carpetas** | Lista agrupada por **ejecutable firmado por…** y, aparte, la **app asociada (probable)**. Tres secciones: «Configuraciones» (definiciones válidas), «Marcadores sin configuración» (p. ej. los 5 de Google: sin coste, sin horario y sin sugerencia de borrado) y «No se pudo leer». Cabecera fija: *«Esta lista muestra configuraciones encontradas en tres carpetas. Pueden estar desactivadas o no haber arrancado. Para ver todo lo que se abre al iniciar sesión, consulta Ajustes.»* Fecha del escaneo | Ninguna | Nada que deshacer | Ninguno nuevo | Autoruns (pestañas), KnockKnock (categorías) | **Nuevos** `StartupItemsCore.swift` (reglas puras de Foundation: clasificar y resolver el ejecutable) y `StartupItemsService.swift` (escaneo). Sigue la separación `SystemRules`/`SystemPane`/`SystemAdvice` ([docs/architecture.md, System panel](../architecture.md)). Check `scripts/check-startup.sh`, como [`scripts/check-rules.sh`](../../scripts/check-rules.sh) |
| M2 | **Cuándo pide arrancar** | Según las claves: «Al cargarse (normalmente al iniciar sesión)», «Siempre activo», «Se reinicia si se cierra con error», «Intervalo solicitado: 1 h (se salta si el Mac duerme)», «A las 3:00 (si dormía, una vez al despertar)», «Cuando otra app lo pide». Con claves raras: «No se puede saber cuándo arranca» | — | — | — | Lingon | `StartupItemsCore.swift`, según `launchd.plist(5)`; textos con `tx(en, es)` ([`CalendarText.swift:17`](../../Sources/Cala/CalendarText.swift#L17)) |
| M3 | **Firma validada y procedencia** | «Ejecutable firmado por Google LLC (firma válida)», «Firma no válida», «Firma ad hoc», «Sin firma». Si el programa es un intérprete (`/bin/bash`, `/usr/bin/python3`, `node`…): «Ejecuta un script; la firma de Apple del intérprete no dice quién lo escribió». En `~/Library/LaunchAgents` sin firma de desarrollador: «En tu cuenta, autor desconocido». **Ningún filtro oculta nada en fase 1**: las 3 carpetas no contienen trabajos del sistema | — | — | — | Autoruns (Publisher), con la cautela de TN3127 | `StartupItemsService.swift`: `SecStaticCodeCreateWithPath` + `SecStaticCodeCheckValidity` + `SecCodeCopySigningInformation` |
| M4 | **Estado del destino** | «Programa presente» · «Destino no encontrado» (solo con `ENOENT` en una ruta local de un volumen montado y padre accesible) · «Sin acceso» · «Volumen no disponible» · «No se pudo determinar el programa». No se busca en la Papelera ni en ubicaciones protegidas | Mostrar en Finder (el plist) | — | — | Oakley (agentes que vuelven tras desinstalar), con la cautela de Pearcleaner #203 | `StartupItemsCore.swift` |
| M5 | **Llevarte al sitio correcto** | «Mostrar en Finder» (`NSWorkspace`, sin Automatización) · «Abrir Ajustes» (Ítems de inicio y extensiones) · «¿Qué es esto?». **No hay «Abrir app»** en el MVP: abrir una app ejecuta código. Cala nunca ejecuta el programa ni los argumentos del plist | Solo navegación | — | Ninguno | Optimizer Duck (ficha), Apple (Ajustes como lugar de control) | `LoginItem.openSystemSettings()` ([`Lifecycle.swift:101`](../../Sources/Cala/Lifecycle.swift#L101)); `activateFileViewerSelecting` ([`BarModule.swift:884`](../../Sources/Cala/BarModule.swift#L884)) |
| M6 | **Guía para quien viene de Windows** | Tabla de §2.1 y tarjetas «En Mac esto no hace falta». Textos de ayuda en Detalles de Memoria | Enlaces a Monitor de Actividad, Consola y Ajustes | — | — | Red team, principio 13 | Pestaña de la ventana; textos en `SystemDetails` ([`SystemDetails.swift:65`](../../Sources/Cala/SystemDetails.swift#L65)) |
| M7 | **Fila en System** | «Al iniciar y en segundo plano · 16 configuraciones · revisado el 19 dic.». Antes del primer escaneo: «Sin revisar». **No anuncia novedades** en fase 1 | Abrir la ventana («Revisar…») | — | — | Fila Mantenimiento | Slot y reserva en `SystemPanelLayout` ([`SystemRules.swift:130`](../../Sources/Cala/SystemRules.swift#L130)), vista junto a `maintenanceSlot` ([`SystemMonitor.swift:1087`](../../Sources/Cala/SystemMonitor.swift#L1087)) |

**Cumple:** sin root, FDA, Automatización, entitlements nuevos ni helper; **solo APIs públicas**; no escribe en el sistema. Guardar «último escaneo» (recuentos y fecha) es lo único que escribe, en `Application Support/Cala`.

#### MVP, fase 1b (opcional): proceso observado ahora

| # | Pieza | Qué ve | Reglas | Dependencia |
|---|---|---|---|---|
| M8 | **Proceso observado** | «Coincidencia probable: 180 MB · 0,4 % CPU (ahora)» · «Proceso compartido: el mismo programa lo usan 2 configuraciones; no se reparte» · «Sin proceso observado ahora» · «Midiendo…» · «Sin datos» | Comparar el ejecutable resuelto con la ruta del proceso, **más dominio y usuario**. Mismo PID e inicio, dos muestras válidas para CPU, caducidad de la lectura, sumar solo procesos distintos. **Nunca** estimar el impacto en el arranque ni el ahorro al desactivar | libproc (**privada**). Si falla, el inventario sigue con «Sin medir». La ventana abre **su propia sesión de muestreo** ([`SystemMonitor.swift:426`](../../Sources/Cala/SystemMonitor.swift#L426)) y expone un mapa ruta → lecturas desde `SystemMonitor` |

#### Después

| # | Pieza | Qué ve y hace | Reversión | Permisos | Inspiración | Decisión o condición |
|---|---|---|---|---|---|---|
| D1 | **Auxiliares empaquetados en apps** | Sección «Incluidos en apps»: plists dentro de `/Applications/*.app/Contents/Library/*`, marcados «Puede no estar registrado» | Nada que deshacer | Ninguno | KnockKnock | Coste de escaneo: en segundo plano y con caché, como la caché de 600 s de Cleanup ([`CleanupSource.swift:264`](../../Sources/Cala/CleanupSource.swift#L264)) |
| D2 | **Cambios desde la revisión anterior** | «Nuevo» y «Ya no está», comparando **solo escaneos completos**. Opcionalmente, FSEvents sobre las 3 carpetas mientras Cala funciona. «Visto» se guarda aparte del historial | Marcar de nuevo como no visto | Ninguno. Guarda solo etiqueta, dominio, hash del plist y fecha, **sin argumentos**, modo 0600 y borrable | Autoruns (comparar exportaciones), BlockBlock (sin tiempo real) | Patrón de [`CleanupHistory.swift:3`](../../Sources/Cala/CleanupHistory.swift#L3). No sustituye al aviso de BTM ni bloquea nada |
| D3 | **Pausar o reactivar agentes de la cuenta** | Solo agentes de `~/Library/LaunchAgents`, en `gui/<uid>`. Confirmación con qué es, qué dejará de funcionar y el consumo observado (sin prometer ahorro) | Registro por paso: dominio, propietario, identidad del plist, estado previo de carga y habilitación, y resultado de `bootout`/`disable`. Antes de deshacer se comprueba el estado; ante un fallo parcial, un cambio externo o incertidumbre, **se detiene y explica** | Ninguno | Optimizer Duck («Changed externally»), TinkerTool | **Owner (pregunta 2).** Probar antes la interacción con BTM **[no verificado]** |
| D4 | **Marcadores y huérfanos a la Papelera** | Solo en `~/Library/LaunchAgents` y solo con «Destino no encontrado» | Recuperable **solo mientras siga en la Papelera**. Nunca en `/Library` | Ninguno | Pearcleaner (`FileManagerUndo`), AppCleaner | Owner (pregunta 2). Los marcadores de Google **no** se ofrecen: existen a propósito |
| D5 | **Qué impide el reposo** | En Energía: «Zoom mantiene la pantalla encendida» frente a «impide el reposo» | Nada que deshacer | Ninguno | Monitor de Actividad («Impide el reposo») | `IOPMCopyAssertionsByProcess` (pública). Cobertura por validar; «Sin datos» si falla |
| D6 | **Salud de batería** | Ciclos y capacidad máxima frente a la de diseño; enlace a Batería para el límite de carga | Nada que deshacer | Ninguno | Stats | Claves no documentadas (pregunta 6). Detectar el límite configurado **[no verificado]** |
| D7 | **Swap y escrituras** | En Detalles de Memoria: bytes de swap y tasa en la misma ventana que la presión sostenida. **Sin alerta automática de desgaste ni umbral único** | Nada que deshacer | Ninguno | Oakley | Claves de IORegistry frágiles |
| D8 | **Instantáneas locales en Storage** | «Copias locales de Time Machine: 2 (cuentan como disponible)». Sin botón de borrar | Nada que deshacer | Ninguno | Time Machine | — |
| D9 | **Logs viejos de terceros** (nuevo `CleanupSource`) | `~/Library/Logs/<app>` con más de 30 días | A la Papelera; recuperable **solo mientras siga allí** | Ninguno | Cleanup, Oakley | Pregunta 3 |
| D10 | **Bucles de fondo** | Tarjeta cuando `mediaanalysisd` o `mds*` sostienen CPU **en reposo** durante horas | Nada que deshacer | Ninguno | System, Stats | Necesita un histórico de CPU por proceso que hoy no existe. Cobertura sin privilegios por validar |
| D11 | **Red por proceso (prueba de un día)** | Bytes por segundo por app | Nada que deshacer | Ninguno | Stats | Primero recomendar Monitor de Actividad → Red. Validar unidades, reinicio de contadores y cobertura de `nettop` desde Cala |
| D12 | **Atajos de privacidad** | Tarjeta «Privacidad (no acelera el Mac)» con enlaces a Análisis, Siri y Ubicación | Solo abre Ajustes | Ninguno | O&O | — |

#### Descartado (con razón)

| Idea | Razón |
|---|---|
| «Liberar RAM» / `purge` | Placebo y ralentiza ([Oakley](https://eclecticlight.co/2015/05/22/qa-pointless-purges/)). Cala ya muestra la presión |
| «Optimizar todo», perfiles, planes de rendimiento | Sin métrica; §4, idea 27. Contradice «diagnosticar antes de actuar» |
| Limpiar cachés del sistema o el Unified Log | Placebo o dañino ([Oakley](https://eclecticlight.co/2026/09/02/caches-and-purging-in-macos-tahoe/), [logs](https://eclecticlight.co/2025/01/28/please-dont-delete-your-logs/)) |
| Desactivar servicios de Apple, SIP, Spotlight o swap | Pierde protección o funcionalidad; no hay garantía de reconstruir el estado de los servicios (§4, idea 6) |
| Debloat de apps de Apple | Las esenciales están protegidas ([Apple 102610](https://support.apple.com/102610)) |
| Scripts de mantenimiento, reparar permisos, SMC/NVRAM, dyld | No existen o no aplican (§4) |
| Daemons de `/Library` con contraseña (nivel 2) | Riesgo funcional alto (VPN, licencias, drivers) y reversión frágil |
| Firewall saliente o bloquear conexiones | Network Extension con perfil que ad hoc no admite (§3.1). Opciones: LuLu o Little Snitch |
| Vigilancia en tiempo real de BTM | Endpoint Security (§3.1). D2 compara escaneos sin garantía de cobertura; para avisos en tiempo real, BlockBlock |
| Leer la base de BTM o depender de `sfltool dumpbtm` | Formato no estable y requisitos sin verificar (§3.1) |
| Temperaturas en grados y ventiladores | SMC/IOReport privados por modelo ([Stats #212](https://github.com/exelban/stats/issues/212)). Para grados: Stats o iStat |
| Desinstalador general con restos | Heurístico, con FDA y protección de datos (§3.2). AppCleaner lo hace gratis. Cala cubre los agentes con destino no encontrado (M4, D4) |
| Tweaks `defaults` genéricos | Cambian entre versiones ([TinkerTool](https://www.bresink.com/osx/0TinkerTool/history.html)). Cala ya cubre los que su producto necesita |
| Actualizador de apps de terceros | Cobertura parcial ([Latest](https://max.codes/latest/)). Cala ya avisa de las actualizaciones de macOS |
| Antivirus o escaneo | XProtect y sin API de escaneo a demanda ([Apple](https://support.apple.com/en-lamr/guide/security/-sec469d47bd8/web)) |
| Mapa visual de espacio | «Dónde va el espacio» ya existe; DaisyDisk y GrandPerspective son mejores en eso |
| Vatios por app (`powermetrics`) | Requiere root (`man 1 powermetrics`) |
| Pedir FDA | Ninguna pieza lo necesita; amplía el riesgo. Apple anunció endurecerlo ([TidBITS](https://tidbits.com/2026/10/05/apple-plans-to-tighten-full-disk-access-controls/)) |
| «Abrir app» desde el inventario | Abre y ejecuta código ajeno a partir de una ruta de plist. Se pospone hasta que la app esté identificada y el usuario la elija expresamente |

### 6.3 Dónde Cala puede aportar algo distinto

1. **Configuración, explicación y consumo observado en una sola ventana.** No está demostrado que nadie lo ofrezca, pero las fuentes revisadas separan esas piezas: Ajustes muestra interruptores, KnockKnock inventaría y Monitor de Actividad mide. Es la ventaja a validar con el owner.
2. **Explicación para quien viene de Windows.** El tono ya existe en Cala ([`SystemRules.swift:682`](../../Sources/Cala/SystemRules.swift#L682)).
3. **Sin permisos peligrosos.** La fase 1 no pide nada nuevo, a diferencia de las herramientas que piden FDA o daemons con ES.
4. **Honestidad sobre los límites.** Marcadores, intérpretes, firmas no válidas, destinos inaccesibles y cobertura parcial se muestran tal cual, no como «limpio» ni como «basura».

### 6.4 Dónde NO competir

| Necesidad | Recomendación | Por qué no Cala |
|---|---|---|
| Ver tasas de red por app | **Monitor de Actividad → Red** primero; D11 si la prueba sale bien | — |
| Bloquear conexiones salientes | **LuLu** (gratis) o **Little Snitch** | Network Extension (§3.1) |
| Alerta en tiempo real de persistencia | **BlockBlock** | Endpoint Security |
| Auditoría completa de persistencia | **KnockKnock**, puntualmente | Alcance y FDA |
| Desinstalar con restos | **Desinstalador del proveedor**; si no hay, **AppCleaner** | Heurística y FDA; Pearcleaner está en pausa |
| Mapa de espacio | **GrandPerspective** (Papelera) o **DaisyDisk** (borrado permanente) | Ya hay desglose por categorías |
| Temperaturas | **Stats** o **iStat Menus** | APIs privadas |
| Editar trabajos de `launchd` | **Lingon** | Fuera de alcance |
| Preferencias ocultas | **TinkerTool** | Mantenimiento entre versiones |

Para este uso doméstico no añadiría a Cala un limpiador con acceso amplio ni otro escáner de malware (§4, idea 16).

### 6.5 Boceto de la UI (tono Cala)

Los nombres de las apps del boceto son **ejemplos ficticios**, no la captura de esta Mac.

**Fila en System** (una línea, bajo Mantenimiento):

```
⏻  Al iniciar y en segundo plano · 12 configuraciones · revisado hoy     Revisar…
```

Antes del primer escaneo: `Sin revisar`. Nunca en rojo: es información, no una alerta.

**Ventana «Qué arranca en tu Mac»**

```
Qué arranca en tu Mac
Configuraciones que otras apps dejaron para que macOS abra programas solos:
al encender, al iniciar sesión o cada cierto tiempo. En Windows lo verías en
Inicio del Administrador de tareas y en Servicios.
Esta lista muestra lo que hay en tres carpetas. Puede estar desactivado o no
haber arrancado nunca. Para ver todo lo que se abre al iniciar sesión,
consulta Ajustes.                                             [Abrir Ajustes]
Cala solo lo muestra: nada cambia.               Revisado hoy 10:42 · Volver a revisar

▾ Configuraciones · 12
  ▸ Ejecutable firmado por Ejemplo Software Inc. (firma válida) · 3
      Actualizador de Ejemplo · app asociada (probable): Ejemplo.app
      Funciona con tu sesión · Intervalo solicitado: 1 h (se salta si el Mac duerme)
      Programa presente
      [¿Qué es esto?] [Mostrar en Finder]
  ▸ En tu cuenta, autor desconocido · 2
      tarea-copias · Ejecuta un script con /bin/bash.
      La firma de Apple del intérprete no dice quién escribió el script.
▾ Marcadores sin configuración · 3
      Archivos vacíos que algunas apps dejan para impedir que vuelva una
      versión antigua. No arrancan nada y no gastan nada.
▾ Destino no encontrado · 1
      com.ejemplo.helper apunta a un programa que no existe en este disco.
      Puede ser un resto de una app que borraste. No arranca nada útil.
      [Mostrar en Finder]
▾ No se pudo comprobar · 1
      Sin acceso a la carpeta del programa.
```

Fase 1b, si se activa, añade a cada configuración la línea «Ahora: coincidencia probable · 180 MB · 0,4 % CPU» o «Sin proceso observado ahora», y al pie: *«Que algo no esté funcionando ahora no significa que nunca gaste. Cala no promete que el Mac vaya más rápido al quitarlo.»*

**Ficha «¿Qué es esto?»** (ejemplo ficticio)

```
Actualizador de Ejemplo
Qué es        Un agente: un programa sin ventana que funciona mientras tienes
              la sesión abierta. Es lo más parecido a un servicio de Windows.
Firma         Ejecutable firmado por Ejemplo Software Inc. (firma válida)
App asociada  Ejemplo.app (probable: misma firma y nombre)
Cuándo        Intervalo solicitado: cada hora. Si el Mac duerme, se salta.
Archivo       /Library/LaunchAgents/com.ejemplo.updater.plist
Programa      …/EjemploUpdater
Cómo apagarlo Ajustes del Sistema → General → Ítems de inicio y extensiones,
              en la sección de actividad en segundo plano (el nombre cambia
              según el idioma). Pulsa (i) si aparece. Se vuelve a encender
              en el mismo sitio.                               [Abrir Ajustes]
```

Las consecuencias de apagarlo («dejará de actualizarse solo») solo se muestran para desarrolladores conocidos de una tabla curada (pregunta 7). Para el resto: «Cala no sabe qué hace. Si no reconoces la app, búscala antes de apagarlo».

**Pestaña «Mac para quien viene de Windows»**

```
Dónde está cada cosa
  Administrador de tareas  →  Monitor de Actividad (o el panel Sistema de Cala)
  Inicio / Servicios       →  Esta ventana, y Ajustes → Ítems de inicio
  Visor de eventos         →  Consola
  Windows Update           →  Ajustes → General → Actualización de software
  Defender                 →  Ya incluido: Gatekeeper y XProtect
  Firewall                 →  Ajustes → Red → Firewall (solo entrantes)
  Archivo de paginación    →  «Memoria en disco» (swap): automático

En Mac esto no hace falta
  Desfragmentar        El disco interno es SSD y macOS hace TRIM solo.
  Limpiar el registro  No hay registro: cada app guarda sus ajustes aparte.
  Liberar RAM          Mira la presión: en verde, la memoria alcanza.
  Quitar apps de Apple Las esenciales están protegidas. Las opcionales que se
                       pueden quitar, revísalas una a una.
  Resetear SMC/NVRAM   En Apple silicon el SMC se restablece solo; basta
                       con reiniciar.
  «Optimizar todo»     No existe un botón así que funcione. Si algo va
                       lento, el panel Sistema te dice qué es.
```

**Textos de ayuda en Detalles de Memoria:**
- Presión: «Indica si falta memoria ahora. En verde, la memoria alcanza aunque "En uso" parezca alto. CPU y energía se revisan aparte».
- Comprimida: «macOS comprime lo que no usas para no ir al disco. Es normal».
- Memoria en disco: «Como el archivo de paginación de Windows. Si sube junto con la presión mientras notas lentitud, revisa qué tienes abierto».

### 6.6 Riesgos y preguntas que solo el owner puede decidir

1. **¿Dónde vive?**
   - (a) Fila en System con ventana propia.
   - (b) Widget nuevo.
   - (c) Sección en Ajustes de Cala.
   - **Recomiendo (a).**
2. **¿Hasta dónde actúa Cala sobre agentes de terceros?**
   - (0) Solo leer y llevar a Ajustes.
   - (1) Pausar y reactivar **solo agentes de `~/Library/LaunchAgents`** con registro completo (D3), y a la Papelera solo los de destino no encontrado en `~` (D4).
   - (2) Daemons de `/Library` con contraseña.
   - (3) Servicios de Apple.
   - **Recomiendo (0) en el MVP y (1) después**, tras probarlo con un agente propio. (2) y (3) quedan descartadas.
3. **«Liberar espacio» borra para siempre, y el principio dice «todo se puede revertir».** La confirmación dice «Se borrarán N elementos para siempre» ([`Cleanup.swift:989`](../../Sources/Cala/Cleanup.swift#L989)) y las conversaciones de IA «se borran para siempre» ([`CleanupPresentation.swift:351`](../../Sources/Cala/CleanupPresentation.swift#L351)). Fue una decisión explícita del owner, el «modo rápido» ([docs/cleanup-deletion-review.md:7](../cleanup-deletion-review.md), commit «Release 1.5.50», `5584501`). No todo lo que borra se regenera solo: las imágenes de Docker se reconstruyen o se descargan de nuevo, un contenedor detenido puede tener cambios locales ([`DockerCleanupSource.swift:172`](../../Sources/Cala/CleanupSources/DockerCleanupSource.swift#L172)), y la copia de worktrees tiene límites de 100 MB por archivo y 200 MB por worktree ([`CleanupPresentation.swift:123`](../../Sources/Cala/CleanupPresentation.swift#L123)) y caduca a los 30 días ([`CleanupBundle.swift:18`](../../Sources/Cala/CleanupBundle.swift#L18)).
   - (a) Dejarlo como está.
   - (b) Papelera para todo. No sirve: no libera espacio hasta vaciarla.
   - (c) **Tres clases con texto propio**:
     - **«Se regenera solo»** (cachés, `node_modules`, DerivedData): se borra al momento.
     - **«Hay que reconstruirlo»** (imágenes y contenedores de Docker): borrado permanente con su aviso.
     - **«Único»** (conversaciones de IA, archivos sin copia, logs de D9): Papelera o copia con caducidad. Si no hay copia probada, se mantiene la confirmación de borrado permanente.
   - (d) Igual que (c), pero solo los textos.
   - **Recomiendo (c)**, y como mínimo (d): que el principio no se anuncie donde no se cumple.
4. **¿Fase 1b (consumo por ítem) con libproc, interfaz privada?** Cala ya depende de ella en System y Servidores.
   - **Recomiendo sí, como opcional y degradable** a «Sin medir».
   - Si el owner solo acepta APIs públicas, la fase 1b se pospone y la ventana se queda en configuración y firma.
5. **¿Pasar a Developer ID?** Cuesta USD 99 al año ([Apple](https://developer.apple.com/programs/whats-included/)). Permitiría notarizar, probar `SMAppService.daemon` con garantías y habilitar Network Extension o solicitar Endpoint Security.
   - **Recomiendo no hacerlo por esta propuesta**: el MVP no lo necesita y lo que desbloquea ya lo hacen LuLu y BlockBlock.
6. **¿Aceptar claves no documentadas de IOKit e IORegistry para D6 y D7?** **Recomiendo sí**, solo lectura y con «No disponible» si faltan.
7. **¿Textos curados por desarrollador conocido?** **Recomiendo una tabla pequeña** con los 10 a 15 más comunes y el texto genérico para el resto.
8. **Nombre y tono.** **Recomiendo evitar «Optimizar» y «Limpiar»**: usar «Al iniciar y en segundo plano» y «Qué arranca en tu Mac».
9. **Agentes propios del owner.** Aparecerán como «En tu cuenta, autor desconocido» o «Ejecuta un script». **Recomiendo un tono neutro y no sugerir quitarlos.**
10. **¿Avisos de novedades (D2)?** **Recomiendo solo la etiqueta en la ventana**, sin notificación: macOS ya avisa con «Ítem en segundo plano añadido».
11. **Privacidad del propio documento.** §2.4 y el apéndice B describen apps y periféricos de esta Mac. **Recomiendo**, antes de publicarlo fuera del equipo (el repo de Cala publica releases en GitHub), sustituir los nombres por recuentos agregados.

**Riesgos técnicos:**
- **Cobertura parcial.** No hay una API pública para el inventario BTM. La ventana lo dice y enlaza Ajustes.
- **Atribución.** Firma, app asociada e instalador son datos distintos; la app asociada siempre es «probable». Los intérpretes y las firmas no válidas o ad hoc quedan visibles.
- **Coste del escaneo.** Las 3 carpetas son baratas; los bundles (D1) van en segundo plano con caché.
- **macOS 28.** La fase 1 usa APIs públicas y claves documentadas. La fase 1b depende de libproc, privada. `launchctl print`, IORegistry y BTM no entran en el MVP.
- **27.3.** Probar la ausencia de diálogos en 27.2.1 y en 27.3.

### 6.7 Criterios aplicados

| Criterio | Cómo se aplicó |
|---|---|
| **Utilidad real para un ex-usuario de Windows** | Lo que buscaría (Inicio, Servicios, Task Manager) y no encuentra en Mac sin ayuda. Lo que macOS ya resuelve, se explica |
| **Seguridad y reversibilidad** | La fase 1 no escribe en el sistema ni ejecuta nada ajeno. Las acciones posteriores, con registro por paso, comprobación antes de deshacer y parada ante incertidumbre. No se promete recuperar lo que salga de una Papelera vaciada |
| **Mantenimiento entre versiones** | La fase 1 usa APIs públicas. La fase 1b declara su dependencia privada y se degrada. Nada de BTM, SMC ni `defaults` ocultos |
| **Encaje con Cala** | Extiende System (reglas puras, vistas y check), reutiliza `LoginItem.openSystemSettings`, `activateFileViewerSelecting`, el patrón de ventana de Cleanup y `tx`. Sin permisos, helpers ni iconos nuevos |
| **Medible frente a placebo** | Solo se muestra consumo observado con su estado. No se prometen ahorros ni aceleración |

---

## 7. Recomendación final

**Primer incremento:** fase 1 completa (M1–M7). Fila «Al iniciar y en segundo plano» en System y ventana «Qué arranca en tu Mac» con las 3 carpetas de terceros. Clasifica en configuraciones, marcadores e ilegibles; traduce cuándo pide arrancar; valida la firma y separa la app asociada; muestra el estado del destino; ofrece Mostrar en Finder y Abrir Ajustes. Incluye la guía para quien viene de Windows.

- **Archivos nuevos:** `StartupItemsCore.swift`, `StartupItemsService.swift`, `StartupItemsViews.swift` y `scripts/check-startup.sh`.
- **Archivos tocados:** `SystemRules.swift` (reserva en `SystemPanelLayout`), `SystemMonitor.swift` (slot de la fila), `SystemDetails.swift` (textos de ayuda), y `docs/features.md` y `docs/architecture.md` (también para corregir el «520 pt»).
- **Criterio de hecho, en esta Mac:**
  - 21 archivos clasificados en 16 configuraciones y 5 marcadores de Google, sin coste ni sugerencias para los marcadores.
  - Los 2 GoogleUpdater con «Intervalo solicitado: 1 h».
  - Los agentes de Logitech con `KeepAlive` condicional como «Se reinicia si se cierra con error».
  - El agente propio con `/bin/bash` marcado como script.
  - Ningún elemento oculto.
  - Ningún diálogo de permisos en 27.2.1.
  - La fila cabe en el panel en pantalla corta y a la altura máxima.
- **Después:** decidir la fase 1b (pregunta 4). D1 y D2 antes que cualquier acción. D3 y D4 solo tras las preguntas 2 y 3.

---

## 8. Apéndice

### Apéndice A. Metodología

- **Fecha:** 19-12-2026. Síntesis de seis informes (Optimizer Duck, herramientas Windows, herramientas Mac con lectura de código, guía de macOS y factibilidad, red team, inventario de Cala), de las correcciones del orquestador y de una verificación adversarial independiente con 41 hallazgos, 20 comprobaciones locales y 66 comprobaciones web.
- **Lecturas propias del repo** (`ce7b7f4`, solo lectura): `Lifecycle.swift`, `Flyout.swift`, `SystemMonitor.swift`, `SystemRules.swift`, `SystemDetails.swift`, `RestartAdvisor.swift`, `Cleanup.swift`, `CleanupSource.swift`, `BarModule.swift`, `docs/architecture.md`, `docs/cleanup-deletion-review.md` y `git log` (commit `5584501`, «Release 1.5.50»).
- **Lecturas de esta Mac** (solo lectura): `plutil -p` y `plutil -lint` de los 21 plists, `launchctl list`, `pmset -g`, `mdutil -s /`, `sysctl vm.swapusage`, `usr/include/libproc.h` y `IOKit/pwr_mgt/IOPMLib.h` del SDK.
- **Web:** dos consultas propias (la página de `SecStaticCodeCreateWithPath` y los hilos de DTS sobre `SMAppService` con firma ad hoc). Los datos nuevos de la versión 2 (CleanMyMac 5.7.7, OnyX 5.1.4, 27.3, precio del programa de desarrolladores, Chromium keystone.mm, IOPMLib) proceden de la verificación adversarial, con su enlace.
- **No se instaló ni ejecutó** ninguna herramienta de terceros.

### Apéndice B. Lecturas de esta Mac

| Dato | Valor usado | Origen | Nota |
|---|---|---|---|
| macOS | 27.2.1, build 26B131, Darwin 27.2.0 | `sw_vers` y `uname -r` (insumo out-internals) | — |
| `launchctl list` | 553 filas más la cabecera; unas 15 filas sin `com.apple` | Lectura prioritaria del orquestador | Firmante no verificado. Una relectura posterior dio otra cifra (varía con los procesos abiertos). `com.openssh.ssh-agent` viene con macOS |
| Contadores de `launchctl print` | `gui`: 465 servicios, 121 activos; `system`: 457 y 131 | Insumo out-internals | Son otra vista: no se suman a las filas anteriores |
| Plists en las 3 carpetas | 21 archivos: 16 definiciones y 5 marcadores vacíos (181 B) de Google | `ls`, `plutil -p` y `plutil -lint` propios; insumo out-redteam | Google: 2 GoogleUpdater (`StartInterval` 3600, sin `RunAtLoad`) más 5 marcadores. Logitech 5 (2 con `KeepAlive` condicional). Docker 2, Brother 2, ChatGPT Atlas 1, Cala 1, owner 3 (1 con `/bin/bash`) |
| Swap y RAM | 4644 MB usados de 6144 MB, cifrado; 16 GB | Lectura prioritaria del orquestador | Otras lecturas (insumo red team; relectura propia) dieron otras cifras: variación, no contradicción |
| `memory_pressure` | 31 % de memoria libre | Insumo out-internals | No equivale al color de presión |
| Swap frente a escrituras | ≈205,8 GB de ≈676 GB en 2,35 días (≈30 %) | Insumo out-redteam | Carga atípica; contadores lógicos |
| Spotlight | «Indexing enabled.» | Orquestador y relectura propia | El «disabled» de out-internals era un artefacto del sandbox |
| Bajo consumo y `hibernatemode` | Bajo consumo cambiante (1 y 0); `hibernatemode` 3 | Insumo red team y relectura propia | — |
| Instantáneas | `tmutil listlocalsnapshots /` sin entradas | Insumo out-internals | No excluye otras instantáneas APFS |
| Firma de Cala | `adhoc,runtime`, sin Team ID, sin sandbox | Orquestador; `codesign` | — |
| `nettop`, `systemextensionsctl`, `diskutil apfs`, `sfltool`, `sysctl` | Fallaron en el sandbox del trabajador | Orquestador | No prueba que fallen en una sesión normal |

### Apéndice C. No verificado y huecos

- **Red team §4a:** el hilo de DTS 861105, citado por el red team para afirmar que no hay infraestructura para restaurar el estado de servicios desactivados, **no se pudo reabrir** en la verificación ([hilo](https://developer.apple.com/forums/thread/861105)). La propuesta no depende de él: descarta tocar servicios de Apple por pérdida de protección y funcionalidad.
- `launchctl disable` de un agente de la cuenta frente al interruptor de BTM **[no verificado]**.
- `SMAppService.daemon` con firma ad hoc en Cala **[no verificado]**.
- `nettop` desde Cala en una sesión normal **[no verificado]**.
- `sfltool dumpbtm` en una sesión normal y el efecto de FDA **[no verificado]**.
- Detectar el límite de carga configurado (D6) **[no verificado]**.
- Desactivar el swap en macOS 27, `sleepimage` en Apple silicon, efecto de Reducir transparencia y TBW de los SSD de Apple **[no verificado]**.
- Listar sin BTM los ítems de «Abrir al iniciar sesión» **[no verificado]**: el MVP remite a Ajustes.
- Ausencia de diálogos en 27.3 **[no verificado]**: solo se razonó sobre 27.2.1.
- Tarifa de la edición de pago de WinUtil y precio directo de iStat Menus **[no verificado]**.

### Apéndice D. Fuentes principales

**Apple**
- Ítems de inicio (27): https://support.apple.com/es-es/guide/mac-help/mtusr003/27/mac/27 · Mayúsculas al iniciar sesión: https://support.apple.com/es-es/guide/mac-help/mh15189/27/mac/27
- Deployment (BTM): https://support.apple.com/guide/deployment/depdca572563/web
- SMAppService: https://developer.apple.com/documentation/servicemanagement/smappservice · register(): https://developer.apple.com/documentation/servicemanagement/smappservice/register%28%29 · migración: https://developer.apple.com/documentation/servicemanagement/updating-helper-executables-from-earlier-versions-of-macos · statusForLegacyPlist: https://developer.apple.com/documentation/servicemanagement/smappservice/statusforlegacyplist%28at%3A%29
- launchd: https://developer.apple.com/library/archive/documentation/MacOSX/Conceptual/BPSystemStartup/Chapters/CreatingLaunchdJobs.html · daemons: https://developer.apple.com/library/archive/documentation/MacOSX/Conceptual/BPSystemStartup/Chapters/DesigningDaemons.html · tareas programadas: https://developer.apple.com/library/archive/documentation/MacOSX/Conceptual/BPSystemStartup/Chapters/ScheduledJobs.html · launchd.plist(5): https://github.com/apple-oss-distributions/launchd/blob/main/man/launchd.plist.5
- Firma: https://developer.apple.com/documentation/security/secstaticcodecreatewithpath(_:_:_:) · validar: https://developer.apple.com/documentation/security/secstaticcodecheckvalidity%28_%3A_%3A_%3A%29 · leer: https://developer.apple.com/documentation/security/seccodecopysigninginformation%28_%3A_%3A_%3A%29 · TN3127: https://developer.apple.com/documentation/technotes/tn3127-inside-code-signing-requirements · notarización: https://developer.apple.com/documentation/security/notarizing-macos-software-before-distribution
- NSWorkspace, Mostrar en Finder: https://developer.apple.com/documentation/appkit/nsworkspace/activatefileviewerselecting%28_%3A%29 · FileManager.fileExists: https://developer.apple.com/documentation/foundation/filemanager/fileexists%28atpath%3A%29 · FSEvents: https://developer.apple.com/documentation/coreservices/file_system_events · NSRunningApplication: https://developer.apple.com/documentation/appkit/nsrunningapplication
- Endpoint Security: https://developer.apple.com/documentation/BundleResources/Entitlements/com.apple.developer.endpoint-security.client · daemon con entitlement restringido: https://developer.apple.com/documentation/xcode/signing-a-daemon-with-a-restricted-entitlement.md · es_new_client: https://developer.apple.com/documentation/endpointsecurity/es_new_client_result_t · evento BTM: https://developer.apple.com/documentation/endpointsecurity/es_event_type_notify_btm_launch_item_add
- Network Extension: https://developer.apple.com/documentation/BundleResources/Entitlements/com.apple.developer.networking.networkextension · TN3134: https://developer.apple.com/documentation/technotes/tn3134-network-extension-provider-deployment
- Programa de desarrolladores: https://developer.apple.com/programs/whats-included/ · macOS 27.3: https://developer.apple.com/news/releases/release-20261214e · permisos desde 27.3: https://support.apple.com/en-us/149699
- XNU libproc: https://github.com/apple-oss-distributions/xnu/blob/main/libsyscall/wrappers/libproc/libproc.h · IOPMLib.h: https://raw.githubusercontent.com/apple-oss-distributions/IOKitUser/main/pwr_mgt.subproj/IOPMLib.h
- Monitor de Actividad: https://support.apple.com/guide/activity-monitor/welcome/mac · memoria: https://support.apple.com/en-euro/guide/activity-monitor/actmntr1004/mac · colores de presión: https://support.apple.com/en-ca/guide/activity-monitor/actmntr34865/mac · energía: https://support.apple.com/en-euro/guide/activity-monitor/actmntr43697/mac · red: https://support.apple.com/en-euro/guide/activity-monitor/actmntr1006/mac
- Almacenamiento: https://support.apple.com/guide/mac-help/change-storage-settings-mchl3d437fbc/mac · Time Machine: https://support.apple.com/en-us/102154 · APFS: https://support.apple.com/guide/disk-utility/add-delete-or-erase-apfs-volumes-dskua9e6a110/mac · Spotlight: https://support.apple.com/en-us/102321 · desinstalar apps: https://support.apple.com/102610 · Gestión de apps: https://support.apple.com/en-lk/guide/mac-help/mchl211c911f/mac · contenedores: https://developer.apple.com/documentation/xcode/protecting-local-app-data-using-containers
- Batería: https://support.apple.com/en-us/102338 · Bajo consumo: https://support.apple.com/en-us/101613 · SMC: https://support.apple.com/en-us/102605 · NVRAM: https://support.apple.com/en-gb/102539 · estado térmico: https://developer.apple.com/documentation/foundation/processinfo/thermalstate-swift.enum/critical
- Firewall: https://support.apple.com/en-gb/guide/mac-help/-mh11783/mac · Gatekeeper: https://support.apple.com/guide/security/gatekeeper-and-runtime-protection-sec5599b66df/web · XProtect: https://support.apple.com/en-lamr/guide/security/-sec469d47bd8/web · SSV: https://support.apple.com/guide/security/secd698747c9/web · Análisis: https://support.apple.com/en-au/guide/mac-help/mh27990/27/mac/27
- DTS: https://developer.apple.com/forums/thread/118867 · https://developer.apple.com/forums/thread/799910 · https://developer.apple.com/forums/thread/776087

**Analistas y otras fuentes**
- Oakley, login items: https://eclecticlight.co/2025/12/03/manage-login-and-background-items/ · cachés: https://eclecticlight.co/2026/09/02/caches-and-purging-in-macos-tahoe/ · logs: https://eclecticlight.co/2025/01/28/please-dont-delete-your-logs/ · periodic: https://eclecticlight.co/2024/11/06/sequoia-catches-periodic-and-vms/ · swap y SSD: https://eclecticlight.co/2022/12/02/tracking-swap-space-is-it-wearing-out-your-ssd/ · CPU: https://eclecticlight.co/2024/11/08/why-cpu-in-activity-monitor-isnt-what-you-think/ · memoria: https://eclecticlight.co/2026/06/19/what-can-you-do-when-an-app-uses-too-much-memory/
- Chromium, marcadores de Keystone: https://chromium.googlesource.com/chromium/src/%2B/4a8573cb240df29b0e4d9820303538fb28e31d84/chrome/updater/mac/setup/keystone.mm#142
- Talos: https://blog.talosintelligence.com/vulnerability-spotlight-cleanmymac-x/ · NVD: https://nvd.nist.gov/vuln/detail/cve-2019-5011 · TidBITS (FDA): https://tidbits.com/2026/10/05/apple-plans-to-tighten-full-disk-access-controls/

**Herramientas:** las enlazadas en §5, con versión y precio junto a cada dato.

**Cala (`ce7b7f4`):** `Sources/Cala/{SystemMonitor,SystemRules,SystemAdvice,SystemDetails,RestartRules,RestartAdvisor,Lifecycle,Flyout,LoginFocusHelper,Disk,Cleanup,CleanupSource,CleanupPresentation,CleanupBundle,CleanupHistory,BarModule,Permissions,ServersService,MenuBarControl,CalendarText}.swift` · `Sources/Cala/CleanupSources/DockerCleanupSource.swift` · `docs/architecture.md` · `docs/cleanup-deletion-review.md` · `packaging/Cala.entitlements` · `scripts/check-rules.sh`

### Apéndice E. Respuesta a la verificación adversarial

- **Aplicados:** H01–H19 y H21–H41, en todo o en lo esencial.
- **H20 rechazado en parte:** `docs/cleanup-deletion-review.md` y `scripts/check-rules.sh` **existen** en el repo real (el verificador trabajó sobre una copia parcial), y `git log` contiene `5584501 Release 1.5.50`. Se mantiene la atribución al owner con esas fuentes. `install.sh` y `scripts/notarize.sh` se citan a través de `docs/architecture.md`.
- **H41 aplicado en parte:** los ejemplos de la UI pasan a ser ficticios y D2 deja de guardar argumentos. §2.4 conserva vendedores y recuentos porque el encargo pide ejemplos reales de esta Mac; los agentes personales siguen sin nombrarse. Publicarlo fuera del equipo queda como decisión del owner (pregunta 11).
