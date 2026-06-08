#!/usr/bin/env bash
set -Eeuo pipefail

DOMAIN="${DOMAIN:-nl.cloudmesh.ru}"
CERT_NAME="${CERT_NAME:-$DOMAIN}"
LE_DIR="${LE_DIR:-/etc/letsencrypt/live/$CERT_NAME}"
MARZBAN_DIR="${MARZBAN_DIR:-/var/lib/marzban}"
CERT_DST="${CERT_DST:-$MARZBAN_DIR/fullchain.pem}"
KEY_DST="${KEY_DST:-$MARZBAN_DIR/key.pem}"
COMPOSE_FILE="${COMPOSE_FILE:-/opt/marzban/compose.yml}"
SERVICE="${SERVICE:-marzban}"
STOP_CONTAINERS="${STOP_CONTAINERS:-}"

FORCE_RENEW=0
DRY_RUN=0
DEPLOY_ONLY=0
NO_RESTART=0
ISSUE_STANDALONE=0
EMAIL="${EMAIL:-}"
STOPPED_CONTAINERS=()

log() {
  printf '[%s] %s\n' "$(date '+%F %T')" "$*"
}

die() {
  log "ERROR: $*"
  exit 1
}

usage() {
  cat <<USAGE
Usage: sudo $0 [options]

Renew and deploy Let's Encrypt certificate for Marzban.

Options:
  --domain NAME       Domain name. Default: $DOMAIN
  --cert-name NAME    Certbot certificate name. Default: same as domain
  --force             Force renewal even if Certbot thinks it is not due
  --dry-run           Test Certbot renewal; does not deploy test certs
  --issue-standalone  Obtain a new cert with Certbot standalone HTTP-01 mode
  --email EMAIL       Email for initial Let's Encrypt registration
  --stop-container N  Stop this Docker container while Certbot runs; can repeat
  --deploy-only       Only copy existing /etc/letsencrypt/live files and restart
  --no-restart        Copy certificates but do not restart Marzban
  -h, --help          Show this help

Environment overrides:
  DOMAIN, CERT_NAME, EMAIL, LE_DIR, MARZBAN_DIR, CERT_DST, KEY_DST, COMPOSE_FILE, SERVICE, STOP_CONTAINERS
USAGE
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --domain)
      DOMAIN="${2:-}"
      [[ -n "$DOMAIN" ]] || die "--domain requires a value"
      CERT_NAME="$DOMAIN"
      LE_DIR="/etc/letsencrypt/live/$CERT_NAME"
      shift 2
      ;;
    --cert-name)
      CERT_NAME="${2:-}"
      [[ -n "$CERT_NAME" ]] || die "--cert-name requires a value"
      LE_DIR="/etc/letsencrypt/live/$CERT_NAME"
      shift 2
      ;;
    --force)
      FORCE_RENEW=1
      shift
      ;;
    --dry-run)
      DRY_RUN=1
      shift
      ;;
    --issue-standalone)
      ISSUE_STANDALONE=1
      shift
      ;;
    --email)
      EMAIL="${2:-}"
      [[ -n "$EMAIL" ]] || die "--email requires a value"
      shift 2
      ;;
    --stop-container)
      [[ -n "${2:-}" ]] || die "--stop-container requires a value"
      STOP_CONTAINERS="${STOP_CONTAINERS:+$STOP_CONTAINERS }$2"
      shift 2
      ;;
    --deploy-only)
      DEPLOY_ONLY=1
      shift
      ;;
    --no-restart)
      NO_RESTART=1
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      die "Unknown option: $1"
      ;;
  esac
done

need_root() {
  [[ "${EUID:-$(id -u)}" -eq 0 ]] || die "Run as root, for example: sudo $0"
}

need_command() {
  if command -v "$1" >/dev/null 2>&1; then
    return 0
  fi

  case "$1" in
    certbot)
      die "Command not found: certbot. Install it first: apt install certbot, or snap install --classic certbot"
      ;;
    docker)
      die "Command not found: docker. Install Docker or run this on the host where Marzban is deployed"
      ;;
    openssl)
      die "Command not found: openssl. Install it first: apt install openssl"
      ;;
    *)
      die "Command not found: $1"
      ;;
  esac
}

compose() {
  if docker compose version >/dev/null 2>&1; then
    docker compose -f "$COMPOSE_FILE" "$@"
  elif command -v docker-compose >/dev/null 2>&1; then
    docker-compose -f "$COMPOSE_FILE" "$@"
  else
    die "Neither 'docker compose' nor 'docker-compose' is available"
  fi
}

stop_certbot_blockers() {
  local container

  [[ -n "$STOP_CONTAINERS" ]] || return 0

  for container in $STOP_CONTAINERS; do
    if [[ "$(docker inspect -f '{{.State.Running}}' "$container" 2>/dev/null || true)" == "true" ]]; then
      log "Stopping container for Certbot: $container"
      docker stop "$container" >/dev/null
      STOPPED_CONTAINERS+=("$container")
    else
      log "Container is not running or does not exist, skipping stop: $container"
    fi
  done
}

start_certbot_blockers() {
  local container

  [[ "${#STOPPED_CONTAINERS[@]}" -gt 0 ]] || return 0

  for container in "${STOPPED_CONTAINERS[@]}"; do
    log "Starting container after Certbot: $container"
    docker start "$container" >/dev/null || log "WARNING: failed to start $container"
  done

  STOPPED_CONTAINERS=()
}

run_certbot() {
  local status

  stop_certbot_blockers
  set +e
  certbot "$@"
  status=$?
  set -e
  start_certbot_blockers

  return "$status"
}

show_expiry() {
  local file="$1"
  [[ -f "$file" ]] || return 0
  openssl x509 -in "$file" -noout -subject -issuer -enddate || true
}

cert_fingerprint() {
  local file="$1"
  [[ -f "$file" ]] || return 0
  openssl x509 -in "$file" -noout -fingerprint -sha256 2>/dev/null | cut -d= -f2 || true
}

backup_if_exists() {
  local file="$1"
  [[ -e "$file" ]] || return 0
  cp -a "$file" "$file.bak.$(date '+%Y%m%d%H%M%S')"
}

deploy_certificate() {
  local src_fullchain="${RENEWED_LINEAGE:-$LE_DIR}/fullchain.pem"
  local src_privkey="${RENEWED_LINEAGE:-$LE_DIR}/privkey.pem"
  local tmp_cert tmp_key

  [[ -f "$src_fullchain" ]] || die "Fullchain not found: $src_fullchain"
  [[ -f "$src_privkey" ]] || die "Private key not found: $src_privkey"

  log "Validating renewed certificate files"
  openssl x509 -in "$src_fullchain" -noout >/dev/null
  openssl pkey -in "$src_privkey" -noout >/dev/null

  mkdir -p "$MARZBAN_DIR"
  tmp_cert="$(mktemp "$MARZBAN_DIR/.fullchain.pem.XXXXXX")"
  tmp_key="$(mktemp "$MARZBAN_DIR/.key.pem.XXXXXX")"

  cp "$src_fullchain" "$tmp_cert"
  cp "$src_privkey" "$tmp_key"
  chmod 0644 "$tmp_cert"
  chmod 0600 "$tmp_key"

  backup_if_exists "$CERT_DST"
  backup_if_exists "$KEY_DST"
  mv -f "$tmp_cert" "$CERT_DST"
  mv -f "$tmp_key" "$KEY_DST"

  log "Deployed:"
  log "  $src_fullchain -> $CERT_DST"
  log "  $src_privkey -> $KEY_DST"
  show_expiry "$CERT_DST"

  if [[ "$NO_RESTART" -eq 1 ]]; then
    log "Skipping Marzban restart because --no-restart was set"
    return 0
  fi

  [[ -f "$COMPOSE_FILE" ]] || die "Compose file not found: $COMPOSE_FILE"
  log "Restarting Marzban service '$SERVICE' via $COMPOSE_FILE"
  compose up -d --force-recreate "$SERVICE"
  compose ps "$SERVICE"
}

renew_certificate() {
  local args=(renew --cert-name "$CERT_NAME" --non-interactive)
  local script_path live_fp deployed_fp

  if [[ "$FORCE_RENEW" -eq 1 ]]; then
    args+=(--force-renewal)
  fi

  if [[ "$DRY_RUN" -eq 1 ]]; then
    args+=(--dry-run)
  else
    script_path="$(readlink -f "$0")"
    if [[ "$NO_RESTART" -eq 1 ]]; then
      args+=(--deploy-hook "/usr/bin/env bash $script_path --deploy-only --no-restart")
    else
      args+=(--deploy-hook "/usr/bin/env bash $script_path --deploy-only")
    fi
  fi

  log "Before renewal, currently deployed certificate is:"
  show_expiry "$CERT_DST"

  log "Running: certbot ${args[*]}"
  run_certbot "${args[@]}"

  if [[ "$DRY_RUN" -eq 1 ]]; then
    log "Dry run finished. Certbot does not deploy dry-run certificates by default."
    return 0
  fi

  live_fp="$(cert_fingerprint "$LE_DIR/fullchain.pem")"
  deployed_fp="$(cert_fingerprint "$CERT_DST")"

  if [[ -n "$live_fp" && "$live_fp" == "$deployed_fp" ]]; then
    log "Renewal command finished. Deployed certificate already matches Certbot live certificate."
  else
    log "Renewal command finished. Deploying current Certbot live certificate."
    deploy_certificate
  fi
}

issue_standalone_certificate() {
  local args=(certonly --standalone -d "$DOMAIN" --cert-name "$CERT_NAME" --non-interactive --agree-tos)
  local script_path

  if [[ "$DRY_RUN" -eq 1 ]]; then
    args+=(--dry-run)
  fi

  if [[ -n "$EMAIL" ]]; then
    args+=(--email "$EMAIL")
  else
    args+=(--register-unsafely-without-email)
  fi

  if [[ "$FORCE_RENEW" -eq 1 ]]; then
    args+=(--force-renewal)
  fi

  if [[ "$DRY_RUN" -eq 0 ]]; then
    script_path="$(readlink -f "$0")"
    if [[ "$NO_RESTART" -eq 1 ]]; then
      args+=(--deploy-hook "/usr/bin/env bash $script_path --deploy-only --no-restart")
    else
      args+=(--deploy-hook "/usr/bin/env bash $script_path --deploy-only")
    fi
  fi

  log "Running: certbot ${args[*]}"
  run_certbot "${args[@]}"

  if [[ "$DRY_RUN" -eq 1 ]]; then
    log "Dry run finished. Certbot does not save dry-run certificates."
    return 0
  fi

  deploy_certificate
}

main() {
  need_root
  need_command openssl

  if [[ "$DEPLOY_ONLY" -eq 0 ]]; then
    need_command certbot
  fi

  if [[ "$NO_RESTART" -eq 0 || -n "$STOP_CONTAINERS" ]]; then
    need_command docker
  fi

  if [[ "$DEPLOY_ONLY" -eq 1 ]]; then
    deploy_certificate
  elif [[ "$ISSUE_STANDALONE" -eq 1 ]]; then
    issue_standalone_certificate
  else
    renew_certificate
  fi
}

main "$@"
