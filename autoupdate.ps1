# autoupdate.ps1 - zdalna, równoległa aktualizacja Comarch ERP Optima przez WinRM
# Copyright (c) 2026 Jakub Stępień
# Licencja: MIT (pełny tekst w pliku LICENSE) | SPDX-License-Identifier: MIT
# Oprogramowanie jest dostarczane "tak jak jest", bez żadnej gwarancji (patrz LICENSE).

param (
    [Parameter(Mandatory = $true, Position = 0)]
    [string]$SourceExe,

    [Parameter(Mandatory = $false, Position = 1)]
    [string]$FastNetworkPath,

    # Plik konfiguracyjny (patrz config.yaml obok tego skryptu)
    [Parameter(Mandatory = $false)]
    [string]$ConfigPath = (Join-Path -Path $PSScriptRoot -ChildPath "config.yaml")
)

# ================= KONFIGURACJA (config.yaml) =================
# Minimalny czytnik YAML dla podzbioru opisanego w config.yaml (Windows PowerShell 5.1 nie ma obsługi
# YAML, a hosty/stacje robocze nie powinny wymagać dodatkowych modułów). Wszystko inne jest odrzucane.
function Remove-YamlComment {
    param ([string]$Line)
    $Quote = $null
    for ($i = 0; $i -lt $Line.Length; $i++) {
        $Ch = $Line[$i]
        if ($Quote) {
            if ($Ch -eq $Quote) { $Quote = $null }
        }
        elseif ($Ch -eq "'" -or $Ch -eq '"') {
            $Quote = $Ch
        }
        elseif ($Ch -eq '#' -and ($i -eq 0 -or [char]::IsWhiteSpace($Line[$i - 1]))) {
            return $Line.Substring(0, $i)
        }
    }
    return $Line
}

function ConvertFrom-YamlScalar {
    param ([string]$Text, [int]$LineNo)
    $T = $Text.Trim()
    if ($T -eq '' -or $T -eq '~' -or $T -eq 'null') { return $null }
    if ($T.StartsWith("'")) {
        if ($T.Length -lt 2 -or -not $T.EndsWith("'")) { throw "config.yaml linia ${LineNo}: niezamknięty apostrof: $T" }
        return $T.Substring(1, $T.Length - 2).Replace("''", "'")
    }
    if ($T.StartsWith('"')) {
        if ($T.Length -lt 2 -or -not $T.EndsWith('"')) { throw "config.yaml linia ${LineNo}: niezamknięty cudzysłów: $T" }
        $Inner = $T.Substring(1, $T.Length - 2)
        if ($Inner.Contains('\')) { throw "config.yaml linia ${LineNo}: dla wartości z odwrotnym ukośnikiem użyj apostrofów: $T" }
        return $Inner
    }
    return $T
}

function ConvertFrom-SimpleYaml {
    param ([string[]]$Lines)
    $Root = [ordered]@{}
    $ListKey = $null
    $CurrentItem = $null
    $LineNo = 0
    $KeyPattern = '^([A-Za-z_][A-Za-z0-9_]*)\s*:(?:\s+(.*))?$'
    foreach ($Raw in $Lines) {
        $LineNo++
        if ($Raw.Contains("`t")) { throw "config.yaml linia ${LineNo}: tabulatory są niedozwolone, użyj spacji." }
        $Line = (Remove-YamlComment -Line $Raw).TrimEnd()
        if ($Line.Trim() -eq '') { continue }
        $Indent = $Line.Length - $Line.TrimStart().Length
        $Text = $Line.Trim()

        if ($Indent -eq 0) {
            if ($Text -notmatch $KeyPattern) { throw "config.yaml linia ${LineNo}: oczekiwano 'klucz: wartość': $Text" }
            $Key = $Matches[1]
            $Value = "$($Matches[2])".Trim()
            if ($Root.Contains($Key)) { throw "config.yaml linia ${LineNo}: zduplikowany klucz '$Key'." }
            $CurrentItem = $null
            if ($Value -eq '') {
                $Root[$Key] = New-Object System.Collections.ArrayList
                $ListKey = $Key
            }
            elseif ($Value.StartsWith('[')) {
                if (-not $Value.EndsWith(']')) { throw "config.yaml linia ${LineNo}: niezamknięta lista w nawiasach kwadratowych." }
                $List = New-Object System.Collections.ArrayList
                $Body = $Value.Substring(1, $Value.Length - 2).Trim()
                if ($Body -ne '') {
                    foreach ($Part in ($Body -split ',')) { [void]$List.Add((ConvertFrom-YamlScalar -Text $Part -LineNo $LineNo)) }
                }
                $Root[$Key] = $List
                $ListKey = $null
            }
            else {
                $Root[$Key] = ConvertFrom-YamlScalar -Text $Value -LineNo $LineNo
                $ListKey = $null
            }
            continue
        }

        if (-not $ListKey) { throw "config.yaml linia ${LineNo}: nieoczekiwane wcięcie: $Text" }
        if ($Text -match '^-(?:\s+(.*))?$') {
            $ItemText = "$($Matches[1])".Trim()
            if ($ItemText -match $KeyPattern) {
                $ItemKey = $Matches[1]
                $ItemValue = "$($Matches[2])"
                $CurrentItem = [ordered]@{}
                $CurrentItem[$ItemKey] = ConvertFrom-YamlScalar -Text $ItemValue -LineNo $LineNo
                [void]$Root[$ListKey].Add($CurrentItem)
            }
            else {
                $CurrentItem = $null
                [void]$Root[$ListKey].Add((ConvertFrom-YamlScalar -Text $ItemText -LineNo $LineNo))
            }
            continue
        }
        if ($CurrentItem -and $Text -match $KeyPattern) {
            $ItemKey = $Matches[1]
            $ItemValue = "$($Matches[2])"
            if ($CurrentItem.Contains($ItemKey)) { throw "config.yaml linia ${LineNo}: zduplikowany klucz '$ItemKey' w elemencie listy." }
            $CurrentItem[$ItemKey] = ConvertFrom-YamlScalar -Text $ItemValue -LineNo $LineNo
            continue
        }
        throw "config.yaml linia ${LineNo}: nieobsługiwana składnia: $Text"
    }
    return $Root
}

if (-not (Test-Path -LiteralPath $ConfigPath -PathType Leaf)) {
    Write-Error "Nie znaleziono pliku konfiguracyjnego: $ConfigPath"
    exit 1
}
$ConfigPath = (Resolve-Path -LiteralPath $ConfigPath).Path
$ConfigDir = Split-Path -Path $ConfigPath -Parent
try {
    $Config = ConvertFrom-SimpleYaml -Lines (Get-Content -LiteralPath $ConfigPath -Encoding UTF8)
}
catch {
    Write-Error "Nieprawidłowa konfiguracja ($ConfigPath): $($_.Exception.Message)"
    exit 1
}

function Get-ConfigValue {
    param ([string]$Name, [ValidateSet("String", "Int", "Count", "Path", "List")][string]$Type = "String", [switch]$Optional)
    # Zwykłe przypisanie: "$x = if (...) { $list }" rozwinęłoby listę (1 element -> skalar, 0 -> $null)
    $Value = $null
    if ($Config.Contains($Name)) { $Value = $Config[$Name] }
    if ($Type -eq "List") {
        if ($null -eq $Value) {
            if ($Optional) { return , @() }
            throw "brak wymaganego klucza '$Name'"
        }
        if ($Value -isnot [System.Collections.IList]) { throw "'$Name' musi być listą" }
        return , @($Value | Where-Object { $null -ne $_ })
    }
    # "key:" bez niczego po dwukropku jest wczytywane jako pusta lista; dla kluczy skalarnych traktujemy to jako "nie ustawiono"
    if ($Value -is [System.Collections.IList] -and $Value.Count -eq 0) { $Value = $null }
    if ($null -eq $Value -or "$Value" -eq "") {
        if ($Optional) { return $null }
        throw "brak wymaganego klucza '$Name'"
    }
    if ($Value -is [System.Collections.IList]) { throw "'$Name' musi być pojedynczą wartością, a nie listą" }
    switch ($Type) {
        "Int" {
            $Number = 0
            if (-not [int]::TryParse([string]$Value, [ref]$Number) -or $Number -le 0) { throw "'$Name' musi być dodatnią liczbą całkowitą (podano '$Value')" }
            return $Number
        }
        "Count" {
            $Number = 0
            if (-not [int]::TryParse([string]$Value, [ref]$Number) -or $Number -lt 0) { throw "'$Name' musi być równe 0 lub dodatnią liczbą całkowitą (podano '$Value')" }
            return $Number
        }
        "Path" {
            if ([System.IO.Path]::IsPathRooted($Value)) { return [string]$Value }
            return (Join-Path -Path $ConfigDir -ChildPath $Value)
        }
        default { return [string]$Value }
    }
}

try {
    $TargetFolderName = Get-ConfigValue -Name "target_folder_name"
    $BootstrapperFileName = Get-ConfigValue -Name "bootstrapper_file_name"
    $SetupIniSource = Get-ConfigValue -Name "setup_ini" -Type Path -Optional
    $InstallerExtraArgs = Get-ConfigValue -Name "installer_extra_args" -Type List
    $InstallTimeoutSeconds = Get-ConfigValue -Name "install_timeout_seconds" -Type Int
    $OptimaExePath = Get-ConfigValue -Name "optima_exe_path"
    $SevenZipMsiSource = Get-ConfigValue -Name "seven_zip_msi_source" -Type Path
    $CredentialTarget = Get-ConfigValue -Name "credential_target"
    $WinRmPort = Get-ConfigValue -Name "winrm_port" -Type Int
    $PollIntervalSeconds = Get-ConfigValue -Name "poll_interval_seconds" -Type Int
    $MaxRetries = Get-ConfigValue -Name "max_retries" -Type Int
    $BroadcastAddress = Get-ConfigValue -Name "broadcast_address"
    $TrustedHostsPattern = Get-ConfigValue -Name "trusted_hosts_pattern"
    $LocalLogDir = Get-ConfigValue -Name "local_log_dir" -Type Path
    $CloseWarningSeconds = Get-ConfigValue -Name "close_optima_warning_seconds" -Type Count
    $CloseWarningMessage = Get-ConfigValue -Name "close_optima_warning_message" -Optional
    $InstallerRunAs = Get-ConfigValue -Name "installer_run_as" -Optional
    if (-not $InstallerRunAs) { $InstallerRunAs = "user" }
    if ($InstallerRunAs -notin @("user", "system")) { throw "installer_run_as musi mieć wartość 'user' lub 'system' (podano '$InstallerRunAs')" }
    if ($CloseWarningSeconds -gt 0 -and -not $CloseWarningMessage) { throw "close_optima_warning_message jest wymagany, gdy close_optima_warning_seconds > 0" }
    if ($WinRmPort -notin @(5985, 5986)) { throw "winrm_port musi mieć wartość 5985 (HTTP) lub 5986 (HTTPS)" }

    foreach ($Arg in $InstallerExtraArgs) {
        if ([string]$Arg -match '\s') { throw "installer_extra_args: wartość '$Arg' nie może zawierać spacji" }
    }
    $KnownKeys = @("target_folder_name", "bootstrapper_file_name", "setup_ini", "installer_extra_args",
        "install_timeout_seconds", "optima_exe_path", "seven_zip_msi_source", "credential_target", "winrm_port",
        "poll_interval_seconds", "max_retries", "broadcast_address", "trusted_hosts_pattern", "local_log_dir",
        "close_optima_warning_seconds", "close_optima_warning_message", "installer_run_as", "hosts")
    foreach ($Key in @($Config.Keys)) {
        if ($Key -notin $KnownKeys) { throw "nieznany klucz '$Key' (literówka?)" }
    }
    $ParsedIp = $null
    if (-not [System.Net.IPAddress]::TryParse($BroadcastAddress, [ref]$ParsedIp)) { throw "broadcast_address nie jest adresem IP: '$BroadcastAddress'" }
    # Folder zdalny jest dedykowany temu skryptowi: jego uprawnienia są resetowane, a zawartość usuwana
    if ($TargetFolderName -notmatch '^[A-Za-z0-9_][A-Za-z0-9_-]*$') { throw "target_folder_name musi być zwykłą nazwą folderu (litery, cyfry, '_', '-')" }
    # Procesy uruchomione z folderu Optimy są zamykane przed aktualizacją, więc to musi być prawdziwy folder Optimy
    $OptimaDirCheck = Split-Path -Path $OptimaExePath -Parent
    if (-not [System.IO.Path]::IsPathRooted($OptimaExePath) -or -not $OptimaDirCheck -or
        ([System.IO.Path]::GetPathRoot($OptimaDirCheck) -eq $OptimaDirCheck) -or
        ((Split-Path -Path $OptimaDirCheck -Leaf) -notlike "*Optima*")) {
        throw "optima_exe_path musi być ścieżką bezwzględną wewnątrz dedykowanego folderu '*Optima*' (podano '$OptimaExePath')"
    }

    $HostList = @()
    $HostIndex = 0
    foreach ($HostEntry in (Get-ConfigValue -Name "hosts" -Type List)) {
        $HostIndex++
        if ($HostEntry -isnot [System.Collections.IDictionary]) { throw "element listy hosts nr $HostIndex musi być mapą z kluczami 'name' i 'mac'" }
        foreach ($Unknown in @($HostEntry.Keys | Where-Object { $_ -notin @("name", "mac", "cred_target") })) {
            throw "element listy hosts nr ${HostIndex}: nieznany klucz '$Unknown'"
        }
        if (-not $HostEntry["name"] -or -not $HostEntry["mac"]) { throw "element listy hosts nr $HostIndex wymaga obu kluczy: 'name' i 'mac'" }
        if (([string]$HostEntry["mac"] -replace '[:-]', '') -notmatch '^[0-9A-Fa-f]{12}$') { throw "element listy hosts nr ${HostIndex}: nieprawidłowy adres MAC '$($HostEntry["mac"])'" }
        if (@($HostList | Where-Object { $_.Name -eq [string]$HostEntry["name"] }).Count -gt 0) { throw "element listy hosts nr ${HostIndex}: zduplikowany host '$($HostEntry["name"])'" }
        $HostList += @{ Name = [string]$HostEntry["name"]; Mac = [string]$HostEntry["mac"]; CredTarget = [string]$HostEntry["cred_target"] }
    }
    if ($HostList.Count -eq 0) { throw "'hosts' musi zawierać co najmniej jeden host" }
}
catch {
    Write-Error "Nieprawidłowa konfiguracja ($ConfigPath): $($_.Exception.Message)"
    exit 1
}
Write-Host "[CONFIG] Wczytano $ConfigPath (liczba hostów: $($HostList.Count))." -ForegroundColor Cyan
# Górne limity czasu używane w kolejnych fazach
$JobWaitSeconds = $InstallTimeoutSeconds + 3600        # cały job instalacji (rozpakowanie + nadzór + zapas)
$KeepAliveMaxSeconds = $JobWaitSeconds + 2 * 3600     # samoczynne zakończenie keepalive (pokrywa też sekwencyjną fazę 1)
# ================================================================

# Natywna obsługa Menedżera poświadczeń Windows przez advapi32.dll (bez dodatkowych modułów)
if (-not ([System.Management.Automation.PSTypeName]'WinCredManager').Type) {
    Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
using System.Text;

public static class WinCredManager
{
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    private struct CREDENTIAL
    {
        public int Flags;
        public int Type;
        public string TargetName;
        public string Comment;
        public System.Runtime.InteropServices.ComTypes.FILETIME LastWritten;
        public int CredentialBlobSize;
        public IntPtr CredentialBlob;
        public int Persist;
        public int AttributeCount;
        public IntPtr Attributes;
        public string TargetAlias;
        public string UserName;
    }

    [DllImport("advapi32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    private static extern bool CredRead(string target, int type, int reservedFlag, out IntPtr credentialPtr);

    [DllImport("advapi32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    private static extern bool CredWrite(ref CREDENTIAL userCredential, int flags);

    [DllImport("advapi32.dll", SetLastError = true)]
    private static extern void CredFree(IntPtr cred);

    private const int CRED_TYPE_GENERIC = 1;
    private const int CRED_PERSIST_LOCAL_MACHINE = 2;

    public static bool WriteGeneric(string target, string userName, string password)
    {
        byte[] byteArray = Encoding.Unicode.GetBytes(password ?? string.Empty);
        IntPtr blobPtr = Marshal.AllocHGlobal(byteArray.Length);
        try
        {
            Marshal.Copy(byteArray, 0, blobPtr, byteArray.Length);
            CREDENTIAL cred = new CREDENTIAL
            {
                Type = CRED_TYPE_GENERIC,
                TargetName = target,
                UserName = userName,
                CredentialBlob = blobPtr,
                CredentialBlobSize = byteArray.Length,
                Persist = CRED_PERSIST_LOCAL_MACHINE
            };
            return CredWrite(ref cred, 0);
        }
        finally
        {
            Marshal.FreeHGlobal(blobPtr);
        }
    }

    public static string[] ReadGeneric(string target)
    {
        IntPtr credPtr;
        if (!CredRead(target, CRED_TYPE_GENERIC, 0, out credPtr))
        {
            return null;
        }

        try
        {
            CREDENTIAL cred = (CREDENTIAL)Marshal.PtrToStructure(credPtr, typeof(CREDENTIAL));
            string password = string.Empty;
            if (cred.CredentialBlob != IntPtr.Zero && cred.CredentialBlobSize > 0)
            {
                password = Marshal.PtrToStringUni(cred.CredentialBlob, cred.CredentialBlobSize / 2);
            }
            return new string[] { cred.UserName, password };
        }
        finally
        {
            CredFree(credPtr);
        }
    }
}
"@
}

function Get-StoredCredential {
    param ([string]$Target)
    $Raw = [WinCredManager]::ReadGeneric($Target)
    if (-not $Raw) { return $null }
    $SecurePass = ConvertTo-SecureString -String $Raw[1] -AsPlainText -Force
    return New-Object System.Management.Automation.PSCredential($Raw[0], $SecurePass)
}

function Save-StoredCredential {
    param (
        [string]$Target,
        [System.Management.Automation.PSCredential]$Credential
    )
    $PlainPass = $Credential.GetNetworkCredential().Password
    if (-not [WinCredManager]::WriteGeneric($Target, $Credential.UserName, $PlainPass)) {
        throw "Nie udało się zapisać poświadczeń '$Target' w Menedżerze poświadczeń Windows."
    }
}

function Send-WakeOnLan {
    param (
        [Parameter(Mandatory = $true)]
        [string]$MacAddress,
        [string]$Broadcast = "192.168.66.255",
        [int]$Port = 9
    )

    $CleanMac = $MacAddress -replace '[:-]', ''
    if ($CleanMac.Length -ne 12) {
        throw "Nieprawidłowy format adresu MAC: $MacAddress"
    }

    $MacBytes = for ($i = 0; $i -lt 12; $i += 2) {
        [Convert]::ToByte($CleanMac.Substring($i, 2), 16)
    }

    $MagicPacket = [byte[]](,0xFF * 6) + ($MacBytes * 16)

    $UdpClient = New-Object System.Net.Sockets.UdpClient
    $UdpClient.EnableBroadcast = $true
    try {
        $UdpClient.Connect([System.Net.IPAddress]::Parse($Broadcast), $Port)
        [void]$UdpClient.Send($MagicPacket, $MagicPacket.Length)
    }
    finally {
        $UdpClient.Close()
    }
}

# Połączenie TCP z krótkim limitem czasu (Test-NetConnection dodaje ok. 20 s przy każdej nieudanej próbie)
function Test-TcpPort {
    param (
        [Parameter(Mandatory = $true)]
        [string]$ComputerName,
        [int]$Port = 5985,
        [int]$TimeoutMs = 2000
    )
    $Client = New-Object System.Net.Sockets.TcpClient
    try {
        $Async = $Client.BeginConnect($ComputerName, $Port, $null, $null)
        if (-not $Async.AsyncWaitHandle.WaitOne($TimeoutMs)) { return $false }
        $Client.EndConnect($Async)
        return $true
    }
    catch {
        return $false
    }
    finally {
        $Client.Close()
    }
}

# Reachable = port WinRM otwarty lub odpowiada ping; WinRmReady = port WinRM otwarty (wymagany do sesji)
function Test-HostReachable {
    param (
        [Parameter(Mandatory = $true)]
        [string]$ComputerName,
        [int]$Port = 5985
    )

    if (Test-TcpPort -ComputerName $ComputerName -Port $Port) {
        return @{ Reachable = $true; WinRmReady = $true; Method = "WinRM" }
    }
    if (Test-Connection -ComputerName $ComputerName -Count 1 -Quiet -ErrorAction SilentlyContinue) {
        return @{ Reachable = $true; WinRmReady = $false; Method = "Ping" }
    }
    return @{ Reachable = $false; WinRmReady = $false; Method = "None" }
}

# Wysyła pakiet Wake-on-LAN i czeka, aż port WinRM zacznie odpowiadać. Sam ping nie wystarcza: po
# starcie przez Wake-on-LAN host odpowiada na ping na długo przed tym, jak usługa WinRM przyjmie sesje.
function Wait-HostWakeUp {
    param (
        [Parameter(Mandatory = $true)]
        [string]$ComputerName,
        [Parameter(Mandatory = $true)]
        [string]$MacAddress,
        [int]$Port = 5985,
        [int]$IntervalSec = 10,
        [int]$Retries = 12,
        [string]$Broadcast = "192.168.66.255"
    )

    Write-Host "  [WOL] Wysyłam pakiet Magic Packet do $ComputerName ($MacAddress)..." -ForegroundColor Yellow
    Send-WakeOnLan -MacAddress $MacAddress -Broadcast $Broadcast

    for ($Attempt = 1; $Attempt -le $Retries; $Attempt++) {
        Write-Host "  [WAIT] Czekam ${IntervalSec} s przed sprawdzeniem WinRM ($Attempt/$Retries)..." -ForegroundColor DarkGray
        Start-Sleep -Seconds $IntervalSec

        $Check = Test-HostReachable -ComputerName $ComputerName -Port $Port
        if ($Check.WinRmReady) {
            Write-Host "  [UP] Host $ComputerName przyjmuje połączenia WinRM." -ForegroundColor Green
            return $true
        }
        if ($Check.Reachable) {
            Write-Host "  [WAIT] Host odpowiada na ping, port WinRM $Port jeszcze nie jest otwarty." -ForegroundColor DarkGray
        }
    }

    return $false
}

# Komunikaty błędów oznaczające "złe poświadczenia" (ponawianie z tymi samymi nie ma sensu)
$AuthErrorPattern = 'Access is denied|Odmowa dostępu|logon failure|user name or password is incorrect|nazwa użytkownika lub hasło|HTTP.{0,40}\b401\b|0x80070005|0x8009030C'

# Otwiera sesję WinRM na skonfigurowanym porcie (HTTPS dla 5986); błędy przejściowe są ponawiane
function New-HostSession {
    param (
        [Parameter(Mandatory = $true)]
        [string]$ComputerName,
        [Parameter(Mandatory = $true)]
        [System.Management.Automation.PSCredential]$Credential,
        [int]$Port = 5985,
        [int]$Attempts = 3,
        [int]$DelaySec = 10
    )
    $SessionParams = @{ ComputerName = $ComputerName; Credential = $Credential; Port = $Port; ErrorAction = "Stop" }
    if ($Port -eq 5986) { $SessionParams.UseSSL = $true }
    for ($Attempt = 1; ; $Attempt++) {
        try {
            return New-PSSession @SessionParams
        }
        catch {
            if ($Attempt -ge $Attempts -or $_.Exception.Message -match $AuthErrorPattern) { throw }
            Write-Host "  [AUTH] Sesja do $ComputerName nie powiodła się ($($_.Exception.Message)); ponawiam za $DelaySec s ($Attempt/$Attempts)..." -ForegroundColor DarkGray
            Start-Sleep -Seconds $DelaySec
        }
    }
}

# Utrzymuje host w stanie czuwania. Proces pomocniczy kończy się sam po MaxLifetimeSeconds, więc nigdy
# nie zablokuje uśpienia na stałe, jeśli skrypt zostanie przerwany lub sesja zostanie utracona.
function Start-RemoteKeepAlive {
    param (
        [Parameter(Mandatory = $true)]
        [System.Management.Automation.Runspaces.PSSession]$Session,
        [int]$MaxLifetimeSeconds = 14400
    )

    try {
        $KeepAlivePid = Invoke-Command -Session $Session -ScriptBlock {
            param ($Lifetime)
            $KeepAliveCode = @'
Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
public static class PowerKeepAlive {
    [DllImport("kernel32.dll", CharSet = CharSet.Auto, SetLastError = true)]
    public static extern uint SetThreadExecutionState(uint esFlags);
}
"@
$ES_CONTINUOUS = [uint32]2147483648   # 0x80000000 (zapis szesnastkowy byłby w PS 5.1 ujemnym Int32)
$ES_SYSTEM_REQUIRED = [uint32]0x00000001
$EndAt = (Get-Date).AddSeconds(__LIFETIME__)
while ((Get-Date) -lt $EndAt) {
    [void][PowerKeepAlive]::SetThreadExecutionState($ES_CONTINUOUS -bor $ES_SYSTEM_REQUIRED)
    Start-Sleep -Seconds 30
}
[void][PowerKeepAlive]::SetThreadExecutionState($ES_CONTINUOUS)
'@
            $KeepAliveCode = $KeepAliveCode.Replace("__LIFETIME__", [string][int]$Lifetime)
            $Encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($KeepAliveCode))
            $Proc = Start-Process -FilePath "powershell.exe" -ArgumentList "-NoProfile -WindowStyle Hidden -EncodedCommand $Encoded" -PassThru
            return $Proc.Id
        } -ArgumentList $MaxLifetimeSeconds -ErrorAction Stop
        return $KeepAlivePid
    }
    catch {
        return $null
    }
}

# Zwraca $true, gdy proces keepalive już nie istnieje. Zatrzymywany jest tylko powershell.exe o tym PID
# (PID mógł zostać użyty ponownie po tym, jak proces pomocniczy zakończył się sam).
function Stop-RemoteKeepAlive {
    param (
        [System.Management.Automation.Runspaces.PSSession]$Session,
        [int]$KeepAlivePid
    )

    if (-not $KeepAlivePid -or -not $Session -or $Session.State -ne "Opened") { return $false }
    try {
        $Stopped = Invoke-Command -Session $Session -ScriptBlock {
            param ($PidToStop)
            $Proc = Get-Process -Id $PidToStop -ErrorAction SilentlyContinue
            if (-not $Proc -or $Proc.Name -ne "powershell") { return $true }
            Stop-Process -Id $PidToStop -Force -ErrorAction SilentlyContinue
            Start-Sleep -Milliseconds 500
            return -not (Get-Process -Id $PidToStop -ErrorAction SilentlyContinue)
        } -ArgumentList $KeepAlivePid -ErrorAction Stop
        return [bool]$Stopped
    }
    catch {
        return $false
    }
}

function Copy-FileWithWakeRetry {
    param (
        [Parameter(Mandatory = $true)]
        [string]$SourcePath,
        [Parameter(Mandatory = $true)]
        [string]$DestinationPath,
        [Parameter(Mandatory = $true)]
        [string]$ComputerName,
        [Parameter(Mandatory = $true)]
        [string]$MacAddress,
        [Parameter(Mandatory = $true)]
        [System.Management.Automation.PSCredential]$Credential,
        [Parameter(Mandatory = $true)]
        [ref]$SessionRef,
        [Parameter(Mandatory = $true)]
        [ref]$KeepAlivePidRef,
        [int]$Port = 5985,
        [int]$IntervalSec = 10,
        [int]$Retries = 12,
        [string]$Broadcast = "192.168.66.255",
        [int]$MaxCopyAttempts = 2
    )

    for ($Attempt = 1; $Attempt -le $MaxCopyAttempts; $Attempt++) {
        try {
            Copy-Item -Path $SourcePath -Destination $DestinationPath -ToSession $SessionRef.Value -Force -ErrorAction Stop
            return
        }
        catch {
            Write-Warning "  [COPY] Transfer do $ComputerName nie powiódł się (próba $Attempt/$MaxCopyAttempts): $($_.Exception.Message)"
            if ($Attempt -ge $MaxCopyAttempts) {
                throw
            }

            if ($SessionRef.Value) {
                # Najpierw zatrzymaj stary keepalive (jeśli host nie zasnął, inaczej działałby dalej)
                $null = Stop-RemoteKeepAlive -Session $SessionRef.Value -KeepAlivePid $KeepAlivePidRef.Value
                $KeepAlivePidRef.Value = $null
                Remove-PSSession -Session $SessionRef.Value -ErrorAction SilentlyContinue
                $SessionRef.Value = $null
            }

            $WokeUp = Wait-HostWakeUp -ComputerName $ComputerName -MacAddress $MacAddress -Port $Port -IntervalSec $IntervalSec -Retries $Retries -Broadcast $Broadcast
            if (-not $WokeUp) {
                throw "Host $ComputerName nie odpowiedział po pakiecie Magic Packet podczas ponawiania kopiowania."
            }

            Write-Host "  [AUTH] Ponownie otwieram sesję WinRM do $ComputerName po wybudzeniu..." -ForegroundColor DarkGray
            $SessionRef.Value = New-HostSession -ComputerName $ComputerName -Credential $Credential -Port $Port

            $NewPid = Start-RemoteKeepAlive -Session $SessionRef.Value -MaxLifetimeSeconds $KeepAliveMaxSeconds
            if ($NewPid) {
                $KeepAlivePidRef.Value = $NewPid
                Write-Host "  [PWR] Ponownie uruchomiono proces keepalive w tle (PID: $NewPid)." -ForegroundColor DarkGray
            }
        }
    }
}

# Sprawdź plik źródłowy EXE
if (-not (Test-Path -Path $SourceExe -PathType Leaf)) {
    Write-Error "Nie znaleziono pliku źródłowego EXE: $SourceExe"
    exit 1
}

$ResolvedSourceExe = (Resolve-Path -Path $SourceExe).Path
$ExeFileName = Split-Path -Path $ResolvedSourceExe -Leaf
$ExeBaseName = [System.IO.Path]::GetFileNameWithoutExtension($ExeFileName)
$LocalExeSize = (Get-Item -Path $ResolvedSourceExe).Length

if (-not (Test-Path -Path $LocalLogDir)) {
    New-Item -Path $LocalLogDir -ItemType Directory -Force | Out-Null
}

# Oblicz lokalnie MD5 pliku SFX EXE (raz, czyta tylko lokalny dysk)
Write-Host "[HASH] Obliczam lokalną sumę MD5 dla $ExeFileName..." -ForegroundColor Cyan
$LocalExeMd5 = (Get-FileHash -Path $ResolvedSourceExe -Algorithm MD5).Hash
Write-Host "[HASH] Lokalna suma MD5: $LocalExeMd5 | Rozmiar: $LocalExeSize bajtów" -ForegroundColor Green

# Przygotuj FastNetworkPath (NAS/SMB): sprawdzamy tylko istnienie i rozmiar pliku (bez pobierania pliku łączem 100 Mb/s dla MD5)
$NetworkSourceExe = $null
if ($FastNetworkPath) {
    if (-not (Test-Path -Path $FastNetworkPath -PathType Container)) {
        try {
            New-Item -Path $FastNetworkPath -ItemType Directory -Force -ErrorAction Stop | Out-Null
        }
        catch {
            Write-Error "[FAST] FastNetworkPath '$FastNetworkPath' jest niedostępny i nie udało się go utworzyć: $($_.Exception.Message)"
            exit 1
        }
    }

    $FastCandidate = Join-Path -Path $FastNetworkPath -ChildPath $ExeFileName
    $NeedFastCopy = $true

    if (Test-Path -Path $FastCandidate -PathType Leaf) {
        $FastSize = (Get-Item -Path $FastCandidate).Length
        if ($FastSize -eq $LocalExeSize) {
            Write-Host "[FAST] Plik jest już na NAS ze zgodnym rozmiarem ($FastSize bajtów). Pomijam MD5 przez sieć." -ForegroundColor Green
            $NeedFastCopy = $false
        }
        else {
            Write-Warning "[FAST] Plik na NAS ma inny rozmiar ($FastSize wobec $LocalExeSize bajtów). Nadpisuję..."
        }
    }
    else {
        Write-Host "[FAST] Nie znaleziono pliku na NAS. Kopiuję $ExeFileName do $FastCandidate..." -ForegroundColor Yellow
    }

    if ($NeedFastCopy) {
        Copy-Item -Path $ResolvedSourceExe -Destination $FastCandidate -Force -ErrorAction Stop
        Write-Host "[FAST] Skopiowano $ExeFileName na NAS: $FastCandidate" -ForegroundColor Green
    }

    $NetworkSourceExe = $FastCandidate
    Write-Host "[MODE] Hosty pobiorą instalator z FastNetworkPath: $NetworkSourceExe" -ForegroundColor Cyan
}
else {
    Write-Host "[MODE] Włączone wysyłanie przez WinRM (z serwera): $ResolvedSourceExe" -ForegroundColor Cyan
}

# Sprawdź lokalny pakiet MSI 7-Zip i policz jego MD5
$SevenZipMsiAvailable = Test-Path -Path $SevenZipMsiSource -PathType Leaf
$SevenZipMsiFileName = if ($SevenZipMsiAvailable) { Split-Path -Path $SevenZipMsiSource -Leaf } else { $null }
$LocalSevenZipMd5 = if ($SevenZipMsiAvailable) { (Get-FileHash -Path $SevenZipMsiSource -Algorithm MD5).Hash } else { $null }

# Opcjonalny setup.ini (przekazywany do hostów jako Base64, aby zachować dokładne kodowanie)
$SetupIniBase64 = $null
if ($SetupIniSource -and (Test-Path -Path $SetupIniSource -PathType Leaf)) {
    $SetupIniBase64 = [Convert]::ToBase64String([System.IO.File]::ReadAllBytes($SetupIniSource))
    Write-Host "[INI] Używam pliku sterującego instalacją nienadzorowaną: $SetupIniSource" -ForegroundColor Cyan
}
else {
    Write-Host "[INI] Brak setup.ini w '$SetupIniSource'; bootstrapper zostanie uruchomiony tylko z '/s'." -ForegroundColor DarkGray
}

if ($SevenZipMsiAvailable) {
    Write-Host "[7Z] Znaleziono lokalny pakiet MSI 7-Zip: $SevenZipMsiSource (MD5: $LocalSevenZipMd5)" -ForegroundColor Cyan
}
else {
    Write-Warning "[7Z] Nie znaleziono lokalnego pakietu MSI 7-Zip w '$SevenZipMsiSource'. Na hostach bez 7-Zip rozpakowanie się nie powiedzie."
}

# Oczekiwana wersja z nazwy pliku SFX: <rok 4><minor 1><patch 1><build>,
# np. InstalatorComarchERPOptima2027117636.exe -> 2027.1.1.7636.
# Porównywana jako [version]: sklejone cyfry dają zły wynik, gdy zmienia się szerokość składnika (2027.10.1.1 vs 2027.1.1.7636).
$ExpectedVersion = if ($ExeBaseName -match '(\d{4})(\d)(\d)(\d+)$') { [version]"$($Matches[1]).$($Matches[2]).$($Matches[3]).$($Matches[4])" } else { $null }
if ($ExpectedVersion) {
    Write-Host "[VER] Oczekiwana wersja z nazwy pliku EXE: $ExpectedVersion ($ExeFileName)" -ForegroundColor Cyan
}
else {
    # Bez docelowej wersji nieudana instalacja ze starą wersją wyglądałaby na sukces
    Write-Error "[VER] Nie udało się odczytać docelowej wersji z '$ExeFileName' (oczekiwano ...<rrrr><minor><patch><build>.exe, np. InstalatorComarchERPOptima2027117636.exe). Zachowaj oryginalną nazwę pliku."
    exit 1
}

# Parsuje "2027.1.1.7636" (już bez "+<commit>") na [version]; $null, jeśli nie da się sparsować
function ConvertTo-OptimaVersion {
    param ([string]$Text)
    $Parsed = $null
    if ($Text -and [version]::TryParse($Text.Trim(), [ref]$Parsed)) { return $Parsed }
    return $null
}

# Upewnij się, że docelowa podsieć jest w TrustedHosts (połączenia WinRM po adresie IP)
$CurrentTrustedHosts = (Get-Item WSMan:\localhost\Client\TrustedHosts).Value
if ($CurrentTrustedHosts -notmatch [regex]::Escape($TrustedHostsPattern)) {
    Write-Host "[CONFIG] Dodaję $TrustedHostsPattern do TrustedHosts..." -ForegroundColor Yellow
    if ([string]::IsNullOrWhiteSpace($CurrentTrustedHosts)) {
        Set-Item WSMan:\localhost\Client\TrustedHosts -Value $TrustedHostsPattern -Force
    }
    else {
        Set-Item WSMan:\localhost\Client\TrustedHosts -Value $TrustedHostsPattern -Concatenate -Force
    }
}

$ActiveSessions = @()
$InstallJobs = @()
$FailedHosts = 0   # hosty niezaktualizowane z jakiegokolwiek powodu poza "już aktualne"; decyduje o kodzie wyjścia
$UpToDateHosts = @{}   # host -> wersja, pominięte w fazie 1 jako już aktualne
$Phase3Ok = @{}        # host -> wersja OK w podsumowaniu fazy 3 (faza 4 może to skorygować)

# Fazy 1-3 działają w try/finally: przy Ctrl+C, wyjątku lub exit zatrzymywane są działające joby,
# a otwarte sesje i procesy keepalive są sprzątane (procesy pomocnicze i tak kończą się same później).
try {
# ================= FAZA 1: BUDZENIE, LOGOWANIE, KEEPALIVE, SPRAWDZENIE WERSJI I ZAJĘTOŚCI, CZYSZCZENIE STARYCH INSTALATORÓW, 7-ZIP, WERYFIKACJA MD5 I KOPIA EXE =================
foreach ($Entry in $HostList) {
    $Computer = $Entry.Name
    $Mac = $Entry.Mac
    $EntryCredTarget = if ($Entry.CredTarget) { $Entry.CredTarget } else { $CredentialTarget }
    $Session = $null
    $KeepAlivePid = $null

    Write-Host "`nPrzetwarzam $Computer ($Mac) [poświadczenia: $EntryCredTarget]..." -ForegroundColor Cyan

    # Wczytaj poświadczenia hosta lub domyślne z Menedżera poświadczeń Windows
    $HostCredential = Get-StoredCredential -Target $EntryCredTarget
    if ($HostCredential) {
        Write-Host "  [CRED] Wczytano '$EntryCredTarget' ($($HostCredential.UserName))." -ForegroundColor DarkGray
    }
    else {
        Write-Host "  [CRED] Nie znaleziono '$EntryCredTarget'. Podaj poświadczenia dla $Computer..." -ForegroundColor Yellow
        $HostCredential = Get-Credential -Message "Podaj poświadczenia dla $Computer (zapisane jako '$EntryCredTarget'):"
        if (-not $HostCredential) {
            Write-Warning "  [SKIP] Nie podano poświadczeń dla $Computer. Pomijam."
            $FailedHosts++
            continue
        }
        Save-StoredCredential -Target $EntryCredTarget -Credential $HostCredential
        Write-Host "  [CRED] Zapisano poświadczenia jako '$EntryCredTarget'." -ForegroundColor Green
    }

    # Wstępne sprawdzenie osiągalności: sesja wymaga portu WinRM, sam ping nie wystarcza
    $Check = Test-HostReachable -ComputerName $Computer -Port $WinRmPort
    $IsReady = $Check.WinRmReady

    if (-not $IsReady) {
        if ($Check.Reachable) {
            Write-Host "  [WOL] Host odpowiada na ping, ale port WinRM $WinRmPort jest zamknięty (jeszcze się uruchamia?)." -ForegroundColor Yellow
        }
        else {
            Write-Host "  [WOL] Port WinRM $WinRmPort i ping nieosiągalne." -ForegroundColor Yellow
        }
        try {
            $IsReady = Wait-HostWakeUp -ComputerName $Computer -MacAddress $Mac -Port $WinRmPort -IntervalSec $PollIntervalSeconds -Retries $MaxRetries -Broadcast $BroadcastAddress
        }
        catch {
            Write-Error "  [ERROR] Nie udało się wysłać pakietu WOL do ${Computer}: $($_.Exception.Message)"
            $FailedHosts++
            continue
        }
    }
    else {
        Write-Host "  [UP] Host $Computer już odpowiada przez $($Check.Method)." -ForegroundColor Green
    }

    if (-not $IsReady) {
        Write-Warning "  [TIMEOUT] Host $Computer nie otworzył WinRM w ciągu $($MaxRetries * $PollIntervalSeconds) s. Pomijam."
        $FailedHosts++
        continue
    }

    try {
        $AuthRetry = 0
        while (-not $Session -and $AuthRetry -lt 2) {
            try {
                Write-Host "  [AUTH] Otwieram sesję WinRM do $Computer..." -ForegroundColor DarkGray
                $Session = New-HostSession -ComputerName $Computer -Credential $HostCredential -Port $WinRmPort
            }
            catch {
                $ErrMsg = $_.Exception.Message
                if ($ErrMsg -match $AuthErrorPattern) {
                    Write-Warning "  [AUTH] Uwierzytelnienie na $Computer z zapisanymi poświadczeniami '$EntryCredTarget' nie powiodło się. Pytam o nowe poświadczenia..."
                    $NewCred = Get-Credential -Message "Uwierzytelnienie na $Computer nie powiodło się. Podaj nowe poświadczenia, aby zaktualizować '$EntryCredTarget':"
                    if (-not $NewCred) { throw "Uwierzytelnianie anulowane przez użytkownika." }
                    $HostCredential = $NewCred
                    Save-StoredCredential -Target $EntryCredTarget -Credential $HostCredential
                    Write-Host "  [CRED] Zaktualizowano '$EntryCredTarget' w Menedżerze poświadczeń Windows." -ForegroundColor Green
                    $AuthRetry++
                }
                else {
                    throw
                }
            }
        }

        if (-not $Session) {
            throw "Nie udało się uwierzytelnić na $Computer po odświeżeniu poświadczeń."
        }

        # Od razu uruchom proces keepalive w tle, aby host nie zasnął podczas kopiowania w fazie 1
        $KeepAlivePid = Start-RemoteKeepAlive -Session $Session -MaxLifetimeSeconds $KeepAliveMaxSeconds
        if ($KeepAlivePid) {
            Write-Host "  [PWR] Uruchomiono proces keepalive w tle (PID: $KeepAlivePid)." -ForegroundColor DarkGray
        }
        else {
            Write-Warning "  [PWR] Nie udało się uruchomić procesu keepalive w tle na $Computer. Kontynuuję mimo to."
        }

        # Sprawdź aktualną wersję Optimy przed kopiowaniem lub instalacją
        $CurrentVersion = Invoke-Command -Session $Session -ScriptBlock {
            param ($ExePath)
            if (Test-Path -Path $ExePath -PathType Leaf) {
                $Pv = [string](Get-Item -Path $ExePath).VersionInfo.ProductVersion
                if ($Pv) { $Pv.Split('+')[0] } else { "nieznana" }
            }
            else {
                $null
            }
        } -ArgumentList $OptimaExePath -ErrorAction Stop

        if (-not $CurrentVersion) {
            Write-Host "  [VER] Nie znaleziono pliku wykonywalnego Optimy w '$OptimaExePath'. Przechodzę do instalacji." -ForegroundColor Yellow
        }
        else {
            $CurrentParsed = ConvertTo-OptimaVersion -Text $CurrentVersion
            Write-Host "  [VER] Aktualnie zainstalowana wersja: $CurrentVersion" -ForegroundColor DarkGray

            if ($ExpectedVersion -and $CurrentParsed -and ($CurrentParsed -ge $ExpectedVersion)) {
                Write-Host "  [SKIP] Host $Computer ma już wersję $CurrentVersion (>= oczekiwana $ExpectedVersion). Pomijam." -ForegroundColor Green
                $UpToDateHosts[$Computer] = $CurrentVersion
                $null = Stop-RemoteKeepAlive -Session $Session -KeepAlivePid $KeepAlivePid
                Remove-PSSession -Session $Session -ErrorAction SilentlyContinue
                continue
            }
            else {
                Write-Host "  [VER] Wersja jest niższa niż oczekiwana ($ExpectedVersion) lub nie da się jej sparsować. Przechodzę do aktualizacji." -ForegroundColor Yellow
            }
        }

        # Sprawdź, czy nie działa już inna instalacja MSI lub Optimy
        $InstallBusy = Invoke-Command -Session $Session -ScriptBlock {
            param ($InstallerName)
            $MsiBusy = $false
            try {
                $Mutex = [System.Threading.Mutex]::OpenExisting("Global\_MSIExecute")
                $Mutex.Close()
                $MsiBusy = $true
            }
            catch [System.Threading.WaitHandleCannotBeOpenedException] {
                $MsiBusy = $false
            }
            catch {
                # Odmowa dostępu również oznacza aktywny mutex wykonywania MSI
                $MsiBusy = $true
            }

            $OptimaSetupRunning = [bool](Get-Process -Name ([System.IO.Path]::GetFileNameWithoutExtension($InstallerName) + "*") -ErrorAction SilentlyContinue)
            return ($MsiBusy -or $OptimaSetupRunning)
        } -ArgumentList $BootstrapperFileName -ErrorAction Stop

        if ($InstallBusy) {
            Write-Warning "  [SKIP] Na $Computer trwa już inna instalacja. Pomijam host."
            $FailedHosts++
            $null = Stop-RemoteKeepAlive -Session $Session -KeepAlivePid $KeepAlivePid
            Remove-PSSession -Session $Session -ErrorAction SilentlyContinue
            continue
        }

        # Wybierz D:\<folder>, jeśli D: jest stałym dyskiem NTFS (potrzebne ACL), w przeciwnym razie C:\<folder>
        $RemoteDir = Invoke-Command -Session $Session -ScriptBlock {
            param ($FolderName)
            $DriveD = New-Object System.IO.DriveInfo("D")
            $UseD = $DriveD.IsReady -and $DriveD.DriveType -eq [System.IO.DriveType]::Fixed -and $DriveD.DriveFormat -eq "NTFS"
            $BaseDrive = if ($UseD) { "D:\" } else { "C:\" }
            $Target = Join-Path -Path $BaseDrive -ChildPath $FolderName
            if (-not (Test-Path -Path $Target)) {
                New-Item -Path $Target -ItemType Directory -Force | Out-Null
            }
            # Ogranicz folder do SYSTEM + Administratorów: zawiera ładunek uruchamiany jako admin,
            # logi i (podczas instalacji) setup.ini, który może zawierać poświadczenia.
            if ((Get-Item -LiteralPath $Target -Force).Attributes -band [System.IO.FileAttributes]::ReparsePoint) {
                throw "$Target jest junction/symlinkiem - odmawiam użycia."
            }
            # 1) Najpierw zablokuj folder główny, aby nic nowego nie dało się podrzucić w trakcie przetwarzania reszty.
            #    Cała lista DACL jest zastępowana (chroniona, bez dziedziczonych i bez istniejących jawnych wpisów).
            $Admins = New-Object System.Security.Principal.SecurityIdentifier("S-1-5-32-544")
            $LocalSystem = New-Object System.Security.Principal.SecurityIdentifier("S-1-5-18")
            $Acl = New-Object System.Security.AccessControl.DirectorySecurity
            $Acl.SetAccessRuleProtection($true, $false)
            foreach ($Sid in @($LocalSystem, $Admins)) {
                $Acl.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule($Sid, "FullControl", "ContainerInherit, ObjectInherit", "None", "Allow")))
            }
            $Acl.SetOwner($Admins)
            [System.IO.Directory]::SetAccessControl($Target, $Acl)
            if ((Get-Item -LiteralPath $Target -Force).Attributes -band [System.IO.FileAttributes]::ReparsePoint) {
                throw "$Target został podmieniony na junction/symlink podczas blokowania - odmawiam użycia."
            }
            # 2) Odrzuć junctiony/symlinki w środku; każdy błąd wyliczania kończy się odmową (fail closed)
            $ScanErrors = $null
            $Planted = Get-ChildItem -LiteralPath $Target -Recurse -Force -Attributes ReparsePoint -ErrorAction SilentlyContinue -ErrorVariable ScanErrors | Select-Object -First 1
            if ($ScanErrors) { throw "Nie udało się przeskanować $Target w poszukiwaniu junctionów: $($ScanErrors[0].Exception.Message)" }
            if ($Planted) { throw "$Target zawiera junction/symlink ($($Planted.FullName)) - odmawiam użycia." }
            # 3) Istniejąca zawartość: właściciel Administratorzy, ACL dziedziczone z zablokowanego folderu (/L: same dowiązania)
            if (Get-ChildItem -LiteralPath $Target -Force -ErrorAction Stop | Select-Object -First 1) {
                $Children = Join-Path -Path $Target -ChildPath "*"
                & icacls.exe $Children /setowner "*S-1-5-32-544" /T /C /L /Q | Out-Null
                if ($LASTEXITCODE -ne 0) { throw "icacls /setowner nie powiodło się poniżej $Target (kod wyjścia $LASTEXITCODE)." }
                & icacls.exe $Children /reset /T /C /L /Q | Out-Null
                if ($LASTEXITCODE -ne 0) { throw "icacls /reset nie powiodło się poniżej $Target (kod wyjścia $LASTEXITCODE)." }
            }
            return $Target
        } -ArgumentList $TargetFolderName -ErrorAction Stop

        # Wyczyść folder docelowy, jeśli są w nim inne pliki instalatorów (.exe / .msi)
        $CleanedFiles = Invoke-Command -Session $Session -ScriptBlock {
            param ($Dir, $CurrentExeName, $Current7zMsiName)
            $Allowed = @($CurrentExeName)
            if ($Current7zMsiName) { $Allowed += $Current7zMsiName }

            $OtherInstallers = Get-ChildItem -Path $Dir -File -ErrorAction SilentlyContinue | Where-Object {
                ($_.Extension -in @(".exe", ".msi")) -and ($Allowed -notcontains $_.Name)
            }

            if ($OtherInstallers) {
                $Names = ($OtherInstallers | Select-Object -ExpandProperty Name) -join ", "
                Get-ChildItem -Path $Dir -Force -ErrorAction SilentlyContinue | Remove-Item -Recurse -Force -ErrorAction SilentlyContinue
                return $Names
            }
            return $null
        } -ArgumentList $RemoteDir, $ExeFileName, $SevenZipMsiFileName -ErrorAction Stop

        if ($CleanedFiles) {
            Write-Host "  [CLEAN] Znaleziono inne instalatory ($CleanedFiles). Wyczyszczono '$RemoteDir'." -ForegroundColor Yellow
        }

        # Sprawdź, czy 7-Zip jest zainstalowany; jeśli nie, skopiuj MSI 7-Zip ze sprawdzeniem MD5 i ponawianiem z WoL
        $HasSevenZip = Invoke-Command -Session $Session -ScriptBlock {
            $Candidates = @("C:\Program Files\7-Zip\7z.exe", "C:\Program Files (x86)\7-Zip\7z.exe")
            foreach ($Path in $Candidates) {
                if (Test-Path -Path $Path -PathType Leaf) { return $true }
            }
            return [bool](Get-Command -Name "7z.exe" -ErrorAction SilentlyContinue)
        } -ErrorAction Stop

        $RemoteSevenZipMsiPath = $null
        if (-not $HasSevenZip) {
            if ($SevenZipMsiAvailable) {
                $RemoteSevenZipMsiPath = Join-Path -Path $RemoteDir -ChildPath $SevenZipMsiFileName
                $RemoteSevenZipMd5 = Invoke-Command -Session $Session -ScriptBlock {
                    param ($Path)
                    if (Test-Path -Path $Path -PathType Leaf) {
                        (Get-FileHash -Path $Path -Algorithm MD5).Hash
                    }
                    else {
                        $null
                    }
                } -ArgumentList $RemoteSevenZipMsiPath -ErrorAction Stop

                if ($RemoteSevenZipMd5 -and $RemoteSevenZipMd5 -eq $LocalSevenZipMd5) {
                    Write-Host "  [7Z] Brak 7-Zip, MSI już skopiowany na host, MD5 zgodne." -ForegroundColor DarkGray
                }
                else {
                    Write-Host "  [7Z] Brak 7-Zip na $Computer. Kopiuję $SevenZipMsiFileName..." -ForegroundColor Yellow
                    Copy-FileWithWakeRetry -SourcePath $SevenZipMsiSource -DestinationPath $RemoteSevenZipMsiPath -ComputerName $Computer -MacAddress $Mac -Credential $HostCredential -SessionRef ([ref]$Session) -KeepAlivePidRef ([ref]$KeepAlivePid) -Port $WinRmPort -IntervalSec $PollIntervalSeconds -Retries $MaxRetries -Broadcast $BroadcastAddress
                    Write-Host "  [OK] Skopiowano $SevenZipMsiFileName do $RemoteSevenZipMsiPath" -ForegroundColor Green
                }
            }
            else {
                Write-Warning "  [7Z] Brak 7-Zip na $Computer, a lokalny plik MSI '$SevenZipMsiSource' jest niedostępny."
            }
        }
        else {
            Write-Host "  [7Z] 7-Zip jest już zainstalowany na $Computer." -ForegroundColor DarkGray
        }

        $RemoteExePath = Join-Path -Path $RemoteDir -ChildPath $ExeFileName

        # Sprawdź MD5 pliku na hoście przed kopiowaniem EXE
        $RemoteMd5 = Invoke-Command -Session $Session -ScriptBlock {
            param ($Path)
            if (Test-Path -Path $Path -PathType Leaf) {
                (Get-FileHash -Path $Path -Algorithm MD5).Hash
            }
            else {
                $null
            }
        } -ArgumentList $RemoteExePath -ErrorAction Stop

        if ($RemoteMd5 -and $RemoteMd5 -eq $LocalExeMd5) {
            Write-Host "  [SKIP] $ExeFileName już istnieje na $Computer ze zgodnym MD5 ($RemoteMd5)." -ForegroundColor Green
        }
        else {
            $PullOk = $false
            if ($NetworkSourceExe) {
                # Host czyta udział z własną tożsamością sieciową (WinRM nie deleguje naszych poświadczeń),
                # więc to działa tylko dla udziałów, które host może odczytać; w przeciwnym razie wysyłamy przez WinRM.
                Write-Host "  [PULL] Pobieram $ExeFileName bezpośrednio z NAS ($NetworkSourceExe) do $RemoteExePath..." -ForegroundColor Cyan
                try {
                    $PullOk = Invoke-Command -Session $Session -ScriptBlock {
                        param ($SrcUnc, $DstPath, $ExpectedMd5)
                        if (-not (Test-Path -Path $SrcUnc -PathType Leaf)) {
                            throw "Źródło sieciowe niedostępne z hosta: $SrcUnc"
                        }
                        Copy-Item -Path $SrcUnc -Destination $DstPath -Force -ErrorAction Stop
                        if ((Get-FileHash -Path $DstPath -Algorithm MD5).Hash -ne $ExpectedMd5) {
                            Remove-Item -Path $DstPath -Force -ErrorAction SilentlyContinue
                            throw "Niezgodność MD5 po pobraniu z $SrcUnc"
                        }
                        return $true
                    } -ArgumentList $NetworkSourceExe, $RemoteExePath, $LocalExeMd5 -ErrorAction Stop
                }
                catch {
                    Write-Warning "  [PULL] Pobranie z NAS nie powiodło się na ${Computer}: $($_.Exception.Message). Przechodzę na wysyłanie przez WinRM."
                    $PullOk = $false
                }
                if ($PullOk) {
                    Write-Host "  [OK] Pobrano $ExeFileName z NAS na $Computer -> $RemoteExePath" -ForegroundColor Green
                }
            }
        }
        if (-not ($RemoteMd5 -and $RemoteMd5 -eq $LocalExeMd5) -and -not $PullOk) {
            Write-Host "  [COPY] Kopiuję $ExeFileName do $RemoteExePath przez WinRM..." -ForegroundColor DarkGray
            Copy-FileWithWakeRetry -SourcePath $ResolvedSourceExe -DestinationPath $RemoteExePath -ComputerName $Computer -MacAddress $Mac -Credential $HostCredential -SessionRef ([ref]$Session) -KeepAlivePidRef ([ref]$KeepAlivePid) -Port $WinRmPort -IntervalSec $PollIntervalSeconds -Retries $MaxRetries -Broadcast $BroadcastAddress
            Write-Host "  [OK] Skopiowano $ExeFileName na $Computer -> $RemoteExePath" -ForegroundColor Green
        }

        $ActiveSessions += [PSCustomObject]@{
            Computer              = $Computer
            Session               = $Session
            KeepAlivePid          = $KeepAlivePid
            RemoteDir             = $RemoteDir
            RemoteExePath         = $RemoteExePath
            RemoteSevenZipMsiPath = $RemoteSevenZipMsiPath
            Credential            = $HostCredential
        }
    }
    catch {
        Write-Error "  [ERROR] Niepowodzenie na ${Computer}: $($_.Exception.Message)"
        $FailedHosts++
        if ($Session) {
            $null = Stop-RemoteKeepAlive -Session $Session -KeepAlivePid $KeepAlivePid
            Remove-PSSession -Session $Session -ErrorAction SilentlyContinue
        }
    }
}

# ================= FAZA 2: RÓWNOLEGŁA INSTALACJA 7-ZIP (JEŚLI POTRZEBNA), ROZPAKOWANIE I INSTALACJA =================
if ($ActiveSessions.Count -eq 0) {
    if ($FailedHosts -gt 0) {
        Write-Warning "`nNie ma już hostów do zainstalowania; $FailedHosts host(ów) zakończyło się błędem lub zostało pominiętych na etapie przygotowania."
        exit 1
    }
    Write-Warning "`nŻaden host nie wymaga instalacji. Kończę."
    exit 0
}

Write-Host "`nUruchamiam równoległe rozpakowanie i instalację MSI na $($ActiveSessions.Count) host(ach)..." -ForegroundColor Cyan

foreach ($Target in $ActiveSessions) {
    $Job = Invoke-Command -Session $Target.Session -JobName "Optima_$($Target.Computer)" -AsJob -ScriptBlock {
        param ($RemoteDir, $RemoteExePath, $RemoteSevenZipMsiPath, $BootstrapperName, $ExePath, $ComputerName,
            $SetupIniBase64, $TimeoutSec, $ExtraArgs, $CloseWarnSeconds, $CloseWarnMessage, $RunAs)

        $ExtractDir = Join-Path -Path $RemoteDir -ChildPath "extracted"
        $LogPath = Join-Path -Path $RemoteDir -ChildPath "optima_msi.log"
        # Najpierw usuń log z poprzedniego przebiegu, aby wczesny błąd nigdy nie pokazał starego logu
        if (Test-Path -Path $LogPath) { Remove-Item -Path $LogPath -Force -ErrorAction SilentlyContinue }

        # Raportuj (tylko odczyt) produkty MSI per-maszyna, których zarejestrowane źródła już nie zawierają ich
        # pakietu, np. vc_red.msi zainstalowany z usuniętego folderu D:\<losowy hex>\. Jeśli Windows Installer
        # będzie kiedyś musiał naprawić taki produkt, zapyta o źródło w oknie, na które nikt nie odpowie
        # przez WinRM; watchdog ogranicza ten przypadek, a ta lista wskazuje prawdopodobnego winowajcę.
        function Get-BrokenMsiSources {
            $Broken = @()
            foreach ($Product in (Get-ChildItem -Path "HKLM:\SOFTWARE\Classes\Installer\Products" -ErrorAction SilentlyContinue)) {
                $SourceListPath = Join-Path -Path $Product.PSPath -ChildPath "SourceList"
                $SourceList = Get-ItemProperty -Path $SourceListPath -ErrorAction SilentlyContinue
                if (-not $SourceList -or -not $SourceList.PackageName) { continue }
                $PackageName = [string]$SourceList.PackageName

                # Format LastUsedSource: "<typ>;<indeks>;<ścieżka>"; wartości Net to zwykłe ścieżki
                $Sources = @()
                if ($SourceList.LastUsedSource) { $Sources += ([string]$SourceList.LastUsedSource -split ';', 3)[-1] }
                $NetKey = Get-Item -Path (Join-Path -Path $SourceListPath -ChildPath "Net") -ErrorAction SilentlyContinue
                if ($NetKey) {
                    foreach ($ValueName in $NetKey.GetValueNames()) { $Sources += [string]$NetKey.GetValue($ValueName) }
                }
                $Sources = @($Sources | Where-Object { $_ })

                # Nie sprawdzane: brak źródła w systemie plików lub źródło UNC (martwy udział może blokować na czas limitów SMB)
                if ($Sources.Count -eq 0 -or @($Sources | Where-Object { $_ -like '\\*' }).Count -gt 0) { continue }

                $SourceOk = $false
                foreach ($Src in $Sources) {
                    try {
                        if ([System.IO.File]::Exists([System.IO.Path]::Combine($Src, $PackageName))) { $SourceOk = $true; break }
                    }
                    catch { }
                }
                if (-not $SourceOk) {
                    $ProductName = (Get-ItemProperty -Path $Product.PSPath -ErrorAction SilentlyContinue).ProductName
                    $Broken += "$ProductName [$PackageName] ostatnie źródło: $($Sources[0])"
                }
            }
            return $Broken
        }

        # Ostrzeżenia/błędy MsiInstaller od podanego czasu, najstarsze pierwsze (który pakiet pytał o źródło)
        function Get-MsiInstallerEvents {
            param ([datetime]$Since)
            try {
                Get-WinEvent -FilterHashtable @{ LogName = "Application"; ProviderName = "MsiInstaller"; StartTime = $Since; Level = 2, 3 } -ErrorAction Stop |
                    Sort-Object -Property TimeCreated | Select-Object -First 20 | ForEach-Object {
                        $Msg = ($_.Message -replace '\s+', ' ').Trim()
                        if ($Msg.Length -gt 300) { $Msg = $Msg.Substring(0, 300) + "..." }
                        "{0:HH:mm:ss} [{1}] {2}" -f $_.TimeCreated, $_.Id, $Msg
                    }
            }
            catch { }   # "Nie znaleziono zdarzeń" jest zgłaszane jako błąd
        }

        # Czeka na proces pomocniczy z twardym limitem; po przekroczeniu zabija jego drzewo.
        # Zwraca kod wyjścia lub $null, gdy proces trzeba było zabić.
        function Wait-HelperProcess {
            param ($Proc, [int]$LimitSec)
            $null = $Proc.Handle
            if ($Proc.WaitForExit($LimitSec * 1000)) {
                $Proc.WaitForExit()
                return $Proc.ExitCode
            }
            & taskkill.exe /PID $Proc.Id /T /F 2>&1 | Out-Null
            return $null
        }

        # Pomocnik sprawdzający, czy trwa inna instalacja MSI
        function Test-MsiBusy {
            try {
                $Mutex = [System.Threading.Mutex]::OpenExisting("Global\_MSIExecute")
                $Mutex.Close()
                return $true
            }
            catch [System.Threading.WaitHandleCannotBeOpenedException] {
                return $false
            }
            catch {
                return $true
            }
        }

        # $true, gdy nie trwa żadna transakcja MSI; czeka do $Seconds na zakończenie trwającej
        function Wait-MsiIdle {
            param ([int]$Seconds)
            $Until = (Get-Date).AddSeconds($Seconds)
            while ((Test-MsiBusy) -and ((Get-Date) -lt $Until)) { Start-Sleep -Seconds 5 }
            return -not (Test-MsiBusy)
        }

        # Pomocnik wyszukujący 7z.exe
        function Find-SevenZip {
            $Candidates = @(
                "C:\Program Files\7-Zip\7z.exe",
                "C:\Program Files (x86)\7-Zip\7z.exe"
            )
            $Found = $Candidates | Where-Object { Test-Path -Path $_ -PathType Leaf } | Select-Object -First 1
            if ($Found) { return $Found }
            $Cmd = Get-Command -Name "7z.exe" -ErrorAction SilentlyContinue
            if ($Cmd) { return $Cmd.Source }
            return $null
        }

        # Inna transakcja MSI (np. Windows Update) ma do 180 s na zakończenie, zanim cokolwiek zostanie zainstalowane
        if (-not (Wait-MsiIdle -Seconds 180)) {
            return [PSCustomObject]@{
                Computer       = $ComputerName
                ExitCode       = 1618
                ProductVersion = "Pominięto (MSI zajęty)"
                RemoteLogPath  = $LogPath
                LogTail        = "POMINIĘTO: Inna instalacja MSI nadal trwa po 180 s (aktywny mutex Global\_MSIExecute)."
            }
        }

        $SevenZipExe = Find-SevenZip

        # Po cichu zainstaluj 7-Zip ze skopiowanego MSI, jeśli go brak
        if (-not $SevenZipExe -and $RemoteSevenZipMsiPath -and (Test-Path -Path $RemoteSevenZipMsiPath -PathType Leaf)) {
            $SevenZipLog = Join-Path -Path $RemoteDir -ChildPath "7zip_msi.log"
            $SevenZipArgs = "/i `"$RemoteSevenZipMsiPath`" /qn /norestart /L*V `"$SevenZipLog`""
            $SevenZipProc = Start-Process -FilePath "msiexec.exe" -ArgumentList $SevenZipArgs -PassThru
            $SevenZipExit = Wait-HelperProcess -Proc $SevenZipProc -LimitSec 600
            if ($null -eq $SevenZipExit -or $SevenZipExit -ne 0) {
                $Why = if ($null -eq $SevenZipExit) { "przekroczyła limit 600 s i została zabita" } else { "zakończyła się kodem wyjścia $SevenZipExit" }
                return [PSCustomObject]@{
                    Computer       = $ComputerName
                    ExitCode       = $(if ($null -eq $SevenZipExit) { -5 } else { $SevenZipExit })
                    ProductVersion = "Nie sprawdzono (instalacja 7z nie powiodła się)"
                    RemoteLogPath  = $SevenZipLog
                    LogTail        = "BŁĄD: instalacja 7-Zip z MSI $Why."
                }
            }
            $SevenZipExe = Find-SevenZip
        }

        if (-not $SevenZipExe) {
            return [PSCustomObject]@{
                Computer       = $ComputerName
                ExitCode       = -1
                ProductVersion = "Nie sprawdzono (brak 7z)"
                RemoteLogPath  = $LogPath
                LogTail        = "BŁĄD: nie znaleziono 7z.exe na hoście docelowym i nie dostarczono instalatora MSI."
            }
        }

        # Wyczyść poprzedni folder rozpakowania, jeśli istnieje
        if (Test-Path -Path $ExtractDir) {
            Remove-Item -Path $ExtractDir -Recurse -Force -ErrorAction SilentlyContinue
        }
        New-Item -Path $ExtractDir -ItemType Directory -Force | Out-Null

        # Rozpakuj archiwum SFX po cichu
        $ExtractArgs = "x `"$RemoteExePath`" -o`"$ExtractDir`" -y"
        $ExtractProc = Start-Process -FilePath $SevenZipExe -ArgumentList $ExtractArgs -PassThru -NoNewWindow
        $ExtractExit = Wait-HelperProcess -Proc $ExtractProc -LimitSec 1800
        if ($null -eq $ExtractExit -or $ExtractExit -ne 0) {
            $Why = if ($null -eq $ExtractExit) { "przekroczyło limit 1800 s i zostało zabite" } else { "zakończyło się kodem wyjścia $ExtractExit" }
            return [PSCustomObject]@{
                Computer       = $ComputerName
                ExitCode       = $(if ($null -eq $ExtractExit) { -5 } else { $ExtractExit })
                ProductVersion = "Nie sprawdzono (rozpakowanie nie powiodło się)"
                RemoteLogPath  = $LogPath
                LogTail        = "BŁĄD: rozpakowanie 7-Zip $Why."
            }
        }

        # Znajdź rozpakowany bootstrapper InstallAware (towarzyszący plik .msi to tylko wrapper)
        $Bootstrapper = Get-ChildItem -Path $ExtractDir -Filter $BootstrapperName -File -Recurse | Select-Object -First 1
        if (-not $Bootstrapper) {
            return [PSCustomObject]@{
                Computer       = $ComputerName
                ExitCode       = -2
                ProductVersion = "Nie sprawdzono (brak bootstrappera)"
                RemoteLogPath  = $LogPath
                LogTail        = "BŁĄD: nie znaleziono '$BootstrapperName' w '$ExtractDir' po rozpakowaniu."
            }
        }
        $InstallerDir = $Bootstrapper.DirectoryName

        $ProcName = [System.IO.Path]::GetFileNameWithoutExtension($BootstrapperName)

        # Kontrola wstępna (tylko odczyt): produkty MSI, których folder źródłowy już nie istnieje
        $BrokenSources = @()
        try { $BrokenSources = @(Get-BrokenMsiSources) }
        catch { $BrokenSources = @("Kontrola wstępna źródeł MSI nie powiodła się: $($_.Exception.Message)") }

        # Daj trwającej transakcji MSI (np. Windows Update) do 180 s, zanim zrezygnujemy
        if (-not (Wait-MsiIdle -Seconds 180)) {
            return [PSCustomObject]@{
                Computer         = $ComputerName
                ExitCode         = 1618
                ProductVersion   = "Pominięto (MSI zajęty)"
                RemoteLogPath    = $LogPath
                LogTail          = "POMINIĘTO: Inna instalacja MSI nadal trwa po 180 s (aktywny mutex Global\_MSIExecute)."
                BrokenMsiSources = $BrokenSources
            }
        }

        # Dopiero teraz (instalator zaraz wystartuje) zatrzymaj działające procesy Optimy: wszystko uruchomione z folderu Optimy ("Comarch OPT!MA.exe"
        # nie pasuje do "*Optima*") oraz pomocnicze *Optima*, ale nigdy sam instalator.
        $OptimaDir = Split-Path -Path $ExePath -Parent
        $GetOptimaProcesses = {
            @(Get-Process -ErrorAction SilentlyContinue | Where-Object {
                    ($_.Name -ne $ProcName) -and (
                        ($_.Name -like "*Optima*") -or
                        ($_.Path -and $_.Path.StartsWith($OptimaDir + "\", [System.StringComparison]::OrdinalIgnoreCase)))
                })
        }
        if ($CloseWarnSeconds -gt 0 -and (& $GetOptimaProcesses).Count -gt 0) {
            # Najpierw ostrzeż zalogowanych użytkowników we wszystkich sesjach (msg.exe nie ma w wersjach Home: wtedy bez ostrzeżenia)
            $Warned = $false
            try {
                & msg.exe * /TIME:$CloseWarnSeconds $CloseWarnMessage 2>&1 | Out-Null
                $Warned = ($LASTEXITCODE -eq 0)
            }
            catch { }
            if ($Warned) { Start-Sleep -Seconds $CloseWarnSeconds }
        }
        & $GetOptimaProcesses | Stop-Process -Force -ErrorAction SilentlyContinue

        # Składnia InstallAware: /s = tryb cichy, /l=<pełna ścieżka> = log (RemoteDir to D:\ lub C:\<folder>, bez spacji)
        $InstallArgs = @("/s", "/l=$LogPath") + @($ExtraArgs | Where-Object { $_ })
        $SetupIniPath = Join-Path -Path $InstallerDir -ChildPath "setup.ini"
        $Notes = @()
        $TimedOut = $false
        $ExitCode = $null
        $StartTime = Get-Date
        $Deadline = $StartTime.AddSeconds($TimeoutSec)
        $TaskPrefix = "OptimaAutoupdate-"
        $TaskName = $TaskPrefix + [guid]::NewGuid().ToString("N").Substring(0, 12)
        $TaskRegistered = $false
        $TaskStarted = $false
        $Monitored = $false
        $InstallEnd = $null
        $TaskState = $null
        $TaskInfo = $null
        # Drzewo procesów tego przebiegu: bootstrapper, każdy jego potomek i każda kopia bootstrappera
        # utworzona po $StartTime (nigdy procesy uruchomione wcześniej przez użytkownika). Jak Start-Process -Wait,
        # instalacja liczy się jako zakończona dopiero, gdy całe to drzewo zniknie. PID -> CreationDate chroni
        # przed ponownym użyciem PID.
        $Tracked = @{}
        $GetRunTree = {
            $All = @(Get-CimInstance -ClassName Win32_Process -ErrorAction SilentlyContinue |
                    Where-Object { $_.CreationDate -and $_.CreationDate -ge $StartTime })
            $ById = @{}
            foreach ($P in $All) { $ById[[int]$P.ProcessId] = $P }
            do {
                $Added = $false
                foreach ($P in $All) {
                    $Id = [int]$P.ProcessId
                    if ($Tracked.ContainsKey($Id)) {
                        if ($null -eq $Tracked[$Id]) { $Tracked[$Id] = $P.CreationDate; continue }
                        if ($Tracked[$Id] -eq $P.CreationDate) { continue }
                        $Tracked.Remove($Id)   # PID użyty ponownie przez inny proces: to już nie nasz
                    }
                    $ParentId = [int]$P.ParentProcessId
                    $ParentNow = $ById[$ParentId]
                    $FromTrackedParent = $Tracked.ContainsKey($ParentId) -and (
                        ($null -eq $Tracked[$ParentId]) -or
                        ($ParentNow -and $ParentNow.CreationDate -eq $Tracked[$ParentId]) -or
                        (-not $ParentNow -and $Tracked[$ParentId] -le $P.CreationDate))
                    # Dołączany jest też proces z argumentem "/l=<log>" tego przebiegu (kopia przekazana przez InstallAware)
                    $CarriesLog = $P.CommandLine -and ($P.CommandLine.IndexOf("/l=$LogPath", [System.StringComparison]::OrdinalIgnoreCase) -ge 0)
                    if ($FromTrackedParent -or ($P.Name -ieq $BootstrapperName) -or $CarriesLog) {
                        $Tracked[$Id] = $P.CreationDate
                        $Added = $true
                    }
                }
            } while ($Added)
            @($All | Where-Object {
                    $Tracked.ContainsKey([int]$_.ProcessId) -and
                    (($null -eq $Tracked[[int]$_.ProcessId]) -or ($Tracked[[int]$_.ProcessId] -eq $_.CreationDate))
                } | ForEach-Object { [int]$_.ProcessId })
        }
        try {
            # Optima czyta setup.ini (plik sterujący trybem nienadzorowanym) z folderu instalatora.
            # Zapisywany tuż przed startem i usuwany po zakończeniu, bo może zawierać poświadczenia.
            if ($SetupIniBase64) {
                [System.IO.File]::WriteAllBytes($SetupIniPath, [Convert]::FromBase64String($SetupIniBase64))
            }

            # Uruchamiane przez jednorazowe zadanie Harmonogramu, a NIE jako potomek tego procesu WinRM: w sesji WinRM
            # InstallAware kończy się kodem 0 przed "Applying Changes" i niczego nie instaluje (pusta sekcja <myah>
            # w jego logu), podczas gdy to samo polecenie działa, gdy zostanie uruchomione poza WinRM.
            # Pozostałości zadań z wcześniej przerwanego przebiegu są najpierw usuwane (działające zadanie zostaje).
            Get-ScheduledTask -TaskName "$TaskPrefix*" -ErrorAction SilentlyContinue |
                Where-Object { $_.State -ne "Running" } |
                ForEach-Object { Unregister-ScheduledTask -TaskName $_.TaskName -TaskPath $_.TaskPath -Confirm:$false -ErrorAction SilentlyContinue }

            $TaskAction = New-ScheduledTaskAction -Execute ('"' + $Bootstrapper.FullName + '"') -Argument ($InstallArgs -join " ") -WorkingDirectory $InstallerDir
            $TaskPrincipal = if ($RunAs -eq "system") {
                New-ScheduledTaskPrincipal -UserId "S-1-5-18" -LogonType ServiceAccount -RunLevel Highest
            }
            else {
                # S4U: działa jako konto (admin) użyte w WinRM bez zapisywania jego hasła, bez pulpitu
                New-ScheduledTaskPrincipal -UserId ([System.Security.Principal.WindowsIdentity]::GetCurrent().Name) -LogonType S4U -RunLevel Highest
            }
            $TaskSettings = New-ScheduledTaskSettingsSet -ExecutionTimeLimit (New-TimeSpan -Seconds ($TimeoutSec + 600)) `
                -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -MultipleInstances IgnoreNew
            $null = Register-ScheduledTask -TaskName $TaskName -Action $TaskAction -Principal $TaskPrincipal -Settings $TaskSettings -Force -ErrorAction Stop
            $TaskRegistered = $true
            Start-ScheduledTask -TaskName $TaskName -ErrorAction Stop
            $TaskStarted = $true

            # Zadanie musi widocznie wystartować (działa, jest śledzony proces lub zapisano uruchomienie) w ciągu 60 s.
            # Drzewo jest przeglądane najpierw i co sekundę, aby szybkie przekazanie pracy procesowi potomnemu nie umknęło.
            $StartedBy = (Get-Date).AddSeconds(60)
            $Started = $false
            while (-not $Started -and (Get-Date) -lt $StartedBy) {
                $TreeNow = @(& $GetRunTree)
                $TaskState = [string](Get-ScheduledTask -TaskName $TaskName -ErrorAction Stop).State
                $TaskInfo = Get-ScheduledTaskInfo -TaskName $TaskName -ErrorAction Stop
                $Started = ($TreeNow.Count -gt 0) -or ($TaskState -eq "Running") -or
                    ($TaskInfo.LastRunTime -and $TaskInfo.LastRunTime -ge $StartTime.AddSeconds(-5))
                if (-not $Started) { Start-Sleep -Seconds 1 }
            }
            if (-not $Started) { throw "zadanie harmonogramu '$TaskName' nie wystartowało w ciągu 60 s (stan: $TaskState, ostatni wynik: $($TaskInfo.LastTaskResult))" }

            # Watchdog: zadanie i całe drzewo procesów tego przebiegu muszą zakończyć się przed terminem.
            # Wymagane są trzy kolejne puste odpytania, aby krótka przerwa przy przekazaniu pracy nie została uznana za koniec.
            $IdlePolls = 0
            while ($IdlePolls -lt 3) {
                # Przeglądaj drzewo przy każdym odpytaniu, aby krótkotrwałe procesy pośrednie nie ukryły swoich potomków
                $Tree = @(& $GetRunTree)
                $TaskState = [string](Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue).State
                # Zabezpieczenie na nieśledzone przekazanie pracy: log instalatora był zapisywany w ostatnich 120 s
                $LogActive = (Test-Path -LiteralPath $LogPath) -and
                    (((Get-Date) - (Get-Item -LiteralPath $LogPath).LastWriteTime).TotalSeconds -lt 120)
                $Alive = ($TaskState -eq "Running") -or ($Tree.Count -gt 0) -or $LogActive
                if ($Alive) {
                    $IdlePolls = 0
                    if ((Get-Date) -ge $Deadline) { $TimedOut = $true; break }
                }
                else {
                    $IdlePolls++
                }
                Start-Sleep -Seconds 5
            }
            $InstallEnd = Get-Date
            # Pętla kończy się do ~2 min po instalatorze (cisza w logu): użyj ostatniego zapisu logu, jeśli jest wcześniejszy
            if (Test-Path -LiteralPath $LogPath) {
                $LastLogWrite = (Get-Item -LiteralPath $LogPath).LastWriteTime
                if ($LastLogWrite -gt $StartTime -and $LastLogWrite -lt $InstallEnd) { $InstallEnd = $LastLogWrite }
            }
            $Monitored = $true

            if ($TimedOut) {
                # Zabij tylko drzewo procesów tego przebiegu (łącznie z klientami msiexec pokazującymi niewidoczne okno)
                Stop-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
                $KillIds = @(& $GetRunTree)
                foreach ($KillId in ($KillIds | Select-Object -Unique)) {
                    & taskkill.exe /PID $KillId /T /F 2>&1 | Out-Null
                }
                $ExitCode = -3
                $Notes += "TIMEOUT: instalator nadal działa po $TimeoutSec s, jego drzewo procesów zostało zabite (ukryte okno?). Zobacz MsiEvents."

                # Sama transakcja MSI działa w usłudze msiserver, poza zabitym drzewem
                $MutexDeadline = (Get-Date).AddSeconds(180)
                while ((Test-MsiBusy) -and ((Get-Date) -lt $MutexDeadline)) { Start-Sleep -Seconds 5 }
                if (Test-MsiBusy) {
                    $Notes += "OSTRZEŻENIE: Global\_MSIExecute nadal zajęty 180 s po zabiciu; Windows Installer może wymagać restartu usługi lub komputera. Optima może być zainstalowana częściowo."
                }
                else {
                    $Notes += "Transakcja Windows Installer zakończyła się po zabiciu (wycofana lub dokończona); sprawdź wersję poniżej."
                }
            }
            else {
                # LastTaskResult zawiera kod wyjścia bootstrappera (UInt32; pokazywany ze znakiem jak kod wyjścia procesu)
                $TaskResult = [uint32](Get-ScheduledTaskInfo -TaskName $TaskName -ErrorAction Stop).LastTaskResult
                $ExitCode = [System.BitConverter]::ToInt32([System.BitConverter]::GetBytes($TaskResult), 0)
                if ($TaskResult -in @(267009, 267011)) {
                    $Notes += "OSTRZEŻENIE: wynik zadania harmonogramu to $TaskResult (0x$('{0:X}' -f $TaskResult): nadal działa / nigdy nie ruszyło); rzeczywisty kod wyjścia instalatora jest nieznany."
                }
                elseif ($ExitCode -lt 0) {
                    $Notes += "OSTRZEŻENIE: wynik zadania harmonogramu 0x$('{0:X8}' -f $TaskResult) wygląda na błąd Harmonogramu zadań/logowania, instalator mógł w ogóle nie ruszyć (przy installer_run_as 'user' konto potrzebuje prawa 'Log on as a batch job' (po polsku zwykle 'Zaloguj się jako zadanie wsadowe'); spróbuj 'system')."
                }
                # Mutex obejmujący cały host: końcowa transakcja może trwać do terminu (co najmniej 60 s dłużej),
                # ale zajęty mutex sam w sobie nie jest błędem (może to być Windows Update)
                $GraceDeadline = $Deadline
                if ($GraceDeadline -lt (Get-Date).AddSeconds(60)) { $GraceDeadline = (Get-Date).AddSeconds(60) }
                while ((Test-MsiBusy) -and ((Get-Date) -lt $GraceDeadline)) { Start-Sleep -Seconds 5 }
                if (Test-MsiBusy) {
                    $Notes += "OSTRZEŻENIE: Global\_MSIExecute nadal zajęty po zakończeniu instalatora (inna instalacja albo Optima jeszcze kończy); wersja poniżej może być nieaktualna."
                }
            }
        }
        catch {
            $ExitCode = -4
            $Notes += "BŁĄD: nie udało się uruchomić lub nadzorować instalatora: $($_.Exception.Message)"
        }
        finally {
            # Nadzór nie powiódł się po starcie: nigdy nie zostawiaj działającego instalatora bez nadzoru
            if ($TaskStarted -and -not $Monitored) {
                Stop-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
                $KillIds = @(& $GetRunTree)
                foreach ($KillId in $KillIds) { & taskkill.exe /PID $KillId /T /F 2>&1 | Out-Null }
                if ($KillIds.Count -gt 0) {
                    $Notes += "Zadanie instalatora zatrzymano, a jego drzewo procesów zabito, bo nadzór nie powiódł się; Optima może być zainstalowana częściowo, sprawdź wersję poniżej."
                }
                else {
                    $Notes += "Zadanie instalatora zatrzymano; żaden proces instalatora z tego przebiegu nie działał."
                }
            }
            if ($TaskRegistered) { Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false -ErrorAction SilentlyContinue }
            if ($SetupIniBase64) { Remove-Item -LiteralPath $SetupIniPath -Force -ErrorAction SilentlyContinue }
        }
        if (-not $InstallEnd) { $InstallEnd = Get-Date }
        $InstallSeconds = [int]($InstallEnd - $StartTime).TotalSeconds

        # Sprawdź wersję zainstalowanego pliku wykonywalnego (czysty semver bez skrótu commita git)
        $Version = if (Test-Path -Path $ExePath -PathType Leaf) {
            $Pv = [string](Get-Item -Path $ExePath).VersionInfo.ProductVersion
            if ($Pv) { $Pv.Split('+')[0] } else { "nieznana" }
        }
        else {
            "Nie znaleziono"
        }

        $LogTail = if (Test-Path -Path $LogPath) {
            $Head = [byte[]]::new(2)
            $Fs = [System.IO.File]::Open($LogPath, 'Open', 'Read', 'ReadWrite')
            try { $HeadLen = $Fs.Read($Head, 0, 2) } finally { $Fs.Dispose() }
            $LogEncoding = if ($HeadLen -eq 2 -and $Head[1] -eq 0) { "Unicode" } else { "Default" }
            # Log InstallAware kończy się zamykającymi tagami XML (</myah>, <ExitScript>, ...): pokaż tylko prawdziwe linie logu
            $TailText = @(Get-Content -Path $LogPath -Encoding $LogEncoding -Tail 40 |
                    Where-Object { $_.Trim() -and ($_ -notmatch '^\s*</?[A-Za-z][\w:.-]*>\s*$') } |
                    Select-Object -Last 8) -join "`n"
            # Kluczowe znaczniki InstallAware: pusta sekcja <myah> oznacza, że instalator skończył przed "Applying Changes"
            $LogText = Get-Content -Path $LogPath -Encoding $LogEncoding -Raw
            if ($LogText -match '<myah>\s*</myah>') {
                $Notes += "INSTALLAWARE: sekcja <myah> jest pusta - instalator zakończył się przed 'Applying Changes', nic nie zainstalowano."
            }
            $EngineResult = [regex]::Matches($LogText, 'MainEngineThread is returning (-?\d+)') | Select-Object -Last 1
            if ($EngineResult) { $Notes += "MSI: MainEngineThread zwrócił $($EngineResult.Groups[1].Value) (0 = sukces, 3010 = wymagany restart)." }
            $LogText = $null
            $TailText
        }
        else {
            "Nie znaleziono pliku logu: $LogPath"
        }
        if ($Notes.Count -gt 0) {
            $LogTail = ($Notes -join "`n") + "`n" + $LogTail
        }

        [PSCustomObject]@{
            Computer          = $ComputerName
            ExitCode          = $ExitCode
            ProductVersion    = $Version
            InstallSeconds    = $InstallSeconds
            RunAs             = $RunAs
            RemoteLogPath     = $LogPath
            LogTail           = $LogTail
            BrokenMsiSources  = $BrokenSources
            MsiEvents         = @(Get-MsiInstallerEvents -Since $StartTime)
        }
    } -ArgumentList $Target.RemoteDir, $Target.RemoteExePath, $Target.RemoteSevenZipMsiPath, $BootstrapperFileName, $OptimaExePath, $Target.Computer, $SetupIniBase64, $InstallTimeoutSeconds, $InstallerExtraArgs, $CloseWarningSeconds, $CloseWarningMessage, $InstallerRunAs

    $InstallJobs += [PSCustomObject]@{
        Computer     = $Target.Computer
        Session      = $Target.Session
        KeepAlivePid = $Target.KeepAlivePid
        Credential   = $Target.Credential
        Job          = $Job
    }
    Write-Host "  [JOB] Uruchomiono równoległy job rozpakowania i instalacji dla $($Target.Computer) (ID joba: $($Job.Id))" -ForegroundColor DarkGray
}

# ================= FAZA 3: OCZEKIWANIE, ZBIERANIE LOGÓW I ZATRZYMANIE KEEPALIVE =================
Write-Host "`nCzekam na zakończenie wszystkich jobów instalacji (kropka co 5 s, linia statusu co minutę)..." -ForegroundColor Cyan
$WaitStart = Get-Date
$ReportedDone = @{}
$Dots = 0
Write-Host -NoNewline "  "
while ($true) {
    $Elapsed = (Get-Date) - $WaitStart
    foreach ($Item in $InstallJobs) {
        if (-not $ReportedDone.ContainsKey($Item.Computer) -and $Item.Job.State -in @("Completed", "Failed", "Stopped")) {
            $ReportedDone[$Item.Computer] = $true
            Write-Host ""
            Write-Host ("  [DONE] {0} job zakończony po {1} ({2})" -f $Item.Computer, $Elapsed.ToString("hh\:mm\:ss"), $Item.Job.State) -ForegroundColor DarkGray
            Write-Host -NoNewline "  "
            $Dots = 0
        }
    }
    if ($ReportedDone.Count -ge $InstallJobs.Count -or $Elapsed.TotalSeconds -ge $JobWaitSeconds) { break }
    Write-Host -NoNewline "."
    $Dots++
    if ($Dots -ge 12) {
        $Running = @($InstallJobs | Where-Object { -not $ReportedDone.ContainsKey($_.Computer) } | ForEach-Object { $_.Computer })
        Write-Host (" {0} w toku: {1}" -f $Elapsed.ToString("hh\:mm\:ss"), ($Running -join ", ")) -ForegroundColor DarkGray
        Write-Host -NoNewline "  "
        $Dots = 0
    }
    Start-Sleep -Seconds 5
}
Write-Host ""

Write-Host "`n================ PODSUMOWANIE INSTALACJI ================" -ForegroundColor Cyan
foreach ($Item in $InstallJobs) {
    if ($Item.Job.State -notin @("Completed", "Failed", "Stopped")) {
        Write-Warning "[$($Item.Computer)] Job nie zakończył się po $JobWaitSeconds s (stan: $($Item.Job.State)) - zatrzymuję go. Sprawdź host ręcznie."
        Stop-Job -Job $Item.Job -ErrorAction SilentlyContinue
    }
    $Result = Receive-Job -Job $Item.Job -ErrorAction SilentlyContinue
    $LocalLogFile = Join-Path -Path $LocalLogDir -ChildPath "$($Item.Computer)_optima_msi.log"

    if ($Result) {
        $ActualParsed = ConvertTo-OptimaVersion -Text $Result.ProductVersion
        $VersionOk = [bool]($ActualParsed -and ($ActualParsed -ge $ExpectedVersion))
        # Kody wyjścia InstallAware są zdefiniowane przez pakiet; zainstalowana wersja jest głównym sygnałem sukcesu
        $Color = if ($VersionOk -and $Result.ExitCode -in @(0, 3010)) { "Green" } elseif ($VersionOk) { "Yellow" } else { "Red" }
        if (-not $VersionOk) { $FailedHosts++ }
        $Duration = if ($Item.Job.PSBeginTime -and $Item.Job.PSEndTime) { ($Item.Job.PSEndTime - $Item.Job.PSBeginTime).ToString("hh\:mm\:ss") } else { "n/d" }
        $InstallTime = if ($null -ne $Result.InstallSeconds) { [TimeSpan]::FromSeconds($Result.InstallSeconds).ToString("hh\:mm\:ss") } else { "n/d" }
        Write-Host "`n[$($Item.Computer)] Kod wyjścia: $($Result.ExitCode) | Wersja: $($Result.ProductVersion) | Zgodna: $VersionOk | Job: $Duration | Instalator: $InstallTime$(if ($Result.RunAs) { " (jako $($Result.RunAs))" })" -ForegroundColor $Color

        # Pobierz pełny log MSI z hosta zdalnego
        try {
            if (Test-Path -Path $LocalLogFile) { Remove-Item -Path $LocalLogFile -Force -ErrorAction SilentlyContinue }
            Copy-Item -Path $Result.RemoteLogPath -Destination $LocalLogFile -FromSession $Item.Session -Force -ErrorAction Stop
            Write-Host "  [LOG] Zapisano pełny log w: $LocalLogFile" -ForegroundColor DarkGray
        }
        catch {
            Write-Warning "  [LOG] Nie udało się pobrać logu z hosta: $($_.Exception.Message)"
        }

        Write-Host "  --- Koniec logu ---" -ForegroundColor DarkGray
        Write-Host $Result.LogTail

        if ($Result.ExitCode -eq 3010) {
            Write-Host "  [REBOOT] Instalator zażądał restartu (3010)." -ForegroundColor Yellow
        }
        $Broken = @($Result.BrokenMsiSources | Where-Object { $_ })
        $NoSourceFile = Join-Path -Path $LocalLogDir -ChildPath "$($Item.Computer)_msi_nosource.txt"
        # Wyniki wczesnego zakończenia nie zawierają skanu; poprzednia lista zostaje wtedy zachowana
        if ($Broken.Count -eq 0 -and $Result.PSObject.Properties["BrokenMsiSources"]) { Remove-Item -LiteralPath $NoSourceFile -Force -ErrorAction SilentlyContinue }
        if ($Broken.Count -gt 0) {
            try {
                $Broken | Set-Content -Path $NoSourceFile -Encoding UTF8 -ErrorAction Stop
                $NoSourceWhere = "lista: $NoSourceFile"
            }
            catch { $NoSourceWhere = "nie udało się zapisać listy: $($_.Exception.Message)" }
            Write-Host "  [MSI-NOSOURCE] Zainstalowane produkty MSI bez folderu źródłowego: $($Broken.Count) (nieszkodliwe, dopóki nie trzeba naprawy - patrz TIMEOUT / MsiEvents); $NoSourceWhere" -ForegroundColor DarkGray
        }
        $MsiEvents = @($Result.MsiEvents | Where-Object { $_ })
        if ($MsiEvents.Count -gt 0) {
            Write-Host "  --- Ostrzeżenia/błędy MsiInstaller podczas instalacji ---" -ForegroundColor DarkGray
            $MsiEvents | ForEach-Object { Write-Host "    $_" }
        }
    }
    else {
        Write-Error "`n[$($Item.Computer)] Job nie zwrócił wyniku. Stan: $($Item.Job.State)"
        $Reason = @($Item.Job.ChildJobs | ForEach-Object { $_.JobStateInfo.Reason } | Where-Object { $_ }) | Select-Object -First 1
        if ($Reason) { Write-Host "  Przyczyna: $($Reason.Message)" -ForegroundColor Red }

        # Host mógł się zrestartować (restart wymuszony przez instalator) lub łącze padło: odczytaj wersję ponownie
        $VersionOk = $false
        $ProbeSession = $null
        try {
            if ($Item.Session -and $Item.Session.State -eq "Opened") {
                $ProbeSession = $Item.Session
            }
            else {
                $PortUntil = (Get-Date).AddSeconds(300)
                while (-not (Test-TcpPort -ComputerName $Item.Computer -Port $WinRmPort) -and ((Get-Date) -lt $PortUntil)) {
                    Write-Host "  [VER] Czekam na WinRM na $($Item.Computer) (host może się restartować)..." -ForegroundColor DarkGray
                    Start-Sleep -Seconds 15
                }
                $ProbeSession = New-HostSession -ComputerName $Item.Computer -Credential $Item.Credential -Port $WinRmPort -Attempts 3
            }
            $NowVersion = Invoke-Command -Session $ProbeSession -ScriptBlock {
                param ($ExePath)
                if (Test-Path -Path $ExePath -PathType Leaf) {
                    $Pv = [string](Get-Item -Path $ExePath).VersionInfo.ProductVersion
                    if ($Pv) { $Pv.Split('+')[0] } else { "nieznana" }
                }
            } -ArgumentList $OptimaExePath -ErrorAction Stop
            $NowParsed = ConvertTo-OptimaVersion -Text $NowVersion
            $VersionOk = [bool]($NowParsed -and ($NowParsed -ge $ExpectedVersion))
            Write-Host "  [VER] Wersja na hoście teraz: $NowVersion | Zgodna: $VersionOk" -ForegroundColor $(if ($VersionOk) { "Yellow" } else { "Red" })
        }
        catch {
            Write-Warning "  [VER] Nie udało się ponownie odczytać wersji na $($Item.Computer): $($_.Exception.Message)"
        }
        finally {
            if ($ProbeSession -and $ProbeSession -ne $Item.Session) { Remove-PSSession -Session $ProbeSession -ErrorAction SilentlyContinue }
        }
        if (-not $VersionOk) { $FailedHosts++ }
    }
    $Phase3Ok[$Item.Computer] = $VersionOk

    # Zatrzymaj proces keepalive w tle, aby host mógł znów normalnie zasypiać
    if ($Item.KeepAlivePid) {
        if (Stop-RemoteKeepAlive -Session $Item.Session -KeepAlivePid $Item.KeepAlivePid) {
            Write-Host "  [PWR] Zatrzymano proces keepalive w tle (PID: $($Item.KeepAlivePid))." -ForegroundColor DarkGray
        }
        else {
            Write-Host "  [PWR] Nie udało się potwierdzić zatrzymania keepalive (PID: $($Item.KeepAlivePid)); zakończy się sam w ciągu $([int]($KeepAliveMaxSeconds / 3600)) h." -ForegroundColor DarkYellow
        }
    }

    Remove-Job -Job $Item.Job -Force -ErrorAction SilentlyContinue
    Remove-PSSession -Session $Item.Session -ErrorAction SilentlyContinue
}

# ================= FAZA 4: KOŃCOWE SPRAWDZENIE WERSJI W FOLDERZE OPTIMY =================
# Każdy host, który przeszedł instalację, jest sprawdzany ponownie w nowej sesji, po jobach,
# zatrzymaniu keepalive i ewentualnym restarcie wymuszonym przez instalator. Ten werdykt zastępuje werdykt fazy 3;
# host, którego nie da się sprawdzić, liczy się jako niepowodzenie.
Write-Host "`n================ KOŃCOWE SPRAWDZENIE WERSJI ($OptimaExePath, oczekiwana >= $ExpectedVersion) ================" -ForegroundColor Cyan
foreach ($Entry in $HostList) {
    $Computer = $Entry.Name
    $Item = $InstallJobs | Where-Object { $_.Computer -eq $Computer } | Select-Object -First 1
    if (-not $Item) {
        if ($UpToDateHosts.ContainsKey($Computer)) {
            Write-Host ("  {0,-18} {1,-16} OK (już aktualny, nie instalowano w tym przebiegu)" -f $Computer, $UpToDateHosts[$Computer]) -ForegroundColor Green
        }
        else {
            Write-Host ("  {0,-18} {1,-16} NIE ZAINSTALOWANO (błąd lub pominięty na etapie przygotowania, patrz wyżej)" -f $Computer, "-") -ForegroundColor Red
        }
        continue
    }

    $FinalVersion = $null
    $FinalError = $null
    # Do 3 prób: host może się zrestartować (wymuszone przez instalator lub oczekujące 3010) zaraz po udanej próbie
    for ($VerifyAttempt = 1; $VerifyAttempt -le 3 -and $null -eq $FinalVersion; $VerifyAttempt++) {
        $FinalError = $null
        $VerifySession = $null
        try {
            # Instalator mógł zrestartować host: daj mu do 5 min, potem spróbuj Wake-on-LAN
            $PortUntil = (Get-Date).AddSeconds(300)
            while (-not (Test-TcpPort -ComputerName $Computer -Port $WinRmPort) -and ((Get-Date) -lt $PortUntil)) {
                Write-Host "  [VERIFY] Czekam na WinRM na $Computer..." -ForegroundColor DarkGray
                Start-Sleep -Seconds 15
            }
            if (-not (Test-TcpPort -ComputerName $Computer -Port $WinRmPort)) {
                if (-not (Wait-HostWakeUp -ComputerName $Computer -MacAddress $Entry.Mac -Port $WinRmPort -IntervalSec $PollIntervalSeconds -Retries $MaxRetries -Broadcast $BroadcastAddress)) {
                    throw "port WinRM $WinRmPort nieosiągalny"
                }
            }
            $VerifySession = New-HostSession -ComputerName $Computer -Credential $Item.Credential -Port $WinRmPort -Attempts 3
            $FinalVersion = Invoke-Command -Session $VerifySession -ScriptBlock {
                param ($ExePath)
                if (Test-Path -LiteralPath $ExePath -PathType Leaf) {
                    $Pv = [string](Get-Item -LiteralPath $ExePath).VersionInfo.ProductVersion
                    if ($Pv) { $Pv.Split('+')[0] } else { "nieznana" }
                }
                else {
                    "Nie znaleziono"
                }
            } -ArgumentList $OptimaExePath -ErrorAction Stop
        }
        catch {
            $FinalError = $_.Exception.Message
            if ($VerifyAttempt -lt 3) {
                Write-Host "  [VERIFY] Sprawdzenie $Computer nie powiodło się ($FinalError); ponawiam za 30 s ($VerifyAttempt/3)..." -ForegroundColor DarkGray
                Start-Sleep -Seconds 30
            }
        }
        finally {
            if ($VerifySession) { Remove-PSSession -Session $VerifySession -ErrorAction SilentlyContinue }
        }
    }

    $FinalParsed = ConvertTo-OptimaVersion -Text $FinalVersion
    $FinalOk = [bool]($FinalParsed -and ($FinalParsed -ge $ExpectedVersion))
    $WasOk = [bool]$Phase3Ok[$Computer]
    if ($FinalOk -and -not $WasOk) { $FailedHosts-- }
    elseif (-not $FinalOk -and $WasOk) { $FailedHosts++ }

    if ($FinalOk) {
        Write-Host ("  {0,-18} {1,-16} OK" -f $Computer, $FinalVersion) -ForegroundColor Green
    }
    elseif ($FinalError) {
        Write-Host ("  {0,-18} {1,-16} NIE ZWERYFIKOWANO: {2}" -f $Computer, "?", $FinalError) -ForegroundColor Red
    }
    else {
        Write-Host ("  {0,-18} {1,-16} ZŁA WERSJA" -f $Computer, $FinalVersion) -ForegroundColor Red
    }
}

Write-Host "`nGotowe." -ForegroundColor Cyan
}
finally {
    foreach ($LeftJob in @($InstallJobs | ForEach-Object { $_.Job })) {
        if ($LeftJob -and $LeftJob.State -eq "Running") { Stop-Job -Job $LeftJob -ErrorAction SilentlyContinue }
    }
    $Leftovers = @($ActiveSessions)
    if ($Session) { $Leftovers += [PSCustomObject]@{ Session = $Session; KeepAlivePid = $KeepAlivePid } }
    foreach ($Left in $Leftovers) {
        if ($Left.Session -and $Left.Session.State -eq "Opened") {
            $null = Stop-RemoteKeepAlive -Session $Left.Session -KeepAlivePid $Left.KeepAlivePid
            Remove-PSSession -Session $Left.Session -ErrorAction SilentlyContinue
        }
    }
}

if ($FailedHosts -gt 0) {
    Write-Warning "$FailedHosts host(ów) nie zaktualizowano lub nie zweryfikowano - patrz KOŃCOWE SPRAWDZENIE WERSJI powyżej."
    exit 1
}
exit 0
