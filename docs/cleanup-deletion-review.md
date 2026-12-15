# Borrado permanente de Cala

X identifica la revisión de Codex y O la de Opus. Las rutas de implementación parten de `Sources/Cala/`. Las pruebas están en `Tests/CalaTests/`. Las reproducciones usan repositorios, archivos y herramientas de prueba temporales.

## Segunda ronda sobre 6e9205a

Esta tabla recoge el comportamiento actual. Los identificadores X1 a X10 corresponden a la segunda revisión de Codex. La tabla histórica de abajo usa los identificadores de la primera ronda.

| Hallazgo | Resultado | Implementación | Prueba |
|---|---|---|---|
| O R1, permisos | Corregido. Comprueba el permiso de búsqueda de cada cuenta en cada directorio, incluidos los grupos y las entradas de ACL aplicables. Una denegación de borrado por sí sola no concede acceso. | WorktreeProcessUsage.swift:52,103 | testSearchRightsUseACLAndMembership |
| O R1, cachés y worktrees | Corregido. Si otra cuenta con acceso no se puede inspeccionar, Todos permite marcar la fila y avisa al confirmar. Seguros la excluye. La aprobación solo cubre las cuentas detectadas. | CleanupEngine.swift:243,432 y CleanupSource.swift:76,188 y Cleanup.swift:422,2103 | testCacheApprovalIsScopedToWarnedLogin, testSharedLoginAllowsBulkButLateLockNeedsIndividualClick |
| X1 | Conserva ante cambios de versión en archivos agrupados. Cada fila en uso advierte sobre escrituras posteriores a la confirmación. Hay un límite con páginas mapeadas. | WorktreeCleanupCore.swift:2540 y Cleanup.swift:197,855 y CleanupSources/ProjectSpaceSource.swift:98 | testMappedWriterWarningAndNestedMetadata, testIgnoredContentsHashedAtConfirmationAndSameSizeEditRefused, testDeepEditBetweenSizingAndConfirmationKeepsDraft |
| X2, O rendimiento | Corregido. Al publicar y antes de borrar verifica los objetos alcanzables desde las referencias de recuperación. Lee el contenido con Git y recalcula los identificadores SHA-1 o SHA-256, incluidos árboles, historial y blobs reutilizados. | WorktreeCleanupCore.swift:1819,2197 y CleanupFS.swift:9 | testOnlyReachableObjectsAreVerified, testHashMismatchWithValidZlibIsRejected, testCorruptOrRedirectedStorage |
| X2, durante el borrado | Conserva el resto al perder la referencia o un objeto. Comprueba el destino exacto y ejecuta `rev-list --objects --missing=error --quiet` tras la primera entrada, entre entradas de primer nivel y al continuar recorridos largos. | WorktreeCleanupCore.swift:1805,3270,3297 | testLostSnapshotBetweenTopLevelEntries |
| X3 | Límite documentado. Mantiene aislamiento, verificación de identidad y recuperación ante colisiones. | CleanupFS.swift:393,402,430 | testSwapAfterLastStat, testRecoveryAfterNameCollision, testRewriteAtIsolationRestoresName |
| X4 | Conserva el resto si cambian la rama resuelta, el registro de Git o el uso. Comprueba el índice y los archivos de bloqueo y de enlace antes de cada retirada. | WorktreeCleanupCore.swift:1785,1794,1805,1817 | testRegistrationAndBranchAfterAvailability, testNewProcessDuringDeletionStopsTheRest, testLockAfterFirstUnlink |
| X5 | Conserva ante una inspección incompleta de la cuenta propia, un UID desconocido o un escritor nuevo. Docker rechaza una inspección incompleta de cuentas de inicio de sesión. | WorktreeProcessUsage.swift:262,309 y Cleanup.swift:422 y CleanupSource.swift:188 | testIncompleteInspectionCannotApproveWorktreeOrListener, testCacheApprovalIsScopedToWarnedLogin |
| X6 | Corregido. El primer inventario válido cancela la confirmación y deja la fila sin marcar para nueva revisión. Si el reintento falla, se conserva y se informa. | Cleanup.swift:197,219,2142 | testRetryRepinsAndRequiresNewSelection, testFailedInventoryRetriedAndReported |
| X7 | Conserva si el índice de recuperación está redirigido o la ventana no puede encontrar la copia. Usa un nombre de rama sin barra si existe la rama cala. | CleanupBackups.swift:33,48,175 | testRecoveryIndexRejectsSymlinkAndFlatBranchFallback, testRediscoveryAndLongRestore |
| X8 | Detiene el vaciado de la raíz en el primer fallo de inspección. Durante recorridos largos vuelve a consultar el uso. | CleanupFS.swift:287,680 | testCacheStopsAtFirstFailedInspection, testCacheBecomesBusyAtRemoval |
| X9 | Corregido. Marcar todo incluye las filas compartidas. El bloqueo requiere clic individual y conserva la marca durante la medición si sigue siendo el mismo. Separa los diagnósticos sin acción. | Cleanup.swift:36,728,1970,2331 y WorktreeCleanupCore.swift:779 | testSharedLoginAllowsBulkButLateLockNeedsIndividualClick, testLockIntentSurvivesOnlyUnchangedLock, testParentIsOutsideSelectableWorktrees |
| X10 | Excluye de Seguros si no consta la propiedad de las raíces del repositorio y del almacén, de la copia, del marcador y del registro. | WorktreeCleanupCore.swift:776 y Cleanup.swift:100,244 | testOwnershipRequiredForSafe, testRefuseOtherDeletionRootAndUnknownOwnership |
| O R2, mensajes y motivos | Corregido. Recorta el diff de un commit detallado por la marca de tijeras. Guarda un borrador pendiente como blob en `refs/cala-backups/admin/COMMIT_EDITMSG/`. Distingue fallos de FETCH_HEAD y del reflog. | WorktreeCleanupCore.swift:1980,2002,2029,2043,2064 | testVerboseCommitAndUnsavedDraft, testUnreadableFetchHeadExplainsWhy, testKnownGitFilesAndSampledActivity |
| O, procesos del sistema | Límite documentado. No se elevan privilegios para inspeccionar servicios protegidos. | WorktreeProcessUsage.swift:243,267,303 | testIncompleteInspectionCannotApproveWorktreeOrListener |

## Verificación de la segunda ronda

La compilación y los tres controles de limpieza, worktrees y Docker pasaron. XCTest ejecutó 452 pruebas en 353,57 s, con 451 aprobadas, una omitida y cero fallos. Se omitió la medición opcional del directorio personal. Pasaron las 17 pruebas de `DeletionRecheckTests`. La primera fila con procesos reales apareció en 0,540 s y el análisis de 40.000 archivos ignorados tardó 0,224 s. La clasificación de 30 worktrees tardó 0,283 s.

En la suite de depuración, borrar 5.000 archivos con aislamiento tardó 1,161 s frente a 0,227 s de FileManager. El coste de 5,12× sigue por encima del objetivo de 2× de la primera ronda. La prueba pequeña de borrado con un objeto corrupto ajeno a la copia tardó 0,389 s.

En un repositorio temporal con 1.000 archivos adicionales, 1.024 objetos alcanzables desde HEAD y objetos empaquetados, la primera ejecución optimizada de `WorktreeCleanupCore.remove` tardó 3,424 s. Dos pasadas con temporizadores tardaron 1,748 y 1,326 s en total. Las dos verificaciones completas de la copia sumaron 0,058 y 0,039 s respectivamente. Los seis controles intermedios de cada pasada costaron entre 0,009 y 0,018 s cada uno. La medición aísla el trabajo del núcleo con el uso simulado como libre. No incluye la inspección en vivo de todos los procesos ni demuestra que la operación completa tarde menos de 2 s en cualquier repositorio.

## Primera ronda, registro histórico de 6e9205a

Las líneas, nombres de pruebas y políticas de esta sección corresponden a ese commit. La segunda ronda sustituyó el requisito de clic individual por uso compartido y la comprobación global con fsck.

| Hallazgo | Resultado | Implementación | Prueba |
|---|---|---|---|
| X1 | Conserva la copia de trabajo si hay objetos corruptos, incluidos los blobs preparados | WorktreeCleanupCore.swift:2145 | testCorruptOrRedirectedStorage |
| X2 | Rechaza enlaces, almacenes alternativos, reemplazos, clones parciales y almacenes dentro del conjunto de borrado | WorktreeCleanupCore.swift:1638 | testCorruptOrRedirectedStorage, testRefuseOtherDeletionRootAndUnknownOwnership |
| X3 | Repite recorrido, integridad y referencias al iniciar el borrado | WorktreeCleanupCore.swift:1796, 2145 | testMissingPublishedBlob, testChangedPublishedRefs |
| X4 | Fija SHA-256 en la vista previa. Completa el contenido generado pendiente al confirmar | WorktreeCleanupCore.swift:2544, 2622 y Cleanup.swift:192 | testMappedEditsDuringReviewAndPublication, testIgnoredContentsHashedAtConfirmationAndSameSizeEditRefused |
| X5 | Vuelve a leer el archivo aislado y restaura el nombre si cambió. Límite de escritura concurrente | CleanupFS.swift:336 | testMappedEditsDuringReviewAndPublication, testRewriteAtIsolationRestoresName |
| X6 | Conserva el temporal sustituido o con entradas inesperadas | WorktreeCleanupCore.swift:1766, 2039, 2348 | testStagingReplacementSurvives |
| X7 | Distingue errores de inspección y sesiones ajenas. Exige selección individual si hay riesgo compartido | WorktreeProcessUsage.swift:23, 47, 171 y Cleanup.swift:409 | testFailedProcessInspection, testSharedLoginAndLateLockNeedIndividualClick |
| X8 | Detiene el resto si cambian el bloqueo o el índice | WorktreeCleanupCore.swift:1773 y CleanupFS.swift:362 | testLockAfterFirstUnlink |
| X9 | Revalida uso, índice y manifiestos antes de quitar la primera entrada | CleanupSources/ProjectSpaceSource.swift:148 y CleanupFS.swift:229, 266 | testProjectBusyOrNewlyTracked, testCacheBecomesBusyAtRemoval |
| X10 | Requiere revisión de Xcode y compara el contenido por archivo | CleanupSources/XcodeSource.swift:28 y CleanupFS.swift:113 | testXcodePersonalRewrite |
| X11 | Límite documentado. Aísla por descriptor, verifica la identidad y conserva el elemento ante diferencias | CleanupFS.swift:297, 336 | testSwapAfterLastStat, testRecoveryAfterNameCollision |
| X12 | Exige propiedad efectiva de repositorio, registro y elementos, con independencia de la confianza para lectura | WorktreeCleanupCore.swift:1628, 1735, 2767 | testRefuseOtherDeletionRootAndUnknownOwnership, testRedirectedAncestorAndIndex |
| X13 | Borra por descriptor. Conserva los almacenes compartidos de pnpm y uv | CleanupSources/ToolCacheSource.swift:35, 86 | testNpmUsesPinnedFilesAndNeverRunsClean, testPnpmUVAndCocoaPodsOperations |
| X14 | Desactiva la poda global y los volúmenes por nombre. Limita imágenes y contenedores a identificadores aprobados | CleanupSources/DockerCleanupSource.swift:25, 154 | testBuildCacheNeverPrunesVolumesOrContainers, testVolumesNeverPrunedAndNewlyUnusedObjectsNotRemoved |
| X15 | Invalida el permiso individual al cambiar el bloqueo, el usuario o la copia | Cleanup.swift:1360, 1715, 1941 | testSharedLoginAndLateLockNeedIndividualClick |
| X16 | Registra la referencia y el repositorio antes de borrar y los consulta aunque desaparezca la sesión | CleanupBackups.swift:43, 70 y Cleanup.swift:464 | testRediscoveryAndLongRestore |
| X17 | Acota nombres en bytes y reserva espacio para sufijos de restauración | WorktreeCleanupCore.swift:3455 y CleanupBackups.swift:139 | testRediscoveryAndLongRestore |
| X18 | Conserva el registro si no puede demostrar que su índice coincide con HEAD | WorktreeCleanupCore.swift:3325 | testPruneRetainsOnlyIndex |
| X19 | Consulta atributos aun sin controlador y mantiene las modificaciones reales | WorktreeCleanupCore.swift:866 | testFilterAndLossNames, testGlobalLFSWithoutGitLFSOnlyAffectsPathsUsingTheDriver |
| X20 | Muestra rutas sin seguimiento, ignoradas y omitidas por tamaño, con el destino de cada grupo | Cleanup.swift:220, 874 | testFilterAndLossNames, testSnapshotOmitsHugeUntrackedFileAndWarnsBeforeDeletion |
| X21 | Permite marcar un inventario fallido, lo reintenta y conserva la copia si vuelve a fallar | Cleanup.swift:175, 192, 434, 2106 | testDefaultAndBulkDiagnostics, testFailedInventoryRetriedAndReported, testIgnoredTreeChecksNestedGitAndDoesNotFollowLinks |
| O1 | Inspecciona ejecutable, directorio, descriptores y regiones mapeadas | WorktreeProcessUsage.swift:125, 152 | testRunningBinaryBlocksDeletion, testMappedEditsDuringReviewAndPublication |
| O2 | Excluye de Seguros el uso incierto por otra sesión en ubicaciones compartidas. Exige clic individual y advierte al confirmar | WorktreeProcessUsage.swift:19, 171 y Cleanup.swift:35, 409, 1847 | testSharedLoginAndLateLockNeedIndividualClick |
| O3 | Deshabilita programas de firma, paginación, red, diferencias externas y conversiones en lecturas | WorktreeCleanupCore.swift:393, 3276 y CleanupBackups.swift:111 | testReadDoesNotRunGpg |
| O4 | Repite rev-list y fsck en la última barrera | WorktreeCleanupCore.swift:1796, 2145 | testMissingPublishedBlob, testPublishedSnapshotWithMissingHistoricalBlobKeepsCheckoutAndRegistration |
| O, archivos de Git y actividad | Admite FETCH_HEAD, ORIG_HEAD, AUTO_MERGE y plantillas. Conserva mensajes pendientes y evita comparar fechas muestreadas | WorktreeCleanupCore.swift:1705, 1911 | testKnownGitFilesAndSampledActivity, testPendingOperationHeadsSurviveWorktreeDeletionAndGC |
| O, rendimiento | Reutiliza un directorio de aislamiento por carpeta y las huellas en las comprobaciones de metadatos | CleanupFS.swift:297 y WorktreeCleanupCore.swift:2622, 3213 | testIsolatedUnlinkCost, testFirstRowWithLiveProcesses, testFullScanBudgetWithLargeIgnoredTrees |

### Verificación de la primera ronda en carpetas temporales

En la ejecución final, XCTest registró 435 pruebas, con una omitida y cero fallos. La primera fila con procesos reales apareció en 0,579 s. El análisis de dos worktrees temporales con 40.000 archivos ignorados tardó 0,394 s. El análisis opcional del directorio personal quedó desactivado.

La prueba de borrado usa 50 carpetas con 100 archivos de un byte cada una. Con Swift optimizado, Cala tardó 1,385 s frente a 0,412 s de FileManager en la primera pasada y 1,174 s frente a 0,376 s en la segunda. El coste fue de 3,36× y 3,12×. Queda pendiente el objetivo de 2×. La suite de depuración registró 1,204 s frente a 0,311 s. Cada archivo se mueve en exclusiva y se vuelve a leer antes de desvincularlo.

La prueba de uso incluye ahora el recorrido de regiones y compara su duración con el presupuesto de 2 s de la primera fila. La prueba de LFS espera hasta 30 s por operación con dos archivos de 100 MB. Mantiene las comprobaciones de contenido y de avisos.

## Límites que siguen vigentes

- **Último nombre.** Cala mueve la entrada a un directorio privado 0700 con `RENAME_EXCL`, comprueba el objeto trasladado y verifica identidad y versión antes de llamar a `unlinkat`. macOS no ofrece aquí una operación que condicione la retirada al inodo inspeccionado. Un proceso deliberadamente sincronizado con el mismo UID podría sustituir el nombre dentro del directorio privado entre el último `fstatat` y `unlinkat`. También existe una ventana entre la última comprobación y la retirada de directorios vacíos de aislamiento o temporales mediante `unlinkat` o `rmdir`. Esta carrera forzada queda fuera del modelo de amenaza. Las pruebas cubren el cambio antes del traslado y la colisión al restituir, no esa pausa forzada. Si no se puede restituir, se mantiene la entrada en `.cala-recovery-…` y se indica la ruta.
- **Escrituras.** La vista previa guarda nombres y versiones de las hojas agrupadas regenerables. Si los metadatos cambian, el usuario debe volver a revisar. Una segunda escritura en una página ya sucia de `MAP_SHARED` podría no cambiar los metadatos de inmediato. El proceso detectado aparece en uso. Si el usuario confirma esa fila, puede perder las escrituras posteriores a la confirmación. Leer los bytes aislados tampoco impide escribir tras la última lectura con un descriptor o mapeo ya abierto.
- **Inspección.** Los procesos de root y cuentas del sistema con UID inferior a 501 pueden ser invisibles para libproc, por ejemplo un proceso iniciado con sudo. También pueden ocultarse descriptores de servicios protegidos de macOS. Cala usa las rutas visibles y exceptúa la redacción individual de servicios verificados del sistema. Una cuenta de inicio de sesión inaccesible solo se admite con el aviso de uso compartido y la confirmación en Todos. Una captura no cubre procesos que empiezan después. En cachés se reutiliza la última consulta satisfactoria hasta 250 ms durante el recorrido.
- **Git.** La publicación, las referencias, los archivos y el registro no forman una transacción común. Tras la primera retirada y entre entradas de primer nivel se comprueba la disponibilidad de la copia. Dentro de un árbol grande se repite al llegar a la siguiente entrada transcurrido un segundo. Estas consultas detectan objetos ausentes, sin recalcular cada hash otra vez. Un fallo o una modificación entre controles puede afectar entradas ya retiradas. El borrado parcial conserva lo restante. El control físico sigue rechazando redirecciones y objetos de otro propietario, incluso en repositorios compartidos.
- **Alcance.** Las mediciones usan repositorios y carpetas temporales. Se simulan las cuentas para los casos de permisos. No se cambiaron propietarios reales, no se analizaron repositorios personales ni se abrió Cala.
