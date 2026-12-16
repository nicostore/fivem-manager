#!/usr/bin/env bash
# install-fxserver.sh — unduh artifact Linux resmi Cfx.re (pinned URL allowlist)
set -Eeuo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
. "$SCRIPT_DIR/lib.sh"

[[ $EUID -eq 0 ]] || die "run as root"
load_conf

ALLOWED_HOSTS='runtime.fivem.net cfx-downloads.akamaized.net download.cfx.re'

host_of() { printf '%s\n' "$1" | sed -E 's#^[a-z]+://([^/]+).*#\1#'; }

URL="${1:-}"
if [[ -z "$URL" ]]; then
  require_cmds curl python3
  log "fetching recommended artifact URL from Cfx.re changelog API"
  URL="$(curl -fsS -m 20 https://changelogs-live.fivem.net/api/changelog/versions/linux/server \
    | python3 -c 'import sys,json;print(json.load(sys.stdin)["recommended_download"])')" \
    || die "cannot fetch recommended artifact URL"
fi

[[ "$URL" == https://* ]] || die "artifact URL must be https"
host="$(host_of "$URL")"
ok=0
for h in $ALLOWED_HOSTS; do [[ "$host" == "$h" ]] && ok=1; done
(( ok )) || die "host not allowlisted: $host (allowed: $ALLOWED_HOSTS)"

require_cmds curl tar xz
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
log "downloading $URL"
curl --fail --location --retry 3 --max-time 900 "$URL" -o "$TMP/fx.tar.xz" || die "download failed"
final_host="$(host_of "$(curl -sIL -o /dev/null -w '%{url_effective}' "$URL" || true)")"
[[ -n "$final_host" ]] || final_host="$host"
ok=0; for h in $ALLOWED_HOSTS; do [[ "$final_host" == "$h" ]] && ok=1; done
(( ok )) || die "redirected to non-allowlisted host: $final_host"

tar -tf "$TMP/fx.tar.xz" >/dev/null || die "artifact is not a valid tar.xz"
systemctl stop fivem.service 2>/dev/null || true
mkdir -p "$FXSERVER_DIR"
find "$FXSERVER_DIR" -mindepth 1 -maxdepth 1 -exec rm -rf -- {} +
tar -xf "$TMP/fx.tar.xz" -C "$FXSERVER_DIR"
[[ -f "$FXSERVER_DIR/run.sh" ]] || die "run.sh missing after extract"
chmod +x "$FXSERVER_DIR/run.sh"
chown -R fivem:fivem "$FXSERVER_DIR" "$TXDATA_DIR" "$SERVER_DATA_DIR" 2>/dev/null || true
log "FXServer artifact installed to $FXSERVER_DIR"
echo "Start with: systemctl enable --now fivem"
echo "NOTE: upstream does not publish a per-artifact checksum; integrity is checked by tar -tf only."
