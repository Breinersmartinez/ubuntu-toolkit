# Limpieza segura de Docker

`cleanup.sh` libera espacio de Docker **sin borrar volúmenes**. En los volúmenes se guardan los datos de tus bases de datos y servicios (PostgreSQL, MySQL, Redis...), así que el script solo los lista.

## Uso

```bash
./scripts/docker/cleanup.sh                     # interactivo, pregunta en cada paso
./scripts/docker/cleanup.sh --dry-run           # ver qué haría, sin borrar nada
./scripts/docker/cleanup.sh --safe              # solo caché de construcción, sin preguntas
./scripts/docker/cleanup.sh --context default   # Docker Engine (/var/lib/docker)
./scripts/docker/cleanup.sh --context desktop-linux   # Docker Desktop
```

También desde la CLI:

```bash
./bin/ubuntu-toolkit docker-cleanup --dry-run
```

Si tienes Docker Engine y Docker Desktop instalados, el script pregunta qué contexto limpiar. Docker Engine guarda sus datos en la partición del sistema (`/`); Docker Desktop, en un disco virtual dentro de `~/.docker/desktop`.

## Qué limpia

| Paso | Qué es | ¿Se recupera? | En `--safe` |
|---|---|---|---|
| 1. Caché de construcción | Capas intermedias de `docker build` | Se regenera al construir | Sí |
| 2. Imágenes sin contenedor | Se eligen una a una | Las públicas, con `docker pull`. Las construidas por ti, solo si conservas su Dockerfile | No |
| 3. Contenedores detenidos | Se eligen uno a uno | No, si guardaste datos dentro | No |

## Qué no toca nunca

* Volúmenes (con o sin nombre)
* Redes: no ocupan espacio y los contenedores detenidos pueden necesitarlas
* Contenedores en ejecución
* Contenedores con volúmenes anónimos: sin ellos no se sabría a quién pertenecen esos datos
* Imágenes que usa algún contenedor, aunque esté detenido

Si estás seguro de que un volumen no tiene datos útiles, bórralo a mano:

```bash
docker volume ls -f dangling=true
docker volume rm NOMBRE
```
