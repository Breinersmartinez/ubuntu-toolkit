#!/usr/bin/env bash

# ============================================================
# Ubuntu Toolkit - Space Cleanup
# Version: 0.2.0
#
# Ubuntu 24.04 LTS
#
# Libera espacio: cachés que se regeneran, logs antiguos y revisiones
# viejas, y te deja elegir sobre lo demás (instaladores, papelera,
# Docker, swapfile). Cada paso muestra el tamaño y pide confirmación.
#
# Partición del sistema (/) - requiere sudo:
#   - Qué ocupa el disco (incluidas carpetas que solo ve root)
#   - Logs antiguos del journal
#   - Revisiones deshabilitadas de Snap
#   - Runtimes de Flatpak sin uso
#   - Caché de paquetes de APT
#   - Docker Engine (limpieza segura, sin tocar volúmenes)
#   - Reducir /swapfile (opcional, con comprobaciones)
#
# Carpeta personal (/home):
#   - Cachés de pip, npm, yarn, miniaturas y navegadores
#     (la caché HTTP, NO los perfiles)
#   - Índices y cachés de versiones antiguas de JetBrains (nunca el
#     historial local, los chats, los plugins ni los ajustes)
#   - Papelera (hay que escribir VACIAR)
#   - Instaladores .deb sueltos en ~
#   - Ordenar logs y backups de ejecuciones anteriores
#
# Los borrados en tu carpeta personal pasan por una lista de rutas
# permitidas. Papelera, journal, Snap, Flatpak, APT, Docker y swapfile
# usan sus propias herramientas y piden confirmación aparte.
#
# NUNCA borra:
#   ~/.config, ~/.ssh, ~/.gnupg, ~/.mozilla, perfiles de navegador,
#   Documentos, proyectos, volúmenes de Docker ni bases de datos.
#
# Uso:
#   ./space-cleanup.sh --dry-run    Ver qué se liberaría
#   ./space-cleanup.sh              Solo tu carpeta personal
#   sudo ./space-cleanup.sh         Sistema + carpeta personal
# ============================================================

set -Eeuo pipefail


# Configuración


SCRIPT_NAME="$(basename "$0")"
SCRIPT_VERSION="0.2.0"

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
DOCKER_CLEANUP="$SCRIPT_DIR/../docker/cleanup.sh"
TOOLKIT_BIN="$(realpath -m -- "$SCRIPT_DIR/../../bin/ubuntu-toolkit")"

USER_NAME="${SUDO_USER:-$(id -un)}"
USER_HOME="$(getent passwd "$USER_NAME" | cut -d: -f6 || true)"

if [[ -z "$USER_HOME" || "$USER_HOME" == "/" ]]; then
    echo "ERROR: no se pudo determinar el HOME del usuario." >&2
    exit 1
fi

USER_GROUP="$(id -gn "$USER_NAME")"

TIMESTAMP="$(date '+%Y%m%d_%H%M%S')"

LOG_DIR="$USER_HOME/.local/state/ubuntu-toolkit/logs"
LOG_FILE=""

LEGACY_DIR="$USER_HOME/ubuntu-toolkit-backups/legacy"

JOURNAL_MAX="500M"
SWAPFILE="/swapfile"
SWAPFILE_TARGET_GIB=4

# No se ofrece limpiar elementos menores que esto (20 MiB).
MIN_BYTES=$((20 * 1024 * 1024))

DRY_RUN=false
HOME_ONLY=false
FREED=0

# Rutas donde está permitido borrar (lista blanca).
ALLOWED_PREFIXES=(
    "$USER_HOME/.cache/"
    "$USER_HOME/.npm/"
)

# Rutas donde está prohibido borrar, aunque coincidan con lo anterior.
PROTECTED_PREFIXES=(
    "$USER_HOME/.config/"
    "$USER_HOME/.ssh/"
    "$USER_HOME/.gnupg/"
    "$USER_HOME/.mozilla/"
    "$USER_HOME/.password-store/"
    "$USER_HOME/.pki/"
    "$USER_HOME/.local/share/keyrings/"
)


# Colores


if [[ -t 1 ]]; then
    RED='\033[0;31m'
    GREEN='\033[0;32m'
    YELLOW='\033[1;33m'
    BLUE='\033[0;34m'
    CYAN='\033[0;36m'
    RESET='\033[0m'
else
    RED=''
    GREEN=''
    YELLOW=''
    BLUE=''
    CYAN=''
    RESET=''
fi


# Funciones básicas


info() {
    echo -e "${CYAN}[INFO]${RESET} $*"
}

success() {
    echo -e "${GREEN}[OK]${RESET} $*"
}

warning() {
    echo -e "${YELLOW}[WARN]${RESET} $*"
}

error() {
    echo -e "${RED}[ERROR]${RESET} $*" >&2
}

title() {
    echo
    echo "============================================================"
    echo -e "${BLUE}$1${RESET}"
    echo "============================================================"
}

subtitle() {
    echo
    echo -e "${BLUE}-- $1${RESET}"
}

command_exists() {
    command -v "$1" >/dev/null 2>&1
}

# En dry-run no se pregunta: se asume "sí" para mostrar todo el plan.
confirm() {
    local prompt="$1"
    local answer

    if [[ "$DRY_RUN" == true ]]; then
        echo "[DRY-RUN] Pregunta: $prompt -> se asume «sí»."
        return 0
    fi

    read -rp "$prompt [y/N]: " answer

    [[ "$answer" =~ ^[YySs]$ ]]
}

run() {
    if [[ "$DRY_RUN" == true ]]; then
        echo "[DRY-RUN] $*"
        return 0
    fi

    "$@"
}

# Ejecuta un comando como el usuario real (no como root).
as_user() {
    if [[ "$EUID" -eq 0 && "$USER_NAME" != "root" ]]; then
        runuser -u "$USER_NAME" -- \
            env HOME="$USER_HOME" USER="$USER_NAME" LOGNAME="$USER_NAME" "$@"
    else
        "$@"
    fi
}

size_bytes() {
    local out

    out="$(du -sx -B1 -- "$1" 2>/dev/null | awk 'NR == 1 {print $1}' || true)"

    echo "${out:-0}"
}

human() {
    numfmt --to=iec --suffix=B "${1:-0}" 2>/dev/null || echo "${1:-0} B"
}

short_path() {
    echo "${1/#$USER_HOME/\~}"
}

add_freed() {
    FREED=$((FREED + $1))
}


# Manejo de errores


on_error() {
    local exit_code=$?
    local line_number="$1"

    error "Error en la línea $line_number (código $exit_code)."

    if [[ -n "$LOG_FILE" ]]; then
        error "Log: $LOG_FILE"
    fi

    exit "$exit_code"
}

trap 'on_error $LINENO' ERR


# Borrado seguro dentro de HOME


path_is_removable() {
    local target="$1"
    local real
    local prefix
    local allowed=false

    if [[ -L "$target" ]]; then
        warning "Es un enlace simbólico, se omite: $(short_path "$target")"
        return 1
    fi

    real="$(realpath -e -- "$target" 2>/dev/null || true)"

    if [[ -z "$real" ]]; then
        return 1
    fi

    for prefix in "${PROTECTED_PREFIXES[@]}"; do
        if [[ "$real/" == "$prefix"* ]]; then
            error "Ruta protegida, bloqueada: $(short_path "$real")"
            return 1
        fi
    done

    for prefix in "${ALLOWED_PREFIXES[@]}"; do
        if [[ "$real" == "$prefix"?* ]]; then
            allowed=true
        fi
    done

    # Excepción concreta: instaladores .deb sueltos en la carpeta personal.
    if [[ "$(dirname "$real")" == "$USER_HOME" && "$real" == *.deb && -f "$real" ]]; then
        allowed=true
    fi

    if [[ "$allowed" != true ]]; then
        error "Fuera de las rutas permitidas, bloqueada: $(short_path "$real")"
        return 1
    fi

    # El historial local de los IDE no se regenera: si una carpeta lo
    # contiene (o está dentro de él), no se borra nada de ella.
    if [[ "$real/" == */LocalHistory/* ]] ||
       [[ -d "$real" && -n "$(find "$real" -type d -name LocalHistory -print -quit 2>/dev/null || true)" ]]; then
        error "Contiene historial local de un IDE, bloqueada: $(short_path "$real")"
        return 1
    fi

    return 0
}

# Devuelve 0 solo si la ruta se borró (o se borraría, en dry-run).
remove_user_path() {
    local target="$1"

    [[ -e "$target" || -L "$target" ]] || return 1

    path_is_removable "$target" || return 1

    if [[ "$DRY_RUN" == true ]]; then
        echo "[DRY-RUN] Borrar: $(short_path "$target")"
        return 0
    fi

    # Se borra como el usuario: nunca puede afectar a archivos de root.
    if as_user rm -rf --one-file-system -- "$target"; then
        success "Borrado: $(short_path "$target")"
    else
        warning "Algunos archivos de $(short_path "$target") no se pudieron borrar."
        return 1
    fi
}

# Muestra un grupo de rutas con su tamaño y ofrece borrarlas.
#   offer_user_paths "Nombre" "Explicación" ruta1 ruta2 ...
offer_user_paths() {
    local label="$1"
    local why="$2"
    shift 2

    local paths=()
    local sizes=()
    local path
    local size
    local total=0
    local i

    for path in "$@"; do
        [[ -e "$path" ]] || continue
        size="$(size_bytes "$path")"
        (( size > 0 )) || continue
        paths+=("$path")
        sizes+=("$size")
        total=$((total + size))
    done

    (( ${#paths[@]} > 0 )) || return 0
    (( total >= MIN_BYTES )) || return 0

    subtitle "$label: $(human "$total")"
    echo "   $why"

    for i in "${!paths[@]}"; do
        printf "     %8s  %s\n" "$(human "${sizes[$i]}")" "$(short_path "${paths[$i]}")"
    done

    if confirm "   ¿Borrar?"; then
        for i in "${!paths[@]}"; do
            if remove_user_path "${paths[$i]}"; then
                add_freed "${sizes[$i]}"
            fi
        done
    fi
}


# Ayuda


show_help() {
    cat <<EOF

Ubuntu Toolkit - Space Cleanup

Versión: $SCRIPT_VERSION

Uso:

    ./$SCRIPT_NAME --dry-run      Ver qué se liberaría, sin borrar nada
    ./$SCRIPT_NAME                Limpiar solo tu carpeta personal
    sudo ./$SCRIPT_NAME           Limpiar sistema (/) y carpeta personal
    sudo ./$SCRIPT_NAME --home    Solo carpeta personal

Borra cachés que se regeneran, logs antiguos y revisiones viejas, y te
deja elegir sobre lo demás (instaladores, papelera, Docker, swapfile).
Cada paso pide confirmación. La papelera pide escribir VACIAR.
Sin sudo no se muestra ni se limpia la parte del sistema.

Nunca borra ~/.config, ~/.ssh, ~/.gnupg, perfiles de navegador,
documentos, proyectos, volúmenes de Docker ni bases de datos.

EOF
}


# Argumentos


for arg in "$@"; do
    case "$arg" in
        --dry-run)
            DRY_RUN=true
            ;;
        --home)
            HOME_ONLY=true
            ;;
        --help|-h)
            show_help
            exit 0
            ;;
        *)
            error "Argumento desconocido: $arg"
            show_help
            exit 1
            ;;
    esac
done


# Log


if [[ "$DRY_RUN" == false ]]; then
    LOG_FILE="$LOG_DIR/space-cleanup-$TIMESTAMP.log"

    if as_user mkdir -p -- "$LOG_DIR" && as_user touch -- "$LOG_FILE"; then
        exec > >(tee -a "$LOG_FILE") 2>&1
    else
        LOG_FILE=""
    fi
fi


# ============================================================
# SISTEMA (/)
# ============================================================


measure_root() {
    title "QUÉ OCUPA LA PARTICIÓN DEL SISTEMA (/)"

    echo
    df -h / | sed 's/^/   /'

    if [[ "$(findmnt -no SOURCE /)" != "$(findmnt -no SOURCE -T "$USER_HOME")" ]]; then
        echo
        info "Tu carpeta personal está en otra partición:"
        df -h "$USER_HOME" | tail -n 1 | sed 's/^/   /'
        echo "   Limpiar /home no libera espacio en /."
    fi

    echo
    echo "   Calculando tamaños (puede tardar un poco)..."
    echo

    local dir
    local candidates=(
        /var/lib/docker
        /var/lib/containerd
        /var/lib/snapd
        /var/lib/flatpak
        /usr/share/ollama
        /var/lib/ollama
        /var/lib/libvirt/images
        /var/lib/postgresql
        /var/log
        /var/cache
        /var/tmp
        /var/crash
        /opt
        /usr
        "$SWAPFILE"
    )

    for dir in "${candidates[@]}"; do
        [[ -e "$dir" ]] || continue
        [[ "$(findmnt -no TARGET -T "$dir" 2>/dev/null || true)" == "/" ]] || continue
        printf '%s\t%s\n' "$(size_bytes "$dir")" "$dir"
    done |
        sort -rn |
        while IFS=$'\t' read -r size dir; do
            (( size > 0 )) || continue
            printf "     %8s  %s\n" "$(human "$size")" "$dir"
        done
}

clean_journal() {
    subtitle "Logs del sistema (journal)"

    local before

    before="$(size_bytes /var/log/journal)"

    echo "   Tamaño actual: $(human "$before"). Se conservarían los últimos $JOURNAL_MAX."
    echo "   Son registros técnicos del sistema, no archivos tuyos."

    if (( before <= 600 * 1024 * 1024 )); then
        success "Ya ocupa poco."
        return 0
    fi

    if confirm "   ¿Borrar los logs más antiguos?"; then
        run journalctl --vacuum-size="$JOURNAL_MAX" >/dev/null
        if [[ "$DRY_RUN" == false ]]; then
            add_freed $((before - $(size_bytes /var/log/journal)))
            success "Journal reducido."
        fi
    fi
}

clean_snap() {
    command_exists snap || return 0

    subtitle "Revisiones deshabilitadas de Snap"

    local lines=()
    local line
    local name
    local rev
    local file
    local total=0

    mapfile -t lines < <(LC_ALL=C snap list --all 2>/dev/null | awk 'NR > 1 && /disabled/ {print $1" "$3}' || true)

    if (( ${#lines[@]} == 0 )); then
        success "No hay revisiones antiguas."
        return 0
    fi

    echo "   Son versiones anteriores de aplicaciones Snap. Tus datos y la"
    echo "   versión actual de cada aplicación se conservan."

    for line in "${lines[@]}"; do
        name="${line%% *}"
        rev="${line##* }"
        file="/var/lib/snapd/snaps/${name}_${rev}.snap"
        [[ -f "$file" ]] && total=$((total + $(size_bytes "$file")))
        echo "     $name (revisión $rev)"
    done

    echo "   Total: $(human "$total")"

    if confirm "   ¿Eliminar estas revisiones antiguas?"; then
        for line in "${lines[@]}"; do
            name="${line%% *}"
            rev="${line##* }"
            run snap remove "$name" --revision="$rev" || warning "No se pudo quitar $name $rev"
        done
        add_freed "$total"
    fi
}

clean_flatpak() {
    command_exists flatpak || return 0

    subtitle "Runtimes de Flatpak sin uso"

    echo "   Librerías que ya no usa ninguna aplicación instalada."
    echo "   No afecta a tus aplicaciones Flatpak ni a sus datos."

    local before

    before="$(size_bytes /var/lib/flatpak)"

    if confirm "   ¿Quitar runtimes sin uso?"; then
        run flatpak uninstall --unused -y --noninteractive || warning "flatpak devolvió un aviso."
        if [[ "$DRY_RUN" == false ]]; then
            add_freed $((before - $(size_bytes /var/lib/flatpak)))
        fi
    fi
}

clean_apt() {
    subtitle "Caché de paquetes de APT"

    local size

    size="$(size_bytes /var/cache/apt/archives)"

    echo "   Paquetes .deb ya instalados que APT guardó: $(human "$size")."

    if (( size < 50 * 1024 * 1024 )); then
        success "Ya ocupa poco."
        return 0
    fi

    if confirm "   ¿Vaciar la caché de APT? (no desinstala nada)"; then
        run apt-get clean
        add_freed "$size"
    fi
}

# Carpetas donde Docker Engine guarda datos. Con el almacén de imágenes
# de containerd, las imágenes están en /var/lib/containerd.
docker_engine_bytes() {
    echo $(( $(size_bytes /var/lib/docker) + $(size_bytes /var/lib/containerd) ))
}

clean_docker_engine() {
    command_exists docker || return 0

    [[ -d /var/lib/docker || -d /var/lib/containerd ]] || return 0

    subtitle "Docker Engine (/var/lib/docker y /var/lib/containerd)"

    local size

    size="$(docker_engine_bytes)"

    echo "   Ocupa $(human "$size") en el disco."

    if (( size < 1024 * 1024 * 1024 )); then
        success "Ocupa poco."
        return 0
    fi

    if ! docker --context default info >/dev/null 2>&1; then
        info "El servicio Docker no está en marcha. Inícialo para limpiarlo:"
        echo "     sudo systemctl start docker"
        echo "     $TOOLKIT_BIN space-cleanup"
        return 0
    fi

    docker --context default system df 2>/dev/null | sed 's/^/     /' || true

    if [[ ! -f "$DOCKER_CLEANUP" ]]; then
        return 0
    fi

    echo
    echo "   Docker puede contar capas compartidas varias veces: lo liberado"
    echo "   suele ser menos de lo que indica la tabla. La limpieza no borra"
    echo "   volúmenes y las imágenes y contenedores se eligen uno a uno."

    if confirm "   ¿Abrir la limpieza segura de Docker Engine?"; then
        local args=(--context default)
        [[ "$DRY_RUN" == true ]] && args+=(--dry-run)
        bash "$DOCKER_CLEANUP" "${args[@]}" || warning "La limpieza de Docker terminó con avisos."
        if [[ "$DRY_RUN" == false ]]; then
            add_freed $((size - $(docker_engine_bytes)))
        fi
    fi
}

report_ollama() {
    local dir=""

    for dir in /usr/share/ollama/.ollama/models /var/lib/ollama/models /var/lib/ollama/.ollama/models; do
        [[ -d "$dir" ]] && break
        dir=""
    done

    [[ -n "$dir" ]] || return 0

    local size

    size="$(size_bytes "$dir")"

    (( size >= MIN_BYTES )) || return 0

    subtitle "Modelos de Ollama: $(human "$size")"

    if command_exists ollama; then
        timeout 5 ollama list 2>/dev/null | sed 's/^/     /' || true
    fi

    echo "   No se borran automáticamente. Para quitar un modelo que no uses"
    echo "   (se puede volver a descargar):  ollama rm NOMBRE"
}

report_kernels() {
    subtitle "Kernels instalados"

    local kernels

    kernels="$(dpkg-query -W -f='${Package} ${Status}\n' 'linux-image-[0-9]*' 2>/dev/null |
        awk '/install ok installed/ {print $1}' || true)"

    printf '%s\n' "$kernels" | sed 's/^/     /'
    echo "     En uso: linux-image-$(uname -r)"

    if (( $(printf '%s\n' "$kernels" | grep -c . || true) > 2 )); then
        echo "   Puedes quitar los más antiguos (no el que está en uso) con:"
        echo "     sudo apt remove linux-image-VERSION"
    else
        success "Solo hay el actual y uno de respaldo. Conviene mantenerlos."
    fi
}

resize_swapfile() {
    [[ -f "$SWAPFILE" ]] || return 0

    subtitle "Archivo de intercambio ($SWAPFILE)"

    local size_b
    local used_b
    local target_b
    local mem_avail_b
    local other_free_b

    size_b="$(stat -c %s "$SWAPFILE")"
    target_b=$((SWAPFILE_TARGET_GIB * 1024 * 1024 * 1024))

    used_b="$(swapon --noheadings --raw --bytes --show=NAME,USED 2>/dev/null |
        awk -v f="$SWAPFILE" '$1 == f {print $2}' || true)"
    used_b="${used_b:-0}"

    echo "   Tamaño: $(human "$size_b")   En uso: $(human "$used_b")"
    echo
    swapon --show 2>/dev/null | sed 's/^/     /' || true

    if (( size_b <= target_b )); then
        success "Ya mide ${SWAPFILE_TARGET_GIB} GiB o menos."
        return 0
    fi

    if ! grep -Eq "^[[:space:]]*${SWAPFILE}[[:space:]]+[^[:space:]]+[[:space:]]+swap" /etc/fstab; then
        info "$SWAPFILE no aparece por ruta en /etc/fstab. Se omite."
        return 0
    fi

    if grep -q 'resume_offset=' /proc/cmdline; then
        info "La hibernación usa $SWAPFILE. Se omite."
        return 0
    fi

    if [[ "$(findmnt -no FSTYPE -T "$SWAPFILE" 2>/dev/null || true)" != "ext4" ]]; then
        info "$SWAPFILE no está en ext4. Se omite."
        return 0
    fi

    mem_avail_b="$(awk '/^MemAvailable:/ {printf "%.0f", $2 * 1024}' /proc/meminfo)"

    other_free_b="$(swapon --noheadings --raw --bytes --show=NAME,SIZE,USED 2>/dev/null |
        awk -v f="$SWAPFILE" '$1 != f {s += $2 - $3} END {printf "%.0f", s}' || true)"

    if ! [[ "$used_b" =~ ^[0-9]+$ && "$mem_avail_b" =~ ^[0-9]+$ && "$other_free_b" =~ ^[0-9]+$ ]]; then
        warning "No se pudo calcular la memoria libre. Se omite."
        return 0
    fi

    echo
    echo "   Reducirlo a ${SWAPFILE_TARGET_GIB} GiB liberaría $(human $((size_b - target_b))) en /."
    echo "   /etc/fstab no se modifica: el archivo conserva su nombre y ruta."

    if ! swapon --noheadings --show=NAME 2>/dev/null | grep '^/dev/zram' >/dev/null; then
        warning "ZRAM no está activo. Se recomienda activarlo antes: $TOOLKIT_BIN optimize"
    fi

    if (( used_b + 512 * 1024 * 1024 > mem_avail_b + other_free_b )); then
        warning "Ahora mismo no hay memoria libre suficiente para vaciarlo con seguridad."
        echo "   Cierra aplicaciones pesadas y vuelve a intentarlo."
        return 0
    fi

    if ! confirm "   ¿Reducir $SWAPFILE a ${SWAPFILE_TARGET_GIB} GiB?"; then
        return 0
    fi

    if [[ "$DRY_RUN" == true ]]; then
        echo "[DRY-RUN] swapoff $SWAPFILE"
        echo "[DRY-RUN] truncate -s ${SWAPFILE_TARGET_GIB}G $SWAPFILE && mkswap $SWAPFILE && swapon $SWAPFILE"
        add_freed $((size_b - target_b))
        return 0
    fi

    info "Desactivando $SWAPFILE (puede tardar si tiene datos)..."

    if ! swapoff "$SWAPFILE"; then
        error "No se pudo desactivar $SWAPFILE. No se cambió nada."
        return 0
    fi

    if truncate -s "${SWAPFILE_TARGET_GIB}G" "$SWAPFILE" &&
       chmod 600 "$SWAPFILE" &&
       mkswap "$SWAPFILE" >/dev/null &&
       swapon "$SWAPFILE"; then

        success "$SWAPFILE ahora mide ${SWAPFILE_TARGET_GIB} GiB."
        add_freed $((size_b - target_b))

    else

        warning "Fallo al reducirlo. Recreando $SWAPFILE desde cero..."

        if rm -f -- "$SWAPFILE" &&
           fallocate -l "${SWAPFILE_TARGET_GIB}G" "$SWAPFILE" &&
           chmod 600 "$SWAPFILE" &&
           mkswap "$SWAPFILE" >/dev/null &&
           swapon "$SWAPFILE"; then
            success "$SWAPFILE recreado con ${SWAPFILE_TARGET_GIB} GiB."
            add_freed $((size_b - target_b))
        else
            error "No se pudo recrear $SWAPFILE. Hazlo a mano con:"
            echo "     sudo fallocate -l ${SWAPFILE_TARGET_GIB}G $SWAPFILE && sudo chmod 600 $SWAPFILE"
            echo "     sudo mkswap $SWAPFILE && sudo swapon $SWAPFILE"
        fi

    fi
}

system_section() {
    measure_root

    title "LIMPIEZA DEL SISTEMA"

    clean_journal
    clean_snap
    clean_flatpak
    clean_apt
    clean_docker_engine
    report_ollama
    report_kernels
    resize_swapfile
}


# ============================================================
# CARPETA PERSONAL
# ============================================================


user_process_running() {
    pgrep -u "$USER_NAME" -x "$1" >/dev/null 2>&1
}

# Imprime las carpetas de versiones antiguas de los IDE de JetBrains.
# Los ajustes (~/.config/JetBrains) nunca se incluyen.
# Subcarpetas de caché de versiones antiguas de los IDE de JetBrains.
# Solo las que el IDE reconstruye o vuelve a descargar. La carpeta del
# IDE también guarda datos que NO se regeneran (LocalHistory, chats de
# IA, historial de archivos, sesiones...): por eso se listan una a una
# las que se pueden borrar y nunca la carpeta completa.
JETBRAINS_CACHE_ITEMS=(
    index
    caches
    full-line
    semantic-search
    kotlin-dist-for-ide
    splash
    icon-cache-v1.db
    icon-cache-v2.db
)

jetbrains_old_versions() {
    local all_dirs=()
    local base
    local product
    local newest
    local dir
    local name

    for base in "$USER_HOME/.cache/JetBrains" "$USER_HOME/.config/JetBrains" "$USER_HOME/.local/share/JetBrains"; do
        [[ -d "$base" ]] && all_dirs+=("$base")
    done

    (( ${#all_dirs[@]} > 0 )) || return 0

    find "${all_dirs[@]}" -mindepth 1 -maxdepth 1 -type d -printf '%f\n' 2>/dev/null |
        grep -E '^[A-Za-z]+[0-9]{4}\.[0-9]+$' |
        sed -E 's/[0-9]{4}\.[0-9]+$//' |
        sort -u |
        while IFS= read -r product; do

            newest="$(find "${all_dirs[@]}" -mindepth 1 -maxdepth 1 -type d -name "${product}[0-9]*" -printf '%f\n' 2>/dev/null |
                grep -E "^${product}[0-9]{4}\.[0-9]+$" |
                sort -V |
                tail -n 1 || true)"

            for dir in "$USER_HOME/.cache/JetBrains/$product"[0-9]*; do
                [[ -d "$dir" && ! -L "$dir" ]] || continue
                name="$(basename "$dir")"
                [[ "$name" =~ ^${product}[0-9]{4}\.[0-9]+$ ]] || continue
                [[ "$name" == "$newest" ]] && continue
                printf '%s\n' "$dir"
            done

        done || true
}

clean_jetbrains() {
    local dirs=()
    local paths=()
    local dir
    local item

    mapfile -t dirs < <(jetbrains_old_versions)

    for dir in "${dirs[@]}"; do
        for item in "${JETBRAINS_CACHE_ITEMS[@]}"; do
            [[ -e "$dir/$item" ]] && paths+=("$dir/$item")
        done
    done

    (( ${#paths[@]} > 0 )) || return 0

    if pgrep -u "$USER_NAME" -f 'intellij|jetbrains|/idea|pycharm|webstorm' >/dev/null 2>&1; then
        subtitle "Índices de versiones antiguas de JetBrains"
        info "Hay un IDE de JetBrains abierto. Ciérralo para poder limpiarlos."
        return 0
    fi

    offer_user_paths "Índices de versiones antiguas de JetBrains" \
        "El IDE los reconstruye. No se tocan el historial local, los chats, los plugins ni los ajustes. Si aún usas una versión antigua, responde N." \
        "${paths[@]}"
}

# Solo las carpetas de caché web dentro de ~/.cache/NAVEGADOR.
browser_cache_dirs() {
    find "$1" -mindepth 1 -maxdepth 4 -type d \
        \( -name 'Cache' -o -name 'Code Cache' -o -name 'cache2' \) \
        -prune -print 2>/dev/null || true
}

clean_user_caches() {
    title "CACHÉS DE TU CARPETA PERSONAL"

    echo
    echo "Solo cachés: las aplicaciones las vuelven a crear cuando las necesitan."

    offer_user_paths "Caché de pip" \
        "Paquetes de Python descargados. pip los vuelve a bajar si hacen falta." \
        "$USER_HOME/.cache/pip"

    offer_user_paths "Caché de npm" \
        "Paquetes de Node descargados. Tus proyectos y node_modules no se tocan." \
        "$USER_HOME/.npm/_cacache" \
        "$USER_HOME/.npm/_npx" \
        "$USER_HOME/.npm/_logs"

    offer_user_paths "Cachés de desarrollo" \
        "yarn, pnpm, node-gyp y Go. Se regeneran al compilar o instalar." \
        "$USER_HOME/.cache/yarn" \
        "$USER_HOME/.cache/pnpm" \
        "$USER_HOME/.cache/node-gyp" \
        "$USER_HOME/.cache/go-build"

    offer_user_paths "Base de datos de Trivy" \
        "Lista de vulnerabilidades que Trivy descarga de nuevo al usarlo." \
        "$USER_HOME/.cache/trivy"

    offer_user_paths "Miniaturas de imágenes" \
        "Vistas previas del explorador de archivos." \
        "$USER_HOME/.cache/thumbnails"

    clean_jetbrains

    local cache_dirs=()
    local browser
    local name
    local process
    local cache_dir

    for browser in "Brave|brave|$USER_HOME/.cache/BraveSoftware" \
                   "Google Chrome|chrome|$USER_HOME/.cache/google-chrome" \
                   "Chromium|chromium|$USER_HOME/.cache/chromium" \
                   "Firefox|firefox|$USER_HOME/.cache/mozilla"; do

        IFS='|' read -r name process cache_dir <<< "$browser"

        [[ -d "$cache_dir" ]] || continue

        if user_process_running "$process"; then
            subtitle "Caché de $name"
            info "$name está abierto. Ciérralo para poder limpiar su caché."
            continue
        fi

        mapfile -t cache_dirs < <(browser_cache_dirs "$cache_dir")

        (( ${#cache_dirs[@]} > 0 )) || continue

        offer_user_paths "Caché de $name" \
            "Caché web temporal. Tu perfil, marcadores, contraseñas y sesiones no se tocan." \
            "${cache_dirs[@]}"

    done
}

clean_user_leftovers() {
    title "RESTOS Y ARCHIVOS SUELTOS"

    local debs=()

    mapfile -t debs < <(find "$USER_HOME" -mindepth 1 -maxdepth 1 -type f -name '*.deb' 2>/dev/null | sort)

    if (( ${#debs[@]} > 0 )); then
        offer_user_paths "Instaladores .deb sueltos en tu carpeta personal" \
            "Instaladores ya descargados. Las aplicaciones instaladas no se ven afectadas." \
            "${debs[@]}"
    fi
}

empty_trash() {
    local trash="$USER_HOME/.local/share/Trash"

    [[ -d "$trash/files" ]] || return 0

    if [[ -L "$trash" || -L "$trash/files" ]]; then
        warning "La papelera es un enlace simbólico. Se omite."
        return 0
    fi

    local size

    size="$(size_bytes "$trash")"

    (( size >= MIN_BYTES )) || return 0

    title "PAPELERA: $(human "$size")"

    echo
    echo "Son archivos que borraste tú. Una vez vaciada, no se pueden recuperar."
    echo "Los elementos más grandes:"
    echo

    find "$trash/files" -mindepth 1 -maxdepth 1 -print0 2>/dev/null |
        xargs -0 -r du -sx -B1 2>/dev/null |
        sort -rn |
        head -n 15 |
        while IFS=$'\t' read -r item_size item; do
            printf "     %8s  %s\n" "$(human "$item_size")" "$(basename "$item")"
        done || true

    echo
    echo "Si hay algo que quieras conservar, restáuralo antes desde Archivos > Papelera."

    if [[ "$DRY_RUN" == true ]]; then
        echo "[DRY-RUN] Se pediría escribir VACIAR para vaciar la papelera."
        add_freed "$size"
        return 0
    fi

    local answer

    echo
    read -rp "Escribe VACIAR para vaciar la papelera (ENTER para omitir): " answer

    if [[ "$answer" != "VACIAR" ]]; then
        info "Papelera sin cambios."
        return 0
    fi

    local sub

    for sub in files info expunged; do
        [[ -d "$trash/$sub" ]] || continue
        as_user find "$trash/$sub" -mindepth 1 -maxdepth 1 \
            -exec rm -rf --one-file-system -- {} + ||
            warning "Algunos elementos de la papelera no se pudieron borrar."
    done

    add_freed "$size"
    success "Papelera vaciada."
}

organize_legacy_files() {
    local items=()
    local pattern

    for pattern in \
        'ubuntu-toolkit-backup-*' \
        'ubuntu-toolkit-maintenance-*.log' \
        'ubuntu_optimizer_*.log' \
        'ubuntu_optimizer_backup_*' \
        'downloads-cleanup-*.log'; do

        while IFS= read -r -d '' item; do
            items+=("$item")
        done < <(find "$USER_HOME" -mindepth 1 -maxdepth 1 -name "$pattern" -print0 2>/dev/null)

    done

    (( ${#items[@]} > 0 )) || return 0

    title "ORDENAR RESTOS DE EJECUCIONES ANTERIORES"

    echo
    echo "Hay ${#items[@]} logs y carpetas de backup de optimizadores anteriores"
    echo "sueltos en tu carpeta personal. No se borran: se mueven a"
    echo "    $(short_path "$LEGACY_DIR")"
    echo "y pasan a ser de tu usuario."

    if ! confirm "¿Moverlos?"; then
        return 0
    fi

    if [[ "$DRY_RUN" == true ]]; then
        printf '[DRY-RUN] Mover: %s\n' "${items[@]/#$USER_HOME/\~}"
        return 0
    fi

    as_user mkdir -p -- "$LEGACY_DIR"

    local item
    local moved=0

    for item in "${items[@]}"; do

        if [[ "$EUID" -ne 0 && -d "$item" && ! -O "$item" ]]; then
            warning "Requiere sudo (pertenece a root): $(basename "$item")"
            continue
        fi

        if mv -n -- "$item" "$LEGACY_DIR/"; then
            moved=$((moved + 1))
        fi

    done

    if [[ "$EUID" -eq 0 ]]; then
        chown -R "$USER_NAME":"$USER_GROUP" "$LEGACY_DIR" ||
            warning "No se pudo cambiar el propietario de $(short_path "$LEGACY_DIR")."
    fi

    success "$moved elementos movidos a $(short_path "$LEGACY_DIR")."
}

report_user_notes() {
    local notes=()
    local path
    local size

    for path in \
        "$USER_HOME/.cache_backup|Copia antigua de ~/.cache. Incluye historial local de IntelliJ: revísala antes de borrarla a mano." \
        "$USER_HOME/.local/share/JetBrains|Plugins y datos de los IDE. Quita los de versiones antiguas desde el IDE: Help > Delete Leftover IDE Directories (avisa de lo que borra)." \
        "$USER_HOME/.config_backup|Copia antigua de tu configuración. Bórrala tú cuando compruebes que no la necesitas." \
        "$USER_HOME/.config/Claude/vm_bundles|Datos de la app de escritorio de Claude. Gestiónalo desde la propia app." \
        "$USER_HOME/.docker/desktop|Disco virtual de Docker Desktop. Usa: $TOOLKIT_BIN docker-cleanup (contexto desktop-linux)." \
        "$USER_HOME/.m2/repository|Dependencias de Maven. Se pueden volver a descargar, pero tarda." \
        "$USER_HOME/.local/share/opencode|Datos de OpenCode (sesiones). Gestiónalo desde la app."; do

        size="$(size_bytes "${path%%|*}")"
        (( size >= 512 * 1024 * 1024 )) || continue
        notes+=("$(printf "%8s  %s\n            %s" "$(human "$size")" "$(short_path "${path%%|*}")" "${path#*|}")")

    done

    (( ${#notes[@]} > 0 )) || return 0

    title "OTRAS CARPETAS GRANDES (NO SE TOCAN)"

    echo
    printf '     %s\n' "${notes[@]}"
}

user_section() {
    clean_user_caches
    clean_user_leftovers
    empty_trash
    organize_legacy_files
    report_user_notes
}


# ============================================================
# MAIN
# ============================================================


if [[ -t 1 ]]; then
    clear 2>/dev/null || true
fi

echo "============================================================"
echo "             UBUNTU TOOLKIT"
echo "             SPACE CLEANUP $SCRIPT_VERSION"
echo "============================================================"
echo
echo "Usuario:  $USER_NAME"
echo "Home:     $USER_HOME"

if [[ "$DRY_RUN" == true ]]; then
    echo
    warning "MODO DRY-RUN: no se borrará nada."
fi

if [[ "$HOME_ONLY" == false ]]; then
    if [[ "$EUID" -eq 0 ]]; then
        system_section
    else
        echo
        info "Sin sudo solo se analiza tu carpeta personal."
        echo "     Para limpiar también el sistema (/): sudo $0"
        measure_root
    fi
fi

user_section

title "RESULTADO"

echo

if [[ "$DRY_RUN" == true ]]; then
    echo "Espacio que se liberaría (aprox.): $(human "$FREED")"
else
    echo "Espacio liberado (aprox.): $(human "$FREED")"
fi

echo
df -h / "$USER_HOME" 2>/dev/null | awk '!seen[$1]++' | sed 's/^/   /'

echo
echo "No se tocaron: ~/.config, ~/.ssh, ~/.gnupg, perfiles de navegador,"
echo "documentos, proyectos, volúmenes de Docker ni bases de datos."

if [[ -n "$LOG_FILE" ]]; then
    echo
    echo "Log: $LOG_FILE"
fi
