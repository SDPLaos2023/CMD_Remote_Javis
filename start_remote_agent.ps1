param (
    [string]$GatewayUrl = "",
    [string]$DeviceName = "",
    [switch]$ConfigureDbProfile,
    [string]$DbProfileName = "",
    [string]$DbConnectionString = "",
    [int]$PollIntervalSec = 3,
    [double]$IdleTimeoutMinutes = 300
)

$ErrorActionPreference = "Stop"
$script:AgentVersion = "2.7.3"

$script:PidLockFile = Join-Path $env:TEMP "bb_javis_agent.pid"
if (-not $ConfigureDbProfile.IsPresent) {
    try {
        if (Test-Path -LiteralPath $script:PidLockFile) {
            $rawPid = Get-Content -LiteralPath $script:PidLockFile -Raw -ErrorAction SilentlyContinue
            $oldPid = 0
            if ($rawPid -and [int]::TryParse($rawPid.Trim(), [ref]$oldPid) -and $oldPid -gt 0 -and $oldPid -ne $PID) {
                $oldProc = Get-Process -Id $oldPid -ErrorAction SilentlyContinue
                if ($oldProc -and ($oldProc.ProcessName -ieq "powershell" -or $oldProc.ProcessName -ieq "pwsh")) {
                    Stop-Process -Id $oldPid -Force -ErrorAction SilentlyContinue
                    Start-Sleep -Milliseconds 300
                }
            }
        }
        [System.IO.File]::WriteAllText($script:PidLockFile, $PID.ToString())
    } catch {}
}

$script:IsAdmin = $false
try {
    $wp = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
    $script:IsAdmin = $wp.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
} catch {}
$script:PrivilegeLabel = if ($script:IsAdmin) { "ADMIN" } else { "USER" }

function Show-JavisStartupProgress {
    param(
        [int]$Percent = 0,
        [string]$Step = "",
        [switch]$Clear
    )
    try {
        if ($Clear.IsPresent) {
            [Console]::Write("`r" + (" " * 76) + "`r")
            return
        }
        $p = [Math]::Max(0, [Math]::Min(100, $Percent))
        $filled = [int][Math]::Floor($p / 5)
        $bar = ("#" * $filled) + ("-" * (20 - $filled))
        $pctText = $p.ToString().PadLeft(3)
        $line = "[$bar] $pctText% - $Step"
        if ($line.Length -gt 75) { $line = $line.Substring(0, 75) }
        [Console]::Write("`r" + $line.PadRight(76))
    } catch {}
}

function Ensure-JavisWin32Api {
    if (-not ("BBJavisWin32" -as [type])) {
        Add-Type -TypeDefinition @"
using System;
using System.Text;
using System.Runtime.InteropServices;
public static class BBJavisWin32 {
    public delegate bool EnumWindowsProc(IntPtr hWnd, IntPtr lParam);
    [DllImport("kernel32.dll")]
    public static extern IntPtr GetConsoleWindow();
    [DllImport("kernel32.dll")]
    public static extern bool SetProcessWorkingSetSize(IntPtr hProcess, IntPtr dwMinimumWorkingSetSize, IntPtr dwMaximumWorkingSetSize);
    [DllImport("user32.dll")]
    public static extern bool IsIconic(IntPtr hWnd);
    [DllImport("user32.dll")]
    public static extern bool IsWindow(IntPtr hWnd);
    [DllImport("user32.dll")]
    public static extern bool IsWindowVisible(IntPtr hWnd);
    [DllImport("user32.dll")]
    public static extern bool ShowWindow(IntPtr hWnd, int nCmdShow);
    [DllImport("user32.dll")]
    public static extern bool SetForegroundWindow(IntPtr hWnd);
    [DllImport("user32.dll")]
    public static extern IntPtr GetAncestor(IntPtr hWnd, uint gaFlags);
    [DllImport("user32.dll")]
    public static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll")]
    public static extern uint GetWindowThreadProcessId(IntPtr hWnd, out uint lpdwProcessId);
    [DllImport("user32.dll")]
    public static extern bool EnumWindows(EnumWindowsProc lpEnumFunc, IntPtr lParam);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    public static extern int GetWindowText(IntPtr hWnd, StringBuilder lpString, int nMaxCount);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    public static extern int GetWindowTextLength(IntPtr hWnd);

    public static IntPtr FindVisibleWindowByTitle(string needle, IntPtr excludeHwnd) {
        IntPtr found = IntPtr.Zero;
        if (string.IsNullOrEmpty(needle)) return found;
        EnumWindows((hWnd, lParam) => {
            if (hWnd == excludeHwnd) return true;
            if (!IsWindowVisible(hWnd)) return true;
            int len = GetWindowTextLength(hWnd);
            if (len <= 0) return true;
            StringBuilder sb = new StringBuilder(len + 1);
            GetWindowText(hWnd, sb, sb.Capacity);
            if (sb.ToString().IndexOf(needle, StringComparison.OrdinalIgnoreCase) >= 0) {
                found = hWnd;
                return false;
            }
            return true;
        }, IntPtr.Zero);
        return found;
    }
}
"@ -ErrorAction Stop
    }
}

function Get-JavisHostWindowHandle {
    param([IntPtr]$ExcludeHwnd = [IntPtr]::Zero)
    Ensure-JavisWin32Api
    $consoleHwnd = [BBJavisWin32]::GetConsoleWindow()
    $isWt = -not [string]::IsNullOrWhiteSpace($env:WT_SESSION)
    $consoleVisible = ($consoleHwnd -ne [IntPtr]::Zero) -and [BBJavisWin32]::IsWindowVisible($consoleHwnd)

    # 1. Unique Window Title Match via Top-Level EnumWindows (works across WindowsTerminal, conhost, cmd, OpenConsole)
    if ([Environment]::UserInteractive) {
        $origRawTitle = $null
        $origConTitle = $null
        $tag = "BB_JAVIS_INIT_$PID"
        try {
            try { $origRawTitle = $Host.UI.RawUI.WindowTitle } catch {}
            try { $origConTitle = [Console]::Title } catch {}
            try { $Host.UI.RawUI.WindowTitle = $tag } catch {}
            try { [Console]::Title = $tag } catch {}
            Start-Sleep -Milliseconds 80
            $titleHwnd = [BBJavisWin32]::FindVisibleWindowByTitle($tag, $ExcludeHwnd)
            if ($titleHwnd -eq [IntPtr]::Zero) {
                Start-Sleep -Milliseconds 70
                $titleHwnd = [BBJavisWin32]::FindVisibleWindowByTitle($tag, $ExcludeHwnd)
            }
            if ($titleHwnd -ne [IntPtr]::Zero) {
                return $titleHwnd
            }
        } catch {
        } finally {
            if ($null -ne $origRawTitle) { try { $Host.UI.RawUI.WindowTitle = $origRawTitle } catch {} }
            elseif ($null -ne $origConTitle) { try { [Console]::Title = $origConTitle } catch {} }
        }
    }

    # 2. Foreground WindowsTerminal check when WT_SESSION is present
    if ($isWt) {
        try {
            $fgHwnd = [BBJavisWin32]::GetForegroundWindow()
            if ($fgHwnd -ne [IntPtr]::Zero -and $fgHwnd -ne $ExcludeHwnd) {
                [uint32]$fgPid = 0
                [void][BBJavisWin32]::GetWindowThreadProcessId($fgHwnd, [ref]$fgPid)
                if ($fgPid -gt 0) {
                    $fgProc = Get-Process -Id $fgPid -ErrorAction SilentlyContinue
                    if ($fgProc -and $fgProc.ProcessName -eq "WindowsTerminal") {
                        return $fgHwnd
                    }
                }
            }
        } catch {}
    }

    # 3. Parent process chain (powershell -> cmd -> OpenConsole -> WindowsTerminal)
    try {
        $curPid = $PID
        for ($depth = 0; $depth -lt 10; $depth++) {
            $parentId = 0
            try {
                $cimProc = Get-CimInstance -ClassName Win32_Process -Filter "ProcessId=$curPid" -ErrorAction Stop
                if ($cimProc -and $cimProc.ParentProcessId) { $parentId = [int]$cimProc.ParentProcessId }
            } catch {
                try {
                    $wmiProc = Get-WmiObject -Class Win32_Process -Filter "ProcessId=$curPid" -ErrorAction SilentlyContinue
                    if ($wmiProc -and $wmiProc.ParentProcessId) { $parentId = [int]$wmiProc.ParentProcessId }
                } catch {}
            }
            if ($parentId -le 0 -or $parentId -eq $curPid) { break }
            $curPid = $parentId
            $pObj = Get-Process -Id $curPid -ErrorAction SilentlyContinue
            if ($pObj -and $pObj.MainWindowHandle -ne [IntPtr]::Zero -and $pObj.MainWindowHandle -ne $ExcludeHwnd) {
                if ($pObj.ProcessName -eq "WindowsTerminal" -or (-not $consoleVisible -and $pObj.ProcessName -ne "explorer")) {
                    return $pObj.MainWindowHandle
                }
            }
        }
    } catch {}

    # 4. Fallback WindowsTerminal process if running under WT or hidden ConPTY
    if ($isWt -or -not $consoleVisible) {
        try {
            $wtProc = Get-Process -Name "WindowsTerminal" -ErrorAction SilentlyContinue |
                Where-Object { $_.MainWindowHandle -ne [IntPtr]::Zero -and $_.MainWindowHandle -ne $ExcludeHwnd } |
                Select-Object -First 1
            if ($wtProc) { return $wtProc.MainWindowHandle }
        } catch {}
    }

    # 5. Classic console fallback: GA_ROOTOWNER (3) -> GA_ROOT (2) -> GetConsoleWindow()
    if ($consoleHwnd -ne [IntPtr]::Zero) {
        try {
            $ownerHwnd = [BBJavisWin32]::GetAncestor($consoleHwnd, 3)
            if ($ownerHwnd -ne [IntPtr]::Zero -and $ownerHwnd -ne $ExcludeHwnd) { return $ownerHwnd }
            $rootHwnd = [BBJavisWin32]::GetAncestor($consoleHwnd, 2)
            if ($rootHwnd -ne [IntPtr]::Zero -and $rootHwnd -ne $ExcludeHwnd) { return $rootHwnd }
        } catch {}
    }
    return $consoleHwnd
}

$script:InitialHostHwnd = [IntPtr]::Zero
if ([Environment]::UserInteractive -and -not $ConfigureDbProfile.IsPresent) {
    try { $script:InitialHostHwnd = Get-JavisHostWindowHandle } catch {}
}

Show-JavisStartupProgress -Percent 10 -Step "Initializing BB_JAVIS v$($script:AgentVersion)..."

try {
    $OutputEncoding = [System.Text.Encoding]::UTF8
    [Console]::OutputEncoding = [System.Text.Encoding]::UTF8
} catch {}

try {
    [System.Net.ServicePointManager]::SecurityProtocol = 3072 -bor 768 -bor 192
    [System.Net.ServicePointManager]::DefaultConnectionLimit = 128
    [System.Net.ServicePointManager]::Expect100Continue = $false
    [System.Net.ServicePointManager]::MaxServicePointIdleTime = 5000
} catch {}

Show-JavisStartupProgress -Percent 25 -Step "Loading security & console modules..."

try {
    Add-Type -AssemblyName System.IO.Compression.FileSystem -ErrorAction SilentlyContinue
    Add-Type -AssemblyName System.Security -ErrorAction SilentlyContinue
} catch {}

# __BEGIN_JAVIS_LIB__
# BB_JAVIS Shared Cryptographic, SQL Guard & Audit Library (Pure ASCII, PowerShell 5.1 / .NET 4.x)
try { Add-Type -AssemblyName System.Security -ErrorAction SilentlyContinue } catch {}

function New-JavisRandomBytes {
    param([int]$Length = 32)
    $bytes = New-Object byte[] $Length
    $rng = New-Object System.Security.Cryptography.RNGCryptoServiceProvider
    try {
        $rng.GetBytes($bytes)
    } finally {
        $rng.Dispose()
    }
    return ,$bytes
}

function Get-JavisSha256Hex {
    param([string]$Text)
    if ($null -eq $Text) { $Text = "" }
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        $hash = $sha.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($Text))
        return (($hash | ForEach-Object { $_.ToString("x2") }) -join "")
    } finally {
        $sha.Dispose()
    }
}

function Test-JavisFixedTimeEquals {
    param([byte[]]$A, [byte[]]$B)
    if ($null -eq $A -or $null -eq $B -or $A.Length -ne $B.Length) { return $false }
    $diff = 0
    for ($i = 0; $i -lt $A.Length; $i++) {
        $diff = $diff -bor ($A[$i] -bxor $B[$i])
    }
    return ($diff -eq 0)
}

function New-JavisRsaKeyPair {
    $rsa = New-Object System.Security.Cryptography.RSACryptoServiceProvider(2048)
    try {
        $rsa.PersistKeyInCsp = $false
        return @{
            PublicXml  = $rsa.ToXmlString($false)
            PrivateXml = $rsa.ToXmlString($true)
        }
    } finally {
        $rsa.Dispose()
    }
}

function Protect-JavisLocalSecret {
    param(
        [Parameter(Mandatory = $true)][string]$PlainText,
        [ValidateSet("CurrentUser", "LocalMachine")][string]$Scope = "CurrentUser"
    )
    $dpScope = if ($Scope -eq "LocalMachine") {
        [System.Security.Cryptography.DataProtectionScope]::LocalMachine
    } else {
        [System.Security.Cryptography.DataProtectionScope]::CurrentUser
    }
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($PlainText)
    $protected = [System.Security.Cryptography.ProtectedData]::Protect($bytes, $null, $dpScope)
    return [Convert]::ToBase64String($protected)
}

function Unprotect-JavisLocalSecret {
    param(
        [Parameter(Mandatory = $true)][string]$ProtectedBase64,
        [ValidateSet("CurrentUser", "LocalMachine")][string]$Scope = "CurrentUser"
    )
    $dpScope = if ($Scope -eq "LocalMachine") {
        [System.Security.Cryptography.DataProtectionScope]::LocalMachine
    } else {
        [System.Security.Cryptography.DataProtectionScope]::CurrentUser
    }
    $protected = [Convert]::FromBase64String($ProtectedBase64)
    $bytes = [System.Security.Cryptography.ProtectedData]::Unprotect($protected, $null, $dpScope)
    return [System.Text.Encoding]::UTF8.GetString($bytes)
}

function Protect-JavisPayload {
    param(
        [Parameter(Mandatory = $true)][string]$PlainJson,
        [Parameter(Mandatory = $true)][string]$RecipientPubXml,
        [Parameter(Mandatory = $true)][string]$SenderPrivXml,
        [Parameter(Mandatory = $true)][string]$JobId,
        [string]$TimestampUtc = ""
    )

    if ([string]::IsNullOrWhiteSpace($TimestampUtc)) {
        $TimestampUtc = [DateTime]::UtcNow.ToString("yyyy-MM-ddTHH:mm:ssZ")
    }

    $aesKey = New-JavisRandomBytes -Length 32
    $hmacKey = New-JavisRandomBytes -Length 32
    $iv = New-JavisRandomBytes -Length 16

    $aes = New-Object System.Security.Cryptography.AesManaged
    $aes.KeySize = 256
    $aes.Mode = [System.Security.Cryptography.CipherMode]::CBC
    $aes.Padding = [System.Security.Cryptography.PaddingMode]::PKCS7
    $aes.Key = $aesKey
    $aes.IV = $iv

    $plainBytes = [System.Text.Encoding]::UTF8.GetBytes($PlainJson)
    $cmpMode = $null
    if ($plainBytes.Length -gt 2048) {
        $gzMs = New-Object System.IO.MemoryStream
        $gzStream = $null
        try {
            $gzStream = New-Object System.IO.Compression.GZipStream($gzMs, [System.IO.Compression.CompressionMode]::Compress, $true)
            $gzStream.Write($plainBytes, 0, $plainBytes.Length)
            $gzStream.Close()
            $gzStream = $null
            $plainBytes = $gzMs.ToArray()
            $cmpMode = "gzip"
        } finally {
            if ($gzStream) { try { $gzStream.Dispose() } catch {} }
            try { $gzMs.Dispose() } catch {}
        }
    }
    $ctBytes = $null
    $enc = $aes.CreateEncryptor()
    try {
        $ctBytes = $enc.TransformFinalBlock($plainBytes, 0, $plainBytes.Length)
    } finally {
        $enc.Dispose()
        $aes.Dispose()
    }

    # Encrypt-then-MAC: HMAC-SHA256 over (iv || ct)
    $macInput = New-Object byte[] ($iv.Length + $ctBytes.Length)
    [Buffer]::BlockCopy($iv, 0, $macInput, 0, $iv.Length)
    [Buffer]::BlockCopy($ctBytes, 0, $macInput, $iv.Length, $ctBytes.Length)

    $hmac = New-Object System.Security.Cryptography.HMACSHA256 -ArgumentList (,$hmacKey)
    try {
        $macBytes = $hmac.ComputeHash($macInput)
    } finally {
        $hmac.Dispose()
    }

    # Wrap (aesKey || hmacKey) with recipient RSA-2048 OAEP
    $keyBlob = New-Object byte[] 64
    [Buffer]::BlockCopy($aesKey, 0, $keyBlob, 0, 32)
    [Buffer]::BlockCopy($hmacKey, 0, $keyBlob, 32, 32)

    $rsaEnc = New-Object System.Security.Cryptography.RSACryptoServiceProvider
    try {
        $rsaEnc.PersistKeyInCsp = $false
        $rsaEnc.FromXmlString($RecipientPubXml)
        $ekBytes = $rsaEnc.Encrypt($keyBlob, $true)
    } finally {
        $rsaEnc.Dispose()
    }

    $ekB64 = [Convert]::ToBase64String($ekBytes)
    $ivB64 = [Convert]::ToBase64String($iv)
    $ctB64 = [Convert]::ToBase64String($ctBytes)
    $macB64 = [Convert]::ToBase64String($macBytes)

    $canonical = "2|$TimestampUtc|$JobId|$ekB64|$ivB64|$ctB64|$macB64"
    $rsaSign = New-Object System.Security.Cryptography.RSACryptoServiceProvider
    try {
        $rsaSign.PersistKeyInCsp = $false
        $rsaSign.FromXmlString($SenderPrivXml)
        $sigBytes = $rsaSign.SignData([System.Text.Encoding]::UTF8.GetBytes($canonical), "SHA256")
        $sigB64 = [Convert]::ToBase64String($sigBytes)
    } finally {
        $rsaSign.Dispose()
    }

    $envHash = @{
        v      = 2
        ts     = $TimestampUtc
        job_id = $JobId
        ek     = $ekB64
        iv     = $ivB64
        ct     = $ctB64
        mac    = $macB64
        sig    = $sigB64
    }
    if ($cmpMode) {
        $envHash.cmp = $cmpMode
    }
    return ($envHash | ConvertTo-Json -Compress)
}

function Unprotect-JavisPayload {
    param(
        [Parameter(Mandatory = $true)]$Envelope,
        [Parameter(Mandatory = $true)][string]$RecipientPrivXml,
        [Parameter(Mandatory = $true)][string]$ExpectedSenderPubXml,
        [Parameter(Mandatory = $true)][string]$ExpectedJobId,
        [int]$MaxSkewSec = 300
    )

    if (-not $Envelope -or $Envelope.v -ne 2) {
        throw "Unsupported or missing E2E envelope version."
    }
    if ($Envelope.job_id -ne $ExpectedJobId) {
        throw "Envelope job_id mismatch."
    }

    $tsUtc = [DateTime]::Parse($Envelope.ts).ToUniversalTime()
    $skew = [Math]::Abs(([DateTime]::UtcNow - $tsUtc).TotalSeconds)
    if ($skew -gt $MaxSkewSec) {
        throw "Envelope timestamp outside allowed clock skew (${MaxSkewSec}s)."
    }

    # Verify RSA-SHA256 sender signature before decrypting
    $canonical = "2|$($Envelope.ts)|$($Envelope.job_id)|$($Envelope.ek)|$($Envelope.iv)|$($Envelope.ct)|$($Envelope.mac)"
    $sigBytes = [Convert]::FromBase64String($Envelope.sig)
    $rsaVerify = New-Object System.Security.Cryptography.RSACryptoServiceProvider
    try {
        $rsaVerify.PersistKeyInCsp = $false
        $rsaVerify.FromXmlString($ExpectedSenderPubXml)
        $sigValid = $rsaVerify.VerifyData([System.Text.Encoding]::UTF8.GetBytes($canonical), "SHA256", $sigBytes)
    } finally {
        $rsaVerify.Dispose()
    }
    if (-not $sigValid) {
        throw "Invalid sender signature."
    }

    # Unwrap aesKey || hmacKey
    $ekBytes = [Convert]::FromBase64String($Envelope.ek)
    $rsaDec = New-Object System.Security.Cryptography.RSACryptoServiceProvider
    try {
        $rsaDec.PersistKeyInCsp = $false
        $rsaDec.FromXmlString($RecipientPrivXml)
        $keyBlob = $rsaDec.Decrypt($ekBytes, $true)
    } finally {
        $rsaDec.Dispose()
    }
    if ($keyBlob.Length -ne 64) {
        throw "Invalid wrapped key length."
    }

    $aesKey = New-Object byte[] 32
    $hmacKey = New-Object byte[] 32
    [Buffer]::BlockCopy($keyBlob, 0, $aesKey, 0, 32)
    [Buffer]::BlockCopy($keyBlob, 32, $hmacKey, 0, 32)

    $iv = [Convert]::FromBase64String($Envelope.iv)
    $ctBytes = [Convert]::FromBase64String($Envelope.ct)
    $macBytes = [Convert]::FromBase64String($Envelope.mac)

    $macInput = New-Object byte[] ($iv.Length + $ctBytes.Length)
    [Buffer]::BlockCopy($iv, 0, $macInput, 0, $iv.Length)
    [Buffer]::BlockCopy($ctBytes, 0, $macInput, $iv.Length, $ctBytes.Length)

    $hmac = New-Object System.Security.Cryptography.HMACSHA256 -ArgumentList (,$hmacKey)
    try {
        $expectedMac = $hmac.ComputeHash($macInput)
    } finally {
        $hmac.Dispose()
    }
    if (-not (Test-JavisFixedTimeEquals -A $macBytes -B $expectedMac)) {
        throw "HMAC authentication failed (ciphertext tampered)."
    }

    $aes = New-Object System.Security.Cryptography.AesManaged
    $aes.KeySize = 256
    $aes.Mode = [System.Security.Cryptography.CipherMode]::CBC
    $aes.Padding = [System.Security.Cryptography.PaddingMode]::PKCS7
    $aes.Key = $aesKey
    $aes.IV = $iv

    $dec = $aes.CreateDecryptor()
    try {
        $plainBytes = $dec.TransformFinalBlock($ctBytes, 0, $ctBytes.Length)
    } finally {
        $dec.Dispose()
        $aes.Dispose()
    }

    if ($Envelope.PSObject.Properties["cmp"] -and $Envelope.cmp -eq "gzip") {
        $inMs = New-Object System.IO.MemoryStream(,$plainBytes)
        $outMs = New-Object System.IO.MemoryStream
        $gzDec = $null
        try {
            $gzDec = New-Object System.IO.Compression.GZipStream($inMs, [System.IO.Compression.CompressionMode]::Decompress)
            $gzDec.CopyTo($outMs)
            $plainBytes = $outMs.ToArray()
        } finally {
            if ($gzDec) { try { $gzDec.Dispose() } catch {} }
            try { $outMs.Dispose() } catch {}
            try { $inMs.Dispose() } catch {}
        }
    }

    return [System.Text.Encoding]::UTF8.GetString($plainBytes)
}

function Test-JavisReadOnlySql {
    param([string]$Sql)
    if ([string]::IsNullOrWhiteSpace($Sql)) { return $false }

    # Strip single-quoted string literals, block comments, and line comments cleanly
    $stripped = [regex]::Replace($Sql, "'(?:''|[^'])*'", " '' ")
    $stripped = [regex]::Replace($stripped, "/\*[\s\S]*?\*/", " ")
    $stripped = [regex]::Replace($stripped, "--[^\r\n]*", " ")
    $stripped = $stripped.Trim()

    if ([string]::IsNullOrWhiteSpace($stripped)) { return $false }

    # Allow at most one trailing semicolon; reject stacked batches
    $noTrailing = $stripped.TrimEnd(';').Trim()
    if ($noTrailing.Contains(";")) { return $false }

    # Must begin with SELECT or WITH
    if ($noTrailing -notmatch "^(?i)(SELECT|WITH)\b") { return $false }

    # Block mutating / procedural / dangerous statements
    $forbidden = "\b(INSERT|UPDATE|DELETE|MERGE|DROP|ALTER|CREATE|TRUNCATE|EXEC|EXECUTE|INTO|GRANT|REVOKE|DENY|BACKUP|RESTORE|DBCC|SHUTDOWN|RECONFIGURE|OPENROWSET|OPENDATASOURCE|BULK)\b|\b(xp_|sp_)[a-zA-Z0-9_]+"
    if ($noTrailing -match $forbidden) { return $false }

    return $true
}

function Protect-JavisPiiTable {
    param(
        $Rows,
        [switch]$RawData
    )
    if ($null -eq $Rows) { return @() }
    $rowList = @($Rows)
    if ($RawData.IsPresent -or $rowList.Count -eq 0) {
        return ,$rowList
    }

    $sensitivePattern = "(?i)(password|pwd|pass|secret|token|apikey|api_key|salt|hash|pin|otp|citizen|national_id|id_card|passport|phone|mobile|tel|email|mail|bank|account_no|card_no|cvv|address|salary|tax_id)"
    $maskedRows = [System.Collections.Generic.List[object]]::new()

    foreach ($r in $rowList) {
        if ($null -eq $r) { continue }
        $copy = [ordered]@{}
        foreach ($prop in $r.PSObject.Properties) {
            $name = $prop.Name
            $val = $prop.Value
            if ($name -match $sensitivePattern -and $null -ne $val -and -not [string]::IsNullOrEmpty($val.ToString())) {
                $s = $val.ToString()
                if ($s.Length -gt 4) {
                    $copy[$name] = "***" + $s.Substring($s.Length - 2)
                } else {
                    $copy[$name] = "***REDACTED***"
                }
            } else {
                $copy[$name] = $val
            }
        }
        $maskedRows.Add([PSCustomObject]$copy)
    }

    return ,($maskedRows.ToArray())
}

function Add-JavisAuditEntry {
    param(
        [Parameter(Mandatory = $true)][string]$AuditDir,
        [Parameter(Mandatory = $true)][string]$JobId,
        [Parameter(Mandatory = $true)][string]$AdminId,
        [Parameter(Mandatory = $true)][string]$Mode,
        [string]$DbProfile = "",
        [string]$CommandText = "",
        [int]$ExitCode = 0,
        [int]$RowsAffected = 0
    )
    if (-not (Test-Path $AuditDir)) {
        $null = New-Item -ItemType Directory -Path $AuditDir -Force
    }
    $ym = [DateTime]::UtcNow.ToString("yyyy-MM")
    $auditFile = Join-Path $AuditDir "audit_$ym.jsonl"
    $prevHash = "GENESIS"
    $seq = 1
    if (Test-Path $auditFile) {
        $lastLine = Get-Content $auditFile -Tail 1 -Encoding UTF8 -ErrorAction SilentlyContinue
        if (-not [string]::IsNullOrWhiteSpace($lastLine)) {
            try {
                $lastObj = $lastLine | ConvertFrom-Json
                if ($lastObj -and $lastObj.entry_hash) {
                    $prevHash = $lastObj.entry_hash
                    $seq = [int]$lastObj.seq + 1
                }
            } catch {}
        }
    }
    $tsUtc = [DateTime]::UtcNow.ToString("yyyy-MM-ddTHH:mm:ssZ")
    $cmdSha = Get-JavisSha256Hex -Text $CommandText
    $bodyForHash = "$seq|$tsUtc|$JobId|$AdminId|$Mode|$DbProfile|$cmdSha|$ExitCode|$RowsAffected|$prevHash"
    $entryHash = Get-JavisSha256Hex -Text $bodyForHash

    $entry = @{
        seq            = $seq
        ts_utc         = $tsUtc
        job_id         = $JobId
        admin_id       = $AdminId
        mode           = $Mode
        db_profile     = $DbProfile
        command_sha256 = $cmdSha
        exit_code      = $ExitCode
        rows_affected  = $RowsAffected
        prev_hash      = $prevHash
        entry_hash     = $entryHash
    } | ConvertTo-Json -Compress

    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    $sw = New-Object System.IO.StreamWriter($auditFile, $true, $utf8NoBom)
    try {
        $sw.WriteLine($entry)
    } finally {
        $sw.Dispose()
    }
    return $entryHash
}

function Split-JavisSqlStatements {
    param([string]$Sql)
    $list = [System.Collections.Generic.List[string]]::new()
    if ([string]::IsNullOrWhiteSpace($Sql)) { return ,($list.ToArray()) }

    $sb = New-Object System.Text.StringBuilder
    $inSingleQuote = $false
    $inLineComment = $false
    $inBlockComment = $false
    $len = $Sql.Length

    for ($i = 0; $i -lt $len; $i++) {
        $ch = $Sql[$i]
        $next = if ($i + 1 -lt $len) { $Sql[$i + 1] } else { [char]0 }

        if ($inLineComment) {
            [void]$sb.Append($ch)
            if ($ch -eq "`n") { $inLineComment = $false }
            continue
        }
        if ($inBlockComment) {
            [void]$sb.Append($ch)
            if ($ch -eq '*' -and $next -eq '/') {
                [void]$sb.Append('/')
                $i++
                $inBlockComment = $false
            }
            continue
        }
        if ($inSingleQuote) {
            [void]$sb.Append($ch)
            if ($ch -eq "'" -and $next -eq "'") {
                [void]$sb.Append("'")
                $i++
            } elseif ($ch -eq "'") {
                $inSingleQuote = $false
            }
            continue
        }

        if ($ch -eq '-' -and $next -eq '-') {
            [void]$sb.Append("--")
            $i++
            $inLineComment = $true
            continue
        }
        if ($ch -eq '/' -and $next -eq '*') {
            [void]$sb.Append("/*")
            $i++
            $inBlockComment = $true
            continue
        }
        if ($ch -eq "'") {
            [void]$sb.Append($ch)
            $inSingleQuote = $true
            continue
        }
        if ($ch -eq ';') {
            $seg = $sb.ToString().Trim()
            if (-not [string]::IsNullOrWhiteSpace($seg)) { $list.Add($seg) }
            [void]$sb.Clear()
            continue
        }
        [void]$sb.Append($ch)
    }

    $tail = $sb.ToString().Trim()
    if (-not [string]::IsNullOrWhiteSpace($tail)) { $list.Add($tail) }
    return $list.ToArray()
}

function Resolve-JavisAutoMode {
    param(
        [string]$Text = "",
        [switch]$HasLocalPort,
        [switch]$RawData
    )
    if ($HasLocalPort.IsPresent) {
        return @{
            Mode            = "Tunnel"
            FallbackMode    = "Query"
            Statements      = @()
            RequiresConfirm = $false
            Reason          = "Explicit local port requested for direct TCP/SSMS access"
        }
    }

    $stmts = @(Split-JavisSqlStatements -Sql $Text)
    if ($stmts.Count -gt 0) {
        $allReadOnly = $true
        foreach ($s in $stmts) {
            if (-not (Test-JavisReadOnlySql -Sql $s)) {
                $allReadOnly = $false
                break
            }
        }
        if ($allReadOnly) {
            if ($stmts.Count -ge 4) {
                return @{
                    Mode            = "Tunnel"
                    FallbackMode    = "Query"
                    Statements      = $stmts
                    RequiresConfirm = $false
                    Reason          = "Batch of $($stmts.Count) read queries (>= 4 threshold); Tunnel preferred with Query fallback"
                }
            }
            return @{
                Mode            = "Query"
                FallbackMode    = ""
                Statements      = $stmts
                RequiresConfirm = $false
                Reason          = "1-3 Read-Only SQL queries; Query lane is fastest and enforces PII masking"
            }
        }

        if ($Text -match "(?is)^\s*(?:--[^\r\n]*\s+|/\*[\s\S]*?\*/\s*)*(INSERT|UPDATE|DELETE|MERGE|DROP|ALTER|CREATE|TRUNCATE|EXEC|EXECUTE|GRANT|REVOKE|BACKUP|RESTORE)\b") {
            return @{
                Mode            = "SqlExec"
                FallbackMode    = ""
                Statements      = $stmts
                RequiresConfirm = $true
                Reason          = "Write/procedural SQL detected; routing to SqlExec with confirmation gate"
            }
        }
    }

    return @{
        Mode            = "PowerShell"
        FallbackMode    = ""
        Statements      = @()
        RequiresConfirm = $false
        Reason          = "Non-SQL command detected; routing to PowerShell"
    }
}

function Test-JavisIdleTimeoutExpired {
    <#
    .SYNOPSIS
    Returns $true when a temporary-mode agent has exceeded its inactivity budget with no active tunnels.
    #>
    param(
        [double]$IdleTimeoutMinutes,
        [DateTime]$LastActivityUtc,
        [int]$ActiveTunnelCount = 0,
        [DateTime]$NowUtc = [DateTime]::UtcNow
    )
    if ($IdleTimeoutMinutes -le 0) { return $false }
    if ($ActiveTunnelCount -gt 0) { return $false }
    return (($NowUtc - $LastActivityUtc).TotalMinutes -ge $IdleTimeoutMinutes)
}

function Save-JavisAdminProfile {
    <#
    .SYNOPSIS
    Validates a bbj_adm_* or bbj_own_* API Key and provisions local DPAPI RSA-2048 keys and config.json without needing JAVIS_MASTER_SECRET.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$ApiKey,
        [string]$GatewayUrl = "",
        [string]$ConfigDir = "",
        [switch]$PreserveExistingConfig
    )
    $cleanKey = $ApiKey.Trim()
    if ($cleanKey -notmatch "^bbj_(adm|own)_([a-z0-9]+)_([a-z0-9-]+)_([0-9a-f]{8})_([0-9a-f]{32})$") {
        throw "Invalid Admin/Owner API Key format. Expected: bbj_<adm|own>_<tenant>_<adminId>_<timeHex>_<sig>"
    }
    $role = $Matches[1].ToLower()
    $tenantId = $Matches[2]
    $adminId = $Matches[3]

    if ([string]::IsNullOrWhiteSpace($ConfigDir)) {
        $ConfigDir = Join-Path $env:LOCALAPPDATA "BB_Javis"
    }
    if (-not (Test-Path $ConfigDir)) {
        $null = New-Item -ItemType Directory -Path $ConfigDir -Force
    }

    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    $privFile = Join-Path $ConfigDir "admin_key.dpapi"
    $pubFile = Join-Path $ConfigDir "admin_pub.xml"
    $createdKeypair = $false

    if (-not (Test-Path $privFile) -or -not (Test-Path $pubFile)) {
        $pair = New-JavisRsaKeyPair
        $encPriv = Protect-JavisLocalSecret -PlainText $pair.PrivateXml -Scope "CurrentUser"
        [System.IO.File]::WriteAllText($privFile, $encPriv, $utf8NoBom)
        [System.IO.File]::WriteAllText($pubFile, $pair.PublicXml, $utf8NoBom)
        $createdKeypair = $true
    }
    $pubXml = [System.IO.File]::ReadAllText($pubFile, $utf8NoBom)

    $configFile = Join-Path $ConfigDir "config.json"
    $existingGw = ""
    if (Test-Path $configFile) {
        try {
            $old = Get-Content $configFile -Raw -Encoding UTF8 | ConvertFrom-Json
            if ($old -and $old.gatewayUrl) { $existingGw = $old.gatewayUrl.ToString() }
        } catch {}
    }
    $finalGw = if (-not [string]::IsNullOrWhiteSpace($GatewayUrl)) { $GatewayUrl.Trim().TrimEnd('/') + "/" }
        elseif (-not [string]::IsNullOrWhiteSpace($existingGw)) { $existingGw.Trim().TrimEnd('/') + "/" }
        else { "https://bb-javis-gateway.apisit-yimboa.workers.dev/" }

    if (-not $PreserveExistingConfig.IsPresent -or -not (Test-Path $configFile)) {
        $configData = @{
            apiKey     = $cleanKey
            role       = $role
            tenantId   = $tenantId
            adminId    = $adminId
            gatewayUrl = $finalGw
            savedAt    = [DateTime]::UtcNow.ToString("yyyy-MM-ddTHH:mm:ssZ")
        }
        [System.IO.File]::WriteAllText($configFile, ($configData | ConvertTo-Json -Depth 5), $utf8NoBom)
    }

    return @{
        Role           = $role
        TenantId       = $tenantId
        AdminId        = $adminId
        GatewayUrl     = $finalGw
        ConfigFile     = $configFile
        PublicXml      = $pubXml
        CreatedKeypair = $createdKeypair
    }
}

function Get-JavisMachineFingerprint {
    <#
    .SYNOPSIS
    Returns a deterministic SHA-256 machine fingerprint bound to the Windows OS MachineGuid.
    #>
    $rawId = ""
    try {
        $reg = Get-ItemProperty -Path "HKLM:\SOFTWARE\Microsoft\Cryptography" -Name "MachineGuid" -ErrorAction SilentlyContinue
        if ($reg -and $reg.MachineGuid) { $rawId = $reg.MachineGuid.ToString().Trim() }
    } catch {}
    if ([string]::IsNullOrWhiteSpace($rawId)) {
        $rawId = "$env:COMPUTERNAME|$env:PROCESSOR_IDENTIFIER"
    }
    return Get-JavisSha256Hex -Text "BB_JAVIS_MACH:$rawId"
}

function Invoke-JavisLicenseActivation {
    <#
    .SYNOPSIS
    Activates a team License Key against the Cloudflare Worker and persists the issued Admin API Key locally.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$LicenseKey,
        [string]$GatewayUrl = "",
        [string]$ConfigDir = ""
    )
    $cleanCode = $LicenseKey.Trim().ToUpper()
    if ($cleanCode -notmatch "^JAVIS-[A-Z0-9]{4}-[A-Z0-9]{4}-[A-Z0-9]{4}$") {
        throw "Invalid License Key format. Expected: JAVIS-XXXX-XXXX-XXXX"
    }
    if ([string]::IsNullOrWhiteSpace($ConfigDir)) {
        $ConfigDir = Join-Path $env:LOCALAPPDATA "BB_Javis"
    }
    if (-not (Test-Path $ConfigDir)) {
        $null = New-Item -ItemType Directory -Path $ConfigDir -Force
    }
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    $privFile = Join-Path $ConfigDir "admin_key.dpapi"
    $pubFile = Join-Path $ConfigDir "admin_pub.xml"
    if (-not (Test-Path $privFile) -or -not (Test-Path $pubFile)) {
        $pair = New-JavisRsaKeyPair
        $encPriv = Protect-JavisLocalSecret -PlainText $pair.PrivateXml -Scope "CurrentUser"
        [System.IO.File]::WriteAllText($privFile, $encPriv, $utf8NoBom)
        [System.IO.File]::WriteAllText($pubFile, $pair.PublicXml, $utf8NoBom)
    }
    $pubXml = [System.IO.File]::ReadAllText($pubFile, $utf8NoBom)
    $baseUrl = if (-not [string]::IsNullOrWhiteSpace($GatewayUrl)) { $GatewayUrl.Trim().TrimEnd('/') + "/" } else { "https://bb-javis-gateway.apisit-yimboa.workers.dev/" }
    $bodyJson = @{
        license_key         = $cleanCode
        machine_fingerprint = (Get-JavisMachineFingerprint)
        machine_name        = $env:COMPUTERNAME
        admin_pub_key       = $pubXml
    } | ConvertTo-Json -Compress

    $req = [System.Net.HttpWebRequest]::Create($baseUrl + "licenses/activate")
    $req.Method = "POST"
    $req.Timeout = 15000
    $req.ReadWriteTimeout = 15000
    $req.ContentType = "application/json; charset=utf-8"
    $bytes = $utf8NoBom.GetBytes($bodyJson)
    $req.ContentLength = $bytes.Length
    $st = $req.GetRequestStream()
    try { $st.Write($bytes, 0, $bytes.Length) } finally { $st.Close() }

    $rawResp = ""
    try {
        $resp = $req.GetResponse()
        $rd = New-Object System.IO.StreamReader($resp.GetResponseStream(), $utf8NoBom)
        $rawResp = $rd.ReadToEnd()
        $rd.Close(); $resp.Close()
    } catch [System.Net.WebException] {
        $webResp = $_.Exception.Response
        if ($webResp) {
            $rd = New-Object System.IO.StreamReader($webResp.GetResponseStream(), $utf8NoBom)
            $errRaw = $rd.ReadToEnd()
            $rd.Close(); $webResp.Close()
            $errObj = $errRaw | ConvertFrom-Json -ErrorAction SilentlyContinue
            $msg = if ($errObj -and $errObj.message) { $errObj.message } elseif ($errObj -and $errObj.error) { $errObj.error } else { $errRaw }
            throw "License activation failed: $msg"
        }
        throw $_
    }

    $res = $rawResp | ConvertFrom-Json
    if (-not $res -or -not $res.api_key) {
        throw "License activation returned unexpected payload: $rawResp"
    }
    $saved = Save-JavisAdminProfile -ApiKey $res.api_key -GatewayUrl $baseUrl -ConfigDir $ConfigDir
    return @{
        ApiKey     = $res.api_key
        TenantId   = $saved.TenantId
        AdminId    = $saved.AdminId
        LicenseKey = $cleanCode
        ExpiresAt  = $res.expires_at
        ConfigFile = $saved.ConfigFile
    }
}

function Disable-JavisConsoleQuickEdit {
    <#
    .SYNOPSIS
    Disables Windows Console Quick Edit Mode so clicking the console window cannot freeze the agent process.
    #>
    try {
        if (-not ("BBJavisConsoleGuard" -as [type])) {
            Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
public static class BBJavisConsoleGuard {
    private const int STD_INPUT_HANDLE = -10;
    private const uint ENABLE_QUICK_EDIT = 0x0040;
    private const uint ENABLE_EXTENDED_FLAGS = 0x0080;
    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern IntPtr GetStdHandle(int nStdHandle);
    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool GetConsoleMode(IntPtr hConsoleHandle, out uint lpMode);
    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool SetConsoleMode(IntPtr hConsoleHandle, uint dwMode);
    public static bool DisableQuickEdit() {
        IntPtr h = GetStdHandle(STD_INPUT_HANDLE);
        if (h == IntPtr.Zero || h == new IntPtr(-1)) return false;
        uint mode;
        if (!GetConsoleMode(h, out mode)) return false;
        mode &= ~ENABLE_QUICK_EDIT;
        mode |= ENABLE_EXTENDED_FLAGS;
        return SetConsoleMode(h, mode);
    }
}
"@ -ErrorAction SilentlyContinue
        }
        return [BBJavisConsoleGuard]::DisableQuickEdit()
    } catch {
        return $false
    }
}

function Invoke-JavisPowerShellWithTimeout {
    <#
    .SYNOPSIS
    Executes a PowerShell script asynchronously with a hard timeout and periodic OnTick heartbeat callback.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$ScriptText,
        [int]$TimeoutSec = 300,
        [scriptblock]$OnTick = $null
    )
    if ($TimeoutSec -lt 1) { $TimeoutSec = 300 }
    $ps = [System.Management.Automation.PowerShell]::Create()
    $disposed = $false
    try {
        [void]$ps.AddScript($ScriptText)
        $async = $ps.BeginInvoke()
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        while (-not $async.IsCompleted) {
            if ($OnTick) {
                $sig = & $OnTick
                if ($sig -eq "ABORT") {
                    try {
                        $stopAsync = $ps.BeginStop($null, $null)
                        $null = $stopAsync.AsyncWaitHandle.WaitOne(2000)
                    } catch {}
                    return @{
                        stdout    = ""
                        stderr    = "Command aborted by agent shutdown."
                        exit_code = 130
                        timed_out = $false
                    }
                }
            }
            if ($sw.Elapsed.TotalSeconds -ge $TimeoutSec) {
                try {
                    $stopAsync = $ps.BeginStop($null, $null)
                    $stopped = $stopAsync.AsyncWaitHandle.WaitOne(2000)
                    if ($stopped) { $ps.Dispose(); $disposed = $true }
                } catch {}
                return @{
                    stdout    = ""
                    stderr    = "Command timed out after ${TimeoutSec}s and was terminated automatically."
                    exit_code = 124
                    timed_out = $true
                }
            }
            Start-Sleep -Milliseconds 150
        }
        $out = $ps.EndInvoke($async)
        $outStr = ($out | Out-String).TrimEnd()
        $errStr = (($ps.Streams.Error | ForEach-Object { $_.ToString() }) -join "`r`n").TrimEnd()
        $exitCode = if ($ps.Streams.Error.Count -gt 0) { 1 } else { 0 }
        return @{
            stdout    = $outStr
            stderr    = $errStr
            exit_code = $exitCode
            timed_out = $false
        }
    } finally {
        if (-not $disposed) {
            try { $ps.Dispose() } catch {}
        }
    }
}

function Protect-JavisFileStream {
    param(
        [Parameter(Mandatory = $true)][string]$SourcePath,
        [Parameter(Mandatory = $true)][string]$DestPath
    )
    if (-not (Test-Path -LiteralPath $SourcePath)) { throw "Source file not found: $SourcePath" }
    $aesKey = New-JavisRandomBytes -Length 32
    $iv = New-JavisRandomBytes -Length 16
    $aes = New-Object System.Security.Cryptography.AesManaged
    $aes.KeySize = 256
    $aes.Mode = [System.Security.Cryptography.CipherMode]::CBC
    $aes.Padding = [System.Security.Cryptography.PaddingMode]::PKCS7
    $aes.Key = $aesKey
    $aes.IV = $iv

    $sha = [System.Security.Cryptography.SHA256]::Create()
    $inFs = $null
    $outFs = $null
    $enc = $null
    $cs = $null
    [long]$plainLen = 0
    try {
        $inFs = New-Object System.IO.FileStream($SourcePath, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::Read)
        $outFs = New-Object System.IO.FileStream($DestPath, [System.IO.FileMode]::Create, [System.IO.FileAccess]::Write, [System.IO.FileShare]::None)
        $enc = $aes.CreateEncryptor()
        $cs = New-Object System.Security.Cryptography.CryptoStream($outFs, $enc, [System.Security.Cryptography.CryptoStreamMode]::Write)
        $buf = New-Object byte[] 65536
        while (($read = $inFs.Read($buf, 0, $buf.Length)) -gt 0) {
            $null = $sha.TransformBlock($buf, 0, $read, $buf, 0)
            $cs.Write($buf, 0, $read)
            $plainLen += $read
        }
        $null = $sha.TransformFinalBlock((New-Object byte[] 0), 0, 0)
        $cs.FlushFinalBlock()
        $shaHex = (($sha.Hash | ForEach-Object { $_.ToString("x2") }) -join "")
    } finally {
        if ($cs) { try { $cs.Dispose() } catch {} }
        if ($enc) { try { $enc.Dispose() } catch {} }
        if ($outFs) { try { $outFs.Dispose() } catch {} }
        if ($inFs) { try { $inFs.Dispose() } catch {} }
        try { $sha.Dispose() } catch {}
        try { $aes.Dispose() } catch {}
    }

    $cipherLen = (Get-Item -LiteralPath $DestPath).Length
    return @{
        aes_key_b64 = [Convert]::ToBase64String($aesKey)
        iv_b64      = [Convert]::ToBase64String($iv)
        sha256      = $shaHex
        plain_size  = $plainLen
        cipher_size = $cipherLen
    }
}

function Unprotect-JavisFileStream {
    param(
        [Parameter(Mandatory = $true)][string]$SourcePath,
        [Parameter(Mandatory = $true)][string]$DestPath,
        [Parameter(Mandatory = $true)][string]$AesKeyBase64,
        [Parameter(Mandatory = $true)][string]$IvBase64,
        [string]$ExpectedSha256 = ""
    )
    if (-not (Test-Path -LiteralPath $SourcePath)) { throw "Encrypted file not found: $SourcePath" }
    $destDir = Split-Path -Parent $DestPath
    if ($destDir -and -not (Test-Path -LiteralPath $destDir)) {
        $null = New-Item -ItemType Directory -Path $destDir -Force
    }

    $aes = New-Object System.Security.Cryptography.AesManaged
    $aes.KeySize = 256
    $aes.Mode = [System.Security.Cryptography.CipherMode]::CBC
    $aes.Padding = [System.Security.Cryptography.PaddingMode]::PKCS7
    $aes.Key = [Convert]::FromBase64String($AesKeyBase64)
    $aes.IV = [Convert]::FromBase64String($IvBase64)

    $sha = [System.Security.Cryptography.SHA256]::Create()
    $inFs = $null
    $outFs = $null
    $dec = $null
    $cs = $null
    [long]$plainLen = 0
    $shaHex = ""
    try {
        $inFs = New-Object System.IO.FileStream($SourcePath, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::Read)
        $outFs = New-Object System.IO.FileStream($DestPath, [System.IO.FileMode]::Create, [System.IO.FileAccess]::Write, [System.IO.FileShare]::None)
        $dec = $aes.CreateDecryptor()
        $cs = New-Object System.Security.Cryptography.CryptoStream($inFs, $dec, [System.Security.Cryptography.CryptoStreamMode]::Read)
        $buf = New-Object byte[] 65536
        while (($read = $cs.Read($buf, 0, $buf.Length)) -gt 0) {
            $null = $sha.TransformBlock($buf, 0, $read, $buf, 0)
            $outFs.Write($buf, 0, $read)
            $plainLen += $read
        }
        $null = $sha.TransformFinalBlock((New-Object byte[] 0), 0, 0)
        $outFs.Flush()
        $shaHex = (($sha.Hash | ForEach-Object { $_.ToString("x2") }) -join "")
    } finally {
        if ($cs) { try { $cs.Dispose() } catch {} }
        if ($dec) { try { $dec.Dispose() } catch {} }
        if ($outFs) { try { $outFs.Dispose() } catch {} }
        if ($inFs) { try { $inFs.Dispose() } catch {} }
        try { $sha.Dispose() } catch {}
        try { $aes.Dispose() } catch {}
    }

    if (-not [string]::IsNullOrWhiteSpace($ExpectedSha256) -and ($shaHex.ToLowerInvariant() -ne $ExpectedSha256.Trim().ToLowerInvariant())) {
        try { Remove-Item -LiteralPath $DestPath -Force -ErrorAction SilentlyContinue } catch {}
        throw "SHA-256 verification failed (expected $ExpectedSha256, got $shaHex)"
    }

    return @{
        sha256     = $shaHex
        plain_size = $plainLen
    }
}

function Send-JavisR2BlobStream {
    param(
        [Parameter(Mandatory = $true)][string]$BaseUrl,
        [Parameter(Mandatory = $true)][string]$ApiKey,
        [Parameter(Mandatory = $true)][string]$TransferId,
        [Parameter(Mandatory = $true)][string]$FilePath,
        [int]$TimeoutSec = 300
    )
    $uri = $BaseUrl.TrimEnd('/') + "/r2/blob/" + $TransferId
    $fileLen = (Get-Item -LiteralPath $FilePath).Length
    $req = [System.Net.HttpWebRequest]::Create($uri)
    $req.Method = "PUT"
    $req.Timeout = $TimeoutSec * 1000
    $req.ReadWriteTimeout = $TimeoutSec * 1000
    $req.AllowWriteStreamBuffering = $false
    $req.SendChunked = $false
    $req.KeepAlive = $false
    $req.ContentType = "application/octet-stream"
    $req.ContentLength = $fileLen
    $req.Headers["X-Javis-Key"] = $ApiKey

    $inFs = $null
    $reqStream = $null
    $resp = $null
    try {
        $reqStream = $req.GetRequestStream()
        $inFs = New-Object System.IO.FileStream($FilePath, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::Read)
        $buf = New-Object byte[] 65536
        while (($read = $inFs.Read($buf, 0, $buf.Length)) -gt 0) {
            $reqStream.Write($buf, 0, $read)
        }
        $reqStream.Close()
        $reqStream = $null
        $inFs.Dispose()
        $inFs = $null

        $resp = $req.GetResponse()
        $code = [int]$resp.StatusCode
        $resp.Close()
        $resp = $null
        return @{ ok = ($code -ge 200 -and $code -lt 300); status_code = $code; error = "" }
    } catch [System.Net.WebException] {
        $code = 0
        if ($_.Exception.Response) {
            try { $code = [int]$_.Exception.Response.StatusCode } catch {}
            try { $_.Exception.Response.Close() } catch {}
        }
        return @{ ok = $false; status_code = $code; error = $_.Exception.Message }
    } catch {
        return @{ ok = $false; status_code = 0; error = $_.Exception.Message }
    } finally {
        if ($inFs) { try { $inFs.Dispose() } catch {} }
        if ($reqStream) { try { $reqStream.Dispose() } catch {} }
        if ($resp) { try { $resp.Close() } catch {} }
    }
}

function Receive-JavisR2BlobStream {
    param(
        [Parameter(Mandatory = $true)][string]$BaseUrl,
        [Parameter(Mandatory = $true)][string]$ApiKey,
        [Parameter(Mandatory = $true)][string]$TransferId,
        [Parameter(Mandatory = $true)][string]$DestPath,
        [int]$TimeoutSec = 300
    )
    $uri = $BaseUrl.TrimEnd('/') + "/r2/blob/" + $TransferId
    $req = [System.Net.HttpWebRequest]::Create($uri)
    $req.Method = "GET"
    $req.Timeout = $TimeoutSec * 1000
    $req.ReadWriteTimeout = $TimeoutSec * 1000
    $req.KeepAlive = $false
    $req.Headers["X-Javis-Key"] = $ApiKey

    $resp = $null
    $respStream = $null
    $outFs = $null
    [long]$written = 0
    try {
        $resp = $req.GetResponse()
        $code = [int]$resp.StatusCode
        $respStream = $resp.GetResponseStream()
        $outFs = New-Object System.IO.FileStream($DestPath, [System.IO.FileMode]::Create, [System.IO.FileAccess]::Write, [System.IO.FileShare]::None)
        $buf = New-Object byte[] 65536
        while (($read = $respStream.Read($buf, 0, $buf.Length)) -gt 0) {
            $outFs.Write($buf, 0, $read)
            $written += $read
        }
        $outFs.Flush()
        return @{ ok = ($code -ge 200 -and $code -lt 300); status_code = $code; size = $written; error = "" }
    } catch [System.Net.WebException] {
        $code = 0
        if ($_.Exception.Response) {
            try { $code = [int]$_.Exception.Response.StatusCode } catch {}
            try { $_.Exception.Response.Close() } catch {}
        }
        return @{ ok = $false; status_code = $code; size = $written; error = $_.Exception.Message }
    } catch {
        return @{ ok = $false; status_code = 0; size = $written; error = $_.Exception.Message }
    } finally {
        if ($outFs) { try { $outFs.Dispose() } catch {} }
        if ($respStream) { try { $respStream.Dispose() } catch {} }
        if ($resp) { try { $resp.Close() } catch {} }
    }
}

function Remove-JavisR2Blob {
    param(
        [Parameter(Mandatory = $true)][string]$BaseUrl,
        [Parameter(Mandatory = $true)][string]$ApiKey,
        [Parameter(Mandatory = $true)][string]$TransferId,
        [int]$TimeoutSec = 15
    )
    $uri = $BaseUrl.TrimEnd('/') + "/r2/blob/" + $TransferId
    try {
        $req = [System.Net.HttpWebRequest]::Create($uri)
        $req.Method = "DELETE"
        $req.Timeout = $TimeoutSec * 1000
        $req.ReadWriteTimeout = $TimeoutSec * 1000
        $req.KeepAlive = $false
        $req.Headers["X-Javis-Key"] = $ApiKey
        $resp = $req.GetResponse()
        $resp.Close()
        return $true
    } catch {
        return $false
    }
}

# BB_JAVIS Native WebSocket-to-TCP Tunnel Library (Pure ASCII, PowerShell 5.1 / .NET 4.5+)

function Get-JavisCscPath {
    $csc64 = Join-Path $env:WINDIR "Microsoft.NET\Framework64\v4.0.30319\csc.exe"
    if (Test-Path $csc64) { return $csc64 }
    $csc32 = Join-Path $env:WINDIR "Microsoft.NET\Framework\v4.0.30319\csc.exe"
    if (Test-Path $csc32) { return $csc32 }
    throw "csc.exe (.NET Framework 4.x) not found."
}

function Ensure-JavisTunnelExe {
    param([Parameter(Mandatory = $true)][string]$BinDir)
    if (-not (Test-Path $BinDir)) {
        $null = New-Item -ItemType Directory -Path $BinDir -Force
    }
    $exePath = Join-Path $BinDir "BBJavisTunnel.exe"
    $csPath = Join-Path $BinDir "BBJavisTunnel.cs"

    $csSource = @'
using System;
using System.Collections.Generic;
using System.IO;
using System.Net;
using System.Net.Sockets;
using System.Net.WebSockets;
using System.Security.Cryptography;
using System.Text;
using System.Threading;
using System.Threading.Tasks;

namespace BBJavisTunnel
{
    class Program
    {
        static int Main(string[] args)
        {
            ServicePointManager.SecurityProtocol = (SecurityProtocolType)3072 | (SecurityProtocolType)768 | (SecurityProtocolType)192;
            if (args.Length >= 5 && args[0] == "server")
            {
                int wsPort = int.Parse(args[1]);
                string targetHost = args[2];
                int targetPort = int.Parse(args[3]);
                string token = args[4];
                int ttlSec = args.Length >= 6 ? int.Parse(args[5]) : 1800;
                return RunServer(wsPort, targetHost, targetPort, token, ttlSec);
            }
            if (args.Length >= 4 && args[0] == "client")
            {
                int localPort = int.Parse(args[1]);
                string wssUrl = args[2];
                string token = args[3];
                return RunClient(localPort, wssUrl, token);
            }
            int legacyPort;
            if (args.Length >= 4 && int.TryParse(args[0], out legacyPort))
            {
                string targetHost = args[1];
                int targetPort = int.Parse(args[2]);
                string token = args[3];
                int ttlSec = args.Length >= 5 ? int.Parse(args[4]) : 1800;
                return RunServer(legacyPort, targetHost, targetPort, token, ttlSec);
            }
            Console.Error.WriteLine("Usage: BBJavisTunnel.exe server <wsPort> <targetHost> <targetPort> <token> [ttlSec]");
            Console.Error.WriteLine("       BBJavisTunnel.exe client <localPort> <wssUrl> <token>");
            return 2;
        }

        static bool ConstantTimeEquals(string a, string b)
        {
            if (a == null || b == null) return false;
            byte[] ba = Encoding.UTF8.GetBytes(a);
            byte[] bb = Encoding.UTF8.GetBytes(b);
            if (ba.Length != bb.Length) return false;
            int diff = 0;
            for (int i = 0; i < ba.Length; i++) diff |= (ba[i] ^ bb[i]);
            return diff == 0;
        }

        static int RunServer(int wsPort, string targetHost, int targetPort, string expectedToken, int ttlSec)
        {
            if (targetHost != "127.0.0.1" && targetHost.ToLowerInvariant() != "localhost")
            {
                Console.Error.WriteLine("Target host restricted to loopback.");
                return 3;
            }

            TcpListener listener = new TcpListener(IPAddress.Loopback, wsPort);
            listener.Start();
            Console.WriteLine("LISTENING 127.0.0.1:" + wsPort);
            Console.Out.Flush();

            using (Timer ttlTimer = new Timer(_ => { try { listener.Stop(); } catch {} Environment.Exit(0); }, null, ttlSec * 1000, Timeout.Infinite))
            {
                while (true)
                {
                    try
                    {
                        TcpClient wsTcp = listener.AcceptTcpClient();
                        wsTcp.NoDelay = true;
                        Thread t = new Thread(() => HandleServerClient(wsTcp, targetHost, targetPort, expectedToken));
                        t.IsBackground = true;
                        t.Start();
                    }
                    catch
                    {
                        break;
                    }
                }
            }
            return 0;
        }

        static void HandleServerClient(TcpClient wsTcp, string targetHost, int targetPort, string expectedToken)
        {
            TcpClient dbTcp = null;
            try
            {
                NetworkStream wsStream = wsTcp.GetStream();
                string headersRaw = ReadHttpHeaders(wsStream);
                if (string.IsNullOrEmpty(headersRaw)) { wsTcp.Close(); return; }

                string wsKey = null;
                string authHeader = null;
                foreach (string line in headersRaw.Split(new[] { "\r\n" }, StringSplitOptions.RemoveEmptyEntries))
                {
                    int idx = line.IndexOf(':');
                    if (idx <= 0) continue;
                    string name = line.Substring(0, idx).Trim().ToLowerInvariant();
                    string val = line.Substring(idx + 1).Trim();
                    if (name == "sec-websocket-key") wsKey = val;
                    else if (name == "authorization") authHeader = val;
                }

                string supplied = "";
                if (!string.IsNullOrEmpty(authHeader) && authHeader.StartsWith("Bearer ", StringComparison.OrdinalIgnoreCase))
                {
                    supplied = authHeader.Substring(7).Trim();
                }

                if (string.IsNullOrEmpty(wsKey) || !ConstantTimeEquals(supplied, expectedToken))
                {
                    byte[] unauth = Encoding.ASCII.GetBytes("HTTP/1.1 401 Unauthorized\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
                    wsStream.Write(unauth, 0, unauth.Length);
                    wsStream.Flush();
                    wsTcp.Close();
                    return;
                }

                string acceptVal;
                using (SHA1 sha1 = SHA1.Create())
                {
                    byte[] hash = sha1.ComputeHash(Encoding.ASCII.GetBytes(wsKey + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"));
                    acceptVal = Convert.ToBase64String(hash);
                }

                byte[] handshake = Encoding.ASCII.GetBytes(
                    "HTTP/1.1 101 Switching Protocols\r\n" +
                    "Upgrade: websocket\r\n" +
                    "Connection: Upgrade\r\n" +
                    "Sec-WebSocket-Accept: " + acceptVal + "\r\n\r\n");
                wsStream.Write(handshake, 0, handshake.Length);
                wsStream.Flush();

                dbTcp = new TcpClient();
                dbTcp.NoDelay = true;
                dbTcp.Connect(targetHost, targetPort);
                NetworkStream dbStream = dbTcp.GetStream();

                object writeLock = new object();
                bool closed = false;

                Thread dbToWs = new Thread(() =>
                {
                    byte[] buf = new byte[32768];
                    try
                    {
                        while (!closed)
                        {
                            int n = dbStream.Read(buf, 0, buf.Length);
                            if (n <= 0) break;
                            lock (writeLock) { WriteWsFrame(wsStream, 0x02, buf, n); }
                        }
                    }
                    catch {}
                    finally
                    {
                        closed = true;
                        try { lock (writeLock) { WriteWsFrame(wsStream, 0x08, new byte[0], 0); } } catch {}
                        try { wsTcp.Close(); } catch {}
                    }
                });
                dbToWs.IsBackground = true;
                dbToWs.Start();

                while (!closed)
                {
                    int opcode;
                    byte[] payload = ReadWsFrame(wsStream, out opcode);
                    if (payload == null || opcode == 0x08) break;
                    if (opcode == 0x09)
                    {
                        lock (writeLock) { WriteWsFrame(wsStream, 0x0A, payload, payload.Length); }
                        continue;
                    }
                    if (opcode == 0x01 || opcode == 0x02 || opcode == 0x00)
                    {
                        if (payload.Length > 0)
                        {
                            dbStream.Write(payload, 0, payload.Length);
                            dbStream.Flush();
                        }
                    }
                }
                closed = true;
            }
            catch {}
            finally
            {
                try { if (dbTcp != null) dbTcp.Close(); } catch {}
                try { wsTcp.Close(); } catch {}
            }
        }

        static string ReadHttpHeaders(NetworkStream stream)
        {
            List<byte> buf = new List<byte>(1024);
            while (buf.Count < 16384)
            {
                int b = stream.ReadByte();
                if (b < 0) return null;
                buf.Add((byte)b);
                int c = buf.Count;
                if (c >= 4 && buf[c - 4] == 13 && buf[c - 3] == 10 && buf[c - 2] == 13 && buf[c - 1] == 10)
                {
                    return Encoding.ASCII.GetString(buf.ToArray());
                }
            }
            return null;
        }

        static bool ReadExact(Stream s, byte[] buf, int count)
        {
            int offset = 0;
            while (offset < count)
            {
                int n = s.Read(buf, offset, count - offset);
                if (n <= 0) return false;
                offset += n;
            }
            return true;
        }

        static byte[] ReadWsFrame(Stream s, out int opcode)
        {
            opcode = 0x08;
            byte[] hdr = new byte[2];
            if (!ReadExact(s, hdr, 2)) return null;
            opcode = hdr[0] & 0x0F;
            bool masked = (hdr[1] & 0x80) != 0;
            long len = hdr[1] & 0x7F;
            if (len == 126)
            {
                byte[] ext = new byte[2];
                if (!ReadExact(s, ext, 2)) return null;
                len = (ext[0] << 8) | ext[1];
            }
            else if (len == 127)
            {
                byte[] ext = new byte[8];
                if (!ReadExact(s, ext, 8)) return null;
                len = 0;
                for (int i = 0; i < 8; i++) len = (len << 8) | ext[i];
            }
            if (len < 0 || len > 16 * 1024 * 1024) return null;

            byte[] maskKey = new byte[4];
            if (masked && !ReadExact(s, maskKey, 4)) return null;

            byte[] payload = new byte[(int)len];
            if (len > 0 && !ReadExact(s, payload, (int)len)) return null;
            if (masked)
            {
                for (int i = 0; i < payload.Length; i++) payload[i] ^= maskKey[i % 4];
            }
            return payload;
        }

        static void WriteWsFrame(Stream s, int opcode, byte[] data, int count)
        {
            using (MemoryStream ms = new MemoryStream())
            {
                ms.WriteByte((byte)(0x80 | (opcode & 0x0F)));
                if (count < 126)
                {
                    ms.WriteByte((byte)count);
                }
                else if (count <= 65535)
                {
                    ms.WriteByte(126);
                    ms.WriteByte((byte)((count >> 8) & 0xFF));
                    ms.WriteByte((byte)(count & 0xFF));
                }
                else
                {
                    ms.WriteByte(127);
                    ulong ulen = (ulong)count;
                    for (int i = 7; i >= 0; i--) ms.WriteByte((byte)((ulen >> (i * 8)) & 0xFF));
                }
                if (count > 0) ms.Write(data, 0, count);
                byte[] frame = ms.ToArray();
                s.Write(frame, 0, frame.Length);
                s.Flush();
            }
        }

        static int RunClient(int localPort, string wssUrl, string token)
        {
            TcpListener listener = new TcpListener(IPAddress.Loopback, localPort);
            listener.Start();
            Console.WriteLine("PROXY_READY 127.0.0.1:" + localPort);
            Console.Out.Flush();

            while (true)
            {
                try
                {
                    TcpClient localTcp = listener.AcceptTcpClient();
                    localTcp.NoDelay = true;
                    Task.Run(() => HandleProxyClient(localTcp, wssUrl, token));
                }
                catch
                {
                    break;
                }
            }
            return 0;
        }

        static async Task HandleProxyClient(TcpClient localTcp, string wssUrl, string token)
        {
            ClientWebSocket ws = null;
            try
            {
                Exception lastEx = null;
                for (int attempt = 0; attempt < 4; attempt++)
                {
                    ClientWebSocket candidate = new ClientWebSocket();
                    candidate.Options.SetRequestHeader("Authorization", "Bearer " + token);
                    try
                    {
                        await candidate.ConnectAsync(new Uri(wssUrl), CancellationToken.None);
                        ws = candidate;
                        break;
                    }
                    catch (Exception ex)
                    {
                        lastEx = ex;
                        try { candidate.Dispose(); } catch {}
                    }
                    if (attempt < 3) await Task.Delay(500);
                }
                if (ws == null) throw (lastEx ?? new Exception("Failed to connect WebSocket tunnel."));
                NetworkStream tcpStream = localTcp.GetStream();

                Task t1 = Task.Run(async () =>
                {
                    byte[] buf = new byte[32768];
                    try
                    {
                        while (ws.State == WebSocketState.Open)
                        {
                            int n = await tcpStream.ReadAsync(buf, 0, buf.Length);
                            if (n <= 0) break;
                            await ws.SendAsync(new ArraySegment<byte>(buf, 0, n), WebSocketMessageType.Binary, true, CancellationToken.None);
                        }
                    }
                    catch {}
                    try { await ws.CloseOutputAsync(WebSocketCloseStatus.NormalClosure, "EOF", CancellationToken.None); } catch {}
                });

                Task t2 = Task.Run(async () =>
                {
                    byte[] buf = new byte[32768];
                    try
                    {
                        while (ws.State == WebSocketState.Open)
                        {
                            WebSocketReceiveResult res = await ws.ReceiveAsync(new ArraySegment<byte>(buf), CancellationToken.None);
                            if (res.MessageType == WebSocketMessageType.Close) break;
                            if (res.Count > 0)
                            {
                                await tcpStream.WriteAsync(buf, 0, res.Count);
                                await tcpStream.FlushAsync();
                            }
                        }
                    }
                    catch {}
                    try { localTcp.Close(); } catch {}
                });

                await Task.WhenAny(t1, t2);
            }
            catch {}
            finally
            {
                try { if (ws != null) ws.Dispose(); } catch {}
                try { localTcp.Close(); } catch {}
            }
        }
    }
}
'@

    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    $needsBuild = -not (Test-Path $exePath)
    if (-not $needsBuild -and (Test-Path $csPath)) {
        $existingSrc = [System.IO.File]::ReadAllText($csPath, $utf8NoBom)
        if ($existingSrc -ne $csSource) { $needsBuild = $true }
    } elseif (-not (Test-Path $csPath)) {
        $needsBuild = $true
    }

    if ($needsBuild) {
        [System.IO.File]::WriteAllText($csPath, $csSource, $utf8NoBom)
        $csc = Get-JavisCscPath
        $out = & $csc /nologo /optimize+ /target:exe /out:$exePath $csPath 2>&1
        if ($LASTEXITCODE -ne 0 -or -not (Test-Path $exePath)) {
            throw "Failed to compile BBJavisTunnel.exe: $out"
        }
    }
    return $exePath
}

function Ensure-CloudflaredBinary {
    param([Parameter(Mandatory = $true)][string]$BinDir)
    if (-not (Test-Path $BinDir)) {
        $null = New-Item -ItemType Directory -Path $BinDir -Force
    }
    $cfPath = Join-Path $BinDir "cloudflared.exe"
    if (Test-Path $cfPath) {
        return $cfPath
    }

    $dlUrl = "https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-windows-amd64.exe"
    $apiUrl = "https://api.github.com/repos/cloudflare/cloudflared/releases/latest"

    $expectedSha = $null
    try {
        $wcApi = New-Object System.Net.WebClient
        $wcApi.Headers.Add("User-Agent", "BB_Javis/2.0")
        $relJson = $wcApi.DownloadString($apiUrl) | ConvertFrom-Json
        $wcApi.Dispose()
        $asset = $relJson.assets | Where-Object { $_.name -eq "cloudflared-windows-amd64.exe" } | Select-Object -First 1
        if ($asset -and $asset.digest -and $asset.digest -match "^sha256:([0-9a-fA-F]{64})$") {
            $expectedSha = $Matches[1].ToLower()
        }
    } catch {}

    $tmpDl = Join-Path $BinDir ("cloudflared_" + [Guid]::NewGuid().ToString("N").Substring(0, 6) + ".tmp")
    $wc = New-Object System.Net.WebClient
    $wc.Headers.Add("User-Agent", "BB_Javis/2.0")
    try {
        $wc.DownloadFile($dlUrl, $tmpDl)
    } finally {
        $wc.Dispose()
    }

    if ($expectedSha) {
        $actualSha = (Get-FileHash -Path $tmpDl -Algorithm SHA256).Hash.ToLower()
        if ($actualSha -ne $expectedSha) {
            Remove-Item $tmpDl -Force -ErrorAction SilentlyContinue
            throw "cloudflared.exe SHA-256 verification failed! Expected $expectedSha got $actualSha"
        }
    }

    Move-Item -Path $tmpDl -Destination $cfPath -Force
    return $cfPath
}
# __END_JAVIS_LIB__

$utf8NoBom = New-Object System.Text.UTF8Encoding($false)
$null = Disable-JavisConsoleQuickEdit

$script:SelfProcess = [System.Diagnostics.Process]::GetCurrentProcess()
$script:CpuCoreCount = [Math]::Max(1, [Environment]::ProcessorCount)
$script:LastCpuSampleUtc = [DateTime]::UtcNow
$script:LastCpuTimeSec = $script:SelfProcess.TotalProcessorTime.TotalSeconds
$script:LastRamMb = [int][Math]::Round($script:SelfProcess.WorkingSet64 / 1MB)
$script:LastCpuPct = 0.0

function Get-JavisAgentResourceUsage {
    try {
        $now = [DateTime]::UtcNow
        $elapsedSec = ($now - $script:LastCpuSampleUtc).TotalSeconds
        if ($elapsedSec -ge 1.0) {
            $script:SelfProcess.Refresh()
            $cpuSec = $script:SelfProcess.TotalProcessorTime.TotalSeconds
            $deltaCpu = $cpuSec - $script:LastCpuTimeSec
            $rawPct = ($deltaCpu / ($elapsedSec * $script:CpuCoreCount)) * 100.0
            if ($rawPct -lt 0.0) { $rawPct = 0.0 }
            elseif ($rawPct -gt 100.0) { $rawPct = 100.0 }
            $script:LastCpuPct = [Math]::Round($rawPct, 1)
            $script:LastRamMb = [int][Math]::Round($script:SelfProcess.WorkingSet64 / 1MB)
            $script:LastCpuSampleUtc = $now
            $script:LastCpuTimeSec = $cpuSec
        }
    } catch {}
    return @{
        RamMb  = $script:LastRamMb
        CpuPct = $script:LastCpuPct.ToString("0.0", [System.Globalization.CultureInfo]::InvariantCulture)
    }
}

function Add-JavisUiLog {
    param([string]$Message = "")
    if ([string]::IsNullOrWhiteSpace($Message) -or -not $script:TrayState) { return }
    try {
        $ts = [DateTime]::Now.ToString("HH:mm:ss")
        $entry = "[$ts] $Message"
        $list = $script:TrayState.LogLines
        if ($null -ne $list) {
            [void]$list.Add($entry)
            while ($list.Count -gt 50) { $list.RemoveAt(0) }
            $script:TrayState.LogVersion = [int]$script:TrayState.LogVersion + 1
        }
    } catch {}
}

function Update-JavisConsoleTitle {
    param([string]$State = "ONLINE")
    $res = Get-JavisAgentResourceUsage
    $idleMin = if ($script:LastActivityUtc) { [int][Math]::Floor(([DateTime]::UtcNow - $script:LastActivityUtc).TotalMinutes) } else { 0 }
    $hbStr = if ($script:LastHeartbeatUtc -and $script:LastHeartbeatUtc -gt [DateTime]::MinValue) { $script:LastHeartbeatUtc.ToLocalTime().ToString("HH:mm:ss") } else { "--:--:--" }
    if ($script:TrayState) {
        $script:TrayState.DeviceId = $script:DeviceId
        $script:TrayState.RamMb = $res.RamMb
        $script:TrayState.CpuPct = $res.CpuPct
        $script:TrayState.Status = $State
        $script:TrayState.IdleMin = $idleMin
        $script:TrayState.IdleMaxMin = [int]$IdleTimeoutMinutes
        $script:TrayState.HbTime = $hbStr
        if ($script:TrayState.ExitRequested) { $script:isExiting = $true }
    }
    try {
        $idleInfo = if ($IdleTimeoutMinutes -gt 0) { " | Idle: ${idleMin}m/$([int]$IdleTimeoutMinutes)m" } else { "" }
        [Console]::Title = "BB_JAVIS v$($script:AgentVersion) [$($script:PrivilegeLabel)] [$State] PIN: $($script:DeviceId) | RAM: $($res.RamMb)MB CPU: $($res.CpuPct)% | HB: $hbStr$idleInfo"
    } catch {}
}
$javisDataDir = Join-Path $env:ProgramData "BB_Javis"
$dbProfilesFile = Join-Path $javisDataDir "db_profiles.dpapi"

trap {
    if ($script:isExiting) { break }
    try {
        Write-Host "[WARN] Caught error: $($_.Exception.Message)" -ForegroundColor Yellow
    } catch {}
    continue
}

function Resolve-JavisGatewayUrl {
    param([string]$ArgUrl)
    if (-not [string]::IsNullOrWhiteSpace($ArgUrl)) { return $ArgUrl.Trim().TrimEnd('/') + "/" }
    if (-not [string]::IsNullOrWhiteSpace($env:BB_JAVIS_GATEWAY_URL)) { return $env:BB_JAVIS_GATEWAY_URL.Trim().TrimEnd('/') + "/" }
    return "https://bb-javis-gateway.apisit-yimboa.workers.dev/"
}

function Save-JavisDbProfile {
    param([string]$Name, [string]$ConnStr)
    if (-not (Test-Path $javisDataDir)) { $null = New-Item -ItemType Directory -Path $javisDataDir -Force }
    $map = @{}
    if (Test-Path $dbProfilesFile) {
        try {
            $encRaw = [System.IO.File]::ReadAllText($dbProfilesFile, $utf8NoBom)
            $plainJson = Unprotect-JavisLocalSecret -ProtectedBase64 $encRaw -Scope "LocalMachine"
            $obj = $plainJson | ConvertFrom-Json
            foreach ($p in $obj.PSObject.Properties) { $map[$p.Name] = $p.Value }
        } catch {}
    }
    $map[$Name] = $ConnStr
    $newJson = $map | ConvertTo-Json -Compress
    $encOut = Protect-JavisLocalSecret -PlainText $newJson -Scope "LocalMachine"
    [System.IO.File]::WriteAllText($dbProfilesFile, $encOut, $utf8NoBom)
}

function Get-JavisDbConnectionString {
    param([string]$ProfileName, [string]$OverrideConn)
    if (-not [string]::IsNullOrWhiteSpace($OverrideConn)) { return $OverrideConn }
    if ([string]::IsNullOrWhiteSpace($ProfileName)) { $ProfileName = "Default" }
    if (Test-Path $dbProfilesFile) {
        $encRaw = [System.IO.File]::ReadAllText($dbProfilesFile, $utf8NoBom)
        $plainJson = Unprotect-JavisLocalSecret -ProtectedBase64 $encRaw -Scope "LocalMachine"
        $obj = $plainJson | ConvertFrom-Json
        if ($obj -and $obj.PSObject.Properties[$ProfileName]) {
            return $obj.PSObject.Properties[$ProfileName].Value.ToString()
        }
    }
    throw "DB Profile '$ProfileName' not found on customer server. Run with -ConfigureDbProfile first."
}

if ($ConfigureDbProfile.IsPresent) {
    if ([string]::IsNullOrWhiteSpace($DbProfileName)) { $DbProfileName = Read-Host "Enter DB Profile Name (e.g. MainDB)" }
    if ([string]::IsNullOrWhiteSpace($DbConnectionString)) {
        $sec = Read-Host "Enter SQL ConnectionString for '$DbProfileName'" -AsSecureString
        $bstr = [System.Runtime.InteropServices.Marshal]::SecureStringToBSTR($sec)
        try { $DbConnectionString = [System.Runtime.InteropServices.Marshal]::PtrToStringAuto($bstr) }
        finally { [System.Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr) }
    }
    Save-JavisDbProfile -Name $DbProfileName -ConnStr $DbConnectionString
    Write-Host "[OK] Saved DPAPI-encrypted DB profile '$DbProfileName' to $dbProfilesFile" -ForegroundColor Green
    return
}

$BaseUrl = Resolve-JavisGatewayUrl -ArgUrl $GatewayUrl
if ([string]::IsNullOrWhiteSpace($BaseUrl)) {
    if ([Environment]::UserInteractive) {
        $entered = Read-Host "Enter BB_JAVIS Cloudflare Gateway URL (e.g. https://bb-javis-gateway.example.workers.dev)"
        if (-not [string]::IsNullOrWhiteSpace($entered)) {
            $BaseUrl = $entered.Trim().TrimEnd('/') + "/"
        }
    }
    if ([string]::IsNullOrWhiteSpace($BaseUrl)) {
        throw "GatewayUrl is required. Pass -GatewayUrl or set BB_JAVIS_GATEWAY_URL."
    }
}

function Invoke-GatewayHttp {
    param(
        [Parameter(Mandatory = $true)][string]$Uri,
        [string]$Method = "GET",
        [string]$Body = $null,
        [int]$TimeoutSec = 15,
        [string]$Key = $script:DeviceToken,
        [hashtable]$ExtraHeaders = @{}
    )
    $request = [System.Net.HttpWebRequest]::Create($Uri)
    $request.Method = $Method
    $request.Timeout = $TimeoutSec * 1000
    $request.ReadWriteTimeout = $TimeoutSec * 1000
    $request.KeepAlive = $false

    if (-not [string]::IsNullOrWhiteSpace($Key)) {
        $request.Headers["X-Javis-Key"] = $Key
    }
    foreach ($hk in $ExtraHeaders.Keys) {
        $request.Headers[$hk] = $ExtraHeaders[$hk]
    }

    if (-not [string]::IsNullOrEmpty($Body)) {
        $request.ContentType = "application/json; charset=utf-8"
        $bytes = $utf8NoBom.GetBytes($Body)
        $request.ContentLength = $bytes.Length
        $reqStream = $request.GetRequestStream()
        try {
            $reqStream.Write($bytes, 0, $bytes.Length)
        } finally {
            $reqStream.Close()
        }
    }

    try {
        $response = $request.GetResponse()
        $respStream = $response.GetResponseStream()
        $reader = New-Object System.IO.StreamReader($respStream, $utf8NoBom)
        $result = $reader.ReadToEnd()
        $reader.Close()
        $respStream.Close()
        $response.Close()
        return $result
    } catch [System.Net.WebException] {
        $webResp = $_.Exception.Response
        if ($webResp) {
            try {
                $respStream = $webResp.GetResponseStream()
                $reader = New-Object System.IO.StreamReader($respStream, $utf8NoBom)
                $errResult = $reader.ReadToEnd()
                $reader.Close()
                $respStream.Close()
                $webResp.Close()
                return $errResult
            } catch {}
        }
        throw $_
    } finally {
        try { $request.Abort() } catch {}
    }
}

# Create ephemeral Device Identity + RSA-2048 keypair in memory (Temp Mode)
$script:DeviceId = ""
$script:DeviceToken = ""
$script:TenantId = ""
$script:PairedAdmins = @{}
$script:DeviceCustomName = if (-not [string]::IsNullOrWhiteSpace($DeviceName)) { $DeviceName.Trim() } elseif (-not [string]::IsNullOrWhiteSpace($env:BB_JAVIS_HOST)) { $env:BB_JAVIS_HOST.Trim() } else { $env:COMPUTERNAME }
$script:DevicePrivXml = ""
$script:DevicePubXml = ""

function New-Javis4DigitPin {
    $rb = New-JavisRandomBytes -Length 2
    $val = ([uint16]$rb[0] -shl 8) -bor [uint16]$rb[1]
    return (1000 + ($val % 9000)).ToString()
}

Show-JavisStartupProgress -Percent 50 -Step "Generating RSA-2048 E2E keys..."
$script:DeviceId = New-Javis4DigitPin
$kp = New-JavisRsaKeyPair
$script:DevicePrivXml = $kp.PrivateXml
$script:DevicePubXml = $kp.PublicXml

$script:LastActivityUtc = [DateTime]::UtcNow

function Get-JavisBigPinLines {
    param([Parameter(Mandatory = $true)][string]$Pin)
    $digits = @{
        '0' = @('#####', '#   #', '#   #', '#   #', '#####')
        '1' = @('  ## ', ' # # ', '   # ', '   # ', ' ####')
        '2' = @('#####', '    #', '#####', '#    ', '#####')
        '3' = @('#####', '    #', '#####', '    #', '#####')
        '4' = @('#   #', '#   #', '#####', '    #', '    #')
        '5' = @('#####', '#    ', '#####', '    #', '#####')
        '6' = @('#####', '#    ', '#####', '#   #', '#####')
        '7' = @('#####', '    #', '   # ', '  #  ', '  #  ')
        '8' = @('#####', '#   #', '#####', '#   #', '#####')
        '9' = @('#####', '#   #', '#####', '    #', '#####')
    }
    $lines = New-Object string[] 5
    $chars = $Pin.ToCharArray()
    for ($row = 0; $row -lt 5; $row++) {
        $parts = New-Object System.Collections.Generic.List[string]
        foreach ($ch in $chars) {
            $k = [string]$ch
            if ($digits.ContainsKey($k)) {
                $parts.Add($digits[$k][$row])
            } else {
                $parts.Add('     ')
            }
        }
        $lines[$row] = ($parts -join '  ')
    }
    return $lines
}

function Format-JavisBoxCell {
    param([string]$Text = "", [int]$Width = 33, [switch]$Center)
    if ($null -eq $Text) { $Text = "" }
    if ($Text.Length -gt $Width) {
        if ($Width -gt 3) { $Text = $Text.Substring(0, $Width - 3) + "..." }
        else { $Text = $Text.Substring(0, $Width) }
    }
    if ($Center.IsPresent) {
        $padTotal = $Width - $Text.Length
        $padLeft = [int][Math]::Floor($padTotal / 2)
        return ((" " * $padLeft) + $Text).PadRight($Width)
    }
    return $Text.PadRight($Width)
}

function Invoke-DevicePairing {
    $backoffSec = 3
    while (-not $script:isExiting) {
        $code = ""
        $pairSecret = ""
        for ($attempt = 0; $attempt -lt 10; $attempt++) {
            if ($script:isExiting) { return }
            Invoke-IdleTimeoutShutdownIfExpired
            if ($attempt -gt 0 -or $script:DeviceId -notmatch "^\d{4}$") {
                $script:DeviceId = New-Javis4DigitPin
            }
            $code = $script:DeviceId
            $reqBody = @{
                device_id      = $script:DeviceId
                pairing_code   = $code
                hostname       = $env:COMPUTERNAME
                custom_name    = $script:DeviceCustomName
                device_pub_key = $script:DevicePubXml
                agent_version  = $script:AgentVersion
            } | ConvertTo-Json -Compress

            $respRaw = $null
            $respObj = $null
            try {
                Show-JavisStartupProgress -Percent 85 -Step "Requesting 4-digit PIN from Gateway..."
                $respRaw = Invoke-GatewayHttp -Uri ($BaseUrl + "pairing/request") -Method "POST" -Body $reqBody -TimeoutSec 15 -Key ""
                $respObj = $respRaw | ConvertFrom-Json -ErrorAction SilentlyContinue
            } catch {
                Show-JavisStartupProgress -Clear
                Write-Host "[PAIRING] Network error requesting PIN ($($_.Exception.Message)). Retrying in ${backoffSec}s..." -ForegroundColor Yellow
                Update-JavisConsoleTitle -State "RETRY-PAIR"
                Start-Sleep -Seconds $backoffSec
                $backoffSec = [Math]::Min(15, $backoffSec + 2)
                continue
            }

            if ($respObj -and $respObj.error -eq "Conflict") {
                $script:DeviceId = New-Javis4DigitPin
                continue
            }
            if ($respObj -and $respObj.pairing_secret) {
                $pairSecret = $respObj.pairing_secret
                $backoffSec = 3
                break
            }
            Write-Host "[PAIRING] Unexpected gateway response. Retrying in ${backoffSec}s..." -ForegroundColor Yellow
            Update-JavisConsoleTitle -State "RETRY-PAIR"
            Start-Sleep -Seconds $backoffSec
            $backoffSec = [Math]::Min(15, $backoffSec + 2)
        }
        if (-not $pairSecret) {
            Write-Host "[PAIRING] Could not reserve PIN yet. Retrying in ${backoffSec}s..." -ForegroundColor Yellow
            Update-JavisConsoleTitle -State "RETRY-PAIR"
            Start-Sleep -Seconds $backoffSec
            $backoffSec = [Math]::Min(15, $backoffSec + 2)
            continue
        }

        $copiedPin = $false
        try { Set-Clipboard -Value $code; $copiedPin = $true } catch {}

        Show-JavisStartupProgress -Percent 100 -Step "Ready!"
        Show-JavisStartupProgress -Clear
        $leftW = 33
        $rightW = 34
        $sep = "+" + ("-" * $leftW) + "+" + ("-" * $rightW) + "+"
        $pinLines = Get-JavisBigPinLines -Pin $code
        $pinBadge = if ($copiedPin) { "[ PIN: $code | Copied! ]" } else { "[ PIN: $code ]" }
        $idleText = if ($IdleTimeoutMinutes -gt 0) { "$([int]$IdleTimeoutMinutes) min auto-close" } else { "Disabled" }
        $hostLabel = if ($script:DeviceCustomName -and $script:DeviceCustomName -ne $env:COMPUTERNAME) { "$($script:DeviceCustomName) ($env:COMPUTERNAME)" } else { "$env:COMPUTERNAME" }
        $privColor = if ($script:IsAdmin) { "Cyan" } else { "Yellow" }

        $rows = @(
            @{ L = "";            LC = "Green"; R = "  App  : BB_JAVIS v$($script:AgentVersion)"; RC = "White" },
            @{ L = $pinLines[0];  LC = "Green"; R = "  Host : $hostLabel";                        RC = "White" },
            @{ L = $pinLines[1];  LC = "Green"; R = "  Priv : $($script:PrivilegeLabel)";          RC = $privColor },
            @{ L = $pinLines[2];  LC = "Green"; R = "  Idle : $idleText";                          RC = "Gray" },
            @{ L = $pinLines[3];  LC = "Green"; R = "";                                            RC = "Gray" },
            @{ L = $pinLines[4];  LC = "Green"; R = "  Run on Dev:";                               RC = "Yellow" },
            @{ L = "";            LC = "Green"; R = "  send_remote_command.bat";                   RC = "White" },
            @{ L = $pinBadge;     LC = "Cyan";  R = "    -Pair $code";                             RC = "Yellow" }
        )

        Write-Host $sep -ForegroundColor DarkCyan
        Write-Host "|" -NoNewline -ForegroundColor DarkCyan
        Write-Host (Format-JavisBoxCell -Text "REMOTE PAIRING PIN" -Width $leftW -Center) -NoNewline -ForegroundColor Yellow
        Write-Host "|" -NoNewline -ForegroundColor DarkCyan
        Write-Host (Format-JavisBoxCell -Text "  SYSTEM INFO" -Width $rightW) -NoNewline -ForegroundColor Yellow
        Write-Host "|" -ForegroundColor DarkCyan
        Write-Host $sep -ForegroundColor DarkCyan

        foreach ($r in $rows) {
            Write-Host "|" -NoNewline -ForegroundColor DarkCyan
            Write-Host (Format-JavisBoxCell -Text $r.L -Width $leftW -Center) -NoNewline -ForegroundColor $r.LC
            Write-Host "|" -NoNewline -ForegroundColor DarkCyan
            Write-Host (Format-JavisBoxCell -Text $r.R -Width $rightW) -NoNewline -ForegroundColor $r.RC
            Write-Host "|" -ForegroundColor DarkCyan
        }
        Write-Host $sep -ForegroundColor DarkCyan
        Add-JavisUiLog "Waiting for pairing (PIN: $code)..."
        if ($script:TrayState) { $script:TrayState.ShowCardOnReady = $true }
        Update-JavisConsoleTitle -State "WAIT-PAIR"

        $expiredPin = $false
        while (-not $script:isExiting) {
            Start-Sleep -Seconds 2
            Invoke-IdleTimeoutShutdownIfExpired
            Update-JavisConsoleTitle -State "WAIT-PAIR"
            try {
                $statusRaw = Invoke-GatewayHttp -Uri ($BaseUrl + "pairing/status/$code") -Method "GET" -TimeoutSec 10 -Key "" -ExtraHeaders @{ "X-Pairing-Secret" = $pairSecret }
                $statusObj = $statusRaw | ConvertFrom-Json
                if ($statusObj -and $statusObj.status -eq "claimed" -and $statusObj.device_token) {
                    if ($statusObj.device_id) { $script:DeviceId = $statusObj.device_id.ToString() }
                    $script:DeviceToken = $statusObj.device_token.ToString()
                    $script:TenantId = $statusObj.tenant.ToString()
                    $script:PairedAdmins[$statusObj.admin_id.ToString()] = $statusObj.admin_pub_key.ToString()
                    $script:LastActivityUtc = [DateTime]::UtcNow
                    Add-JavisUiLog "Paired with admin '$($statusObj.admin_id)' (Tenant: $($script:TenantId))."
                    Write-Host "[PAIRED] Paired with admin '$($statusObj.admin_id)' -> Remote PIN: [ $($script:DeviceId) ] (Tenant: $($script:TenantId))." -ForegroundColor Green
                    return
                }
                if ($statusObj -and $statusObj.error -eq "Gone") {
                    Write-Host "[PAIRING] Pairing PIN expired. Generating a new 4-digit PIN..." -ForegroundColor Yellow
                    $script:DeviceId = New-Javis4DigitPin
                    $expiredPin = $true
                    break
                }
            } catch {}
        }
        if (-not $expiredPin) { break }
    }
}

function Get-LocalIPv4 {
    try {
        $ip = (Get-NetIPAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue |
               Where-Object { $_.IPAddress -notlike "127.*" -and $_.IPAddress -notlike "169.254.*" } |
               Select-Object -ExpandProperty IPAddress -First 1)
        if ($ip) { return $ip }
    } catch {}
    return "127.0.0.1"
}

$script:DeviceLocalIp = Get-LocalIPv4
$script:LastHeartbeatUtc = [DateTime]::MinValue
$script:ActiveTunnels = @{}
$script:isExiting = $false
$script:restartRequested = $false

function Update-DeviceHeartbeat {
    param([string]$Status = "online")
    $devUrl = $BaseUrl + "devices/$($script:DeviceId).json"
    for ($hbTry = 1; $hbTry -le 3; $hbTry++) {
        if ($script:isExiting -and $Status -eq "online") { return }
        try {
            $devData = @{
                device_id      = $script:DeviceId
                hostname       = $env:COMPUTERNAME
                custom_name    = $script:DeviceCustomName
                local_ip       = $script:DeviceLocalIp
                device_pub_key = $script:DevicePubXml
                service_mode   = $false
                status         = $Status
                agent_version  = $script:AgentVersion
                last_heartbeat = [DateTime]::UtcNow.ToString("yyyy-MM-ddTHH:mm:ssZ")
                tenant         = $script:TenantId
            } | ConvertTo-Json -Compress
            $null = Invoke-GatewayHttp -Uri $devUrl -Method "PUT" -Body $devData -TimeoutSec 10
            $script:LastHeartbeatUtc = [DateTime]::UtcNow
            return
        } catch {
            if ($hbTry -lt 3) {
                Start-Sleep -Milliseconds 1500
            }
        }
    }
}

function Close-JavisTunnelById {
    param([string]$TunnelId)
    if (-not $script:ActiveTunnels.ContainsKey($TunnelId)) { return }
    $t = $script:ActiveTunnels[$TunnelId]
    try { if ($t.cf_proc -and -not $t.cf_proc.HasExited) { Stop-Process -Id $t.cf_proc.Id -Force -ErrorAction SilentlyContinue } } catch {}
    try { if ($t.ws_proc -and -not $t.ws_proc.HasExited) { Stop-Process -Id $t.ws_proc.Id -Force -ErrorAction SilentlyContinue } } catch {}
    if (-not [string]::IsNullOrWhiteSpace($t.temp_sql_user) -and -not [string]::IsNullOrWhiteSpace($t.db_conn)) {
        try {
            $sqlConn = New-Object System.Data.SqlClient.SqlConnection($t.db_conn)
            $sqlConn.Open()
            $cmd = $sqlConn.CreateCommand()
            $uEsc = $t.temp_sql_user.Replace("]", "]]")
            $cmd.CommandText = "IF EXISTS (SELECT 1 FROM sys.database_principals WHERE name = N'$($t.temp_sql_user)') DROP USER [$uEsc]; IF EXISTS (SELECT 1 FROM sys.server_principals WHERE name = N'$($t.temp_sql_user)') DROP LOGIN [$uEsc];"
            $null = $cmd.ExecuteNonQuery()
            $sqlConn.Close()
        } catch {}
    }
    $script:ActiveTunnels.Remove($TunnelId)
    if (-not $script:isExiting) { $script:LastActivityUtc = [DateTime]::UtcNow }
}

function Close-ExpiredTunnels {
    $now = [DateTime]::UtcNow
    foreach ($tid in @($script:ActiveTunnels.Keys)) {
        if ($now -ge $script:ActiveTunnels[$tid].expires_utc) {
            Close-JavisTunnelById -TunnelId $tid
        }
    }
}

$script:TrayState = [hashtable]::Synchronized(@{
    Version         = $script:AgentVersion
    Privilege       = $script:PrivilegeLabel
    HostName        = $env:COMPUTERNAME
    TransportMode   = "WebSocket + R2"
    DeviceId        = $script:DeviceId
    Status          = "STARTING"
    RamMb           = $script:LastRamMb
    CpuPct          = "0.0"
    IdleMin         = 0
    IdleMaxMin      = [int]$IdleTimeoutMinutes
    HbTime          = "--:--:--"
    LogLines        = [System.Collections.ArrayList]::Synchronized((New-Object System.Collections.ArrayList))
    LogVersion      = 0
    ShowCardOnReady = $false
    ConsoleHidden   = $false
    HostHwnd        = [IntPtr]::Zero
    StopRequested   = $false
    ExitRequested   = $false
    Runspace        = $null
    PowerShell      = $null
    AsyncResult     = $null
})

function Invoke-JavisTrimWorkingSet {
    try {
        [System.GC]::Collect()
        [System.GC]::WaitForPendingFinalizers()
        [System.GC]::Collect()
        Ensure-JavisWin32Api
        $proc = [System.Diagnostics.Process]::GetCurrentProcess()
        [void][BBJavisWin32]::SetProcessWorkingSetSize($proc.Handle, [IntPtr](-1), [IntPtr](-1))
        $proc.Refresh()
        $script:LastRamMb = [int][Math]::Round($proc.WorkingSet64 / 1MB)
        if ($script:TrayState) { $script:TrayState.RamMb = $script:LastRamMb }
    } catch {}
}

function Start-JavisTrayController {
    try {
        if (-not [Environment]::UserInteractive) { return }
        Ensure-JavisWin32Api
        $hwnd = $script:InitialHostHwnd
        if (-not $hwnd -or $hwnd -eq [IntPtr]::Zero -or -not [BBJavisWin32]::IsWindow($hwnd)) {
            $hwnd = Get-JavisHostWindowHandle
        }
        if ($hwnd -eq [IntPtr]::Zero) { return }

        $script:TrayState.HostHwnd = $hwnd
        $script:TrayState.ConsoleHidden = $false
        $script:TrayState.DeviceId = $script:DeviceId
        $script:TrayState.StopRequested = $false
        $script:TrayState.ExitRequested = $false

        $rs = [runspacefactory]::CreateRunspace()
        $rs.ApartmentState = "STA"
        $rs.ThreadOptions = "ReuseThread"
        $rs.Open()

        $ps = [powershell]::Create()
        $ps.Runspace = $rs
        $null = $ps.AddScript({
            param($State, [IntPtr]$Hwnd, [int]$ParentPid)
            try {
                Add-Type -AssemblyName System.Windows.Forms -ErrorAction Stop
                Add-Type -AssemblyName System.Drawing -ErrorAction Stop
            } catch {
                return
            }

            $notifyIcon = $null
            $menu = $null
            $timer = $null
            $form = $null
            $appIcon = $null
            $ownsIcon = $false
            try {
                [System.Windows.Forms.Application]::EnableVisualStyles()
                try {
                    $procPath = (Get-Process -Id $ParentPid -ErrorAction Stop).MainModule.FileName
                    if ($procPath -and (Test-Path $procPath)) {
                        $appIcon = [System.Drawing.Icon]::ExtractAssociatedIcon($procPath)
                        $ownsIcon = $true
                    }
                } catch {}
                if (-not $appIcon) {
                    $appIcon = [System.Drawing.SystemIcons]::Application
                }

                $pin = if ($State.DeviceId) { $State.DeviceId.ToString() } else { "----" }
                $ram = if ($null -ne $State.RamMb) { $State.RamMb.ToString() } else { "0" }
                $cpu = if ($State.CpuPct) { $State.CpuPct.ToString() } else { "0.0" }
                $ver = if ($State.Version) { $State.Version.ToString() } else { "2.7.3" }
                $priv = if ($State.Privilege) { $State.Privilege.ToString() } else { "USER" }
                $hName = if ($State.HostName) { $State.HostName.ToString() } else { "" }
                $tMode = if ($State.TransportMode) { $State.TransportMode.ToString() } else { "WebSocket + R2" }
                $script:lastPin = $pin
                $script:lastLogVer = -1
                $script:isConsoleHidden = $false
                $script:cardShownOnce = $false
                $script:copyResetUtc = [DateTime]::MinValue
                $script:tickCounter = 0

                $initTip = "BB_JAVIS [$pin] RAM:${ram}MB CPU:${cpu}%"
                if ($initTip.Length -gt 63) { $initTip = $initTip.Substring(0, 63) }
                $script:lastTip = $initTip

                # Pro Dashboard WinApp (460 x 455 px, Dark Modern #181A20)
                $bgDark = [System.Drawing.Color]::FromArgb(24, 26, 32)
                $bgHeader = [System.Drawing.Color]::FromArgb(32, 35, 44)
                $bgCard = [System.Drawing.Color]::FromArgb(34, 38, 49)
                $bgLog = [System.Drawing.Color]::FromArgb(15, 17, 23)
                $colGreen = [System.Drawing.Color]::FromArgb(34, 197, 94)
                $colGreenBtn = [System.Drawing.Color]::FromArgb(22, 163, 74)
                $colGrayBtn = [System.Drawing.Color]::FromArgb(43, 48, 59)
                $colDangerBtn = [System.Drawing.Color]::FromArgb(153, 27, 27)
                $colBorder = [System.Drawing.Color]::FromArgb(63, 70, 84)
                $colMuted = [System.Drawing.Color]::FromArgb(156, 163, 175)
                $colLogText = [System.Drawing.Color]::FromArgb(209, 213, 219)
                $colAmber = [System.Drawing.Color]::FromArgb(245, 158, 11)
                $colOrange = [System.Drawing.Color]::FromArgb(251, 146, 60)
                $colCyan = [System.Drawing.Color]::FromArgb(56, 189, 248)

                $form = New-Object System.Windows.Forms.Form
                $form.Text = "BB_JAVIS v$ver"
                $form.ClientSize = New-Object System.Drawing.Size(460, 455)
                $form.FormBorderStyle = [System.Windows.Forms.FormBorderStyle]::FixedSingle
                $form.MaximizeBox = $false
                $form.StartPosition = [System.Windows.Forms.FormStartPosition]::CenterScreen
                $form.BackColor = $bgDark
                $form.ForeColor = [System.Drawing.Color]::White
                $form.Icon = $appIcon
                $form.ShowInTaskbar = $true

                $pnlHeader = New-Object System.Windows.Forms.Panel
                $pnlHeader.Dock = [System.Windows.Forms.DockStyle]::Top
                $pnlHeader.Height = 42
                $pnlHeader.BackColor = $bgHeader
                $form.Controls.Add($pnlHeader)

                $lblAppTitle = New-Object System.Windows.Forms.Label
                $lblAppTitle.Text = "BB_JAVIS v$ver"
                $lblAppTitle.Font = New-Object System.Drawing.Font("Segoe UI", 10.5, [System.Drawing.FontStyle]::Bold)
                $lblAppTitle.ForeColor = [System.Drawing.Color]::White
                $lblAppTitle.AutoSize = $true
                $lblAppTitle.Location = New-Object System.Drawing.Point(16, 11)
                $pnlHeader.Controls.Add($lblAppTitle)

                $lblPriv = New-Object System.Windows.Forms.Label
                $lblPriv.Text = "[$priv]"
                $lblPriv.Font = New-Object System.Drawing.Font("Segoe UI", 8.5, [System.Drawing.FontStyle]::Bold)
                $lblPriv.ForeColor = if ($priv -eq "ADMIN") { $colCyan } else { $colAmber }
                $lblPriv.AutoSize = $true
                $lblPriv.Location = New-Object System.Drawing.Point(148, 13)
                $pnlHeader.Controls.Add($lblPriv)

                $lblStatus = New-Object System.Windows.Forms.Label
                $lblStatus.Text = "WAIT-PAIR"
                $lblStatus.Font = New-Object System.Drawing.Font("Segoe UI", 9, [System.Drawing.FontStyle]::Bold)
                $lblStatus.ForeColor = $colAmber
                $lblStatus.TextAlign = [System.Drawing.ContentAlignment]::MiddleRight
                $lblStatus.AutoSize = $false
                $lblStatus.SetBounds(280, 10, 164, 22)
                $pnlHeader.Controls.Add($lblStatus)

                $lblPinTitle = New-Object System.Windows.Forms.Label
                $lblPinTitle.Text = "REMOTE PAIRING PIN"
                $lblPinTitle.Font = New-Object System.Drawing.Font("Segoe UI", 8, [System.Drawing.FontStyle]::Bold)
                $lblPinTitle.ForeColor = $colMuted
                $lblPinTitle.AutoSize = $false
                $lblPinTitle.SetBounds(18, 52, 290, 16)
                $form.Controls.Add($lblPinTitle)

                $lblPin = New-Object System.Windows.Forms.Label
                $lblPin.Text = ($pin.ToCharArray() -join "  ")
                $lblPin.Font = New-Object System.Drawing.Font("Segoe UI", 48, [System.Drawing.FontStyle]::Bold)
                $lblPin.ForeColor = $colGreen
                $lblPin.TextAlign = [System.Drawing.ContentAlignment]::MiddleLeft
                $lblPin.AutoSize = $false
                $lblPin.SetBounds(12, 66, 304, 78)
                $form.Controls.Add($lblPin)

                $btnCopy = New-Object System.Windows.Forms.Button
                $btnCopy.Text = "Copy PIN"
                $btnCopy.Font = New-Object System.Drawing.Font("Segoe UI", 10, [System.Drawing.FontStyle]::Bold)
                $btnCopy.ForeColor = [System.Drawing.Color]::White
                $btnCopy.BackColor = $colGreenBtn
                $btnCopy.FlatStyle = [System.Windows.Forms.FlatStyle]::Flat
                $btnCopy.FlatAppearance.BorderSize = 0
                $btnCopy.Cursor = [System.Windows.Forms.Cursors]::Hand
                $btnCopy.SetBounds(322, 84, 122, 42)
                $form.Controls.Add($btnCopy)

                $pnlSys = New-Object System.Windows.Forms.Panel
                $pnlSys.BackColor = $bgCard
                $pnlSys.SetBounds(16, 150, 428, 56)
                $form.Controls.Add($pnlSys)

                $lblSysLine1 = New-Object System.Windows.Forms.Label
                $lblSysLine1.Text = "Host: $hName   |   Mode: $tMode"
                $lblSysLine1.Font = New-Object System.Drawing.Font("Segoe UI", 9, [System.Drawing.FontStyle]::Regular)
                $lblSysLine1.ForeColor = [System.Drawing.Color]::White
                $lblSysLine1.AutoSize = $false
                $lblSysLine1.SetBounds(12, 8, 404, 19)
                $pnlSys.Controls.Add($lblSysLine1)

                $lblSysLine2 = New-Object System.Windows.Forms.Label
                $lblSysLine2.Text = "RAM: ${ram} MB  |  CPU: ${cpu}%  |  Idle: 0m/$($State.IdleMaxMin)m  |  HB: --:--:--"
                $lblSysLine2.Font = New-Object System.Drawing.Font("Consolas", 8.25, [System.Drawing.FontStyle]::Regular)
                $lblSysLine2.ForeColor = $colMuted
                $lblSysLine2.AutoSize = $false
                $lblSysLine2.SetBounds(12, 31, 404, 18)
                $pnlSys.Controls.Add($lblSysLine2)

                $lblLogTitle = New-Object System.Windows.Forms.Label
                $lblLogTitle.Text = "LIVE ACTIVITY"
                $lblLogTitle.Font = New-Object System.Drawing.Font("Segoe UI", 8, [System.Drawing.FontStyle]::Bold)
                $lblLogTitle.ForeColor = $colMuted
                $lblLogTitle.AutoSize = $false
                $lblLogTitle.SetBounds(16, 215, 200, 16)
                $form.Controls.Add($lblLogTitle)

                $txtLog = New-Object System.Windows.Forms.TextBox
                $txtLog.Multiline = $true
                $txtLog.ReadOnly = $true
                $txtLog.WordWrap = $false
                $txtLog.ScrollBars = [System.Windows.Forms.ScrollBars]::Vertical
                $txtLog.BackColor = $bgLog
                $txtLog.ForeColor = $colLogText
                $txtLog.BorderStyle = [System.Windows.Forms.BorderStyle]::FixedSingle
                $txtLog.Font = New-Object System.Drawing.Font("Consolas", 8.75, [System.Drawing.FontStyle]::Regular)
                $txtLog.SetBounds(16, 234, 428, 156)
                $form.Controls.Add($txtLog)

                $btnTray = New-Object System.Windows.Forms.Button
                $btnTray.Text = "Minimize to Tray"
                $btnTray.Font = New-Object System.Drawing.Font("Segoe UI", 9.5, [System.Drawing.FontStyle]::Regular)
                $btnTray.ForeColor = [System.Drawing.Color]::White
                $btnTray.BackColor = $colGrayBtn
                $btnTray.FlatStyle = [System.Windows.Forms.FlatStyle]::Flat
                $btnTray.FlatAppearance.BorderColor = $colBorder
                $btnTray.FlatAppearance.BorderSize = 1
                $btnTray.Cursor = [System.Windows.Forms.Cursors]::Hand
                $btnTray.SetBounds(16, 402, 136, 38)
                $form.Controls.Add($btnTray)

                $btnConsole = New-Object System.Windows.Forms.Button
                $btnConsole.Text = "Console"
                $btnConsole.Font = New-Object System.Drawing.Font("Segoe UI", 9.5, [System.Drawing.FontStyle]::Regular)
                $btnConsole.ForeColor = [System.Drawing.Color]::White
                $btnConsole.BackColor = $colGrayBtn
                $btnConsole.FlatStyle = [System.Windows.Forms.FlatStyle]::Flat
                $btnConsole.FlatAppearance.BorderColor = $colBorder
                $btnConsole.FlatAppearance.BorderSize = 1
                $btnConsole.Cursor = [System.Windows.Forms.Cursors]::Hand
                $btnConsole.SetBounds(162, 402, 136, 38)
                $form.Controls.Add($btnConsole)

                $btnExit = New-Object System.Windows.Forms.Button
                $btnExit.Text = "Exit"
                $btnExit.Font = New-Object System.Drawing.Font("Segoe UI", 9.5, [System.Drawing.FontStyle]::Bold)
                $btnExit.ForeColor = [System.Drawing.Color]::White
                $btnExit.BackColor = $colDangerBtn
                $btnExit.FlatStyle = [System.Windows.Forms.FlatStyle]::Flat
                $btnExit.FlatAppearance.BorderSize = 0
                $btnExit.Cursor = [System.Windows.Forms.Cursors]::Hand
                $btnExit.SetBounds(308, 402, 136, 38)
                $form.Controls.Add($btnExit)

                $notifyIcon = New-Object System.Windows.Forms.NotifyIcon
                $notifyIcon.Icon = $appIcon
                $notifyIcon.Text = $initTip
                $notifyIcon.Visible = $true

                $menu = New-Object System.Windows.Forms.ContextMenuStrip
                $miShowCard = $menu.Items.Add("Show Dashboard")
                $miToggleConsole = $menu.Items.Add("Toggle Console")
                $miCopyPin = $menu.Items.Add("Copy PIN ($pin)")
                $null = $menu.Items.Add("-")
                $miExit = $menu.Items.Add("Exit Agent")
                $notifyIcon.ContextMenuStrip = $menu

                $showCardAction = {
                    try {
                        $form.Show()
                        $form.WindowState = [System.Windows.Forms.FormWindowState]::Normal
                        $form.Activate()
                        $form.BringToFront()
                    } catch {}
                }

                $hideConsoleAction = {
                    try {
                        $formHwnd = if ($form -and $form.IsHandleCreated) { $form.Handle } else { [IntPtr]::Zero }
                        if ($Hwnd -ne [IntPtr]::Zero -and $Hwnd -ne $formHwnd) {
                            [void][BBJavisWin32]::ShowWindow($Hwnd, 0)
                        }
                        $script:isConsoleHidden = $true
                        $State.ConsoleHidden = $true
                    } catch {}
                }

                $showConsoleAction = {
                    try {
                        $formHwnd = if ($form -and $form.IsHandleCreated) { $form.Handle } else { [IntPtr]::Zero }
                        if ($Hwnd -ne [IntPtr]::Zero -and $Hwnd -ne $formHwnd) {
                            [void][BBJavisWin32]::ShowWindow($Hwnd, 9)
                            [void][BBJavisWin32]::SetForegroundWindow($Hwnd)
                        }
                        $script:isConsoleHidden = $false
                        $State.ConsoleHidden = $false
                    } catch {}
                }

                $toggleConsoleAction = {
                    if ($script:isConsoleHidden) {
                        & $showConsoleAction
                    } else {
                        & $hideConsoleAction
                    }
                }

                $minimizeToTrayAction = {
                    try { $form.Hide() } catch {}
                    & $hideConsoleAction
                    try { $notifyIcon.Visible = $true } catch {}
                }

                $copyPinAction = {
                    try {
                        $curPin = if ($State.DeviceId) { $State.DeviceId.ToString() } else { "" }
                        if ($curPin) {
                            [System.Windows.Forms.Clipboard]::SetText($curPin)
                            $btnCopy.Text = "Copied!"
                            $script:copyResetUtc = [DateTime]::UtcNow.AddMilliseconds(1500)
                        }
                    } catch {}
                }

                $exitAgentAction = {
                    $State.ExitRequested = $true
                    $State.StopRequested = $true
                    if ($script:isConsoleHidden) { & $showConsoleAction }
                    try { if ($timer) { $timer.Stop() } } catch {}
                    try { $notifyIcon.Visible = $false } catch {}
                    try { if ($form) { $form.Close() } } catch {}
                    try { [System.Windows.Forms.Application]::ExitThread() } catch {}
                }

                $btnCopy.add_Click($copyPinAction)
                $btnTray.add_Click($minimizeToTrayAction)
                $btnConsole.add_Click($toggleConsoleAction)
                $btnExit.add_Click($exitAgentAction)
                $notifyIcon.add_DoubleClick($showCardAction)
                $miShowCard.add_Click($showCardAction)
                $miToggleConsole.add_Click($toggleConsoleAction)
                $miCopyPin.add_Click($copyPinAction)
                $miExit.add_Click($exitAgentAction)

                $form.add_FormClosing({
                    param($s, $e)
                    if (-not $State.StopRequested) {
                        $e.Cancel = $true
                        & $minimizeToTrayAction
                    }
                })
                $form.add_Resize({
                    if ($form.WindowState -eq [System.Windows.Forms.FormWindowState]::Minimized) {
                        $form.WindowState = [System.Windows.Forms.FormWindowState]::Normal
                        & $minimizeToTrayAction
                    }
                })

                $timer = New-Object System.Windows.Forms.Timer
                $timer.Interval = 300
                $timer.add_Tick({
                    if ($State.StopRequested) {
                        try { $timer.Stop() } catch {}
                        try { $notifyIcon.Visible = $false } catch {}
                        try { if ($form) { $form.Close() } } catch {}
                        try { [System.Windows.Forms.Application]::ExitThread() } catch {}
                        return
                    }
                    $script:tickCounter++
                    if (-not $script:cardShownOnce -and $State.ShowCardOnReady) {
                        $script:cardShownOnce = $true
                        & $showCardAction
                        & $hideConsoleAction
                    }
                    if ($script:copyResetUtc -gt [DateTime]::MinValue -and [DateTime]::UtcNow -ge $script:copyResetUtc) {
                        $script:copyResetUtc = [DateTime]::MinValue
                        try { $btnCopy.Text = "Copy PIN" } catch {}
                    }
                    $curPin = if ($State.DeviceId) { $State.DeviceId.ToString() } else { "----" }
                    if ($curPin -ne $script:lastPin) {
                        $script:lastPin = $curPin
                        try { $miCopyPin.Text = "Copy PIN ($curPin)" } catch {}
                        try { $lblPin.Text = ($curPin.ToCharArray() -join "  ") } catch {}
                    }
                    $curLogVer = [int]$State.LogVersion
                    if ($curLogVer -ne $script:lastLogVer) {
                        $script:lastLogVer = $curLogVer
                        try {
                            $snap = @($State.LogLines.ToArray())
                            $txtLog.Text = ($snap -join "`r`n")
                            $txtLog.SelectionStart = $txtLog.Text.Length
                            $txtLog.ScrollToCaret()
                        } catch {}
                    }
                    if (($script:tickCounter % 5) -eq 0 -or $script:tickCounter -eq 1) {
                        $curRam = if ($null -ne $State.RamMb) { $State.RamMb.ToString() } else { "0" }
                        $curCpu = if ($State.CpuPct) { $State.CpuPct.ToString() } else { "0.0" }
                        $curSt = if ($State.Status) { $State.Status.ToString() } else { "WAIT-PAIR" }
                        $curMode = if ($State.TransportMode) { $State.TransportMode.ToString() } else { "WebSocket + R2" }
                        $curHb = if ($State.HbTime) { $State.HbTime.ToString() } else { "--:--:--" }
                        $idleM = if ($null -ne $State.IdleMin) { $State.IdleMin.ToString() } else { "0" }
                        $idleMax = if ($null -ne $State.IdleMaxMin) { [int]$State.IdleMaxMin } else { 0 }
                        $idlePart = if ($idleMax -gt 0) { "${idleM}m/${idleMax}m" } else { "Off" }

                        $tip = "BB_JAVIS [$curPin] RAM:${curRam}MB CPU:${curCpu}%"
                        if ($tip.Length -gt 63) { $tip = $tip.Substring(0, 63) }
                        if ($tip -ne $script:lastTip) {
                            $script:lastTip = $tip
                            try { $notifyIcon.Text = $tip } catch {}
                        }
                        try {
                            $lblStatus.Text = $curSt
                            if ($curSt -like "*ONLINE*") { $lblStatus.ForeColor = $colGreen }
                            elseif ($curSt -like "*RUNNING*") { $lblStatus.ForeColor = $colCyan }
                            elseif ($curSt -like "*RECONNECT*" -or $curSt -like "*RETRY*") { $lblStatus.ForeColor = $colOrange }
                            else { $lblStatus.ForeColor = $colAmber }
                            $lblSysLine1.Text = "Host: $hName   |   Mode: $curMode"
                            $lblSysLine2.Text = "RAM: ${curRam} MB  |  CPU: ${curCpu}%  |  Idle: $idlePart  |  HB: $curHb"
                        } catch {}
                    }
                    if (-not $script:isConsoleHidden) {
                        try {
                            if ([BBJavisWin32]::IsIconic($Hwnd)) {
                                & $hideConsoleAction
                                $notifyIcon.Visible = $true
                            }
                        } catch {}
                    }
                })
                $timer.Start()
                [System.Windows.Forms.Application]::Run()
            } catch {
            } finally {
                if ($script:isConsoleHidden -and $Hwnd -ne [IntPtr]::Zero) {
                    try { [void][BBJavisWin32]::ShowWindow($Hwnd, 9) } catch {}
                    $script:isConsoleHidden = $false
                    $State.ConsoleHidden = $false
                }
                if ($timer) { try { $timer.Stop(); $timer.Dispose() } catch {} }
                if ($form) { try { $form.Close(); $form.Dispose() } catch {} }
                if ($notifyIcon) { try { $notifyIcon.Visible = $false; $notifyIcon.Dispose() } catch {} }
                if ($menu) { try { $menu.Dispose() } catch {} }
                if ($ownsIcon -and $appIcon) { try { $appIcon.Dispose() } catch {} }
            }
        }).AddArgument($script:TrayState).AddArgument($hwnd).AddArgument($PID)

        $script:TrayState.Runspace = $rs
        $script:TrayState.PowerShell = $ps
        $script:TrayState.AsyncResult = $ps.BeginInvoke()
    } catch {}
}

function Stop-JavisTrayController {
    try {
        if (-not $script:TrayState) { return }
        $script:TrayState.StopRequested = $true
        $ar = $script:TrayState.AsyncResult
        $ps = $script:TrayState.PowerShell
        $rs = $script:TrayState.Runspace
        if ($ar) {
            $deadline = [DateTime]::UtcNow.AddMilliseconds(1500)
            while (-not $ar.IsCompleted -and [DateTime]::UtcNow -lt $deadline) {
                Start-Sleep -Milliseconds 50
            }
        }
        if ($ps) {
            try {
                if ($ar -and $ar.IsCompleted) { $null = $ps.EndInvoke($ar) }
                else { $ps.Stop() }
            } catch {}
            try { $ps.Dispose() } catch {}
        }
        if ($rs) {
            try { $rs.Close(); $rs.Dispose() } catch {}
        }
        $script:TrayState.AsyncResult = $null
        $script:TrayState.PowerShell = $null
        $script:TrayState.Runspace = $null
        if ($script:TrayState.ConsoleHidden -and $script:TrayState.HostHwnd -and $script:TrayState.HostHwnd -ne [IntPtr]::Zero) {
            try { [void][BBJavisWin32]::ShowWindow($script:TrayState.HostHwnd, 9) } catch {}
            $script:TrayState.ConsoleHidden = $false
        }
    } catch {}
}

$script:NetMonitorReady = $false
$script:LastNetChangeCount = 0

function Start-JavisNetworkMonitor {
    try {
        if (-not ("BBJavisNetMonitor" -as [type])) {
            Add-Type -TypeDefinition @"
using System;
using System.Threading;
using System.Net.NetworkInformation;
public static class BBJavisNetMonitor {
    public static int ChangeCount = 0;
    public static int IsAvailable = 1;
    private static bool _started = false;
    private static void OnAvail(object s, NetworkAvailabilityEventArgs e) {
        Interlocked.Exchange(ref IsAvailable, e.IsAvailable ? 1 : 0);
        Interlocked.Increment(ref ChangeCount);
    }
    private static void OnAddr(object s, EventArgs e) {
        Interlocked.Increment(ref ChangeCount);
    }
    public static void Start() {
        if (_started) return;
        _started = true;
        NetworkChange.NetworkAvailabilityChanged += OnAvail;
        NetworkChange.NetworkAddressChanged += OnAddr;
    }
    public static void Stop() {
        if (!_started) return;
        _started = false;
        try { NetworkChange.NetworkAvailabilityChanged -= OnAvail; } catch {}
        try { NetworkChange.NetworkAddressChanged -= OnAddr; } catch {}
    }
}
"@ -ErrorAction SilentlyContinue
        }
        if ("BBJavisNetMonitor" -as [type]) {
            [BBJavisNetMonitor]::Start()
            $script:LastNetChangeCount = [BBJavisNetMonitor]::ChangeCount
            $script:NetMonitorReady = $true
        }
    } catch {}
}

function Stop-JavisNetworkMonitor {
    if (-not $script:NetMonitorReady) { return }
    try { [BBJavisNetMonitor]::Stop() } catch {}
    $script:NetMonitorReady = $false
}

function Test-JavisNetworkChanged {
    if (-not $script:NetMonitorReady) { return $false }
    try {
        $cur = [BBJavisNetMonitor]::ChangeCount
        if ($cur -ne $script:LastNetChangeCount) {
            $script:LastNetChangeCount = $cur
            $script:ReconnectAttempt = 0
            $script:WsRetryAfterUtc = [DateTime]::MinValue
            return $true
        }
    } catch {}
    return $false
}

$script:cleanExitDone = $false
$cleanExitAction = {
    $script:isExiting = $true
    Stop-JavisNetworkMonitor
    Stop-JavisTrayController
    if ($script:cleanExitDone) { return }
    $script:cleanExitDone = $true
    foreach ($tid in @($script:ActiveTunnels.Keys)) {
        Close-JavisTunnelById -TunnelId $tid
    }
    if (-not [string]::IsNullOrWhiteSpace($script:DeviceToken)) {
        try { $null = Invoke-GatewayHttp -Uri ($BaseUrl + "jobs/$($script:DeviceId).json") -Method "DELETE" -TimeoutSec 5 } catch {}
        try { $null = Invoke-GatewayHttp -Uri ($BaseUrl + "devices/$($script:DeviceId).json") -Method "DELETE" -TimeoutSec 5 } catch {}
    }
    try {
        if ($script:PidLockFile -and (Test-Path -LiteralPath $script:PidLockFile)) {
            $lockVal = Get-Content -LiteralPath $script:PidLockFile -Raw -ErrorAction SilentlyContinue
            if ($lockVal -and $lockVal.Trim() -eq $PID.ToString()) {
                Remove-Item -LiteralPath $script:PidLockFile -Force -ErrorAction SilentlyContinue
            }
        }
    } catch {}
}

function Invoke-IdleTimeoutShutdownIfExpired {
    if ($script:TrayState -and $script:TrayState.ExitRequested) {
        $script:isExiting = $true
        return
    }
    # Active on-demand tunnels defer the idle timer until they close or expire
    if ($script:ActiveTunnels -and $script:ActiveTunnels.Count -gt 0) {
        $script:LastActivityUtc = [DateTime]::UtcNow
        return
    }
    if (Test-JavisIdleTimeoutExpired -IdleTimeoutMinutes $IdleTimeoutMinutes -LastActivityUtc $script:LastActivityUtc -ActiveTunnelCount 0) {
        Write-Host "[IDLE-EXIT] No command or activity for $IdleTimeoutMinutes min in temp mode. Closing PowerShell..." -ForegroundColor Yellow
        & $cleanExitAction
        [Environment]::Exit(0)
    }
}

try {
    [Console]::TreatControlCAsInput = $false
    [Console]::add_CancelKeyPress([ConsoleCancelEventHandler]{ param($s, $e) & $cleanExitAction })
} catch {}

Show-JavisStartupProgress -Percent 70 -Step "Starting System Tray monitor..."
Start-JavisNetworkMonitor
Start-JavisTrayController
Invoke-JavisTrimWorkingSet

while (-not $script:isExiting -and ([string]::IsNullOrWhiteSpace($script:DeviceToken) -or $script:PairedAdmins.Count -eq 0)) {
    try {
        Invoke-DevicePairing
    } catch {
        Write-Host "[PAIRING] Unexpected error during pairing ($($_.Exception.Message)). Retrying in 5s..." -ForegroundColor Yellow
        Start-Sleep -Seconds 5
    }
}
if ($script:isExiting) {
    & $cleanExitAction
    return
}

function Send-EncryptedJobResult {
    param(
        [string]$JobId,
        [string]$AdminPubXml,
        [string]$Status,
        [int]$ExitCode,
        [hashtable]$PlainResult
    )
    $plainJson = $PlainResult | ConvertTo-Json -Depth 5 -Compress
    $resEnv = (Protect-JavisPayload -PlainJson $plainJson -RecipientPubXml $AdminPubXml -SenderPrivXml $script:DevicePrivXml -JobId $JobId) | ConvertFrom-Json
    $patch = @{
        status          = $Status
        exit_code       = $ExitCode
        completed_at    = [DateTime]::UtcNow.ToString("yyyy-MM-ddTHH:mm:ssZ")
        result_envelope = $resEnv
    } | ConvertTo-Json -Depth 6 -Compress

    $lastErr = $null
    for ($sendTry = 1; $sendTry -le 3; $sendTry++) {
        try {
            $null = Invoke-GatewayHttp -Uri ($BaseUrl + "jobs/$($script:DeviceId)/$JobId.json") -Method "PATCH" -Body $patch -TimeoutSec 15
            return
        } catch {
            $lastErr = $_
            if ($sendTry -lt 3) {
                Write-Host "[WARN] Result upload failed for job $JobId (attempt $sendTry/3). Retrying in 2s..." -ForegroundColor Yellow
                Start-Sleep -Seconds 2
            }
        }
    }
    Write-Host "[WARN] Failed to upload result for job $JobId after 3 attempts: $($lastErr.Exception.Message)" -ForegroundColor Red
}

function Execute-SqlQueryMode {
    param([string]$ConnStr, [string]$Sql, [bool]$RawData, [int]$MaxRows)
    if (-not (Test-JavisReadOnlySql -Sql $Sql)) {
        throw "Blocked: Mode 'Query' only permits Read-Only SELECT/WITH statements. Use Mode 'SqlExec' for writes."
    }
    if ($MaxRows -le 0 -or $MaxRows -gt 5000) { $MaxRows = 500 }

    $conn = New-Object System.Data.SqlClient.SqlConnection($ConnStr)
    try {
        $conn.Open()
        $cmd = $conn.CreateCommand()
        $cmd.CommandTimeout = 30
        $cmd.CommandText = "SET TRANSACTION ISOLATION LEVEL READ UNCOMMITTED; SET LOCK_TIMEOUT 5000; SET ROWCOUNT $MaxRows;`r`n" + $Sql
        $adapter = New-Object System.Data.SqlClient.SqlDataAdapter($cmd)
        $ds = New-Object System.Data.DataSet
        $null = $adapter.Fill($ds)
        $rows = @()
        if ($ds.Tables.Count -gt 0 -and $ds.Tables[0].Rows.Count -gt 0) {
            $cols = @($ds.Tables[0].Columns | ForEach-Object { $_.ColumnName })
            $tmp = [System.Collections.Generic.List[object]]::new()
            foreach ($dr in $ds.Tables[0].Rows) {
                $obj = [ordered]@{}
                foreach ($c in $cols) {
                    $v = $dr[$c]
                    $obj[$c] = if ($v -is [DBNull]) { $null } else { $v }
                }
                $tmp.Add([PSCustomObject]$obj)
            }
            $rows = Protect-JavisPiiTable -Rows ($tmp.ToArray()) -RawData:$RawData
        }
        return @{
            count = $rows.Count
            json  = ($rows | ConvertTo-Json -Depth 4 -Compress)
        }
    } finally {
        if ($conn.State -eq "Open") { $conn.Close() }
        $conn.Dispose()
    }
}

function Execute-SqlWriteMode {
    param([string]$ConnStr, [string]$Sql, [bool]$ConfirmWrite)
    if (-not $ConfirmWrite) {
        throw "Blocked: Mode 'SqlExec' requires explicit confirm_write=true."
    }
    $conn = New-Object System.Data.SqlClient.SqlConnection($ConnStr)
    $tx = $null
    try {
        $conn.Open()
        $tx = $conn.BeginTransaction()
        $cmd = $conn.CreateCommand()
        $cmd.Transaction = $tx
        $cmd.CommandTimeout = 60
        $cmd.CommandText = $Sql
        $affected = $cmd.ExecuteNonQuery()
        $tx.Commit()
        return $affected
    } catch {
        if ($tx) { try { $tx.Rollback() } catch {} }
        throw $_
    } finally {
        if ($conn.State -eq "Open") { $conn.Close() }
        $conn.Dispose()
    }
}

function Start-JavisOnDemandTunnel {
    param($Payload)
    $targetPort = if ($Payload.target_port) { [int]$Payload.target_port } else { 1433 }
    $ttlMin = if ($Payload.ttl_min) { [Math]::Min(120, [Math]::Max(1, [int]$Payload.ttl_min)) } else { 30 }
    $ttlSec = $ttlMin * 60

    $tBinDir = Join-Path $env:TEMP "bb_javis_bin"
    $tunnelExe = Ensure-JavisTunnelExe -BinDir $tBinDir
    $cfExe = Ensure-CloudflaredBinary -BinDir $tBinDir

    $probe = New-Object System.Net.Sockets.TcpListener([System.Net.IPAddress]::Loopback, 0)
    $probe.Start()
    $wsPort = ([System.Net.IPEndPoint]$probe.LocalEndpoint).Port
    $probe.Stop()

    $tokBytes = New-JavisRandomBytes -Length 32
    $tunnelToken = (($tokBytes | ForEach-Object { $_.ToString("x2") }) -join "")
    $tunnelId = "tun-" + [Guid]::NewGuid().ToString("N").Substring(0, 8)

    $wsProc = Start-Process -FilePath $tunnelExe -ArgumentList "server $wsPort 127.0.0.1 $targetPort $tunnelToken $ttlSec" -WindowStyle Hidden -PassThru

    $cfErrLog = Join-Path $tBinDir "$tunnelId.cf.log"
    $cfProc = Start-Process -FilePath $cfExe -ArgumentList "tunnel --no-autoupdate --url http://127.0.0.1:$wsPort" -RedirectStandardError $cfErrLog -WindowStyle Hidden -PassThru

    $tunnelUrl = ""
    $tunnelRegistered = $false
    $urlFoundAt = [DateTime]::MaxValue
    $deadline = [DateTime]::UtcNow.AddSeconds(25)
    while ([DateTime]::UtcNow -lt $deadline) {
        Start-Sleep -Milliseconds 300
        if (Test-Path $cfErrLog) {
            $logTxt = Get-Content $cfErrLog -Raw -ErrorAction SilentlyContinue
            if (-not $tunnelUrl -and $logTxt -match "(https://[a-z0-9-]+\.trycloudflare\.com)") {
                $tunnelUrl = $Matches[1]
                $urlFoundAt = [DateTime]::UtcNow
            }
            if ($tunnelUrl -and $logTxt -match "Registered tunnel connection") {
                $tunnelRegistered = $true
                break
            }
            if ($tunnelUrl -and ([DateTime]::UtcNow - $urlFoundAt).TotalSeconds -ge 4) {
                break
            }
        }
    }
    if ($tunnelRegistered) { Start-Sleep -Milliseconds 800 }
    Remove-Item $cfErrLog -Force -ErrorAction SilentlyContinue

    if ([string]::IsNullOrWhiteSpace($tunnelUrl)) {
        try { Stop-Process -Id $cfProc.Id -Force -ErrorAction SilentlyContinue } catch {}
        try { Stop-Process -Id $wsProc.Id -Force -ErrorAction SilentlyContinue } catch {}
        throw "cloudflared quick tunnel did not emit a trycloudflare.com URL within 25s."
    }

    $tempUser = ""
    $tempPass = ""
    $dbConn = ""
    if ($Payload.ephemeral_ro_sql) {
        try {
            $dbConn = Get-JavisDbConnectionString -ProfileName $Payload.db_profile -OverrideConn $Payload.connection_string
            $tempUser = "javis_ro_" + [Guid]::NewGuid().ToString("N").Substring(0, 8)
            $pBytes = New-JavisRandomBytes -Length 18
            $tempPass = [Convert]::ToBase64String($pBytes) + "!a1"
            $pEsc = $tempPass.Replace("'", "''")
            $uEsc = $tempUser.Replace("]", "]]")
            $sqlConn = New-Object System.Data.SqlClient.SqlConnection($dbConn)
            try {
                $sqlConn.Open()
                $cmd = $sqlConn.CreateCommand()
                $cmd.CommandText = "CREATE LOGIN [$uEsc] WITH PASSWORD = N'$pEsc', CHECK_POLICY = OFF; CREATE USER [$uEsc] FOR LOGIN [$uEsc]; ALTER ROLE [db_datareader] ADD MEMBER [$uEsc];"
                $null = $cmd.ExecuteNonQuery()
            } finally {
                if ($sqlConn.State -eq "Open") { $sqlConn.Close() }
                $sqlConn.Dispose()
            }
        } catch {
            try { Stop-Process -Id $cfProc.Id -Force -ErrorAction SilentlyContinue } catch {}
            try { Stop-Process -Id $wsProc.Id -Force -ErrorAction SilentlyContinue } catch {}
            throw $_
        }
    }

    $expiresUtc = [DateTime]::UtcNow.AddSeconds($ttlSec)
    $script:ActiveTunnels[$tunnelId] = @{
        tunnel_id     = $tunnelId
        ws_proc       = $wsProc
        cf_proc       = $cfProc
        temp_sql_user = $tempUser
        db_conn       = $dbConn
        expires_utc   = $expiresUtc
    }

    return @{
        tunnel_id     = $tunnelId
        tunnel_url    = $tunnelUrl
        tunnel_token  = $tunnelToken
        expires_at    = $expiresUtc.ToString("yyyy-MM-ddTHH:mm:ssZ")
        temp_sql_user = $tempUser
        temp_sql_pass = $tempPass
    }
}

$script:TrustedTenantAdmins = @{}

function Resolve-TrustedAdminPubXml {
    param([string]$AdminId)
    if ([string]::IsNullOrWhiteSpace($AdminId)) { return "" }
    if ($script:PairedAdmins.ContainsKey($AdminId)) {
        return $script:PairedAdmins[$AdminId]
    }
    if ($script:TrustedTenantAdmins.ContainsKey($AdminId)) {
        $entry = $script:TrustedTenantAdmins[$AdminId]
        if (([DateTime]::UtcNow - $entry.fetched_utc).TotalSeconds -lt 60) {
            return $entry.pub_xml
        }
    }
    try {
        $raw = Invoke-GatewayHttp -Uri ($BaseUrl + "admins/$AdminId") -Method "GET" -TimeoutSec 8
        $obj = $raw | ConvertFrom-Json -ErrorAction SilentlyContinue
        if ($obj -and $obj.admin_pub_key -and $obj.admin_pub_key.ToString().Contains("RSAKeyValue")) {
            $pub = $obj.admin_pub_key.ToString()
            $script:TrustedTenantAdmins[$AdminId] = @{ pub_xml = $pub; fetched_utc = [DateTime]::UtcNow }
            return $pub
        }
    } catch {}
    $script:TrustedTenantAdmins.Remove($AdminId) | Out-Null
    return ""
}

function Execute-RemoteJob {
    param([string]$JobId, $JobDetails, [switch]$ReturnResult)

    $adminId = if ($JobDetails.admin_id) { $JobDetails.admin_id.ToString() } else { "" }
    $adminPubXml = Resolve-TrustedAdminPubXml -AdminId $adminId
    if ([string]::IsNullOrWhiteSpace($adminPubXml)) {
        Write-Host "[SECURITY] Rejected job $JobId from unauthorized or revoked admin '$adminId'." -ForegroundColor Red
        return $null
    }

    if (-not $JobDetails.envelope) {
        Write-Host "[SECURITY] Rejected unsigned plaintext job $JobId." -ForegroundColor Red
        return $null
    }

    try {
        $plainJson = Unprotect-JavisPayload -Envelope $JobDetails.envelope -RecipientPrivXml $script:DevicePrivXml -ExpectedSenderPubXml $adminPubXml -ExpectedJobId $JobId -MaxSkewSec 300
        $payload = $plainJson | ConvertFrom-Json
    } catch {
        Write-Host "[SECURITY] Job $JobId signature/decryption failed: $_" -ForegroundColor Red
        return $null
    }

    $script:LastActivityUtc = [DateTime]::UtcNow

    $mode = if ($payload.mode) { $payload.mode.ToString() } else { "PowerShell" }
    $dbProfile = if ($payload.db_profile) { $payload.db_profile.ToString() } else { "" }
    $cmdTextForAudit = if ($payload.sql) { $payload.sql.ToString() } elseif ($payload.command) { $payload.command.ToString() } else { $mode }

    $exitCode = 0
    $rowsAffected = 0
    $resData = @{ stdout = ""; stderr = "" }

    try {
        if ($mode -eq "Query") {
            $connStr = Get-JavisDbConnectionString -ProfileName $dbProfile -OverrideConn $payload.connection_string
            $maxRows = if ($payload.max_rows) { [int]$payload.max_rows } else { 500 }
            $qRes = Execute-SqlQueryMode -ConnStr $connStr -Sql $payload.sql -RawData:([bool]$payload.raw_data) -MaxRows $maxRows
            $rowsAffected = $qRes.count
            $resData.stdout = $qRes.json
        }
        elseif ($mode -eq "SqlExec") {
            $connStr = Get-JavisDbConnectionString -ProfileName $dbProfile -OverrideConn $payload.connection_string
            $rowsAffected = Execute-SqlWriteMode -ConnStr $connStr -Sql $payload.sql -ConfirmWrite:([bool]$payload.confirm_write)
            $resData.stdout = (@{ status = "success"; rows_affected = $rowsAffected } | ConvertTo-Json -Compress)
        }
        elseif ($mode -eq "Tunnel") {
            $tInfo = Start-JavisOnDemandTunnel -Payload $payload
            $resData = $tInfo
            $resData.stdout = "Tunnel $($tInfo.tunnel_id) active until $($tInfo.expires_at)"
            $resData.stderr = ""
        }
        elseif ($mode -eq "CloseTunnel") {
            Close-JavisTunnelById -TunnelId $payload.tunnel_id
            $resData.stdout = "Tunnel $($payload.tunnel_id) closed."
        }
        elseif ($mode -eq "SetAlias") {
            $script:DeviceCustomName = $payload.command.ToString().Trim()
            Update-DeviceHeartbeat -Status "online"
            $resData.stdout = "Alias updated to '$($script:DeviceCustomName)'."
        }
        elseif ($mode -eq "Restart") {
            $script:restartRequested = $true
            $resData.stdout = "Agent restart scheduled."
        }
        elseif ($mode -eq "Download") {
            $rp = $payload.remote_path.ToString()
            if (-not (Test-Path -LiteralPath $rp)) { throw "Remote path not found: $rp" }
            $fi = Get-Item -LiteralPath $rp
            $resData.file_name = $fi.Name
            $r2ThresholdBytes = 409600
            $inlineMaxBytes = 15728640
            $useInline = $true

            if ($fi.Length -gt $r2ThresholdBytes -and $payload.supports_r2) {
                $tmpEnc = Join-Path $env:TEMP ("bbj_ag_dl_" + [Guid]::NewGuid().ToString("N") + ".enc")
                $transferId = "tr-" + [Guid]::NewGuid().ToString("N")
                try {
                    $encMeta = Protect-JavisFileStream -SourcePath $rp -DestPath $tmpEnc
                    $putRes = Send-JavisR2BlobStream -BaseUrl $BaseUrl -ApiKey $script:DeviceToken -TransferId $transferId -FilePath $tmpEnc -TimeoutSec 300
                    if ($putRes.ok) {
                        $resData.transfer_mode = "r2"
                        $resData.transfer_id = $transferId
                        $resData.aes_key_b64 = $encMeta.aes_key_b64
                        $resData.iv_b64 = $encMeta.iv_b64
                        $resData.sha256 = $encMeta.sha256
                        $resData.plain_size = $encMeta.plain_size
                        $resData.stdout = "Prepared $($encMeta.plain_size) bytes via R2 E2E Stream ($transferId)."
                        Add-JavisUiLog "R2 Stream download ready ($($encMeta.plain_size) B)."
                        $useInline = $false
                    } elseif ($fi.Length -gt $inlineMaxBytes) {
                        throw "R2 blob upload failed (HTTP $($putRes.status_code)): $($putRes.error). File exceeds inline fallback limit ($inlineMaxBytes bytes)."
                    }
                } finally {
                    if (Test-Path -LiteralPath $tmpEnc) { Remove-Item -LiteralPath $tmpEnc -Force -ErrorAction SilentlyContinue }
                }
            }

            if ($useInline) {
                $bytes = [System.IO.File]::ReadAllBytes($rp)
                $resData.file_data = [Convert]::ToBase64String($bytes)
                $resData.stdout = "Downloaded $($bytes.Length) bytes."
            }
        }
        elseif ($mode -eq "Upload") {
            $rp = $payload.remote_path.ToString()
            $dir = Split-Path -Parent $rp
            if ($dir -and -not (Test-Path $dir)) { $null = New-Item -ItemType Directory -Path $dir -Force }
            if ($payload.transfer_mode -eq "r2" -and $payload.transfer_id) {
                $transferId = $payload.transfer_id.ToString()
                $tmpEnc = Join-Path $env:TEMP ("bbj_ag_up_" + [Guid]::NewGuid().ToString("N") + ".enc")
                try {
                    $getRes = Receive-JavisR2BlobStream -BaseUrl $BaseUrl -ApiKey $script:DeviceToken -TransferId $transferId -DestPath $tmpEnc -TimeoutSec 300
                    if (-not $getRes.ok) {
                        throw "Failed to download R2 blob '$transferId' (HTTP $($getRes.status_code)): $($getRes.error)"
                    }
                    $decMeta = Unprotect-JavisFileStream -SourcePath $tmpEnc -DestPath $rp -AesKeyBase64 $payload.aes_key_b64.ToString() -IvBase64 $payload.iv_b64.ToString() -ExpectedSha256 $payload.sha256.ToString()
                    $resData.stdout = "Uploaded $($decMeta.plain_size) bytes to $rp via R2 E2E Stream (SHA-256 verified)."
                    Add-JavisUiLog "R2 Stream upload verified ($($decMeta.plain_size) B)."
                } finally {
                    if (Test-Path -LiteralPath $tmpEnc) { Remove-Item -LiteralPath $tmpEnc -Force -ErrorAction SilentlyContinue }
                    $null = Remove-JavisR2Blob -BaseUrl $BaseUrl -ApiKey $script:DeviceToken -TransferId $transferId
                }
            } else {
                $bytes = [Convert]::FromBase64String($payload.file_data.ToString())
                [System.IO.File]::WriteAllBytes($rp, $bytes)
                $resData.stdout = "Uploaded $($bytes.Length) bytes to $rp."
            }
        }
        else {
            # PowerShell Mode (Async Runspace execution with hard timeout + live heartbeat)
            $jobTimeoutSec = 300
            if ($JobDetails.timeout_sec) {
                try { $jobTimeoutSec = [Math]::Max(10, [Math]::Min(1800, [int]$JobDetails.timeout_sec)) } catch {}
            }
            Update-JavisConsoleTitle -State "RUNNING"
            $psRes = Invoke-JavisPowerShellWithTimeout -ScriptText $payload.command.ToString() -TimeoutSec $jobTimeoutSec -OnTick {
                if ($script:isExiting) { return "ABORT" }
                $script:LastActivityUtc = [DateTime]::UtcNow
                if (([DateTime]::UtcNow - $script:LastHeartbeatUtc).TotalSeconds -ge 28) {
                    Update-DeviceHeartbeat -Status "online"
                    Update-JavisConsoleTitle -State "RUNNING"
                }
            }
            $resData.stdout = $psRes.stdout
            $resData.stderr = $psRes.stderr
            $exitCode = [int]$psRes.exit_code
        }
    } catch {
        $exitCode = 1
        $resData.stderr = $_.Exception.Message
    }

    $localAuditRoot = Join-Path $env:TEMP "bb_javis_audit"
    try {
        $null = Add-JavisAuditEntry -AuditDir $localAuditRoot -JobId $JobId -AdminId $adminId -Mode $mode -DbProfile $dbProfile -CommandText $cmdTextForAudit -ExitCode $exitCode -RowsAffected $rowsAffected
    } catch {}

    $metaBody = $null
    try {
        $metaBody = @{
            job_id         = $JobId
            admin_id       = $adminId
            device_id      = $script:DeviceId
            mode           = $mode
            command_sha256 = (Get-JavisSha256Hex -Text $cmdTextForAudit)
            status         = $(if ($exitCode -eq 0) { "completed" } else { "failed" })
        } | ConvertTo-Json -Compress
    } catch {}

    $finalStatus = if ($exitCode -eq 0) { "completed" } else { "failed" }
    Add-JavisUiLog "Job $JobId [$mode] -> $finalStatus (exit=$exitCode)"
    if ($ReturnResult.IsPresent) {
        $plainJsonOut = $resData | ConvertTo-Json -Depth 5 -Compress
        $resEnv = (Protect-JavisPayload -PlainJson $plainJsonOut -RecipientPubXml $adminPubXml -SenderPrivXml $script:DevicePrivXml -JobId $JobId) | ConvertFrom-Json
        $script:LastActivityUtc = [DateTime]::UtcNow
        return @{
            result = @{
                type            = "result"
                job_id          = $JobId
                status          = $finalStatus
                exit_code       = $exitCode
                completed_at    = [DateTime]::UtcNow.ToString("yyyy-MM-ddTHH:mm:ssZ")
                result_envelope = $resEnv
            }
            audit_body = $metaBody
        }
    }

    if ($metaBody) {
        try { $null = Invoke-GatewayHttp -Uri ($BaseUrl + "audit") -Method "POST" -Body $metaBody -TimeoutSec 5 } catch {}
    }
    Send-EncryptedJobResult -JobId $JobId -AdminPubXml $adminPubXml -Status $finalStatus -ExitCode $exitCode -PlainResult $resData
    $script:LastActivityUtc = [DateTime]::UtcNow
}

$script:lastProcessedJob = ""
$script:FastPollUntilUtc = [DateTime]::MinValue
$script:WsRetryAfterUtc = [DateTime]::MinValue
$script:ReconnectAttempt = 0
$script:BackoffStepsSec = @(1, 2, 5, 10, 20, 30)
$script:JitterRng = New-Object System.Random

function Invoke-JavisSmartBackoffSleep {
    $idx = [Math]::Min($script:ReconnectAttempt, $script:BackoffStepsSec.Length - 1)
    $baseSec = $script:BackoffStepsSec[$idx]
    $script:ReconnectAttempt = [Math]::Min($script:ReconnectAttempt + 1, $script:BackoffStepsSec.Length - 1)
    $jitterMs = $script:JitterRng.Next(0, 500)
    $totalMs = ($baseSec * 1000) + $jitterMs
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    while (-not $script:isExiting -and $sw.ElapsedMilliseconds -lt $totalMs) {
        if (Test-JavisNetworkChanged) { break }
        $rem = [int][Math]::Min(250, [Math]::Max(50, $totalMs - $sw.ElapsedMilliseconds))
        Start-Sleep -Milliseconds $rem
    }
}

function Send-JavisWsText {
    param(
        [Parameter(Mandatory = $true)][System.Net.WebSockets.ClientWebSocket]$Ws,
        [Parameter(Mandatory = $true)][string]$Text
    )
    $bytes = $utf8NoBom.GetBytes($Text)
    $seg = New-Object "System.ArraySegment[byte]" (,$bytes)
    $cts = New-Object System.Threading.CancellationTokenSource(10000)
    try {
        $sendTask = $Ws.SendAsync($seg, [System.Net.WebSockets.WebSocketMessageType]::Text, $true, $cts.Token)
        if (-not $sendTask.Wait(10000)) {
            throw "WebSocket send timed out"
        }
    } finally {
        $cts.Dispose()
    }
}

function Connect-JavisWebSocket {
    param([int]$TimeoutMs = 10000)
    $ws = $null
    $connCts = $null
    try {
        $wsUrl = ($BaseUrl -replace "^https://", "wss://" -replace "^http://", "ws://") + "ws/device/$($script:DeviceId)"
        $ws = New-Object System.Net.WebSockets.ClientWebSocket
        $ws.Options.SetRequestHeader("X-Javis-Key", $script:DeviceToken)
        $ws.Options.KeepAliveInterval = [TimeSpan]::FromSeconds(20)
        $connCts = New-Object System.Threading.CancellationTokenSource($TimeoutMs)
        $connTask = $ws.ConnectAsync([Uri]$wsUrl, $connCts.Token)
        if ($connTask.Wait($TimeoutMs) -and $ws.State -eq [System.Net.WebSockets.WebSocketState]::Open) {
            return $ws
        }
    } catch {}
    finally {
        if ($connCts) { try { $connCts.Dispose() } catch {} }
    }
    if ($ws) { try { $ws.Dispose() } catch {} }
    return $null
}

function Invoke-JavisWebSocketLoop {
    param([System.Net.WebSockets.ClientWebSocket]$ExistingWs = $null)
    $ws = $ExistingWs
    $ms = $null
    $connected = $false
    try {
        if (-not $ws -or $ws.State -ne [System.Net.WebSockets.WebSocketState]::Open) {
            $ws = Connect-JavisWebSocket -TimeoutMs 10000
            if (-not $ws) { return $false }
        }

        $connected = $true
        $script:ReconnectAttempt = 0
        if ($script:TrayState) { $script:TrayState.TransportMode = "WebSocket + R2" }
        Add-JavisUiLog "WebSocket Fast Lane connected."
        Update-JavisConsoleTitle -State "WS-ONLINE"

        $buf = New-Object byte[] 65536
        $ms = New-Object System.IO.MemoryStream
        $lastPingUtc = [DateTime]::UtcNow
        $lastLegacyPollUtc = [DateTime]::UtcNow

        while (-not $script:isExiting -and $ws.State -eq [System.Net.WebSockets.WebSocketState]::Open) {
            Close-ExpiredTunnels
            Invoke-IdleTimeoutShutdownIfExpired
            if ($script:isExiting -or (Test-JavisNetworkChanged)) { break }
            if ($script:restartRequested) {
                $script:restartRequested = $false
                [GC]::Collect()
            }
            if (([DateTime]::UtcNow - $script:LastHeartbeatUtc).TotalSeconds -ge 28) {
                Update-DeviceHeartbeat -Status "online"
            }
            Update-JavisConsoleTitle -State "WS-ONLINE"

            $seg = New-Object "System.ArraySegment[byte]" (,$buf)
            $recvTask = $ws.ReceiveAsync($seg, [System.Threading.CancellationToken]::None)
            $gotFrame = $false
            while (-not $script:isExiting) {
                if ($recvTask.Wait(1500)) {
                    $gotFrame = $true
                    break
                }
                Close-ExpiredTunnels
                Invoke-IdleTimeoutShutdownIfExpired
                if ($script:isExiting -or (Test-JavisNetworkChanged)) { break }
                if (([DateTime]::UtcNow - $script:LastHeartbeatUtc).TotalSeconds -ge 28) {
                    Update-DeviceHeartbeat -Status "online"
                }
                Update-JavisConsoleTitle -State "WS-ONLINE"
                if (([DateTime]::UtcNow - $lastPingUtc).TotalSeconds -ge 20) {
                    $lastPingUtc = [DateTime]::UtcNow
                    try { Send-JavisWsText -Ws $ws -Text "ping" } catch { break }
                }
                if (([DateTime]::UtcNow - $lastLegacyPollUtc).TotalSeconds -ge 15) {
                    $lastLegacyPollUtc = [DateTime]::UtcNow
                    $null = Invoke-PollPendingJobsOnce
                }
            }
            if (-not $gotFrame -or $script:isExiting) { break }

            $res = $recvTask.Result
            if ($res.MessageType -eq [System.Net.WebSockets.WebSocketMessageType]::Close) {
                break
            }
            if ($res.Count -gt 0) {
                $ms.Write($buf, 0, $res.Count)
            }
            if ($res.EndOfMessage) {
                $msgText = $utf8NoBom.GetString($ms.ToArray())
                $ms.SetLength(0)
                if ($res.MessageType -eq [System.Net.WebSockets.WebSocketMessageType]::Text -and -not [string]::IsNullOrWhiteSpace($msgText)) {
                    if ($msgText -eq "pong") {
                        continue
                    }
                    $msgObj = $msgText | ConvertFrom-Json -ErrorAction SilentlyContinue
                    if ($msgObj -and $msgObj.type -eq "job" -and $msgObj.job_id -and $msgObj.job) {
                        $jId = $msgObj.job_id.ToString()
                        if ($jId -ne $script:lastProcessedJob) {
                            $wsOut = $null
                            try {
                                $wsOut = Execute-RemoteJob -JobId $jId -JobDetails $msgObj.job -ReturnResult
                                $script:lastProcessedJob = $jId
                            } catch {
                                Write-Host "[WARN] WS job $jId error: $($_.Exception.Message)" -ForegroundColor Yellow
                            }
                            if ($wsOut -and $wsOut.result) {
                                $resJson = $wsOut.result | ConvertTo-Json -Depth 7 -Compress
                                Send-JavisWsText -Ws $ws -Text $resJson
                                if ($wsOut.audit_body) {
                                    try { $null = Invoke-GatewayHttp -Uri ($BaseUrl + "audit") -Method "POST" -Body $wsOut.audit_body -TimeoutSec 5 } catch {}
                                }
                            }
                            Update-DeviceHeartbeat -Status "online"
                            Update-JavisConsoleTitle -State "WS-ONLINE"
                        }
                    }
                }
            }
        }
    } catch {
        # Return $connected so caller knows whether to reconnect WS or fall back to SSE
    } finally {
        if ($ms) { try { $ms.Dispose() } catch {} }
        if ($ws) {
            try {
                if ($ws.State -eq [System.Net.WebSockets.WebSocketState]::Open) {
                    $closeCts = New-Object System.Threading.CancellationTokenSource(1500)
                    try { $null = $ws.CloseAsync([System.Net.WebSockets.WebSocketCloseStatus]::NormalClosure, "bye", $closeCts.Token).Wait(1500) } catch {}
                    finally { $closeCts.Dispose() }
                }
            } catch {}
            try { $ws.Dispose() } catch {}
        }
    }
    return $connected
}

Invoke-JavisTrimWorkingSet
# Cold-start optimization: establish WebSocket Fast Lane before announcing ONLINE (3s cap, safe fallback)
Show-JavisStartupProgress -Percent 90 -Step "Connecting WebSocket Fast Lane..."
$script:InitialWs = Connect-JavisWebSocket -TimeoutMs 3000
Update-DeviceHeartbeat -Status "online"
if ($script:InitialWs) {
    Update-JavisConsoleTitle -State "WS-ONLINE"
}
Show-JavisStartupProgress -Percent 100 -Step "Ready!"
Show-JavisStartupProgress -Clear

Write-Host "======================================================================" -ForegroundColor DarkCyan
Write-Host "         BB_JAVIS ZERO-TRUST REMOTE AGENT (E2E + TUNNEL READY)        " -ForegroundColor Yellow
Write-Host "======================================================================" -ForegroundColor DarkCyan
Write-Host "  -> Remote PIN : [ $($script:DeviceId) ]" -ForegroundColor Green
Write-Host "  -> Version    : v$($script:AgentVersion)" -ForegroundColor Gray
Write-Host "  -> Privilege  : $($script:PrivilegeLabel)" -ForegroundColor $(if ($script:IsAdmin) { "Cyan" } else { "Yellow" })
Write-Host "  -> Host Alias : $($script:DeviceCustomName) ($env:COMPUTERNAME)" -ForegroundColor Cyan
Write-Host "  -> Tenant     : $($script:TenantId)" -ForegroundColor White
Write-Host "  -> Gateway    : $BaseUrl" -ForegroundColor Gray
Write-Host "  -> Transport  : $(if ($script:InitialWs) { 'WebSocket Fast Lane (Ready)' } else { 'SSE / Adaptive Fallback' })" -ForegroundColor Gray
$resNow = Get-JavisAgentResourceUsage
Write-Host "  -> Agent Used : RAM ~$($resNow.RamMb) MB | CPU ~$($resNow.CpuPct)%" -ForegroundColor Gray
if ($IdleTimeoutMinutes -gt 0) {
    Write-Host "  -> Auto-Close : Idle timeout $IdleTimeoutMinutes min (temp mode)" -ForegroundColor Gray
}
Write-Host "======================================================================" -ForegroundColor DarkCyan

function Invoke-PollPendingJobsOnce {
    try {
        $jsonRaw = Invoke-GatewayHttp -Uri ($BaseUrl + "jobs/$($script:DeviceId).json") -Method "GET" -TimeoutSec 5
        if ($jsonRaw -and $jsonRaw.Trim() -ne "null" -and $jsonRaw.Trim().StartsWith("{")) {
            $jobs = ConvertFrom-Json -InputObject $jsonRaw.Trim() -ErrorAction SilentlyContinue
            if ($jobs -is [System.Management.Automation.PSCustomObject]) {
                foreach ($prop in $jobs.PSObject.Properties) {
                    if ($prop.Value -and $prop.Value.status -eq "pending" -and $prop.Value.envelope -and $prop.Name -ne $script:lastProcessedJob) {
                        try {
                            Execute-RemoteJob -JobId $prop.Name -JobDetails $prop.Value
                            $script:lastProcessedJob = $prop.Name
                        } catch {
                            Write-Host "[WARN] Job $($prop.Name) error: $($_.Exception.Message)" -ForegroundColor Yellow
                        }
                        $script:FastPollUntilUtc = [DateTime]::UtcNow.AddSeconds(30)
                        Update-DeviceHeartbeat -Status "online"
                        Update-JavisConsoleTitle -State "ONLINE"
                        return $true
                    }
                }
            }
        }
    } catch {}
    return $false
}

try {
    while (-not $script:isExiting) {
        Close-ExpiredTunnels
        Invoke-IdleTimeoutShutdownIfExpired
        Update-JavisConsoleTitle -State "ONLINE"
        if ($script:restartRequested) {
            $script:restartRequested = $false
            [GC]::Collect()
        }

        # Fast Lane: Real-time WebSocket via Durable Objects (auto-fallback to SSE/Poll if unavailable)
        $null = Test-JavisNetworkChanged
        if ($script:InitialWs -or [DateTime]::UtcNow -ge $script:WsRetryAfterUtc) {
            $preWs = $script:InitialWs
            $script:InitialWs = $null
            $wsRan = Invoke-JavisWebSocketLoop -ExistingWs $preWs
            if ($script:isExiting) { break }
            if ($wsRan) {
                $script:WsRetryAfterUtc = [DateTime]::MinValue
                Add-JavisUiLog "WebSocket disconnected. Reconnecting..."
                Update-JavisConsoleTitle -State "RECONNECT"
                $null = Invoke-PollPendingJobsOnce
                Invoke-JavisSmartBackoffSleep
                continue
            } else {
                if ($script:TrayState) { $script:TrayState.TransportMode = "SSE Fallback" }
                $script:WsRetryAfterUtc = [DateTime]::UtcNow.AddSeconds(45)
            }
        }

        # Adaptive Fast-Poll window (30s after any completed job) for low-latency consecutive commands
        while (-not $script:isExiting -and [DateTime]::UtcNow -lt $script:FastPollUntilUtc) {
            Close-ExpiredTunnels
            Invoke-IdleTimeoutShutdownIfExpired
            if (([DateTime]::UtcNow - $script:LastHeartbeatUtc).TotalSeconds -ge 28) {
                Update-DeviceHeartbeat -Status "online"
            }
            Update-JavisConsoleTitle -State "ONLINE"
            if (Invoke-PollPendingJobsOnce) {
                $script:FastPollUntilUtc = [DateTime]::UtcNow.AddSeconds(30)
                Start-Sleep -Milliseconds 300
                continue
            }
            Start-Sleep -Milliseconds 1000
        }
        if ($script:isExiting) { break }

        $sseWasStale = $false
        $request = $null
        $response = $null
        $stream = $null
        $reader = $null
        try {
            $sseTimeoutMs = 65000
            if ($IdleTimeoutMinutes -gt 0 -and $script:ActiveTunnels.Count -eq 0) {
                $remMs = [int][Math]::Ceiling((($script:LastActivityUtc.AddMinutes($IdleTimeoutMinutes)) - [DateTime]::UtcNow).TotalMilliseconds)
                if ($remMs -lt 65000) {
                    $sseTimeoutMs = [Math]::Max(1000, $remMs)
                }
            }
            $streamUrl = $BaseUrl + "jobs/$($script:DeviceId).json"
            $request = [System.Net.HttpWebRequest]::Create($streamUrl)
            $request.Accept = "text/event-stream"
            $request.Headers["X-Javis-Key"] = $script:DeviceToken
            $request.Timeout = $sseTimeoutMs
            $request.ReadWriteTimeout = $sseTimeoutMs

            $response = $request.GetResponse()
            $stream = $response.GetResponseStream()
            try { $stream.ReadTimeout = $sseTimeoutMs } catch {}
            $reader = New-Object System.IO.StreamReader($stream, $utf8NoBom)
            $dataBuffer = [System.Text.StringBuilder]::new()
            $lastSseRxUtc = [DateTime]::UtcNow
            $lastSafetyPollUtc = [DateTime]::UtcNow
            $sseStaleSec = 45
            $safetyPollSec = 12

            while (-not $script:isExiting) {
                Close-ExpiredTunnels
                Invoke-IdleTimeoutShutdownIfExpired
                if (([DateTime]::UtcNow - $script:LastHeartbeatUtc).TotalSeconds -ge 28) {
                    Update-DeviceHeartbeat -Status "online"
                }
                Update-JavisConsoleTitle -State "ONLINE"

                $readTask = $reader.ReadLineAsync()
                $lineReady = $false
                while (-not $script:isExiting) {
                    if ($readTask.Wait(1500)) {
                        $lineReady = $true
                        break
                    }
                    Close-ExpiredTunnels
                    Invoke-IdleTimeoutShutdownIfExpired
                    if ($script:isExiting -or (Test-JavisNetworkChanged)) {
                        try { $request.Abort() } catch {}
                        break
                    }
                    if (([DateTime]::UtcNow - $script:LastHeartbeatUtc).TotalSeconds -ge 28) {
                        Update-DeviceHeartbeat -Status "online"
                    }
                    Update-JavisConsoleTitle -State "ONLINE"
                    if (([DateTime]::UtcNow - $lastSafetyPollUtc).TotalSeconds -ge $safetyPollSec) {
                        $lastSafetyPollUtc = [DateTime]::UtcNow
                        if (Invoke-PollPendingJobsOnce) {
                            try { $request.Abort() } catch {}
                            break
                        }
                    }
                    if (([DateTime]::UtcNow - $lastSseRxUtc).TotalSeconds -ge $sseStaleSec) {
                        $sseWasStale = $true
                        try { $request.Abort() } catch {}
                        break
                    }
                }
                if (-not $lineReady) { break }
                $line = $readTask.Result
                if ($null -eq $line) { break }
                $lastSseRxUtc = [DateTime]::UtcNow
                Invoke-IdleTimeoutShutdownIfExpired

                if ($line.StartsWith("data: ")) {
                    $null = $dataBuffer.AppendLine($line.Substring(6))
                } elseif ($line -eq "" -and $dataBuffer.Length -gt 0) {
                    $rawJson = $dataBuffer.ToString().Trim()
                    [void]$dataBuffer.Clear()
                    if ($rawJson -and $rawJson -ne "null") {
                        $eventObj = ConvertFrom-Json -InputObject $rawJson -ErrorAction SilentlyContinue
                        if ($eventObj) {
                            $payload = if ($eventObj.data) { $eventObj.data } else { $eventObj }
                            $targetJobId = $null
                            $targetJobDetails = $null
                            if ($payload -is [System.Management.Automation.PSCustomObject]) {
                                if ($payload.status -eq "pending" -and $payload.envelope) {
                                    $path = if ($eventObj.path) { $eventObj.path.TrimStart('/') } else { "" }
                                    $targetJobId = if ($path) { $path } else { "job-" + [Guid]::NewGuid().ToString("N").Substring(0, 8) }
                                    $targetJobDetails = $payload
                                } else {
                                    foreach ($prop in $payload.PSObject.Properties) {
                                        if ($prop.Value -and $prop.Value.status -eq "pending" -and $prop.Value.envelope) {
                                            $targetJobId = $prop.Name
                                            $targetJobDetails = $prop.Value
                                            break
                                        }
                                    }
                                }
                            }
                            if ($targetJobId -and $targetJobId -ne $script:lastProcessedJob) {
                                if ($reader) { try { $reader.Dispose() } catch {}; $reader = $null }
                                if ($stream) { try { $stream.Dispose() } catch {}; $stream = $null }
                                if ($response) { try { $response.Close(); $response.Dispose() } catch {}; $response = $null }
                                if ($request) { try { $request.Abort() } catch {}; $request = $null }
                                try {
                                    Execute-RemoteJob -JobId $targetJobId -JobDetails $targetJobDetails
                                    $script:lastProcessedJob = $targetJobId
                                } catch {
                                    Write-Host "[WARN] Job $targetJobId error: $($_.Exception.Message)" -ForegroundColor Yellow
                                }
                                $script:FastPollUntilUtc = [DateTime]::UtcNow.AddSeconds(30)
                                Update-DeviceHeartbeat -Status "online"
                                Update-JavisConsoleTitle -State "ONLINE"
                                break
                            }
                        }
                    }
                }
            }
            if ($sseWasStale -and -not $script:isExiting) {
                $null = Invoke-PollPendingJobsOnce
            }
        } catch {
            Close-ExpiredTunnels
            Invoke-IdleTimeoutShutdownIfExpired
            if (([DateTime]::UtcNow - $script:LastHeartbeatUtc).TotalSeconds -ge 28) {
                Update-DeviceHeartbeat -Status "online"
            }
            Update-JavisConsoleTitle -State "RECONNECT"
            if (-not (Invoke-PollPendingJobsOnce)) {
                Invoke-JavisSmartBackoffSleep
            }
        } finally {
            if ($reader) { try { $reader.Dispose() } catch {} }
            if ($stream) { try { $stream.Dispose() } catch {} }
            if ($response) { try { $response.Close(); $response.Dispose() } catch {} }
            if ($request) { try { $request.Abort() } catch {} }
        }
    }
} finally {
    & $cleanExitAction
}
