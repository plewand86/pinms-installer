#!/usr/bin/env bash
set -Eeuo pipefail

# "su" bez "-" (Debian) zostawia PATH zwyklego uzytkownika, bez /usr/sbin - a tam leza nginx,
# runuser i czesc narzedzi systemowych ("nginx: nie znaleziono polecenia" w polowie instalacji)
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin${PATH:+:$PATH}"

# Instalator PINMS - jedno polecenie na swiezym Debianie/Ubuntu (jako root):
#
#   bash <(curl -fsSL https://raw.githubusercontent.com/plewand86/pinms-installer/main/install.sh)
#   curl -fsSL https://raw.githubusercontent.com/plewand86/pinms-installer/main/install.sh | bash
#   wget -qO- https://raw.githubusercontent.com/plewand86/pinms-installer/main/install.sh | bash
#
# Skrypt sam instaluje zaleznosci, pobiera prywatne repozytorium PINMS (deploy key albo token),
# zaklada baze, konfiguruje Nginx, SmokePing, crona i - w trybie "domena" - certyfikat
# Let's Encrypt. W trybie "ip" panel dziala po HTTP pod adresem IP serwera (siec wewnetrzna).
#
# Pytania czytane sa z terminala (/dev/tty), wiec dzialaja tez przy "curl ... | bash".
# Tryb bez pytan: odpowiedzi w zmiennych srodowiskowych PINMS_* (lista w README / na dole pliku).
#
# Zrodlo prawdy: install_files/install_pinms.sh w repo PINMS. Publiczne repo pinms-installer
# zawiera ten sam plik pod nazwa install.sh - po zmianie skopiuj go tam.

APP_DIR="/var/www/pinms"
DEFAULT_GIT_URL="git@github.com:plewand86/pi_nms.git"
# Klucz i known_hosts poza /root i poza katalogami serwowanymi przez Nginx: aktualizacja
# z panelu WWW (class.system_update.php) robi "git fetch/pull" jako www-data, wiec klucz
# musi byc dla niego czytelny. Wlasciciel www-data + 600: OpenSSH sprawdza uprawnienia
# tylko u wlasciciela pliku, a root (update.sh, CLI) i tak przeczyta klucz.
SSH_DIR="/etc/pinms/ssh"
KNOWN_HOSTS="${SSH_DIR}/known_hosts"
DEFAULT_DEPLOY_KEY="${SSH_DIR}/deploy_key"

# Wyznaczane w main() z nazwy katalogu instalacji - musza byc unikalne per instancja
# (kilka instancji PINMS na jednym serwerze, po jednej na klienta/operatora).
DB_NAME=""
DB_USER=""
NGINX_SITE=""
NGINX_ENABLED=""
CRON_FILE=""
PHP_VERSION="${PINMS_PHP_VERSION:-}"

ACCESS_MODE=""      # domain | ip
SERVER_HOST=""      # domena albo adres IP
HTTP_PORT="80"
BASE_URL=""
LE_EMAIL=""
ASSUME_YES="${PINMS_ASSUME_YES:-0}"
MDB=(mariadb -u root)
HAS_TTY=0
WARNINGS=()

trap 'printf "\nERROR: polecenie nie powiodlo sie (linia %s): %s\n" "$LINENO" "$BASH_COMMAND" >&2' ERR

# ==================== POMOCNICZE ====================

log() {
  printf '\n\033[1m[%s] %s\033[0m\n' "$(date '+%H:%M:%S')" "$*"
}

warn() {
  printf '\n\033[33mUWAGA: %s\033[0m\n' "$*" >&2
  WARNINGS+=("$*")
}

fail() {
  printf '\n\033[31mERROR: %s\033[0m\n' "$*" >&2
  exit 1
}

# Pytania czytamy z terminala (deskryptor 3 = /dev/tty), a nie ze stdin - przy
# "curl ... | bash" stdin to sam skrypt i zwykly "read" zjadlby jego kolejne linie.
open_tty() {
  if [[ -r /dev/tty ]] && ( exec </dev/tty ) 2>/dev/null; then
    exec 3</dev/tty
    HAS_TTY=1
  fi
}

# ask "Pytanie" "domyslna" "ZMIENNA_ENV" - wartosc ze zmiennej srodowiskowej ma pierwszenstwo
ask() {
  local prompt="$1" default="${2:-}" envname="${3:-}" value=""

  if [[ -n "$envname" && -n "${!envname:-}" ]]; then
    printf '%s' "${!envname}"
    return 0
  fi

  if [[ "$HAS_TTY" != 1 ]]; then
    [[ -n "$default" ]] && { printf '%s' "$default"; return 0; }
    fail "Brak terminala do pytania \"${prompt}\". Podaj wartosc w zmiennej ${envname:-(brak)}."
  fi

  if [[ -n "$default" ]]; then
    printf '%s [%s]: ' "$prompt" "$default" >&2
  else
    printf '%s: ' "$prompt" >&2
  fi
  IFS= read -r value <&3 || true
  printf '%s' "${value:-$default}"
}

ask_secret() {
  local prompt="$1" envname="${2:-}" value=""

  if [[ -n "$envname" && -n "${!envname:-}" ]]; then
    printf '%s' "${!envname}"
    return 0
  fi
  [[ "$HAS_TTY" == 1 ]] || { printf ''; return 0; }

  printf '%s: ' "$prompt" >&2
  IFS= read -r -s value <&3 || true
  printf '\n' >&2
  printf '%s' "$value"
}

# confirm "Pytanie" ["ZMIENNA_ENV"] - zmienna=1 oznacza "tak" bez pytania.
# Bez terminala i bez zmiennej odpowiedz to "nie".
confirm() {
  local prompt="$1" envname="${2:-}" answer=""

  if [[ -n "$envname" ]]; then
    [[ "${!envname:-0}" == 1 ]] && return 0
  elif [[ "$ASSUME_YES" == 1 ]]; then
    return 0
  fi
  [[ "$HAS_TTY" == 1 ]] || return 1

  printf '%s [t/N]: ' "$prompt" >&2
  IFS= read -r answer <&3 || true
  [[ "$answer" =~ ^[TtYy]$ ]]
}

random_password() {
  openssl rand -base64 36 | tr -d '\n' | cut -c1-40
}

random_admin_password() {
  local value=""
  while [[ ${#value} -lt 16 ]]; do
    value+="$(openssl rand -base64 24 | tr -dc 'A-Za-z0-9')"
  done
  printf '%s' "${value:0:16}"
}

random_app_secret() {
  local chars='ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789!@#$%^&*()-_=+[]{}:,.?'
  local secret=""
  local byte idx

  while [[ ${#secret} -lt 40 ]]; do
    byte=$((16#$(openssl rand -hex 1)))
    idx=$((byte % ${#chars}))
    secret+="${chars:$idx:1}"
  done

  printf '%s' "$secret"
}

# Bez PHP - token HTTPS kodujemy przed instalacja pakietow
url_encode() {
  local LC_ALL=C s="$1" out="" c hex i
  for ((i = 0; i < ${#s}; i++)); do
    c="${s:i:1}"
    case "$c" in
      [a-zA-Z0-9.~_-]) out+="$c" ;;
      *) printf -v hex '%%%02X' "'$c"; out+="$hex" ;;
    esac
  done
  printf '%s' "$out"
}

sql_escape() {
  printf '%s' "$1" | sed "s/\\\\/\\\\\\\\/g; s/'/''/g"
}

php_escape() {
  printf '%s' "$1" | sed "s/\\\\/\\\\\\\\/g; s/'/\\\\'/g"
}

enable_systemd_unit() {
  local unit="$1"
  if systemctl list-unit-files "$unit" --no-legend 2>/dev/null | awk '{print $1}' | grep -qx "$unit"; then
    systemctl enable --now "$unit"
    return 0
  fi
  return 1
}

restart_systemd_unit() {
  local unit="$1"
  if systemctl list-unit-files "$unit" --no-legend 2>/dev/null | awk '{print $1}' | grep -qx "$unit"; then
    systemctl restart "$unit"
    return 0
  fi
  return 1
}

local_ipv4_addresses() {
  hostname -I 2>/dev/null | tr ' ' '\n' | grep -E '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$' || true
}

# ==================== SPRAWDZENIA PRZED INSTALACJA ====================

require_root() {
  [[ "${EUID}" -eq 0 ]] || fail "Uruchom instalator jako root (sudo -i, a potem polecenie instalacji)."
}

detect_apt() {
  command -v apt-get >/dev/null 2>&1 || fail "Instalator obsluguje tylko Debiana/Ubuntu (apt-get)."
}

preflight_system() {
  log "Sprawdzanie systemu"

  local os_id="" os_name="nieznany"
  if [[ -r /etc/os-release ]]; then
    # shellcheck disable=SC1091
    os_id="$(. /etc/os-release && printf '%s' "${ID:-}")"
    os_name="$(. /etc/os-release && printf '%s' "${PRETTY_NAME:-$ID}")"
  fi
  printf '  System: %s\n' "$os_name"
  if [[ "$os_id" != "debian" && "$os_id" != "ubuntu" ]]; then
    warn "Instalator jest testowany na Debianie i Ubuntu, a to jest: ${os_name}."
    confirm "Kontynuowac mimo to?" || fail "Przerwano."
  fi

  local disk_mb mem_mb
  disk_mb="$(df -Pm / | awk 'NR==2 {print $4}')"
  mem_mb="$(awk '/^MemTotal:/ {print int($2 / 1024)}' /proc/meminfo)"
  printf '  Wolne miejsce na /: %s MB, pamiec RAM: %s MB\n' "$disk_mb" "$mem_mb"

  if [[ "$disk_mb" -lt 3072 ]]; then
    warn "Mniej niz 3 GB wolnego miejsca - pakiety, Chromium (modul Dude) i dane SmokePing potrzebuja wiecej."
    confirm "Kontynuowac mimo to?" || fail "Przerwano."
  fi
  if [[ "$mem_mb" -lt 1000 ]]; then
    warn "Mniej niz 1 GB RAM - PINMS z MariaDB i SmokePingiem moze dzialac wolno."
  fi
}

# Port wolny albo zajety juz przez Nginx (ponowna instalacja / kolejna instancja)
check_port_free() {
  local port="$1" listeners
  command -v ss >/dev/null 2>&1 || return 0
  listeners="$(ss -ltnpH "( sport = :${port} )" 2>/dev/null || true)"
  [[ -z "$listeners" ]] && return 0
  if grep -qv 'nginx' <<<"$listeners"; then
    fail "Port ${port} jest zajety przez inny program: $(grep -v nginx <<<"$listeners" | grep -o 'users:(([^)]*' | head -1 | sed 's/users:((//')"
  fi
}

validate_domain() {
  local domain="$1"
  [[ "$domain" =~ ^[A-Za-z0-9.-]+$ ]] || fail "Domena zawiera niedozwolone znaki."
  [[ "$domain" == *.* ]] || fail "Podaj pelna domene, np. pinms.example.pl."
}

check_domain_dns() {
  local domain="$1" resolved local_ips
  resolved="$(getent ahostsv4 "$domain" 2>/dev/null | awk '{print $1}' | sort -u | tr '\n' ' ' || true)"

  if [[ -z "${resolved// /}" ]]; then
    warn "Domena ${domain} nie ma rekordu A - certyfikat Let's Encrypt sie nie uda (panel ruszy po HTTP)."
    confirm "Kontynuowac mimo to?" || fail "Przerwano - dodaj rekord A domeny i uruchom instalator ponownie."
    return 0
  fi

  local_ips="$(local_ipv4_addresses | tr '\n' ' ')"
  local ip
  for ip in $resolved; do
    [[ " $local_ips " == *" $ip "* ]] && { printf '  Domena %s wskazuje na ten serwer (%s)\n' "$domain" "$ip"; return 0; }
  done
  printf '  Domena %s wskazuje na: %s; adresy tego serwera: %s\n' "$domain" "$resolved" "${local_ips:-brak}"
  printf '  Jesli serwer jest za NAT-em (publiczny adres na routerze), to normalne - porty 80 i 443 musza byc przekierowane.\n'
}

validate_ipv4() {
  local ip="$1" part
  local -a parts
  [[ "$ip" =~ ^[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}$ ]] || fail "Niepoprawny adres IPv4: ${ip}"
  IFS=. read -r -a parts <<<"$ip"
  for part in "${parts[@]}"; do
    (( 10#$part <= 255 )) || fail "Niepoprawny adres IPv4: ${ip}"
  done
}

# Drugi blok "default_server" na tym samym porcie wywrocilby "nginx -t"
check_ip_port_unused_by_nginx() {
  local port="$1" file
  for file in /etc/nginx/sites-enabled/*; do
    [[ -e "$file" ]] || continue
    [[ "$(readlink -f "$file")" == "$(readlink -f "$NGINX_SITE" 2>/dev/null || echo "$NGINX_SITE")" ]] && continue
    [[ "$(basename "$file")" == "default" ]] && continue
    if grep -Eq "listen[[:space:]]+(\[::\]:)?${port}[[:space:]][^;]*default_server" "$file"; then
      fail "Na porcie ${port} dziala juz inna instancja w trybie IP (${file}). Wybierz inny port."
    fi
  done
}

# ==================== PYTANIA ====================

ask_access_mode() {
  printf '\nJak bedziesz wchodzic do panelu?\n' >&2
  printf '  domain - przez domene (np. pinms.firma.pl), z certyfikatem Let'"'"'s Encrypt (HTTPS)\n' >&2
  printf '  ip     - w sieci wewnetrznej po adresie IP serwera, bez certyfikatu (HTTP)\n' >&2
  ACCESS_MODE="$(ask "Tryb dostepu (domain/ip)" "domain" PINMS_MODE)"
  case "$ACCESS_MODE" in
    domain|domena|d) ACCESS_MODE="domain" ;;
    ip|IP|i) ACCESS_MODE="ip" ;;
    *) fail "Nieznany tryb: ${ACCESS_MODE}. Wpisz domain albo ip." ;;
  esac

  if [[ "$ACCESS_MODE" == "domain" ]]; then
    SERVER_HOST="$(ask "Domena dla PINMS, np. pinms.example.pl" "" PINMS_DOMAIN)"
    [[ -n "$SERVER_HOST" ]] || fail "Domena jest wymagana."
    validate_domain "$SERVER_HOST"
    HTTP_PORT="80"
    check_port_free 80
    check_port_free 443
    check_domain_dns "$SERVER_HOST"
    LE_EMAIL="$(ask "E-mail do powiadomien Let's Encrypt o wygasaniu certyfikatu (Enter = bez e-maila)" "-" PINMS_LE_EMAIL)"
    [[ "$LE_EMAIL" == "-" ]] && LE_EMAIL=""
    BASE_URL="https://${SERVER_HOST}"
  else
    local default_ip
    default_ip="$(local_ipv4_addresses | head -1)"
    SERVER_HOST="$(ask "Adres IP serwera w sieci wewnetrznej" "${default_ip:-}" PINMS_IP)"
    [[ -n "$SERVER_HOST" ]] || fail "Adres IP jest wymagany."
    validate_ipv4 "$SERVER_HOST"
    HTTP_PORT="$(ask "Port HTTP panelu" "80" PINMS_HTTP_PORT)"
    [[ "$HTTP_PORT" =~ ^[0-9]+$ && "$HTTP_PORT" -ge 1 && "$HTTP_PORT" -le 65535 ]] || fail "Niepoprawny port: ${HTTP_PORT}"
    check_port_free "$HTTP_PORT"
    check_ip_port_unused_by_nginx "$HTTP_PORT"
    if [[ "$HTTP_PORT" == "80" ]]; then
      BASE_URL="http://${SERVER_HOST}"
    else
      BASE_URL="http://${SERVER_HOST}:${HTTP_PORT}"
    fi
  fi
}

# ==================== REPOZYTORIUM ====================

install_base_tools() {
  log "Instalacja narzedzi do pobrania repozytorium"
  apt-get update
  DEBIAN_FRONTEND=noninteractive apt-get install -y ca-certificates curl git openssh-client openssl
}

prepare_ssh_host_key() {
  local git_url="$1"
  local host=""

  if [[ "$git_url" =~ ^git@([^:]+): ]]; then
    host="${BASH_REMATCH[1]}"
  elif [[ "$git_url" =~ ^ssh://([^/@]+@)?([^/:]+) ]]; then
    host="${BASH_REMATCH[2]}"
  fi

  [[ -n "$host" ]] || fail "Podaj SSH URL repozytorium, np. git@github.com:user/repo.git"

  mkdir -p "$SSH_DIR"
  touch "$KNOWN_HOSTS"
  if ! ssh-keygen -F "$host" -f "$KNOWN_HOSTS" >/dev/null 2>&1; then
    log "Dodawanie $host do ${KNOWN_HOSTS}"
    ssh-keyscan -H "$host" >> "$KNOWN_HOSTS" 2>/dev/null
  fi
  fix_ssh_permissions
}

# www-data musi czytac klucz i known_hosts (aktualizacja z panelu WWW)
fix_ssh_permissions() {
  local key="${1:-}"
  chown -R www-data:www-data "$SSH_DIR"
  chmod 700 "$SSH_DIR"
  find "$SSH_DIR" -type f ! -name '*.pub' -exec chmod 600 {} +
  find "$SSH_DIR" -type f -name '*.pub' -exec chmod 644 {} +
  # Klucz w innym miejscu (PINMS_DEPLOY_KEY) - www-data tez musi go czytac
  if [[ -n "$key" && -f "$key" && "$key" != "$SSH_DIR"/* ]]; then
    chown www-data:www-data "$key"
    chmod 600 "$key"
  fi
  return 0
}

ssh_command_for_key() {
  printf 'ssh -i %s -o IdentitiesOnly=yes -o UserKnownHostsFile=%s -o StrictHostKeyChecking=yes' "$1" "$KNOWN_HOSTS"
}

github_repo_path() {
  local git_url="$1"
  if [[ "$git_url" =~ github\.com[:/]([^/]+/[^/]+)$ ]]; then
    printf '%s' "${BASH_REMATCH[1]%.git}"
  fi
}

# Klucz generowany na serwerze - prywatna czesc nigdy go nie opuszcza. Ten sam klucz
# obsluguje kolejne instancje na tym serwerze, aktualizacje z panelu WWW i update.sh
# (core.sshCommand w repo).
setup_deploy_key() {
  local git_url="$1" key="$2" answer repo_path

  prepare_ssh_host_key "$git_url"
  mkdir -p "$(dirname "$key")"
  chmod 700 "$(dirname "$key")"
  if [[ ! -f "$key" ]]; then
    ssh-keygen -q -t ed25519 -N '' -C "pinms-deploy@$(hostname -f 2>/dev/null || hostname)" -f "$key"
  fi
  fix_ssh_permissions "$key"

  local ssh_cmd
  ssh_cmd="$(ssh_command_for_key "$key") -o BatchMode=yes"
  repo_path="$(github_repo_path "$git_url")"

  until GIT_SSH_COMMAND="$ssh_cmd" git ls-remote "$git_url" HEAD >/dev/null 2>&1; do
    printf '\nDodaj ponizszy klucz jako Deploy key (tylko odczyt) w repozytorium:\n' >&2
    if [[ -n "$repo_path" ]]; then
      printf '  https://github.com/%s/settings/keys/new\n' "$repo_path" >&2
    else
      printf '  %s - ustawienia repozytorium, "Deploy keys"\n' "$git_url" >&2
    fi
    printf '\n%s\n\n' "$(cat "${key}.pub")" >&2
    [[ "$HAS_TTY" == 1 ]] || fail "Brak dostepu do repozytorium tym kluczem. Dodaj klucz powyzej i uruchom instalator ponownie."
    printf 'Po dodaniu klucza nacisnij Enter (q = przerwij): ' >&2
    IFS= read -r answer <&3 || true
    [[ "$answer" == "q" ]] && fail "Przerwano."
  done
  printf '  Dostep do repozytorium dziala.\n'
}

read_multiline_secret() {
  local prompt="$1"
  local line value=""

  [[ "$HAS_TTY" == 1 ]] || fail "Wklejenie klucza wymaga terminala - uzyj metody deploy-key."
  printf '%s\n' "$prompt" >&2
  printf 'Zakoncz linia zawierajaca tylko: EOF\n' >&2

  while IFS= read -r line <&3; do
    [[ "$line" == "EOF" ]] && break
    value+="${line}"$'\n'
  done

  printf '%s' "$value"
}

write_pasted_ssh_key() {
  local ssh_key_path="$1"
  local private_key

  private_key="$(read_multiline_secret "Wklej prywatny klucz SSH deploy key")"
  [[ "$private_key" == *"BEGIN OPENSSH PRIVATE KEY"* ]] || fail "To nie wyglada jak prywatny klucz OpenSSH."
  [[ "$private_key" == *"END OPENSSH PRIVATE KEY"* ]] || fail "Brakuje konca prywatnego klucza OpenSSH."

  mkdir -p "$(dirname "$ssh_key_path")"
  chmod 700 "$(dirname "$ssh_key_path")"
  printf '%s' "$private_key" > "$ssh_key_path"
  chmod 600 "$ssh_key_path"
  mkdir -p "$SSH_DIR"
  fix_ssh_permissions "$ssh_key_path"
}

clone_application_ssh() {
  local git_url="$1"
  local ssh_key_path="$2"

  log "Pobieranie aplikacji z Git przez SSH do $APP_DIR"
  mkdir -p "$(dirname "$APP_DIR")"

  local ssh_cmd
  ssh_cmd="$(ssh_command_for_key "$ssh_key_path")"
  GIT_SSH_COMMAND="$ssh_cmd" git clone "$git_url" "$APP_DIR"
  # Aktualizacja z panelu WWW (www-data) i update.sh uzyja tego samego klucza bez pytania
  git -C "$APP_DIR" config core.sshCommand "$ssh_cmd"
}

# Aktualizacja z panelu WWW dziala jako www-data - sprawdzamy to od razu po instalacji,
# a nie dopiero przy pierwszej aktualizacji
check_www_git_access() {
  [[ -d "$APP_DIR/.git" ]] || return 0
  if su -s /bin/sh www-data -c "cd '${APP_DIR}' && GIT_TERMINAL_PROMPT=0 git ls-remote origin HEAD" >/dev/null 2>&1; then
    printf '  Aktualizacja z panelu WWW ma dostep do repozytorium.\n'
  else
    warn "Uzytkownik www-data nie ma dostepu do repozytorium - aktualizacja z panelu WWW nie zadziala. Sprawdz: su -s /bin/sh www-data -c 'cd ${APP_DIR} && git ls-remote origin'"
  fi
}

clone_application_https() {
  local git_url="$1"
  local git_login="$2"
  local git_token="$3"

  log "Pobieranie aplikacji z Git przez HTTPS token do $APP_DIR"
  mkdir -p "$(dirname "$APP_DIR")"

  if [[ "$git_url" =~ ^https://[^/@]+:[^/@]+@ ]]; then
    git clone "$git_url" "$APP_DIR"
    return 0
  fi

  local askpass
  askpass="$(mktemp)"
  chmod 700 "$askpass"
  cat > "$askpass" <<EOF
#!/usr/bin/env sh
case "\$1" in
  *Username*) printf '%s\n' "\$PINMS_GIT_LOGIN" ;;
  *Password*) printf '%s\n' "\$PINMS_GIT_TOKEN" ;;
  *) printf '\n' ;;
esac
EOF

  PINMS_GIT_LOGIN="$git_login" PINMS_GIT_TOKEN="$git_token" \
    GIT_ASKPASS="$askpass" GIT_TERMINAL_PROMPT=0 git clone "$git_url" "$APP_DIR"
  rm -f "$askpass"

  local encoded_login encoded_token remote_with_token
  encoded_login="$(url_encode "$git_login")"
  encoded_token="$(url_encode "$git_token")"
  remote_with_token="https://${encoded_login}:${encoded_token}@${git_url#https://}"
  git -C "$APP_DIR" remote set-url origin "$remote_with_token"
}

confirm_overwrite() {
  if [[ -d "$APP_DIR" ]]; then
    confirm "Katalog $APP_DIR juz istnieje. Usunac go i zainstalowac od nowa?" PINMS_OVERWRITE \
      || fail "Przerwano, katalog aplikacji juz istnieje (PINMS_OVERWRITE=1 wymusza nadpisanie)."
    rm -rf "$APP_DIR"
  fi
}

# ==================== PAKIETY ====================

# Debian 12 ma PHP 8.2, Debian 13 - 8.4, Ubuntu 24.04 - 8.3: bierzemy wersje, ktora
# system instaluje domyslnie (metapakiet php-fpm), zamiast wpisanej na sztywno.
detect_php_version() {
  if [[ -n "$PHP_VERSION" ]]; then
    apt-cache show "php${PHP_VERSION}-fpm" >/dev/null 2>&1 || fail "PHP ${PHP_VERSION} (PINMS_PHP_VERSION) nie jest dostepne w repozytoriach."
    return 0
  fi

  PHP_VERSION="$(apt-cache depends php-fpm 2>/dev/null | grep -oE 'php[0-9]+\.[0-9]+-fpm' | head -1 | sed -E 's/^php([0-9.]+)-fpm$/\1/' || true)"
  if [[ -z "$PHP_VERSION" ]]; then
    local candidate
    for candidate in 8.4 8.3 8.2; do
      if apt-cache show "php${candidate}-fpm" >/dev/null 2>&1; then
        PHP_VERSION="$candidate"
        break
      fi
    done
  fi
  [[ -n "$PHP_VERSION" ]] || fail "Nie znaleziono w repozytoriach PHP 8.2-8.4."
  printf '  Wersja PHP: %s\n' "$PHP_VERSION"
}

install_packages() {
  log "Instalacja pakietow systemowych"
  apt-get update
  detect_php_version

  local -a packages=(
    ca-certificates curl git unzip tar openssl cron openssh-client iproute2
    nginx mariadb-server
    smokeping rrdtool fcgiwrap snmp
    python3 python3-pip
    "php${PHP_VERSION}-cli" "php${PHP_VERSION}-fpm" "php${PHP_VERSION}-mysql"
    "php${PHP_VERSION}-curl" "php${PHP_VERSION}-mbstring" "php${PHP_VERSION}-xml"
    "php${PHP_VERSION}-zip" "php${PHP_VERSION}-gd" "php${PHP_VERSION}-snmp"
    "php${PHP_VERSION}-bcmath" "php${PHP_VERSION}-intl" "php${PHP_VERSION}-readline"
    php-pear "php${PHP_VERSION}-dev" make gcc libssh2-1-dev
  )
  # Od PHP 8.5 opcache jest wbudowany i nie ma osobnego pakietu
  apt-cache show "php${PHP_VERSION}-opcache" >/dev/null 2>&1 && packages+=("php${PHP_VERSION}-opcache")
  [[ "$ACCESS_MODE" == "domain" ]] && packages+=(certbot python3-certbot-nginx)

  DEBIAN_FRONTEND=noninteractive apt-get install -y "${packages[@]}"

  DEBIAN_FRONTEND=noninteractive apt-get install -y snmp-mibs-downloader || \
    log "Pakiet snmp-mibs-downloader niedostepny, pomijam."

  # Domyslne "php" w CLI musi byc ta sama wersja co PHP-FPM
  if [[ -x "/usr/bin/php${PHP_VERSION}" ]]; then
    update-alternatives --set php "/usr/bin/php${PHP_VERSION}" >/dev/null 2>&1 || true
  fi

  if ! php -m | grep -qi '^ssh2$'; then
    if apt-cache show "php${PHP_VERSION}-ssh2" >/dev/null 2>&1; then
      DEBIAN_FRONTEND=noninteractive apt-get install -y "php${PHP_VERSION}-ssh2"
    else
      log "Instalacja rozszerzenia PHP ssh2 przez PECL"
      yes '' | pecl install ssh2 || fail "Nie udalo sie zainstalowac rozszerzenia ssh2."
      printf 'extension=ssh2.so\n' > "/etc/php/${PHP_VERSION}/mods-available/ssh2.ini"
      phpenmod -v "$PHP_VERSION" ssh2
    fi
  fi
}

# ==================== KONFIGURACJA ====================

configure_app_file() {
  local db_password="$1"
  local app_secret="$2"
  local db_password_php app_secret_php

  db_password_php="$(php_escape "$db_password")"
  app_secret_php="$(php_escape "$app_secret")"

  log "Generowanie config.php"
  cat > "$APP_DIR/config.php" <<EOF
<?php
/* Ustawienia aplikacji */
define ('CONF_FILE_DIR', '${APP_DIR}/');

/* templates */
define ('TEMPLATES_DIR','templates');
define ('TEMPLATES_DEFAULT','default');

/* Katalogi dodatkowe */
define ('DIR_IMG', ''.TEMPLATES_DIR.'/'.TEMPLATES_DEFAULT.'/img/');
define ('DIR_CSS', ''.TEMPLATES_DIR.'/'.TEMPLATES_DEFAULT.'/css/');

/* Lista dozwolonych IP */
define('ALLOWED_DEVICES', json_encode([
    '0.0.0.0/0',
    '192.168.0.0/16',
    '10.0.0.0/8',
    '172.16.0.0/12'
]));

define ('APP_SECRET', '${app_secret_php}');

/* SMS */
define('SMS_ENABLED', 'true');
define('SMS_TYPE', 'SMSPI');
define('SMSPI_URL', 'https://tools.app4isp.pl/sms/index.php');
define('SMSPI_TOKEN', '');
define('SMS2EMAIL_PASSWORD', '');

/* DB */
define ('APP_Mysql_User', '${DB_USER}');
define ('APP_Mysql_Password', '${db_password_php}');
define ('APP_Mysql_Host', 'localhost');
define ('APP_Mysql_DB', '${DB_NAME}');

/* Pyxis DB */
define ('PYXIS_Mysql_Host', '');
define ('PYXIS_Mysql_Port', '3306');
define ('PYXIS_Mysql_User', '');
define ('PYXIS_Mysql_Password', '');
define ('PYXIS_Mysql_DB', 'PYXIS4SQL');

define ('PYXIS_SMS_DLUZNIK_MSG', 'Uplynal termin platnosci za fakture {INVOICE}, Twoje saldo: -{BALANCE} zl. Dane do wplaty: {ACCOUNT}.');
?>
EOF
}

configure_database() {
  local db_password="$1"
  local db_root_user="${2:-root}"
  local db_root_password="${3:-}"

  log "Konfiguracja MariaDB i import bazy"
  systemctl enable --now mariadb

  # Domyslnie (haslo puste) laczymy sie jako "mariadb -u root" - na swiezym Debianie/Ubuntu
  # root@localhost loguje sie bez hasla przez unix_socket, bo skrypt dziala jako root.
  MDB=(mariadb -u "$db_root_user")
  [[ -n "$db_root_password" ]] && MDB=(mariadb -u "$db_root_user" -p"${db_root_password}")

  if ! "${MDB[@]}" -Nse "SELECT 1;" >/dev/null 2>&1; then
    fail "Nie mozna polaczyc sie z MariaDB jako '${db_root_user}' - sprawdz login/haslo i uruchom instalator ponownie."
  fi

  local db_password_sql
  db_password_sql="$(sql_escape "$db_password")"

  if "${MDB[@]}" -Nse "SELECT SCHEMA_NAME FROM INFORMATION_SCHEMA.SCHEMATA WHERE SCHEMA_NAME='${DB_NAME}'" | grep -qx "$DB_NAME"; then
    confirm "Baza ${DB_NAME} juz istnieje. Usunac ja i utworzyc od nowa?" PINMS_OVERWRITE \
      || fail "Przerwano, baza ${DB_NAME} juz istnieje (PINMS_OVERWRITE=1 wymusza nadpisanie)."
    "${MDB[@]}" -e "DROP DATABASE \`${DB_NAME}\`;"
  fi

  "${MDB[@]}" <<SQL
CREATE DATABASE \`${DB_NAME}\` CHARACTER SET utf8mb4 COLLATE utf8mb4_general_ci;
CREATE USER IF NOT EXISTS '${DB_USER}'@'localhost' IDENTIFIED BY '${db_password_sql}';
ALTER USER '${DB_USER}'@'localhost' IDENTIFIED BY '${db_password_sql}';
GRANT ALL PRIVILEGES ON \`${DB_NAME}\`.* TO '${DB_USER}'@'localhost';
FLUSH PRIVILEGES;
SQL

  "${MDB[@]}" "$DB_NAME" < "$APP_DIR/install_files/pinms_default.sql"

  log "Uruchamianie migracji aplikacji"
  php "$APP_DIR/bin/console.php" db:migrate
}

# Migawka bazy ma konto "admin" ze stalym, znanym haslem - kazda instalacja dostaje wlasne
set_admin_password() {
  local password="$1" hash hash_sql

  hash="$(PINMS_NEW_PASSWORD="$password" php -r 'echo password_hash(getenv("PINMS_NEW_PASSWORD"), PASSWORD_DEFAULT);')"
  [[ "$hash" == '$2y$'* || "$hash" == '$argon'* ]] || fail "Nie udalo sie wygenerowac hasha hasla administratora."
  hash_sql="$(sql_escape "$hash")"
  "${MDB[@]}" "$DB_NAME" -e "UPDATE admin SET password = '${hash_sql}' WHERE username = 'admin';"
}

set_smokeping_urls() {
  local base_sql
  base_sql="$(sql_escape "$BASE_URL")"
  "${MDB[@]}" "$DB_NAME" <<SQL
UPDATE pinms_config SET I_VALUE = '${base_sql}/smokeping/smokeping.cgi' WHERE I_NAME = 'SMOKEPING_URL';
UPDATE pinms_config SET I_VALUE = '${base_sql}/smokeping/images/' WHERE I_NAME = 'SMOKEPING_IMG';
SQL
}

configure_nginx() {
  local listen_block server_name

  if [[ "$ACCESS_MODE" == "domain" ]]; then
    log "Konfiguracja Nginx dla domeny ${SERVER_HOST}"
    listen_block="    listen 80;
    listen [::]:80;"
    server_name="$SERVER_HOST"
  else
    log "Konfiguracja Nginx dla adresu ${SERVER_HOST}, port ${HTTP_PORT} (HTTP, siec wewnetrzna)"
    # default_server: panel odpowiada na kazdy adres serwera (IP, nazwa w LAN), nie tylko na jeden
    listen_block="    listen ${HTTP_PORT} default_server;
    listen [::]:${HTTP_PORT} default_server;"
    server_name="_"
  fi

  cat > "$NGINX_SITE" <<EOF
server {
${listen_block}
    server_name ${server_name};

    root ${APP_DIR};
    index index.php index.html index.htm;

    access_log /var/log/nginx/${DB_NAME}-access.log;
    error_log /var/log/nginx/${DB_NAME}-error.log;

    add_header X-Frame-Options "SAMEORIGIN" always;
    add_header X-Content-Type-Options "nosniff" always;
    add_header X-XSS-Protection "1; mode=block" always;
    add_header Referrer-Policy "strict-origin-when-cross-origin" always;

    location = /smokeping/smokeping.cgi {
        fastcgi_intercept_errors on;
        fastcgi_param SCRIPT_FILENAME /usr/lib/cgi-bin/smokeping.cgi;
        fastcgi_param QUERY_STRING \$query_string;
        fastcgi_param REQUEST_METHOD \$request_method;
        fastcgi_param CONTENT_TYPE \$content_type;
        fastcgi_param CONTENT_LENGTH \$content_length;
        fastcgi_param REQUEST_URI \$request_uri;
        fastcgi_param DOCUMENT_URI \$document_uri;
        fastcgi_param DOCUMENT_ROOT \$document_root;
        fastcgi_param SERVER_PROTOCOL \$server_protocol;
        fastcgi_param GATEWAY_INTERFACE CGI/1.1;
        fastcgi_param SERVER_SOFTWARE nginx/\$nginx_version;
        fastcgi_param REMOTE_ADDR \$remote_addr;
        fastcgi_param REMOTE_PORT \$remote_port;
        fastcgi_param SERVER_ADDR \$server_addr;
        fastcgi_param SERVER_PORT \$server_port;
        fastcgi_param SERVER_NAME \$server_name;
        fastcgi_param HTTPS \$https if_not_empty;
        fastcgi_pass unix:/var/run/fcgiwrap.socket;
    }

    location ^~ /smokeping/ {
        alias /usr/share/smokeping/www/;
        index smokeping.cgi;
        gzip off;
    }

    # Reguly bezpieczenstwa (allowlist katalogow statycznych + blokada wszystkiego
    # innego poza index.php) - jedno zrodlo prawdy, wspoldzielone z reference
    # configami i weryfikowane/naprawiane przez "php bin/console.php nginx:check".
    include ${APP_DIR}/install_files/nginx-security.conf;

    location ~ \.php$ {
        include snippets/fastcgi-php.conf;
        fastcgi_pass unix:/run/php/php${PHP_VERSION}-fpm.sock;
        fastcgi_buffer_size 32k;
        fastcgi_buffers 8 16k;
        fastcgi_busy_buffers_size 32k;
        fastcgi_read_timeout 300s;
        fastcgi_send_timeout 300s;
        fastcgi_param SCRIPT_FILENAME \$document_root\$fastcgi_script_name;
        fastcgi_param PATH_INFO \$fastcgi_path_info;
    }
}
EOF

  ln -sfn "$NGINX_SITE" "$NGINX_ENABLED"
  rm -f /etc/nginx/sites-enabled/default
  nginx -t
  systemctl enable --now nginx
  systemctl reload nginx
}

configure_smokeping() {
  log "Konfiguracja SmokePing"
  enable_systemd_unit fcgiwrap.socket || enable_systemd_unit fcgiwrap.service || fail "Nie znaleziono jednostki systemd dla fcgiwrap."
  systemctl enable --now smokeping

  mkdir -p "$APP_DIR/conf"
  if [[ ! -f "$APP_DIR/conf/PI" ]]; then
    touch "$APP_DIR/conf/PI"
  fi

  if [[ -f /etc/smokeping/config && ! -f /etc/smokeping/config.pinms.bak ]]; then
    cp /etc/smokeping/config /etc/smokeping/config.pinms.bak
  fi

  cat > /etc/smokeping/config <<EOF
@include /etc/smokeping/config.d/General
@include /etc/smokeping/config.d/Alerts
@include /etc/smokeping/config.d/Database
@include /etc/smokeping/config.d/Presentation
@include /etc/smokeping/config.d/Probes
@include /etc/smokeping/config.d/Slaves
@include /etc/smokeping/config.d/Targets
@include ${APP_DIR}/conf/PI
EOF

  chown -R www-data:www-data "$APP_DIR/conf"
}

configure_cron_and_permissions() {
  log "Konfiguracja cronow i uprawnien"
  install -m 0644 "$APP_DIR/install_files/pinms_cron" "$CRON_FILE"
  sed -i "s#/var/www/pinms#${APP_DIR}#g" "$CRON_FILE"

  mkdir -p "$APP_DIR/backups" "$APP_DIR/logs" "$APP_DIR/uploads" "$APP_DIR/templates/default/templates_c" "$APP_DIR/playwright-browsers"
  # Ponizsze chmod zmieniaja uprawnienia plikow sledzonych - bez tego Git widzialby je jako
  # lokalne zmiany ("old mode 100644 / new mode 100755") i aktualizacja z panelu WWW bylaby
  # zablokowana. Przed chown, bo "git config" jako root zapisuje .git/config na nowo.
  git -C "$APP_DIR" config core.fileMode false
  chown -R www-data:www-data "$APP_DIR"
  find "$APP_DIR" -path "$APP_DIR/.git" -prune -o -type d -exec chmod 755 {} +
  find "$APP_DIR" -path "$APP_DIR/.git" -prune -o -type f -exec chmod 644 {} +
  chmod 755 "$APP_DIR/update.sh" 2>/dev/null || true
  chmod 750 "$APP_DIR/backups" "$APP_DIR/logs" "$APP_DIR/uploads" "$APP_DIR/templates/default/templates_c" "$APP_DIR/playwright-browsers"
  chmod 640 "$APP_DIR/config.php"

  # Pliki naleza do www-data, a "git pull" (update.sh) uruchamia root - bez tego git
  # odmowi pracy z komunikatem "detected dubious ownership in repository"
  git config --system --get-all safe.directory 2>/dev/null | grep -qx "$APP_DIR" \
    || git config --system --add safe.directory "$APP_DIR"

  systemctl enable --now cron
  systemctl restart "php${PHP_VERSION}-fpm"
  restart_systemd_unit fcgiwrap.socket || restart_systemd_unit fcgiwrap.service || fail "Nie znaleziono jednostki systemd dla fcgiwrap."
  systemctl restart smokeping
}

# Modul Dude (wizualizator MikroTik Dude) - opcjonalny, wiec blad nie przerywa instalacji
install_playwright() {
  log "Instalacja Playwright + Chromium (modul Dude)"

  if ! { pip3 install --break-system-packages --upgrade playwright || pip3 install --upgrade playwright; }; then
    warn "Nie udalo sie zainstalowac Playwrighta - modul Dude nie bedzie dzialal (reszta PINMS tak)."
    return 0
  fi

  if ! python3 -m playwright install-deps chromium; then
    warn "Playwright nie zainstalowal bibliotek systemowych Chromium - modul Dude moze nie dzialac."
  fi

  # Przegladarke pobieramy jako www-data do katalogu w APP_DIR - ten sam, ktorego w runtime
  # uzywa class.dude.php ($HOME www-data, czyli /var/www, nie jest dla niego zapisywalny)
  local browsers_path="${APP_DIR}/playwright-browsers"
  if ! su -s /bin/bash www-data -c "PLAYWRIGHT_BROWSERS_PATH='${browsers_path}' python3 -m playwright install chromium"; then
    warn "Nie udalo sie pobrac Chromium dla www-data - modul Dude nie bedzie dzialal."
  fi
}

install_ssl() {
  log "Instalacja certyfikatu Let's Encrypt dla ${SERVER_HOST}"

  local -a email_args=(--register-unsafely-without-email)
  [[ -n "$LE_EMAIL" ]] && email_args=(--email "$LE_EMAIL")

  if certbot --nginx --non-interactive --agree-tos --redirect "${email_args[@]}" -d "$SERVER_HOST"; then
    BASE_URL="https://${SERVER_HOST}"
  else
    BASE_URL="http://${SERVER_HOST}"
    warn "Nie udalo sie uzyskac certyfikatu (domena nie wskazuje na serwer albo port 80 nie jest dostepny z internetu). Panel dziala po HTTP. Po poprawieniu DNS uruchom: certbot --nginx --redirect -d ${SERVER_HOST}"
  fi
}

healthcheck() {
  log "Kontrola po instalacji"
  php -v >/dev/null
  php -m | grep -qi '^pdo_mysql$' || fail "Brak rozszerzenia pdo_mysql."
  php -m | grep -qi '^mysqli$' || fail "Brak rozszerzenia mysqli."
  php -m | grep -qi '^curl$' || fail "Brak rozszerzenia curl."
  php -m | grep -qi '^zip$' || fail "Brak rozszerzenia zip."
  php -r 'exit(function_exists("ftp_connect") ? 0 : 1);' || fail "Brak rozszerzenia ftp."
  php -r 'exit(function_exists("gzopen") ? 0 : 1);' || fail "Brak obslugi zlib/gzip."
  nginx -t
  systemctl is-active --quiet nginx || fail "Nginx nie dziala."
  systemctl is-active --quiet "php${PHP_VERSION}-fpm" || fail "PHP-FPM nie dziala."
  systemctl is-active --quiet mariadb || fail "MariaDB nie dziala."

  local code
  code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 20 -H "Host: ${SERVER_HOST}" "http://127.0.0.1:${HTTP_PORT}/" || true)"
  case "$code" in
    200|301|302) printf '  Panel odpowiada (HTTP %s)\n' "$code" ;;
    *) warn "Panel odpowiedzial kodem HTTP ${code:-brak} - sprawdz /var/log/nginx/${DB_NAME}-error.log" ;;
  esac
}

print_summary() {
  local db_password="$1" admin_password="$2" summary_file="/root/pinms-${DB_NAME}-instalacja.txt"

  {
    printf 'PINMS - dane instalacji (%s)\n\n' "$(date '+%Y-%m-%d %H:%M')"
    printf '  Adres panelu:   %s/\n' "$BASE_URL"
    printf '  Login:          admin\n'
    printf '  Haslo:          %s\n' "$admin_password"
    printf '  Katalog:        %s\n' "$APP_DIR"
    printf '  PHP:            %s\n' "$PHP_VERSION"
    printf '  Baza danych:    %s (uzytkownik %s)\n' "$DB_NAME" "$DB_USER"
    printf '  Haslo bazy:     %s\n' "$db_password"
    printf '  Aktualizacja:   %s/update.sh\n' "$APP_DIR"
  } > "$summary_file"
  chmod 600 "$summary_file"

  printf '\n\033[32m==================== INSTALACJA ZAKONCZONA ====================\033[0m\n'
  cat "$summary_file"
  printf '\n  Te dane zapisano tez w %s (tylko dla roota).\n' "$summary_file"
  printf '  Zmien haslo administratora po pierwszym zalogowaniu.\n'
  if [[ "$ACCESS_MODE" == "ip" ]]; then
    printf '  Tryb IP: polaczenie jest nieszyfrowane (HTTP) - uzywaj panelu tylko w zaufanej sieci.\n'
  fi
  if [[ ${#WARNINGS[@]} -gt 0 ]]; then
    printf '\n\033[33mOstrzezenia z instalacji:\033[0m\n'
    printf '  - %s\n' "${WARNINGS[@]}"
  fi
}

# ==================== MAIN ====================

main() {
  require_root
  detect_apt
  open_tty

  printf '\n\033[1m=== Instalator PINMS ===\033[0m\n'
  preflight_system

  APP_DIR="$(ask "Katalog instalacji aplikacji" "$APP_DIR" PINMS_DIR)"
  [[ "$APP_DIR" == /* ]] || fail "Podaj sciezke bezwzgledna, np. /var/www/pinms."

  # Baza, uzytkownik MySQL, config Nginksa i cron wyprowadzone z nazwy katalogu - kilka
  # instancji na jednym serwerze nie moze dzielic loginu MySQL (ALTER USER drugiej
  # instalacji zmienilby haslo pierwszej) ani pliku w sites-enabled / cron.d.
  DB_NAME="$(basename "$APP_DIR" | tr -c 'a-zA-Z0-9_' '_' | tr '[:upper:]' '[:lower:]' | cut -c1-32)"
  [[ -n "$DB_NAME" ]] || fail "Nie udalo sie wyznaczyc nazwy bazy danych z katalogu instalacji."
  DB_USER="$DB_NAME"
  NGINX_SITE="/etc/nginx/sites-available/${DB_NAME}"
  NGINX_ENABLED="/etc/nginx/sites-enabled/${DB_NAME}"
  CRON_FILE="/etc/cron.d/${DB_NAME}"

  ask_access_mode

  printf '\nPobieranie repozytorium PINMS:\n' >&2
  printf '  deploy-key  - klucz wygenerowany na tym serwerze, dodajesz go w GitHubie (zalecane)\n' >&2
  printf '  https-token - login i token GitHub tylko do odczytu\n' >&2
  printf '  ssh-key     - wklejasz istniejacy prywatny klucz\n' >&2
  local auth_method git_url git_login="" git_token="" ssh_key_path=""
  auth_method="$(ask "Metoda (deploy-key/https-token/ssh-key)" "deploy-key" PINMS_GIT_AUTH)"

  case "$auth_method" in
    deploy-key|ssh-key)
      git_url="$(ask "SSH URL repozytorium" "$DEFAULT_GIT_URL" PINMS_GIT_URL)"
      [[ "$git_url" =~ ^(git@|ssh://) ]] || fail "Dla metody ${auth_method} podaj adres SSH, np. ${DEFAULT_GIT_URL}"
      ssh_key_path="$(ask "Plik klucza na serwerze" "$DEFAULT_DEPLOY_KEY" PINMS_DEPLOY_KEY)"
      ;;
    https-token)
      git_url="$(ask "HTTPS URL repozytorium" "https://github.com/plewand86/pi_nms.git" PINMS_GIT_URL)"
      if [[ ! "$git_url" =~ ^https://[^/@]+:[^/@]+@ ]]; then
        git_login="$(ask "Login GitHub" "" PINMS_GIT_LOGIN)"
        git_token="$(ask_secret "Token GitHub (tylko do odczytu)" PINMS_GIT_TOKEN)"
        [[ -n "$git_token" ]] || fail "Token jest wymagany."
      fi
      ;;
    *)
      fail "Nieznana metoda: ${auth_method}. Uzyj deploy-key, https-token albo ssh-key."
      ;;
  esac

  # Na swiezym systemie MariaDB jeszcze nie ma - root zaloguje sie przez unix_socket bez hasla
  local db_root_user="${PINMS_DB_ROOT_USER:-root}" db_root_password="${PINMS_DB_ROOT_PASSWORD:-}"
  if command -v mariadb >/dev/null 2>&1 && ! mariadb -u root -Nse "SELECT 1" >/dev/null 2>&1; then
    printf '\nMariaDB jest juz zainstalowana i root nie loguje sie bez hasla.\n' >&2
    db_root_user="$(ask "Login administratora MariaDB" "root" PINMS_DB_ROOT_USER)"
    db_root_password="$(ask_secret "Haslo administratora MariaDB" PINMS_DB_ROOT_PASSWORD)"
  fi

  local admin_password="${PINMS_ADMIN_PASSWORD:-}"
  [[ -n "$admin_password" ]] || admin_password="$(random_admin_password)"

  printf '\n\033[1mPodsumowanie:\033[0m\n'
  printf '  Katalog:     %s (baza %s)\n' "$APP_DIR" "$DB_NAME"
  if [[ "$ACCESS_MODE" == "domain" ]]; then
    printf '  Dostep:      https://%s/ (certyfikat Let'"'"'s Encrypt)\n' "$SERVER_HOST"
  else
    printf '  Dostep:      %s/ (HTTP, bez certyfikatu)\n' "$BASE_URL"
  fi
  printf '  Repozytorium: %s (%s)\n' "${git_url/\/\/*@/\/\/***@}" "$auth_method"
  if [[ "$HAS_TTY" == 1 && "$ASSUME_YES" != 1 ]]; then
    confirm "Rozpoczac instalacje?" || fail "Przerwano."
  fi

  confirm_overwrite
  install_base_tools
  case "$auth_method" in
    deploy-key)
      setup_deploy_key "$git_url" "$ssh_key_path"
      clone_application_ssh "$git_url" "$ssh_key_path"
      ;;
    ssh-key)
      write_pasted_ssh_key "$ssh_key_path"
      prepare_ssh_host_key "$git_url"
      clone_application_ssh "$git_url" "$ssh_key_path"
      ;;
    https-token)
      clone_application_https "$git_url" "$git_login" "$git_token"
      ;;
  esac

  install_packages

  local db_password app_secret
  db_password="$(random_password)"
  app_secret="$(random_app_secret)"

  configure_app_file "$db_password" "$app_secret"
  configure_database "$db_password" "$db_root_user" "$db_root_password"
  set_admin_password "$admin_password"
  configure_nginx
  configure_smokeping
  configure_cron_and_permissions
  check_www_git_access
  install_playwright
  [[ "$ACCESS_MODE" == "domain" ]] && install_ssl
  set_smokeping_urls
  healthcheck
  print_summary "$db_password" "$admin_password"
}

# Zmienne do instalacji bez pytan (wszystkie opcjonalne - brakujace beda zadane w terminalu):
#   PINMS_DIR=/var/www/pinms          katalog instalacji (z niego nazwa bazy, configu Nginx i crona)
#   PINMS_MODE=domain|ip              dostep przez domene (HTTPS) albo po IP w sieci wewnetrznej (HTTP)
#   PINMS_DOMAIN=pinms.firma.pl       tryb domain
#   PINMS_LE_EMAIL=admin@firma.pl     e-mail dla Let's Encrypt ("-" = bez e-maila)
#   PINMS_IP=192.168.1.10             tryb ip (domyslnie pierwszy adres serwera)
#   PINMS_HTTP_PORT=80                tryb ip
#   PINMS_GIT_AUTH=deploy-key|https-token|ssh-key
#   PINMS_GIT_URL=...                 adres repozytorium
#   PINMS_DEPLOY_KEY=/etc/pinms/ssh/deploy_key
#   PINMS_GIT_LOGIN / PINMS_GIT_TOKEN metoda https-token
#   PINMS_DB_ROOT_USER / PINMS_DB_ROOT_PASSWORD  gdy MariaDB juz jest i root wymaga hasla
#   PINMS_ADMIN_PASSWORD=...          haslo konta admin (domyslnie losowe)
#   PINMS_PHP_VERSION=8.2             wymuszenie wersji PHP (domyslnie domyslna wersja systemu)
#   PINMS_OVERWRITE=1                 usun istniejacy katalog i baze bez pytania
#   PINMS_ASSUME_YES=1                pomin pytania "kontynuowac?"

main "$@"
