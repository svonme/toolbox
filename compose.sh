#!/usr/bin/env bash

set -euo pipefail

SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
COMPOSE_FILE=''
COMPOSE_CMD=()

select_compose_file() {
    if [ -f "$SCRIPT_DIR/compose.yml" ]; then
        COMPOSE_FILE="$SCRIPT_DIR/compose.yml"
    elif [ -f "$SCRIPT_DIR/docker-compose.yml" ]; then
        COMPOSE_FILE="$SCRIPT_DIR/docker-compose.yml"
    else
        echo "错误: 未找到 Compose 文件: $SCRIPT_DIR/compose.yml 或 $SCRIPT_DIR/docker-compose.yml" >&2
        exit 1
    fi
}

require_runtime() {
    select_compose_file

    if ! command -v docker >/dev/null 2>&1; then
        echo "错误: 未找到 docker 命令." >&2
        exit 1
    fi

    if docker compose version >/dev/null 2>&1; then
        COMPOSE_CMD=(docker compose)
    elif command -v docker-compose >/dev/null 2>&1; then
        COMPOSE_CMD=(docker-compose)
    else
        echo "错误: 未找到可用的 Compose 命令, 请安装 docker compose 或 docker-compose." >&2
        exit 1
    fi

}

compose() {
    "${COMPOSE_CMD[@]}" -f "$COMPOSE_FILE" "$@"
}

get_container_names() {
    awk '
        /^[[:space:]]*#/ { next }
        /^[[:space:]]*container_name[[:space:]]*:/ {
            value = $0
            sub(/^[^:]*:[[:space:]]*/, "", value)
            gsub(/^[[:space:]]+|[[:space:]]+$/, "", value)
            gsub(/\042/, "", value)
            print value
        }
    ' "$COMPOSE_FILE"
}

get_container_name() {
    local -a container_names
    local container_name

    while IFS= read -r container_name; do
        container_names+=("$container_name")
    done < <(get_container_names)

    if [ "${#container_names[@]}" -eq 0 ]; then
        echo "错误: 无法从 $COMPOSE_FILE 读取 container_name." >&2
        exit 1
    fi

    printf '%s\n' "${container_names[0]}"
}

select_container_name() {
    local -a container_names
    local container_name
    local selection
    local index

    while IFS= read -r container_name; do
        container_names+=("$container_name")
    done < <(get_container_names)

    if [ "${#container_names[@]}" -eq 0 ]; then
        echo "错误: 无法从 $COMPOSE_FILE 读取 container_name." >&2
        exit 1
    fi

    if [ "${#container_names[@]}" -eq 1 ]; then
        printf '%s\n' "${container_names[0]}"
        return
    fi

    echo "检测到多个容器, 请选择要执行命令的目标容器: " >&2
    for index in "${!container_names[@]}"; do
        printf '  %d) %s\n' "$((index + 1))" "${container_names[$index]}" >&2
    done

    while true; do
        printf '请输入编号 [1-%d]: ' "${#container_names[@]}" >&2
        if ! IFS= read -r selection; then
            echo >&2
            echo "错误: 未读取到有效选择." >&2
            exit 1
        fi

        if [[ "$selection" =~ ^[0-9]+$ ]] \
            && [ "$selection" -ge 1 ] \
            && [ "$selection" -le "${#container_names[@]}" ]; then
            printf '%s\n' "${container_names[$((selection - 1))]}"
            return
        fi

        echo "输入无效, 请输入列表中的编号." >&2
    done
}

start() {
    compose up -d
}

stop() {
    compose down
}

restart() {
    local container_name
    local running_container
    local existing_container

    container_name="$(get_container_name)"
    running_container="$(docker ps --filter "name=^/${container_name}$" --format '{{.Names}}')"
    existing_container="$(docker ps -a --filter "name=^/${container_name}$" --format '{{.Names}}')"

    if [ "$running_container" = "$container_name" ]; then
        echo "容器 $container_name 正在运行, 执行 stop 后再 start."
        stop
    elif [ "$existing_container" = "$container_name" ]; then
        echo "容器 $container_name 已存在但未运行, 直接执行 start."
    else
        echo "Docker 中不存在容器 $container_name, 直接执行 start."
    fi

    start
}

exec_container_command() {
    local container_name
    local running

    container_name="$(select_container_name)"

    if ! docker container inspect "$container_name" >/dev/null 2>&1; then
        echo "错误: 容器 $container_name 不存在, 请先执行: $0 start" >&2
        exit 1
    fi

    running="$(docker inspect -f '{{.State.Running}}' "$container_name")"
    if [ "$running" != "true" ]; then
        echo "错误: 容器 $container_name 当前未运行, 请先执行: $0 start" >&2
        exit 1
    fi

    docker exec -it "$container_name" nginx "$@"
}

usage() {
    echo "用法: $0 {start|stop|restart|nginx [参数...]}"
    echo
    echo "命令:"
    echo "  start      使用 docker compose 或 docker-compose 启动服务"
    echo "  stop       使用 docker compose 或 docker-compose 停止并删除服务容器"
    echo "  restart    重启 Compose 服务"
    echo "  nginx      选择目标容器后执行 nginx 命令, 后续参数原样传递"
    echo "  -h, --help 显示帮助信息"
    echo
    echo "示例:"
    echo "  $0 start"
    echo "  $0 restart"
    echo "  $0 nginx -t"
    echo "  $0 nginx -T"
    echo "  $0 nginx -s reload"
}

case "${1:-}" in
    -h|--help|help)
        usage
        exit 0
        ;;
esac

require_runtime

case "${1:-}" in
    start)
        start
        ;;
    stop)
        stop
        ;;
    restart)
        restart
        ;;
    nginx)
        exec_container_command "${@:2}"
        ;;
    *)
        usage >&2
        exit 1
        ;;
esac
