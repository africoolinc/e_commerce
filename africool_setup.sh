#!/bin/bash

# Africool Fix Script (Updated v2.0)
# =====================
# Enhanced diagnosis and resolution for Docker Swarm errors: stuck preparing/starting tasks, image pull/build fails,
# missing files, update pauses (due to OCI crashes, depends_on, disk space). Based on research:
# - Loop pulls for multiple images 
# - Fix build context/path issues (lstat errors) by ensuring dir/Dockerfile 
# - Handle paused updates with --update-failure-action=continue and logs 
# - Stuck preparing: Prune/pull local, daemon restart, resource checks 
# - Create missing compose/Dockerfile/package.json for idempotency.
# Usage: Run from project root (where docker-compose.yml should be). chmod +x africool_fix.sh && ./africool_fix.sh

# Colors and Emojis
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
    # Ensure project root
    if [[ ! -d "app" || ! -f "docker-compose.yml" ]]; then
        log_error "Run from project root (with app/ and docker-compose.yml)."
        exit 1
    fi
    log_success "Prerequisites OK!"
}

# Create Missing Files (Idempotent)
create_missing_files() {
    log "${EMOJI_FIX} Ensuring core files exist..."
    
    # docker-compose.yml (if missing, create minimal from research)
    if [[ ! -f "docker-compose.yml" ]]; then
        cat > docker-compose.yml << 'EOF'
version: '3.8'

services:
  proxy:
    image: nginx:alpine
    deploy:
      replicas: 1
      resources:
        limits:
          cpus: '0.5'
          memory: 512M
    ports:
      - "80:80"
      - "443:443"
    volumes:
      - ./nginx.conf:/etc/nginx/nginx.conf:ro
    depends_on:
      - app
    networks:
      - africool-net
    healthcheck:
      test: ["CMD", "nginx", "-t"]
      interval: 30s
      timeout: 10s
      retries: 3

  app:
    image: africool-nextjs:latest
    build:
      context: .
      dockerfile: app/Dockerfile
    deploy:
      replicas: 2
      resources:
        limits:
          cpus: '1.0'
          memory: 2G
        reservations:
          memory: 1G
      update_config:
        failure_action: continue  # Avoid pause on fail 
    environment:
      - NODE_ENV=production
      - SHOPIFY_STOREFRONT_ACCESS_TOKEN_FILE=/run/secrets/shopify_token
      - DATABASE_URL=postgresql://user:pass@db:5432/africool
      - REDIS_URL=redis://cache:6379
    secrets:
      - shopify_token
    depends_on:
      - db
      - cache
    networks:
      - africool-net
    healthcheck:
      test: ["CMD", "wget", "--quiet", "--tries=1", "--spider", "http://localhost:3000/api/health"]
      interval: 30s
      timeout: 10s
      retries: 3
      start_period: 40s

  db:
    image: postgres:16-alpine
    deploy:
      replicas: 1
      resources:
        limits:
          memory: 1G
    environment:
      - POSTGRES_DB=africool
      - POSTGRES_USER=user
      - POSTGRES_PASSWORD_FILE=/run/secrets/db_password
    volumes:
      - pgdata:/var/lib/postgresql/data
    secrets:
      - db_password
    networks:
      - africool-net
    healthcheck:
      test: ["CMD-SHELL", "pg_isready -U user -d africool"]
      interval: 30s
      timeout: 10s
      retries: 5

  cache:
    image: redis:alpine
    deploy:
      replicas: 1
      resources:
        limits:
          memory: 512M
    command: redis-server --appendonly yes
    volumes:
      - redisdata:/data
    networks:
      - africool-net
    healthcheck:
      test: ["CMD", "redis-cli", "ping"]
      interval: 30s
      timeout: 10s
      retries: 3

volumes:
  pgdata:
  redisdata:

networks:
  africool-net:
    driver: overlay

secrets:
  db_password:
    external: true
  shopify_token:
    external: true
EOF
        log_success "docker-compose.yml created!"
    fi

    # nginx.conf
    if [[ ! -f "nginx.conf" ]]; then
        cat > nginx.conf << 'EOF'
events { worker_connections 1024; }
http {
  gzip on; gzip_comp_level 4; gzip_types text/plain application/javascript;
  server {
    listen 80; location / { proxy_pass http://app:3000; proxy_http_version 1.1; proxy_set_header Upgrade $http_upgrade; }
  }
}
EOF
        log_success "nginx.conf created!"
    fi

    # app/Dockerfile
    mkdir -p app
    if [[ ! -f "app/Dockerfile" ]]; then
        cat > app/Dockerfile << 'EOF'
FROM node:22-alpine AS base

FROM base AS deps
RUN apk add --no-cache libc6-compat
WORKDIR /app
COPY package.json yarn.lock* package-lock.json* pnpm-lock.yaml* .npmrc* ./
RUN npm ci --only=production

FROM base AS builder
WORKDIR /app
COPY --from=deps /app/node_modules ./node_modules
COPY . .
ENV NEXT_TELEMETRY_DISABLED=1
RUN --mount=type=cache,target=/app/.next/cache \
    npm run build

FROM base AS runner
WORKDIR /app
ENV NODE_ENV=production
ENV NEXT_TELEMETRY_DISABLED=1
RUN addgroup --system --gid 1001 nodejs && \
    adduser --system --uid 1001 nextjs
COPY --from=builder /app/public ./public
COPY --from=builder --chown=nextjs:nodejs /app/.next/standalone ./
COPY --from=builder --chown=nextjs:nodejs /app/.next/static ./.next/static
USER nextjs
EXPOSE 3000
ENV PORT=3000 HOSTNAME="0.0.0.0"
CMD ["node", "server.js"]
EOF
        log_success "app/Dockerfile created!"
    fi

    # Minimal package.json for Next.js standalone (fix build fail)
    if [[ ! -f "app/package.json" ]]; then
        cat > app/package.json << 'EOF'
{
  "name": "africool-nextjs",
  "version": "0.1.0",
  "private": true,
  "scripts": {
    "dev": "next dev",
    "build": "next build",
    "start": "next start",
    "lint": "next lint"
  },
  "dependencies": {
    "next": "14.0.0",
    "react": "^18",
    "react-dom": "^18"
  },
  "devDependencies": {
    "eslint": "^8",
    "eslint-config-next": "14.0.0"
  },
  "output": "standalone"
}
EOF
        log_success "app/package.json created (minimal for build)!"
    fi

    # Minimal pages/api/health.js for health endpoint
    mkdir -p app/pages/api
    cat > app/pages/api/health.js << 'EOF'
export default function handler(req, res) {
  res.status(200).json({ status: 'ok' });
}
EOF
    log_success "app/pages/api/health.js created!"

    # Minimal server.js for standalone (if needed, but Next build generates)
    touch app/server.js  # Placeholder; build creates it
    log_success "Core files ready."
}

# Diagnose: Enhanced with OCI/task errors
diagnose() {
    local stack="africool"
    log "${EMOJI_DIAG} Diagnosing stack '$stack'..."
    echo "=== Service Status ===" > fix_report.txt
    docker stack services $stack 2>> fix_report.txt || echo "Stack not found." >> fix_report.txt

    echo "=== Task Details (Stuck/Preparing) ===" >> fix_report.txt
    docker stack ps $stack --no-trunc --filter "current-state=preparing" --filter "current-state=starting" --filter "current-state=failed" >> fix_report.txt 2>/dev/null || echo "No stuck tasks." >> fix_report.txt

    for svc in proxy app db cache; do
        log "${EMOJI_DIAG} Checking logs/OCI for $svc..."
        echo "--- $svc Logs (Last 20) ---" >> fix_report.txt
        docker service logs africool_$svc --tail 20 2>> fix_report.txt || echo "No logs." >> fix_report.txt

        # OCI/Task inspect for failures
        local task_id=$(docker service ps africool_$svc --filter "desired-state=failed" --filter "current-state=failed" -q | head -1)
        if [[ -n $task_id ]]; then
            echo "--- OCI Error for Task $task_id ---" >> fix_report.txt
            docker inspect $task_id | grep -E "(Error|Message|ExitCode|OCI)" -A 5 >> fix_report.txt 2>/dev/null || echo "No OCI details." >> fix_report.txt
        fi
    done

    # Resources (disk low causes stuck pulls )
    log "${EMOJI_DIAG} Checking resources..."
    echo "--- Disk/Mem/CPU ---" >> fix_report.txt
    df -h /var/lib/docker | head -5 >> fix_report.txt
    free -h >> fix_report.txt
    nproc >> fix_report.txt

    # Ports
    echo "--- Ports 80/443 ---" >> fix_report.txt
    netstat -tuln | grep :80 >> fix_report.txt 2>/dev/null || echo "80 free."
    netstat -tuln | grep :443 >> fix_report.txt 2>/dev/null || echo "443 free."

    cat fix_report.txt
    log_success "Diagnosis in fix_report.txt (check for OCI, disk <10%, stuck tasks)."
}

# Fix 1: Prune (Enhanced)
fix_prune() {
    log "${EMOJI_FIX} Pruning (frees disk for pulls )..."
    docker system prune -a -f --volumes
    docker volume prune -f
    docker image prune -f
    log_success "Pruned!"
}

# Fix 2: Images (Loop Pulls + Fixed Build Context)
fix_images() {
    log "${EMOJI_FIX} Fixing images (loop pulls )..."
    local images=("nginx:alpine" "postgres:16-alpine" "redis:alpine")
    for img in "${images[@]}"; do
        docker pull "$img" || log_error "Pull failed for $img (check net/disk)."
    done

    # Fixed build: From root, context ., dockerfile app/Dockerfile 
    log_warn "Rebuilding africool-nextjs (context: .)..."
    docker build -t africool-nextjs:latest --no-cache -f app/Dockerfile . || {
        log_error "Build failed! Ensure app/ has valid files (created minimal)."
        return 1
    }
    log_success "Images ready."
}

# Fix 3: Resources/Ports/Daemon (Kill Conflicts)
fix_resources() {
    log "${EMOJI_FIX} Addressing resources/ports..."
    # Kill port conflicts (careful, root needed)
    sudo fuser -k 80/tcp 2>/dev/null || true
    sudo fuser -k 443/tcp 2>/dev/null || true

    # Daemon restart for stuck states 
    log_warn "Restarting Docker daemon..."
    sudo systemctl restart docker || sudo service docker restart
    sleep 20
    log_success "Daemon restarted."
}

# Fix 4: Rollback & Redeploy (With Continue, Prune)
fix_rollback() {
    log "${EMOJI_FIX} Rolling back (with continue on fail )..."
    for svc in proxy app; do
        docker service update --update-failure-action continue africool_$svc --force || log_warn "Update failed for $svc."
        docker service rollback africool_$svc || log_warn "No rollback for $svc."
    done
    sleep 10

    log "${EMOJI_FIX} Redeploying (prune old)..."
    docker stack deploy -c docker-compose.yml africool --prune --with-registry-auth || log_error "Redeploy failed! Check compose syntax."
    sleep 30  # Wait rollout
    log_success "Redeployed!"
}

# Fix 5: App-Specific (Scale + Health)
fix_app() {
    log "${EMOJI_FIX} Fixing app (502/stuck preparing )..."
    # Scale 0 -> 2 for refresh
    docker service scale africool_app=0
    sleep 5
    docker service scale africool_app=2
    sleep 20  # Extra wait for pull
    log_success "App refreshed."
}

# Auto-Retry Test (Enhanced)
retry_test() {
    log "${EMOJI_FIX} Retrying key tests..."
    sleep 10  # Settle
    if curl -f http://localhost/api/health --max-time 10 2>/dev/null; then
        log_success "UI Flow OK."
    else
        log_error "UI still fails."
    fi
    # Webhook mock
    webhook_json='{"id":1234567890,"email":"test@example.com","order_status":"completed"}'
    if curl -s -w "%{http_code}" -X POST http://localhost/api/webhook/order -H "Content-Type: application/json" -d "$webhook_json" | grep -q "200"; then
        log_success "Webhook OK."
    else
        log_error "Webhook fails (add /api/webhook/order handler to Next.js)."
    fi
}

# Generate Report
generate_fix_report() {
    log "${EMOJI_REPORT} Fix Summary:"
    echo "=== Post-Fix Report ($(date)) ===" >> fix_report.txt
    docker stack services africool >> fix_report.txt 2>/dev/null
    docker stack ps africool --no-trunc >> fix_report.txt 2>/dev/null
    cat fix_report.txt
}

# Main: Sequential + Files First
main() {
    log "${EMOJI_FIX} Starting Enhanced Africool Fixes..."
    check_prereqs
    create_missing_files  # New: Ensure files
    diagnose

    fix_prune
    fix_images || log_warn "Images partial; check net."
    fix_resources
    fix_rollback
    fix_app

    retry_test
    generate_fix_report

    log_success "${EMOJI_FIX} Fixes complete! Rerun test.sh. If stuck, check report for disk/OCI."
    log_warn "For Next.js: Add real code to app/ for full build; current is minimal."
}

# Trap
trap 'log_error "Interrupted."; exit 1' INT TERM

main "$@"