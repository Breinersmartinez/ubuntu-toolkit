#!/usr/bin/env bash

# ============================================================
# Ubuntu Toolkit - Configuration Backup
# Version: 0.2.0
#
# Ubuntu 24.04 LTS
#
# Respalda tu CONFIGURACIÓN para poder
# restaurarla si algo sale mal, por ejemplo antes de optimizar
# el sistema.
#
# Filosofía:
#   - Backup selectivo
#   - No copiar claves SSH o GPG, contraseñas ni cookies de navegador
#     (los archivos copiados pueden contener tokens que tú pusiste)
#   - No copiar perfiles completos de aplicaciones
#   - No sobrescribir backups existentes
#   - Permitir dry-run
#   - Generar manifiesto, checksum SHA-256 e instrucciones
#   - El backup pertenece a tu usuario (no a root)
#
# Importante:
#   Esto NO sustituye un backup de tus archivos (Documentos,
#   proyectos, fotos). Para eso usa Déjà Dup o rsync a un
#   disco externo.
#
# Uso:
#
#   ./backup-config.sh                 (no requiere sudo)
#   ./backup-config.sh --dry-run
#   ./backup-config.sh --all
#   ./backup-config.sh --output /ruta/backup
#   ./backup-config.sh --include-ssh
#   ./backup-config.sh --include-vscode
#   ./backup-config.sh --include-brave
#   ./backup-config.sh --include-chrome
#   ./backup-config.sh --help
#
# ============================================================

set -Eeuo pipefail

# ------------------------------------------------------------
# Configuración
# ------------------------------------------------------------

SCRIPT_NAME="$(basename "$0")"
SCRIPT_VERSION="0.2.0"

USER_NAME="${SUDO_USER:-$(id -un)}"
USER_HOME="$(getent passwd "$USER_NAME" | cut -d: -f6 || true)"

if [[ -z "$USER_HOME" ]]; then
    echo "ERROR: no se pudo determinar el HOME del usuario." >&2
    exit 1
fi

USER_GROUP="$(id -gn "$USER_NAME")"

TIMESTAMP="$(date '+%Y%m%d_%H%M%S')"

DEFAULT_BACKUP_ROOT="$USER_HOME/ubuntu-toolkit-backups"
BACKUP_DIR="$DEFAULT_BACKUP_ROOT/backup-$TIMESTAMP"

DRY_RUN=false

INCLUDE_SSH=false
INCLUDE_VSCODE=false
INCLUDE_BRAVE=false
INCLUDE_CHROME=false

MANIFEST_FILE=""
CHECKSUM_FILE=""

# Códigos de salida: 0 = completo, 10 = cancelado, 11 = incompleto.
EXIT_CANCELLED=10
EXIT_INCOMPLETE=11

# Elementos que existen pero no se pudieron respaldar.
FAILURES=()

# ------------------------------------------------------------
# Colores
# ------------------------------------------------------------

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

# ------------------------------------------------------------
# Funciones
# ------------------------------------------------------------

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

section() {
    separator
    echo -e "${BLUE}$1${RESET}"
    separator
}

command_exists() {
    command -v "$1" >/dev/null 2>&1
}

confirm() {
    local prompt="$1"
    local answer

    read -rp "$prompt [y/N]: " answer

    [[ "$answer" =~ ^[YySs]$ ]]
}

# Ejecuta un comando como el usuario real (aunque el script se
# haya lanzado con sudo), para leer su configuración correcta.
as_user() {
    if [[ "$EUID" -eq 0 && "$USER_NAME" != "root" ]]; then
        runuser -u "$USER_NAME" -- \
            env HOME="$USER_HOME" USER="$USER_NAME" LOGNAME="$USER_NAME" \
                XDG_RUNTIME_DIR="/run/user/$(id -u "$USER_NAME")" "$@"
    else
        "$@"
    fi
}

short_path() {
    echo "${1/#$USER_HOME/\~}"
}

manifest() {
    echo "$1" >> "$MANIFEST_FILE"
}

# Copia un archivo o una carpeta conservando permisos y fechas.
#   backup_path ORIGEN RUTA_RELATIVA_EN_EL_BACKUP
backup_path() {
    local source="$1"
    local relative_path="$2"
    local destination="$BACKUP_DIR/$relative_path"

    if [[ ! -e "$source" ]]; then
        echo "  - No existe: $(short_path "$source")"
        return 0
    fi

    if [[ "$DRY_RUN" == true ]]; then
        echo "[DRY-RUN] $(short_path "$source") -> $relative_path"
        return 0
    fi

    mkdir -p "$(dirname "$destination")"

    if cp -a -- "$source" "$destination"; then
        success "Respaldado: $relative_path"
        manifest "$source -> $relative_path"
    else
        warning "Copia incompleta: $(short_path "$source")"
        FAILURES+=("$(short_path "$source")")
    fi
}

# Guarda la salida de un comando en el backup.
#   backup_command [--required] RUTA_RELATIVA comando args...
#
# --required: si falla, el backup se considera incompleto.
backup_command() {
    local required=false

    if [[ "$1" == "--required" ]]; then
        required=true
        shift
    fi

    local relative_path="$1"
    shift

    local destination="$BACKUP_DIR/$relative_path"

    if [[ "$DRY_RUN" == true ]]; then
        echo "[DRY-RUN] $* > $relative_path"
        return 0
    fi

    mkdir -p "$(dirname "$destination")"

    if "$@" > "$destination" 2>/dev/null && [[ -s "$destination" ]]; then
        success "Generado: $relative_path"
        manifest "$* -> $relative_path"
    else
        rm -f -- "$destination"

        if [[ "$required" == true ]]; then
            warning "No se pudo generar: $relative_path"
            FAILURES+=("$relative_path")
        else
            echo "  - No disponible: $relative_path"
        fi
    fi
}

# Copia Local State y los marcadores de cada perfil de un
# navegador basado en Chromium. Nunca copia cookies, contraseñas,
# historial ni sesiones.
backup_chromium_bookmarks() {
    local browser_name="$1"
    local base_dir="$2"
    local relative_base="$3"

    if [[ ! -d "$base_dir" ]]; then
        echo "  - $browser_name no encontrado."
        return 0
    fi

    backup_path "$base_dir/Local State" "$relative_base/Local State"

    local bookmarks
    local profile_name

    while IFS= read -r -d '' bookmarks; do
        profile_name="$(basename "$(dirname "$bookmarks")")"
        backup_path "$bookmarks" "$relative_base/$profile_name/Bookmarks"
    done < <(find "$base_dir" -mindepth 2 -maxdepth 2 -type f -name Bookmarks -print0 2>/dev/null)
}

# ------------------------------------------------------------
# Ayuda
# ------------------------------------------------------------

show_help() {
    cat <<EOF

Ubuntu Toolkit - Configuration Backup

Versión: $SCRIPT_VERSION

Uso:

    ./$SCRIPT_NAME
    ./$SCRIPT_NAME --dry-run
    ./$SCRIPT_NAME --all

No necesita sudo. Si se ejecuta con sudo, el backup se guarda
igualmente en tu carpeta personal y pertenece a tu usuario.

Opciones:

    --dry-run           Mostrar qué se respaldaría sin crear archivos.
    --output PATH       Directorio del backup.
    --all               Incluir todo lo opcional (las cuatro siguientes).
    --include-ssh       Respaldar ~/.ssh/config (NUNCA las claves).
    --include-vscode    Ajustes, atajos, snippets y lista de extensiones.
    --include-brave     Marcadores de cada perfil de Brave.
    --include-chrome    Marcadores de cada perfil de Google Chrome.
    --help              Mostrar esta ayuda.

Por defecto se respaldan:

    Shell:       ~/.bashrc ~/.profile ~/.bash_aliases ~/.zshrc ~/.zshenv
                 ~/.zprofile ~/.p10k.zsh ~/.oh-my-zsh/custom
    Git:         ~/.gitconfig ~/.gitignore_global ~/.config/git
    Escritorio:  ajustes de GNOME (dconf, también como texto),
                 GTK, carpetas de usuario, autoarranque, monitores
    Terminal:    tilix, terminator
    Sistema:     listas de paquetes APT/Snap/Flatpak, repositorios,
                 servicios habilitados, sysctl, GRUB, crontab

NO se respaldan nunca:

    claves SSH, GPG, contraseñas, cookies, sesiones e historial de
    navegadores, ~/.docker/config.json, archivos .env

Los archivos copiados pueden contener tokens que tú hayas escrito en
ellos: guarda el backup como privado.

Código de salida: 0 completo, 10 cancelado, 11 incompleto.

EOF
}

# ------------------------------------------------------------
# Argumentos
# ------------------------------------------------------------

while [[ $# -gt 0 ]]; do

    case "$1" in

        --dry-run)
            DRY_RUN=true
            shift
            ;;

        --all)
            INCLUDE_SSH=true
            INCLUDE_VSCODE=true
            INCLUDE_BRAVE=true
            INCLUDE_CHROME=true
            shift
            ;;

        --include-ssh)
            INCLUDE_SSH=true
            shift
            ;;

        --include-vscode)
            INCLUDE_VSCODE=true
            shift
            ;;

        --include-brave)
            INCLUDE_BRAVE=true
            shift
            ;;

        --include-chrome)
            INCLUDE_CHROME=true
            shift
            ;;

        --output)

            if [[ $# -lt 2 ]]; then
                error "--output requiere una ruta."
                exit 1
            fi

            BACKUP_DIR="$(realpath -m -- "$2")"
            shift 2
            ;;

        --help|-h)
            show_help
            exit 0
            ;;

        *)
            error "Argumento desconocido: $1"
            show_help
            exit 1
            ;;

    esac

done

# ------------------------------------------------------------
# Preparar backup
# ------------------------------------------------------------

if [[ "$DRY_RUN" == false ]]; then

    if [[ -e "$BACKUP_DIR" ]]; then
        error "El directorio de backup ya existe:"
        error "$BACKUP_DIR"
        echo
        echo "No se sobrescribirá."
        exit 1
    fi

    # La carpeta raíz de backups debe pertenecer al usuario.
    if [[ "$BACKUP_DIR" == "$DEFAULT_BACKUP_ROOT"/* ]]; then
        as_user mkdir -p -- "$DEFAULT_BACKUP_ROOT"
    fi

fi

# ------------------------------------------------------------
# Encabezado
# ------------------------------------------------------------

if [[ -t 1 ]]; then
    clear 2>/dev/null || true
fi

separator
echo "             UBUNTU TOOLKIT"
echo "             CONFIG BACKUP $SCRIPT_VERSION"
separator

echo
echo "Sistema:  $(lsb_release -sd 2>/dev/null || echo 'desconocido')"
echo "Usuario:  $USER_NAME"
echo "Home:     $USER_HOME"
echo "Destino:  $BACKUP_DIR"
echo "Fecha:    $(date)"

if [[ "$DRY_RUN" == true ]]; then
    echo
    warning "MODO DRY-RUN: no se crearán archivos."
fi

section "SEGURIDAD"

cat <<'EOF'

Este backup NO incluye:

  - claves privadas SSH ni GPG (~/.ssh/id_*, ~/.gnupg)
  - contraseñas, cookies, sesiones ni historial de navegadores
  - credenciales de Docker ni archivos .env de tus proyectos
  - tus documentos y proyectos (haz un backup aparte de ellos)

El contenido de los archivos copiados no se revisa: si guardaste un
token en ~/.zshrc o en los ajustes de VS Code, estará en el backup.
EOF

if [[ "$DRY_RUN" == false ]]; then

    echo

    if ! confirm "¿Crear el backup?"; then
        info "Backup cancelado. No se guardó nada."
        exit "$EXIT_CANCELLED"
    fi

    mkdir -p "$BACKUP_DIR"
    chmod 700 "$BACKUP_DIR"

    MANIFEST_FILE="$BACKUP_DIR/MANIFEST.txt"
    CHECKSUM_FILE="$BACKUP_DIR/SHA256SUMS"

    cat > "$MANIFEST_FILE" <<EOF
Ubuntu Toolkit - Configuration Backup

Version: $SCRIPT_VERSION
Date:    $(date)
User:    $USER_NAME
Home:    $USER_HOME
System:  $(lsb_release -sd 2>/dev/null || echo unknown)
Kernel:  $(uname -r)

------------------------------------------------------------
Files and directories (origen -> ruta en el backup):
------------------------------------------------------------

EOF

fi

# ------------------------------------------------------------
# 1. Shell
# ------------------------------------------------------------

section "[1/9] CONFIGURACIÓN DE SHELL"

for file in .bashrc .profile .bash_aliases .bash_profile .inputrc \
            .zshrc .zshenv .zprofile .zlogin .p10k.zsh; do
    [[ -e "$USER_HOME/$file" ]] && backup_path "$USER_HOME/$file" "home/$file"
done

backup_path "$USER_HOME/.oh-my-zsh/custom" "home/.oh-my-zsh/custom"

# ------------------------------------------------------------
# 2. Git
# ------------------------------------------------------------

section "[2/9] CONFIGURACIÓN DE GIT"

backup_path "$USER_HOME/.gitconfig" "home/.gitconfig"
backup_path "$USER_HOME/.gitignore_global" "home/.gitignore_global"

if [[ -d "$USER_HOME/.config/git" ]]; then
    backup_path "$USER_HOME/.config/git" "config/git"
fi

# ------------------------------------------------------------
# 3. Escritorio
# ------------------------------------------------------------

section "[3/9] CONFIGURACIÓN DEL ESCRITORIO"

backup_path "$USER_HOME/.config/user-dirs.dirs" "config/user-dirs.dirs"
backup_path "$USER_HOME/.config/user-dirs.locale" "config/user-dirs.locale"
backup_path "$USER_HOME/.config/mimeapps.list" "config/mimeapps.list"
backup_path "$USER_HOME/.config/monitors.xml" "config/monitors.xml"
backup_path "$USER_HOME/.config/gtk-3.0" "config/gtk-3.0"
backup_path "$USER_HOME/.config/gtk-4.0" "config/gtk-4.0"
backup_path "$USER_HOME/.config/autostart" "config/autostart"
backup_path "$USER_HOME/.config/dconf" "config/dconf"

# Copia en texto, fácil de restaurar con: dconf load / < dconf-dump.ini
if command_exists dconf; then
    backup_command --required "config/dconf-dump.ini" as_user dconf dump /
fi

if command_exists gnome-extensions; then
    backup_command "config/gnome-extensions.txt" as_user gnome-extensions list --enabled
fi

# ------------------------------------------------------------
# 4. Terminal
# ------------------------------------------------------------

section "[4/9] CONFIGURACIÓN DE TERMINAL"

echo "  GNOME Terminal se guarda dentro de dconf (paso anterior)."

for dir in tilix terminator kitty alacritty; do
    [[ -d "$USER_HOME/.config/$dir" ]] && backup_path "$USER_HOME/.config/$dir" "config/$dir"
done

# ------------------------------------------------------------
# 5. SSH
# ------------------------------------------------------------

section "[5/9] SSH"

if [[ "$INCLUDE_SSH" == true ]]; then
    backup_path "$USER_HOME/.ssh/config" "ssh/config"
    warning "Solo se respalda ~/.ssh/config. Las claves SSH nunca se copian."
else
    info "SSH omitido. Usa --include-ssh para respaldar ~/.ssh/config."
fi

# ------------------------------------------------------------
# 6. VS Code
# ------------------------------------------------------------

section "[6/9] VISUAL STUDIO CODE"

if [[ "$INCLUDE_VSCODE" == true ]]; then

    VSCODE_CONFIG="$USER_HOME/.config/Code/User"

    if [[ -d "$VSCODE_CONFIG" ]]; then

        # Solo configuración. Se excluyen History, workspaceStorage,
        # globalStorage y logs.
        for item in settings.json keybindings.json tasks.json snippets profiles; do
            [[ -e "$VSCODE_CONFIG/$item" ]] &&
                backup_path "$VSCODE_CONFIG/$item" "config/Code/User/$item"
        done

        if command_exists code; then
            backup_command --required "config/Code/extensions.txt" \
                as_user timeout 60 code --list-extensions
        fi

    else
        echo "  - VS Code no encontrado."
    fi

else
    info "VS Code omitido. Usa --include-vscode para incluirlo."
fi

# ------------------------------------------------------------
# 7. Navegadores
# ------------------------------------------------------------

section "[7/9] NAVEGADORES (MARCADORES)"

if [[ "$INCLUDE_BRAVE" == true ]]; then
    backup_chromium_bookmarks "Brave" \
        "$USER_HOME/.config/BraveSoftware/Brave-Browser" \
        "browsers/brave"
else
    info "Brave omitido. Usa --include-brave para respaldar sus marcadores."
fi

if [[ "$INCLUDE_CHROME" == true ]]; then
    backup_chromium_bookmarks "Google Chrome" \
        "$USER_HOME/.config/google-chrome" \
        "browsers/chrome"
else
    info "Chrome omitido. Usa --include-chrome para respaldar sus marcadores."
fi

echo
echo "  Nunca se copian cookies, contraseñas, historial ni sesiones."

# ------------------------------------------------------------
# 8. Paquetes
# ------------------------------------------------------------

section "[8/9] PAQUETES Y REPOSITORIOS"

backup_command --required "packages/apt-installed.txt" \
    dpkg-query -W -f='${binary:Package}\t${Version}\n'

backup_command --required "packages/apt-manual.txt" apt-mark showmanual

if command_exists snap; then
    backup_command "packages/snap.txt" snap list
fi

if command_exists flatpak; then
    backup_command "packages/flatpak.txt" flatpak list --app --columns=application,origin
fi

[[ -f /etc/apt/sources.list ]] && backup_path /etc/apt/sources.list "system/apt/sources.list"
backup_path /etc/apt/sources.list.d "system/apt/sources.list.d"

# ------------------------------------------------------------
# 9. Sistema
# ------------------------------------------------------------

section "[9/9] CONFIGURACIÓN DEL SISTEMA"

backup_command "system/systemd-enabled-services.txt" \
    systemctl list-unit-files --state=enabled --no-pager

backup_command "system/uname.txt" uname -a

[[ -f /etc/sysctl.conf ]] && backup_path /etc/sysctl.conf "system/sysctl.conf"
backup_path /etc/sysctl.d "system/sysctl.d"
backup_path /etc/default/grub "system/default-grub"

backup_command "system/crontab-$USER_NAME.txt" as_user crontab -l

# ------------------------------------------------------------
# Instrucciones de restauración
# ------------------------------------------------------------

if [[ "$DRY_RUN" == false ]]; then

    cat > "$BACKUP_DIR/RESTORE.txt" <<'EOF'
Ubuntu Toolkit - Cómo restaurar este backup
===========================================

Restaura solo lo que necesites. Revisa cada archivo antes.

Archivos de tu carpeta personal (home/):
    cp -a home/.zshrc ~/
    cp -a home/.gitconfig ~/

Ajustes de GNOME (fondo, atajos, terminal, extensiones...):
    dconf load / < config/dconf-dump.ini

Extensiones de VS Code:
    xargs -n 1 code --install-extension < config/Code/extensions.txt

Ajustes de VS Code:
    cp -a config/Code/User/. ~/.config/Code/User/

Marcadores de Brave o Chrome (con el navegador cerrado):
    cp browsers/brave/Default/Bookmarks ~/.config/BraveSoftware/Brave-Browser/Default/

Paquetes instalados manualmente (revisa la lista antes):
    sudo apt install $(cat packages/apt-manual.txt)

Configuración del sistema (system/): son copias de referencia.
Para deshacer las optimizaciones del toolkit usa:
    sudo bash /var/lib/ubuntu-toolkit/optimize/optimize.sh --restore
EOF

    manifest "RESTORE.txt (instrucciones)"

fi

# ------------------------------------------------------------
# Permisos y propietario
# ------------------------------------------------------------

if [[ "$DRY_RUN" == false ]]; then

    section "PERMISOS"

    if [[ "$EUID" -eq 0 && "$USER_NAME" != "root" ]] &&
       ! chown -R "$USER_NAME":"$USER_GROUP" "$BACKUP_DIR"; then
        warning "No se pudo hacer a $USER_NAME propietario del backup."
        FAILURES+=("propietario del backup")
    fi

    if chmod -R u+rwX,go-rwx "$BACKUP_DIR"; then
        success "Permisos aplicados: solo el propietario puede leerlo."
    else
        warning "No se pudieron restringir los permisos del backup."
        FAILURES+=("permisos del backup")
    fi

    # --------------------------------------------------------
    # Checksum
    # --------------------------------------------------------

    (
        cd "$BACKUP_DIR"

        find . \
            -type f \
            ! -name "SHA256SUMS" \
            -print0 |
            sort -z |
            xargs -0 -r sha256sum
    ) > "$CHECKSUM_FILE"

    chmod 600 "$CHECKSUM_FILE"

    if [[ "$EUID" -eq 0 && "$USER_NAME" != "root" ]]; then
        chown "$USER_NAME":"$USER_GROUP" "$CHECKSUM_FILE" || FAILURES+=("propietario de SHA256SUMS")
    fi

    # Comprobar que lo escrito se puede volver a leer.
    if (cd "$BACKUP_DIR" && sha256sum --check --quiet SHA256SUMS); then
        success "SHA-256 generado y comprobado."
    else
        warning "La comprobación SHA-256 falló."
        FAILURES+=("comprobación SHA-256")
    fi

fi

# ------------------------------------------------------------
# Resumen
# ------------------------------------------------------------

section "RESUMEN"

if [[ "$DRY_RUN" == true ]]; then

    echo
    warning "MODO DRY-RUN: no se creó ningún backup."
    echo
    echo "Ejecuta sin --dry-run para crearlo."

else

    echo
    echo "Backup:      $BACKUP_DIR"
    echo "Manifiesto:  $MANIFEST_FILE"
    echo "Restaurar:   $BACKUP_DIR/RESTORE.txt"
    echo "Tamaño:      $(du -sh "$BACKUP_DIR" | cut -f1)"
    echo "Archivos:    $(find "$BACKUP_DIR" -type f | wc -l)"
    echo
    warning "Guárdalo como PRIVADO: tus archivos de configuración (.zshrc, .gitconfig,"
    warning "ajustes de VS Code...) pueden contener tokens o contraseñas que tú pusiste."
    echo
    warning "Recuerda: tus documentos y proyectos necesitan un backup aparte"
    warning "(Déjà Dup o rsync a un disco externo)."

fi

separator
echo "UBUNTU TOOLKIT - CONFIG BACKUP $SCRIPT_VERSION"
separator

if (( ${#FAILURES[@]} > 0 )); then
    echo
    error "BACKUP INCOMPLETO. No se pudo respaldar:"
    printf '    %s\n' "${FAILURES[@]}" >&2
    exit "$EXIT_INCOMPLETE"
fi
