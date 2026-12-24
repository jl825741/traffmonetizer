
#!/usr/bin/env bash
#
# TraffMonetizer CLI v2
# Long-running installation and upgrade manager
#
# GitHub: https://github.com/jl825741/traffmonetizer
#
# Usage:
#   bash install.sh
#   bash install.sh install
#   bash install.sh upgrade
#   bash install.sh status
#   bash install.sh logs
#   bash install.sh restart
#   bash install.sh watchtower
#

set -Eeuo pipefail
umask 077

# ==================================================
# Configuration
# ==================================================

CONTAINER_NAME="tm"
VOLUME_NAME="tm-data"
IMAGE_REPO="traffmonetizer/cli_v2"

# Replace with your newly generated token.
TOKEN="1LarMgJQPMhRS9FzfCZlkEtA8GVHP7zoDE04IYarLl4="

CONFIG_DIR="/etc/traffmonetizer"
TOKEN_FILE="${CONFIG_DIR}/token"
BACKUP_DIR="/var/backups/traffmonetizer"
WATCHTOWER_NAME="tm-watchtower"

# ==================================================
# Output
# ==================================================

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m'

info()    { echo -e "${BLUE}[INFO]${NC} $*"; }
success() { echo -e "${GREEN}[OK]${NC} $*"; }
warn()    { echo -e "${YELLOW}[WARN]${NC} $*"; }
error()   { echo -e "${RED}[ERROR]${NC} $*" >&2; }
die()     { error "$*"; exit 1; }

# ==================================================
# System checks
# ==================================================

require_root() {
    [[ "$EUID" -eq 0 ]] || die "请使用 root 或 sudo 运行。"
}

check_os() {
    [[ -r /etc/os-release ]] || die "无法识别操作系统。"
    . /etc/os-release

    case "${ID:-}" in
        debian|ubuntu)
            info "操作系统：${PRETTY_NAME}"
            ;;
        *)
            die "仅支持 Debian / Ubuntu。"
            ;;
    esac

    command -v systemctl >/dev/null 2>&1 ||
        die "当前系统不支持 systemd。"
}

check_arch() {
    case "$(uname -m)" in
        x86_64|amd64)
            IMAGE_TAG="latest"
            ;;
        aarch64|arm64)
            IMAGE_TAG="arm64v8"
            ;;
        armv7l|armv7)
            IMAGE_TAG="arm32v7"
            ;;
        *)
            die "不支持的 CPU 架构：$(uname -m)"
            ;;
    esac

    IMAGE="${IMAGE_REPO}:${IMAGE_TAG}"
    info "镜像：${IMAGE}"
}

# ==================================================
# Docker installation
# ==================================================

install_docker() {
    if ! command -v docker >/dev/null 2>&1; then
        info "正在安装 Docker..."

        apt-get update
        apt-get install -y ca-certificates curl

        local installer
        installer="$(mktemp)"

        curl -fsSL https://get.docker.com -o "$installer"
        sh "$installer"
        rm -f "$installer"
    else
        success "Docker 已安装：$(docker --version)"
    fi

    systemctl enable --now docker

    docker info >/dev/null 2>&1 ||
        die "Docker 服务启动失败。"

    success "Docker 服务正常。"
}

# ==================================================
# Token configuration
# ==================================================

prepare_token() {
    [[ -n "$TOKEN" ]] ||
        die "请在脚本中配置 TOKEN。"

    mkdir -p "$CONFIG_DIR"
    chmod 700 "$CONFIG_DIR"

    printf '%s' "$TOKEN" > "$TOKEN_FILE"
    chmod 600 "$TOKEN_FILE"

    success "Token 配置完成。"
}

# ==================================================
# Data volume
# ==================================================

prepare_volume() {
    docker volume inspect "$VOLUME_NAME" >/dev/null 2>&1 ||
        docker volume create "$VOLUME_NAME" >/dev/null

    success "数据卷：${VOLUME_NAME}"
}

# ==================================================
# Backup
# ==================================================

backup_container() {
    local stamp
    stamp="$(date +%Y%m%d-%H%M%S)"

    mkdir -p "$BACKUP_DIR"
    chmod 700 "$BACKUP_DIR"

    info "正在备份旧容器..."

    docker export "$CONTAINER_NAME" \
        -o "${BACKUP_DIR}/tm-${stamp}.tar"

    docker commit "$CONTAINER_NAME" \
        "tm-rollback:${stamp}" >/dev/null

    success "备份完成：${BACKUP_DIR}"
}

# ==================================================
# Existing container inspection
# ==================================================

inspect_existing_container() {
    if ! docker container inspect "$CONTAINER_NAME" >/dev/null 2>&1; then
        return
    fi

    info "检测到已有 tm 容器。"

    local mount_type
    mount_type="$(docker inspect -f \
        '{{range .Mounts}}{{if eq .Destination "/var/lib/tm"}}{{.Type}}{{end}}{{end}}' \
        "$CONTAINER_NAME")"

    local mount_name
    mount_name="$(docker inspect -f \
        '{{range .Mounts}}{{if eq .Destination "/var/lib/tm"}}{{if eq .Type "volume"}}{{.Name}}{{end}}{{end}}{{end}}' \
        "$CONTAINER_NAME")"

    if [[ "$mount_type" == "volume" && -n "$mount_name" ]]; then
        VOLUME_NAME="$mount_name"
        success "发现原有数据卷：${VOLUME_NAME}"
    elif [[ "$mount_type" == "bind" ]]; then
        die "旧容器使用 bind mount。请先人工备份并迁移数据。"
    else
        warn "旧容器没有持久化数据卷。"
        warn "迁移可能导致设备重新注册。"

        read -rp "是否备份旧容器并继续？输入 YES 确认: " answer
        [[ "$answer" == "YES" ]] ||
            die "操作已取消。"

        backup_container
    fi
}

# ==================================================
# Deploy
# ==================================================

deploy() {
    require_root
    check_os
    check_arch
    install_docker
    prepare_token

    local old_container=""

    if docker container inspect "$CONTAINER_NAME" >/dev/null 2>&1; then
        inspect_existing_container

        old_container="tm-rollback-$(date +%Y%m%d-%H%M%S)"

        info "停止旧容器..."
        docker stop "$CONTAINER_NAME" >/dev/null || true

        info "保留旧容器：${old_container}"
        docker rename "$CONTAINER_NAME" "$old_container"
    fi

    prepare_volume

    info "正在拉取官方镜像..."
    docker pull "$IMAGE"

    info "正在创建新容器..."

    if ! docker run -d \
        --name "$CONTAINER_NAME" \
        --restart unless-stopped \
        -e HOME=/var/lib/tm \
        -v "${VOLUME_NAME}:/var/lib/tm" \
        "$IMAGE" \
        --token "$TOKEN" start accept >/dev/null; then

        error "容器创建失败。"

        if [[ -n "$old_container" ]]; then
            docker rename "$old_container" "$CONTAINER_NAME"
            docker start "$CONTAINER_NAME" >/dev/null || true
            warn "已尝试恢复旧容器。"
        fi

        return 1
    fi

    sleep 5

    if [[ "$(docker inspect -f '{{.State.Running}}' "$CONTAINER_NAME")" != "true" ]]; then
        error "容器未能正常运行。"
        docker logs --tail 80 "$CONTAINER_NAME" || true

        docker rm -f "$CONTAINER_NAME" >/dev/null 2>&1 || true

        if [[ -n "$old_container" ]]; then
            docker rename "$old_container" "$CONTAINER_NAME"
            docker start "$CONTAINER_NAME" >/dev/null || true
        fi

        return 1
    fi

    success "TraffMonetizer 已成功部署。"

    echo
    docker ps --filter "name=^/${CONTAINER_NAME}$"

    if [[ -n "$old_container" ]]; then
        warn "旧容器仍保留：${old_container}"
        warn "确认新容器运行正常后再手动删除旧容器。"
    fi
}

# ==================================================
# Status
# ==================================================

show_status() {
    require_root

    echo
    echo "========== Container =========="
    docker ps -a --filter "name=tm"

    echo
    echo "========== Restart Policy =========="
    docker inspect -f \
        '{{.HostConfig.RestartPolicy.Name}}' "$CONTAINER_NAME" \
        2>/dev/null || true

    echo
    echo "========== Data Volume =========="
    docker inspect -f \
        '{{range .Mounts}}{{.Type}} {{.Name}} -> {{.Destination}}{{println}}{{end}}' \
        "$CONTAINER_NAME" 2>/dev/null || true

    echo
    echo "========== Resource Usage =========="
    docker stats --no-stream "$CONTAINER_NAME" 2>/dev/null || true

    echo
    echo "========== Recent Logs =========="
    docker logs --tail 30 "$CONTAINER_NAME" 2>&1 || true
}

# ==================================================
# Logs
# ==================================================

show_logs() {
    require_root
    docker logs --tail 100 -f "$CONTAINER_NAME"
}

# ==================================================
# Restart
# ==================================================

restart_agent() {
    require_root
    docker restart "$CONTAINER_NAME"
    success "容器已重启。"
}

# ==================================================
# Watchtower
# ==================================================

install_watchtower() {
    require_root

    warn "Watchtower 需要 Docker Socket 管理权限。"
    read -rp "是否安装自动更新服务？输入 YES 确认: " answer

    [[ "$answer" == "YES" ]] || {
        info "已取消。"
        return
    }

    docker pull nickfedor/watchtower:latest

    docker rm -f "$WATCHTOWER_NAME" >/dev/null 2>&1 || true

    docker run -d \
        --name "$WATCHTOWER_NAME" \
        --restart unless-stopped \
        -v /var/run/docker.sock:/var/run/docker.sock \
        -e WATCHTOWER_CLEANUP=true \
        -e WATCHTOWER_POLL_INTERVAL=21600 \
        nickfedor/watchtower:latest \
        "$CONTAINER_NAME" >/dev/null

    success "自动更新服务已启动，每 6 小时检查一次。"
}

# ==================================================
# Main menu
# ==================================================

menu() {
    echo
    echo "======================================"
    echo "       TraffMonetizer CLI v2"
    echo "======================================"
    echo "1. 首次安装 / 重新部署"
    echo "2. 手动升级"
    echo "3. 查看运行状态"
    echo "4. 实时查看日志"
    echo "5. 重启容器"
    echo "6. 安装自动更新服务"
    echo "0. 退出"
    echo "======================================"

    read -rp "请选择操作: " choice

    case "$choice" in
        1) deploy ;;
        2) deploy ;;
        3) show_status ;;
        4) show_logs ;;
        5) restart_agent ;;
        6) install_watchtower ;;
        0) exit 0 ;;
        *) die "无效选项。" ;;
    esac
}

# ==================================================
# Entry
# ==================================================

main() {
    case "${1:-menu}" in
        install|upgrade)
            deploy
            ;;
        status)
            show_status
            ;;
        logs)
            show_logs
            ;;
        restart)
            restart_agent
            ;;
        watchtower)
            install_watchtower
            ;;
        menu)
            menu
            ;;
        *)
            echo "Usage: $0 [install|upgrade|status|logs|restart|watchtower]"
            exit 1
            ;;
    esac
}

main "$@"
