#!/bin/bash

# Africool Fix Script
# =====================
# Diagnoses and resolves common Docker Swarm errors like stuck preparing tasks, 0/1 replicas,
# update pauses, and OCI runtime failures based on research (e.g., image pull issues, disk space,
# command syntax, app crashes). Includes auto-fixes like pruning, manual pulls, rollbacks, and restarts.
# Usage: chmod +x africool_fix.sh && ./africool_fix.sh
# Run as root/sudo if needed for daemon restarts.

# Colors and Emojis (same as test script)
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m'
EMOJI_SUCCESS="✅"
EMOJI_WARN="⚠️"
EMOJI_ERROR="❌"
EMOJI_FIX="🔧"
EMOJI_DIAG="🔍"
EMOJI_REPORT="📊"

# Logging
log() { echo -e "${BLUE}[$(date '+%Y-%m-%d %H:%M:%S')]${NC} $1"; }
log_success() { echo -e "${GREEN}${EMOJI_SUCCESS} $1${NC}"; }
log_warn() { echo -e "${YELLOW}${EMOJI_WARN} $1${NC}"; }
log_error() { echo -e "${RED}${EMOJI_ERROR} $1${NC}"; }

# Prerequisites
check_prereqs() {
    log "${EMOJI_DIAG} Checking prerequisites..."
    if ! command -v docker &> /dev/null; then
        log_error "Docker not found."
        exit 1
    fi
    if ! docker info | grep -q "Swarm: active"; then
        log_error "Swarm not active. Init with 'docker swarm init'."
        exit 1
    fi
    log_success "Prerequisites OK!"
}

# Diagnose: Inspect Services, Tasks, Logs
diagnose() {
    local stack="africool"
    log "${EMOJI_DIAG} Diagnosing stack '$stack'..."
    echo "=== Service Status ===" > fix_report.txt
    docker stack services $stack >> fix_report.txt 2>/dev/null || echo "Stack not found." >> fix_report.txt

    echo "=== Task Details ===" >> fix_report.txt
    docker stack ps $stack --no-trunc >> fix_report.txt 2>/dev/null

    for svc in proxy app db cache; do
        log "${EMOJI_DIAG} Checking logs for $svc..."
        echo "--- $svc Logs ---" >> fix_report.txt
        docker service logs africool_$svc --tail 20 >> fix_report.txt 2>/dev/null || echo "No logs (service down)." >> fix_report.txt

        # Inspect failing tasks
        local task_id=$(docker service ps africool_$svc --filter "desired-state=failed" -q | head -1)
        if [[ -n $task_id ]]; then
            echo "--- Task Inspect: $task_id ---" >> fix_report.txt
            docker inspect $task_id | grep -E "(Error|Message|ExitCode)" >> fix_report.txt 2>/dev/null
        fi
    done

    # Resource Check
    log "${EMOJI_DIAG} Checking resources..."
    df -h /var/lib/docker >> fix_report.txt  # Disk space
    free -h >> fix_report.txt  # Memory
    nproc >> fix_report.txt  # CPUs

    # Port Conflicts
    log "${EMOJI_DIAG} Checking ports 80/443..."
    netstat -tuln | grep :80 >> fix_report.txt 2>/dev/null || echo "Port 80 free."
    netstat -tuln | grep :443 >> fix_report.txt 2>/dev/null || echo "Port 443 free."

    cat fix_report.txt
    log_success "Diagnosis saved to fix_report.txt. Review for clues (e.g., OCI errors, disk full)."
}

# Fix 1: Prune Resources (Disk Space, Old Images)
fix_prune() {
    log "${EMOJI_FIX} Pruning resources (frees disk, removes dangling)..."
    docker system prune -a -f --volumes
    docker volume prune -f
    log_success "Pruned!"
}

# Fix 2: Manual Image Pull/Build (Stuck Preparing, Pull Failures)
fix_images() {
    log "${EMOJI_FIX} Fixing images..."
    # Pull standard images
    docker pull nginx:alpine postgres:16-alpine redis:alpine

    # Rebuild custom app image (assumes Next.js placeholders; in prod, ensure real code)
    log_warn "Rebuilding africool-nextjs (ensure app/ has valid package.json & code)..."
    cd app || cd ..  # Ensure in project root
    docker build -t africool-nextjs:latest -f app/Dockerfile . || log_error "Build failed! Check package.json/scripts."
    log_success "Images ready."
}

# Fix 3: Rollback & Redeploy (Update Paused, Task Failures)
fix_rollback() {
    log "${EMOJI_FIX} Rolling back services..."
    for svc in proxy app; do
        docker service rollback africool_$svc || log_warn "No rollback needed for $svc."
    done
    sleep 10

    log "${EMOJI_FIX} Redeploying stack..."
    docker stack deploy -c docker-compose.yml africool --prune || log_error "Redeploy failed!"
    sleep 30  # Wait for rollout
    log_success "Redeployed!"
}

# Fix 4: Resource/Port Conflicts
fix_resources() {
    log "${EMOJI_FIX} Addressing resources/ports..."
    # Kill conflicting processes on 80/443 (if any, careful!)
    fuser -k 80/tcp 2>/dev/null || true
    fuser -k 443/tcp 2>/dev/null || true

    # Restart Docker if OOM/daemon issues
    log_warn "Restarting Docker daemon (may interrupt)..."
    systemctl restart docker || service docker restart
    sleep 20
    log_success "Daemon restarted."
}

# Fix 5: App-Specific (e.g., Next.js Crash, Webhook 502)
fix_app() {
    log "${EMOJI_FIX} Fixing app (for 502, build issues)..."
    # Ensure health endpoint exists (placeholder fix; add to Next.js if needed)
    log_warn "Assuming /api/health added to Next.js. If not, implement GET handler."

    # Scale down/up for fresh start
    docker service scale africool_app=0
    sleep 5
    docker service scale africool_app=2
    log_success "App refreshed."
}

# Auto-Retry Test (Integrate with test script)
retry_test() {
    log "${EMOJI_FIX} Retrying tests post-fix..."
    # Run key tests from africool_test.sh
    if curl -f http://localhost/api/health --max-time 10; then
        log_success "UI Flow OK post-fix."
    fi
    # Mock webhook retry
    webhook_json='{"id":1234567890,"email":"test@example.com","order_status":"completed"}'
    if curl -s -w "HTTPSTATUS:%{http_code}" -X POST http://localhost/api/webhook/order -H "Content-Type: application/json" -d "$webhook_json" | grep -q "200"; then
        log_success "Webhook OK post-fix."
    else
        log_error "Webhook still fails. Check app logs."
    fi
}

# Generate Fix Report
generate_fix_report() {
    log "${EMOJI_REPORT} Fix Summary:"
    echo "=== Fix Report ($(date)) ===" >> fix_report.txt
    docker stack services africool >> fix_report.txt 2>/dev/null
    docker stack ps africool --no-trunc >> fix_report.txt 2>/dev/null
    cat fix_report.txt
}

# Main: Sequential Fixes
main() {
    log "${EMOJI_FIX} Starting Africool Fixes (based on common Swarm issues: pulls, space, tasks)..."
    check_prereqs
    diagnose

    # Apply fixes in order
    fix_prune
    fix_images
    fix_resources
    fix_rollback
    fix_app

    # Verify
    retry_test
    generate_fix_report

    log_success "${EMOJI_FIX} Fixes applied! Rerun africool_test.sh to confirm."
    log_warn "If persists: Check fix_report.txt for OCI/disk errors; ensure Next.js code is complete."
}

# Trap for cleanup
trap 'log_error "Interrupted."; exit 1' INT TERM

main "$@"
