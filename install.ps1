# ssh-bootstrap for Windows 10/11 and Windows Server (run in an ADMIN PowerShell).
#
#   $env:TS_AUTHKEY = "tskey-auth-xxxx"
#   iwr -useb https://raw.githubusercontent.com/lucas10xai/ssh-bootstrap/main/install.ps1 | iex
#
# Installs Tailscale and joins the tailnet, installs/starts OpenSSH Server,
# authorizes the public key from authorized_keys.pub, disables SSH password
# logins and lets port 22 in ONLY from Tailscale addresses (100.64.0.0/10).
# It never opens port 22 to the public internet.
#
# Environment:
#   TS_AUTHKEY        optional. Without it the script prints a login URL to approve
#                     once in a browser (machine joins after approval)
#   TS_HOSTNAME       tailnet hostname (default: computer name)
#   TS_TAGS           e.g. tag:server (only if the auth key allows it)
#   TARGET_USER       account that receives the SSH key (default: current user)
#   HARDEN            1 (default) disables SSH password logins; 0 leaves them
#   DEFAULT_SHELL     1 (default) makes PowerShell the SSH login shell; 0 skips
#   SSH_ALLOW_LAN     1 keeps the stock OpenSSH firewall rule (any source)
#   BOOTSTRAP_RAW_BASE  where authorized_keys.pub is fetched from

$ErrorActionPreference = 'Stop'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

function Log([string]$m)  { Write-Host "==> $m" }
function Warn([string]$m) { Write-Host "!!  $m" -ForegroundColor Yellow }
function EnvOr([string]$name, [string]$default) {
    $v = [Environment]::GetEnvironmentVariable($name)
    if ([string]::IsNullOrEmpty($v)) { return $default } else { return $v }
}

# Run a native command; never let its stderr turn into a terminating error.
function Run([string]$exe, [string[]]$a) {
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try { & $exe @a 2>&1 | ForEach-Object { "$_" } } finally { $ErrorActionPreference = $prev }
}

function Install-Bootstrap {
    $rawBase = EnvOr 'BOOTSTRAP_RAW_BASE' 'https://raw.githubusercontent.com/lucas10xai/ssh-bootstrap/main'
    $harden  = EnvOr 'HARDEN' '1'
    $tsHost  = (EnvOr 'TS_HOSTNAME' $env:COMPUTERNAME).ToLower()
    $user    = EnvOr 'TARGET_USER' $env:USERNAME
    $authKey = [Environment]::GetEnvironmentVariable('TS_AUTHKEY')

    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    if (-not ([Security.Principal.WindowsPrincipal]$id).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
        throw "Run this in an elevated (Administrator) PowerShell."
    }

    # ---- Tailscale ---------------------------------------------------------
    $tsExe = Join-Path $env:ProgramFiles 'Tailscale\tailscale.exe'
    if (-not (Test-Path $tsExe)) {
        Log "installing Tailscale"
        if (Get-Command winget -ErrorAction SilentlyContinue) {
            Run 'winget' @('install','--id','Tailscale.Tailscale','-e','--silent','--accept-package-agreements','--accept-source-agreements') | Out-Null
        }
        if (-not (Test-Path $tsExe)) {
            $arch = switch ($env:PROCESSOR_ARCHITECTURE) { 'ARM64' { 'arm64' } 'x86' { 'x86' } default { 'amd64' } }
            $msi = Join-Path $env:TEMP 'tailscale-setup.msi'
            Invoke-WebRequest -UseBasicParsing "https://pkgs.tailscale.com/stable/tailscale-setup-latest-$arch.msi" -OutFile $msi
            Start-Process msiexec.exe -ArgumentList '/i', "`"$msi`"", '/quiet', '/norestart' -Wait
            Remove-Item $msi -Force -ErrorAction SilentlyContinue
        }
        if (-not (Test-Path $tsExe)) { throw "Tailscale install failed" }
    }
    $svc = Get-Service -Name 'Tailscale' -ErrorAction SilentlyContinue
    if ($svc -and $svc.Status -ne 'Running') { Start-Service 'Tailscale' }

    $loginUrl = $null
    Run $tsExe @('ip','-4') | Out-Null
    if ($LASTEXITCODE -eq 0) {
        Log "already connected to the tailnet"
    } else {
        $upArgs = @('up', "--hostname=$tsHost", '--unattended')
        $tags = EnvOr 'TS_TAGS' ''
        if ($tags) { $upArgs += "--advertise-tags=$tags" }
        if ([string]::IsNullOrEmpty($authKey)) {
            # No auth key: start the interactive login, capture the URL and carry on.
            # The Tailscale service keeps the pending login, so the machine joins as
            # soon as the URL is approved in a browser.
            Log "no TS_AUTHKEY: starting browser login as '$tsHost'"
            $out = (Run $tsExe ($upArgs + '--timeout=20s')) -join "`n"
            $m = [regex]::Match($out, 'https://login\.tailscale\.com/\S+')
            Run $tsExe @('ip','-4') | Out-Null
            if ($LASTEXITCODE -ne 0) {
                if ($m.Success) { $loginUrl = $m.Value } else { Warn "no login URL captured; output was: $out" }
            }
        } else {
            $upArgs += "--authkey=$authKey"
            Log "joining tailnet as '$tsHost'"
            $ok = $false
            foreach ($i in 1..5) {
                $out = (Run $tsExe $upArgs) -join "`n"
                if ($LASTEXITCODE -eq 0) { $ok = $true; break }
                if ($out -match 'invalid key|expired|revoked') { throw "auth key rejected by Tailscale; create a new one" }
                Warn "tailscale up failed (attempt $i/5), retrying"
                Start-Sleep -Seconds 3
            }
            if (-not $ok) { throw "tailscale up failed" }
        }
    }
    $tsIp = $null
    $ipOut = Run $tsExe @('ip','-4')
    if ($LASTEXITCODE -eq 0) { $tsIp = ($ipOut | Select-Object -First 1) }

    # ---- OpenSSH Server ----------------------------------------------------
    $cap = Get-WindowsCapability -Online -Name 'OpenSSH.Server*' | Select-Object -First 1
    if (-not $cap) { throw "OpenSSH.Server capability not available on this Windows edition" }
    if ($cap.State -ne 'Installed') {
        Log "installing OpenSSH Server"
        Add-WindowsCapability -Online -Name $cap.Name | Out-Null
    }
    Set-Service -Name sshd -StartupType Automatic
    Start-Service sshd   # first start generates host keys and sshd_config
    $sshDir = Join-Path $env:ProgramData 'ssh'
    $cfg    = Join-Path $sshDir 'sshd_config'

    # ---- authorized key ----------------------------------------------------
    $keyText = $null
    if ($PSScriptRoot -and (Test-Path (Join-Path $PSScriptRoot 'authorized_keys.pub'))) {
        $keyText = Get-Content -Raw (Join-Path $PSScriptRoot 'authorized_keys.pub')
    } else {
        $c = (Invoke-WebRequest -UseBasicParsing "$rawBase/authorized_keys.pub").Content
        if ($c -is [byte[]]) { $c = [Text.Encoding]::UTF8.GetString($c) }
        $keyText = $c
    }
    $newKeys = @($keyText -split "`r?`n" | Where-Object { $_.Trim() -and -not $_.StartsWith('#') })
    if ($newKeys.Count -eq 0) { throw "no public key found" }

    $isAdmin = $false
    $members = Get-LocalGroupMember -SID 'S-1-5-32-544' -ErrorAction SilentlyContinue
    if ($members | Where-Object { $_.Name -like "*\$user" }) { $isAdmin = $true }
    if ($isAdmin) {
        $keyFile = Join-Path $sshDir 'administrators_authorized_keys'
    } else {
        $dir = Join-Path (Join-Path $env:SystemDrive 'Users') "$user\.ssh"
        New-Item -ItemType Directory -Force -Path $dir | Out-Null
        $keyFile = Join-Path $dir 'authorized_keys'
    }
    $existing = @()
    if (Test-Path $keyFile) { $existing = @(Get-Content $keyFile | Where-Object { $_.Trim() }) }
    $added = 0
    foreach ($k in $newKeys) { if ($existing -notcontains $k) { $existing += $k; $added++ } }
    Set-Content -Path $keyFile -Value $existing -Encoding ascii
    if ($isAdmin) {
        Run 'icacls.exe' @($keyFile, '/inheritance:r', '/grant', '*S-1-5-18:F', '/grant', '*S-1-5-32-544:F') | Out-Null
    } else {
        Run 'icacls.exe' @($keyFile, '/inheritance:r', '/grant', '*S-1-5-18:F', '/grant', "${user}:F") | Out-Null
    }
    Log "authorized key file for $user ($keyFile): $added key(s) added"

    # ---- default shell -----------------------------------------------------
    if ((EnvOr 'DEFAULT_SHELL' '1') -eq '1') {
        $ps = Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe'
        New-Item -Path 'HKLM:\SOFTWARE\OpenSSH' -Force | Out-Null
        New-ItemProperty -Path 'HKLM:\SOFTWARE\OpenSSH' -Name DefaultShell -Value $ps -PropertyType String -Force | Out-Null
    }

    # ---- firewall: Tailscale addresses only --------------------------------
    if ((EnvOr 'SSH_ALLOW_LAN' '0') -ne '1') {
        Get-NetFirewallRule -Name 'OpenSSH-Server-In-TCP' -ErrorAction SilentlyContinue | Disable-NetFirewallRule
    }
    Remove-NetFirewallRule -Name 'SSH-Tailscale-Only' -ErrorAction SilentlyContinue
    New-NetFirewallRule -Name 'SSH-Tailscale-Only' -DisplayName 'OpenSSH (Tailscale only)' `
        -Direction Inbound -Protocol TCP -LocalPort 22 -Action Allow -Profile Any `
        -RemoteAddress '100.64.0.0/10', 'fd7a:115c:a1e0::/48' | Out-Null
    Log "firewall: 22/tcp allowed from Tailscale addresses only"

    # ---- harden sshd_config ------------------------------------------------
    $sshdExe = Join-Path $env:WINDIR 'System32\OpenSSH\sshd.exe'
    if ($harden -eq '1' -and $existing.Count -gt 0) {
        $marker = '# managed by ssh-bootstrap'
        $bak = "$cfg.ssh-bootstrap.bak"
        if (-not (Test-Path $bak)) { Copy-Item $cfg $bak }
        $orig = Get-Content $bak
        # Try the strictest block first; fall back if this OpenSSH build rejects a keyword.
        $candidates = @(
            @($marker, 'PasswordAuthentication no', 'KbdInteractiveAuthentication no', 'PubkeyAuthentication yes'),
            @($marker, 'PasswordAuthentication no', 'PubkeyAuthentication yes')
        )
        $applied = $false
        foreach ($block in $candidates) {
            Set-Content -Path $cfg -Value ($block + $orig) -Encoding ascii   # first value wins in sshd
            Run $sshdExe @('-t') | Out-Null
            if ($LASTEXITCODE -eq 0) { $applied = $true; break }
        }
        if ($applied) {
            Log "SSH password logins disabled (key-only)"
        } else {
            Copy-Item $bak $cfg -Force
            Warn "sshd rejected the hardening config; restored the original"
        }
    }
    Restart-Service sshd

    Log "done"
    Write-Host ""
    if ($loginUrl) {
        Write-Host "LOGIN REQUIRED: open this URL in a browser and approve the device:"
        Write-Host "  $loginUrl"
        Write-Host "Then run: & '$tsExe' ip -4"
    } else {
        Write-Host "Connect from a machine on the same tailnet:"
        Write-Host "  ssh $user@$tsIp"
    }
    Write-Host ""
    $ipShown = if ($tsIp) { $tsIp } else { '<tailscale-ip>' }
    Write-Host "~/.ssh/config:"
    Write-Host "  Host $tsHost"
    Write-Host "      HostName $ipShown"
    Write-Host "      User $user"
    Write-Host "      IdentityFile ~/.ssh/id_ed25519"
    $ipField = if ($tsIp) { $tsIp } else { 'none' }
    $urlField = if ($loginUrl) { $loginUrl } else { 'none' }
    Write-Host "BOOTSTRAP_RESULT user=$user ip=$ipField host=$tsHost login_url=$urlField"
}

Install-Bootstrap
