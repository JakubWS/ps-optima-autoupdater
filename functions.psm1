# functions.psm1 - funkcje pomocnicze dla autoupdate.ps1 (zdalna aktualizacja Comarch ERP Optima)
# Copyright (c) 2026 Jakub Stępień
# Licencja: MIT (pełny tekst w pliku LICENSE) | SPDX-License-Identifier: MIT
#
# Moduł jest ładowany przez autoupdate.ps1 (Import-Module) i nie jest przeznaczony do samodzielnego użycia.
# Funkcje uruchamiane NA HOSTACH (wewnątrz Invoke-Command) zostają w autoupdate.ps1, bo moduł
# istnieje tylko na serwerze.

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
        [int]$MaxCopyAttempts = 2,
        [int]$KeepAliveMaxSeconds = 14400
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

# Parsuje "2027.1.1.7636" (już bez "+<commit>") na [version]; $null, jeśli nie da się sparsować
function ConvertTo-OptimaVersion {
    param ([string]$Text)
    $Parsed = $null
    if ($Text -and [version]::TryParse($Text.Trim(), [ref]$Parsed)) { return $Parsed }
    return $null
}

Export-ModuleMember -Function ConvertFrom-SimpleYaml, Get-StoredCredential, Save-StoredCredential, Test-TcpPort, Test-HostReachable, Wait-HostWakeUp, New-HostSession, Start-RemoteKeepAlive, Stop-RemoteKeepAlive, Copy-FileWithWakeRetry, ConvertTo-OptimaVersion -Variable AuthErrorPattern
