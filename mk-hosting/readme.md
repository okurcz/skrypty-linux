# Hosting provisioning — Apache, PHP-FPM i SFTP

Skrypt Bash automatyzuje tworzenie osobnych kont hostingowych na Debianie 13. Każda domena otrzymuje własnego użytkownika systemowego, VirtualHost Apache z `AssignUserId`, pulę PHP 8.4 FPM oraz dostęp SFTP ograniczony przez chroot.

## 1. Wymagania serwera

| Parametr | Wymaganie / zalecenie |
|---|---|
| System | Debian 13 (Trixie), aktualizacje bezpieczeństwa |
| Architektura | amd64 lub arm64 |
| Środowisko | VM, serwer fizyczny lub LXC z działającym systemd, ACL, chroot i zmianą UID/GID |
| CPU | 2 vCPU na start; 4+ dla wielu aktywnych stron |
| RAM | 2 GB dla lekkiego hostingu; 4–8 GB jako punkt wyjścia dla kilku aktywnych witryn |
| Dysk | 20 GB na start, dodatkowo przestrzeń na dane stron, logi i kopie zapasowe |
| System plików | Obsługa POSIX ACL, np. ext4, XFS lub odpowiednio skonfigurowany ZFS |
| Apache | 2.4, MPM prefork + moduł ITK |
| PHP | 8.4 FPM, osobna pula dla każdej domeny |
| SSH | OpenSSH Server z internal-sftp |
| Uprawnienia | root; katalogi /var/www oraz nadrzędne muszą należeć do root i nie mogą być zapisywalne przez grupę/innych |
| Sieć | TCP 80, opcjonalnie 443, TCP 22 dla SFTP; dostęp do repozytoriów APT |

Parametry CPU, RAM i dysku są szacunkami, nie wymaganiami narzuconymi przez skrypt. W LXC nie należy automatycznie włączać trybu privileged: najpierw sprawdzić działanie ITK, ACL i SFTP w istniejącym modelu izolacji. Przy ZFS sprawdzić właściwość `acltype` datasetu (POSIX ACL). Baza danych może znajdować się na osobnym serwerze.

## 2. Instalacja pakietów na Debianie 13

Polecenia wykonywać jako root na świeżym serwerze. PHP 8.4 i ITK są dostępne w oficjalnych repozytoriach Debiana 13; dodatkowe repozytorium PHP nie jest potrzebne.

```bash
apt update
apt upgrade
apt install apache2 libapache2-mpm-itk openssh-server \
    acl openssl passwd bash coreutils util-linux curl ca-certificates \
    php8.4-fpm php8.4-cli php8.4-common php8.4-opcache
```

Rozszerzenia PHP zalecane dla WordPressa i typowych aplikacji WWW:

```bash
apt install php8.4-mysql php8.4-curl php8.4-gd \
    php8.4-mbstring php8.4-xml php8.4-zip \
    php8.4-intl php8.4-bcmath php8.4-imagick
```

Opcjonalnie, zależnie od aplikacji:

```bash
apt install php8.4-redis php8.4-pgsql
```

Nie instalować `libapache2-mod-php8.4` — ten model wykorzystuje PHP-FPM, nie mod_php.

## 3. Konfiguracja Apache

### Wymagane moduły

| Moduł | Zastosowanie |
|---|---|
| `mpm_prefork` | Model procesowy wymagany przez ITK |
| `mpm_itk` | `AssignUserId` — obsługa żądań jako użytkownik domeny |
| `proxy`, `proxy_fcgi` | Przekazywanie PHP do indywidualnego socketu FPM |
| `authz_core` | Dyrektywy `Require` |
| `dir`, `mime` | Dokumenty indeksowe i typy MIME |
| `rewrite` | Reguły .htaccess, bezpośrednie odnośniki WordPressa |
| `ssl` | Tylko gdy Apache obsługuje HTTPS bezpośrednio |

### Aktywacja modułów

Na świeżej instalacji (jeśli wcześniej działał mod_php, wyłączyć go przed zmianą MPM):

```bash
a2dismod mpm_event mpm_worker
a2enmod mpm_prefork mpm_itk
a2enmod proxy proxy_fcgi authz_core dir mime rewrite
```

Jeżeli Apache ma terminować TLS:

```bash
a2enmod ssl
```

Dodatkowe moduły przydatne w hostingu:

```bash
a2enmod headers expires deflate setenvif remoteip
```

Nie włączać globalnej konfiguracji `php8.4-fpm.conf` przez `a2enconf php8.4-fpm`: skrypt ustawia handler PHP osobno dla każdego vhosta. Jeśli globalna konfiguracja jest już aktywna, na dedykowanym serwerze po sprawdzeniu innych stron można ją wyłączyć:

```bash
a2disconf php8.4-fpm
```

Polecenie dotyczy tylko sytuacji, w której konfiguracja jest aktywna. Domyślna pula `www.conf` może pozostać; na dedykowanym hostingu można ją wyłączyć po utworzeniu pierwszej działającej puli i sprawdzeniu zależności innych aplikacji.

Sprawdzić `DirectoryIndex` w `/etc/apache2/mods-enabled/dir.conf` — powinien obejmować `index.php`.

```bash
apache2ctl configtest
apache2ctl -M
apache2ctl -S
systemctl enable --now apache2 php8.4-fpm ssh
systemctl restart apache2
```

Oczekiwane moduły:

```text
mpm_prefork_module (shared)
mpm_itk_module (shared)
proxy_module (shared)
proxy_fcgi_module (shared)
rewrite_module (shared)
```

Opcjonalnie na nowym serwerze bez innych stron: `a2dissite 000-default.conf`, następnie `apache2ctl configtest && systemctl reload apache2`.

**Ważne:** samo PHP-FPM nie zmienia użytkownika obsługującego statyczne pliki przez Apache. Brak `AssignUserId` może powodować HTTP 403 pomimo prawidłowej pracy PHP. ITK nie współpracuje z MPM event/worker; HTTP/2 najlepiej terminować na zewnętrznym reverse proxy.

## 4. Konfiguracja SFTP

Sprawdzić, czy `/etc/ssh/sshd_config` zawiera:

```text
Include /etc/ssh/sshd_config.d/*.conf
```

Skrypt tworzy indywidualny blok `Match User`. Użytkownik korzysta z `internal-sftp`, nie otrzymuje interaktywnej powłoki i rozpoczyna pracę w `/public_html` wewnątrz chroot.

Logowanie wygenerowanym hasłem wymaga dopuszczenia uwierzytelniania hasłem dla tego konta. Nie włączać go globalnie bez potrzeby. Zalecana korekta generowanego bloku (patrz sekcja ograniczeń):

```text
Match User example_com
    ChrootDirectory /var/www/example.com
    ForceCommand internal-sftp -d /public_html
    PasswordAuthentication yes
    DisableForwarding yes
    PermitTTY no
    PermitUserRC no
Match all
```

`PasswordAuthentication yes` jest potrzebne tylko przy korzystaniu z haseł; preferowane są klucze SSH z odpowiednio skonfigurowanym `AuthorizedKeysFile`. Sprawdzić również ewentualne globalne ograniczenia `AllowUsers`, `AllowGroups` oraz `AuthenticationMethods`.

```bash
sshd -t
sshd -T -C user=example_com,host=localhost,addr=127.0.0.1
systemctl reload ssh
```

## 5. Uruchomienie skryptu

W przykładach przyjęto nazwę pliku `create-hosting.sh`. Dostosować do faktycznej nazwy w repozytorium.

```bash
chmod 700 create-hosting.sh
bash -n create-hosting.sh
./create-hosting.sh example.com
```

Domena musi być zapisana małymi literami. Nazwa konta powstaje przez zamianę kropek na podkreślenia (`example_com`) i nie może przekraczać 32 znaków. Domena zaczynająca się od cyfry może zostać odrzucona przez systemowe reguły `useradd` mimo przejścia walidacji skryptu.

### HTTPS terminowany na HAProxy lub innym reverse proxy

Uruchomić skrypt bez zmiennych certyfikatu. Apache nasłuchuje na HTTP (80), a TLS obsługuje reverse proxy. Skonfigurować DNS, routing po nagłówku Host oraz prawidłowe przekazywanie protokołu i IP klienta. Port backendu ograniczyć firewallem do zaufanych proxy.

Jeśli proxy normalizuje `X-Forwarded-For`, przykładowa konfiguracja `/etc/apache2/conf-available/remoteip.conf`:

```apache
RemoteIPHeader X-Forwarded-For
RemoteIPInternalProxy 10.82.0.102
```

Adres jest przykładowy — zastąpić faktycznym adresem bezpośredniego zaufanego proxy.

```bash
a2enmod remoteip
a2enconf remoteip
apache2ctl configtest && systemctl reload apache2
```

Aplikacja musi również prawidłowo rozpoznawać HTTPS za proxy (np. WordPress na podstawie zaufanego `X-Forwarded-Proto`).

### HTTPS terminowany na Apache

```bash
HTTPS_CERT=/etc/ssl/certs/example.com-fullchain.pem \
HTTPS_KEY=/etc/ssl/private/example.com.key \
./create-hosting.sh example.com
```

Certyfikat i klucz muszą już istnieć. Wymagany moduł `ssl` i nasłuch na 443. Skrypt tworzy dodatkowy vhost HTTPS, ale nie wydaje certyfikatów, nie odnawia ich i nie wymusza przekierowania HTTP → HTTPS.

## 6. Utworzone zasoby

| Zasób | Ścieżka / wartość dla example.com |
|---|---|
| Użytkownik i grupa | `example_com` |
| Chroot SFTP | `/var/www/example.com` |
| DocumentRoot | `/var/www/example.com/public_html` |
| Pliki tymczasowe | `/var/www/example.com/tmp` |
| Sesje PHP | `/var/www/example.com/sessions` |
| Vhost | `/etc/apache2/sites-available/example.com.conf` |
| Konfiguracja SSH | `/etc/ssh/sshd_config.d/example_com.conf` |
| Pula FPM | `/etc/php/8.4/fpm/pool.d/example_com.conf` |
| Socket FPM | `/run/php/php8.4-fpm-example_com.sock` |
| Dane dostępowe | `/root/hosting-credentials/example_com.txt` |
| Logi Apache | `/var/log/apache2/example.com_access.log`, `example.com_error.log` |
| Log PHP | `/var/www/example.com/php-error.log` (wymaga utworzenia z właściwym właścicielem) |

Hasło jest generowane przez OpenSSL (16 losowych bajtów, 32 znaki hex). Plik danych dostępowych jest tworzony z restrykcyjnymi uprawnieniami dla nowego pliku. Nie umieszczać go w Git ani w publicznych katalogach. Dane przekazywać bezpiecznym kanałem.

### Uprawnienia

```text
/var/www/example.com/             root:root               0755
├── public_html/                  example_com:example_com 0750 + ACL
├── tmp/                          example_com:example_com 0700
└── sessions/                     example_com:example_com 0700
```

ACL zapewnia `www-data` odczyt i przechodzenie przez katalog publiczny bez przyznawania zapisu. ITK oraz PHP-FPM wykonują pracę jako właściciel domeny. Dziedziczone ACL zależą także od trybu tworzenia pliku i maski ACL.

### Parametry PHP-FPM dla jednej domeny

| Parametr | Wartość |
|---|---|
| Tryb | `ondemand` |
| Maksymalna liczba procesów | 10 |
| Czas bezczynności | 10 s |
| Maksymalna liczba żądań procesu | 500 |
| Limit pamięci PHP | 256 MB |
| Maksymalny rozmiar uploadu | 64 MB |
| Maksymalny rozmiar POST | 72 MB |
| Limit wykonania / zakończenia żądania | 120 s |
| Wyświetlanie błędów | wyłączone |
| Logowanie błędów | włączone |

`memory_limit` nie jest limitem RSS procesu. Dziesięć równoczesnych żądań wykorzystujących po 256 MB oznacza około 2,5 GiB samych alokacji PHP, nie licząc Apache, systemu i innych pul. Przy wielu domenach dostosować `pm.max_children` do realnego zużycia pamięci. MPM prefork wymaga również kontroli `MaxRequestWorkers` w `/etc/apache2/mods-available/mpm_prefork.conf`. Pomiary wykonać pod rzeczywistym obciążeniem.

## 7. Test po wdrożeniu

```bash
apache2ctl configtest
php-fpm8.4 -t
sshd -t
systemctl status apache2 php8.4-fpm ssh --no-pager
apache2ctl -S
ls -l /run/php/php8.4-fpm-example_com.sock
```

Utworzyć tymczasowy plik testowy jako użytkownik domeny:

```bash
runuser -u example_com -- sh -c 'printf "%s\n" "<?php echo PHP_SAPI;" > /var/www/example.com/public_html/check.php'
curl -fsS -H 'Host: example.com' http://127.0.0.1/check.php
rm /var/www/example.com/public_html/check.php
```

Oczekiwany wynik: `fpm-fcgi`. Sprawdzić także zwykły plik statyczny oraz logowanie SFTP z innego hosta:

```bash
sftp example_com@ADRES_SERWERA
```

Sprawdzić możliwość zapisu w `/public_html` oraz brak dostępu do plików innych domen.

## 8. Diagnostyka i utrzymanie

```bash
# Sprawdzenie i przeładowanie Apache
apache2ctl configtest && systemctl reload apache2

# Sprawdzenie i przeładowanie PHP-FPM
php-fpm8.4 -t && systemctl reload php8.4-fpm

# Sprawdzenie i przeładowanie SSH
sshd -t && systemctl reload ssh

# Logi
tail -f /var/log/apache2/example.com_error.log
journalctl -u php8.4-fpm -n 100 --no-pager
journalctl -u ssh -n 100 --no-pager

# Diagnostyka uprawnień przy HTTP 403
namei -l /var/www/example.com/public_html/wp-content/uploads/plik.jpg
getfacl /var/www/example.com/public_html
runuser -u example_com -- test -r /var/www/example.com/public_html/wp-content/uploads/plik.jpg

grep -n AssignUserId /etc/apache2/sites-enabled/example.com.conf
apache2ctl -M | grep itk
```

| Objaw | Co sprawdzić |
|---|---|
| HTTP 403 | AssignUserId, uprawnienia całej ścieżki, ACL, .htaccess, error.log |
| HTTP 503 | Pula FPM, socket i jego uprawnienia, log PHP-FPM |
| Błąd SFTP | Właściciele katalogów nadrzędnych, konfiguracja Match, uwierzytelnianie, journal SSH |
| Brak IP klienta | mod_remoteip, zaufane proxy i poprawne nagłówki |
| Brak logu PHP | Uprawnienia do pliku logu i katalogu nadrzędnego |

Zaplanować kopie zapasowe danych, baz, konfiguracji i bezpiecznie przechowywanych danych dostępowych. Skonfigurować rotację logów PHP oraz monitorowanie RAM, miejsca na dysku i dostępności usług.

## 9. Ograniczenia i zalecane poprawki skryptu

Poniższe punkty opisują istniejący kod; README nie modyfikuje samego skryptu.

- **Log PHP:** katalog chroot ma właściciela root i tryb 0755, więc użytkownik nie może sam utworzyć `php-error.log`. Dodać po utworzeniu katalogów: `install -o "$USER" -g "$USER" -m 0600 /dev/null "$CHROOT_DIR/php-error.log"` (tylko przy tworzeniu nowego hostingu).
- **SSH:** w wygenerowanym bloku `X11Forwarding no` występuje dwukrotnie. Zastąpić reguły przekierowań przez `DisableForwarding yes`, dodać `PermitUserRC no` oraz końcowe `Match all`, aby nie pozostawiać dalszej konfiguracji w kontekście Match. Uwierzytelnianie hasłem zależy od konfiguracji serwera. Ścieżka home z `/etc/passwd` jest ścieżką hosta, nie ścieżką wewnątrz chroot; `internal-sftp -d /public_html` wskazuje katalog startowy, ale należy sprawdzić logowanie w rzeczywistym środowisku.
- **Izolacja:** chroot dotyczy SFTP, nie PHP ani Apache. PHP może czytać inne pliki dostępne dla UID; ITK nie jest pełną granicą bezpieczeństwa. ACL przyznane wspólnemu www-data zwiększają zakres odczytu tego konta. `AllowOverride All` i `FollowSymLinks` wymagają zaufania do właścicieli witryn; przy niezaufanych klientach zastosować mocniejszą izolację (np. osobne kontenery/VM), ograniczyć dozwolone dyrektywy i dowiązania.
- **Blokada PHP w uploads:** obecny FilesMatch blokuje wskazane rozszerzenia, ale nie gwarantuje ochrony przed zmianą handlera przez zapisywalny .htaccess. W produkcji rozważyć `AllowOverride None` w uploads i odrębne testy reguł bezpieczeństwa. Blokada wp-config.php nie obejmuje jego kopii zapasowych o innych nazwach.
- **Restart usług:** skrypt restartuje wszystkie trzy usługi, co może chwilowo przerwać pracę pozostałych witryn. Po sprawdzeniu konfiguracji preferować reload tam, gdzie jest obsługiwany; zmiana MPM wymaga restartu Apache.
- **Brak rollbacku:** `set -Eeuo pipefail` zatrzymuje skrypt po błędzie, ale nie usuwa już utworzonych kont i konfiguracji. Nie uruchamiać ponownie w ciemno. Sprawdzić zasoby i ręcznie dokończyć lub wycofać częściowe wdrożenie. Hasło jest zapisywane dopiero na końcu, więc przy wcześniejszym błędzie może być potrzebne jego zresetowanie.
- **Walidacja:** skrypt nie sprawdza wszystkich modułów Apache, dostępności usług, długości etykiet DNS ani wcześniejszego istnienia pliku danych dostępowych. Warto rozbudować preflight oraz zabezpieczyć zapis hasła przed nadpisaniem i dowiązaniami.

## 10. Dokumentacja referencyjna

- [Debian 13 — libapache2-mpm-itk](https://packages.debian.org/trixie/libapache2-mpm-itk)
- [Debian 13 — PHP 8.4 FPM](https://packages.debian.org/trixie/php8.4-fpm)
- [OpenSSH — sshd_config(5)](https://manpages.debian.org/trixie/openssh-server/sshd_config.5.en.html)
- [Apache — mod_proxy_fcgi](https://httpd.apache.org/docs/2.4/mod/mod_proxy_fcgi.html)
- [PHP — konfiguracja FPM](https://www.php.net/manual/en/install.fpm.configuration.php)

Tak, wygenerowane przez AI ale lepsza taka niż żadna dokumentacja.
Skrypt używany produkcyjnie
