#!/bin/sh
# Deploys the backend with rootless Quadlet units. Run as the `deploy` user.
#
#   deploy.sh <image:tag>   deploy an image, e.g. docker.io/user/emergency-location:<sha>
#   deploy.sh <tag>         deploy another tag of the last deployed image (e.g. an older sha)
#   deploy.sh rollback      redeploy the previous release
#   deploy.sh list          show release history
set -eu

APP_DIR=/app
ENV_DIR=$APP_DIR/env
RELEASES=$APP_DIR/releases.log
KEEP_IMAGES=5
MONITORING_DIR=$APP_DIR/monitoring
MONITORING_UNITS="emergency-node-exporter emergency-podman-exporter emergency-prometheus emergency-grafana"
SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
QUADLET_DIR=$HOME/.config/containers/systemd

export XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"

die() { echo "deploy: $*" >&2; exit 1; }

last_image() { [ -s "$RELEASES" ] && tail -n1 "$RELEASES" | cut -d' ' -f2; }

# Value of an env key with the same precedence as the app: .env.template < .env < .env.prod
env_get() {
    grep -h "^$1=" "$ENV_DIR/.env.template" "$ENV_DIR/.env" "$ENV_DIR/.env.prod" 2>/dev/null \
        | tail -n1 | cut -d= -f2-
}

render_db_env() {
    db_user=$(env_get DB__USER)
    db_name=$(env_get DB__NAME)
    [ -n "$db_user" ] && [ -n "$db_name" ] || die "DB__USER / DB__NAME not found in $ENV_DIR"
    touch "$ENV_DIR/db.env"
    chmod 600 "$ENV_DIR/db.env"
    printf 'POSTGRES_USER=%s\nPOSTGRES_DB=%s\n' "$db_user" "$db_name" > "$ENV_DIR/db.env"
}

render_grafana_env() {
    touch "$ENV_DIR/grafana.env"
    chmod 600 "$ENV_DIR/grafana.env"
    printf 'GRAFANA_DB_NAME=%s\n' "$(env_get DB__NAME)" > "$ENV_DIR/grafana.env"
}

# Copy into the existing directories (not rm + cp): containers bind-mount them,
# and a recreated directory would leave a running container on the deleted one.
install_monitoring_config() {
    mkdir -p "$MONITORING_DIR"
    cp -R "$SCRIPT_DIR/monitoring/." "$MONITORING_DIR/"
    # Prometheus (nobody) and Grafana (uid 472) must read them; also fixes files left 0600 earlier
    find "$MONITORING_DIR" -type d -exec chmod 755 {} +
    find "$MONITORING_DIR" -type f -exec chmod 644 {} +
}

install_units() {
    image=$1
    mkdir -p "$QUADLET_DIR/emergency-backend.container.d"
    cp "$SCRIPT_DIR"/quadlet/* "$QUADLET_DIR/"
    printf '[Container]\nImage=%s\n' "$image" > "$QUADLET_DIR/emergency-backend.container.d/image.conf"
}

# systemctl start/restart a unit; on failure print its journal so the reason shows up in CI logs
start_unit() {
    if ! systemctl --user "$1" "$2"; then
        journalctl --user -u "$2" -n 50 --no-pager || true
        die "$2 failed to $1"
    fi
}

# Monitoring must never fail a backend deploy: report and go on
start_monitoring() {
    systemctl --user enable --now podman.socket || echo "deploy: warning: podman.socket failed to start" >&2
    for unit in $MONITORING_UNITS; do
        if ! systemctl --user restart "$unit"; then
            journalctl --user -u "$unit" -n 30 --no-pager || true
            echo "deploy: warning: $unit failed to start" >&2
        fi
    done
}

wait_healthy() {
    i=0
    until curl -fsS -o /dev/null http://127.0.0.1:8080/docs; do
        i=$((i + 1))
        if [ "$i" -ge 30 ]; then
            journalctl --user -u emergency-backend -n 50 --no-pager || true
            die "backend did not respond on :8080 within 60s"
        fi
        sleep 2
    done
}

prune_images() {
    current=$1
    repo=${current%:*}
    podman images --format '{{.Repository}}:{{.Tag}}' --filter "reference=$repo" \
        | grep -vxF "$current" | tail -n +"$KEEP_IMAGES" \
        | while read -r old; do podman rmi "$old" >/dev/null 2>&1 || true; done
}

deploy() {
    image=$1
    echo "deploy: $image"
    podman pull "$image"
    render_db_env
    render_grafana_env
    install_monitoring_config
    install_units "$image"
    systemctl --user daemon-reload
    start_unit start emergency-db
    start_unit start emergency-redis
    start_unit restart emergency-backend
    wait_healthy
    start_monitoring
    echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) $image" >> "$RELEASES"
    prune_images "$image"
    echo "deploy: done"
}

[ $# -eq 1 ] || die "usage: deploy.sh <image:tag> | <tag> | rollback | list"

case $1 in
    list)
        cat "$RELEASES" 2>/dev/null || echo "no releases yet"
        ;;
    rollback)
        current=$(last_image) || die "no releases yet"
        previous=$(cut -d' ' -f2 "$RELEASES" | grep -vxF "$current" | tail -n1)
        [ -n "$previous" ] || die "no previous release to roll back to"
        deploy "$previous"
        ;;
    */*:*)
        deploy "$1"
        ;;
    *)
        current=$(last_image) || die "no releases yet: pass a full image reference"
        deploy "${current%:*}:$1"
        ;;
esac
