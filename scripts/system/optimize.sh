#!/usr/bin/env bash

# ============================================================
# Ubuntu Toolkit - Performance Optimizer
# Version: 0.2.0
#
# Ubuntu 24.04 LTS
#
# Objetivo:
#   Un escritorio más fluido y con mejor respuesta, sin tocar
#   tus datos, perfiles ni configuraciones personales.
#
# Pasos (cada uno pide confirmación):
#   1. ZRAM: swap comprimida en RAM (la misma idea que la
#      "memoria comprimida" de macOS).
#   2. Perfil de memoria (sysctl) adaptado a ZRAM.
#   3. Servicios pesados que arrancan solos -> inicio manual.
#   4. Espera del menú de arranque (GRUB).
#   5. Perfil de energía.
#   6. Límite de tamaño de los logs del sistema (journal).
#   7. Revisiones guardadas de Snap.
#
# El script NO:
#   - toca /home (~/.config, ~/.local, ~/.ssh, perfiles...)
#   - modifica /etc/fstab
#   - desinstala paquetes
#   - borra contenedores, volúmenes ni bases de datos
#   - detiene servicios que estén en ejecución
#
# Reversible:
#   Cada archivo se copia antes de modificarse y cada cambio
#   queda registrado en /var/lib/ubuntu-toolkit/optimize.
#   Para deshacerlo todo:
#
#       sudo ./optimize.sh --restore
#
# Uso:
#   ./optimize.sh --dry-run        Ver el plan (no requiere sudo)
#   sudo ./optimize.sh             Aplicar, paso a paso
#   ./optimize.sh --status         Ver el estado actual
#   sudo ./optimize.sh --restore   Revertir los cambios
# ============================================================

set -Eeuo pipefail


# Configuración


SCRIPT_NAME="$(basename "$0")"
SCRIPT_VERSION="0.2.0"
SCRIPT_PATH="$(realpath -- "${BASH_SOURCE[0]}")"
TOOLKIT_BIN="$(realpath -m -- "$(dirname -- "$SCRIPT_PATH")/../../bin/ubuntu-toolkit")"

USER_NAME="${SUDO_USER:-$(id -un)}"
USER_HOME="$(getent passwd "$USER_NAME" | cut -d: -f6 || true)"

if [[ -z "$USER_HOME" ]]; then
    echo "ERROR: no se pudo determinar el HOME del usuario." >&2
    exit 1
fi

TIMESTAMP="$(date '+%Y%m%d_%H%M%S')"

STATE_PARENT="/var/lib/ubuntu-toolkit"
STATE_DIR="$STATE_PARENT/optimize"
STATE_FILE="$STATE_DIR/changes.log"
ORIGINALS_DIR="$STATE_DIR/originals"
PRE_RESTORE_DIR="$STATE_DIR/pre-restore-$TIMESTAMP"

# Copia de este script junto al registro: permite revertir aunque el
# repositorio se mueva o se borre, sin depender del PATH de sudo.
RESTORE_COPY="$STATE_DIR/optimize.sh"
RESTORE_CMD="sudo bash $RESTORE_COPY --restore"

LOG_DIR="$USER_HOME/.local/state/ubuntu-toolkit/logs"
LOG_FILE=""

SYSCTL_FILE="/etc/sysctl.d/99-ubuntu-toolkit.conf"
ZRAM_CONF="/etc/systemd/zram-generator.conf"
JOURNALD_DROPIN="/etc/systemd/journald.conf.d/99-ubuntu-toolkit.conf"
GRUB_FILE="/etc/default/grub"

JOURNAL_MAX="500M"
GRUB_TARGET_TIMEOUT=3

# Claves de memoria que gestiona este script.
MANAGED_KEYS_REGEX='vm\.(swappiness|vfs_cache_pressure|dirty_ratio|dirty_background_ratio|dirty_bytes|dirty_background_bytes|page-cluster|watermark_boost_factor|watermark_scale_factor)'

# Servicios que pueden pasar a inicio manual.
# Formato: "unidad|explicación"
SERVICE_CANDIDATES=(
    "docker.service|Docker Engine. Arranca solo al usar 'docker' (docker.socket). Los contenedores con reinicio automático no arrancarán al encender el equipo hasta entonces."
    "containerd.service|Motor de contenedores. Docker lo arranca cuando lo necesita."
    "postgresql.service|PostgreSQL (todos los clusters). Para usarlo: sudo systemctl start postgresql"
    "mysql.service|MySQL. Para usarlo: sudo systemctl start mysql"
    "mariadb.service|MariaDB. Para usarlo: sudo systemctl start mariadb"
    "mongod.service|MongoDB. Para usarlo: sudo systemctl start mongod"
    "redis-server.service|Redis. Para usarlo: sudo systemctl start redis-server"
    "nginx.service|Servidor web nginx. Para usarlo: sudo systemctl start nginx"
    "apache2.service|Servidor web Apache. Para usarlo: sudo systemctl start apache2"
    "ollama.service|Ollama (modelos de IA locales). Para usarlo: sudo systemctl start ollama"
    "libvirtd.service|Máquinas virtuales (libvirt). libvirtd.socket lo arranca al abrir virt-manager. Las máquinas con autoarranque no se encenderán solas."
    "postfix.service|Servidor de correo local. Casi nunca se necesita en un escritorio."
    "ModemManager.service|Módems 3G/4G. Innecesario si no usas un módem móvil USB."
    "cups-browsed.service|Detecta impresoras de red. Las que tengas añadidas a mano siguen funcionando; las detectadas solas dejarán de aparecer."
    "openvpn.service|Arranque automático de VPN OpenVPN del sistema (no afecta a las VPN de NetworkManager)."
    "NetworkManager-wait-online.service|Retrasa el arranque hasta tener red. Innecesario en un escritorio."
)

MODE="apply"
ZRAM_READY=false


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

separator() {
    echo
    echo "============================================================"
}

title() {
    echo
    echo "============================================================"
    echo -e "${BLUE}$1${RESET}"
    echo "============================================================"
    echo
}

command_exists() {
    command -v "$1" >/dev/null 2>&1
}

# En dry-run no se pregunta: se asume "sí" para mostrar el plan completo.
confirm() {
    local prompt="$1"
    local answer

    if [[ "$MODE" == "dry-run" ]]; then
        echo "[DRY-RUN] Pregunta: $prompt -> se asume «sí» para mostrar el plan."
        return 0
    fi

    read -rp "$prompt [y/N]: " answer

    [[ "$answer" =~ ^[YySs]$ ]]
}

run() {
    if [[ "$MODE" == "dry-run" ]]; then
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

human_bytes() {
    numfmt --to=iec --suffix=B "$1" 2>/dev/null || echo "$1 B"
}

package_installed() {
    # grep sin -q: con pipefail, -q corta la tubería y da falsos negativos.
    dpkg-query -W -f='${Status}' "$1" 2>/dev/null |
        grep 'install ok installed' >/dev/null
}

service_enabled() {
    [[ "$(systemctl is-enabled "$1" 2>/dev/null || true)" == "enabled" ]]
}

zram_active() {
    swapon --noheadings --show=NAME 2>/dev/null | grep '^/dev/zram' >/dev/null
}


# Registro de cambios (para poder revertirlos)


state_has() {
    [[ -f "$STATE_FILE" ]] && grep -Fqx -- "$1" "$STATE_FILE"
}

state_has_prefix() {
    [[ -f "$STATE_FILE" ]] && grep -Fq -- "$1" "$STATE_FILE"
}

# El registro es legible sin sudo (solo contiene rutas y nombres de
# servicios). Los archivos originales quedan solo para root.
state_init() {
    install -d -m 755 "$STATE_PARENT" "$STATE_DIR"

    if [[ ! -e "$STATE_FILE" ]]; then
        : > "$STATE_FILE"
    fi

    chmod 644 "$STATE_FILE"

    if [[ "$SCRIPT_PATH" != "$RESTORE_COPY" ]]; then
        install -m 755 -- "$SCRIPT_PATH" "$RESTORE_COPY.tmp"
        mv -f -- "$RESTORE_COPY.tmp" "$RESTORE_COPY"
    fi
}

# Se llama ANTES de aplicar cada cambio: si el script se interrumpe,
# el cambio ya está anotado y se puede revertir.
state_add() {
    [[ "$MODE" == "dry-run" ]] && return 0

    state_init

    if ! state_has "$1"; then
        printf '%s\n' "$1" >> "$STATE_FILE"
    fi
}

state_remove() {
    [[ -f "$STATE_FILE" ]] || return 0

    grep -Fvx -- "$1" "$STATE_FILE" > "$STATE_FILE.tmp" || true
    chmod 644 "$STATE_FILE.tmp"
    mv -f -- "$STATE_FILE.tmp" "$STATE_FILE"
}

# Guarda el archivo original la primera vez que se modifica.
remember_file() {
    local path="$1"

    [[ "$MODE" == "dry-run" ]] && return 0

    if state_has "BACKUP|$path" || state_has "CREATED|$path"; then
        return 0
    fi

    if [[ -e "$path" ]]; then
        # Primero la raíz con 700: install -d crea las intermedias con 755.
        install -d -m 700 "$ORIGINALS_DIR"
        install -d -m 700 "$ORIGINALS_DIR$(dirname "$path")"
        cp -a -- "$path" "$ORIGINALS_DIR$path"
        state_add "BACKUP|$path"
    else
        state_add "CREATED|$path"
    fi
}

write_managed_file() {
    local path="$1"
    local content="$2"
    local tmp

    if [[ "$MODE" == "dry-run" ]]; then
        echo "[DRY-RUN] Se escribiría $path:"
        printf '%s\n' "$content" | sed 's/^/    /'
        return 0
    fi

    remember_file "$path"

    install -d -m 755 "$(dirname "$path")"

    tmp="$path.ubuntu-toolkit.tmp"
    printf '%s\n' "$content" > "$tmp"
    chmod 644 "$tmp"
    mv -f -- "$tmp" "$path"

    success "Escrito: $path"
}

# Devuelve un archivo a su estado original. La versión actual se
# guarda antes, por si la editaste después de optimizar.
restore_file() {
    local path="$1"
    local tmp="$path.ubuntu-toolkit.tmp"

    [[ -e "$ORIGINALS_DIR$path" ]] || return 1

    save_current_version "$path" || return 1

    cp -a -- "$ORIGINALS_DIR$path" "$tmp" && mv -f -- "$tmp" "$path"
}

save_current_version() {
    local path="$1"

    [[ -e "$path" ]] || return 0

    install -d -m 700 "$PRE_RESTORE_DIR" &&
        install -d -m 700 "$PRE_RESTORE_DIR$(dirname "$path")" &&
        cp -a -- "$path" "$PRE_RESTORE_DIR$path"
}

# Apaga ZRAM solo si lo que contiene cabe en el resto de la memoria.
stop_zram() {
    local used
    local available
    local other_free

    used="$(swapon --noheadings --raw --bytes --show=NAME,USED 2>/dev/null |
        awk '$1 ~ /^\/dev\/zram/ {s += $2} END {printf "%.0f", s}' || true)"
    available="$(awk '/^MemAvailable:/ {printf "%.0f", $2 * 1024}' /proc/meminfo || true)"
    other_free="$(swapon --noheadings --raw --bytes --show=NAME,SIZE,USED 2>/dev/null |
        awk '$1 !~ /^\/dev\/zram/ {s += $2 - $3} END {printf "%.0f", s}' || true)"

    if ! [[ "$used" =~ ^[0-9]+$ && "$available" =~ ^[0-9]+$ && "$other_free" =~ ^[0-9]+$ ]]; then
        warning "No se pudo calcular la memoria libre. ZRAM no se apaga."
        return 1
    fi

    if (( used + 512 * 1024 * 1024 > available + other_free )); then
        warning "No hay memoria libre suficiente para apagar ZRAM con seguridad."
        warning "Cierra aplicaciones y vuelve a intentarlo."
        return 1
    fi

    systemctl stop dev-zram0.swap 2>/dev/null || true

    if zram_active; then
        swapoff /dev/zram0 2>/dev/null || true
    fi

    systemctl stop systemd-zram-setup@zram0.service 2>/dev/null || true

    ! zram_active
}


# Manejo de errores


on_error() {
    local exit_code=$?
    local line_number="$1"

    error "Error en la línea $line_number (código $exit_code)."

    if [[ -n "$LOG_FILE" ]]; then
        error "Log: $LOG_FILE"
    fi

    if [[ -s "$STATE_FILE" ]]; then
        error "Los cambios aplicados hasta ahora se pueden revertir con:"
        error "    $RESTORE_CMD"
    fi

    exit "$exit_code"
}

trap 'on_error $LINENO' ERR


# Ayuda


show_help() {
    cat <<EOF

Ubuntu Toolkit - Performance Optimizer

Versión: $SCRIPT_VERSION

Uso:

    ./$SCRIPT_NAME --dry-run        Ver el plan sin cambiar nada (no requiere sudo)
    sudo ./$SCRIPT_NAME             Aplicar las optimizaciones, paso a paso
    ./$SCRIPT_NAME --status         Ver el estado actual
    sudo ./$SCRIPT_NAME --restore   Revertir todos los cambios de este script

Pasos:

    1. ZRAM: swap comprimida en RAM
    2. Perfil de memoria (sysctl)
    3. Servicios pesados -> inicio manual
    4. Espera del menú de GRUB
    5. Perfil de energía
    6. Límite de los logs del sistema
    7. Revisiones guardadas de Snap

No toca /home, perfiles, configuraciones personales ni /etc/fstab.
No desinstala paquetes ni borra datos de Docker o bases de datos.

EOF
}


# Argumentos


for arg in "$@"; do
    case "$arg" in
        --dry-run)
            MODE="dry-run"
            ;;
        --restore)
            MODE="restore"
            ;;
        --status)
            MODE="status"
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

if [[ "$MODE" == "apply" || "$MODE" == "restore" ]] && [[ "$EUID" -ne 0 ]]; then
    error "Este modo requiere privilegios de administrador."
    echo
    echo "    sudo $0${1:+ $1}"
    echo
    echo "Para ver el plan sin cambios:"
    echo
    echo "    $0 --dry-run"
    exit 1
fi


# Log


start_log() {
    if [[ "$MODE" != "apply" && "$MODE" != "restore" ]]; then
        return 0
    fi

    LOG_FILE="$LOG_DIR/optimize-$TIMESTAMP.log"

    if as_user mkdir -p -- "$LOG_DIR" && as_user touch -- "$LOG_FILE"; then
        exec > >(tee -a "$LOG_FILE") 2>&1
    else
        warning "No se pudo crear el log en $LOG_DIR."
        LOG_FILE=""
    fi
}


# 1. ZRAM


step_zram() {
    title "[1/7] ZRAM - MEMORIA COMPRIMIDA"

    cat <<'EOF'
Cuando la RAM se llena, Ubuntu mueve datos al disco (swap) y el
escritorio se vuelve lento. ZRAM crea una swap comprimida dentro de
la propia RAM: es mucho más rápida que el disco y suele comprimir
unas 3 veces. Es la misma idea que la "memoria comprimida" de macOS.

Tu swap en disco se mantiene como respaldo, con menor prioridad.
EOF

    echo
    free -h
    echo
    swapon --show 2>/dev/null || true

    if zram_active; then
        echo
        success "ZRAM ya está activo."
        ZRAM_READY=true
        return 0
    fi

    local other

    for other in zram-config zram-tools; do
        if package_installed "$other"; then
            echo
            warning "Está instalado '$other', que también gestiona ZRAM."
            warning "Se omite este paso para no tener dos configuraciones."
            return 0
        fi
    done

    echo
    echo "Configuración propuesta ($ZRAM_CONF):"
    echo
    echo "    zram-size = min(ram / 2, 8192)   la mitad de la RAM, máximo 8 GiB"
    echo "    compression-algorithm = zstd"
    echo "    swap-priority = 100              se usa antes que la swap en disco"
    echo

    if ! confirm "¿Activar ZRAM?"; then
        info "ZRAM omitido."
        return 0
    fi

    local conf_known=false

    if state_has "BACKUP|$ZRAM_CONF" || state_has "CREATED|$ZRAM_CONF"; then
        conf_known=true
    fi

    # Se anota ANTES de instalar: el paquete trae su propio archivo de
    # configuración y, si se anotara después, revertir dejaría ZRAM activo.
    remember_file "$ZRAM_CONF"

    if ! package_installed systemd-zram-generator; then
        info "Instalando systemd-zram-generator (paquete oficial de Ubuntu)..."

        if ! run apt-get install -y --no-remove systemd-zram-generator; then
            error "No se pudo instalar systemd-zram-generator."
            warning "Comprueba que APT no esté en uso y vuelve a intentarlo."

            if [[ "$MODE" != "dry-run" && "$conf_known" == false && ! -e "$ZRAM_CONF" ]]; then
                state_remove "CREATED|$ZRAM_CONF"
            fi

            return 0
        fi

        state_add "PACKAGE|systemd-zram-generator"
    fi

    write_managed_file "$ZRAM_CONF" "# Ubuntu Toolkit - ZRAM
#
# Swap comprimida en RAM. Para desactivarla:
#   $RESTORE_CMD

[zram0]
zram-size = min(ram / 2, 8192)
compression-algorithm = zstd
swap-priority = 100"

    run systemctl daemon-reload

    if [[ "$MODE" == "dry-run" ]]; then
        run systemctl start dev-zram0.swap
        ZRAM_READY=true
        return 0
    fi

    # Si el paquete lo activó con sus valores, se reinicia con los nuestros.
    if zram_active; then
        stop_zram || true
    fi

    # La unidad swap espera a que el dispositivo esté listo.
    if systemctl start dev-zram0.swap && zram_active; then
        success "ZRAM activo."
        zramctl 2>/dev/null || true
        ZRAM_READY=true
        return 0
    fi

    warning "ZRAM no se pudo activar. Se deshace su configuración."

    stop_zram || true

    if state_has "CREATED|$ZRAM_CONF"; then
        rm -f -- "$ZRAM_CONF"
        state_remove "CREATED|$ZRAM_CONF"
    elif restore_file "$ZRAM_CONF"; then
        state_remove "BACKUP|$ZRAM_CONF"
    fi

    systemctl daemon-reload || true

    warning "Para ver el motivo: journalctl -b -u systemd-zram-setup@zram0"
    warning "El perfil de memoria usará valores conservadores."
}


# 2. Perfil de memoria


find_sysctl_conflicts() {
    local file
    local real
    local own
    local -A seen=()

    own="$(realpath -m -- "$SYSCTL_FILE")"

    for file in /etc/sysctl.conf /etc/sysctl.d/*.conf; do
        [[ -f "$file" ]] || continue

        real="$(realpath -e -- "$file" 2>/dev/null || true)"

        [[ -n "$real" ]] || continue
        [[ "$real" == "$own" ]] && continue
        [[ -n "${seen[$real]:-}" ]] && continue

        seen[$real]=1

        grep -nE "^[[:space:]]*${MANAGED_KEYS_REGEX}[[:space:]]*=" -- "$real" 2>/dev/null |
            sed "s|^|$real:|" || true
    done
}

step_sysctl() {
    title "[2/7] PERFIL DE MEMORIA (SYSCTL)"

    local profile_name
    local content
    local conflicts
    local key

    if [[ "$ZRAM_READY" == true ]]; then

        profile_name="ZRAM (recomendado con swap comprimida)"

        content="# Ubuntu Toolkit - Perfil de memoria: ZRAM
#
# Valores recomendados para swap en ZRAM (ArchWiki \"zram\";
# son los mismos que usa Pop!_OS). Con la swap comprimida en
# RAM conviene usarla antes que vaciar la caché de archivos.
#
# Para volver al estado anterior:
#   $RESTORE_CMD

vm.swappiness = 180
vm.page-cluster = 0
vm.watermark_boost_factor = 0
vm.watermark_scale_factor = 125

# Mantener en memoria la información de carpetas y archivos.
vm.vfs_cache_pressure = 50

# Escribir al disco en tandas pequeñas para evitar tirones
# al copiar archivos grandes.
vm.dirty_background_ratio = 5
vm.dirty_ratio = 10"

    else

        profile_name="Conservador (sin ZRAM)"

        content="# Ubuntu Toolkit - Perfil de memoria: conservador
#
# Sin ZRAM, evitar usar la swap en disco mientras haya RAM.
#
# Para volver al estado anterior:
#   $RESTORE_CMD

vm.swappiness = 10
vm.vfs_cache_pressure = 50

# Escribir al disco en tandas pequeñas para evitar tirones
# al copiar archivos grandes.
vm.dirty_background_ratio = 5
vm.dirty_ratio = 10"

    fi

    echo "Valores actuales:"
    echo

    for key in vm.swappiness vm.vfs_cache_pressure vm.dirty_background_ratio vm.dirty_ratio vm.page-cluster vm.watermark_scale_factor; do
        printf "    %-28s %s\n" "$key" "$(sysctl -n "$key" 2>/dev/null || echo '?')"
    done

    echo
    echo "Perfil propuesto: $profile_name"
    echo

    printf '%s\n' "$content" | grep -E '^vm\.' | sed 's/^/    /'

    conflicts="$(find_sysctl_conflicts)"

    if [[ -n "$conflicts" ]]; then
        echo
        warning "Otros archivos fijan las mismas claves (optimizadores anteriores):"
        printf '%s\n' "$conflicts" | sed 's/^/    /'
        echo
        echo "Si no se neutralizan, 'sysctl --system' puede volver a aplicar sus valores."
    fi

    echo

    if ! confirm "¿Aplicar el perfil de memoria?"; then
        info "Perfil de memoria omitido."
        return 0
    fi

    # Anotar los valores actuales para poder devolverlos sin reiniciar.
    local value

    for key in $(printf '%s\n' "$content" | sed -n 's/^\(vm\.[^ ]*\) =.*/\1/p'); do
        value="$(sysctl -n "$key" 2>/dev/null || true)"

        # dirty_* vale 0 cuando manda su variante en bytes: no se anota.
        if [[ "$value" =~ ^[0-9]+$ ]] &&
           ! [[ "$key" == vm.dirty_* && "$value" == 0 ]] &&
           ! state_has_prefix "SYSCTL|$key="; then
            state_add "SYSCTL|$key=$value"
        fi
    done

    write_managed_file "$SYSCTL_FILE" "$content"

    if [[ -n "$conflicts" ]] &&
       confirm "¿Comentar esas líneas duplicadas? (se guarda copia del original)"; then

        local file

        while IFS= read -r file; do

            [[ -n "$file" ]] || continue

            if [[ "$MODE" == "dry-run" ]]; then
                echo "[DRY-RUN] Comentar claves duplicadas en $file"
                continue
            fi

            remember_file "$file"

            sed -i -E \
                "s/^([[:space:]]*${MANAGED_KEYS_REGEX}[[:space:]]*=.*)$/# [ubuntu-toolkit] \\1/" \
                -- "$file"

            success "Neutralizado: $file"

        done < <(printf '%s\n' "$conflicts" | cut -d: -f1 | sort -u)
    fi

    if [[ "$MODE" == "dry-run" ]]; then
        echo "[DRY-RUN] sysctl --system && sysctl -p $SYSCTL_FILE"
        return 0
    fi

    sysctl --system >/dev/null 2>&1 || warning "sysctl --system mostró avisos."

    # /etc/sysctl.conf se aplica al final con --system: reaplicar el perfil.
    sysctl -p "$SYSCTL_FILE" >/dev/null

    success "Perfil de memoria aplicado."
}


# 3. Servicios


service_memory() {
    local bytes

    bytes="$(systemctl show -p MemoryCurrent --value "$1" 2>/dev/null || true)"

    if [[ "$bytes" =~ ^[0-9]+$ ]] && (( bytes < 1099511627776 )); then
        human_bytes "$bytes"
    else
        echo "-"
    fi
}

unit_state() {
    systemctl is-enabled "$1" 2>/dev/null || true
}

# Unidades que systemd activa o desactiva junto con otra (Also=).
service_also_units() {
    local queue=("$1")
    local seen=" $1 "
    local unit
    local extra

    while (( ${#queue[@]} > 0 )); do
        unit="${queue[0]}"
        queue=("${queue[@]:1}")

        for extra in $(systemctl cat "$unit" 2>/dev/null | sed -n 's/^Also=//p' || true); do
            [[ "$seen" == *" $extra "* ]] && continue
            seen+="$extra "
            queue+=("$extra")
            echo "$extra"
        done
    done
}

# Devuelve una unidad al estado indicado (enabled o disabled).
set_unit_state() {
    local unit="$1"
    local wanted="$2"

    [[ "$(unit_state "$unit")" == "$wanted" ]] && return 0

    case "$wanted" in
        enabled)  systemctl enable "$unit" >/dev/null 2>&1 || return 1 ;;
        disabled) systemctl disable "$unit" >/dev/null 2>&1 || return 1 ;;
        *)        return 0 ;;
    esac

    [[ "$(unit_state "$unit")" == "$wanted" ]]
}

# Pasa un servicio a inicio manual SIN tocar las unidades asociadas.
# "systemctl disable" también desactiva las de Also= (p. ej. el socket
# que arranca libvirt bajo demanda): se anotan y se dejan como estaban.
make_service_manual() {
    local svc="$1"
    local also=()
    local states=()
    local new_entries=("SERVICE|$svc")
    local i
    local ok=true

    mapfile -t also < <(service_also_units "$svc")

    for i in "${!also[@]}"; do
        states[i]="$(unit_state "${also[$i]}")"

        if [[ "${states[$i]}" =~ ^(enabled|disabled)$ ]] &&
           ! state_has_prefix "ALSO|${also[$i]}="; then
            new_entries+=("ALSO|${also[$i]}=${states[$i]}")
        fi
    done

    for i in "${!new_entries[@]}"; do
        state_add "${new_entries[$i]}"
    done

    systemctl disable "$svc" >/dev/null 2>&1 || ok=false

    for i in "${!also[@]}"; do
        set_unit_state "${also[$i]}" "${states[$i]}" || ok=false
    done

    if [[ "$ok" == true ]] && ! service_enabled "$svc"; then
        return 0
    fi

    # Algo no quedó como debía: dejarlo todo como estaba.
    if systemctl enable "$svc" >/dev/null 2>&1; then
        ok=true

        for i in "${!also[@]}"; do
            set_unit_state "${also[$i]}" "${states[$i]}" || ok=false
        done

        if [[ "$ok" == true ]]; then
            for i in "${!new_entries[@]}"; do
                state_remove "${new_entries[$i]}"
            done
        fi
    fi

    return 1
}

step_services() {
    title "[3/7] SERVICIOS QUE ARRANCAN CON EL SISTEMA"

    cat <<'EOF'
Cada servicio que arranca solo consume RAM y alarga el arranque,
aunque no lo uses ese día. Aquí puedes pasarlos a inicio MANUAL:

  - No se desinstalan ni se borran sus datos.
  - No se detienen ahora: el cambio se nota al reiniciar.
  - Para usar uno:  sudo systemctl start NOMBRE
EOF

    local entry
    local svc
    local desc
    local found=false

    for entry in "${SERVICE_CANDIDATES[@]}"; do

        svc="${entry%%|*}"
        desc="${entry#*|}"

        service_enabled "$svc" || continue

        case "$svc" in
            docker.service)
                if ! service_enabled docker.socket; then
                    info "docker.service se mantiene: docker.socket no está habilitado."
                    continue
                fi
                ;;
            libvirtd.service)
                if ! service_enabled libvirtd.socket; then
                    info "libvirtd.service se mantiene: libvirtd.socket no está habilitado."
                    continue
                fi
                ;;
        esac

        found=true

        echo
        echo -e "${BLUE}${svc}${RESET}  estado: $(systemctl is-active "$svc" 2>/dev/null || true), RAM: $(service_memory "$svc")"
        echo "    $desc"

        if confirm "    ¿Pasar $svc a inicio manual?"; then

            if [[ "$MODE" == "dry-run" ]]; then
                echo "[DRY-RUN] systemctl disable $svc"
            elif make_service_manual "$svc"; then
                success "$svc: inicio manual."
            else
                warning "No se pudo cambiar $svc. Se dejó como estaba."
            fi

        fi

    done

    if [[ "$found" == false ]]; then
        echo
        success "No hay servicios pesados con arranque automático."
    fi

    if command_exists pg_lsclusters; then

        local clusters

        clusters="$(pg_lsclusters --no-header 2>/dev/null | awk '{print $1"/"$2" (puerto "$3", "$4")"}' || true)"

        if [[ "$(printf '%s\n' "$clusters" | grep -c . || true)" -gt 1 ]]; then
            echo
            warning "Tienes varios clusters de PostgreSQL:"
            printf '%s\n' "$clusters" | sed 's/^/    /'
            echo
            echo "    Si uno quedó de una actualización antigua de Ubuntu, cada uno"
            echo "    consume RAM. Este script no borra bases de datos. Antes de quitar"
            echo "    un cluster haz una copia:  sudo -u postgres pg_dumpall > copia.sql"
        fi

    fi

    if package_installed docker-desktop && package_installed docker-ce; then
        echo
        info "Tienes Docker Desktop y Docker Engine instalados a la vez."
        echo "    Docker Desktop ejecuta su propia máquina virtual (usa RAM aunque no"
        echo "    tenga contenedores). Ciérralo cuando no lo uses o limita su memoria"
        echo "    en Docker Desktop > Settings > Resources."
    fi
}


# 4. GRUB


step_grub() {
    title "[4/7] ESPERA DEL MENÚ DE ARRANQUE (GRUB)"

    if [[ ! -f "$GRUB_FILE" ]]; then
        info "No se encontró $GRUB_FILE."
        return 0
    fi

    local current
    local style
    local overrides

    current="$(grep -E '^GRUB_TIMEOUT=' "$GRUB_FILE" | tail -n 1 | cut -d= -f2 | tr -d "\"'" || true)"
    style="$(grep -E '^GRUB_TIMEOUT_STYLE=' "$GRUB_FILE" | tail -n 1 | cut -d= -f2 | tr -d "\"'" || true)"

    overrides="$(grep -lE '^GRUB_TIMEOUT=' /etc/default/grub.d/*.cfg 2>/dev/null || true)"

    if [[ -n "$overrides" ]]; then
        info "GRUB_TIMEOUT también se define en:"
        printf '%s\n' "$overrides" | sed 's/^/    /'
        info "Se omite este paso para no crear valores contradictorios."
        return 0
    fi

    if ! [[ "$current" =~ ^[0-9]+$ ]]; then
        info "GRUB_TIMEOUT no es un número (${current:-vacío}). Se omite."
        return 0
    fi

    echo "GRUB espera ahora ${current} s en cada arranque (estilo: ${style:-menu})."

    if (( current <= GRUB_TARGET_TIMEOUT )); then
        success "La espera ya es corta."
        return 0
    fi

    if lsblk -rno FSTYPE 2>/dev/null | grep -x ntfs >/dev/null; then
        echo
        info "Se detectaron particiones NTFS (Windows)."
        echo "    Con menos espera puedes seguir mostrando el menú pulsando Esc"
        echo "    al encender, o usar el menú de arranque del firmware del equipo."
    fi

    echo

    if ! confirm "¿Reducir la espera a ${GRUB_TARGET_TIMEOUT} segundos?"; then
        info "GRUB sin cambios."
        return 0
    fi

    if [[ "$MODE" == "dry-run" ]]; then
        echo "[DRY-RUN] GRUB_TIMEOUT=${GRUB_TARGET_TIMEOUT} en $GRUB_FILE y update-grub"
        return 0
    fi

    remember_file "$GRUB_FILE"

    sed -i -E "s/^GRUB_TIMEOUT=.*/GRUB_TIMEOUT=${GRUB_TARGET_TIMEOUT}/" -- "$GRUB_FILE"

    if update-grub; then
        success "Espera de GRUB: ${GRUB_TARGET_TIMEOUT} s."
    else
        error "update-grub falló. Restaurando el archivo original..."
        cp -a -- "$ORIGINALS_DIR$GRUB_FILE" "$GRUB_FILE"
        update-grub || true
    fi
}


# 5. Energía


step_power() {
    title "[5/7] PERFIL DE ENERGÍA"

    if ! command_exists powerprofilesctl; then
        info "power-profiles-daemon no está disponible."
        return 0
    fi

    local current

    current="$(powerprofilesctl get 2>/dev/null || true)"

    echo "Perfil actual: ${current:-desconocido}"

    if [[ "$current" == "performance" ]]; then
        success "Ya usa el perfil de máximo rendimiento."
        return 0
    fi

    if ! powerprofilesctl list 2>/dev/null | grep 'performance:' >/dev/null; then
        info "Este equipo no ofrece el perfil 'performance'."
        return 0
    fi

    if compgen -G "/sys/class/power_supply/BAT*" >/dev/null; then
        warning "Es un portátil: 'performance' gasta más batería."
    fi

    echo

    if confirm "¿Usar el perfil 'performance'?"; then
        if [[ "$MODE" == "dry-run" ]]; then
            echo "[DRY-RUN] powerprofilesctl set performance"
        else
            state_add "POWER|${current:-balanced}"

            if powerprofilesctl set performance; then
                success "Perfil de energía: performance."
            else
                state_remove "POWER|${current:-balanced}"
                warning "No se pudo cambiar el perfil de energía."
            fi
        fi
    fi
}


# 6. Journal


step_journald() {
    title "[6/7] TAMAÑO DE LOS LOGS DEL SISTEMA (JOURNAL)"

    journalctl --disk-usage 2>/dev/null || true

    if [[ -f "$JOURNALD_DROPIN" ]]; then
        success "Ya hay un límite configurado:"
        sed 's/^/    /' "$JOURNALD_DROPIN"
        return 0
    fi

    if grep -qE '^[[:space:]]*SystemMaxUse=' /etc/systemd/journald.conf 2>/dev/null; then
        info "journald.conf ya define SystemMaxUse. Se respeta."
        return 0
    fi

    echo
    echo "Propuesta: limitar los logs del sistema a $JOURNAL_MAX y borrar los"
    echo "registros más antiguos que superen ese tamaño."
    echo "Los logs del sistema no contienen tus archivos ni configuraciones."
    echo

    if ! confirm "¿Limitar el journal a $JOURNAL_MAX?"; then
        info "Journal sin cambios."
        return 0
    fi

    write_managed_file "$JOURNALD_DROPIN" "# Ubuntu Toolkit - límite de logs del sistema
[Journal]
SystemMaxUse=$JOURNAL_MAX"

    run systemctl restart systemd-journald
    run journalctl --vacuum-size="$JOURNAL_MAX"
}


# 7. Snap


step_snap() {
    title "[7/7] REVISIONES GUARDADAS DE SNAP"

    if ! command_exists snap; then
        info "Snap no está instalado."
        return 0
    fi

    local retain

    retain="$(snap get system refresh.retain 2>/dev/null || true)"

    echo "Revisiones que guarda Snap de cada aplicación: ${retain:-valor predeterminado}"

    if [[ "$retain" == "2" ]]; then
        success "Ya guarda solo 2 (la actual y la anterior)."
        return 0
    fi

    echo

    if confirm "¿Guardar solo 2 revisiones por aplicación (la actual y la anterior)?"; then
        if [[ "$MODE" == "dry-run" ]]; then
            echo "[DRY-RUN] snap set system refresh.retain=2"
        else
            state_add "SNAP_RETAIN|${retain:-unset}"

            if snap set system refresh.retain=2; then
                success "Snap guardará 2 revisiones."
            else
                state_remove "SNAP_RETAIN|${retain:-unset}"
                warning "No se pudo cambiar la configuración de Snap."
            fi
        fi
    fi

    echo
    echo "Las revisiones antiguas que ya existen se eliminan con:"
    echo "    $TOOLKIT_BIN space-cleanup"
}


# Estado


show_status() {
    title "ESTADO ACTUAL"

    echo "Memoria:"
    free -h
    echo
    echo "Swap:"
    swapon --show 2>/dev/null || true
    echo

    if zram_active; then
        success "ZRAM activo."
    else
        warning "ZRAM no está activo."
    fi

    echo
    echo "Parámetros de memoria:"

    local key

    for key in vm.swappiness vm.vfs_cache_pressure vm.dirty_background_ratio vm.dirty_ratio vm.page-cluster; do
        printf "    %-28s %s\n" "$key" "$(sysctl -n "$key" 2>/dev/null || echo '?')"
    done

    if command_exists powerprofilesctl; then
        echo
        echo "Perfil de energía: $(powerprofilesctl get 2>/dev/null || echo '?')"
    fi

    echo
    echo "Espera de GRUB: $(grep -E '^GRUB_TIMEOUT=' "$GRUB_FILE" 2>/dev/null | tail -n 1 | cut -d= -f2 || echo '?') s"

    echo
    echo "Servicios candidatos:"

    local entry
    local svc
    local state

    for entry in "${SERVICE_CANDIDATES[@]}"; do
        svc="${entry%%|*}"
        state="$(systemctl is-enabled "$svc" 2>/dev/null || true)"
        [[ -n "$state" && "$state" != "not-found" ]] || continue
        printf "    %-36s %s\n" "$svc" "$state"
    done

    echo

    if [[ -r "$STATE_FILE" && -s "$STATE_FILE" ]]; then
        echo "Cambios registrados por el optimizador:"
        sed 's/^/    /' "$STATE_FILE"
        echo
        echo "Para revertirlos: $RESTORE_CMD"
    elif [[ -d "$STATE_PARENT" && ! -x "$STATE_PARENT" ]] ||
         [[ -d "$STATE_DIR" && ! -x "$STATE_DIR" ]] ||
         [[ -e "$STATE_FILE" && ! -r "$STATE_FILE" ]]; then
        warning "El registro existe, pero hace falta sudo para leerlo:"
        echo "    sudo bash $SCRIPT_PATH --status"
    else
        echo "No hay cambios registrados por el optimizador."
    fi

    local swappiness

    swappiness="$(sysctl -n vm.swappiness 2>/dev/null || echo 0)"

    if [[ "$swappiness" =~ ^[0-9]+$ ]] && (( swappiness > 100 )) && ! zram_active; then
        echo
        warning "vm.swappiness es $swappiness pero ZRAM no está activo: el equipo usaría"
        warning "demasiado la swap en disco. Revierte con: $RESTORE_CMD"
    fi

    if command_exists systemd-analyze; then
        echo
        systemd-analyze 2>/dev/null | head -n 1 || true
    fi
}


# Revertir


# Revierte entrada por entrada. Lo que falle se queda en el registro,
# con sus originales, para poder reintentarlo.
restore_changes() {
    title "REVERTIR OPTIMIZACIONES"

    if [[ ! -s "$STATE_FILE" ]]; then
        info "No hay cambios registrados por el optimizador."
        return 0
    fi

    echo "Se desharán estos cambios:"
    echo
    sed 's/^/    /' "$STATE_FILE"
    echo

    if ! confirm "¿Revertir todos los cambios?"; then
        info "Operación cancelada."
        return 0
    fi

    local entries=()
    local failed=()
    local entry
    local kind
    local value
    local zram_ok=true
    local grub_entry=""
    local journald_entry=""

    mapfile -t entries < "$STATE_FILE"

    # ZRAM se apaga primero, mientras su configuración todavía existe.
    if state_has "BACKUP|$ZRAM_CONF" || state_has "CREATED|$ZRAM_CONF"; then
        if zram_active; then
            info "Apagando ZRAM (puede tardar si tiene datos)..."

            if stop_zram; then
                success "ZRAM apagado."
            else
                zram_ok=false
                warning "ZRAM sigue activo."
            fi
        fi
    fi

    for entry in "${entries[@]}"; do

        kind="${entry%%|*}"
        value="${entry#*|}"

        case "$kind" in

            BACKUP|CREATED)
                if [[ "$value" == "$ZRAM_CONF" && "$zram_ok" == false ]]; then
                    failed+=("$entry")
                    continue
                fi

                if [[ "$kind" == "BACKUP" ]]; then
                    if restore_file "$value"; then
                        success "Restaurado: $value"
                    else
                        warning "No se pudo restaurar $value"
                        failed+=("$entry")
                        continue
                    fi
                elif save_current_version "$value" && rm -f -- "$value"; then
                    success "Eliminado (no existía antes): $value"
                else
                    warning "No se pudo eliminar $value"
                    failed+=("$entry")
                    continue
                fi

                case "$value" in
                    "$GRUB_FILE")       grub_entry="$entry" ;;
                    "$JOURNALD_DROPIN") journald_entry="$entry" ;;
                esac
                ;;

            SERVICE)
                if set_unit_state "$value" enabled; then
                    success "Arranque automático restaurado: $value"
                else
                    warning "No se pudo reactivar $value"
                    failed+=("$entry")
                fi
                ;;

            POWER)
                if powerprofilesctl set "$value" 2>/dev/null; then
                    success "Perfil de energía restaurado: $value"
                else
                    warning "No se pudo restaurar el perfil de energía."
                    failed+=("$entry")
                fi
                ;;

            SNAP_RETAIN)
                if { [[ "$value" == "unset" ]] && snap unset system refresh.retain 2>/dev/null; } ||
                   { [[ "$value" != "unset" ]] && snap set system refresh.retain="$value" 2>/dev/null; }; then
                    success "Revisiones de Snap restauradas."
                else
                    warning "No se pudo restaurar la configuración de Snap."
                    failed+=("$entry")
                fi
                ;;

            PACKAGE)
                info "El paquete $value queda instalado, sin uso."
                echo "    Para quitarlo: sudo apt remove $value"
                ;;

            ALSO|SYSCTL)
                # Se procesan después: dependen de los pasos anteriores.
                ;;

            *)
                warning "Entrada desconocida en el registro: $entry"
                failed+=("$entry")
                ;;

        esac

    done

    if ! systemctl daemon-reload; then
        warning "systemctl daemon-reload falló."
    fi

    sysctl --system >/dev/null 2>&1 || true

    for entry in "${entries[@]}"; do

        kind="${entry%%|*}"
        value="${entry#*|}"

        case "$kind" in

            ALSO)
                if ! set_unit_state "${value%%=*}" "${value#*=}"; then
                    warning "No se pudo dejar ${value%%=*} como estaba."
                    failed+=("$entry")
                fi
                ;;

            SYSCTL)
                if ! sysctl -w "$value" >/dev/null 2>&1; then
                    warning "No se pudo restaurar $value"
                    failed+=("$entry")
                fi
                ;;

        esac

    done

    if [[ -n "$grub_entry" ]] && ! update-grub; then
        warning "update-grub falló."
        failed+=("$grub_entry")
    fi

    if [[ -n "$journald_entry" ]] && ! systemctl restart systemd-journald; then
        warning "No se pudo reiniciar systemd-journald."
        failed+=("$journald_entry")
    fi

    echo

    if (( ${#failed[@]} > 0 )); then

        if printf '%s\n' "${failed[@]}" > "$STATE_FILE.tmp" &&
           chmod 644 "$STATE_FILE.tmp" &&
           mv -f -- "$STATE_FILE.tmp" "$STATE_FILE"; then
            error "Quedan ${#failed[@]} cambios sin revertir:"
        else
            error "Quedan cambios sin revertir y no se pudo actualizar el registro:"
        fi

        printf '    %s\n' "${failed[@]}" >&2
        echo
        echo "Siguen anotados, con sus originales. Corrige la causa y reintenta:"
        echo "    $RESTORE_CMD"
        return 3

    fi

    mv -- "$STATE_FILE" "$STATE_DIR/restored-$TIMESTAMP.log" || return 1

    if [[ -d "$ORIGINALS_DIR" ]]; then
        mv -- "$ORIGINALS_DIR" "$STATE_DIR/originals-restored-$TIMESTAMP" || return 1
    fi

    success "Todos los cambios se revirtieron."

    if [[ -d "$PRE_RESTORE_DIR" ]]; then
        echo "Las versiones que había antes de revertir están en:"
        echo "    $PRE_RESTORE_DIR"
    fi

    echo "Los registros antiguos que borró el límite del journal no se recuperan."
}


# Resumen


show_summary() {
    title "RESUMEN"

    if [[ "$MODE" == "dry-run" ]]; then
        warning "MODO DRY-RUN: no se modificó nada."
        echo
        echo "Para aplicar (cada paso vuelve a pedir confirmación):"
        echo
        echo "    sudo $0"
        return 0
    fi

    if [[ -s "$STATE_FILE" ]]; then
        echo "Cambios registrados (acumulados):"
        echo
        sed 's/^/    /' "$STATE_FILE"
        echo
        echo "Copias de los archivos originales:"
        echo "    $ORIGINALS_DIR"
        echo
        echo "Para revertirlo todo:"
        echo "    $RESTORE_CMD"
        echo
        warning "Reinicia el equipo para que los cambios de arranque y servicios tengan efecto."
    else
        info "No se aplicó ningún cambio."
    fi

    echo
    echo "No se tocaron: /home, ~/.config, ~/.local, ~/.ssh, perfiles de navegador,"
    echo "configuración de VS Code y Git, datos de Docker ni bases de datos."

    if [[ -n "$LOG_FILE" ]]; then
        echo
        echo "Log: $LOG_FILE"
    fi
}


# Main


start_log

if [[ -t 1 ]]; then
    clear 2>/dev/null || true
fi

separator
echo "             UBUNTU TOOLKIT"
echo "             PERFORMANCE OPTIMIZER $SCRIPT_VERSION"
separator

echo
echo "Sistema:  $(lsb_release -sd 2>/dev/null || echo 'desconocido')"
echo "Kernel:   $(uname -r)"
echo "Usuario:  $USER_NAME"
echo "Modo:     $MODE"

if [[ "$MODE" == "dry-run" ]]; then
    echo
    warning "MODO DRY-RUN: solo se muestra el plan."
fi

case "$MODE" in

    status)
        show_status
        ;;

    restore)
        # Cada paso de la reversión comprueba su propio resultado.
        restore_changes || exit "$?"
        ;;

    *)
        step_zram
        step_sysctl
        step_services
        step_grub
        step_power
        step_journald
        step_snap
        show_summary
        ;;

esac
