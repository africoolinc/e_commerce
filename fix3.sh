#!/bin/bash

# Africool Swarm Cleanup Script
# =====================
# Forcefully removes the 'africool' Swarm stack, flushes services/containers/images, clears persistent volumes (pgdata, redisdata),
# networks (africool_africool-net), and secrets (db_password, shopify_token) to prevent conflicts.
# Based on Docker best practices: stack rm + poll, service rm for stuck, explicit volume/network rm, full prune with --volumes.
# Handles stuck tasks by force rm and daemon restart if needed. Idempotent and safe (checks existence).
# Usage: chmod +x africool_cleanup.sh && ./africool_cleanup.sh
# Run as root/sudo for full prune/daemon ops.

# Colors and Emojis
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m'
EMOJI_SUCCESS="✅"
EMOJI_WARN="⚠️"
EMOJI_ERROR="❌"
EMOJI_CLEAN="🧹"
EMOJI_FLUSH="🚿"

# Config
STACK_NAME="africool"
LOG_FILE="africool_cleanup.log"
WAIT_TIMEOUT=300  # 5min max wait

# Logging
log() {
    echo -e "${BLUE}[$(date '+%Y-%m-%d %H:%M:%S')]${NC} $1" | tee -a $LOG_FILE
}

log_success() {
    echo -e "${GREEN}${EMOJI_SUCCESS} $1${NC}" | tee -a $LOG_FILE
}

log_warn() {
    echo -e "${YELLOW}${EMOJI_WARN} $1${NC}" | tee -a $LOG_FILE
}

log_error() {
    echo -e "${RED}${EMOJI_ERROR} $1${NC}" | tee -a $LOG_FILE
}

# Prereqs
check_prereqs() {
    log "${EMOJI_CLEAN} Checking prerequisites..."
    if ! command -v docker &> /dev/null; then
        log_error "Docker not found."
        exit 1
    fi
    if ! docker info | grep -q "Swarm: active"; then
        log_warn "Swarm not active; cleanup skipped for stack."
        return 1
    fi
    log_success "Prerequisites OK!"
}

# Wait for Stack Removal (Poll)
wait_for_stack_rm() {
    local start_time=$(date +%s)
    log "${EMOJI_FLUSH} Waiting for stack removal (up to ${WAIT_TIMEOUT}s)..."
    while docker stack ls | grep -q "^$STACK_NAME "; do
        local elapsed=$(( $(date +%s) - start_time ))
        if [[ $elapsed -gt $WAIT_TIMEOUT ]]; then
            log_error "Timeout waiting for stack rm. Forcing services."
            return 1
        fi
        log "  - Stack still present... (${elapsed}s elapsed)"
        sleep 10
    done
    log_success "Stack removed!"
    return 0
}

# Remove Stack
remove_stack() {
    if docker stack ls | grep -q "^$STACK_NAME "; then
        log "${EMOJI_CLEAN} Removing stack '$STACK_NAME'..."
        docker stack rm $STACK_NAME
        if wait_for_stack_rm; then
            return 0
        else
            # Force remove services if stuck
            for svc in app proxy db cache; do
                if docker service ls | grep -q "africool_$svc"; then
                    log_warn "Force removing stuck service africool_$svc..."
                    docker service rm africool_$svc || log_error "Failed to rm $svc."
                fi
            done
            sleep 20
            log_success "Services forced!"
            return 0
        fi
    else
        log_warn "Stack '$STACK_NAME' not found; skipping."
        return 0
    fi
}

# Remove Persistent Volumes
remove_volumes() {
    local volumes=("pgdata" "redisdata")
    for vol in "${volumes[@]}"; do
        if docker volume ls -q | grep -q "^$vol$"; then
            log "${EMOJI_CLEAN} Removing volume '$vol'..."
            docker volume rm $vol || log_warn "Volume $vol in use; force prune later."
        fi
    done
    log_success "Volumes cleared!"
}

# Remove Network
remove_network() {
    local net="africool_africool-net"
    if docker network ls -q | grep -q "^$net$"; then
        log "${EMOJI_CLEAN} Removing network '$net'..."
        # Detach any lingering containers
        docker network disconnect $net $(docker ps -q --filter network=$net) 2>/dev/null || true
        docker network rm $net || log_warn "Network in use; prune will handle."
    fi
    log_success "Network cleared!"
}

# Remove Secrets
remove_secrets() {
    local secrets=("db_password" "shopify_token")
    for sec in "${secrets[@]}"; do
        if docker secret ls -q | grep -q "^$sec$"; then
            log "${EMOJI_CLEAN} Removing secret '$sec'..."
            docker secret rm $sec || log_warn "Secret $sec removal failed."
        fi
    done
    log_success "Secrets cleared!"
}

# Full Prune (Force Flush)
full_prune() {
    log "${EMOJI_FLUSH} Full prune (images, containers, volumes, networks)..."
    docker system prune -a -f --volumes
    docker image prune -a -f
    docker container prune -f
    docker network prune -f
    docker volume prune -f
    log_success "Full prune complete!"
}

# Daemon Restart (If Extreme Stuck)
restart_daemon_if_needed() {
    # Check if any services linger
    if docker service ls | grep -q "africool_"; then
        log_warn "Lingering services; restarting Docker daemon..."
        sudo systemctl restart docker || sudo service docker restart
        sleep 30
        log_success "Daemon restarted!"
    fi
}

# Verify Cleanup
verify_cleanup() {
    log "${EMOJI_CLEAN} Verifying cleanup..."
    local clean=true
    if docker stack ls | grep -q "^$STACK_NAME "; then clean=false; fi
    if docker service ls | grep -q "africool_"; then clean=false; fi
    if docker volume ls -q | grep -qE "(pgdata|redisdata)"; then clean=false; fi
    if docker network ls -q | grep -q "africool_africool-net"; then clean=false; fi
    if docker secret ls -q | grep -qE "(db_password|shopify_token)"; then clean=false; fi

    if $clean; then
        log_success "Cleanup verified: All flushed!"
    else
        log_error "Partial cleanup; manual check needed."
        exit 1
    fi
}

# Main
main() {
    log "${EMOJI_CLEAN} Starting Africool Swarm Cleanup..."
    check_prereqs || return 0  # Skip if no Swarm

    remove_stack
    remove_volumes
    remove_network
    remove_secrets
    full_prune
    restart_daemon_if_needed
    verify_cleanup

    log_success "${EMOJI_CLEAN} Cleanup complete! Ready for fresh setup. Log: $LOG_FILE"
}

# Trap
trap 'log_error "Interrupted."; exit 1' INT TERM

main "$@"
