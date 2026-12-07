# CLAUDE.md — keyforge-protocol

## Objetivo
Definir el **contrato** que comparten todos los componentes de KeyForge (daemon, GUI, plugins): mensajes JSON sobre WebSocket descritos como **JSON Schema**.

Este repo es la fuente única de verdad de los tipos. Los demás repos consumen los **tipos generados** (Go, TS y Python) desde acá.

## Scope
- Definir schemas JSON de los mensajes y tipos compartidos.
- Generar tipos Go, TypeScript y Python automáticamente vía `make generate`.
- Proveer ejemplos validables.
- **NO contiene lógica de runtime, validación ni transporte** — solo el contrato.

## Layout
```
schemas/
  common.schema.json           → tipos compartidos (Device, InputEvent, Action, Binding, DeviceID, ...)
  envelope.schema.json         → Request, Response, Event (frame de WebSocket)
  methods/                     → un schema por método (params + result)
  events/                      → un schema por evento server→client (data)
examples/                      → frames de ejemplo válidos contra los schemas
  files/                       → formatos de archivo on-disk (ej: plugin_manifest.json), validados contra el `$def` de common con el mismo nombre en PascalCase
go/                            → submódulo Go publicado (CHECKED IN): module github.com/JoniDG/keyforge-protocol/go, tipos en protocol/types.go
ts/                            → npm package publicado (CHECKED IN): @jdg-keyforge/protocol; src/ generado, dist/ gitignored
py/                            → paquete PyPI publicado (CHECKED IN): jdg-keyforge-protocol (import keyforge_protocol)
  pyproject.toml               → backend uv_build, config de mypy, grupo dev (datamodel-codegen + mypy + pip-audit)
  uv.lock                      → lock del grupo dev (no se publica; lo audita make audit)
  src/keyforge_protocol/       → TypedDicts generados + barrel + _json.py + py.typed
  tests/test_contract.py       → literales tipados == ejemplos de examples/ (mypy --strict + unittest)
scripts/py_postprocess.py      → post-proceso del output de datamodel-codegen
scripts/publish_check.sh       → chequeo previo de make publish-npm / publish-py
Makefile                       → tools, audit, generate, build-ts, check-py, build-py, validate, clean, publish-npm, publish-py
```

## Envelope (wire protocol — DECIDIDO 2026-05-04)

Todo frame WebSocket es uno de **tres shapes** discriminados por `type`, definidos en `schemas/envelope.schema.json`:

```json
{ "type": "request",  "id": "<uuid>", "method": "list_devices", "params": {} }
{ "type": "response", "id": "<uuid>", "ok": true,  "data": { ... } }
{ "type": "response", "id": "<uuid>", "ok": false, "error": { "code": "NOT_FOUND", "message": "..." } }
{ "type": "event", "name": "input", "data": { ... } }
```

- Request: client → server, correlacionado por `id`. Response: server → client, discriminada por `ok`. Event: server → client, sin correlación.
- `id` es **string** (UUID v4 / nanoid generado por el cliente), así los plugins re-emiten requests sin colisión.
- `method` y `event.name` en **snake_case**, sin prefijo `c2s_`/`s2c_` (el `type` ya implica dirección).
- `additionalProperties: false` en envelope, `params`, `data`, `error`.
- `envelope.schema.json` define `params`/`data` como `object` abierto; `methods/` y `events/` definen el contenido. Validación en runtime en dos pasos (envelope → contenido según `method`/`name`).

### Versionado: handshake `hello` / `welcome`

Primer mensaje del cliente al conectar: request `hello` con `protocol_version`. El server responde `welcome` (response.ok=true) o cierra con error. Después del handshake los frames **no llevan versión**: el contrato queda fijo para la sesión.

```json
{ "type": "request", "id": "1", "method": "hello", "params": { "protocol_version": "1", "client": { "name": "keyforge-desktop", "version": "0.1.0" } } }
{ "type": "response", "id": "1", "ok": true, "data": { "server": { "name": "keyforged", "version": "0.1.0" }, "protocol_version": "1" } }
```

## Convenciones de schemas

- **Un schema por método** en `schemas/methods/<name>.schema.json` (objeto con `params` y `result`). **Un schema por evento** en `schemas/events/<name>.schema.json` (solo `data`).
- Tipos compartidos en `common.schema.json`, referenciados con `$ref`. Un tipo que usa **un solo** método/evento puede vivir como `$defs` local (ej: `ActionDescriptor` en `list_actions`); se promueve a `common` cuando lo necesita un segundo schema. Los tres generadores resuelven `$defs` locales sin problema.
- `$id` único por schema, con path alineado al filesystem (`https://keyforge.dev/schemas/v1/methods/list_devices.schema.json`), así los `$ref` relativos resuelven igual para `ajv` (por `$id`) y para `go-jsonschema` (por path). Cross-file `$ref` con **paths relativos** (`../common.schema.json#/$defs/...`).
- Toda propiedad `required` declarada explícitamente. **Nunca** `additionalProperties: true`.
- Versionar vía `$id` (`/v1/`). Bumpear major al romper compatibilidad; el cliente lo señala en el `hello`.
- **Params de acciones built-in:** `Action.params` es `object` abierto; los params concretos viven como `$defs` `<Type>ActionParams` en `common` y el daemon valida contra el que corresponde al `type` (two-step, como envelope→método). El schema no discrimina por `type`; las reglas semánticas (anidamiento de `macro`/`toggle`/`if`, etc.) las aplica `keyforge-core`.
- **`description` vs `$comment`:** lo que tiene que saber quien consume el tipo va en `description` (llega a los tipos generados de Go/TS/Python). El porqué interno, alternativas descartadas, decisiones del owner y fechas van en `$comment`, que no se genera.
- **Enums:** sumar un valor rompe a un consumidor Go viejo (su `UnmarshalJSON` rechaza valores desconocidos y falla la respuesta entera). Por eso los valores previsibles entran todos de entrada; si se suma uno después, se documenta el costo en el `$comment`.
- **Patterns en RE2:** el Go generado ignora el error de `regexp.MatchString`, así que un patrón inválido rechaza todo en silencio. Nada de lookaheads.
- Reglas que los generadores ignoran (`if/then`, `dependentRequired`, `uniqueItems` en Go) las valida `keyforge-core`, y así queda escrito en la `description`.
- **Gotchas de generadores:** un `$ref` con `description` al lado hace que `json2ts` emita un alias duplicado (`Color1`): para `$def`s compartidos la descripción va en el `$def`. El orden de `go-jsonschema` (métodos y eventos antes que `common`) está explicado en el `Makefile`.
- Los códigos de error los define `keyforge-core` como sentinels. Salvo los genéricos del envelope y del handshake (`FORBIDDEN`, `UNSUPPORTED_PROTOCOL_VERSION`), el schema solo nombra los que core ya emite y desktop mapea (`PROFILE_NOT_FOUND`, `PLUGIN_NOT_FOUND`).

## Dónde está el detalle (regla dura)

Este archivo tiene solo lo transversal. **Las decisiones y el porqué de cada tema viven en el schema que lo define**, en inglés: el contrato en `description` y el porqué + fecha en `$comment`. Antes de tocar un tema, leé su schema. Una decisión nueva se documenta en el schema en el mismo PR; acá solo se agrega si cambia una regla que cruza schemas (y si se suma un tema, su fila en esta tabla).

| Tema | Dónde |
| --- | --- |
| Manifest y paquete `.keyforgeplugin`, ids reverse-DNS, `entrypoint` por OS, paths | `common`: `PluginManifest`, `PluginID`, `PluginCommand`, `PluginAction` |
| Runtime de plugins: lanzamiento, token, allowlist, `FORBIDDEN`, cleanup | `common#/$defs/PluginLaunchInfo`, `methods/hello`, `events/action_invoked` |
| Instalación de plugins (inspect/install/list/uninstall/restart), estados | `methods/{inspect,install,uninstall,restart}_plugin`, `methods/list_plugins`, `common#/$defs/InstalledPlugin` |
| Colores / RGB | `common`: `Color`, `InputColor`, `Input.rgb`/`color`, `Profile.colors`, `ExportedProfile.colors`; `methods/set_input_color` |
| Acción `set_color` | `common#/$defs/SetColorActionParams` |
| Acciones `macro` / `toggle` / `delay` / `send_keys` / `launch_app` / `open_url` | `common`: `<Type>ActionParams` |
| Tipos de `ParamSpec` (`boolean`, `color`, `input`, `profile`, `path`) y su costo de compatibilidad | `common#/$defs/ParamSpec` (+ `InputFilter`, `PathKind`) |
| Categorías de acciones | `methods/list_actions` (`ActionDescriptor.category`) |
| Perfiles: orden, borrar/duplicar/importar, limpieza de `switch_profile` | `methods/{list,delete,duplicate,import}_profile`, `methods/set_binding`, `common#/$defs/SwitchProfileActionParams` |
| Variables y condicionales (`set_variable`, `if`) | `common`: `VariableName`, `VariableValue`, `SetVariableActionParams`, `VariableCondition`, `IfActionParams` |
| Layout, labels y rotación de dispositivos, `Device.connected` | `common`: `InputLayout`, `Input.label`, `DeviceRotation`, `Device`; `methods/set_device_rotation` |
| Auto-switch: reglas por flanco, perfil base (`keep`/`restore`), KeyForge ignorado | `common`: `AutoSwitchRule`, `AutoSwitchUnmatched`; `methods/{get,set}_auto_switch`, `events/active_profile_changed` |
| App al frente | `methods/get_frontmost_app` |
| Permisos de macOS (Input Monitoring, Accessibility) | `methods/get_daemon_status` |
| Apagado del daemon | `events/daemon_stopping` |
| Paquete Python: generador, post-proceso, barrel, gotchas | cabecera de `scripts/py_postprocess.py` (+ `Makefile`) |
| Chequeos previos al publish | cabecera de `scripts/publish_check.sh` |

## Tipos Python

Mismo modelo que `ts/`: checked in, solo tipos, versión alineada con Go/TS, tag `py/vX.Y.Z`. Python 3.15 y tooling con `uv`. El porqué y los gotchas están en `scripts/py_postprocess.py`.

- **CI:** `make generate` + chequeo de drift (`git status --porcelain`, que también ve archivos nuevos) + `make check-py` + `make build-py`. Si CI falla en Python, casi siempre se arregla con `make generate-py` + commitear `py/src/`; si el error viene del script, se toca `scripts/py_postprocess.py`, nunca `py/src/`.
- **El owner sabe poco Python:** al tocar `py/` o el script, explicar en términos de TS/Go. Equivalencias: `TypedDict` ≈ `interface` de TS (solo tipos, en runtime es un `dict` y no valida nada); `mypy` ≈ `tsc --noEmit`; `uv` ≈ `npm` + `nvm` y `uvx` ≈ `npx`; `pyproject.toml` ≈ `package.json`; PyPI ≈ npm registry; `py.typed` = marca que le dice a mypy que el paquete trae tipos.

## Comandos

```bash
make tools       # instala la cadena de generación fijada (go-jsonschema, devDeps de ts/, grupo dev de py/)
make audit       # govulncheck (go/) + npm audit (ts/, falla con high/critical) + pip-audit (py/, falla con cualquier advisory)
make generate    # genera tipos Go (go/protocol/), TS (ts/src/) y Python (py/src/) desde schemas/
make build-ts    # cd ts && npm ci && tsc → ts/dist/ (.d.ts + .js)
make check-py    # mypy --strict + test de contrato del paquete Python
make build-py    # uv build → py/dist/ (sdist + wheel)
make validate    # valida examples/ contra sus schemas (incluye validate-files:
                 # examples/files/<snake>.json contra common#/$defs/<Pascal>)
make clean       # borra ts/dist/ y py/dist/
make publish-npm # publica en npm (solo desde main limpio con el tag ts/vX.Y.Z pusheado; lo corre el owner)
make publish-py  # rebuildea y publica en PyPI (mismo chequeo con py/vX.Y.Z; lo corre el owner)
```

**Herramientas requeridas:** Go, Node y [uv](https://docs.astral.sh/uv/); el resto lo instala `make tools` con versiones fijas: `json2ts` y `ajv` son devDependencies exactas de `ts/` (lockfile), `datamodel-codegen`, `mypy` y `pip-audit` van en el grupo `dev` de `py/` (`uv.lock`) y `go-jsonschema` está fijado en `GO_JSONSCHEMA_VERSION` del `Makefile` (no como `tool` en `go/go.mod`: le sumaría un `require` a los consumidores). Dependabot sube las de `ts/` y `py/`; `go-jsonschema` se sube a mano. Si un bump cambia el output, se regenera en ese mismo PR. Después de un pull que las bumpee, `make tools`. `ajv-cli` 5.0.0 está sin mantener: `ts/package.json` overridea `fast-json-patch` y `glob` a versiones sin advisories (solo usa `compare`, `sync` y `hasMagic`, sin cambios de API); Dependabot no toca esos `overrides`, así que un advisory nuevo ahí se resuelve a mano. El job `audit` escanea la stdlib de la Go del `go.mod` (1.24, sin soporte): si una vulnerabilidad pasa a ser alcanzable, el fix es subir esa directiva, que afecta a los consumidores.

## Para Claude — cómo ayudarme acá

- **Cuando cree o modifique un schema:** correr `make generate` y verificar que `make validate` pasa. Commitear el diff resultante en `go/protocol/`, `ts/src/` **y** `py/src/`, si no el drift check de CI falla.
- **Cuando agregue un mensaje nuevo:** crear también un `examples/<nombre>.json` que sirva de smoke test.
- **Cuando agregues/cambies un método o evento:** correr también `make build-ts` para verificar que el barrel auto-generado (`ts/src/index.ts`) sigue compilando con el nuevo `Method*`/`Event*`.
- **Nunca** modificar archivos en `ts/src/`, `go/protocol/` ni `py/src/` a mano: son auto-generados (excepciones hand-maintained: `ts/package.json`, `ts/tsconfig.json`, `ts/README.md`, `ts/LICENSE`, `py/pyproject.toml`, `py/README.md`, `py/LICENSE` y `py/tests/`). Un cambio en el output de Python va en `scripts/py_postprocess.py`.
- **Cambiar una `description` cambia los paquetes publicados** (comentarios de los tipos); un `$comment` no. Revisar el diff generado antes de commitear.
- **Cambios breaking** en un schema: bumpear el `$id` a una versión nueva, no romper la actual sin avisar.
- **Al bumpear versión:** subir juntas `ts/package.json` (+ lock) y `py/pyproject.toml`.
- **Flujo de cierre tras el merge (orden estricto).** Este repo publica a npm y a PyPI. Cuando el owner confirme que el PR fue mergeado:
  1. Limpieza post-merge de la rama (`git checkout main && git pull --prune` + `git branch -d/-D <rama>`).
  2. Crear y pushear los tags anotados `go/vX.Y.Z`, `ts/vX.Y.Z` y `py/vX.Y.Z` sobre el commit de merge.
  3. **Esperar a que el owner publique** en npm y en PyPI, **siempre con los targets del `Makefile`** y desde la ruta absoluta del repo: `cd /Users/jonidg/proyectos/keyforge/keyforge-protocol && git checkout main && git pull && make publish-npm` (login interactivo) y `... && make publish-py` (con su token); nunca `npm publish`/`uv publish` a mano. Los dos targets corren `scripts/publish_check.sh` (qué chequea, en el script; el porqué, en su cabecera). Ningún registry está autenticado en esta sesión; ofrecer `npm pack --dry-run` / `uv build` para verificar los paquetes, pero **no** dar por cerrada la unidad hasta que el owner confirme los publish.
  4. **Recién después del publish confirmado**, actualizar `KEYFORGE-PLAN.md` (fila de `keyforge-protocol`, checkboxes de la fase, Work log con fecha, cabecera). Antes del publish corrompe el estado: deja registrada una versión que todavía no existe en el registry.
  **Versionado alineado (regla dura, decisión del owner 2026-11-06):** toda versión sale en los tres a la vez (tag `go/`, npm y PyPI) con el mismo número, aunque uno de los paquetes no cambie. Nunca saltear un registry. Única excepción histórica: la 0.22.0 no está en npm (se publicó la 0.23.0 por error desde la rama siguiente y el owner decidió no rellenarla).

## Reglas duras

- 👤 **Identidad del owner:**
  - LICENSE / copyright / contacto público: **Jonathan Daniel Gomez** / `jonathan.d.gomez98@gmail.com`
  - Commits / GitHub: **JoniDG** / `jonathan.d.gomez98+github@gmail.com`
- 🚨 **Antes de cada commit y push:** verificar `git config user.name` = `JoniDG` y `git config user.email` = `jonathan.d.gomez98+github@gmail.com`.
- ❌ **NO commitees** archivos en `ts/dist/`, `ts/node_modules/`, `py/dist/` ni cachés de Python — están en `.gitignore`.
- ❌ **NO uses** `additionalProperties: true` en schemas — debilita el contrato.
- ✅ Cada cambio de schema requiere ejemplo en `examples/`.
- 📏 Este archivo no pasa de **~25k caracteres** (`wc -c`). Si un cambio lo supera, el detalle se mueve al schema que corresponda en el mismo PR.

## Referencias

- Contexto general del proyecto: [`../CLAUDE.md`](../CLAUDE.md)
- JSON Schema spec (Draft 2020-12): https://json-schema.org/specification.html
