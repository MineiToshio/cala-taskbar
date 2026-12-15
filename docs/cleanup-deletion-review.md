# Borrado permanente de Cala

X identifica la revisión de Codex y O la de Opus. Las rutas de implementación parten de `Sources/Cala/`. Las pruebas están en `Tests/CalaTests/`. Las reproducciones usan repositorios, archivos y herramientas de prueba temporales.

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

## Verificación en carpetas temporales

En la ejecución final, XCTest registró 435 pruebas, con una omitida y cero fallos. La primera fila con procesos reales apareció en 0,579 s. El análisis de dos worktrees temporales con 40.000 archivos ignorados tardó 0,394 s. El análisis opcional del directorio personal quedó desactivado.

La prueba de borrado usa 50 carpetas con 100 archivos de un byte cada una. Con Swift optimizado, Cala tardó 1,385 s frente a 0,412 s de FileManager en la primera pasada y 1,174 s frente a 0,376 s en la segunda. El coste fue de 3,36× y 3,12×. Queda pendiente el objetivo de 2×. La suite de depuración registró 1,204 s frente a 0,311 s. Cada archivo se mueve en exclusiva y se vuelve a leer antes de desvincularlo.

La prueba de uso incluye ahora el recorrido de regiones y compara su duración con el presupuesto de 2 s de la primera fila. La prueba de LFS espera hasta 30 s por operación con dos archivos de 100 MB. Mantiene las comprobaciones de contenido y de avisos.

## Límites que siguen vigentes

- macOS permite escribir con un descriptor abierto o una región compartida después de la última lectura. La inspección de procesos y la comprobación de bytes reducen esa ventana. No bloquean un escritor que empiece después ni garantizan detectar una escritura posterior al último hash.
- La comprobación final de identidad y `unlinkat` son llamadas distintas. Un proceso con el mismo UID y acceso al directorio privado aún podría cambiar el nombre entre ellas. Si fracasa la restitución por colisión, Cala conserva el elemento en `.cala-recovery-…` e indica la ruta. Una interrupción puede dejar parte de la carpeta borrada.
- Git no mantiene una transacción común entre el almacén, el registro y el sistema de archivos. Una manipulación de referencias u objetos posterior a la barrera o un bloqueo posterior al último control de una entrada puede afectar esa entrada. Un almacén con objetos corruptos ajenos a la copia también puede hacer fallar la comprobación completa.
- La detección de uso depende de lo que publica libproc. Algunos servicios protegidos de macOS ocultan descriptores individuales. Se registra esa restricción y se comprueban las demás rutas disponibles. La prueba de otra sesión simula el estado de uso desconocido. Las pruebas de propiedad cubren rutas ausentes y redirigidas sin alterar permisos de cuentas reales.
- Las mediciones usan carpetas temporales. No se escanearon repositorios personales ni se abrió Cala.
