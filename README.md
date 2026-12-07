# Instalator PINMS

Instalacja PINMS (PI Network Management System) na świeżym Debianie lub Ubuntu jednym poleceniem.
Uruchom jako root (`sudo -i`):

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/plewand86/pinms-installer/main/install.sh)
```

albo, gdy nie ma `curl`:

```bash
wget -qO install.sh https://raw.githubusercontent.com/plewand86/pinms-installer/main/install.sh && bash install.sh
```

Skrypt zada kilka pytań, a potem sam:

- sprawdzi system, miejsce na dysku, wolne porty i rekord DNS domeny,
- zainstaluje pakiety (Nginx, MariaDB, PHP w wersji domyślnej dla systemu, SmokePing, SNMP, Playwright),
- pobierze prywatne repozytorium PINMS,
- utworzy bazę i użytkownika MariaDB, zaimportuje schemat i uruchomi migracje,
- skonfiguruje Nginx, SmokePing, crona i uprawnienia,
- w trybie z domeną wystawi certyfikat Let's Encrypt,
- ustawi losowe hasło konta `admin` i pokaże dane logowania.

Dane instalacji zapisuje też w `/root/pinms-<instancja>-instalacja.txt`, plik czytelny tylko dla roota.

## Tryb dostępu

| Tryb | Kiedy | Co robi |
|---|---|---|
| `domain` | panel dostępny z internetu pod domeną | Nginx dla domeny, certyfikat Let's Encrypt, przekierowanie na HTTPS |
| `ip` | panel tylko w sieci wewnętrznej | Nginx na wybranym porcie (domyślnie 80), HTTP, bez certyfikatu |

W trybie `domain` domena musi wskazywać na serwer, a porty 80 i 443 muszą być dostępne z internetu.
Jeśli certyfikatu nie uda się wystawić, instalacja i tak się kończy, a panel działa po HTTP. Po poprawieniu
DNS uruchom `certbot --nginx --redirect -d twoja.domena.pl`.

W trybie `ip` połączenie nie jest szyfrowane, więc używaj go tylko w zaufanej sieci.

## Dostęp do repozytorium PINMS

Kod PINMS jest w prywatnym repozytorium. Ten instalator jest publiczny i nie zawiera żadnych haseł ani kluczy.

- **`deploy-key`** (zalecane): instalator generuje klucz SSH na serwerze i wyświetla jego część publiczną.
  Dodajesz ją w GitHubie (repozytorium → Settings → Deploy keys, tylko odczyt) i naciskasz Enter.
  Klucz leży w `/etc/pinms/ssh/deploy_key` i należy do `www-data`, bo moduł aktualizacji w panelu WWW
  pobiera zmiany właśnie jako `www-data`. Ten sam klucz obsługuje kolejne instancje na tym serwerze oraz `update.sh`.
- **`https-token`**: login i token GitHub tylko do odczytu.
- **`ssh-key`**: wklejasz istniejący prywatny klucz.

## Kilka instancji na jednym serwerze

Nazwa bazy, użytkownika MariaDB, konfiguracji Nginx i pliku crona pochodzi z nazwy katalogu instalacji.
Każda instancja potrzebuje więc osobnego katalogu, np. `/var/www/pinms_firma1`, `/var/www/pinms_firma2`.
W trybie `ip` każda instancja musi dostać inny port.

## Instalacja bez pytań

Każdą odpowiedź można podać w zmiennej środowiskowej. Brakujące wartości zostaną zadane w terminalu.

```bash
PINMS_MODE=ip PINMS_IP=192.168.1.10 PINMS_GIT_AUTH=deploy-key \
  bash <(curl -fsSL https://raw.githubusercontent.com/plewand86/pinms-installer/main/install.sh)
```

| Zmienna | Znaczenie |
|---|---|
| `PINMS_DIR` | katalog instalacji (domyślnie `/var/www/pinms`) |
| `PINMS_MODE` | `domain` albo `ip` |
| `PINMS_DOMAIN` | domena (tryb `domain`) |
| `PINMS_LE_EMAIL` | e-mail dla Let's Encrypt, `-` = bez e-maila |
| `PINMS_IP`, `PINMS_HTTP_PORT` | adres IP i port (tryb `ip`) |
| `PINMS_GIT_AUTH` | `deploy-key`, `https-token` albo `ssh-key` |
| `PINMS_GIT_URL` | adres repozytorium |
| `PINMS_DEPLOY_KEY` | plik klucza (domyślnie `/etc/pinms/ssh/deploy_key`, właściciel `www-data`) |
| `PINMS_GIT_LOGIN`, `PINMS_GIT_TOKEN` | dla `https-token` |
| `PINMS_DB_ROOT_USER`, `PINMS_DB_ROOT_PASSWORD` | gdy MariaDB już jest i root wymaga hasła |
| `PINMS_ADMIN_PASSWORD` | własne hasło konta `admin` (domyślnie losowe) |
| `PINMS_PHP_VERSION` | wymuszenie wersji PHP, np. `8.2` |
| `PINMS_OVERWRITE=1` | usuń istniejący katalog i bazę bez pytania |
| `PINMS_ASSUME_YES=1` | pomiń pytania „kontynuować?” |

## Aktualizacja PINMS

Najprościej z panelu: moduł aktualizacji w PINMS. Działa od razu po instalacji, bo cały katalog aplikacji
(razem z `.git`) i klucz deploy należą do `www-data`. Na końcu instalacji skrypt sprawdza, czy `www-data`
ma dostęp do repozytorium.

Z konsoli:

```bash
/var/www/pinms/update.sh
```

Przy instalacji z deploy key aktualizacja nie pyta o login ani token. Uruchomiony jako root wykonuje git
i migracje jako `www-data`, więc nie zostawia plików, które zablokowałyby aktualizację z panelu.

## Dla opiekuna

Źródłem prawdy jest `install_files/install_pinms.sh` w repozytorium PINMS. Po każdej zmianie skopiuj go tutaj
jako `install.sh`.
