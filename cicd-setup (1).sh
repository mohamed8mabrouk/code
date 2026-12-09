#!/usr/bin/env bash
# =============================================================================
# cicd-setup.sh — CI with GitHub Actions + CD with Argo CD (on k3s)
# For a Maven / Spring Boot project (e.g. your fork of spring-petclinic).
#
#   ./cicd-setup.sh repo     # on your machine, inside the forked repo:
#                            #   writes Dockerfile + workflow + gitops manifests,
#                            #   then commits and pushes them
#   ./cicd-setup.sh server   # ON the EC2 server: installs k3s + Argo CD and
#                            #   creates the Argo CD application
#   ./cicd-setup.sh remote   # on your machine: copies this script to the EC2
#                            #   server and runs "server" there over SSH
#
# Flow:  git push -> GitHub Actions (test, build, push image to GHCR, update
#        gitops/deployment.yaml) -> Argo CD sees the new commit -> deploys to k3s
# =============================================================================
set -Eeuo pipefail

# ----------------------------- Configuration ---------------------------------
APP_NAME="${APP_NAME:-petclinic}"
APP_PORT="${APP_PORT:-8080}"           # port the app listens on
NODE_PORT="${NODE_PORT:-30080}"        # port exposed on the EC2 server (30000-32767)
NAMESPACE="${NAMESPACE:-$APP_NAME}"
ARGOCD_VERSION="${ARGOCD_VERSION:-stable}"
FORCE="${FORCE:-0}"                    # FORCE=1 overwrites existing files

REPO_URL="${REPO_URL:-}"               # auto-detected from git remote in repo/remote
BRANCH="${BRANCH:-}"                   # auto-detected from the current branch
IMAGE="${IMAGE:-}"                     # auto-detected: ghcr.io/<owner>/<repo>

# remote mode
EC2_HOST="${EC2_HOST:-}"
EC2_USER="${EC2_USER:-ec2-user}"
SSH_KEY="${SSH_KEY:-$HOME/.ssh/key.pem}"

# optional: only needed if the GHCR package is private
GHCR_USER="${GHCR_USER:-}"
GHCR_TOKEN="${GHCR_TOKEN:-}"           # a GitHub token with read:packages

# ------------------------------- Helpers -------------------------------------
log()  { printf '\n\033[1;34m==> %s\033[0m\n' "$*"; }
warn() { printf '\033[1;33mWARNING: %s\033[0m\n' "$*" >&2; }
die()  { printf '\033[1;31mERROR: %s\033[0m\n' "$*" >&2; exit 1; }
trap 'die "Failed at line $LINENO"' ERR

detect_git() {
  command -v git >/dev/null || die "git is not installed"
  git rev-parse --is-inside-work-tree >/dev/null 2>&1 \
    || die "Run this from inside your forked repo folder"
  local url slug
  url="$(git remote get-url origin)"
  [[ "$url" == *github.com* ]] || die "'origin' is not a GitHub remote: $url"
  url="${url%.git}"
  slug="${url#*github.com[:/]}"
  REPO_URL="https://github.com/$slug.git"
  BRANCH="${BRANCH:-$(git rev-parse --abbrev-ref HEAD)}"
  IMAGE="ghcr.io/$(printf '%s' "$slug" | tr '[:upper:]' '[:lower:]')"
}

# Writes stdin to a file (replacing __PLACEHOLDERS__), unless it already exists
write_file() {
  local path="$1"
  if [[ -f "$path" && "$FORCE" != "1" ]]; then
    warn "Skipping $path (already exists, use FORCE=1 to overwrite)"
    cat >/dev/null
    return 0
  fi
  mkdir -p "$(dirname "$path")"
  sed -e "s|__BRANCH__|$BRANCH|g" \
      -e "s|__IMAGE__|$IMAGE|g" \
      -e "s|__APP__|$APP_NAME|g" \
      -e "s|__NS__|$NAMESPACE|g" \
      -e "s|__PORT__|$APP_PORT|g" \
      -e "s|__NODEPORT__|$NODE_PORT|g" \
      -e "s|__REPO_URL__|$REPO_URL|g" > "$path"
  log "Wrote $path"
}

# =============================================================================
# MODE: repo  — generate CI + GitOps files in the forked repo
# =============================================================================
repo_setup() {
  detect_git
  [[ -f pom.xml ]] || die "pom.xml not found — run from the project root (this script supports Maven)"
  log "Repo: $REPO_URL  | branch: $BRANCH  | image: $IMAGE"

  write_file Dockerfile <<'EOF'
FROM eclipse-temurin:21-jre
LABEL org.opencontainers.image.source="__REPO_URL__"
WORKDIR /app
COPY app.jar app.jar
EXPOSE __PORT__
ENTRYPOINT ["java","-jar","app.jar"]
EOF

  write_file .dockerignore <<'EOF'
.git
target
EOF

  write_file .github/workflows/ci.yml <<'EOF'
name: CI

on:
  push:
    branches: [__BRANCH__]
    paths-ignore:
      - 'gitops/**'
      - '**.md'
  pull_request:
    branches: [__BRANCH__]

permissions:
  contents: write
  packages: write

env:
  IMAGE: __IMAGE__

jobs:
  ci:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4

      - uses: actions/setup-java@v4
        with:
          distribution: temurin
          java-version: 21
          cache: maven

      - name: Test and package
        run: |
          chmod +x mvnw
          ./mvnw -B verify
          cp "$(ls target/*.jar | grep -v -E 'original|sources|javadoc' | head -n1)" app.jar

      # Everything below runs only on pushes (not on pull requests)
      - name: Set up Buildx
        if: github.event_name == 'push'
        uses: docker/setup-buildx-action@v3

      - name: Log in to GHCR
        if: github.event_name == 'push'
        uses: docker/login-action@v3
        with:
          registry: ghcr.io
          username: ${{ github.actor }}
          password: ${{ secrets.GITHUB_TOKEN }}

      - name: Build and push image
        if: github.event_name == 'push'
        uses: docker/build-push-action@v6
        with:
          context: .
          push: true
          tags: |
            ${{ env.IMAGE }}:${{ github.sha }}
            ${{ env.IMAGE }}:latest

      - name: Update image tag in manifests (GitOps)
        if: github.event_name == 'push'
        run: |
          sed -i "s|image: .*|image: ${IMAGE}:${GITHUB_SHA}|" gitops/deployment.yaml
          git config user.name "github-actions[bot]"
          git config user.email "41898282+github-actions[bot]@users.noreply.github.com"
          git add gitops/deployment.yaml
          git commit -m "ci: deploy ${GITHUB_SHA::7} [skip ci]" || exit 0
          git pull --rebase origin __BRANCH__
          git push origin HEAD:__BRANCH__
EOF

  write_file gitops/deployment.yaml <<'EOF'
apiVersion: apps/v1
kind: Deployment
metadata:
  name: __APP__
  namespace: __NS__
  labels:
    app: __APP__
spec:
  replicas: 1
  selector:
    matchLabels:
      app: __APP__
  template:
    metadata:
      labels:
        app: __APP__
    spec:
      imagePullSecrets:
        - name: ghcr-pull
      containers:
        - name: __APP__
          image: __IMAGE__:latest
          ports:
            - containerPort: __PORT__
          resources:
            requests:
              cpu: 250m
              memory: 512Mi
            limits:
              memory: 1Gi
          readinessProbe:
            httpGet:
              path: /actuator/health
              port: __PORT__
            initialDelaySeconds: 40
            periodSeconds: 10
          livenessProbe:
            httpGet:
              path: /actuator/health
              port: __PORT__
            initialDelaySeconds: 90
            periodSeconds: 20
EOF

  write_file gitops/service.yaml <<'EOF'
apiVersion: v1
kind: Service
metadata:
  name: __APP__
  namespace: __NS__
spec:
  type: NodePort
  selector:
    app: __APP__
  ports:
    - port: 80
      targetPort: __PORT__
      nodePort: __NODEPORT__
EOF

  log "Committing and pushing"
  git add Dockerfile .dockerignore .github gitops
  if git diff --cached --quiet; then
    warn "Nothing new to commit"
  else
    git commit -m "ci/cd: add GitHub Actions workflow and Kubernetes manifests"
  fi
  git push origin "$BRANCH"

  cat <<EOF

Done. Next steps:
  1. GitHub -> your fork -> Actions tab -> click "I understand my workflows, enable them"
     (forks have Actions disabled by default).
  2. After the first workflow run finishes: GitHub -> your profile -> Packages ->
     "$(basename "${IMAGE}")" -> Package settings -> Change visibility -> Public
     (or pass GHCR_USER / GHCR_TOKEN to the server step instead).
  3. Set up the server:
       EC2_HOST=<server-ip> SSH_KEY=~/.ssh/key.pem ./cicd-setup.sh remote
EOF
}

# =============================================================================
# MODE: server — runs ON the EC2 instance
# =============================================================================
k() { sudo k3s kubectl "$@"; }

public_ip() {
  local token
  token="$(curl -s --max-time 2 -X PUT http://169.254.169.254/latest/api/token \
           -H 'X-aws-ec2-metadata-token-ttl-seconds: 60' || true)"
  curl -s --max-time 2 -H "X-aws-ec2-metadata-token: $token" \
    http://169.254.169.254/latest/meta-data/public-ipv4 2>/dev/null || true
}

server_setup() {
  [[ -n "$REPO_URL" ]] || die "REPO_URL is not set (use './cicd-setup.sh remote', or export REPO_URL=https://github.com/OWNER/REPO.git)"
  BRANCH="${BRANCH:-main}"
  command -v curl >/dev/null || die "curl is required"

  local mem_mb
  mem_mb="$(awk '/MemTotal/ {print int($2/1024)}' /proc/meminfo)"
  if (( mem_mb < 3000 )); then
    warn "Only ${mem_mb}MB RAM. k3s + Argo CD + the app need about 4GB (t3.medium or bigger)."
  fi

  log "Installing k3s"
  if ! command -v k3s >/dev/null; then
    curl -sfL https://get.k3s.io | sudo sh -
  fi
  for _ in $(seq 1 60); do k get nodes >/dev/null 2>&1 && break; sleep 3; done
  k wait --for=condition=Ready node --all --timeout=180s

  log "Installing Argo CD ($ARGOCD_VERSION)"
  k create namespace argocd --dry-run=client -o yaml | k apply -f -
  k apply -n argocd --server-side --force-conflicts \
    -f "https://raw.githubusercontent.com/argoproj/argo-cd/${ARGOCD_VERSION}/manifests/install.yaml"
  k -n argocd wait --for=condition=Available deployment --all --timeout=300s
  k -n argocd rollout status statefulset/argocd-application-controller --timeout=300s

  log "Preparing namespace '$NAMESPACE'"
  k create namespace "$NAMESPACE" --dry-run=client -o yaml | k apply -f -
  if [[ -n "$GHCR_USER" && -n "$GHCR_TOKEN" ]]; then
    k -n "$NAMESPACE" create secret docker-registry ghcr-pull \
      --docker-server=ghcr.io --docker-username="$GHCR_USER" --docker-password="$GHCR_TOKEN" \
      --dry-run=client -o yaml | k apply -f -
    log "Created image pull secret (private GHCR package)"
  fi

  log "Creating the Argo CD application ($REPO_URL @ $BRANCH, path gitops/)"
  k apply -f - <<EOF
apiVersion: argoproj.io/v1alpha1
kind: Application
metadata:
  name: $APP_NAME
  namespace: argocd
spec:
  project: default
  source:
    repoURL: $REPO_URL
    targetRevision: $BRANCH
    path: gitops
  destination:
    server: https://kubernetes.default.svc
    namespace: $NAMESPACE
  syncPolicy:
    automated:
      prune: true
      selfHeal: true
    syncOptions:
      - CreateNamespace=true
EOF

  local pass ip
  pass="$(k -n argocd get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' | base64 -d || true)"
  ip="$(public_ip)"; ip="${ip:-<EC2_PUBLIC_IP>}"

  cat <<EOF

=============================================================
 Argo CD is ready.
 App URL (once synced + healthy):  http://$ip:$NODE_PORT
 Argo CD login:  admin / ${pass:-<run: sudo k3s kubectl -n argocd get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' | base64 -d>}

 Open the Argo CD UI through an SSH tunnel (no need to expose it):
   1) on the server:   sudo k3s kubectl -n argocd port-forward svc/argocd-server 8443:443
   2) on your machine: ssh -i <key.pem> -L 8443:localhost:8443 <user>@$ip
   3) browse:          https://localhost:8443

 Argo CD checks git every ~3 minutes. To sync right away:
   sudo k3s kubectl -n argocd annotate application $APP_NAME argocd.argoproj.io/refresh=hard --overwrite
 Make sure the Security Group allows inbound TCP $NODE_PORT.
=============================================================
EOF
}

# =============================================================================
# MODE: remote — copy this script to the server and run "server" there
# =============================================================================
remote_setup() {
  [[ -n "$EC2_HOST" ]] || die "Set EC2_HOST (the server's public IP or DNS)"
  [[ -f "$SSH_KEY" ]]  || die "SSH key not found: $SSH_KEY (set SSH_KEY)"
  if [[ -z "$REPO_URL" ]]; then detect_git; fi
  BRANCH="${BRANCH:-main}"

  local opts=(-i "$SSH_KEY" -o StrictHostKeyChecking=accept-new)
  log "Copying script to $EC2_USER@$EC2_HOST"
  scp "${opts[@]}" "${BASH_SOURCE[0]}" "$EC2_USER@$EC2_HOST:/tmp/cicd-setup.sh"

  log "Running server setup on $EC2_HOST (takes a few minutes)"
  ssh "${opts[@]}" "$EC2_USER@$EC2_HOST" "$(printf \
    'env REPO_URL=%q BRANCH=%q APP_NAME=%q APP_PORT=%q NODE_PORT=%q NAMESPACE=%q ARGOCD_VERSION=%q GHCR_USER=%q GHCR_TOKEN=%q bash /tmp/cicd-setup.sh server' \
    "$REPO_URL" "$BRANCH" "$APP_NAME" "$APP_PORT" "$NODE_PORT" "$NAMESPACE" \
    "$ARGOCD_VERSION" "$GHCR_USER" "$GHCR_TOKEN")"
}

# ------------------------------- Entrypoint ----------------------------------
case "${1:-}" in
  repo)   repo_setup ;;
  server) server_setup ;;
  remote) remote_setup ;;
  *)      echo "Usage: $0 {repo|server|remote}"; exit 1 ;;
esac
