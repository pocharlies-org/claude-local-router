#!/usr/bin/env bash
# Deploys the router that SHIPS INSIDE THIS PLUGIN. This is the only thing that puts
# ~/.local/bin/claude-router.js — the plugin owns the router.
#
# Invoked by:
#   - the SessionStart hook (every session; a fast no-op unless the plugin changed)
#   - /local-router:install (explicit, --force)
#
# "To deploy the router you update the plugin": the deployed binary is refreshed only
# when the bundled bytes differ from the deployed ones, and those change only when the
# plugin is updated (the cache is rewritten). So a plugin update => next session
# redeploys the router; an unchanged plugin => the hook does nothing and says nothing.
#
# It never DOWNGRADES (SC-2349): a session started before a plugin update keeps its old
# CLAUDE_PLUGIN_ROOT and would put the old bytes back on every SessionStart. Each deploy
# records "<plugin version> <sha256 of the router>" in claude-router.version next to the
# router; a plugin older than that record leaves the router alone (--force still does it).
#
#   deploy.sh            idempotent deploy (no-op if current + healthy)
#   deploy.sh --force    redeploy the bundled router even if it matches
#   deploy.sh --uninstall
set -euo pipefail

# ${CLAUDE_PLUGIN_ROOT} is set when run as a hook; fall back to this script's dir so the
# same file works from a plain shell / the bootstrap installer.
ROOT="${CLAUDE_PLUGIN_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
ROUTER_SRC="$ROOT/bin/claude-router.js"
ENV_EXAMPLE="$ROOT/env.example"

BIN="$HOME/.local/bin/claude-router.js"
VERSION_FILE="$HOME/.local/bin/claude-router.version"
ENV_DIR="$HOME/.config/claude-local"
ENV_FILE="$ENV_DIR/env"
SETTINGS="$HOME/.claude/settings.json"
LABEL="com.e-dani.claude-router"
UNIT="$HOME/.config/systemd/user/claude-router.service"
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
PORT="${CLAUDE_ROUTER_PORT:-18791}"
# Los valores por defecto son EL SET DESPLEGADO, no un recuerdo. Estan anclados a
# proxy-claude/systemd/claude-router.service y un test de CI peta si divergen: aqui
# hubo un default de dos modelos mientras el router publicaba nueve, y cada sesion
# nueva se llevaba por delante los cuatro perfiles de chat de OWU-50.
ROUTER_MODELS="${CLAUDE_ROUTER_MODELS:-${ROUTER_MODELS:-local-flash,local-flash-uncensored,qwen38-flash-next,qwen38-flash-next-uncensored,tooling,alibaba-q38-flash,alibaba-q38-max,qwen38-off,qwen38-u-off,gpt-6.1-sol,gpt-6-astra,gpt-6-sol,gpt-6-luna,gpt-5.6-sol,gpt-5.6-terra,gpt-5.6-luna}}"
# LOCAL_RE decide que NO se va a Anthropic. Sin `q38-` en la regex, los cuatro
# perfiles de chat pegan contra la API de Anthropic y el CLI corta con 404.
ROUTER_LOCAL_RE="${CLAUDE_ROUTER_LOCAL_RE:-^(qwen|local-|tooling|or-|alibaba-|q38-|litellm/|gpt-)}"
# FORCE-LOCAL reescribe claude-opus/sonnet -> residente local ANTES de enrutar, para que
# una sesion nacida en cualquier sitio (movil por RC, Claude Desktop, VS Code) caiga en el
# mismo modelo: el wrapper de RC solo toca a los hijos con --sdk-url y una sesion
# "claude-desktop" lo esquiva. El ESTADO ON NO va en la unidad: esta la regenera el hook
# de SessionStart en cada despliegue y se lo llevaria por delante. Se enciende con drop-in
# (systemctl --user edit claude-router.service ->
#   Environment=CLAUDE_ROUTER_FORCE_LOCAL_MODEL=local-flash), que sobrevive.
# Aqui solo se propaga si quien despliega lo pasa a mano (pruebas puntuales).
FORCE_ENV_LINE=""
PLIST_FORCE=""
if [ -n "${CLAUDE_ROUTER_FORCE_LOCAL_MODEL:-}" ]; then
  FORCE_ENV_LINE="Environment=CLAUDE_ROUTER_FORCE_LOCAL_MODEL=$CLAUDE_ROUTER_FORCE_LOCAL_MODEL"
  # En launchd no hay drop-ins: ahi el encendido se pasa por el entorno de quien despliega.
  PLIST_FORCE="    <key>CLAUDE_ROUTER_FORCE_LOCAL_MODEL</key><string>$CLAUDE_ROUTER_FORCE_LOCAL_MODEL</string>"
fi

log() { printf '%s\n' "$*"; }
die() { printf '! %s\n' "$*" >&2; exit 1; }

OS="$(uname -s)"
case "$OS" in Darwin) SVC=launchd ;; Linux) SVC=systemd ;; *) die "SO no soportado: $OS" ;; esac

sha() { sha256sum "$1" 2>/dev/null | cut -d' ' -f1 || shasum -a 256 "$1" | cut -d' ' -f1; }
# Version of this plugin ("" if unreadable) and of the deployed router. The record only counts
# while its sha matches $BIN: an older hook that rewrote the router leaves a stale record.
plugin_version() { python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["version"])' "$ROOT/.claude-plugin/plugin.json" 2>/dev/null || true; }
deployed_version() {
  local v="" h=""
  if [ -f "$VERSION_FILE" ]; then read -r v h < "$VERSION_FILE" || true; fi
  if [ -n "$v" ] && [ -f "$BIN" ] && [ "$h" = "$(sha "$BIN")" ]; then printf '%s' "$v"; fi
}
# older <a> <b>: a < b as semver (non-numeric => false, so the deploy goes ahead)
older() { python3 -c 'import sys;v=lambda s:tuple(map(int,s.split(".")));sys.exit(v(sys.argv[1])>=v(sys.argv[2]))' "$1" "$2" 2>/dev/null; }
# record_version: leaves "<version> <sha>" for the router that is deployed NOW, from every path that
# ends with this plugin's router in place (a copy, or one that was already current). Never lowers a
# valid record; written to a temp file and mv'd so a reader never sees half a line; never fails the hook.
record_version() {
  [ -n "$VERSION" ] || return 0
  local d tmp; d="$(deployed_version)"
  [ "$d" = "$VERSION" ] && return 0
  if [ -z "$d" ] || older "$d" "$VERSION"; then
    tmp="$(mktemp "$VERSION_FILE.XXXXXX")" || return 0
    { printf '%s %s\n' "$VERSION" "$(sha "$BIN")" > "$tmp" && mv "$tmp" "$VERSION_FILE"; } || rm -f "$tmp"
  fi
  return 0
}
healthy() { curl -fsS -m 3 "http://127.0.0.1:$PORT/-/health" >/dev/null 2>&1; }

# ------------------------------------------------------------------ uninstall
if [ "${1:-}" = "--uninstall" ]; then
  if [ "$SVC" = launchd ]; then
    launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null || true; rm -f "$PLIST"
  else
    systemctl --user disable --now claude-router.service 2>/dev/null || true
    rm -f "$UNIT"; systemctl --user daemon-reload 2>/dev/null || true
  fi
  rm -f "$BIN" "$VERSION_FILE"
  log "claude-router service and $BIN removed."
  log "Left in place on purpose: $ENV_FILE (your key) and $SETTINGS."
  exit 0
fi

[ -f "$ROUTER_SRC" ] || die "no falta el router empaquetado ($ROUTER_SRC)"

# ------------------------------------------------------- fast no-op (the hook path)
# Runs on EVERY SessionStart. When the deployed router already matches the bundled one
# and the service is healthy, do nothing and print nothing — a hook that talks every
# session pollutes every session.
VERSION="$(plugin_version)"
if [ "${1:-}" != "--force" ] && [ -f "$BIN" ] \
   && [ "$(sha "$BIN")" = "$(sha "$ROUTER_SRC")" ] && healthy; then
  record_version   # a router that was already current still has to arm the guard (SC-2349)
  exit 0
fi

# ------------------------------------------------------------------ never downgrade
DEPLOYED="$(deployed_version)"
if [ "${1:-}" != "--force" ] && [ -n "$VERSION" ] && [ -n "$DEPLOYED" ] && older "$VERSION" "$DEPLOYED"; then
  echo "claude-router: no sustituyo el router $DEPLOYED por el $VERSION de este plugin (sesión con el plugin viejo); actualiza el plugin o --force" >&2
  exit 0
fi

# ------------------------------------------------------------------ preflight
NODE=""
for c in "${NODE_OVERRIDE:-}" "$(command -v node 2>/dev/null || true)" \
         /opt/homebrew/bin/node /usr/local/bin/node "$HOME/.volta/bin/node" \
         $(ls -d "$HOME"/.nvm/versions/node/*/bin/node 2>/dev/null | sort -V | tail -1) \
         $(ls -d "$HOME"/.local/share/mise/installs/node/*/bin/node 2>/dev/null | sort -V | tail -1); do
  [ -n "$c" ] && [ -x "$c" ] && NODE="$c" && break
done
[ -n "$NODE" ] || die "no encuentro node. brew install node, o NODE_OVERRIDE=/ruta/node"
NODE_MAJOR="$("$NODE" -p 'process.versions.node.split(".")[0]')"
[ "$NODE_MAJOR" -ge 18 ] || die "requiere node >= 18, hay $("$NODE" -v)"
REAL="$("$NODE" -p 'process.execPath' 2>/dev/null || true)"
[ -n "$REAL" ] && [ -x "$REAL" ] && NODE="$REAL"
"$NODE" --check "$ROUTER_SRC" || die "el router empaquetado no parsea"

# ------------------------------------------------------------------ deploy
mkdir -p "$HOME/.local/bin" "$ENV_DIR"; chmod 700 "$ENV_DIR"
cp "$ROUTER_SRC" "$BIN"; chmod 755 "$BIN"
record_version

if [ -f "$ENV_FILE" ]; then :; else
  cp "$ENV_EXAMPLE" "$ENV_FILE"; chmod 600 "$ENV_FILE"
fi

if [ "$SVC" = launchd ]; then
  LOG_DIR="$HOME/Library/Logs"; mkdir -p "$LOG_DIR"
  cat > "$PLIST" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>$LABEL</string>
  <key>ProgramArguments</key><array><string>$NODE</string><string>$BIN</string></array>
  <key>EnvironmentVariables</key><dict>
    <key>CLAUDE_ROUTER_PORT</key><string>$PORT</string>
    <key>CLAUDE_ROUTER_MODELS</key><string>$ROUTER_MODELS</string>
    <key>CLAUDE_ROUTER_LOCAL_RE</key><string>$ROUTER_LOCAL_RE</string>
$PLIST_FORCE
  </dict>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><dict><key>SuccessfulExit</key><false/></dict>
  <key>ThrottleInterval</key><integer>10</integer>
  <key>LimitLoadToSessionType</key><string>Aqua</string>
  <key>ProcessType</key><string>Interactive</string>
  <key>StandardOutPath</key><string>$LOG_DIR/claude-router.log</string>
  <key>StandardErrorPath</key><string>$LOG_DIR/claude-router.err</string>
</dict>
</plist>
PLIST
  launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null || true
  launchctl bootstrap "gui/$(id -u)" "$PLIST"
else
  mkdir -p "$(dirname "$UNIT")"
  cat > "$UNIT" <<UNIT
[Unit]
Description=claude-router: proxy local por-modelo para Claude Code
After=network-online.target

[Service]
ExecStart=$NODE $BIN
ExecReload=/bin/kill -HUP \$MAINPID
Restart=always
RestartSec=2
Environment=CLAUDE_ROUTER_PORT=$PORT
Environment=CLAUDE_ROUTER_MODELS=$ROUTER_MODELS
Environment=CLAUDE_ROUTER_LOCAL_RE=$ROUTER_LOCAL_RE
UNIT
  if [ -n "$FORCE_ENV_LINE" ]; then printf '%s\n' "$FORCE_ENV_LINE" >> "$UNIT"; fi
  cat >> "$UNIT" <<'UNIT'

[Install]
WantedBy=default.target
UNIT
  systemctl --user daemon-reload
  systemctl --user enable --now claude-router.service
fi

# ---- settings.json: point Claude Code at the router (unless a local front already does) + picker ----
if [ -f "$SETTINGS" ]; then cp "$SETTINGS" "$SETTINGS.bak-$(date +%Y%m%d-%H%M%S)"; fi
# La lógica vive en settings_env.py (probada en CI). Respeta el "modo frente": con un
# HTTPS_PROXY de loopback y ANTHROPIC_BASE_URL=https://api.anthropic.com (el x86 desde el
# 22-09, para que Remote Control publique las sesiones) NO toca ANTHROPIC_BASE_URL.
SETTINGS="$SETTINGS" ROUTER_MODELS="$ROUTER_MODELS" PORT="$PORT" python3 "$ROOT/scripts/settings_env.py"

# ------------------------------------------------------------------ verify
if grep -q CHANGEME "$ENV_FILE" 2>/dev/null; then
  log "claude-router desplegado. FALTA 1 PASO: rellena $ENV_FILE (gateway URL + key) y arranca:"
  [ "$SVC" = launchd ] && log "  launchctl kickstart -k gui/$(id -u)/$LABEL" \
                       || log "  systemctl --user restart claude-router"
  exit 0
fi
sleep 1
if healthy; then
  log "claude-router desplegado y sano en :$PORT (gateway $(curl -fsS -m3 http://127.0.0.1:$PORT/-/health | python3 -c 'import json,sys;print(json.load(sys.stdin).get("gateway"))' 2>/dev/null || echo '?'))"
else
  log "desplegado pero NO contesta en :$PORT — mira el log:"
  [ "$SVC" = launchd ] && log "  tail -20 ~/Library/Logs/claude-router.err" \
                       || log "  journalctl --user -u claude-router -n 20"
fi
