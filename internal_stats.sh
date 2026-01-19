#!/bin/bash

# Africool Network & Service Monitor Script
# =====================
# Monitors the 'africool_africool-net' overlay network for critical stats (containers, peers, subnets, uptime)
# and service health (replicas, current state, healthcheck status) for africool_app, africool_cache, africool_db, africool_proxy.
# Rates overall health (0-100%) based on replica health and network integrity.
# Logs to africool_monitor.log; runs in loop (default 30s interval).
# Based on Docker docs (network inspect, service ps) and community scripts (e.g., replication checks).
# Usage: chmod +x africool_monitor.sh && ./africool_monitor.sh [interval_secs]

# Colors and Emojis
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m'
EMOJI_SUCCESS="✅"
EMOJI_WARN="⚠️"
EMOJI_ERROR="❌"
EMOJI_MONITOR="📡"
EMOJI_NETWORK="🌐"
EMOJI_HEALTH="❤️"

# Config
LOG_FILE="africool_monitor.log"
NETWORK="africool_africool-net"
INTERVAL=${1:-30}  # Default 30s
SERVICES=("app" "cache" "db" "proxy")  # Short names for africool_*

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
    log "${EMOJI_MONITOR} Checking prerequisites..."
    if ! command -v docker &> /dev/null; then
        log_error "Docker not found."
        exit 1
    fi
    if ! docker info | grep -q "Swarm: active"; then
        log_error "Swarm not active."
        exit 1
    fi
    if ! docker network ls | grep -q $NETWORK; then
        log_error "Network $NETWORK not found."
        exit 1
    fi
    log_success "Prerequisites OK!"
}

# Inspect Network Stats
inspect_network() {
    log "${EMOJI_NETWORK} Inspecting network $NETWORK..."
    local inspect=$(docker network inspect $NETWORK --format '{{json .}}' 2>/dev/null)
    if [[ -z $inspect ]]; then
        log_error "Failed to inspect $NETWORK."
        return 1
    fi

    # Critical stats
    local containers=$(echo $inspect | jq '.Containers | length')
    local peers=$(echo $inspect | jq '.Peers | length')
    local subnets=$(echo $inspect | jq -r '.IPAM.Config[].Subnet' | tr '\n' ' ')
    local driver=$(echo $inspect | jq -r '.Driver')
    local scope=$(echo $inspect | jq -r '.Scope')

    log "  - Driver: $driver (Overlay)"
    log "  - Scope: $scope"
    log "  - Attached Containers: $containers"
    log "  - Peers (Multi-host): $peers"
    log "  - Subnets: $subnets"

    # Uptime proxy: Time since creation
    local created=$(echo $inspect | jq -r '.Created')
    local uptime_seconds=$(( $(date +%s) - $(date -d "$created" +%s) ))
    local uptime_min=$(( uptime_seconds / 60 ))
    log "  - Uptime: ${uptime_min}min"

    # Health rate for network: 100% if >0 containers, 50% if peers==0 (single-host OK)
    local net_health=100
    [[ $peers -eq 0 && $containers -gt 0 ]] && net_health=75  # Single-host warning
    [[ $containers -eq 0 ]] && net_health=0
    echo "NET_HEALTH=$net_health"  # For overall
}

# Check Service Health
check_service_health() {
    local svc_short=$1
    local svc_full="africool_${svc_short}"
    log "${EMOJI_HEALTH} Checking service $svc_full..."

    local replicas=$(docker service ls $svc_full --format '{{.Replicas}}' 2>/dev/null | cut -d'/' -f2)
    local current=$(docker service ls $svc_full --format '{{.Replicas}}' 2>/dev/null | cut -d'/' -f1)
    local state=$(docker service ps $svc_full --filter "desired-state=running" --format '{{.CurrentState}}' | head -1)

    if [[ -z $replicas ]]; then
        log_error "Service $svc_full not found."
        echo "SVC_${svc_short}_HEALTH=0"
        return 1
    fi

    local healthy=0
    if [[ $current -eq $replicas && $state == *"running"* ]]; then
        # Deeper health: Check built-in healthcheck via inspect
        local task_id=$(docker service ps $svc_full --filter "current-state=running" -q | head -1)
        if [[ -n $task_id ]]; then
            local health_status=$(docker inspect $task_id --format '{{.Status.Health.Status}}' 2>/dev/null)
            if [[ $health_status == "healthy" ]]; then
                healthy=100
                log_success "  - Replicas: $current/$replicas (Healthy)"
            elif [[ $health_status == "starting" ]]; then
                healthy=50
                log_warn "  - Replicas: $current/$replicas (Starting)"
            else
                healthy=0
                log_error "  - Replicas: $current/$replicas (Unhealthy)"
            fi
        else
            healthy=75  # Running but no healthcheck
            log_warn "  - Replicas: $current/$replicas (Running, no healthcheck)"
        fi
    else
        log_error "  - Replicas: $current/$replicas ($state)"
    fi

    echo "SVC_${svc_short}_HEALTH=$healthy"
}

# Calculate Overall Health Rating
rate_overall_health() {
    local net_health=$(inspect_network | grep "NET_HEALTH=" | cut -d= -f2)
    local total_svc_health=0
    local svc_count=0

    for svc in "${SERVICES[@]}"; do
        local svc_health=$(check_service_health $svc | grep "SVC_${svc}_HEALTH=" | cut -d= -f2)
        total_svc_health=$(( total_svc_health + svc_health ))
        ((svc_count++))
    done

    local avg_svc_health=$(( total_svc_health / svc_count ))
    local overall_health=$(( (net_health + avg_svc_health * 4) / 5 ))  # Weight services higher

    log "📊 Overall Health Rating: ${overall_health}%"
    if [[ $overall_health -ge 90 ]]; then
        log_success "System Optimal! 🌟"
    elif [[ $overall_health -ge 70 ]]; then
        log_warn "Monitor Closely ⚠️"
    else
        log_error "Action Required! 🚨"
    fi
}

# Main Loop
main() {
    check_prereqs
    log "${EMOJI_MONITOR} Starting Africool Monitor (Interval: ${INTERVAL}s)..."

    while true; do
        log "=== Monitor Cycle Start ==="
        rate_overall_health
        log "=== Monitor Cycle End ===\n"
        sleep $INTERVAL
    done
}

# Trap for clean exit
trap 'log "Monitor stopped."; exit 0' INT TERM

main "$@"
