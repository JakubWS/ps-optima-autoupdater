# Autoaktualizacja Comarch ERP Optima – instrukcja krok po kroku

<div class="support" markdown="1">

**Wesprzyj projekt**

Tworzę i rozwijam narzędzia, które mają ułatwiać codzienną pracę z infrastrukturą IT. Jeśli korzystasz z tego skryptu i uznajesz go za przydatny, możesz wesprzeć jego dalszy rozwój, stawiając mi kawę. Każde wsparcie pomaga mi ulepszać istniejące rozwiązania i tworzyć kolejne. Dziękuję!

<p align="center"><img src="docs/qr-code.png" alt="Kod QR do wsparcia projektu (Kup mi kawę)" width="150"><br><sub>Zeskanuj kod QR telefonem, aby postawić mi kawę lub otwórz stronę:</sub><br>
<a href="https://buymeacoffee.com/jakubstepien">Wesprzyj!</a></p>
</div>

Skrypt `autoupdate.ps1` aktualizuje program **Comarch ERP Optima** na wielu komputerach (stacjach roboczych) jednocześnie, zdalnie, bez siedzenia przy każdym z nich. Uruchamiasz go na jednym komputerze (**serwerze**), a on sam: budzi komputery, kopiuje instalator, zamyka Optimę, instaluje nową wersję i na końcu sprawdza, czy aktualizacja się udała.

Ta instrukcja jest dla osoby bez doświadczenia, która robi to pierwszy raz. Idź po kolei – każdy krok ma polecenie do skopiowania i opis, jak sprawdzić, że się udał.

**Licencja:** MIT – szczegóły w rozdziale 13.

[TOC]

---

## 1. Jak to działa (w pigułce)

| Pojęcie | Co to znaczy |
|---|---|
| **Serwer** | Komputer, na którym leży skrypt i z którego go uruchamiasz (w przykładach: `D:\Scripts\optima_update`). |
| **Host** | Komputer, na którym aktualizujemy Optimę (stacja robocza). Każdy host ma wpis w pliku `config.yaml`. |
| **WinRM** | Wbudowany w Windows sposób na zdalne wykonywanie poleceń PowerShell. Skrypt łączy się z hostami przez WinRM (port 5985). |
| **Wake-on-LAN (WoL)** | Zdalne włączanie wyłączonego komputera „pakietem budzącym”. Skrypt budzi hosty, które są wyłączone. |
| **SFX** | Jeden duży plik `.exe` z instalatorem Optimy, np. `InstalatorComarchERPOptima2027117636.exe`. W środku jest paczka z prawdziwym instalatorem. |
| **Menedżer poświadczeń** | Sejf Windows na loginy i hasła. Skrypt zapisuje w nim login/hasło administratora hostów, więc pytają o nie tylko za pierwszym razem. |

Skrypt pracuje w czterech fazach:

1. **Przygotowanie (host po hoście).** Budzi komputer, loguje się, sprawdza wersję Optimy (jeśli jest już aktualna – pomija host), przygotowuje na hoście folder roboczy, w razie potrzeby instaluje 7-Zip i kopiuje plik instalatora ze sprawdzeniem sumy kontrolnej MD5.
2. **Instalacja (wszystkie hosty równolegle).** Rozpakowuje instalator, ostrzega użytkowników komunikatem na ekranie, zamyka Optimę, uruchamia instalator i pilnuje go, aż skończy.
3. **Podsumowanie.** Pobiera logi z hostów i pokazuje wynik dla każdego komputera.
4. **Końcowe sprawdzenie wersji.** Dla każdego hosta jeszcze raz, w nowej sesji, odczytuje wersję zainstalowaną w folderze Optimy i porównuje z oczekiwaną. To ono decyduje, czy skrypt kończy się sukcesem.

> **Ważne:** podczas aktualizacji **Optima jest zamykana na hostach**. Niezapisana praca użytkowników przepadnie – dlatego skrypt wcześniej wyświetla im ostrzeżenie (domyślnie na 2 minuty). Uruchamiaj skrypt poza godzinami pracy i zrób **kopię zapasową baz danych** przed aktualizacją programu.

---

## 2. Czego potrzebujesz (wymagania)

**Serwer (tu uruchamiasz skrypt):**

- Windows z **PowerShell 5.1** (to standardowy „Windows PowerShell” w Windows 10/11 i Windows Server) – nie potrzebujesz niczego instalować.
- Konto z **uprawnieniami administratora** i PowerShell uruchomiony „jako administrator”.
- Pliki: `autoupdate.ps1`, `functions.psm1` (moduł z funkcjami pomocniczymi, musi leżeć obok skryptu), `config.yaml`, opcjonalnie `setup.ini` – wszystkie w jednym folderze.
- Plik instalatora Optimy (SFX), pobrany od Comarch.
- Paczka MSI programu 7-Zip (potrzebna do rozpakowania instalatora na hostach, jeśli go tam nie ma).
- Sieć: serwer musi „widzieć” hosty na porcie **5985** i (dla budzenia) być w **tej samej podsieci** co hosty.

**Każdy host (stacja z Optimą):**

- Włączone zdalne zarządzanie **WinRM** (krok 4.1).
- Konto **administratora lokalnego**, na które się zalogujesz.
- Dysk **D:** w NTFS (jeśli go nie ma, skrypt użyje `C:`).
- Zainstalowana Optima w standardowym miejscu (`C:\Program Files\Comarch ERP Optima`).
- Dla budzenia: włączone **Wake-on-LAN** w BIOS-ie i w karcie sieciowej (krok 4.4).
- Dla ostrzeżenia użytkowników: Windows w wersji Pro lub wyższej (w wersji Home brakuje polecenia `msg.exe` – wtedy ostrzeżenia nie będzie, a aktualizacja i tak przebiegnie).

> **Dobrze wiedzieć:** na hostach **niczego nie trzeba instalować ręcznie**. Skrypt sam tworzy folder roboczy, instaluje 7-Zip (jeśli go brak) i tymczasowe zadanie Harmonogramu, które po instalacji usuwa.

---

## 3. Przygotowanie serwera

### 3.1. Ułóż pliki w folderach

Przykładowy układ (możesz użyć innych folderów, trzeba wtedy odpowiednio zmienić ścieżki):

```
D:\Scripts\optima_update\
    autoupdate.ps1
    functions.psm1
    config.yaml
    setup.ini            (opcjonalny)
D:\INSTALL\Optima\
    InstalatorComarchERPOptima2027117636.exe
D:\INSTALL\7-zip\
    7z920-x64.msi
```

> **Nazwy pliku instalatora nie zmieniaj!** Skrypt czyta z niej docelową wersję. Nazwa musi kończyć się cyframi w układzie *rok(4) · minor(1) · patch(1) · build*, np. `...2027117636.exe` oznacza wersję **2027.1.1.7636**. Gdy nazwa jest inna, skrypt przerwie pracę z komunikatem `[VER] Nie udało się odczytać docelowej wersji...`.

### 3.2. Otwórz PowerShell jako administrator

Kliknij **Start**, wpisz `PowerShell`, kliknij prawym przyciskiem **Windows PowerShell** i wybierz **Uruchom jako administrator**. (Uprawnienia administratora są potrzebne, bo skrypt dopisuje podsieć do listy zaufanych hostów WinRM – patrz krok 3.4.)

### 3.3. Odblokuj skrypt i zezwól na jego uruchomienie

Pliki pobrane z internetu lub z innego komputera Windows blokuje. Wpisz:

```powershell
cd D:\Scripts\optima_update
Unblock-File .\autoupdate.ps1, .\functions.psm1, .\config.yaml
Set-ExecutionPolicy -Scope Process -ExecutionPolicy RemoteSigned
```

Ostatnia komenda działa **tylko w tym oknie** PowerShell (po jego zamknięciu wszystko wraca do normy). Jeśli mimo to zobaczysz błąd „wykonywanie skryptów jest wyłączone”, użyj `-ExecutionPolicy Bypass`.

### 3.4. Upewnij się, że działa usługa WinRM (klient)

```powershell
Get-Service WinRM
```

Jeśli stan to `Stopped`, uruchom: `Start-Service WinRM`. (Na Windows Server usługa działa domyślnie.) Skrypt sam dopisze do listy **TrustedHosts** wzorzec z `trusted_hosts_pattern` (np. `192.168.1.*`) – dzięki temu możesz łączyć się z hostami po adresach IP.

---

## 4. Przygotowanie hostów (stacji roboczych)

Te kroki wykonujesz **raz na każdym hoście** (przy komputerze albo zdalnie), w PowerShellu uruchomionym jako administrator.

### 4.1. Włącz WinRM

```powershell
Enable-PSRemoting -Force -SkipNetworkProfileCheck
```

Polecenie uruchamia usługę WinRM, ustawia ją na start automatyczny i otwiera port **5985** w zaporze Windows. Parametr `-SkipNetworkProfileCheck` pozwala to zrobić, nawet gdy sieć jest oznaczona jako „publiczna”.

### 4.2. Konto administratora

Skrypt loguje się na hosty kontem **administratora lokalnego** (to samo konto może być na wszystkich hostach – wtedy podasz je tylko raz). Login wpisuj w formie `NAZWA_KOMPUTERA\admin` albo `.\admin` (dla konta lokalnego), a w domenie `DOMENA\uzytkownik`.

### 4.3. Komputery w grupie roboczej (bez domeny)

Jeśli hosty **nie należą do domeny** i logujesz się na konto lokalne, które nie jest wbudowanym kontem „Administrator”, Windows domyślnie obcina mu uprawnienia przy zdalnym logowaniu. Wtedy na hoście wykonaj:

```powershell
New-ItemProperty -Path HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\System `
  -Name LocalAccountTokenFilterPolicy -Value 1 -PropertyType DWord -Force
```

> To zmiana zabezpieczeń (pozwala zdalnie używać pełnych uprawnień konta lokalnego). Rób ją tylko w zaufanej sieci i tylko wtedy, gdy logowanie kończy się błędem „Odmowa dostępu”.

### 4.4. Wake-on-LAN (tylko jeśli chcesz budzić wyłączone komputery)

1. W **BIOS/UEFI** hosta włącz opcję w rodzaju *Wake on LAN* / *Power On by PCI-E*.
2. W Windows: **Menedżer urządzeń → Karty sieciowe → (twoja karta) → Właściwości → Zarządzanie energią** i zaznacz *Zezwalaj temu urządzeniu na wybudzanie komputera* oraz *Zezwalaj tylko pakietowi Magic Packet na wybudzenie komputera*.
3. Zapisz **adres MAC** karty (w PowerShellu na hoście: `Get-NetAdapter` – kolumna *MacAddress*). Wpiszesz go do `config.yaml`.

### 4.5. Sprawdź połączenie z serwera

Na **serwerze** (PowerShell jako administrator) wpisz, podstawiając adres hosta:

```powershell
Test-NetConnection 192.168.1.125 -Port 5985
```

W wyniku musi być linia `TcpTestSucceeded : True`. Jeśli jest `False` – sprawdź zaporę na hoście, czy host jest włączony i czy WinRM działa (krok 4.1).

---

## 5. Konfiguracja – plik `config.yaml`

Cała konfiguracja jest w pliku [config.yaml](config.yaml) obok skryptu. Otwórz go w zwykłym edytorze (Notatnik, VS Code). Zasady zapisu:

- Wartości w formie `klucz: wartość`. Linie zaczynające się od `#` to komentarze.
- **Ścieżki i teksty ze znakami specjalnymi ujmuj w pojedyncze apostrofy**, np. `'D:\INSTALL\7-zip\7z920-x64.msi'`.
- Wcięcia rób **spacjami** (tabulatory są zabronione).
- **Nie wpisuj tu haseł ani tokenów.** Hasła trafiają wyłącznie do Menedżera poświadczeń Windows.
- Błędny klucz lub literówka zatrzyma skrypt **zanim cokolwiek zrobi** na hostach.

### 5.1. Ustawienia

| Klucz | Co oznacza | Przykład |
|---|---|---|
| `target_folder_name` | Nazwa folderu roboczego tworzonego **na hoście** (na `D:\` lub `C:\`). Folder jest dedykowany skryptowi – jego zawartość bywa czyszczona. | `'optima_update'` |
| `bootstrapper_file_name` | Nazwa właściwego instalatora wewnątrz rozpakowanego SFX. Zwykle nie zmieniasz. | `'InstalatorComarchERPOptima.exe'` |
| `setup_ini` | *(opcjonalne)* Plik `setup.ini` sterujący instalacją nienadzorowaną (opis kluczy: biuletyn Comarch OPT059). Brak pliku = instalacja bez niego. | `'setup.ini'` |
| `installer_extra_args` | Dodatkowe parametry instalatora. Dla aktualizacji sprawdzone: `MODIFY=FALSE` i `INSTALLTYPE=Upgrade`. Bez spacji w wartościach. | `['MODIFY=FALSE', 'INSTALLTYPE=Upgrade']` |
| `installer_run_as` | *(opcjonalne)* Konto, na którym działa instalator: `'user'` (konto admina użyte do logowania, **domyślne**) albo `'system'` (konto systemowe). Zmieniaj tylko, gdy `'user'` nie działa. | `'user'` |
| `install_timeout_seconds` | Maksymalny czas instalacji na jednym hoście, w sekundach. Pełna aktualizacja trwa zwykle 12–21 minut, więc zostaw zapas. | `3600` |
| `optima_exe_path` | Pełna ścieżka do programu Optima na hostach – służy do sprawdzania wersji przed i po. Ścieżka musi prowadzić do folderu z „Optima” w nazwie. | `'C:\Program Files\Comarch ERP Optima\Comarch OPT!MA.exe'` |
| `close_optima_warning_seconds` | Na ile sekund przed zamknięciem Optimy wyświetlić użytkownikom ostrzeżenie. `0` = zamknij bez ostrzeżenia. | `120` |
| `close_optima_warning_message` | Treść ostrzeżenia (wymagana, jeśli powyżej jest więcej niż 0). | `'Za 2 minuty Comarch ERP Optima zostanie zamknięta...'` |
| `seven_zip_msi_source` | Ścieżka **na serwerze** do paczki MSI 7-Zip. | `'D:\INSTALL\7-zip\7z920-x64.msi'` |
| `credential_target` | Nazwa wpisu w Menedżerze poświadczeń Windows z loginem/hasłem do hostów (domyślna dla wszystkich). | `'optima_upgrade'` |
| `winrm_port` | Port WinRM: `5985` (HTTP) lub `5986` (HTTPS – wymaga certyfikatu ważnego dla nazwy hosta). | `5985` |
| `poll_interval_seconds` | Co ile sekund sprawdzać, czy wybudzony host już odpowiada. | `5` |
| `max_retries` | Ile razy sprawdzać. Czas oczekiwania na wybudzenie = ta liczba × odstęp. | `3` |
| `broadcast_address` | Adres rozgłoszeniowy podsieci, na który idzie pakiet budzący (dla `192.168.1.0/24` to `192.168.1.255`). | `'192.168.1.255'` |
| `trusted_hosts_pattern` | Wzorzec adresów dopisywany do zaufanych hostów WinRM na serwerze. | `'192.168.1.*'` |
| `local_log_dir` | Folder **na serwerze** na pobrane logi. Ścieżka względna liczy się od folderu z `config.yaml`. | `'logs'` |
| `hosts` | Lista hostów – patrz niżej. | |

> **Wskazówka o budzeniu:** z ustawieniami `poll_interval_seconds: 5` i `max_retries: 3` skrypt czeka na wybudzony komputer tylko **15 sekund**. Wolne komputery potrzebują zwykle 1–2 minut, więc dla nich ustaw np. `poll_interval_seconds: 10` i `max_retries: 12` (2 minuty).

### 5.2. Lista hostów

Każdy host to blok z `-` na początku:

```yaml
hosts:
  - name: '192.168.1.125'        # adres IP lub nazwa komputera
    mac: 'AA-BB-CC-00-11-22'      # adres MAC karty sieciowej (do Wake-on-LAN)
  - name: '192.168.1.123'
    mac: 'AA:BB:CC:00:11:33'
    cred_target: 'optima_upgrade_123'   # (opcjonalnie) inny login/hasło dla tego hosta
```

- `name` i `mac` są **wymagane**. MAC możesz zapisać z dwukropkami albo myślnikami.
- `cred_target` jest **opcjonalny** – podaj go tylko wtedy, gdy ten host ma inne hasło niż pozostałe. Dla pozostałych użyty będzie wpis z `credential_target`.
- Ten sam host nie może wystąpić dwa razy.

---

## 6. Pierwsze uruchomienie – test na jednym hoście

**Nigdy nie zaczynaj od wszystkich hostów.** Zrób kopię konfiguracji tylko z jednym komputerem i sprawdź, że wszystko działa.

### Krok 1 – kopia konfiguracji

W folderze ze skryptem skopiuj `config.yaml` do `config_test.yaml` i w sekcji `hosts` zostaw **jeden** host (taki, na którym wiesz, że nikt akurat nie pracuje).

### Krok 2 – uruchomienie

W PowerShellu (administrator), w folderze ze skryptem:

```powershell
.\autoupdate.ps1 -SourceExe "D:\INSTALL\Optima\InstalatorComarchERPOptima2027117636.exe" -ConfigPath .\config_test.yaml
```

- `-SourceExe` – ścieżka do pliku instalatora (SFX) na serwerze. To jedyny parametr obowiązkowy.
- `-ConfigPath` – wskazuje plik konfiguracyjny. Bez niego skrypt użyje `config.yaml` z własnego folderu.

### Krok 3 – podaj hasło (tylko za pierwszym razem)

Jeśli w Menedżerze poświadczeń nie ma jeszcze wpisu, pojawi się okno **„Poświadczenia”**. Wpisz login administratora hosta (np. `.\admin`) i hasło. Skrypt zapisze je pod nazwą z `credential_target` i następnym razem nie zapyta. Jeśli hasło przestanie pasować, skrypt sam poprosi o nowe i je zaktualizuje.

> Poświadczenia są zapisane **dla zalogowanego użytkownika Windows na serwerze** – skrypt uruchamiaj zawsze z tego samego konta, inaczej zapyta ponownie.

### Krok 4 – obserwuj przebieg

Skrypt wypisuje, co robi. Podczas instalacji (kilkanaście minut) pokazuje **kropkę co 5 sekund**, a co minutę linię ze statusem – to znaczy, że wszystko żyje:

```
Czekam na zakończenie wszystkich jobów instalacji (kropka co 5 s, linia statusu co minutę)...
  ............ 00:01:00 w toku: 192.168.1.125
  ............ 00:02:00 w toku: 192.168.1.125
  .....
  [DONE] 192.168.1.125 job zakończony po 00:15:13 (Completed)
```

**Nie zamykaj okna i nie przerywaj skryptu (Ctrl+C) w trakcie instalacji.** Instalator na hoście może pracować dalej niezależnie od skryptu; po przerwaniu musiałbyś ręcznie sprawdzić stan komputera.

### Krok 5 – sprawdź wynik

Na końcu zobaczysz podsumowanie i **końcowe sprawdzenie wersji** (patrz rozdział 7). Jeśli host ma status `OK`, test się udał. Dopiero wtedy uruchom skrypt dla wszystkich hostów:

```powershell
.\autoupdate.ps1 -SourceExe "D:\INSTALL\Optima\InstalatorComarchERPOptima2027117636.exe"
```

### Opcja: szybsze kopiowanie przez udział sieciowy (NAS)

Kopiowanie dużego pliku przez WinRM bywa wolne. Jeśli masz udział sieciowy, z którego hosty mogą czytać, podaj go jako drugi parametr:

```powershell
.\autoupdate.ps1 -SourceExe "D:\INSTALL\Optima\InstalatorComarchERPOptima2027117636.exe" `
                 -FastNetworkPath "\\nas\install\optima"
```

Skrypt skopiuje plik na udział, a hosty pobiorą go stamtąd same. Hosty czytają udział **własną tożsamością** – jeśli nie mają do niego dostępu, skrypt wyświetli ostrzeżenie `[PULL]` i **automatycznie** wyśle plik przez WinRM (nic nie trzeba robić).

---

## 7. Jak czytać wynik

### 7.1. Znaczniki w komunikatach

| Znacznik | Znaczenie |
|---|---|
| `[CONFIG]` | Wczytanie konfiguracji, ustawienia WinRM na serwerze |
| `[HASH]`, `[FAST]`, `[MODE]` | Suma kontrolna pliku, kopiowanie na NAS, wybrany tryb przesyłania |
| `[CRED]` | Poświadczenia z Menedżera poświadczeń |
| `[WOL]`, `[WAIT]`, `[UP]` | Budzenie hosta i czekanie, aż się zgłosi |
| `[AUTH]` | Logowanie przez WinRM |
| `[PWR]` | Proces „podtrzymujący” host, żeby nie zasnął w trakcie pracy |
| `[VER]` | Sprawdzanie wersji Optimy |
| `[SKIP]` | Host pominięty (np. ma już aktualną wersję albo trwa na nim inna instalacja) |
| `[7Z]`, `[COPY]`, `[PULL]` | Przygotowanie 7-Zip i przesyłanie instalatora |
| `[JOB]`, `[DONE]` | Uruchomienie i zakończenie instalacji na hoście |
| `[LOG]`, `[MSI-NOSOURCE]` | Pobranie logu, lista produktów MSI bez folderu źródłowego (informacyjnie) |
| `[REBOOT]` | Instalator prosi o restart komputera (kod 3010) – **skrypt sam nie restartuje hostów** |
| `[VERIFY]` | Końcowe sprawdzenie wersji |

Kolory: **zielony** – wszystko w porządku, **żółty** – uwaga, **czerwony** – problem.

### 7.2. Podsumowanie hosta

```
[192.168.1.125] Kod wyjścia: 0 | Wersja: 2027.1.1.7636 | Zgodna: True | Job: 00:15:13 | Instalator: 00:11:46 (jako user)
  [LOG] Zapisano pełny log w: D:\Scripts\optima_update\logs\192.168.1.125_optima_msi.log
  --- Koniec logu ---
MSI: MainEngineThread zwrócił 0 (0 = sukces, 3010 = wymagany restart).
```

- **Kod wyjścia** instalatora InstallAware bywa mylący (0 zwraca nawet wtedy, gdy nic nie zainstalował) – dlatego decyduje **zgodność wersji** (`Zgodna: True`).
- **Job** – całkowity czas pracy na hoście, **Instalator** – sam czas instalacji.
- `MainEngineThread zwrócił 0` w logu oznacza, że instalacja MSI zakończyła się sukcesem.

### 7.3. Końcowe sprawdzenie wersji (na samym końcu)

```
================ KOŃCOWE SPRAWDZENIE WERSJI (C:\...\Comarch OPT!MA.exe, oczekiwana >= 2027.1.1.7636) ================
  192.168.1.125     2027.1.1.7636    OK
  192.168.1.124     2027.1.1.7636    OK
  192.168.1.121     -                NIE ZAINSTALOWANO (błąd lub pominięty na etapie przygotowania, patrz wyżej)
```

| Status | Co zrobić |
|---|---|
| `OK` | Wersja w folderze Optimy jest taka, jak trzeba. |
| `OK (już aktualny, nie instalowano w tym przebiegu)` | Host miał już właściwą wersję – nic nie robiono. |
| `ZŁA WERSJA` | Instalacja nie zmieniła wersji. Otwórz log hosta z folderu `logs` (rozdział 9). |
| `NIE ZWERYFIKOWANO: ...` | Nie udało się połączyć z hostem, by odczytać wersję (np. restart komputera). Sprawdź ręcznie lub uruchom skrypt ponownie. |
| `NIE ZAINSTALOWANO ...` | Host odpadł jeszcze w przygotowaniu (np. nie obudził się, złe hasło, trwa inna instalacja). Przyczyna jest w komunikatach wyżej. |

### 7.4. Kod wyjścia skryptu

- **0** – wszystkie hosty mają właściwą wersję.
- **1** – przynajmniej jeden host nie został zaktualizowany lub nie dało się go zweryfikować (komunikat: *„host(ów) nie zaktualizowano lub nie zweryfikowano”*).

---

## 8. Co skrypt robi na hostach (dla spokoju ducha)

- Tworzy folder roboczy `D:\optima_update` (lub `C:\optima_update`) i **ogranicza do niego dostęp** wyłącznie do kont SYSTEM i Administratorzy.
- Kopiuje tam instalator, rozpakowuje go w podfolderze `extracted` i zapisuje logi.
- W razie potrzeby instaluje **7-Zip** z paczki MSI.
- Wyświetla użytkownikom komunikat (`msg.exe`) i **zamyka procesy Optimy**.
- Na czas instalacji tworzy jednorazowe zadanie Harmonogramu `OptimaAutoupdate-...` i zaraz po instalacji je usuwa.
- Uruchamia na hoście niewidoczny proces „podtrzymujący”, żeby komputer nie zasnął, i na końcu go zatrzymuje.
- **Nie restartuje** komputera i nie dotyka niczego poza powyższym.

Na serwerze skrypt dopisuje do listy TrustedHosts wzorzec z `trusted_hosts_pattern` i zapisuje poświadczenia w Menedżerze poświadczeń.

---

## 9. Gdzie są logi

Na **serwerze**, w folderze `logs` obok `config.yaml` (czyli np. `D:\Scripts\optima_update\logs`):

| Plik | Zawartość |
|---|---|
| `<host>_optima_msi.log` | Pełny log instalatora z hosta (to ten, który otwierasz przy problemach). |
| `<host>_msi_nosource.txt` | Lista programów MSI bez folderu źródłowego. Informacja pomocnicza, zwykle niegroźna. |

Na **hoście**, w folderze roboczym: `optima_msi.log` (log instalatora) i `7zip_msi.log` (jeśli instalowany był 7-Zip).

> **Uwaga na poufność:** log instalatora zawiera zrzut zmiennych InstallAware. Jeśli używasz `setup.ini` z hasłem (np. do SQL), może się ono znaleźć w logu. Nie wysyłaj takich logów poza firmę bez sprawdzenia.

---

## 10. Rozwiązywanie problemów

| Objaw / komunikat | Przyczyna i rozwiązanie |
|---|---|
| Błąd o wyłączonym wykonywaniu skryptów | Wykonaj krok 3.3 (`Set-ExecutionPolicy -Scope Process ...`). |
| Błąd `Import-Module` / `functions.psm1` | Plik `functions.psm1` nie leży obok `autoupdate.ps1` albo jest zablokowany. Skopiuj go do folderu skryptu i wykonaj krok 3.3. |
| `Nie znaleziono pliku konfiguracyjnego` | Uruchamiasz skrypt z innego folderu. Wejdź do folderu ze skryptem albo podaj `-ConfigPath`. |
| `Nieprawidłowa konfiguracja ... nieznany klucz '...'` | Literówka w kluczu w `config.yaml`. Komunikat podaje numer linii lub nazwę klucza. |
| `... niezamknięty apostrof`, `tabulatory są niedozwolone` | Błąd formatu YAML: popraw apostrofy lub zamień tabulatory na spacje. |
| `[VER] Nie udało się odczytać docelowej wersji ...` | Zmieniona nazwa pliku instalatora. Przywróć oryginalną (krok 3.1). |
| `Get-Item WSMan:...` nie działa na serwerze | Usługa WinRM stoi. `Start-Service WinRM` (krok 3.4). |
| `[WOL] ...` i `[TIMEOUT] Host ... nie otworzył WinRM` | Host się nie obudził lub budzi się wolniej niż limit. Sprawdź: WoL w BIOS i w karcie (4.4), poprawny MAC, `broadcast_address`, a potem zwiększ `max_retries` (patrz wskazówka w 5.1). Komputery za routerem lub przez Wi-Fi zwykle nie da się obudzić. |
| Port 5985 niedostępny | Na hoście: `Enable-PSRemoting -Force -SkipNetworkProfileCheck` (4.1), sprawdź zaporę i adres IP. |
| `[AUTH] Uwierzytelnienie ... nie powiodło się` | Złe hasło – skrypt poprosi o nowe. Przy braku domeny rozważ krok 4.3. Login podawaj jako `.\admin` lub `KOMPUTER\admin`. |
| `[SKIP] Na ... trwa już inna instalacja` | Na hoście działa inny instalator lub Windows Update. Poczekaj i uruchom skrypt ponownie. |
| `[7Z] ... lokalny plik MSI ... jest niedostępny` | Błędna ścieżka `seven_zip_msi_source` albo brak pliku na serwerze. |
| `[PULL] Pobranie z NAS nie powiodło się` | Host nie ma dostępu do udziału. To tylko ostrzeżenie – skrypt wyśle plik przez WinRM. |
| `INSTALLAWARE: sekcja <myah> jest pusta ... nic nie zainstalowano` | Instalator zakończył się, zanim zaczął instalować. Ustaw w `config.yaml` `installer_run_as: 'system'` i spróbuj ponownie. |
| `OSTRZEŻENIE: wynik zadania harmonogramu 0x8...` | Zadanie Harmonogramu nie mogło się zalogować (brak prawa „Log on as a batch job”, po polsku zwykle „Zaloguj się jako zadanie wsadowe”, dla konta). Ustaw `installer_run_as: 'system'`. |
| `TIMEOUT: instalator nadal działa po ... s` | Instalacja trwała dłużej niż `install_timeout_seconds` albo utknęła na ukrytym oknie. Sprawdź listę `MsiInstaller` w podsumowaniu i log; w razie potrzeby zwiększ limit. |
| `ZŁA WERSJA` mimo kodu 0 | Instalacja się nie wykonała. Przeczytaj `logs\<host>_optima_msi.log` – szukaj błędów i sprawdź, czy `<myah>` w logu nie jest puste. |
| `[REBOOT] Instalator zażądał restartu (3010)` | Zrestartuj host (skrypt tego nie robi). Przy końcowym sprawdzeniu może pojawić się `NIE ZWERYFIKOWANO` – to normalne, jeśli host akurat się restartuje; uruchom skrypt ponownie. |
| Krzaczki zamiast polskich liter | Użyj **Windows Terminal** lub okna PowerShell z czcionką Consolas. Skrypt jest zapisany w UTF-8 z BOM – nie zapisuj go w innym kodowaniu. |

**Nie wiesz, co się stało?** Otwórz `logs\<host>_optima_msi.log` (np. w Notatniku) i przewiń na koniec: pełny sukces kończy się wierszem `MainEngineThread is returning 0`.

---

## 11. Najczęstsze pytania

**Czy mogę uruchomić skrypt ponownie po błędzie?**
Tak. Hosty, które mają już właściwą wersję, są pomijane, więc ponowne uruchomienie jest bezpieczne.

**Jak dodać nowy komputer?**
Dopisz blok w sekcji `hosts` w `config.yaml` (nazwa lub IP + MAC), a na hoście wykonaj kroki z rozdziału 4.

**Jak zaktualizować do nowszej wersji Optimy?**
Pobierz nowy plik SFX (bez zmiany jego nazwy), umieść go na serwerze i uruchom skrypt z nową ścieżką `-SourceExe`. Poprzednie instalatory w folderze roboczym hostów skrypt sam usunie.

**Jak zaktualizować tylko wybrane komputery?**
Zrób osobny plik konfiguracyjny (np. `config_dzial_ksiegowosci.yaml`) z wybranymi hostami i uruchom z `-ConfigPath`.

**Jak zmienić lub usunąć zapisane hasło?**
Otwórz **Panel sterowania → Menedżer poświadczeń → Poświadczenia systemu Windows → Poświadczenia ogólne** i znajdź wpis o nazwie z `credential_target` (domyślnie `optima_upgrade`). Możesz go tam edytować lub usunąć – skrypt zapyta o hasło przy najbliższym uruchomieniu. Pamiętaj, że wpis jest widoczny tylko dla użytkownika, który go zapisał.

**Czy skrypt zrobi kopię zapasową baz danych?**
Nie. Zrób ją samodzielnie przed aktualizacją.

---

## 12. Ograniczenia i status sprawdzenia

- Skrypt jest przeznaczony dla programu Comarch ERP Optima instalowanego przez **bootstrapper InstallAware** (`InstalatorComarchERPOptima.exe`). Instalator musi dać się uruchomić w trybie cichym (`/s`).
- Skrypt jest przygotowany głównie do **aktualizacji** istniejących instalacji. Przy świeżej instalacji bez `setup.ini` (klucze: biuletyn Comarch OPT059) instalator może nie wybrać żadnych modułów.
- Instalacja przez zadanie Harmonogramu na koncie `user` została sprawdzona na trzech hostach (aktualizacja do 2027.1.1.7636 zakończona powodzeniem). **Końcowe sprawdzenie wersji (faza 4), wskaźnik postępu z kropkami i polskie komunikaty dodano już po tym teście** – pierwszy przebieg po aktualizacji skryptu potraktuj jako test na jednym hoście.
- Skrypt nie restartuje hostów i nie robi kopii zapasowych.
- Pliki `autoupdate.ps1`, `functions.psm1` i `config.yaml` mają kodowanie **UTF-8** (skrypt i moduł z BOM). Edytując je, zachowaj to kodowanie.

---

## 13. Licencja

Skrypt `autoupdate.ps1`, przykładowy plik konfiguracyjny i ta dokumentacja są udostępniane na **licencji MIT**. Pełny, wiążący tekst znajduje się w pliku [LICENSE](LICENSE).

W skrócie: możesz swobodnie używać, kopiować, modyfikować i rozpowszechniać to oprogramowanie, także komercyjnie, pod warunkiem zachowania informacji o prawach autorskich i treści licencji. Oprogramowanie jest dostarczane „tak jak jest”, **bez jakiejkolwiek gwarancji** – autor nie odpowiada za szkody wynikające z jego użycia. Przed użyciem na wielu komputerach sprawdź je na jednym (rozdział 6).

Licencja dotyczy wyłącznie tego narzędzia. Comarch ERP Optima i jej instalator są własnością firmy Comarch i podlegają jej warunkom. Narzędzie jest nieoficjalne i nie jest związane z firmą Comarch.
