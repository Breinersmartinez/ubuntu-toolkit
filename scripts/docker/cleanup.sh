#!/usr/bin/env bash

# ============================================================
# Ubuntu Toolkit - Docker Safe Cleanup
# Version: 0.2.0
#
# Libera espacio de Docker sin perder datos.
#
# Filosofía:
#   - NUNCA borra volúmenes. Solo se listan.
#   - No detiene ni borra contenedores en ejecución.
#   - Imágenes y contenedores se eligen UNO A UNO: una imagen
#     construida por ti no se puede volver a descargar.
#   - Los contenedores con volúmenes anónimos están protegidos: sin
#     el contenedor no se sabría a quién pertenecen esos datos.
#   - Permite dry-run.
#
# Uso:
#   ./cleanup.sh
#   ./cleanup.sh --dry-run
#   ./cleanup.sh --safe               Solo caché de construcción, sin preguntas
#   ./cleanup.sh --context NOMBRE     Usar un contexto concreto
#                                     (default = Docker Engine,
#                                      desktop-linux = Docker Desktop)
# ============================================================

set -Eeuo pipefail

SCRIPT_NAME="$(basename "$0")"
SCRIPT_VERSION="0.2.0"

DRY_RUN=false
SAFE_ONLY=false
CONTEXT=""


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


# Funciones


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
    echo
}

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

show_help() {
    cat <<EOF

Ubuntu Toolkit - Docker Safe Cleanup

Versión: $SCRIPT_VERSION

Uso:

    ./$SCRIPT_NAME
    ./$SCRIPT_NAME --dry-run
    ./$SCRIPT_NAME --safe
    ./$SCRIPT_NAME --context default
    ./$SCRIPT_NAME --context desktop-linux

Opciones:

    --dry-run           Mostrar qué se haría sin borrar nada.
    --safe              Limpiar solo la caché de construcción, sin preguntar.
    --context NOMBRE    Contexto de Docker (ver: docker context ls).

Este script NUNCA borra volúmenes de Docker.

EOF
}

on_error() {
    local exit_code=$?
    error "Error en la línea $1 (código $exit_code)."
    exit "$exit_code"
}

trap 'on_error $LINENO' ERR


# Argumentos


while [[ $# -gt 0 ]]; do
    case "$1" in
        --dry-run)
            DRY_RUN=true
            shift
            ;;
        --safe)
            SAFE_ONLY=true
            shift
            ;;
        --context)
            if [[ $# -lt 2 ]]; then
                error "--context requiere un nombre."
                exit 1
            fi
            CONTEXT="$2"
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


# Comprobaciones


if ! command -v docker >/dev/null 2>&1; then
    error "Docker no está instalado."
    exit 1
fi

if [[ -z "$CONTEXT" && "$SAFE_ONLY" == false && -t 0 ]]; then

    mapfile -t contexts < <(docker context ls --format '{{.Name}}' 2>/dev/null || true)

    if (( ${#contexts[@]} > 1 )); then

        current="$(docker context show 2>/dev/null || echo default)"

        echo
        echo "Contextos de Docker disponibles:"
        echo
        docker context ls 2>/dev/null | sed 's/^/    /' || true
        echo
        echo "    default        = Docker Engine (datos en /var/lib/docker, partición /)"
        echo "    desktop-linux  = Docker Desktop (disco virtual en ~/.docker/desktop)"
        echo

        read -rp "¿Qué contexto quieres limpiar? [$current]: " CONTEXT
        CONTEXT="${CONTEXT:-$current}"

    fi

fi

DOCKER=(docker)

if [[ -n "$CONTEXT" ]]; then
    DOCKER+=(--context "$CONTEXT")
fi

if ! "${DOCKER[@]}" info >/dev/null 2>&1; then
    error "No se puede conectar con Docker${CONTEXT:+ (contexto $CONTEXT)}."
    echo
    echo "Posibles causas:"
    echo "  - El servicio no está en marcha:   sudo systemctl start docker"
    echo "  - Docker Desktop está cerrado."
    echo "  - Tu usuario no está en el grupo docker."
    exit 1
fi

run_docker() {
    if [[ "$DRY_RUN" == true ]]; then
        echo "[DRY-RUN] ${DOCKER[*]} $*"
        return 0
    fi

    "${DOCKER[@]}" "$@"
}


# Estado inicial


title "DOCKER SAFE CLEANUP ${SCRIPT_VERSION}"

echo "Contexto: ${CONTEXT:-$(docker context show 2>/dev/null || echo default)}"

if [[ "$DRY_RUN" == true ]]; then
    echo
    warning "MODO DRY-RUN: no se borrará nada."
fi

echo
echo "Uso de espacio actual:"
echo
"${DOCKER[@]}" system df

echo
echo "Contenedores en ejecución (no se tocan):"
echo

running="$("${DOCKER[@]}" ps --format '    {{.Names}}  ({{.Image}})' 2>/dev/null || true)"

if [[ -n "$running" ]]; then
    printf '%s\n' "$running"
else
    echo "    (ninguno)"
fi


# Pide números ("1,3,5") y deja en SELECTED los índices válidos.
# ENTER no selecciona nada. No existe la opción "todos".
SELECTED=()

ask_selection() {
    local prompt="$1"
    local total="$2"
    local answer=""
    local number
    local parts=()

    SELECTED=()

    if [[ "$DRY_RUN" == true ]]; then
        echo "[DRY-RUN] Se preguntaría qué números borrar. Por defecto, ninguno."
        return 0
    fi

    read -rp "$prompt (p. ej. 1,3; ENTER = ninguno): " answer || true

    IFS=',' read -ra parts <<< "$answer"

    for number in "${parts[@]}"; do
        number="${number// /}"

        if [[ "$number" =~ ^[0-9]{1,5}$ ]] && (( 10#$number >= 1 && 10#$number <= total )); then
            SELECTED+=("$((10#$number - 1))")
        elif [[ -n "$number" ]]; then
            warning "Se ignora: $number"
        fi
    done
}


# 1. Caché de construcción


title "1. CACHÉ DE CONSTRUCCIÓN"

echo "Capas intermedias de 'docker build'. Se regeneran al volver a construir"
echo "(la siguiente construcción tardará más)."

if [[ "$SAFE_ONLY" == true ]] || confirm "¿Vaciar la caché de construcción?"; then
    run_docker builder prune -af
fi


# 2-3. Elementos que conviene revisar


if [[ "$SAFE_ONLY" == false ]]; then

    title "2. IMÁGENES SIN CONTENEDOR"

    # Imágenes que usa algún contenedor, aunque esté detenido.
    used_ids=""

    mapfile -t container_ids < <("${DOCKER[@]}" ps -aq)

    if (( ${#container_ids[@]} > 0 )); then
        used_ids="$("${DOCKER[@]}" inspect -f '{{.Image}}' "${container_ids[@]}")"
    fi

    image_refs=()
    image_labels=()

    while IFS='|' read -r id ref size; do

        [[ -n "$id" ]] || continue

        if grep -Fqx -- "$id" <<< "$used_ids"; then
            continue
        fi

        project="$("${DOCKER[@]}" image inspect -f '{{index .Config.Labels "com.docker.compose.project"}}' "$id" 2>/dev/null || true)"

        # Sin nombre no hay forma de saber de qué es: se usa el ID.
        if [[ "$ref" == *"<none>"* ]]; then
            image_refs+=("$id")
            label="(sin nombre) ${id:7:12}  $size"
        else
            image_refs+=("$ref")
            label="$ref  $size"
        fi

        if [[ -n "$project" ]]; then
            label+="  [CONSTRUIDA por Compose: $project]"
        fi

        image_labels+=("$label")

    done < <("${DOCKER[@]}" images --no-trunc --format '{{.ID}}|{{.Repository}}:{{.Tag}}|{{.Size}}')

    if (( ${#image_refs[@]} == 0 )); then
        success "No hay imágenes sin contenedor."
    else

        for i in "${!image_labels[@]}"; do
            printf '  %3d) %s\n' "$((i + 1))" "${image_labels[$i]}"
        done

        echo
        warning "Las imágenes públicas se pueden volver a descargar. Las CONSTRUIDAS por"
        warning "ti NO: solo se recuperan si conservas su código y su Dockerfile. La marca"
        warning "de Compose ayuda, pero una imagen sin marca también puede ser tuya."

        ask_selection "Imágenes a borrar" "${#image_refs[@]}"

        if (( ${#SELECTED[@]} > 0 )); then

            echo
            echo "Se borrarán:"

            for i in "${SELECTED[@]}"; do
                echo "    ${image_labels[$i]}"
            done

            if confirm "¿Confirmas?"; then
                # Sin -f: Docker rechaza las que use algún contenedor.
                for i in "${SELECTED[@]}"; do
                    run_docker image rm "${image_refs[$i]}" || warning "No se borró: ${image_refs[$i]}"
                done
            fi

        else
            info "No se borra ninguna imagen."
        fi

    fi

    title "3. CONTENEDORES DETENIDOS"

    removable=()
    removable_labels=()
    protected_labels=()

    while IFS= read -r name; do

        [[ -n "$name" ]] || continue

        mounts="$("${DOCKER[@]}" inspect -f '{{range .Mounts}}{{if eq .Type "volume"}}{{.Name}}{{"\n"}}{{end}}{{end}}' "$name")"
        image="$("${DOCKER[@]}" inspect -f '{{.Config.Image}}' "$name")"
        anonymous="$(grep -E '^[0-9a-f]{64}$' <<< "$mounts" || true)"

        if [[ -n "$anonymous" ]]; then
            protected_labels+=("$name  ($image)  volumen: $(head -n 1 <<< "$anonymous")")
        else
            removable+=("$name")
            removable_labels+=("$name  ($image)  volúmenes: $(paste -sd ' ' <<< "${mounts:-ninguno}")")
        fi

    done < <("${DOCKER[@]}" ps -a --filter status=exited --filter status=created --format '{{.Names}}')

    if (( ${#protected_labels[@]} > 0 )); then
        echo "Protegidos (tienen datos en volúmenes anónimos; no se ofrecen para borrar):"
        echo
        printf '       %s\n' "${protected_labels[@]}"
        echo
    fi

    if (( ${#removable[@]} == 0 )); then
        success "No hay contenedores detenidos que se puedan borrar."
    else

        for i in "${!removable_labels[@]}"; do
            printf '  %3d) %s\n' "$((i + 1))" "${removable_labels[$i]}"
        done

        echo
        warning "Los datos guardados dentro de un contenedor (no en un volumen) se"
        warning "pierden al borrarlo. Sus volúmenes se conservan."

        ask_selection "Contenedores a borrar" "${#removable[@]}"

        if (( ${#SELECTED[@]} > 0 )); then

            echo
            echo "Se borrarán:"

            for i in "${SELECTED[@]}"; do
                echo "    ${removable_labels[$i]}"
            done

            if confirm "¿Confirmas?"; then
                # Sin -f (no toca los que estén en marcha) y sin -v (conserva volúmenes).
                for i in "${SELECTED[@]}"; do
                    run_docker rm "${removable[$i]}" || warning "No se borró: ${removable[$i]}"
                done
            fi

        else
            info "No se borra ningún contenedor."
        fi

    fi

fi


# Volúmenes: solo informe


title "VOLÚMENES (NO SE BORRAN)"

echo "Los volúmenes guardan datos de bases de datos y servicios."
echo "Este script no los borra nunca."

dangling="$("${DOCKER[@]}" volume ls -qf dangling=true 2>/dev/null || true)"

if [[ -n "$dangling" ]]; then

    named="$(printf '%s\n' "$dangling" | grep -vE '^[0-9a-f]{64}$' || true)"
    anonymous_count="$(printf '%s\n' "$dangling" | grep -cE '^[0-9a-f]{64}$' || true)"

    echo
    echo "Volúmenes que no usa ningún contenedor ahora mismo:"

    if [[ -n "$named" ]]; then
        echo
        echo "  Con nombre (suelen tener datos de proyectos, p. ej. bases de datos):"
        echo
        printf '%s\n' "$named" | sed 's/^/    /'
    fi

    if (( anonymous_count > 0 )); then
        echo
        echo "  Anónimos: $anonymous_count (creados automáticamente por contenedores)."
        echo "  Para verlos:  ${DOCKER[*]} volume ls -f dangling=true"
    fi

    echo
    echo "Revísalos uno a uno. Si estás seguro de que uno no tiene datos útiles:"
    echo
    echo "    docker volume rm NOMBRE"
else
    echo
    success "No hay volúmenes huérfanos."
fi


# Final


title "RESULTADO"

"${DOCKER[@]}" system df

if [[ "${CONTEXT:-}" == "desktop-linux" ]] ||
   [[ -z "$CONTEXT" && "$(docker context show 2>/dev/null || true)" == "desktop-linux" ]]; then
    echo
    info "Docker Desktop devuelve el espacio a tu disco de forma gradual."
    echo "     Para limitar su tamaño: Docker Desktop > Settings > Resources."
fi
