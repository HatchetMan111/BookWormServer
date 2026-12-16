#!/usr/bin/env bash
# =============================================================================
#  BookWormServer Mock-Harness (kein Proxmox-Host, kein Docker nötig)
#
#  Prüft:
#   • Host-Installer: pct-create-Argumente, Template/Storage, Bind-Mount,
#     Env-Übergabe an das In-Container-Skript, Summary, Validierungen,
#     Status/Update/Uninstall.
#   • In-Container-Skript: Compose-Datei (identisch zu deploy/), .env, Unit,
#     Verzeichnisse, Docker-/Health-Aufrufe – mit fakebin-Mocks.
#
#  Aufruf: harness/run.sh
# =============================================================================
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(dirname "$HERE")"
FAKEBIN="$HERE/fakebin"
INSTALLER="$REPO/install/bookworm.sh"
COMPOSE_SRC="$REPO/deploy/docker-compose.yml"

WORK="$(mktemp -d /tmp/bookworm-harness.XXXXXX)"
STATE="$WORK/state"
INNER="$WORK/inner.sh"
mkdir -p "$STATE"

export PATH="$FAKEBIN:$PATH"
export BOOKWORM_TEST=1
export HARNESS_STATE="$STATE"

PASS=0
FAIL=0
FAILED_CASES=()

ok()   { PASS=$((PASS + 1)); printf 'OK   %s\n' "$*"; }
bad()  { FAIL=$((FAIL + 1)); printf 'FAIL %s\n' "$*"; }

assert_eq() {
  local got="$1" want="$2" msg="$3"
  [[ "$got" == "$want" ]] && ok "$msg" || bad "$msg (got=[$got] want=[$want])"
}
assert_contains() {
  local hay="$1" needle="$2" msg="$3"
  grep -qF -- "$needle" <<< "$hay" && ok "$msg" || bad "$msg (fehlt: [$needle])"
}
assert_not_contains() {
  local hay="$1" needle="$2" msg="$3"
  grep -qF -- "$needle" <<< "$hay" && bad "$msg (unerwartet: [$needle])" || ok "$msg"
}
assert_file() {
  [[ -e "$1" ]] && ok "$2" || bad "$2 (fehlt: $1)"
}
assert_no_file() {
  [[ ! -e "$1" ]] && ok "$2" || bad "$2 (existiert: $1)"
}
assert_mode() {
  local got
  got=$(stat -c '%a' "$1" 2>/dev/null || echo "?")
  [[ "$got" == "$2" ]] && ok "$3" || bad "$3 (mode $got, want $2)"
}

reset_state() {
  rm -rf "$STATE"
  mkdir -p "$STATE"
}

seed_env() {
  cat > "$STATE/env" <<EOF
PUID=$(id -u)
PGID=$(id -g)
TZ=Europe/Berlin
BOOKWORM_PORT=8484
FILES_PORT=8081
FILES_USER=admin
FILES_PASS=Testpass123
MEDIA_DIR=/mnt/audiobooks
DOWNLOAD_DIR=/mnt/audiobooks/.bookworm-downloads
EOF
}

seed_ct() { # <id> <hostname>
  mkdir -p "$STATE"
  touch "$STATE/ct-$1"
  printf 'hostname: %s\n' "$2" > "$STATE/ct-$1.conf"
}

run_installer() {
  OUT=$(env HARNESS_STATE="$STATE" BOOKWORM_TEST=1 LXC_DIR="$STATE/lxc" bash "$INSTALLER" "$@" 2>&1)
  RC=$?
  printf '%s' "$OUT" > "$WORK/last.out"
}

case_static() {
  local s hostpart
  s=$(cat "$INSTALLER")
  hostpart=$(awk '/^write_inner_script\(\)/{exit} {print}' "$INSTALLER")
  assert_not_contains "$hostpart" "umask 077" "kein globales umask 077 im Host-Teil (pct create)"
  assert_contains "$s" 'chmod 0600 "$LOG_FILE"' "Installer-Log ist 600"
  assert_contains "$s" "cleanup_orphan_ct_dir" "Orphan-Cleanup vorhanden"
}

case_orphan_cleanup() {
  reset_state
  seed_env
  mkdir -p "$STATE/lxc/211/rootfs" "$STATE/lxc/211/passthrough"
  : > "$STATE/lxc/211/rules.seccomp"
  run_installer --non-interactive --id 211 --disk 4 --files-password Testpass123
  assert_eq "$RC" 0 "bekannte pct-destroy-Reste werden geräumt"
  assert_contains "$OUT" "verwaiste LXC-Reste" "Cleanup wird gemeldet"
  assert_no_file "$STATE/lxc/211" "Orphan-Verzeichnis entfernt"
}

case_orphan_refuse() {
  reset_state
  mkdir -p "$STATE/lxc/212"
  echo "wichtige-daten" > "$STATE/lxc/212/datei.txt"
  run_installer --non-interactive --id 212 --disk 4 --files-password Testpass123
  [[ "$RC" -ne 0 ]] && ok "fremde Dateien im Orphan-Verzeichnis → Abbruch" || bad "fremde Dateien ignoriert"
  assert_contains "$OUT" "manuell prüfen" "klare Orphan-Fehlermeldung"
  assert_file "$STATE/lxc/212/datei.txt" "fremde Datei bleibt erhalten"
}

case_oneliner_options() {
  reset_state
  OUT=$(env HARNESS_STATE="$STATE" BOOKWORM_TEST=1 LXC_DIR="$STATE/lxc" \
    bash -c "$(cat "$INSTALLER")" --non-interactive --id 211 \
    --media-path "$WORK/me,dia" --files-password Testpass123 2>&1)
  RC=$?
  [[ "$RC" -ne 0 ]] && ok "Optionen hinter bash -c werden geparst" || bad "Optionen hinter bash -c ignoriert"
  assert_contains "$OUT" "kein Komma" "Fehlermeldung erreicht (Argument-Fallback)"
}

case_help() {
  reset_state
  run_installer --help
  assert_eq "$RC" 0 "--help Exit 0"
  assert_contains "$OUT" "raw.githubusercontent.com/HatchetMan111/BookWormServer" "One-Liner in Hilfe"
  assert_contains "$OUT" "--media-path" "Hilfe nennt --media-path"
}

case_fresh_install() {
  reset_state
  seed_env
  local media="$WORK/media"
  mkdir -p "$media"

  run_installer --non-interactive --id 210 --cores 2 --memory 2048 --disk 8 \
    --media-path "$media" --files-password Testpass123

  assert_eq "$RC" 0 "Install-Exit 0"
  assert_contains "$OUT" "http://10.0.0.50:8484" "Summary: Bookworm-URL"
  assert_contains "$OUT" "http://10.0.0.50:8081" "Summary: Dateibrowser-URL"
  assert_contains "$OUT" "admin / Testpass123" "Summary: Dateibrowser-Login"
  assert_contains "$OUT" 'BookWormServer/main/install/bookworm.sh)" --update' "Summary: Update-One-Liner"

  local c
  c=$(cat "$STATE/pct-create.args" 2>/dev/null || true)
  assert_contains "$c" "--hostname bookworm" "CT-Hostname bookworm"
  assert_contains "$c" "--cores 2" "2 vCPU"
  assert_contains "$c" "--memory 2048" "2048 MB RAM"
  assert_contains "$c" "--rootfs local-lvm:8" "Rootfs auf Thin-Pool"
  assert_contains "$c" "--unprivileged 1" "unprivileged"
  assert_contains "$c" "--features nesting=1,keyctl=1" "Docker-Features gesetzt"
  assert_contains "$c" "--onboot 1" "onboot=1"

  local s
  s=$(cat "$STATE/pct.log" 2>/dev/null || true)
  assert_contains "$s" "set 210 -mp0 ${media},mp=/mnt/audiobooks,backup=0" "Bind-Mount mp0 gesetzt"
  assert_contains "$s" "push 210" "Setup-Skript in CT kopiert"
  assert_contains "$s" "bash /tmp/bookworm-provision.sh" "In-Container-Setup gestartet"
  assert_contains "$s" "FILES_PASS=Testpass123" "Dateibrowser-Passwort an CT übergeben"
  assert_contains "$s" "MEDIA_MOUNTED=1" "Bind-Mount an CT gemeldet"
  assert_contains "$s" "MEDIA_DIR=/mnt/audiobooks" "Container-Medienpfad übergeben"
}

case_inner_script() {
  reset_state
  local app="$WORK/app" sysd="$WORK/systemd"
  mkdir -p "$app" "$sysd"

  env APP_DIR="$app" PUID="$(id -u)" PGID="$(id -g)" TZ=Europe/Berlin \
    BOOKWORM_PORT=8484 FILES_PORT=8081 FILES_USER=admin FILES_PASS=Testpass123 \
    MEDIA_DIR="$app/bookworm/audiobooks" \
    DOWNLOAD_DIR="$app/bookworm/audiobooks/.bookworm-downloads" \
    MEDIA_MOUNTED=0 BOOKWORM_TEST=1 SYSTEMD_DIR="$sysd" \
    bash "$INNER" > "$WORK/inner.out" 2>&1
  local rc=$?
  assert_eq "$rc" 0 "In-Container-Setup Exit 0"
  assert_contains "$(cat "$WORK/inner.out")" "In-Container-Setup fertig" "Setup-Abschlussmeldung"

  assert_file "$app/docker-compose.yml" "Compose-Datei geschrieben"
  if diff -q "$COMPOSE_SRC" "$app/docker-compose.yml" >/dev/null 2>&1; then
    ok "Compose-Datei identisch mit deploy/docker-compose.yml"
  else
    bad "Compose-Datei weicht von deploy/docker-compose.yml ab"
  fi

  assert_file "$app/.env" ".env geschrieben"
  assert_mode "$app/.env" 600 ".env ist 600"
  local e
  e=$(cat "$app/.env")
  assert_contains "$e" "PUID=$(id -u)" ".env: PUID"
  assert_contains "$e" "FILES_PASS=Testpass123" ".env: Dateibrowser-Passwort"
  assert_contains "$e" "MEDIA_DIR=$app/bookworm/audiobooks" ".env: Medienpfad"
  assert_contains "$e" "BOOKWORM_PORT=8484" ".env: Bookworm-Port"

  assert_file "$app/bookworm/config" "Config-Ordner"
  assert_file "$app/bookworm/audiobooks/.bookworm-downloads" "Download-Ordner"

  assert_file "$sysd/bookworm.service" "systemd-Unit geschrieben"
  local u
  u=$(cat "$sysd/bookworm.service")
  assert_contains "$u" "ExecStart=" "Unit: ExecStart"
  assert_contains "$u" "compose up -d --remove-orphans" "Unit: compose up"
  assert_contains "$u" "WantedBy=multi-user.target" "Unit: Autostart"

  local d
  d=$(cat "$STATE/docker.log" 2>/dev/null || true)
  assert_contains "$d" "compose config -q" "docker compose config geprüft"
  assert_contains "$d" "compose pull" "Images gepullt"
  assert_contains "$d" "compose up -d" "Stack gestartet"

  local cl
  cl=$(cat "$STATE/curl.log" 2>/dev/null || true)
  assert_contains "$cl" "127.0.0.1:8484/api/health" "Bookworm-Health geprüft"
  assert_contains "$cl" "-u admin:Testpass123" "dufs-Health mit Login geprüft"
}

case_inner_media_mount() {
  reset_state
  local app="$WORK/app-mnt" mnt="$WORK/mnt" sysd="$WORK/systemd-mnt"
  mkdir -p "$app" "$mnt" "$sysd"

  env APP_DIR="$app" PUID="$(id -u)" PGID="$(id -g)" TZ=Europe/Berlin \
    BOOKWORM_PORT=8484 FILES_PORT=8081 FILES_USER=admin FILES_PASS=Testpass123 \
    MEDIA_DIR="$mnt" DOWNLOAD_DIR="$mnt/.bookworm-downloads" \
    MEDIA_MOUNTED=1 BOOKWORM_TEST=1 SYSTEMD_DIR="$sysd" \
    bash "$INNER" > "$WORK/inner-mnt.out" 2>&1
  assert_eq "$?" 0 "In-Container-Setup mit Bind-Mount Exit 0"
  assert_file "$mnt/.bookworm-downloads" "Download-Ordner im Bind-Mount"
  assert_contains "$(cat "$app/.env")" "MEDIA_DIR=$mnt" ".env zeigt auf Bind-Mount"
}

case_validation_ports() {
  reset_state
  run_installer --non-interactive --id 211 --port 9090 --files-port 9090 \
    --files-password Testpass123
  [[ "$RC" -ne 0 ]] && ok "gleicher Port wird abgelehnt" || bad "gleicher Port akzeptiert"
  assert_contains "$OUT" "müssen verschieden sein" "klare Port-Fehlermeldung"
  assert_no_file "$STATE/pct-create.args" "kein CT bei Port-Fehler"
}

case_validation_media() {
  reset_state
  run_installer --non-interactive --id 211 --media-path "$WORK/me,dia" \
    --files-password Testpass123
  [[ "$RC" -ne 0 ]] && ok "Kommata im Medienpfad abgelehnt" || bad "Kommata akzeptiert"
  assert_contains "$OUT" "kein Komma" "klare Medienpfad-Fehlermeldung"
}

case_validation_password() {
  reset_state
  run_installer --non-interactive --id 211 --files-password 'ab@cd'
  [[ "$RC" -ne 0 ]] && ok "ungültiges Dateibrowser-Passwort abgelehnt" || bad "ungültiges Passwort akzeptiert"
  assert_contains "$OUT" "nur Buchstaben/Zahlen" "klare Passwort-Fehlermeldung"
}

case_status() {
  reset_state
  seed_env
  seed_ct 210 bookworm
  run_installer --status --id 210
  assert_eq "$RC" 0 "Status Exit 0"
  assert_contains "$OUT" "http://10.0.0.50:8484" "Status: Bookworm-URL"
  assert_contains "$OUT" "http://10.0.0.50:8081" "Status: Dateibrowser-URL"
  assert_contains "$OUT" "bookworm running" "Status: Container-Liste"
}

case_uninstall() {
  reset_state
  seed_ct 210 bookworm
  run_installer --uninstall --id 210 --yes
  assert_eq "$RC" 0 "Uninstall Exit 0"
  assert_contains "$OUT" "gelöscht" "Uninstall-Meldung"
  assert_no_file "$STATE/ct-210" "CT-Datei entfernt"
  assert_contains "$(cat "$STATE/pct.log" 2>/dev/null || true)" "destroy 210" "pct destroy aufgerufen"
}

case_update() {
  reset_state
  seed_env
  seed_ct 210 bookworm
  run_installer --update --id 210
  assert_eq "$RC" 0 "Update Exit 0"
  assert_contains "$OUT" "Update abgeschlossen" "Update-Meldung"
  assert_contains "$(cat "$STATE/pct.log" 2>/dev/null || true)" "exec 210 :: bash -c" "Update lief im CT"
  assert_contains "$(cat "$STATE/pct.log" 2>/dev/null || true)" "systemctl restart bookworm.service" "Service neu gestartet"
}

case_occupied_update() {
  reset_state
  seed_env
  seed_ct 212 bookworm
  run_installer --non-interactive --id 212 --files-password Testpass123
  assert_eq "$RC" 0 "belegter bookworm-CT → Update Exit 0"
  assert_contains "$OUT" "Update abgeschlossen" "kein Neu-Anlegen, Update"
  assert_no_file "$STATE/pct-create.args" "kein zweites pct create"
}

case_force_foreign() {
  reset_state
  seed_ct 213 other
  run_installer --non-interactive --force --id 213 --files-password Testpass123
  [[ "$RC" -ne 0 ]] && ok "--force auf fremden CT abgelehnt" || bad "--force auf fremden CT erlaubt"
  assert_contains "$OUT" "--force verweigert" "klare --force-Fehlermeldung"
}

# ── In-Container-Skript vorab extrahieren ──────────────────────────────────
bash "$INSTALLER" --print-inner > "$INNER" 2>/dev/null
if [[ ! -s "$INNER" ]]; then
  echo "FATAL: --print-inner lieferte kein Skript" >&2
  exit 1
fi

for c in static help orphan_cleanup orphan_refuse oneliner_options fresh_install inner_script inner_media_mount validation_ports \
         validation_media validation_password status uninstall update \
         occupied_update force_foreign; do
  case_$c
done

printf '\n%d OK, %d FAIL\n' "$PASS" "$FAIL"
if ((FAIL > 0)); then
  printf 'Details: %s/last.out (letzter Lauf)\n' "$WORK"
  exit 1
fi
rm -rf "$WORK"
exit 0
