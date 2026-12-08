param (
    [string]$ApiKey = "",
    [string]$LicenseKey = "",
    [string]$GatewayUrl = "",
    [Alias("Pin","SecretKey")][string]$DeviceId = "",
    [string]$Pair = "",
    [string]$Mode = "",
    [string]$DbProfile = "Default",
    [string]$ConnectionString = "",
    [Alias("Command", "Script")][string]$SqlQuery = "",
    [string]$SqlFile = "",
    [string]$OutputDir = "",
    [string]$LocalPath = "",
    [string]$RemotePath = "",
    [string]$TargetHost = "",
    [int]$TimeoutSec = 300,
    [int]$MaxRows = 500,
    [switch]$RawData,
    [switch]$ConfirmWrite,
    [int]$LocalPort = 11433,
    [int]$TargetPort = 1433,
    [int]$DurationMin = 30,
    [switch]$EphemeralReadOnlySql,
    [string]$RevokeRole = "",
    [string]$RevokeId = "",
    [switch]$List,
    [switch]$PurgeOffline
)

$ErrorActionPreference = "Stop"
$script:ControllerVersion = "2.6.0"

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

try {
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
$configDir = Join-Path $env:LOCALAPPDATA "BB_Javis"
$configFile = Join-Path $configDir "config.json"
$adminPrivFile = Join-Path $configDir "admin_key.dpapi"
$adminPubFile = Join-Path $configDir "admin_pub.xml"
$pairedStoreFile = Join-Path $configDir "paired_devices.dpapi"
$binDir = Join-Path $configDir "bin"

$localCfg = $null
if (Test-Path $configFile) {
    try { $localCfg = Get-Content $configFile -Raw -Encoding UTF8 | ConvertFrom-Json } catch {}
}

$script:JavisApiKey = if (-not [string]::IsNullOrWhiteSpace($ApiKey)) { $ApiKey.Trim() }
    elseif (-not [string]::IsNullOrWhiteSpace($env:BB_JAVIS_API_KEY)) { $env:BB_JAVIS_API_KEY.Trim() }
    elseif ($localCfg -and $localCfg.apiKey) { $localCfg.apiKey.ToString().Trim() }
    else { "" }

$BaseUrl = if (-not [string]::IsNullOrWhiteSpace($GatewayUrl)) { $GatewayUrl.Trim().TrimEnd('/') + "/" }
    elseif (-not [string]::IsNullOrWhiteSpace($env:BB_JAVIS_GATEWAY_URL)) { $env:BB_JAVIS_GATEWAY_URL.Trim().TrimEnd('/') + "/" }
    elseif ($localCfg -and $localCfg.gatewayUrl) { $localCfg.gatewayUrl.ToString().Trim().TrimEnd('/') + "/" }
    else { "https://bb-javis-gateway.apisit-yimboa.workers.dev/" }

function Register-JavisClientKey {
    param([string]$InputKey)
    $clean = $InputKey.Trim()
    if ($clean -match "^bbj_(adm|own)_") {
        $saved = Save-JavisAdminProfile -ApiKey $clean -GatewayUrl $BaseUrl
        $script:JavisApiKey = $clean
        $script:AdminId = $saved.AdminId
        Write-Host "[ACTIVATED] Profile saved for '$($saved.AdminId)' (Tenant: $($saved.TenantId)). Next runs will NOT ask again." -ForegroundColor Green
        return
    }
    $act = Invoke-JavisLicenseActivation -LicenseKey $clean -GatewayUrl $BaseUrl
    $script:JavisApiKey = $act.ApiKey
    $script:AdminId = $act.AdminId
    Write-Host "[ACTIVATED] License $($act.LicenseKey) registered for '$($act.AdminId)' (Tenant: $($act.TenantId)). Next runs will NOT ask again." -ForegroundColor Green
}

$licenseOnlyInvocation = $false
if (-not [string]::IsNullOrWhiteSpace($LicenseKey)) {
    Register-JavisClientKey -InputKey $LicenseKey
    if ([string]::IsNullOrWhiteSpace($DeviceId) -and [string]::IsNullOrWhiteSpace($Pair) -and [string]::IsNullOrWhiteSpace($TargetHost) -and [string]::IsNullOrWhiteSpace($Mode) -and -not $List.IsPresent -and -not $PurgeOffline.IsPresent) {
        $licenseOnlyInvocation = $true
    }
} elseif ([string]::IsNullOrWhiteSpace($script:JavisApiKey)) {
    if ([Environment]::UserInteractive) {
        Write-Host "======================================================================" -ForegroundColor DarkCyan
        Write-Host "        BB_JAVIS TEAM DEV - FIRST-TIME LICENSE REGISTRATION           " -ForegroundColor Yellow
        Write-Host "======================================================================" -ForegroundColor DarkCyan
        Write-Host "  No license registered on this Dev machine yet (one-time setup)." -ForegroundColor Gray
        $entered = Read-Host "Enter License Key (e.g. JAVIS-XXXX-XXXX-XXXX)"
        if ([string]::IsNullOrWhiteSpace($entered)) {
            throw "License Key is required on first launch."
        }
        Register-JavisClientKey -InputKey $entered
    } else {
        throw "Missing License Key or Admin API Key. Run with -LicenseKey JAVIS-XXXX-XXXX-XXXX first."
    }
}
if ($licenseOnlyInvocation) { return }

if ([string]::IsNullOrWhiteSpace($script:JavisApiKey) -or [string]::IsNullOrWhiteSpace($BaseUrl)) {
    throw "Missing Admin API Key or GatewayUrl. Run with -LicenseKey or gen_key.bat -SaveToThisMachine first."
}

$script:AdminId = if (-not [string]::IsNullOrWhiteSpace($script:AdminId)) { $script:AdminId } elseif ($localCfg -and $localCfg.adminId) { $localCfg.adminId.ToString() } else { "" }
if ([string]::IsNullOrWhiteSpace($script:AdminId)) {
    $parts = $script:JavisApiKey.Split('_')
    if ($parts.Length -ge 4 -and $parts[0] -eq "bbj") { $script:AdminId = $parts[3] }
}

if (-not (Test-Path $adminPrivFile) -or -not (Test-Path $adminPubFile)) {
    $null = Save-JavisAdminProfile -ApiKey $script:JavisApiKey -GatewayUrl $BaseUrl -PreserveExistingConfig
}
$script:AdminPrivXml = Unprotect-JavisLocalSecret -ProtectedBase64 ([System.IO.File]::ReadAllText($adminPrivFile, $utf8NoBom)) -Scope "CurrentUser"
$script:AdminPubXml = [System.IO.File]::ReadAllText($adminPubFile, $utf8NoBom)

function Invoke-GatewayHttp {
    param(
        [Parameter(Mandatory = $true)][string]$Uri,
        [string]$Method = "GET",
        [string]$Body = $null,
        [int]$TimeoutSec = 15
    )
    $request = [System.Net.HttpWebRequest]::Create($Uri)
    $request.Method = $Method
    $request.Timeout = $TimeoutSec * 1000
    $request.ReadWriteTimeout = $TimeoutSec * 1000
    $request.KeepAlive = $false
    $request.Headers["X-Javis-Key"] = $script:JavisApiKey

    if (-not [string]::IsNullOrEmpty($Body)) {
        $request.ContentType = "application/json; charset=utf-8"
        $bytes = $utf8NoBom.GetBytes($Body)
        $request.ContentLength = $bytes.Length
        $reqStream = $request.GetRequestStream()
        try { $reqStream.Write($bytes, 0, $bytes.Length) }
        finally { $reqStream.Close() }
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
            $statusCode = 0
            try { $statusCode = [int]$webResp.StatusCode } catch {}
            $errResult = ""
            try {
                $respStream = $webResp.GetResponseStream()
                $reader = New-Object System.IO.StreamReader($respStream, $utf8NoBom)
                $errResult = $reader.ReadToEnd()
                $reader.Close()
                $respStream.Close()
                $webResp.Close()
            } catch {}
            if ($statusCode -eq 401) {
                $errObj = $errResult | ConvertFrom-Json -ErrorAction SilentlyContinue
                $msg = if ($errObj -and $errObj.message) { $errObj.message } else { "Unauthorized" }
                throw "Access Denied (401): $msg. Run send_remote_command.bat -LicenseKey JAVIS-XXXX-XXXX-XXXX to activate a valid license."
            }
            if ($errResult) { return $errResult }
        }
        throw $_
    } finally {
        try { $request.Abort() } catch {}
    }
}

function Load-PairedDevicesMap {
    $map = @{}
    if (Test-Path $pairedStoreFile) {
        try {
            $raw = Unprotect-JavisLocalSecret -ProtectedBase64 ([System.IO.File]::ReadAllText($pairedStoreFile, $utf8NoBom)) -Scope "CurrentUser"
            $obj = $raw | ConvertFrom-Json
            foreach ($p in $obj.PSObject.Properties) { $map[$p.Name] = $p.Value }
        } catch {}
    }
    return $map
}

function Save-PairedDevicesMap {
    param([hashtable]$Map)
    if (-not (Test-Path $configDir)) { $null = New-Item -ItemType Directory -Path $configDir -Force }
    $enc = Protect-JavisLocalSecret -PlainText ($Map | ConvertTo-Json -Depth 6 -Compress) -Scope "CurrentUser"
    [System.IO.File]::WriteAllText($pairedStoreFile, $enc, $utf8NoBom)
}

if (-not [string]::IsNullOrWhiteSpace($Pair)) {
    $claimBody = @{
        pairing_code  = $Pair.Trim().ToUpper()
        admin_pub_key = $script:AdminPubXml
    } | ConvertTo-Json -Compress
    $raw = Invoke-GatewayHttp -Uri ($BaseUrl + "pairing/claim") -Method "POST" -Body $claimBody -TimeoutSec 15
    $res = $raw | ConvertFrom-Json
    if (-not $res -or -not $res.device_id -or -not $res.device_pub_key) {
        throw "Pairing claim failed: $raw"
    }
    $map = Load-PairedDevicesMap
    $map[$res.device_id] = @{
        device_id      = $res.device_id
        hostname       = $res.hostname
        custom_name    = $res.custom_name
        device_pub_key = $res.device_pub_key
        paired_at      = [DateTime]::UtcNow.ToString("yyyy-MM-ddTHH:mm:ssZ")
    }
    Save-PairedDevicesMap -Map $map
    Write-Host "[PAIRED] Claimed device '$($res.custom_name)' -> Remote PIN: [ $($res.device_id) ] successfully." -ForegroundColor Green
    return
}

if ($Mode -eq "Revoke") {
    if ([string]::IsNullOrWhiteSpace($RevokeRole) -or [string]::IsNullOrWhiteSpace($RevokeId)) {
        throw "Specify -RevokeRole <adm|dev> and -RevokeId <id>."
    }
    $revBody = @{ role = $RevokeRole; subject_id = $RevokeId } | ConvertTo-Json -Compress
    $raw = Invoke-GatewayHttp -Uri ($BaseUrl + "admin/revoke") -Method "POST" -Body $revBody -TimeoutSec 10
    Write-Host $raw -ForegroundColor Yellow
    return
}

function Get-RegisteredDevices {
    $devList = [System.Collections.Generic.List[PSCustomObject]]::new()
    $raw = Invoke-GatewayHttp -Uri ($BaseUrl + "devices.json") -Method "GET" -TimeoutSec 12
    if ([string]::IsNullOrWhiteSpace($raw) -or $raw.Trim() -eq "null") { return $devList }
    $data = $raw | ConvertFrom-Json -ErrorAction SilentlyContinue
    if (-not $data) { return $devList }
    $nowUtc = [DateTime]::UtcNow
    foreach ($prop in $data.PSObject.Properties) {
        $d = $prop.Value
        if (-not $d) { continue }
        $id = if ($d.device_id) { $d.device_id.ToString() } else { $prop.Name }
        $hostName = if ($d.hostname) { $d.hostname.ToString() } else { "Unknown" }
        $custom = if ($d.custom_name) { $d.custom_name.ToString() } else { $hostName }
        $ageSec = 999999
        if ($d.last_heartbeat) {
            try { $ageSec = [int]($nowUtc - [DateTime]::Parse($d.last_heartbeat).ToUniversalTime()).TotalSeconds } catch {}
        }
        $isOnline = ($d.status -eq "online" -and $ageSec -le 180)
        $devList.Add([PSCustomObject]@{
            DeviceId     = $id
            Status       = $(if ($isOnline) { "ONLINE" } else { "OFFLINE" })
            Version      = $(if ($d.agent_version) { "v" + $d.agent_version.ToString().TrimStart('v') } else { "-" })
            IsOnline     = $isOnline
            Hostname     = $hostName
            CustomName   = $custom
            DisplayName  = $(if ($custom -ne $hostName) { "$custom ($hostName)" } else { $hostName })
            LocalIP      = $(if ($d.local_ip) { $d.local_ip.ToString() } else { "-" })
            DevicePubKey = $(if ($d.device_pub_key) { $d.device_pub_key.ToString() } else { "" })
            AgeSec       = $ageSec
        })
    }
    return $devList
}

if ($PurgeOffline.IsPresent) {
    $devs = Get-RegisteredDevices
    $cnt = 0
    foreach ($d in $devs) {
        if (-not $d.IsOnline) {
            $null = Invoke-GatewayHttp -Uri ($BaseUrl + "devices/$($d.DeviceId).json") -Method "DELETE" -TimeoutSec 5
            $cnt++
        }
    }
    Write-Host "[PURGED] Removed $cnt offline device(s)." -ForegroundColor Green
    return
}

if ($List.IsPresent -or $Mode -eq "List") {
    $devs = Get-RegisteredDevices
    $devs | Format-Table @{Label="PIN";Expression={$_.DeviceId}}, Status, Version, DisplayName, LocalIP, AgeSec -AutoSize
    return
}

$pairedMap = Load-PairedDevicesMap
if ([string]::IsNullOrWhiteSpace($DeviceId) -and -not [string]::IsNullOrWhiteSpace($TargetHost)) {
    $devs = Get-RegisteredDevices
    $t = $TargetHost.Trim().ToLower()
    $m = $devs | Where-Object { ($_.Hostname.ToLower() -eq $t -or $_.CustomName.ToLower() -eq $t) -and $_.IsOnline } | Select-Object -First 1
    if (-not $m) {
        $m = $devs | Where-Object { ($_.Hostname.ToLower() -like "*$t*" -or $_.CustomName.ToLower() -like "*$t*") -and $_.IsOnline } | Select-Object -First 1
    }
    if (-not $m) { throw "TargetHost '$TargetHost' not found online." }
    $DeviceId = $m.DeviceId
    if ($m.DevicePubKey -and -not $pairedMap.ContainsKey($DeviceId)) {
        $pairedMap[$DeviceId] = @{ device_id = $DeviceId; device_pub_key = $m.DevicePubKey }
        Save-PairedDevicesMap -Map $pairedMap
    }
}

if ([string]::IsNullOrWhiteSpace($DeviceId)) {
    $devs = Get-RegisteredDevices
    $devs | Format-Table @{Label="PIN";Expression={$_.DeviceId}}, Status, DisplayName, LocalIP, AgeSec -AutoSize
    $DeviceId = (Read-Host "Enter target 4-digit PIN (or DeviceId)").Trim()
}

if (-not $pairedMap.ContainsKey($DeviceId) -or -not $pairedMap[$DeviceId].device_pub_key) {
    $devs = Get-RegisteredDevices
    $found = $devs | Where-Object { $_.DeviceId -eq $DeviceId } | Select-Object -First 1
    if ($found -and $found.DevicePubKey) {
        $pairedMap[$DeviceId] = @{ device_id = $DeviceId; device_pub_key = $found.DevicePubKey }
        Save-PairedDevicesMap -Map $pairedMap
    } else {
        throw "No paired public key for '$DeviceId'. Run -Pair <PairingCode> first."
    }
}
$targetPubXml = $pairedMap[$DeviceId].device_pub_key.ToString()

if ([string]::IsNullOrWhiteSpace($Mode)) {
    $Mode = if (-not [string]::IsNullOrWhiteSpace($SqlQuery) -or -not [string]::IsNullOrWhiteSpace($SqlFile) -or $PSBoundParameters.ContainsKey('LocalPort')) { "Auto" } else { Read-Host "Enter Mode (Auto, PowerShell, Query, SqlExec, Tunnel, Download, Upload)" }
}

function Send-SignedJobAndWait {
    param([hashtable]$InnerPayload, [int]$WaitSec = $TimeoutSec)
    $jobId = "job-" + [Guid]::NewGuid().ToString("N").Substring(0, 12)
    $innerJson = $InnerPayload | ConvertTo-Json -Depth 6 -Compress
    $envObj = (Protect-JavisPayload -PlainJson $innerJson -RecipientPubXml $targetPubXml -SenderPrivXml $script:AdminPrivXml -JobId $jobId) | ConvertFrom-Json

    $jobDoc = @{
        id          = $jobId
        device_id   = $DeviceId
        admin_id    = $script:AdminId
        status      = "pending"
        created_at  = [DateTime]::UtcNow.ToString("yyyy-MM-ddTHH:mm:ssZ")
        timeout_sec = $WaitSec
        abort       = $false
        envelope    = $envObj
    } | ConvertTo-Json -Depth 7 -Compress

    # Fast Lane: Real-time WebSocket Durable Object Relay (1 HTTP round-trip)
    $wsExecUrl = $BaseUrl + "ws/exec/$DeviceId"
    $wsReq = [System.Net.HttpWebRequest]::Create($wsExecUrl)
    $wsReq.Method = "POST"
    $wsReq.Timeout = ($WaitSec + 10) * 1000
    $wsReq.ReadWriteTimeout = ($WaitSec + 10) * 1000
    $wsReq.KeepAlive = $false
    $wsReq.Headers["X-Javis-Key"] = $script:JavisApiKey
    $wsReq.ContentType = "application/json; charset=utf-8"
    $wsBytes = $utf8NoBom.GetBytes($jobDoc)
    $wsReq.ContentLength = $wsBytes.Length
    $wsResultObj = $null
    $wsAuthError = $null
    $wsTimedOut = $false
    try {
        $wsReqStream = $wsReq.GetRequestStream()
        try { $wsReqStream.Write($wsBytes, 0, $wsBytes.Length) }
        finally { $wsReqStream.Close() }

        $wsResp = $wsReq.GetResponse()
        try {
            $wsRespStream = $wsResp.GetResponseStream()
            $wsReader = New-Object System.IO.StreamReader($wsRespStream, $utf8NoBom)
            $wsRaw = $wsReader.ReadToEnd()
            $wsReader.Close()
            $wsRespStream.Close()
            if ($wsRaw) {
                $wsDoc = $wsRaw | ConvertFrom-Json -ErrorAction SilentlyContinue
                if ($wsDoc -and $wsDoc.result_envelope) {
                    $wsResultObj = $wsDoc
                }
            }
        } finally {
            $wsResp.Close()
        }
    } catch [System.Net.WebException] {
        $webResp = $_.Exception.Response
        if ($webResp) {
            $sc = 0
            try { $sc = [int]$webResp.StatusCode } catch {}
            $errBody = ""
            try {
                $es = $webResp.GetResponseStream()
                $er = New-Object System.IO.StreamReader($es, $utf8NoBom)
                $errBody = $er.ReadToEnd()
                $er.Close()
                $es.Close()
                $webResp.Close()
            } catch {}
            if ($sc -eq 401) {
                $errObj = $errBody | ConvertFrom-Json -ErrorAction SilentlyContinue
                $msg = if ($errObj -and $errObj.message) { $errObj.message } else { "Unauthorized" }
                $wsAuthError = "Access Denied (401): $msg. Run send_remote_command.bat -LicenseKey JAVIS-XXXX-XXXX-XXXX to activate a valid license."
            } elseif ($sc -eq 504) {
                $wsTimedOut = $true
            }
        }
    } catch {}
    finally {
        try { $wsReq.Abort() } catch {}
    }

    if ($wsAuthError) { throw $wsAuthError }
    if ($wsTimedOut) { throw "Timed out waiting for job $jobId." }

    if ($wsResultObj) {
        $resPlain = Unprotect-JavisPayload -Envelope $wsResultObj.result_envelope -RecipientPrivXml $script:AdminPrivXml -ExpectedSenderPubXml $targetPubXml -ExpectedJobId $jobId -MaxSkewSec 300
        return @{
            status    = $wsResultObj.status
            exit_code = $wsResultObj.exit_code
            data      = ($resPlain | ConvertFrom-Json)
        }
    }

    # Fallback Lane: Firebase RTDB PUT + Poll + DELETE (100% backward compatible)
    $jobUrl = $BaseUrl + "jobs/$DeviceId/$jobId.json"
    $null = Invoke-GatewayHttp -Uri $jobUrl -Method "PUT" -Body $jobDoc -TimeoutSec 15

    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $resultObj = $null
    $clientGraceSec = $WaitSec + 8
    while ($sw.Elapsed.TotalSeconds -lt $clientGraceSec) {
        try {
            $raw = Invoke-GatewayHttp -Uri $jobUrl -Method "GET" -TimeoutSec 10
            if ($raw -and $raw.Trim() -ne "null") {
                $doc = $raw | ConvertFrom-Json
                if ($doc -and ($doc.status -eq "completed" -or $doc.status -eq "failed" -or $doc.status -eq "cancelled")) {
                    $resultObj = $doc
                    break
                }
            }
        } catch {}
        Start-Sleep -Milliseconds 350
    }

    try { $null = Invoke-GatewayHttp -Uri $jobUrl -Method "DELETE" -TimeoutSec 5 } catch {}
    if (-not $resultObj) { throw "Timed out waiting for job $jobId." }
    if (-not $resultObj.result_envelope) { throw "Agent returned unencrypted/missing result envelope." }

    $resPlain = Unprotect-JavisPayload -Envelope $resultObj.result_envelope -RecipientPrivXml $script:AdminPrivXml -ExpectedSenderPubXml $targetPubXml -ExpectedJobId $jobId -MaxSkewSec 300
    return @{
        status    = $resultObj.status
        exit_code = $resultObj.exit_code
        data      = ($resPlain | ConvertFrom-Json)
    }
}

$sqlText = $SqlQuery
if ([string]::IsNullOrWhiteSpace($sqlText) -and -not [string]::IsNullOrWhiteSpace($SqlFile) -and (Test-Path $SqlFile)) {
    $sqlText = Get-Content $SqlFile -Raw -Encoding UTF8
}

$autoStatements = @()
if ($Mode -eq "Auto") {
    $decision = Resolve-JavisAutoMode -Text $sqlText -HasLocalPort:($PSBoundParameters.ContainsKey('LocalPort')) -RawData:$RawData.IsPresent
    Write-Host "[AUTO-MODE] Selected '$($decision.Mode)' - $($decision.Reason)" -ForegroundColor Cyan
    $Mode = $decision.Mode
    $autoStatements = @($decision.Statements)

    if ($Mode -eq "Tunnel" -and $autoStatements.Count -ge 4) {
        $tunnelFallback = $false
        $hasSqlCred = ($ConnectionString -match "(?i)(User Id|UID|Pwd|Password)\s*=")
        try {
            $tPayload = @{
                mode              = "Tunnel"
                target_port       = $TargetPort
                ttl_min           = 5
                ephemeral_ro_sql  = (-not $hasSqlCred)
                db_profile        = $DbProfile
                connection_string = $ConnectionString
            }
            $tRes = Send-SignedJobAndWait -InnerPayload $tPayload -WaitSec 45
            if ($tRes.exit_code -ne 0) { throw $tRes.data.stderr }

            $tUrl = $tRes.data.tunnel_url.ToString()
            $wssUrl = $tUrl.Replace("https://", "wss://")
            $tTok = $tRes.data.tunnel_token.ToString()
            $tId = $tRes.data.tunnel_id.ToString()
            $tunnelExe = Ensure-JavisTunnelExe -BinDir $binDir
            $proxyProc = Start-Process -FilePath $tunnelExe -ArgumentList "client $LocalPort $wssUrl $tTok" -WindowStyle Hidden -PassThru
            try {
                Start-Sleep -Milliseconds 900
                $dbNameMatch = if ($ConnectionString -match "(?i)(?:Database|Initial Catalog)\s*=\s*([^;]+)") { $Matches[1].Trim() } else { "master" }
                $localSqlConnStr = if ($tRes.data.temp_sql_user) {
                    "Server=127.0.0.1,$LocalPort;Database=$dbNameMatch;User Id=$($tRes.data.temp_sql_user);Password=$($tRes.data.temp_sql_pass);Encrypt=False;TrustServerCertificate=True;"
                } else {
                    ($ConnectionString -replace "(?i)(Server|Data Source)\s*=\s*[^;]+", "Server=127.0.0.1,$LocalPort") + ";Encrypt=False;TrustServerCertificate=True;"
                }
                $sqlConn = New-Object System.Data.SqlClient.SqlConnection($localSqlConnStr)
                try {
                    $sqlConn.Open()
                    $qIdx = 1
                    foreach ($stmt in $autoStatements) {
                        $cmd = $sqlConn.CreateCommand()
                        $cmd.CommandText = $stmt
                        $ad = New-Object System.Data.SqlClient.SqlDataAdapter($cmd)
                        $ds = New-Object System.Data.DataSet
                        $null = $ad.Fill($ds)
                        $rows = @()
                        if ($ds.Tables.Count -gt 0 -and $ds.Tables[0].Rows.Count -gt 0) {
                            $cols = @($ds.Tables[0].Columns | ForEach-Object { $_.ColumnName })
                            $tmp = [System.Collections.Generic.List[object]]::new()
                            foreach ($dr in $ds.Tables[0].Rows) {
                                $o = [ordered]@{}
                                foreach ($c in $cols) { $v = $dr[$c]; $o[$c] = if ($v -is [DBNull]) { $null } else { $v } }
                                $tmp.Add([PSCustomObject]$o)
                            }
                            $rows = Protect-JavisPiiTable -Rows ($tmp.ToArray()) -RawData:$RawData.IsPresent
                        }
                        Write-Output ("--- Query #$qIdx ---`r`n" + ($rows | ConvertTo-Json -Depth 4 -Compress))
                        $qIdx++
                    }
                } finally {
                    if ($sqlConn.State -eq "Open") { $sqlConn.Close() }
                    $sqlConn.Dispose()
                }
            } finally {
                if ($proxyProc -and -not $proxyProc.HasExited) { Stop-Process -Id $proxyProc.Id -Force -ErrorAction SilentlyContinue }
                try { $null = Send-SignedJobAndWait -InnerPayload @{ mode = "CloseTunnel"; tunnel_id = $tId } -WaitSec 15 } catch {}
            }
            return
        } catch {
            Write-Host "[AUTO-FALLBACK] Tunnel unavailable ($($_.Exception.Message)). Falling back to Query lane..." -ForegroundColor Yellow
            $Mode = "Query"
        }
    }

    if ($Mode -eq "Query" -and $autoStatements.Count -gt 1) {
        $qIdx = 1
        foreach ($stmt in $autoStatements) {
            $qInner = @{
                mode              = "Query"
                command           = $stmt
                sql               = $stmt
                db_profile        = $DbProfile
                connection_string = $ConnectionString
                raw_data          = $RawData.IsPresent
                confirm_write     = $false
                max_rows          = $MaxRows
                remote_path       = ""
            }
            $qRes = Send-SignedJobAndWait -InnerPayload $qInner -WaitSec $TimeoutSec
            Write-Output ("--- Query #$qIdx ---`r`n" + $qRes.data.stdout)
            if ($qRes.data.stderr) { Write-Host $qRes.data.stderr -ForegroundColor Red }
            if ($qRes.exit_code -ne 0) { exit $qRes.exit_code }
            $qIdx++
        }
        return
    }
}

if ($Mode -eq "SqlExec" -and -not $ConfirmWrite.IsPresent) {
    Write-Host "`n[CONFIRM WRITE] Target: $DeviceId | DbProfile: $DbProfile" -ForegroundColor Yellow
    Write-Host "SQL:`n$sqlText" -ForegroundColor White
    $ans = Read-Host "Type YES to confirm write execution"
    if ($ans -ne "YES") {
        Write-Host "Aborted." -ForegroundColor Red
        return
    }
    $ConfirmWrite = $true
}

if ($Mode -eq "Tunnel") {
    $payload = @{
        mode             = "Tunnel"
        target_port      = $TargetPort
        ttl_min          = $DurationMin
        ephemeral_ro_sql = $EphemeralReadOnlySql.IsPresent
        db_profile       = $DbProfile
        connection_string = $ConnectionString
    }
    Write-Host "[TUNNEL] Requesting zero-config on-demand tunnel to $DeviceId (port $TargetPort, ${DurationMin}m)..." -ForegroundColor Cyan
    $res = Send-SignedJobAndWait -InnerPayload $payload -WaitSec 45
    if ($res.exit_code -ne 0) {
        throw "Tunnel setup failed: $($res.data.stderr)"
    }
    $tUrl = $res.data.tunnel_url.ToString()
    $wssUrl = $tUrl.Replace("https://", "wss://")
    $tTok = $res.data.tunnel_token.ToString()
    $tId = $res.data.tunnel_id.ToString()

    $tunnelExe = Ensure-JavisTunnelExe -BinDir $binDir
    $proxyProc = Start-Process -FilePath $tunnelExe -ArgumentList "client $LocalPort $wssUrl $tTok" -WindowStyle Hidden -PassThru

    Write-Host "======================================================================" -ForegroundColor DarkCyan
    Write-Host "  BB_JAVIS ON-DEMAND VPN-LIKE TUNNEL ACTIVE                           " -ForegroundColor Green
    Write-Host "======================================================================" -ForegroundColor DarkCyan
    Write-Host "  -> Local Endpoint : 127.0.0.1,$LocalPort  (Connect SSMS / Code here)" -ForegroundColor Yellow
    Write-Host "  -> Expires UTC    : $($res.data.expires_at)" -ForegroundColor Gray
    if ($res.data.temp_sql_user) {
        Write-Host "  -> Temp SQL User  : $($res.data.temp_sql_user) (db_datareader)" -ForegroundColor Cyan
        Write-Host "  -> Temp SQL Pass  : $($res.data.temp_sql_pass)" -ForegroundColor Cyan
    }
    Write-Host "  Press Ctrl+C to close tunnel cleanly." -ForegroundColor White
    Write-Host "======================================================================" -ForegroundColor DarkCyan

    try {
        $endTime = [DateTime]::UtcNow.AddMinutes($DurationMin)
        while ([DateTime]::UtcNow -lt $endTime -and -not $proxyProc.HasExited) {
            Start-Sleep -Seconds 1
        }
    } finally {
        if ($proxyProc -and -not $proxyProc.HasExited) { Stop-Process -Id $proxyProc.Id -Force -ErrorAction SilentlyContinue }
        try {
            $null = Send-SignedJobAndWait -InnerPayload @{ mode = "CloseTunnel"; tunnel_id = $tId } -WaitSec 15
        } catch {}
        Write-Host "`n[TUNNEL CLOSED] Local proxy and remote tunnel terminated cleanly." -ForegroundColor Yellow
    }
    return
}

$inner = @{
    mode              = $Mode
    command           = $sqlText
    sql               = $sqlText
    db_profile        = $DbProfile
    connection_string = $ConnectionString
    raw_data          = $RawData.IsPresent
    confirm_write     = $ConfirmWrite.IsPresent
    max_rows          = $MaxRows
    remote_path       = $RemotePath
}

$r2ThresholdBytes = 409600
$inlineMaxBytes = 15728640
$uploadedR2TransferId = ""

if ($Mode -eq "Download") {
    $inner.supports_r2 = $true
}

if ($Mode -eq "Upload") {
    if (-not (Test-Path -LiteralPath $LocalPath)) { throw "LocalPath not found: $LocalPath" }
    $fileInfo = Get-Item -LiteralPath $LocalPath
    $inner.file_name = $fileInfo.Name
    $useInline = $true

    if ($fileInfo.Length -gt $r2ThresholdBytes) {
        $tmpEnc = Join-Path $env:TEMP ("bbj_up_" + [Guid]::NewGuid().ToString("N") + ".enc")
        $transferId = "tr-" + [Guid]::NewGuid().ToString("N")
        try {
            $encMeta = Protect-JavisFileStream -SourcePath $LocalPath -DestPath $tmpEnc
            $putRes = Send-JavisR2BlobStream -BaseUrl $BaseUrl -ApiKey $script:JavisApiKey -TransferId $transferId -FilePath $tmpEnc -TimeoutSec ([Math]::Max(60, $TimeoutSec))
            if ($putRes.ok) {
                $inner.transfer_mode = "r2"
                $inner.transfer_id = $transferId
                $inner.aes_key_b64 = $encMeta.aes_key_b64
                $inner.iv_b64 = $encMeta.iv_b64
                $inner.sha256 = $encMeta.sha256
                $inner.plain_size = $encMeta.plain_size
                $uploadedR2TransferId = $transferId
                $useInline = $false
                Write-Host "[R2] Uploaded encrypted stream ($($encMeta.plain_size) bytes) -> $transferId" -ForegroundColor Cyan
            } elseif ($fileInfo.Length -le $inlineMaxBytes) {
                Write-Host "[WARN] R2 unavailable (HTTP $($putRes.status_code)), falling back to inline transfer." -ForegroundColor Yellow
            } else {
                throw "R2 blob upload failed (HTTP $($putRes.status_code)): $($putRes.error). File exceeds inline fallback limit ($inlineMaxBytes bytes)."
            }
        } finally {
            if (Test-Path -LiteralPath $tmpEnc) { Remove-Item -LiteralPath $tmpEnc -Force -ErrorAction SilentlyContinue }
        }
    }

    if ($useInline) {
        $inner.file_data = [Convert]::ToBase64String([System.IO.File]::ReadAllBytes($LocalPath))
    }
}

try {
    $jobResult = Send-SignedJobAndWait -InnerPayload $inner -WaitSec $TimeoutSec
} catch {
    if (-not [string]::IsNullOrWhiteSpace($uploadedR2TransferId)) {
        $null = Remove-JavisR2Blob -BaseUrl $BaseUrl -ApiKey $script:JavisApiKey -TransferId $uploadedR2TransferId
    }
    throw
}

if ($Mode -eq "Download" -and $jobResult.exit_code -eq 0) {
    if ($jobResult.data.transfer_mode -eq "r2" -and $jobResult.data.transfer_id) {
        if ([string]::IsNullOrWhiteSpace($OutputDir)) { $OutputDir = (Get-Location).Path }
        if (-not (Test-Path $OutputDir)) { $null = New-Item -ItemType Directory -Path $OutputDir -Force }
        $outFile = Join-Path $OutputDir $jobResult.data.file_name
        $tmpEnc = Join-Path $env:TEMP ("bbj_dl_" + [Guid]::NewGuid().ToString("N") + ".enc")
        $dlTransferId = $jobResult.data.transfer_id.ToString()
        try {
            $getRes = Receive-JavisR2BlobStream -BaseUrl $BaseUrl -ApiKey $script:JavisApiKey -TransferId $dlTransferId -DestPath $tmpEnc -TimeoutSec ([Math]::Max(60, $TimeoutSec))
            if (-not $getRes.ok) {
                throw "Failed to download R2 blob '$dlTransferId' (HTTP $($getRes.status_code)): $($getRes.error)"
            }
            $decMeta = Unprotect-JavisFileStream -SourcePath $tmpEnc -DestPath $outFile -AesKeyBase64 $jobResult.data.aes_key_b64.ToString() -IvBase64 $jobResult.data.iv_b64.ToString() -ExpectedSha256 $jobResult.data.sha256.ToString()
            Write-Host "[SAVED] $outFile ($($decMeta.plain_size) bytes via R2 E2E Stream, SHA-256 verified)" -ForegroundColor Green
        } finally {
            if (Test-Path -LiteralPath $tmpEnc) { Remove-Item -LiteralPath $tmpEnc -Force -ErrorAction SilentlyContinue }
            $null = Remove-JavisR2Blob -BaseUrl $BaseUrl -ApiKey $script:JavisApiKey -TransferId $dlTransferId
        }
    } elseif ($jobResult.data.file_data) {
        if ([string]::IsNullOrWhiteSpace($OutputDir)) { $OutputDir = (Get-Location).Path }
        if (-not (Test-Path $OutputDir)) { $null = New-Item -ItemType Directory -Path $OutputDir -Force }
        $outFile = Join-Path $OutputDir $jobResult.data.file_name
        [System.IO.File]::WriteAllBytes($outFile, [Convert]::FromBase64String($jobResult.data.file_data))
        Write-Host "[SAVED] $outFile" -ForegroundColor Green
    }
}

if ($jobResult.data.stdout) { Write-Output $jobResult.data.stdout }
if ($jobResult.data.stderr) { Write-Host $jobResult.data.stderr -ForegroundColor Red }
if ($jobResult.exit_code -ne 0) { exit $jobResult.exit_code }
