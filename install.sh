#!/bin/sh
# Install Zwarm on a Linux server: Docker, a swarm, Zwarm, its agent, and (if you want a domain) DNZ Proxy.
#
#   curl -fsSL https://raw.githubusercontent.com/terrific-ci/zwarm/main/install.sh | sudo sh
#
# Running it again is safe: what is already there stays as it is.
#
# Every question can be answered with an environment variable instead (sudo -E keeps them):
#   ZWARM_LANG               en or id
#   ZWARM_DOCKER             skip: never install or update Docker; update: update it, or install it if missing
#   ZWARM_ADVERTISE_IP       address other servers reach this one at
#   ZWARM_SWARM_NAME         name shown in Zwarm (default: this server's name)
#   ZWARM_PORT               port Zwarm opens (default: 8080)
#   ZWARM_PROXY              dnz: install DNZ Proxy; existing: use the DNZ that already runs here; none: port only
#   ZWARM_DNZ_SERVICE, ZWARM_DNZ_USERNAME, ZWARM_DNZ_PASSWORD    for existing: its service, and a superadmin in it
#   ZWARM_CERT               letsencrypt or upload; with existing also http: Let's Encrypt without a Cloudflare token
#   ZWARM_CLOUDFLARE_TOKEN   for letsencrypt; needs Zone Read and DNS Edit
#   ZWARM_AGREE              yes: you agree to the Let's Encrypt terms
#   ZWARM_EMAIL              for letsencrypt, optional
#   ZWARM_CERT_FILE, ZWARM_KEY_FILE   for upload, PEM files on this server
#   ZWARM_DOMAIN             full domain for Zwarm, such as zwarm.example.com
#   ZWARM_PUBLIC_IP          address visitors reach this server at
#   ZWARM_FIREWALL           close: close other ports, keeping 80, 443, SSH and running services; keep: change nothing
#   ZWARM_BLOCK_GUESSES      yes or no: block addresses that keep guessing SSH passwords
#   ZWARM_AUTO_UPDATE        yes or no: install security updates around 03:00, and restart when needed
#   ZWARM_USERNAME, ZWARM_PASSWORD    the first account
#   ZWARM_IMAGE              image to run (default: terrificci/zwarm:latest)
set -eu
umask 077

IMAGE=${ZWARM_IMAGE:-terrificci/zwarm:latest}
PORT=${ZWARM_PORT:-8080}
STACK=zwarm
SERVICE=zwarm_server
VOLUME=zwarm_data
AGENT=zwarm-agent
NETWORK=dnz-apps
TERMS=https://letsencrypt.org/repository/
# Formulir token Cloudflare yang nama dan izinnya sudah terisi: Zone Read dan DNS Edit.
TOKENS='https://dash.cloudflare.com/profile/api-tokens?permissionGroupKeys=%5B%7B%22key%22%3A%22zone%22%2C%22type%22%3A%22read%22%7D%2C%7B%22key%22%3A%22dns%22%2C%22type%22%3A%22edit%22%7D%5D&accountId=%2A&zoneId=all&name=Zwarm'
L=en TTY='' HIDDEN='' TMP=''

# Rahasia dari environment dipindah ke variabel biasa, supaya tidak diwarisi perintah lain.
PASSWORD=${ZWARM_PASSWORD:-} TOKEN=${ZWARM_CLOUDFLARE_TOKEN:-} DNZ_PASS=${ZWARM_DNZ_PASSWORD:-}
unset ZWARM_PASSWORD ZWARM_CLOUDFLARE_TOKEN ZWARM_DNZ_PASSWORD

if [ -t 1 ]; then B=$(printf '\033[1m') C=$(printf '\033[34m') D=$(printf '\033[2m') R=$(printf '\033[31m') Y=$(printf '\033[33m') N=$(printf '\033[0m'); else B='' C='' D='' R='' Y='' N=''; fi

# --- Tampilan dan pertanyaan ---------------------------------------------------

t() { if [ "$L" = id ]; then printf '%s' "$2"; else printf '%s' "$1"; fi; }
title() { printf '\n%s%s%s\n' "$B" "$(t "$1" "$2")" "$N"; }
ok() { printf '  %s✓%s %s\n' "$C" "$N" "$(t "$1" "$2")"; }
say() { printf '  %s\n' "$(t "$1" "$2")"; }
warn() { printf '  %s!%s %s\n' "$Y" "$N" "$(t "$1" "$2")"; }
fail() { printf '\n%s%s%s %s\n' "$R" "$(t 'Stopped:' 'Berhenti:')" "$N" "$(t "$1" "$2")" >&2; exit 1; }

tidy() {
  if [ -n "$HIDDEN" ]; then stty echo <&3 2>/dev/null || true; HIDDEN=''; fi
  if [ -n "$TMP" ]; then rm -rf "$TMP"; fi
}
trap tidy EXIT
trap 'echo; exit 130' INT TERM HUP

# Skripnya sendiri datang lewat stdin, jadi jawaban dibaca dari terminal.
open_tty() { if (: </dev/tty) 2>/dev/null; then exec 3</dev/tty; TTY=1; fi; }

need_tty() { [ -n "$TTY" ] || fail "no terminal to ask in; set $1 (see the top of install.sh)" "tidak ada terminal untuk bertanya; isi $1 (lihat bagian atas install.sh)"; }

# ask VARIABEL "English" "Indonesia" [bawaan]; hasilnya di $A
ask() {
  need_tty "$1"
  if [ -n "${4:-}" ]; then printf '  %s %s[%s]%s: ' "$(t "$2" "$3")" "$D" "$4" "$N"; else printf '  %s: ' "$(t "$2" "$3")"; fi
  IFS= read -r A <&3 || { echo; fail 'no answer' 'tidak ada jawaban'; }
  [ -n "$A" ] || A=${4:-}
}

ask_hidden() {
  need_tty "$1"
  printf '  %s: ' "$(t "$2" "$3")"
  HIDDEN=1; stty -echo <&3 2>/dev/null || true
  IFS= read -r A <&3 || { echo; fail 'no answer' 'tidak ada jawaban'; }
  stty echo <&3 2>/dev/null || true; HIDDEN=''
  echo
}

# choose VARIABEL bawaan baris...; hasilnya nomor di $A
choose() {
  cv=$1 cd=$2; shift 2
  ci=0
  for c in "$@"; do ci=$((ci + 1)); printf '  %s%s%s  %s\n' "$C" "$ci" "$N" "$c"; done
  while :; do
    ask "$cv" 'Choice' 'Pilihan' "$cd"
    case $A in ''|*[!0-9]*) ;; *) if [ "$A" -ge 1 ] && [ "$A" -le "$ci" ]; then return; fi ;; esac
    warn "type a number from 1 to $ci" "ketik angka 1 sampai $ci"
  done
}

have() { command -v "$1" >/dev/null 2>&1; }

# --- Server ini ----------------------------------------------------------------

# Port TCP yang sedang didengarkan, dari kernel langsung: tidak semua server punya ss atau netstat.
busy() {
  hex=$(printf '%04X' "$1")
  cat /proc/net/tcp /proc/net/tcp6 2>/dev/null | awk -v p=":$hex" '$4 == "0A" && substr($2, length($2) - 4) == p { f = 1 } END { exit !f }'
}

addresses() {
  if have ip; then
    ip -4 -o addr show scope global 2>/dev/null | awk '$2 !~ /^(docker|br-|veth|lxc|virbr)/ { split($4, a, "/"); print a[1] }'
  else
    hostname -I 2>/dev/null | tr ' ' '\n' | grep -E '^[0-9.]+$'
  fi
}

is_ip() {
  case $1 in
    *[!0-9a-fA-F:.]*|'') return 1 ;;
    *:*) return 0 ;;
    *) printf '%s' "$1" | awk -F. '{ if (NF != 4) exit 1; for (i = 1; i <= 4; i++) if ($i == "" || $i > 255 || $i ~ /[^0-9]/) exit 1 }' ;;
  esac
}

private_ip() { case $1 in 10.*|192.168.*|127.*|169.254.*|172.1[6-9].*|172.2[0-9].*|172.3[01].*|100.6[4-9].*|100.[7-9][0-9].*|100.1[01][0-9].*|100.12[0-7].*) return 0 ;; esac; return 1; }

public_ip() { curl -4 -fsS -m 6 https://cloudflare.com/cdn-cgi/trace 2>/dev/null | sed -n 's/^ip=//p' || true; }

# --- 1. Docker -----------------------------------------------------------------

docker_step() {
  title 'Docker' 'Docker'
  if ! have docker; then
    [ "${ZWARM_DOCKER:-}" != skip ] || fail 'Docker is not installed, and ZWARM_DOCKER=skip says not to install it. Install Docker first, or unset ZWARM_DOCKER' 'Docker belum terpasang, dan ZWARM_DOCKER=skip melarang memasangnya. Pasang Docker dulu, atau hapus ZWARM_DOCKER'
    if [ -z "${ZWARM_DOCKER:-}" ] && [ -n "$TTY" ]; then
      say 'Docker is not installed yet.' 'Docker belum terpasang.'
      ask ZWARM_DOCKER 'Install it now? (y/n)' 'Pasang sekarang? (y/t)' y
      case $A in y|Y|yes|ya) ;; *) fail 'Zwarm needs Docker' 'Zwarm butuh Docker' ;; esac
    fi
    say 'Installing Docker (a few minutes)…' 'Memasang Docker (beberapa menit)…'
    curl -fsSL https://get.docker.com -o "$TMP/docker.sh" || fail 'could not download get.docker.com' 'get.docker.com tidak bisa diunduh'
    LC_ALL=C sh "$TMP/docker.sh" >"$TMP/docker.log" 2>&1 </dev/null || { reason "$TMP/docker.log" >&2; fail 'Docker could not be installed; the reason is above' 'Docker gagal dipasang; penyebabnya ada di atas'; }
    if have systemctl; then systemctl enable --now docker >/dev/null 2>&1 || true; fi
  else
    version=$(docker version --format '{{.Server.Version}}' 2>/dev/null) || fail 'Docker is installed but not running; start it with: systemctl start docker' 'Docker terpasang tapi tidak berjalan; nyalakan dengan: systemctl start docker'
    choice=${ZWARM_DOCKER:-}
    # Pemasangan ulang tidak perlu bertanya lagi.
    if [ -z "$choice" ] && [ -n "$TTY" ] && [ -z "$INSTALLED" ]; then
      say "Docker $version is installed." "Docker $version sudah terpasang."
      choose ZWARM_DOCKER 1 "$(t 'Keep it' 'Biarkan')" "$(t 'Update it (running containers may restart)' 'Perbarui (container yang berjalan bisa dimulai ulang)')"
      if [ "$A" = 2 ]; then choice=update; fi
    fi
    if [ "$choice" = update ]; then update_docker; fi
  fi
  version=$(docker version --format '{{.Server.Version}}' 2>/dev/null) || fail 'Docker does not answer' 'Docker tidak menjawab'
  ok "Docker $version" "Docker $version"
}

# 20 baris terakhir log, tanpa peringatan repo ganda dari apt, yang bisa puluhan baris dan menutupi error aslinya.
# Error yang muncul lebih awal dari itu ikut ditampilkan di depan.
reason() {
  awk '/ is configured multiple times in / { next }
    { l[++n] = $0 }
    END { s = n > 20 ? n - 19 : 1
      for (i = 1; i <= n; i++) if (i >= s || l[i] ~ /^(E|Err|Error|ERROR):/) print l[i] }' "$1"
}

update_failed() { fail 'Docker could not be updated; the reason is above. To go on without updating, run this again and keep Docker as it is' 'Docker gagal diperbarui; penyebabnya ada di atas. Untuk lanjut tanpa memperbarui, jalankan lagi dan biarkan Docker apa adanya'; }

update_docker() {
  say 'Updating Docker…' 'Memperbarui Docker…'
  if have apt-get; then
    set --
    for p in docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin docker.io; do
      if dpkg-query -W -f='${Status}' "$p" 2>/dev/null | grep -q 'ok installed'; then set -- "$@" "$p"; fi
    done
    [ $# -gt 0 ] || { warn 'Docker was not installed with apt; skipped' 'Docker tidak dipasang lewat apt; dilewati'; return; }
    { LC_ALL=C apt-get update && LC_ALL=C DEBIAN_FRONTEND=noninteractive apt-get install -y --only-upgrade "$@"; } >"$TMP/docker.log" 2>&1 </dev/null || { reason "$TMP/docker.log" >&2; update_failed; }
  elif have dnf; then
    LC_ALL=C dnf upgrade -y docker-ce docker-ce-cli containerd.io >"$TMP/docker.log" 2>&1 </dev/null || { reason "$TMP/docker.log" >&2; update_failed; }
  else
    warn 'cannot update Docker on this system; skipped' 'Docker di sistem ini tidak bisa diperbarui dari sini; dilewati'; return
  fi
  i=0
  until docker version >/dev/null 2>&1; do i=$((i + 1)); [ $i -lt 30 ] || fail 'Docker did not come back' 'Docker tidak menyala lagi'; sleep 2; done
}

# --- 2. Swarm ------------------------------------------------------------------

# Server yang sudah ada di swarm ini, manager dulu. Satu baris per server: nama|peran|alamat|keadaan|id.
members() {
  # shellcheck disable=SC2046
  docker node inspect $(docker node ls -q) --format '{{.Spec.Role}}|{{.Description.Hostname}}|{{.Status.Addr}}|{{if .ManagerStatus}}{{.ManagerStatus.Addr}}{{end}}|{{.Status.State}}|{{.Spec.Availability}}|{{.ID}}' |
    sort | awk -F'|' '{ ip = $4; sub(/:[0-9]+$/, "", ip); if (ip == "") ip = $3; state = $5 == "ready" ? $6 : $5; print $2 "|" $1 "|" ip "|" state "|" $7 }'
}

show_members() {
  self=$(docker info --format '{{.Swarm.NodeID}}')
  members >"$TMP/members"
  if [ "$(awk -F'|' -v n="$NODE" '$1 == n { c++ } END { print c + 0 }' "$TMP/members")" -gt 1 ]; then PIN="node.id == $self"; fi
  MANAGERS=$(grep -c '^[^|]*|manager|' "$TMP/members" || true)
  workers=$(grep -c '^[^|]*|worker|' "$TMP/members" || true)
  OTHERS=$((MANAGERS + workers - 1))
  [ "$OTHERS" -gt 0 ] || return 0
  ok "Your swarm stays as it is. Managers: $MANAGERS, workers: $workers" "Swarm Anda tetap seperti semula. Manager: $MANAGERS, worker: $workers"
  echo
  awk -F'|' -v self="$self" -v here="$(t 'this server' 'server ini')" -v down="$(t 'not connected' 'tidak tersambung')" -v drain="$(t 'emptied' 'dikosongkan')" -v pause="$(t 'paused' 'dijeda')" -v more="$(t 'more' 'lainnya')" '
    { name[NR] = $1; role[NR] = $2; ip[NR] = $3; note[NR] = $5 == self ? here : $4 == "active" ? "" : $4 == "drain" ? drain : $4 == "pause" ? pause : down; if (length($1) > w) w = length($1) }
    END {
      for (i = 1; i <= NR && i <= 30; i++) { l = sprintf("    %-" w "s  %-7s  %-15s  %s", name[i], role[i], ip[i], note[i]); sub(/ +$/, "", l); print l }
      if (NR > 30) printf "    + %d %s\n", NR - 30, more
    }' "$TMP/members"
  if [ -n "$INSTALLED" ] || [ "$MANAGERS" -lt 2 ]; then return 0; fi
  echo
  say "Zwarm and its data will stay on $NODE. Install it only here, not on the other managers." "Zwarm dan datanya akan menetap di $NODE. Pasang hanya di sini, jangan di manager lain."
  if [ "$MANAGERS" = 2 ]; then warn 'With 2 managers, the swarm cannot be changed when one is down. Use 3.' 'Dengan 2 manager, swarm tidak bisa diubah kalau salah satunya mati. Sebaiknya 3.'; fi
}

swarm_step() {
  title 'Swarm' 'Swarm'
  case $(docker info --format '{{.Swarm.LocalNodeState}} {{.Swarm.ControlAvailable}}' 2>/dev/null) in
    'active true') ;;
    active*)
      at=$(docker info --format '{{range .Swarm.RemoteManagers}}{{.Addr}} {{end}}' 2>/dev/null | sed 's/:[0-9]* / /g; s/ *$//; s/ /, /g')
      fail "this server is only a worker. Run the installer on a manager instead${at:+: $at}" "server ini hanya pekerja (worker). Jalankan di server pengendali (manager)${at:+: $at}" ;;
    locked*) fail 'the swarm is locked; unlock it with: docker swarm unlock' 'swarm terkunci; buka dengan: docker swarm unlock' ;;
    *)
      ip=${ZWARM_ADVERTISE_IP:-}
      if [ -z "$ip" ]; then
        # shellcheck disable=SC2046
        set -- $(addresses)
        case $# in
          0) ask ZWARM_ADVERTISE_IP "This server's IP address" 'Alamat IP server ini'; ip=$A ;;
          1) ip=$1 ;;
          *)
            say 'Which address do your other servers reach this one at?' 'Lewat alamat mana server lain menghubungi server ini?'
            choose ZWARM_ADVERTISE_IP 1 "$@"
            shift $((A - 1)); ip=$1 ;;
        esac
      fi
      is_ip "$ip" || fail "$ip is not an IP address" "$ip bukan alamat IP"
      docker swarm init --advertise-addr "$ip" >"$TMP/swarm.log" 2>&1 || { cat "$TMP/swarm.log" >&2; fail 'the swarm could not be created' 'swarm gagal dibuat'; } ;;
  esac
  NODE=$(docker node inspect self --format '{{.Description.Hostname}}')
  NODE_IP=$(docker info --format '{{.Swarm.NodeAddr}}')
  ok "Ready on $NODE ($NODE_IP)" "Siap di $NODE ($NODE_IP)"
  PIN="node.hostname == $NODE"
  show_members
}

# --- Yang sudah terpasang ------------------------------------------------------

zwarm() { docker run --rm -i --label zwarm.internal=true -v "$VOLUME:/data" "$IMAGE" setup "$@"; }

# Penjelasan untuk kode galat dari `zwarm setup`.
explain() {
  case $(head -n 1 "$TMP/error" 2>/dev/null) in
    cloudflare_token) t 'Cloudflare refused this token' 'Cloudflare menolak token ini' ;;
    cloudflare_no_zone) t 'this token cannot see any domain; it needs Zone Read and DNS Edit' 'token ini tidak bisa melihat domain apa pun; izinnya harus Zone Read dan DNS Edit' ;;
    cloudflare_refused) t 'Cloudflare does not let this token manage DNS; it needs Zone Read and DNS Edit' 'Cloudflare tidak mengizinkan token ini mengatur DNS; izinnya harus Zone Read dan DNS Edit' ;;
    cloudflare*) t 'Cloudflare cannot be reached' 'Cloudflare tidak bisa dihubungi' ;;
    domain_not_in_token) t 'the Cloudflare token cannot manage this domain' 'token Cloudflare tidak bisa mengatur domain ini' ;;
    bad_domain) t 'this is not a valid domain' 'domain ini tidak sah' ;;
    bad_email) t 'this is not a valid email address' 'alamat email ini tidak sah' ;;
    bad_username) t 'the username may only have letters, digits and . _ - @' 'username hanya boleh huruf, angka, dan . _ - @' ;;
    password_short) t 'the password needs at least 12 characters' 'password minimal 12 karakter' ;;
    bad_certificate) t 'the certificate or key is not a PEM file' 'sertifikat atau kuncinya bukan berkas PEM' ;;
    bad_swarm_name) t 'the swarm name may have 1 to 40 characters' 'nama swarm harus 1 sampai 40 karakter' ;;
    letsencrypt_terms) t "the Let's Encrypt terms must be accepted" "ketentuan Let's Encrypt harus disetujui" ;;
    dnz_login) t 'DNZ rejected this username or password' 'DNZ menolak username atau password ini' ;;
    dnz_locked) t 'too many failed sign-ins to DNZ; wait a few minutes' 'terlalu sering gagal masuk ke DNZ; tunggu beberapa menit' ;;
    dnz_two_factor) t 'this account asks for a second code; use a DNZ superadmin without one' 'akun ini meminta kode kedua; pakai superadmin DNZ yang tanpa kode' ;;
    dnz_password_change) t 'DNZ wants a new password for this account; sign in to DNZ once first' 'DNZ meminta password baru untuk akun ini; masuk ke DNZ dulu sekali' ;;
    dnz_not_admin) t 'this account is not a superadmin in DNZ' 'akun ini bukan superadmin di DNZ' ;;
    dnz_no_proxy) t 'this DNZ has no active DNZ Proxy yet' 'DNZ ini belum punya DNZ Proxy yang aktif' ;;
    dnz_not_ready) t 'DNZ does not answer' 'DNZ tidak menjawab' ;;
    route_exists) t 'DNZ already serves this domain; choose another, or remove it in DNZ' 'domain ini sudah diatur di DNZ; pilih yang lain, atau hapus dulu di DNZ' ;;
    *) cat "$TMP/error" ;;
  esac
}

read_state() {
  zwarm state </dev/null >"$TMP/state" 2>"$TMP/error" || fail "$(explain)" "$(explain)"
  ACCOUNT=$(sed -n 's/^account=//p' "$TMP/state")
  DOMAIN=$(sed -n 's/^domain=//p' "$TMP/state")
  UPLOAD=$(sed -n 's/^upload=//p' "$TMP/state")
  AGENT_TOKEN=$(sed -n 's/^token=//p' "$TMP/state")
  DNS=$(sed -n 's/^dns=//p' "$TMP/state")
  EXISTING=$(sed -n 's/^existing=//p' "$TMP/state")
  PROBLEM=$(sed -n 's/^problem=//p' "$TMP/state")
  if [ "$PROBLEM" = route_exists ]; then echo "$PROBLEM" >"$TMP/error"; PROBLEM=$(explain); fi
  rm -f "$TMP/state"
}

pull() {
  say 'Downloading Zwarm…' 'Mengunduh Zwarm…'
  docker pull -q "$IMAGE" >/dev/null 2>"$TMP/error" || docker image inspect "$IMAGE" >/dev/null 2>&1 || { cat "$TMP/error" >&2; fail "could not download $IMAGE" "$IMAGE tidak bisa diunduh"; }
}

# --- 3. Alamat: DNZ Proxy atau port ----------------------------------------------

port_step() {
  while busy "$PORT"; do
    [ -z "${ZWARM_PORT:-}" ] || fail "port $PORT is already in use" "port $PORT sudah dipakai"
    warn "port $PORT is already used by another program" "port $PORT sudah dipakai program lain"
    ask ZWARM_PORT 'Another port for Zwarm' 'Port lain untuk Zwarm' 8090
    case $A in ''|*[!0-9]*) continue ;; esac
    if [ "$A" -ge 1 ] && [ "$A" -le 65535 ]; then PORT=$A; fi
  done
}

# Service DNZ di swarm ini, kecuali yang dipasang Zwarm. "dnz" yang punya API, "dnz-proxy" hanya penerima pengunjung.
dnz_services() {
  docker service ls --format '{{.Name}} {{.Image}}' | awk -v want="terrificci/$1" '
    { i = $2; sub(/@.*/, "", i); sub(/:[^:\/]*$/, "", i); n = length(i) - length(want); if (i == want || (n > 0 && substr(i, n) == "/" want)) print $1 }' |
    while read -r s; do
      case $(docker service inspect -f '{{index .Spec.Labels "zwarm.dnz"}}|{{.Spec.TaskTemplate.ContainerSpec.Command}}' "$s") in
        '|'*/dnz-proxy*) [ "$1" != dnz-proxy ] || echo "$s" ;;
        '|'*) echo "$s" ;;
      esac
    done
}

# Container service ini di server ini.
copy_of() { docker ps -q --filter "label=com.docker.swarm.service.name=$1" | head -n 1; }

opens_web() { docker service inspect -f '{{if .Spec.EndpointSpec}}{{range .Spec.EndpointSpec.Ports}}{{println .PublishedPort}}{{end}}{{end}}' "$1" | grep -qxE '80|443'; }

# Yang menerima pengunjung untuk DNZ ini: DNZ itu sendiri, atau service dnz-proxy. Sama dengan `proxy_service` di Zwarm.
dnz_edge() {
  EDGE=$1
  opens_web "$1" || for e in $(dnz_services dnz-proxy); do if opens_web "$e"; then EDGE=$e; break; fi; done
}

# Mengisi DNZ_ALL dengan service DNZ yang bisa dipakai dari server ini, atau DNZ_NOTE kalau ada tapi tidak bisa.
find_dnz() {
  DNZ_ALL='' DNZ_NOTE=''
  for s in $(dnz_services dnz); do
    dnz_edge "$s"
    if [ -n "$(copy_of "$s")" ] && [ -n "$(copy_of "$EDGE")" ]; then DNZ_ALL="${DNZ_ALL:+$DNZ_ALL }$s"; continue; fi
    at=$(docker service ps -f desired-state=running --format '{{.Node}}' "$s" | sort -u | paste -sd, - | sed 's/,/, /g')
    DNZ_NOTE=$(t "DNZ ($s) does not run on this server${at:+, but on $at}. Finish with the port, add that server in Zwarm, then choose Access → Proxy settings → Use an existing one." "DNZ ($s) tidak berjalan di server ini${at:+, tapi di $at}. Selesaikan dulu lewat port, tambahkan server itu di Zwarm, lalu pilih Akses → Atur proxy → Pakai yang sudah ada.")
  done
  if [ -n "$DNZ_ALL" ] || [ -n "$DNZ_NOTE" ]; then return 0; fi
  # Container biasa atau Compose: Zwarm hanya mengatur DNZ yang menjadi service swarm.
  if docker ps --format '{{.Image}}|{{.Label "com.docker.swarm.service.name"}}' | grep -qE '(^|/)terrificci/dnz(-proxy)?(:[^|]*)?(@[^|]*)?\|$'; then
    DNZ_NOTE=$(t "DNZ runs here, but not as a swarm service, so Zwarm cannot manage it. Finish with the port, then point a domain to http://$NODE_IP:$PORT in DNZ." "DNZ berjalan di sini, tapi bukan sebagai service swarm, jadi Zwarm tidak bisa mengaturnya. Selesaikan dulu lewat port, lalu di DNZ arahkan domain ke http://$NODE_IP:$PORT.")
  fi
}

# Jaringan tempat Zwarm bertemu DNZ; pilihannya sama dengan `sync::network` di Zwarm. Kosong kalau belum ada.
dnz_network() {
  dnz_edge "$1"
  NETWORK='' JOIN=''
  for n in $(docker service inspect -f '{{range .Spec.TaskTemplate.Networks}}{{println .Target}}{{end}}' "$EDGE"); do
    case $(docker network inspect -f '{{.Driver}} {{.Name}}' "$n" 2>/dev/null) in
      'overlay dnz-apps'*) NETWORK=$(docker network inspect -f '{{.Name}}' "$n"); return 0 ;;
      'overlay '*) [ -n "$NETWORK" ] || NETWORK=$(docker network inspect -f '{{.Name}}' "$n") ;;
      *) fail "$EDGE uses the server's own network, so it cannot reach services by name. Choose the port, then point a domain to http://$NODE_IP:$PORT in DNZ" "$EDGE memakai jaringan server langsung, jadi tidak bisa menghubungi service lewat namanya. Pilih port, lalu di DNZ arahkan domain ke http://$NODE_IP:$PORT" ;;
    esac
  done
  if [ -n "$NETWORK" ]; then return 0; fi
  NETWORK=dnz-apps JOIN=1
  join="docker service update --network-add $NETWORK $EDGE"
  docker network inspect "$NETWORK" >/dev/null 2>&1 || join="docker network create -d overlay --attachable $NETWORK && $join"
  [ -n "$TTY" ] || fail "$EDGE is in no network yet. Adding one restarts it; do that first: $join" "$EDGE belum masuk jaringan mana pun. Menambahkannya memulai ulang $EDGE; lakukan dulu: $join"
  warn "$EDGE is in no network yet. Zwarm adds one, which restarts it: its sites are away for a few seconds." "$EDGE belum masuk jaringan mana pun. Zwarm menambahkannya, dan $EDGE dimulai ulang: situsnya mati beberapa detik."
  ask ZWARM_PROXY 'Continue? (y/n)' 'Lanjut? (y/t)' y
  case $A in y|Y|yes|ya) ;; *) fail 'nothing was changed; run this again and choose the port' 'tidak ada yang diubah; jalankan lagi dan pilih port' ;; esac
}

# Bertanya ke API DNZ dari jaringan container-nya sendiri, jadi portnya tidak perlu terbuka.
ask_dnz() { printf 'username=%s\npassword=%s\ndomain=%s\n' "$DNZ_USER" "$DNZ_PASS" "${1:-}" | docker run --rm -i --network "container:$(copy_of "$EXISTING")" --label zwarm.internal=true "$IMAGE" setup dnz >/dev/null 2>"$TMP/error"; }

existing_step() {
  EXISTING=${ZWARM_DNZ_SERVICE:-}
  # shellcheck disable=SC2086
  set -- $DNZ_ALL
  if [ -z "$EXISTING" ]; then
    EXISTING=$1
    if [ $# -gt 1 ]; then
      say 'Which DNZ?' 'DNZ yang mana?'
      choose ZWARM_DNZ_SERVICE 1 "$@"
      shift $((A - 1)); EXISTING=$1
    fi
  fi
  case " $DNZ_ALL " in *" $EXISTING "*) ;; *) fail "$EXISTING is not a DNZ service on this server" "$EXISTING bukan service DNZ di server ini" ;; esac
  dnz_network "$EXISTING"
  DNZ_USER=${ZWARM_DNZ_USERNAME:-} given=$DNZ_PASS
  say "Sign in to DNZ ($EXISTING) with a superadmin account. Zwarm keeps it encrypted." "Masuk ke DNZ ($EXISTING) dengan akun superadmin. Zwarm menyimpannya terenkripsi."
  while :; do
    [ -n "$DNZ_USER" ] || { ask ZWARM_DNZ_USERNAME 'DNZ username' 'Username DNZ' admin; DNZ_USER=$A; }
    [ -n "$DNZ_PASS" ] || { ask_hidden ZWARM_DNZ_PASSWORD 'DNZ password' 'Password DNZ'; DNZ_PASS=$A; }
    if ask_dnz; then break; fi
    [ -z "$given" ] || fail "$(explain)" "$(explain)"
    warn "$(explain)" "$(explain)"; DNZ_USER=${ZWARM_DNZ_USERNAME:-} DNZ_PASS=''
  done
  ok "Signed in to $EXISTING" "Masuk ke $EXISTING"
}

# Domain yang sudah diatur di DNZ tidak ditimpa.
route_free() {
  if [ "$PROXY" != existing ] || ask_dnz "$DOMAIN"; then return 0; fi
  [ -z "${ZWARM_DOMAIN:-}" ] || fail "$(explain)" "$(explain)"
  warn "$(explain)" "$(explain)"; return 1
}

proxy_step() {
  title 'How will you open Zwarm?' 'Lewat apa Zwarm dibuka?'
  choice=${ZWARM_PROXY:-}
  find_dnz
  if [ -z "$choice" ]; then
    if [ -n "$DNZ_ALL" ]; then
      first=existing
      choose ZWARM_PROXY 1 "$(t 'Your own domain with HTTPS, through the DNZ that already runs here' 'Domain sendiri dengan HTTPS, lewat DNZ yang sudah berjalan di sini')" "$(t "Port $PORT only, no domain" "Port $PORT saja, tanpa domain")"
    else
      first=dnz
      choose ZWARM_PROXY 1 "$(t 'Your own domain with HTTPS, through DNZ Proxy' 'Domain sendiri dengan HTTPS, lewat DNZ Proxy')" "$(t "Port $PORT only, no domain" "Port $PORT saja, tanpa domain")"
    fi
    if [ "$A" = 1 ]; then choice=$first; else choice=none; fi
  fi
  PROXY=own
  case $choice in
    dnz) ports_free || return 0 ;;
    existing)
      [ -n "$DNZ_ALL" ] || fail "${DNZ_NOTE:-$(t 'no DNZ service was found in this swarm' 'tidak ada service DNZ di swarm ini')}" "${DNZ_NOTE:-$(t 'no DNZ service was found in this swarm' 'tidak ada service DNZ di swarm ini')}"
      existing_step ;;
    none|own) return 0 ;;
    *) fail 'ZWARM_PROXY is dnz, existing or none' 'ZWARM_PROXY diisi dnz, existing, atau none' ;;
  esac
  PROXY=$choice
  address_step
}

# DNZ Proxy yang baru butuh kedua port ini. Gagal berarti lanjut lewat port saja.
ports_free() {
  used=''
  if busy 80; then used=80; fi
  if busy 443; then used="${used:+$used, }443"; fi
  if [ -n "$used" ]; then
    if [ -n "${ZWARM_PROXY:-}" ]; then
      [ -z "$DNZ_ALL" ] || fail "DNZ already runs here ($DNZ_ALL); set ZWARM_PROXY=existing to use it" "DNZ sudah berjalan di sini ($DNZ_ALL); isi ZWARM_PROXY=existing untuk memakainya"
      fail "DNZ Proxy needs ports 80 and 443; in use: $used" "DNZ Proxy butuh port 80 dan 443; yang sudah dipakai: $used"
    fi
    [ -z "$DNZ_NOTE" ] || warn "$DNZ_NOTE" "$DNZ_NOTE"
    warn "DNZ Proxy needs ports 80 and 443, but in use already: $used" "DNZ Proxy butuh port 80 dan 443, tapi sudah dipakai: $used"
    ask ZWARM_PROXY "Continue with port $PORT only? (y/n)" "Lanjut lewat port $PORT saja? (y/t)" y
    case $A in y|Y|yes|ya) say 'You can add a domain later: turn on DNZ Proxy in Access, then go to Settings → About Zwarm.' 'Domain bisa ditambah nanti: nyalakan DNZ Proxy di Akses, lalu buka Pengaturan → Tentang Zwarm.'; return 1 ;; esac
    fail 'free ports 80 and 443, then run this again' 'kosongkan port 80 dan 443, lalu jalankan lagi'
  fi
}

address_step() {
  # Lebih dulu dari domain, untuk mengecek apakah domainnya sudah dipakai server lain.
  ip=${ZWARM_PUBLIC_IP:-}
  if [ -z "$ip" ]; then
    guess=$(public_ip); [ -n "$guess" ] || guess=$NODE_IP
    if [ -z "$TTY" ]; then ip=$guess; else
      while :; do
        ask ZWARM_PUBLIC_IP 'IP address visitors reach this server at' 'Alamat IP yang dituju pengunjung' "$guess"
        ip=$A; is_ip "$ip" && break
        warn 'this is not an IP address' 'ini bukan alamat IP'
      done
    fi
  fi
  is_ip "$ip" || fail "$ip is not an IP address" "$ip bukan alamat IP"
  PUBLIC_IP=$ip

  title 'HTTPS certificate' 'Sertifikat HTTPS'
  choice=${ZWARM_CERT:-}
  if [ -z "$choice" ]; then
    set -- "$(t "Free and automatic, from Let's Encrypt (domain on Cloudflare)" "Gratis dan otomatis, dari Let's Encrypt (domain di Cloudflare)")" "$(t 'I have my own certificate files' 'Saya punya berkas sertifikat sendiri')"
    [ "$PROXY" != existing ] || set -- "$@" "$(t "Free and automatic, but I point the domain here myself" 'Gratis dan otomatis, tapi domainnya saya arahkan sendiri')"
    choose ZWARM_CERT 1 "$@"
    case $A in 1) choice=letsencrypt ;; 2) choice=upload ;; *) choice=http ;; esac
  fi
  CERT=$choice
  case $PROXY:$choice in
    *:letsencrypt) cloudflare_step ;;
    *:upload) upload_step ;;
    existing:http) pointed_step ;;
    *) fail 'ZWARM_CERT is letsencrypt or upload' 'ZWARM_CERT diisi letsencrypt atau upload' ;;
  esac
}

# Port SSH di server ini, dibaca dengan cara yang sama dengan pemeriksaan di Zwarm.
ssh_ports() {
  have sshd || return 0
  pgrep -x sshd >/dev/null 2>&1 || systemctl is-active --quiet ssh.socket 2>/dev/null || systemctl is-active --quiet sshd.socket 2>/dev/null || return 0
  # Dengan ssh.socket, folder ini baru ada setelah ada yang masuk.
  [ -d /run/sshd ] || mkdir -m 755 /run/sshd 2>/dev/null || true
  sshd -T 2>/dev/null | awk '$1 == "port" { p = p (p == "" ? "" : ", ") $2 } END { print p }'
}

# Zwarm sendiri yang menutupnya lewat agen, karena port dari Docker lolos dari firewall biasa.
firewall_step() {
  FIREWALL=keep
  case ${ZWARM_FIREWALL:-} in
    close|'') ;;
    keep) return 0 ;;
    *) fail 'ZWARM_FIREWALL is close or keep' 'ZWARM_FIREWALL diisi close atau keep' ;;
  esac
  if [ -z "${ZWARM_FIREWALL:-}" ] && [ -z "$TTY" ]; then return 0; fi
  ssh=$(ssh_ports)
  if [ -z "$ssh" ]; then
    # Tanpa tahu port SSH, menutup yang lain bisa mengunci pemilik server.
    [ -z "${ZWARM_FIREWALL:-}" ] || fail 'ZWARM_FIREWALL=close needs to know the SSH port, but no SSH server was found here' 'ZWARM_FIREWALL=close perlu tahu port SSH, tapi SSH tidak ditemukan di server ini'
    return 0
  fi
  if [ -z "${ZWARM_FIREWALL:-}" ]; then
    title 'Close other ports?' 'Tutup port lain?'
    if [ "$PROXY" != own ]; then
      say "Only HTTP (80), HTTPS (443) and SSH ($ssh) stay open." "Hanya HTTP (80), HTTPS (443), dan SSH ($ssh) yang tetap terbuka."
    else
      say "Only HTTP (80), HTTPS (443), SSH ($ssh) and Zwarm ($PORT) stay open." "Hanya HTTP (80), HTTPS (443), SSH ($ssh), dan Zwarm ($PORT) yang tetap terbuka."
    fi
    say 'Containers that already run keep their ports, except risky ones such as databases.' 'Container yang sudah berjalan tetap memakai portnya, kecuali yang berisiko seperti database.'
    choose ZWARM_FIREWALL 1 "$(t 'Close them' 'Tutup')" "$(t 'Leave them open' 'Biarkan terbuka')"
    [ "$A" = 1 ] || return 0
  fi
  FIREWALL=close
}

# yes_no VARIABEL isi "English" "Indonesia"; hasilnya yes atau no di $A. Tanpa terminal, yang kosong berarti no.
yes_no() {
  case $2 in
    yes|no) A=$2; return ;;
    '') ;;
    *) fail "$1 is yes or no" "$1 diisi yes atau no" ;;
  esac
  if [ -z "$TTY" ]; then A=no; return; fi
  ask "$1" "$3 (y/n)" "$4 (y/t)" y
  case $A in y|Y|yes|ya) A=yes ;; *) A=no ;; esac
}

# Sama dengan menu Keamanan -> Perlindungan otomatis.
protect_step() {
  BLOCK=no UPDATES=no
  if [ -z "${ZWARM_BLOCK_GUESSES:-}" ] || [ -z "${ZWARM_AUTO_UPDATE:-}" ]; then
    [ -z "$TTY" ] || title 'Automatic protection' 'Perlindungan otomatis'
  fi
  if [ -n "${ZWARM_BLOCK_GUESSES:-}" ] || [ -n "$(ssh_ports)" ]; then
    yes_no ZWARM_BLOCK_GUESSES "${ZWARM_BLOCK_GUESSES:-}" 'Block an address for 24 hours after 5 wrong SSH passwords?' 'Blokir alamat selama 24 jam setelah 5 kali salah password SSH?'
    BLOCK=$A
  fi
  if [ -n "${ZWARM_AUTO_UPDATE:-}" ] || have apt-get || have dnf || have yum; then
    yes_no ZWARM_AUTO_UPDATE "${ZWARM_AUTO_UPDATE:-}" 'Install security updates around 03:00, and restart the server if they need it?' 'Pasang pembaruan keamanan sekitar pukul 03.00, dan restart server kalau dibutuhkan?'
    UPDATES=$A
  fi
}

# Selisih jam server dengan UTC, dalam menit. Zwarm memakai jam Anda setelah Anda masuk.
offset() { date +%z | awk '{ m = substr($0, 2, 2) * 60 + substr($0, 4, 2); print (substr($0, 1, 1) == "-" ? -m : m) }'; }

# pick_domain "dasar atau domain per baris"; baris berawalan "*." atau "+" masih butuh subdomain
pick_domain() {
  if [ -n "${ZWARM_DOMAIN:-}" ]; then DOMAIN=$ZWARM_DOMAIN; return; fi
  # shellcheck disable=SC2086
  { set -f; set -- $1; set +f; }
  case $# in
    0) ask ZWARM_DOMAIN 'Full domain for Zwarm, such as zwarm.example.com' 'Domain lengkap untuk Zwarm, misalnya zwarm.contoh.com'; DOMAIN=$A; return ;;
    1) one=$1 ;;
    *)
      say 'Which domain?' 'Domain yang mana?'
      choose ZWARM_DOMAIN 1 "$@"
      shift $((A - 1)); one=$1 ;;
  esac
  case $one in
    '*.'*) one=${one#??} ;;
    *) if [ "$UPLOAD" = 1 ]; then DOMAIN=$one; return; fi ;;
  esac
  while :; do
    ask ZWARM_DOMAIN "Subdomain of $one" "Subdomain di $one" zwarm
    case $A in *[!a-zA-Z0-9-]*|-*|*-|'') warn 'letters, digits and - only' 'hanya huruf, angka, dan -' ;; *) break ;; esac
  done
  DOMAIN=$A.$one
  [ "$UPLOAD" != 1 ] || ok "$DOMAIN" "$DOMAIN"
}

# Apakah domain ini boleh dipakai. Kalau tidak, pertanyaannya diulang; dari ZWARM_DOMAIN, pemasang berhenti.
domain_free() {
  if ! printf 'token=%s\ndomain=%s\nip=%s\n' "$TOKEN" "$DOMAIN" "$PUBLIC_IP" | zwarm domain >"$TMP/domain" 2>"$TMP/error"; then
    case $(head -n 1 "$TMP/error") in bad_domain|domain_not_in_token) ;; *) fail "$(explain)" "$(explain)" ;; esac
    [ -z "${ZWARM_DOMAIN:-}" ] || fail "$(explain)" "$(explain)"
    warn "$(explain)" "$(explain)"; return 1
  fi
  read -r use by <"$TMP/domain" || true
  case $use in
    free) ok "$DOMAIN is available" "$DOMAIN bisa dipakai"; return 0 ;;
    zwarm)
      [ -z "${ZWARM_DOMAIN:-}" ] || fail "$DOMAIN is used by Zwarm on another server ($by). Remove its record in Cloudflare first, or choose another" "$DOMAIN dipakai Zwarm di server lain ($by). Hapus dulu catatannya di Cloudflare, atau pilih yang lain"
      warn "$DOMAIN is used by Zwarm on another server ($by)." "$DOMAIN dipakai Zwarm di server lain ($by)."
      ask ZWARM_DOMAIN 'Move it to this server? The other one loses this domain (y/n)' 'Pindahkan ke server ini? Server itu kehilangan domain ini (y/t)' "$(t n t)"
      case $A in y|Y|yes|ya) return 0 ;; esac
      return 1 ;;
  esac
  [ -z "${ZWARM_DOMAIN:-}" ] || fail "$DOMAIN is already in use ($by). Choose another" "$DOMAIN sudah dipakai ($by). Pilih yang lain"
  warn "$DOMAIN is already in use ($by). Choose another." "$DOMAIN sudah dipakai ($by). Pilih yang lain."
  return 1
}

cloudflare_step() {
  UPLOAD=''
  if [ -z "$TOKEN" ]; then
    say 'Create the token here. The permissions are already filled in (Zone Read and DNS Edit):' 'Buat tokennya di sini. Izinnya sudah terisi (Zone Read dan DNS Edit):'
    printf '  %s%s%s\n' "$C" "$TOKENS" "$N"
  fi
  given=$TOKEN
  while :; do
    if [ -z "$given" ]; then ask_hidden ZWARM_CLOUDFLARE_TOKEN 'Paste the token (it stays hidden)' 'Tempel tokennya (tidak terlihat)'; TOKEN=$A; fi
    if printf 'token=%s\n' "$TOKEN" | zwarm zones >"$TMP/zones" 2>"$TMP/error"; then break; fi
    [ -z "$given" ] || fail "$(explain)" "$(explain)"
    warn "$(explain)" "$(explain)"
  done
  until pick_domain "$(cat "$TMP/zones")" && domain_free && route_free; do :; done
  terms_step
}

# Tanpa token: DNZ membuktikan domainnya lewat port 80, jadi alamatnya harus sudah mengarah ke sini.
pointed_step() {
  UPLOAD='' TOKEN=''
  until pick_domain '' && route_free; do :; done
  say "Point $DOMAIN to $PUBLIC_IP at your DNS provider. The certificate follows by itself." "Arahkan $DOMAIN ke $PUBLIC_IP di penyedia DNS Anda. Sertifikatnya menyusul sendiri."
  terms_step
}

terms_step() {
  EMAIL=${ZWARM_EMAIL:-}
  if [ -z "$EMAIL" ] && [ -n "$TTY" ] && [ -z "${ZWARM_AGREE:-}" ]; then
    ask ZWARM_EMAIL 'Email for certificate notices (may be empty)' 'Email untuk kabar sertifikat (boleh kosong)'; EMAIL=$A
  fi
  AGREE=${ZWARM_AGREE:-}
  if [ -z "$AGREE" ]; then
    say "Let's Encrypt terms: $TERMS" "Ketentuan Let's Encrypt: $TERMS"
    ask ZWARM_AGREE 'Do you agree? (y/n)' 'Anda setuju? (y/t)'
    case $A in y|Y|yes|ya) AGREE=yes ;; esac
  fi
  [ "$AGREE" = yes ] || fail "without agreeing, Let's Encrypt gives no certificate; use your own certificate or port $PORT" "tanpa persetujuan, Let's Encrypt tidak memberi sertifikat; pakai sertifikat sendiri atau port $PORT"
}

# ask_file VARIABEL isi "English" "Indonesia"; hasilnya di $A
ask_file() {
  A=$2
  while :; do
    [ -n "$A" ] || ask "$1" "$3" "$4"
    if [ -r "$A" ] && [ -f "$A" ]; then return; fi
    [ -z "$2" ] || fail "cannot read $A" "$A tidak bisa dibaca"
    warn "cannot read $A" "$A tidak bisa dibaca"; A=''
  done
}

upload_step() {
  UPLOAD=1
  have openssl || fail 'openssl is needed to check the certificate; install it first' 'openssl dibutuhkan untuk memeriksa sertifikat; pasang dulu'
  ask_file ZWARM_CERT_FILE "${ZWARM_CERT_FILE:-}" 'Certificate file, with the chain (PEM)' 'Berkas sertifikat, lengkap dengan rantainya (PEM)'; CERT_FILE=$A
  openssl x509 -in "$CERT_FILE" -noout 2>/dev/null || fail "$CERT_FILE is not a PEM certificate" "$CERT_FILE bukan sertifikat PEM"
  openssl x509 -in "$CERT_FILE" -noout -checkend 0 >/dev/null 2>&1 || fail 'this certificate has expired' 'sertifikat ini sudah kedaluwarsa'
  ask_file ZWARM_KEY_FILE "${ZWARM_KEY_FILE:-}" 'Private key file (PEM)' 'Berkas kunci privat (PEM)'; KEY_FILE=$A
  key=$(openssl pkey -in "$KEY_FILE" -passin pass: -pubout 2>/dev/null) || fail 'this is not a private key, or it has a password' 'ini bukan kunci privat, atau kuncinya berpassword'
  [ "$key" = "$(openssl x509 -in "$CERT_FILE" -noout -pubkey)" ] || fail 'this key does not belong to the certificate' 'kunci ini bukan pasangan sertifikatnya'
  names=$(openssl x509 -in "$CERT_FILE" -noout -text | grep -o 'DNS:[^, ]*' | cut -d: -f2 | sort -u)
  pick_domain "$names"
  # Sebagian versi openssl tidak memberi kode gagal, jadi dibaca dari jawabannya.
  case $(openssl x509 -in "$CERT_FILE" -noout -checkhost "$DOMAIN" 2>&1) in
    *'does match'*) ;;
    *) fail "the certificate does not cover $DOMAIN" "sertifikat ini tidak berlaku untuk $DOMAIN" ;;
  esac
  route_free || fail 'run this again and choose another domain' 'jalankan lagi dan pilih domain lain'
}

# --- 4. Akun pertama -----------------------------------------------------------

account_step() {
  title 'Your account' 'Akun Anda'
  USERNAME=${ZWARM_USERNAME:-}
  while :; do
    [ -n "$USERNAME" ] || { ask ZWARM_USERNAME 'Username' 'Username' admin; USERNAME=$A; }
    case $USERNAME in *[!a-zA-Z0-9._@-]*) ;; *) break ;; esac
    [ -z "${ZWARM_USERNAME:-}" ] || fail 'the username may only have letters, digits and . _ - @' 'username hanya boleh huruf, angka, dan . _ - @'
    warn 'letters, digits and . _ - @ only' 'hanya huruf, angka, dan . _ - @'; USERNAME=''
  done
  if [ -n "$PASSWORD" ]; then return; fi
  while :; do
    ask_hidden ZWARM_PASSWORD 'Password (at least 12 characters)' 'Password (minimal 12 karakter)'; PASSWORD=$A
    if [ "$(printf '%s' "$PASSWORD" | wc -m)" -lt 12 ]; then warn 'too short' 'terlalu pendek'; continue; fi
    ask_hidden ZWARM_PASSWORD 'Repeat the password' 'Ulangi password'
    if [ "$A" = "$PASSWORD" ]; then break; fi
    warn 'the two are different, try again' 'keduanya berbeda, coba lagi'
  done
}

save_answers() {
  {
    printf 'username=%s\npassword=%s\nswarm=%s\nproxy=%s\nfirewall=%s\nblock=%s\nupdates=%s\noffset=%s\n' "$USERNAME" "$PASSWORD" "${ZWARM_SWARM_NAME:-$(printf '%s' "$NODE" | cut -c1-40)}" "$PROXY" "$FIREWALL" "$BLOCK" "$UPDATES" "$(offset)"
    if [ "$PROXY" = existing ]; then printf 'dnz_service=%s\ndnz_username=%s\ndnz_password=%s\n' "$EXISTING" "$DNZ_USER" "$DNZ_PASS"; fi
    if [ "$PROXY" != own ]; then
      printf 'server=%s\nip=%s\ndomain=%s\n' "$NODE" "$PUBLIC_IP" "$DOMAIN"
      if [ "$UPLOAD" = 1 ]; then
        printf 'cert=%s\nkey=%s\n' "$(base64 <"$CERT_FILE" | tr -d '\n')" "$(base64 <"$KEY_FILE" | tr -d '\n')"
      else
        printf 'token=%s\nemail=%s\nagree=%s\n' "$TOKEN" "$EMAIL" "$AGREE"
      fi
    fi
  } | zwarm apply >"$TMP/state" 2>"$TMP/error" || fail "$(explain)" "$(explain)"
  AGENT_TOKEN=$(sed -n 's/^token=//p' "$TMP/state")
  rm -f "$TMP/state"
  PASSWORD='' TOKEN='' DNZ_PASS=''
}

# --- 5. Zwarm dan agennya --------------------------------------------------------

# Isinya sama dengan zwarm.yml, ditambah kunci ke server ini dan jaringan DNZ Proxy.
stack_file() {
  cat <<YML
services:
  server:
    image: $IMAGE
    environment:
      ZWARM_IMAGE: $IMAGE
    volumes:
      - data:/data
      - /var/run/docker.sock:/var/run/docker.sock
    ports:
      - $PORT:8080
    healthcheck:
      test: ["CMD", "zwarm", "healthcheck"]
      interval: 15s
      timeout: 4s
      start_period: 10s
    stop_grace_period: 20s
YML
  if [ -n "$DOMAIN" ]; then printf '    networks: [default, proxy]\n'; fi
  cat <<YML
    deploy:
      # The data is in SQLite on this server: never run two copies, never move it.
      replicas: 1
      update_config:
        order: stop-first
        failure_action: rollback
      placement:
        constraints: ["$PIN"]
      labels:
        zwarm.internal: "true"

volumes:
  data:
YML
  if [ -n "$DOMAIN" ]; then printf '\nnetworks:\n  proxy:\n    name: %s\n    external: true\n' "$NETWORK"; fi
}

answers() { curl -fsS -m 4 -o /dev/null "http://127.0.0.1:$PORT/api/session" 2>/dev/null; }

start_zwarm() {
  title 'Installing Zwarm' 'Memasang Zwarm'
  if [ -n "$DOMAIN" ] && ! docker network inspect "$NETWORK" >/dev/null 2>&1; then
    docker network create -d overlay --attachable --opt encrypted=true --label zwarm.managed=true "$NETWORK" >/dev/null
  fi
  if [ -n "$JOIN" ]; then
    say "Adding $EDGE to the network $NETWORK…" "Memasukkan $EDGE ke jaringan $NETWORK…"
    docker service update -q --network-add "$NETWORK" "$EDGE" >"$TMP/stack.log" 2>&1 || { cat "$TMP/stack.log" >&2; fail "$EDGE could not be added to the network" "$EDGE gagal dimasukkan ke jaringan"; }
  fi
  stack_file >"$TMP/zwarm.yml"
  docker stack deploy -c "$TMP/zwarm.yml" "$STACK" >"$TMP/stack.log" 2>&1 || { cat "$TMP/stack.log" >&2; fail 'Zwarm could not be started' 'Zwarm gagal dijalankan'; }
  i=0
  until answers; do
    i=$((i + 1))
    [ $i -lt 60 ] || { docker service ps --no-trunc "$SERVICE" >&2 || true; docker service logs --tail 20 "$SERVICE" >&2 || true; fail 'Zwarm does not answer; the lines above say why' 'Zwarm tidak menjawab; penyebabnya ada di atas'; }
    sleep 2
  done
  ok 'Zwarm is running' 'Zwarm berjalan'
}

start_agent() {
  if [ "$(docker inspect -f '{{.State.Running}}' "$AGENT" 2>/dev/null)" = true ] && [ -z "${1:-}" ]; then
    ok 'The agent is running' 'Agen berjalan'; return
  fi
  docker rm -f "$AGENT" >/dev/null 2>&1 || true
  # Nilainya diambil dari environment, jadi token tidak terlihat di daftar proses.
  ZWARM_URL="http://$NODE_IP:$PORT" ZWARM_AGENT_TOKEN="$AGENT_TOKEN" docker run -d --name "$AGENT" --restart always --privileged --pid host \
    --label zwarm.internal=true -v /var/run/docker.sock:/var/run/docker.sock -e ZWARM_URL -e ZWARM_AGENT_TOKEN "$IMAGE" agent >/dev/null 2>"$TMP/error" \
    || { cat "$TMP/error" >&2; fail 'the agent could not be started' 'agen gagal dijalankan'; }
  ok 'The agent is running' 'Agen berjalan'
}

# Aturannya ditulis Zwarm ke server ini setelah dicoba; berkas yang lebih lama dari pemasangan ini tidak dihitung.
wait_firewall() {
  [ "$FIREWALL" = close ] || return 0
  say 'Closing other ports (up to 2 minutes)…' 'Menutup port lain (paling lama 2 menit)…'
  i=0
  while [ $i -lt 40 ]; do
    if [ -n "$(find /etc/zwarm/firewall.nft -newer "$TMP/begin" 2>/dev/null)" ]; then ok 'Other ports are closed' 'Port lain sudah ditutup'; return 0; fi
    i=$((i + 1)); sleep 3
  done
  FIREWALL=late
  warn 'Other ports are not closed yet. Zwarm keeps trying; check Security → Firewall.' 'Port lain belum tertutup. Zwarm terus mencoba; cek di menu Keamanan → Firewall.'
}

# --- 6. Link -------------------------------------------------------------------

secure() { curl -fsS -m 6 ${1:+-k} -o /dev/null ${2:+--resolve "$DOMAIN:443:$2"} "https://$DOMAIN/api/session" 2>/dev/null; }

finish() {
  local_link="http://$NODE_IP:$PORT"
  state=ready
  if [ -n "$DOMAIN" ]; then
    say 'Preparing the domain and its certificate (up to 4 minutes)…' 'Menyiapkan domain dan sertifikatnya (paling lama 4 menit)…'
    i=0 state=cert most=48
    # Sertifikatnya baru bisa terbit setelah domainnya mengarah ke sini.
    if [ "${CERT:-}" = http ] && ! getent ahosts "$DOMAIN" 2>/dev/null | grep -qF "$PUBLIC_IP "; then most=6; fi
    while [ $i -lt $most ]; do
      # Sertifikat milik sendiri bisa berasal dari CA kantor yang tidak dikenal server ini.
      if secure "${UPLOAD:+insecure}" 127.0.0.1; then state=dns; break; fi
      i=$((i + 1)); sleep 5
    done
    if [ $state = dns ]; then
      i=0
      while [ $i -lt 6 ]; do
        if secure "${UPLOAD:+insecure}"; then state=ready; break; fi
        [ -z "$UPLOAD" ] || break
        i=$((i + 1)); sleep 5
      done
    fi
  fi

  if [ $state != ready ]; then read_state; fi
  if [ $state = cert ]; then title 'Zwarm is running, its domain is not ready yet' 'Zwarm berjalan, domainnya belum siap'
  elif [ $state = dns ]; then title 'Zwarm is running, one step left' 'Zwarm berjalan, tinggal satu langkah'
  else title 'Zwarm is ready' 'Zwarm siap dipakai'; fi
  echo
  if [ -n "$DOMAIN" ]; then
    printf '  %s%shttps://%s%s\n' "$B" "$C" "$DOMAIN" "$N"
    if [ $state = dns ] && { [ -n "$UPLOAD" ] || [ "$DNS" = outside ]; }; then
      echo
      say "Point $DOMAIN to this server's address at your DNS provider${PUBLIC_IP:+: $PUBLIC_IP}." "Arahkan $DOMAIN ke alamat server ini di penyedia DNS Anda${PUBLIC_IP:+: $PUBLIC_IP}."
    elif [ $state = dns ] && [ "$DNS" = taken ]; then
      echo
      say "$DOMAIN already has another record in Cloudflare. Point it to this server${PUBLIC_IP:+: $PUBLIC_IP}." "$DOMAIN sudah punya catatan lain di Cloudflare. Arahkan ke server ini${PUBLIC_IP:+: $PUBLIC_IP}."
    elif [ $state = dns ]; then
      echo
      say 'The address is still spreading. Try again in a few minutes.' 'Alamatnya masih menyebar. Coba lagi beberapa menit lagi.'
    elif [ $state = cert ]; then
      echo
      if [ "$DNS" = outside ]; then say "Point $DOMAIN to this server's address at your DNS provider${PUBLIC_IP:+: $PUBLIC_IP}." "Arahkan $DOMAIN ke alamat server ini di penyedia DNS Anda${PUBLIC_IP:+: $PUBLIC_IP}."; fi
      if [ -n "$PROBLEM" ]; then printf '  %s %s\n\n' "$(t 'Reason:' 'Penyebab:')" "$PROBLEM"; fi
      say 'Zwarm keeps trying. Run this installer again to check.' 'Zwarm terus mencoba. Jalankan pemasang ini lagi untuk mengeceknya.'
      say 'Until then, use:' 'Sementara itu, pakai:'
    fi
    [ $state = ready ] || printf '\n  %s\n' "$local_link"
  else
    printf '  %s%s%s%s\n' "$B" "$C" "$local_link" "$N"
    if private_ip "$NODE_IP"; then
      ip=$(public_ip)
      if [ -n "$ip" ] && [ "$ip" != "$NODE_IP" ]; then say "From outside: http://$ip:$PORT" "Dari luar: http://$ip:$PORT"; fi
    fi
  fi
  if [ -n "${USERNAME:-}" ]; then printf '\n  %s: %s\n' "$(t 'Username' 'Username')" "$USERNAME"; fi
  echo
  if [ -z "$INSTALLED" ] && [ "$OTHERS" -gt 0 ]; then
    say "Your other servers already show up in Zwarm. To see their CPU, memory and disk too, open Servers → Add server and run its command once on each of them." "Server Anda yang lain sudah terlihat di Zwarm. Supaya CPU, memori, dan disknya juga terlihat, buka Server → Tambah server lalu jalankan perintahnya sekali di tiap server."
    echo
  fi
  # Pemasangan ulang: port ini mungkin sudah dibatasi oleh firewall Zwarm.
  if grep -q "^ *tcp dport $PORT drop" /etc/zwarm/firewall.nft 2>/dev/null; then return 0; fi
  if [ -n "$DOMAIN" ] && [ "$FIREWALL" != keep ]; then
    warn "Port $PORT stays open until you sign in at https://$DOMAIN. A minute later only your own servers can use it." "Port $PORT masih terbuka sampai Anda masuk lewat https://$DOMAIN. Semenit kemudian hanya server Anda sendiri yang bisa memakainya."
  elif [ -n "$DOMAIN" ]; then
    warn "Port $PORT also opens Zwarm, without HTTPS. Once the domain works, limit it in your provider's firewall to your own servers." "Port $PORT juga membuka Zwarm, tanpa HTTPS. Setelah domainnya jalan, batasi di firewall penyedia server hanya untuk server Anda sendiri."
  else
    warn "This address has no HTTPS. Docker opens port $PORT even when ufw blocks it." "Alamat ini tanpa HTTPS. Docker membuka port $PORT walaupun ufw memblokirnya."
  fi
}

main() {
  case ${1:-} in
    -h|--help) t 'Run as root: curl -fsSL https://raw.githubusercontent.com/terrific-ci/zwarm/main/install.sh | sudo sh' 'Jalankan sebagai root: curl -fsSL https://raw.githubusercontent.com/terrific-ci/zwarm/main/install.sh | sudo sh'; echo; exit 0 ;;
  esac
  open_tty
  case ${ZWARM_LANG:-} in
    id|en) L=$ZWARM_LANG ;;
    *) if [ -n "$TTY" ]; then printf '\n%sZwarm%s\n' "$B" "$N"; choose ZWARM_LANG 1 English 'Bahasa Indonesia'; if [ "$A" = 2 ]; then L=id; fi; fi ;;
  esac
  [ "$(uname -s)" = Linux ] || fail 'Zwarm is installed on Linux servers' 'Zwarm dipasang di server Linux'
  case $(uname -m) in x86_64|amd64|aarch64|arm64) ;; *) fail "there is no Zwarm for $(uname -m)" "belum ada Zwarm untuk $(uname -m)" ;; esac
  [ "$(id -u)" = 0 ] || fail 'run this as root, with sudo' 'jalankan sebagai root, dengan sudo'
  have curl || fail 'curl is needed; install it first' 'curl dibutuhkan; pasang dulu'
  case $PORT in ''|*[!0-9]*) fail 'ZWARM_PORT is a number' 'ZWARM_PORT harus angka' ;; esac
  TMP=$(mktemp -d)
  : >"$TMP/begin"

  INSTALLED=''
  if have docker && docker service inspect "$SERVICE" >/dev/null 2>&1; then INSTALLED=1; fi
  DOMAIN='' UPLOAD='' USERNAME='' PUBLIC_IP='' PROXY=own EMAIL='' AGREE='' FIREWALL=keep EXISTING='' JOIN='' CERT=''
  docker_step
  swarm_step

  if [ -n "$INSTALLED" ]; then
    # Image dan port yang sedang dipakai, bukan yang terbaru: versi baru dipasang dari tombol di Zwarm.
    IMAGE=$(docker service inspect -f '{{.Spec.TaskTemplate.ContainerSpec.Image}}' "$SERVICE")
    PORT=$(docker service inspect -f '{{range .Spec.EndpointSpec.Ports}}{{.PublishedPort}}{{end}}' "$SERVICE")
    at=$(docker service ps -f desired-state=running --format '{{.Node}}' "$SERVICE" | head -n 1)
    title 'Zwarm' 'Zwarm'
    if [ -n "$at" ] && [ "$at" != "$NODE" ]; then
      ok "Zwarm already runs on $at. To add servers, open Zwarm and choose Servers." "Zwarm sudah berjalan di $at. Untuk menambah server, buka menu Server di Zwarm."
      exit 0
    fi
    ok 'Already installed; your data and account stay as they are' 'Sudah terpasang; data dan akun Anda tetap'
    read_state
    if [ "$ACCOUNT" = yes ]; then start_agent; else warn 'Open Zwarm now and create the first account' 'Buka Zwarm sekarang dan buat akun pertamanya'; fi
    finish
    return
  fi

  pull
  read_state
  port_step
  if [ "$ACCOUNT" = yes ]; then
    ok 'Data of an earlier Zwarm was found and will be used' 'Data Zwarm sebelumnya ditemukan dan akan dipakai'
    if [ -n "$EXISTING" ] && [ -n "$DOMAIN" ] && docker service inspect "$EXISTING" >/dev/null 2>&1; then dnz_network "$EXISTING"; fi
  else
    proxy_step
    firewall_step
    protect_step
    account_step
    title 'Saving' 'Menyimpan'
    save_answers
    ok 'Your answers are saved' 'Jawaban tersimpan'
  fi
  start_zwarm
  start_agent fresh
  wait_firewall
  finish
}

# Di baris terakhir, supaya unduhan yang terputus tidak menjalankan setengah skrip.
main "$@"
