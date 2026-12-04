# Auditoría del runtime Node.js de BrewTUI-Bar

Fecha: 4 de diciembre de 2026. macOS, Apple Silicon. Versión del producto: 5.2.5.

## 1. Instrucciones y estado de los repositorios

Se leyeron `AGENTS.md` y `CLAUDE.md` de la app y de la CLI. El tap no contiene
esos archivos. Los tres repositorios trabajan en `main`; `git fetch origin`
confirmó sus respectivos `origin/main` antes de los commits locales.

| Repositorio | Ruta | HEAD inicial |
| --- | --- | --- |
| App | `/Volumes/SSD/xCode_Projects/BrewTUI-Bar` | `0ef7482` |
| CLI | `/Volumes/SSD/Projects/BrewTUI-Bar` | `d53e908` |
| Tap oficial | `/opt/homebrew/Library/Taps/molinesdesigns/homebrew-tap` | `e211257` |

El remoto real de la CLI es `MoLinesDesigns/BrewTUI`; el de la app es
`MoLinesDesigns/BrewTUI-Bar`. La metadata npm conserva la URL comercial.
CLI y tap estaban limpios. Se preservaron exactamente los cambios previos de
Xcode de la app y sus archivos sin seguimiento (`AGENTS.md` y `.serena/`).

## 2. Package.json, transitivas, módulos nativos y CI/CD

La app Swift no contiene dependencias npm de producción: su `package.json`
privado lleva la versión y los comandos de desarrollo/publicación.

La CLI declara `engines.node: >=22` y genera ESM con target `node22`. Se conservan:
son un mínimo de compatibilidad y sintaxis, no una dependencia de `node@22`.
Las dependencias directas son `@inkjs/ui 2.0.0`, `ink 7.1.1`, `react 19.2.8` y
`zustand 5.0.14`. Todos los rangos `engines.node` del lockfile admiten 24.21.0 y
26.14.0. No se actualizaron versiones de paquetes ni el lockfile.

No se encontraron archivos `.node` ni `binding.gyp` en la instalación Homebrew
de producción. Yoga utiliza WebAssembly. El árbol de desarrollo incluye binarios
nativos de Rollup, Rolldown, Lightning CSS y el opcional `fsevents`; esbuild
incluye su ejecutable nativo. Las instalaciones limpias y las pruebas de ambos
runtimes ejercitaron las herramientas usadas en validate.

Se sustituyó Node 22 por una matriz 24/26 en el job de la CLI. Actions sigue
siendo exclusivamente manual y no se ejecutó: las instrucciones locales indican
que la cuenta está bloqueada por facturación. El job histórico `brewbar` de ese
workflow todavía apunta a `menubar/`, que ya no existe en la CLI. La app tiene su
workflow separado. Ese problema preexistente queda registrado, sin ampliar esta
corrección a la reorganización de CI.

La instalación limpia destapó `MODULE_NOT_FOUND` en ambos runtimes: `postinstall`
apuntaba a `build/postinstall.js` antes del primer build. Ahora llama a
`bin/postinstall.js`, que carga el instalador compilado únicamente para
instalaciones globales en macOS. Tres tests comprueban la instalación local sin
build, la local con build y la llamada al instalador global. `npm pack --dry-run
--ignore-scripts --json` confirmó que el paquete incluye ambas entradas y el
bundle compilado. No se publicó ese cambio.

Las referencias históricas a Node 22 en informes y changelogs se conservaron.

## 3. Compatibilidad con Node.js 24 y 26

Se copiaron los archivos fuente a dos directorios temporales independientes,
con `node_modules` independientes y sin los bundles ignorados del checkout.

| Comprobación | Node 24.21.0 | Node 26.14.0 |
| --- | --- | --- |
| `npm ci --engine-strict --no-audit --fund=false` | PASS | PASS |
| `npm run validate` | PASS | PASS |
| Vitest con cobertura | 531 tests, 73 archivos | 531 tests, 73 archivos |
| TypeScript, build y ESLint | PASS | PASS |
| Tests de sincronización del tap | 6/6 | 6/6 |
| CLI publicada: `--version` y `status` | PASS | PASS |
| TUI publicada en PTY, render e interacción; salida con `q` | exit 0 | exit 0 |

Cobertura en ambos runtimes: statements 62,52 %, branches 45,52 %, functions
64,17 %, lines 64,40 %; cumple los umbrales existentes. Node 24 se invocó por su
ruta absoluta de NVM solamente como runtime de pruebas. La instalación Homebrew
utiliza Node 26.14.0_1 y no necesita NVM.

## 4. Elección entre node@24 y node

Se eligió `depends_on "node"`. Homebrew recomienda esa declaración para
aplicaciones compatibles con el runtime actual y reserva las fórmulas Node
versionadas para requisitos documentados de upstream. No se encontró una
restricción que justifique `node@24`, y las pruebas acreditan el runtime actual.

Esto evita instalar otro runtime y repetir una migración por obsolescencia de
una fórmula versionada. El trade-off es que Homebrew podrá avanzar de major:
la matriz de pruebas y el test funcional de la fórmula deben acompañar esos
cambios. No equivale a certificar versiones futuras de Node.

Fuentes oficiales:

- [Homebrew: Node.js en Language-Specific Formulae](https://docs.brew.sh/Language-Specific-Formulae#nodejs)
- [Homebrew: Formulae Versions](https://docs.brew.sh/Versions)
- [Homebrew: revision](https://docs.brew.sh/rubydoc/Formula#revision-class_method)

## 5. Fórmula, revisión y mecanismos de publicación

La fórmula conserva la URL y SHA-256 publicados de 5.2.5 y añade `revision 1`:
cambia el empaquetado y el intérprete instalado, sin una nueva versión upstream.
Utiliza `Language::Node::Shebang` para fijar el intérprete a
`/opt/homebrew/opt/node/bin/node` (el prefijo se resuelve por Homebrew).

El test de la fórmula comprueba la versión y un `status` funcional con
`PATH=/usr/bin:/bin:/usr/sbin:/sbin` y un HOME temporal de Homebrew.

`scripts/version-sync.mjs` conserva la revisión al resincronizar 5.2.5 y la
elimina al cambiar de versión upstream. Rechaza plantillas que reintroduzcan
una dependencia Node versionada antes de escribir en el tap. `brewpublish.sh`
de la CLI delega en este mecanismo y no contiene otra plantilla de la fórmula.

Se ejecutaron realmente `sync-tap`, `check --tap` y `status`; descargaron y
comprobaron los artefactos publicados, preservaron `revision 1` y confirmaron
los seis puntos de versión en 5.2.5. El cask no tuvo cambios en su fuente.
No se ejecutaron publish, push, tags, releases ni workflows remotos.

## 6. CLI y aplicación macOS sin PATH de NVM

Antes de la corrección `node@22` ya estaba ausente, pero la CLI instalada tenía
`#!/opt/homebrew/opt/node@22/bin/node`; incluso `--version` fallaba al arrancar.
Después de reinstalar la fórmula como 5.2.5_1, `env -i` con PATH de sistema
ejecutó `--version` (5.2.5) y `status` (Free) correctamente.

Se abrió `/Applications/BrewTUI-Bar.app` desde Finder. Se comprobó el proceso
real: PATH `/usr/bin:/bin:/usr/sbin:/sbin`, sin variables `NVM_*`. La interfaz
mostró la app 5.2.5, la CLI 5.2.5 en Ajustes y una verificación de paquetes
completada; se mostraron capturas durante la sesión. No se modificó código
Swift ni se sustituyó la app instalada por el build de depuración.

La UI también mostró una licencia Pro expirada y un error de `openvpn`; no son
fallos de Node. No se alteró la licencia ni ese servicio.

## 7. Build, audit, test y reinstalación controlada

- App: `npm run build -- -derivedDataPath <auditoría>/DerivedData` produjo
  `** BUILD SUCCEEDED **`.
- App: `npm run test -- -derivedDataPath <auditoría>/DerivedData` produjo
  `** TEST SUCCEEDED **`: 166 tests en 36 suites.
- `brew style Formula/brewtui-bar.rb`: 1 archivo, sin infracciones.
- `brew audit --strict --online --formula molinesdesigns/tap/brewtui-bar`: exit 0.
- `brew reinstall --formula --no-ask molinesdesigns/tap/brewtui-bar`: exit 0,
  instalación 5.2.5_1.
- `brew test --verbose molinesdesigns/tap/brewtui-bar`: exit 0, incluyendo el
  PATH reducido y `status`.
- `brew linkage --test molinesdesigns/tap/brewtui-bar`: exit 0.
- `brew reinstall --cask --no-ask molinesdesigns/tap/brewtui-bar`: exit 0, misma
  app 5.2.5 y mismo SHA-256 publicado, sin zap de preferencias.
- `codesign --verify --deep --strict /Applications/BrewTUI-Bar.app`: exit 0.

Se desactivaron auto-update, cleanup y la reinstalación automática de otros
dependientes durante las reinstalaciones, para limitar la operación a este
producto. Después se comprobaron globalmente las dependencias ausentes.
Se conservaron copias previas del keg, la app, el recibo del cask y ICU.

El recibo del cask conservaba las transitivas antiguas `node@22`/`icu4c@78` y
producía avisos de `brew doctor` incluso después de corregir la fórmula.
Reinstalar el cask renovó el recibo a `node`/`icu4c@79`. No se editaron recibos
manualmente. Su postflight emitió un error transitorio de LaunchServices
`-10810`; una apertura posterior mediante `open` funcionó. No se atribuye ese
fallo de relanzamiento al runtime ni se considera corregido su origen.

Un primer harness PTY propio no cerró correctamente el proceso y no se cuenta
como prueba superada. Se sustituyó por el PTY del ejecutor: la CLI renderizó,
respondió a las teclas y terminó con exit 0 bajo ambos runtimes.

## 8. Retirada de node@22 e icu4c@78

`node@22` no estaba instalado al empezar: no se reinstaló ni hubo nada que
desinstalar. Se eliminó su requisito de la fórmula y del recibo del cask.

Tras reinstalar la fórmula, `brew uses --installed --recursive --include-build
--include-optional` no devolvió dependientes para ninguno de los dos paquetes.
Se examinaron todos los recibos de fórmulas instaladas y `brew linkage
--reverse`: ICU 78 solo tenía enlaces internos de sus propios ejecutables.

Se verificó un backup de ICU (594 entradas) y se ejecutó `brew uninstall
--formula icu4c@78`, exit 0, sin `--force` ni `--ignore-dependencies`.
Se retiraron 87,5 MB. Se conservó `icu4c@79 79.1`, usado por Node 26.

## 9. brew doctor y advertencias restantes

`brew missing` global termina con exit 0, sin dependencias ausentes.
`brew doctor` con `/opt/homebrew/bin:/opt/homebrew/sbin` antes de las rutas del
sistema termina con exit 0: `Your system is ready to brew.`

Con el PATH heredado del proceso Codex queda únicamente el aviso
`/usr/bin occurs before /opt/homebrew/bin in your PATH` (exit 1). No se editaron
los archivos de inicio del shell ni la configuración NVM del usuario.

`npm audit` del lockfile de la CLI devuelve 15 avisos: 11 moderados, 3 altos y
1 crítico. `npm audit --omit=dev` devuelve 1 alto en `ws`; los demás 14 son de
desarrollo. El árbol de Homebrew instalado resuelve `ws 8.23.1`, mientras que
el lockfile fija 8.21.1. Esto no es una certificación de ausencia de
vulnerabilidades en el bundle publicado. Las actualizaciones de ese árbol
quedan fuera de esta migración de runtime y no se aplicó `npm audit fix`.

La publicación del tap y de los cambios fuente queda pendiente de autorización.
La corrección está aplicada y probada localmente; el tap remoto sigue en su
commit anterior.

Logs y backups de esta ejecución:
`/Users/molinesmac/auditorias/BrewTUI-Bar/2026-12-04-node-runtime/`.
