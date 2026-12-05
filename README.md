# ravn-wt (`ravn-git-bare-clone`)

Launcher y runtime modular de clonación bare y gestión de worktrees para Arch Linux (Arquetipo A).

## Características

- **Clonación bare y worktrees automáticos:** Clona repositorios remotos en `$BARE_HOME/<repo>.git` y genera worktrees con upstream tracking para todas las ramas remotas (incluida la rama default, e.g. `master` o `main`) en `$WORKTREES_HOME/<repo>/<branch>`.
- **Auto-detección de Home Repo:** Si `BARE_HOME` y `WORKTREES_HOME` no están definidos en el entorno y existe `proyecto.yml` en el directorio actual o en algún padre (`$hr_root`), usa `$hr_root/.bares` y `$hr_root/repos`; fuera de un Home Repo mantiene `/z/bare` y `/z/repos`. Se puede sobreescribir por CLI con `-b, --bare-dir` y `-w, --worktrees-dir`.
- **Módulos create e issue:** Permite crear nuevos worktrees vinculados a ramas o issues de GitHub con tracking upstream.
- **Sincronización idempotente con poda segura:** Al re-ejecutar sobre repositorios existentes (`clone` o `sync`), actualiza referencias remotas (`git fetch --prune origin`), poda por defecto worktrees y ramas locales huérfanas (`[gone]`) limpias respetando guardas de seguridad (`dirty`, `locked`, `current-dir`), y crea worktrees únicamente para las ramas remotas faltantes. Se puede desactivar la poda con `--no-prune`.
- **Soporte de lotes:** Permite clonar múltiples repositorios organizados en grupos mediante `--group <ruta> <repos...>`.
- **Completions y compatibilidad:** Autocompletado para bash y zsh; provee comandos de compatibilidad `git-bare-clone`, `git-create-worktree` y `git-issue-worktree`.
- **Arquitectura modular (Arquetipo A):** Estructura inspirada en `git-setup` con catálogo TSV de comandos (`runtime/commands.tsv`), despacho dinámico (`runtime/lib/dispatch.sh`), librerías compartidas y scripts autónomos en `runtime/scripts/`.

## Estructura del Repositorio

```text
├── Makefile
├── ravn-wt                       # Launcher raíz ejecutable
├── bin/                          # Wrappers de compatibilidad
│   ├── git-bare-clone
│   ├── git-create-worktree
│   └── git-issue-worktree
├── runtime/
│   ├── commands.tsv              # Catálogo de comandos y alias
│   ├── completion/               # Scripts de autocompletado
│   │   ├── _git-bare-clone       # Completions para Zsh
│   │   └── git-bare-clone.bash   # Completions para Bash
│   ├── helper/
│   │   └── set_variable.sh       # Variables de entorno y rutas base
│   ├── lib/
│   │   ├── command_catalog.sh    # Parser del catálogo de comandos
│   │   ├── command_interface.sh  # Validación de argumentos y opciones
│   │   ├── dispatch.sh           # Despachador hacia scripts ejecutables
│   │   ├── global_fn.sh          # Librería global de utilidades (100644)
│   │   ├── lifecycle.sh          # Captura de señales y cleanup
│   │   ├── presentation.sh       # Formateo de terminal y presentación
│   │   ├── prune.sh              # Poda segura de worktrees y ramas huérfanas
│   │   └── rename_migrate.sh     # Migración segura bare/worktrees tras rename remoto
│   └── scripts/
│       ├── clone                 # Implementación del comando clone
│       ├── create                # Implementación del comando create
│       ├── help                  # Implementación del comando help
│       ├── issue                 # Implementación del comando issue
│       └── sync                  # Implementación del comando sync
└── tests/
    ├── run.sh                    # Runner de pruebas
    ├── test-completion.sh
    ├── test-git-bare-clone-batch.sh
    ├── test-git-bare-clone-defaults.sh
    ├── test-git-bare-clone-heal-stale-root.sh
    ├── test-git-bare-clone-prune.sh
    ├── test-git-bare-clone-rename-migrate.sh
    ├── test-git-bare-clone-sync.sh
    ├── test-git-worktree-base.sh
    ├── test-git-worktree-parallel.sh
    └── test-set-variable.sh
```

## Uso

### Modo Interactivo

Ejecutá el launcher sin argumentos para abrir el menú interactivo:

```bash
ravn-wt
```

### Comandos Directos

```bash
# Clonar repositorio individual
ravn-wt clone git@github.com:user/repo.git
ravn-wt clone robert-flo/alpha

# Clonar con directorios personalizados de bare y worktrees
ravn-wt clone -b /ruta/bare -w /ruta/custom user/repo

# Clonar lotes de repositorios por grupo
ravn-wt clone \
  --group /z/repos/core org/api org/web \
  --group /z/repos/tools org/cli

# Sincronizar ramas remotas faltantes y podar worktrees/ramas huérfanas limpias
ravn-wt sync org/repo

# Sincronizar sin podar worktrees ni ramas huérfanas (single-repo o --group)
ravn-wt sync --no-prune org/repo
ravn-wt clone --no-prune --group /z/repos/core org/api org/web

# Crear un worktree nuevo con tracking upstream
ravn-wt create nueva-feature

# Crear un worktree vinculado a un issue de GitHub
ravn-wt issue 42 fix-login

# Ver ayuda
ravn-wt help
ravn-wt clone -h
```

### Poda automática al sincronizar

Al sincronizar un repositorio existente (`ravn-wt sync` o `ravn-wt clone`), `ravn-wt` ejecuta `git fetch --prune origin` y, por defecto, elimina los worktrees y ramas locales cuyo upstream `origin/*` ya no existe (`[gone]`), además de limpiar directorios padre vacíos dentro de `$WORKTREES_HOME/<repo>`.

- **Guardas de seguridad:** nunca elimina un worktree si está `dirty` (cambios sin commitear o archivos untracked), `locked` (`git worktree lock`), si contiene el directorio de trabajo actual (`current-dir`), si vive fuera de `$WORKTREES_HOME/<repo>`, si la rama es puramente local (sin upstream en `origin/*`) o si es la rama por defecto (`origin/HEAD`). Los casos omitidos se reportan con una advertencia visible.
- **Por qué se borran ramas `[gone]` limpias con `git branch -D`:** los PRs mergeados con *squash-merge* generan un commit nuevo en la rama base, por lo que el tip original de la rama no es ancestro en la historia de Git y `git branch -d` rechazaría borrarla aunque ya fue integrada y eliminada en `origin`.
- **Desactivar la poda (`--no-prune`):** pasar `--no-prune` a `ravn-wt sync` o `ravn-wt clone` (tanto en modo individual como en lotes `--group`) omite la eliminación de worktrees y ramas locales huérfanas, manteniendo `git fetch --prune origin` y la creación de worktrees para ramas remotas nuevas.

### Comandos de Compatibilidad

Se mantienen como accesos directos compatibles con los llamadores existentes:

```bash
git-bare-clone <repo>
git-create-worktree <nombre>
git-issue-worktree <issue> <slug>
```

## Instalación

```bash
make install PREFIX=/opt/ravn-wt BINDIR=/usr/bin
```

## Pruebas y Validación

```bash
make lint   # Valida con shellcheck
make test   # Ejecuta la suite de pruebas bash
make check  # Ejecuta lint y test
```

## Licencia

[MIT](LICENSE)
