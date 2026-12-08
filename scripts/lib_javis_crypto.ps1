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
