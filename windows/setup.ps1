<#
.SYNOPSIS
  Installs LearnHarness on this Windows machine as an always-on background
  service, reachable privately from your other devices through Tailscale.

.DESCRIPTION
  Run from an elevated PowerShell (an admin account over SSH is elevated).
  Safe to re-run: every step checks what is already there.

  What it does:
    1. Checks Git, Node, NSSM and Tailscale are installed.
    2. Clones/checks out upstream LearnHarness at -Ref and builds it.
    3. Creates a low-privilege local account to run the server, so the agent's
       file tools see that account's empty home folder, not your own.
    4. Registers a "LearnHarness" Windows service (via NSSM) that starts at
       boot, listening on 127.0.0.1 only.
    5. Points Tailscale Serve (HTTPS, tailnet-only) at it.
    6. Optionally (-ConfigurePower) stops the laptop sleeping on AC power or
       when the lid is closed.

.EXAMPLE
  powershell -ExecutionPolicy Bypass -File .\windows\setup.ps1 -ConfigurePower
#>
[CmdletBinding()]
param(
	# Upstream git tag/branch to run. Pin a release tag; bump it in update.ps1.
	[string]$Ref = "v0.7.0",
	[string]$Root = "C:\LearnHarness",
	[int]$Port = 3000,
	# Your tailnet name for this machine, e.g. laptop.tail1234.ts.net.
	# Detected from `tailscale status` when omitted.
	[string]$TailnetHost = "",
	[string]$ServiceName = "LearnHarness",
	[string]$ServiceUser = "learnharness",
	[string]$Upstream = "https://github.com/amosblomqvist/learnharness.git",
	[switch]$ConfigurePower,
	# Install a weekly task that moves to each new upstream release, with a data
	# backup, health check and rollback (see auto-update.ps1).
	[switch]$AutoUpdate
)

$ErrorActionPreference = "Stop"

function Step($msg) { Write-Host "`n==> $msg" -ForegroundColor Cyan }
function Need($cmd, $hint) {
	if (-not (Get-Command $cmd -ErrorAction SilentlyContinue)) {
		throw "'$cmd' not found. Install it with:  $hint  (then open a new shell and re-run)"
	}
}

# --- 0. Preconditions --------------------------------------------------------
$principal = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
	throw "Run this from an elevated (administrator) PowerShell."
}

Step "Checking prerequisites"
Need git       "winget install --id Git.Git -e"
Need node      "winget install --id OpenJS.NodeJS -e   (upstream CI uses Node 26)"
Need nssm      "winget install --id NSSM.NSSM -e"
Need tailscale "winget install --id Tailscale.Tailscale -e   (then sign in)"

$nodeMajor = [int]((node -v).TrimStart("v").Split(".")[0])
if ($nodeMajor -lt 26) { Write-Warning "Node $(node -v) detected; upstream builds with Node 26. Upgrade if the build fails." }
$nodeExe = (Get-Command node).Source

if (-not $TailnetHost) {
	$status = tailscale status --json | ConvertFrom-Json
	$TailnetHost = "$($status.Self.DNSName)".TrimEnd(".")
	if (-not $TailnetHost) { throw "Could not detect the tailnet name. Is Tailscale signed in? Pass -TailnetHost." }
}
Write-Host "Tailnet address: https://$TailnetHost"

$App  = Join-Path $Root "app"
$Data = Join-Path $Root "data"
$Auth = Join-Path $Root "auth"     # auth.json + subscription credential files live here
$Logs = Join-Path $Root "logs"
New-Item -ItemType Directory -Force -Path $Root, $Data, $Auth, $Logs | Out-Null

# --- 1. Fetch + build ---------------------------------------------------------
$svc = Get-Service -Name $ServiceName -ErrorAction SilentlyContinue
if ($svc -and $svc.Status -eq "Running") { Step "Stopping $ServiceName for rebuild"; nssm stop $ServiceName | Out-Null }

Step "Fetching LearnHarness $Ref"
if (-not (Test-Path (Join-Path $App ".git"))) {
	git clone $Upstream $App
	if ($LASTEXITCODE -ne 0) { throw "git clone failed" }
}
Push-Location $App
try {
	git fetch --tags origin
	git checkout --force $Ref
	if ($LASTEXITCODE -ne 0) { throw "git checkout $Ref failed" }

	Step "Installing dependencies and building (takes a few minutes)"
	npm ci --no-audit --no-fund;  if ($LASTEXITCODE -ne 0) { throw "npm ci failed" }
	npm run plugins:setup;        if ($LASTEXITCODE -ne 0) { throw "plugins:setup failed" }
	npm run build;                if ($LASTEXITCODE -ne 0) { throw "build failed" }
} finally { Pop-Location }

# --- 2. Service account -------------------------------------------------------
Step "Service account '$ServiceUser'"
$existing = Get-LocalUser -Name $ServiceUser -ErrorAction SilentlyContinue
# Nobody signs in as this account, so give it a long random password on every
# run instead of prompting (a prompt cannot work over non-interactive SSH).
# It is set on the account and handed straight to the service, never stored.
$bytes = New-Object byte[] 32
[Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($bytes)
$plain = [Convert]::ToBase64String($bytes) + "aA1!"
$password = ConvertTo-SecureString $plain -AsPlainText -Force
if ($existing) {
	Set-LocalUser -Name $ServiceUser -Password $password -PasswordNeverExpires $true
} else {
	New-LocalUser -Name $ServiceUser -Password $password -PasswordNeverExpires `
		-Description "Runs the LearnHarness server" | Out-Null
	# Keep it off the sign-in screen.
	$hide = "HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon\SpecialAccounts\UserList"
	New-Item -Force -Path $hide | Out-Null
	New-ItemProperty -Force -Path $hide -Name $ServiceUser -Value 0 -PropertyType DWord | Out-Null
}
# Folders made in C:\ inherit "Authenticated Users: Modify", so every local
# account could read your chats and replace files the service (and the SYSTEM
# auto-update task) runs. Replace that: admins and SYSTEM own everything, the
# service account reads the app and writes only data, logs and Next's cache.
# SIDs, not names, so this works on non-English Windows.
$Admins = "*S-1-5-32-544"; $System = "*S-1-5-18"
icacls $Root /inheritance:r /grant:r "${Admins}:(OI)(CI)F" "${System}:(OI)(CI)F" "${ServiceUser}:(OI)(CI)RX" /Q | Out-Null
icacls "$Root\*" /reset /T /C /Q | Out-Null
foreach ($d in $Data, $Logs) { icacls $d /grant "${ServiceUser}:(OI)(CI)M" /Q | Out-Null }
$nextCache = Join-Path $App ".next\cache"
New-Item -ItemType Directory -Force -Path $nextCache | Out-Null
icacls $nextCache /grant "${ServiceUser}:(OI)(CI)M" /Q | Out-Null
icacls $Auth /inheritance:r /grant:r "${ServiceUser}:(OI)(CI)M" "${Admins}:(OI)(CI)F" "${System}:(OI)(CI)F" /T /Q | Out-Null
# The scripts in this checkout run elevated; only admins may change them.
$Repo = Split-Path $PSScriptRoot
icacls $Repo /inheritance:r /grant:r "${Admins}:(OI)(CI)F" "${System}:(OI)(CI)F" "*S-1-5-32-545:(OI)(CI)RX" /Q | Out-Null
icacls "$Repo\*" /reset /T /C /Q | Out-Null

# --- 3. Windows service -------------------------------------------------------
Step "Registering the $ServiceName service"
$nextBin = Join-Path $App "node_modules\next\dist\bin\next"
# The service runs nssm.exe itself as $ServiceUser. winget puts NSSM under the
# installing admin's own profile, which that account cannot read, so keep a
# copy in $Root\bin and register the service from there.
$Bin = Join-Path $Root "bin"
New-Item -ItemType Directory -Force -Path $Bin | Out-Null
$nssmSrc = (Get-Item (Get-Command nssm).Source)
if ($nssmSrc.LinkType -and $nssmSrc.Target) { $nssmSrc = Get-Item ($nssmSrc.Target | Select-Object -First 1) }
$nssmExe = Join-Path $Bin "nssm.exe"
if ($nssmSrc.FullName -ne $nssmExe) { Copy-Item -Force $nssmSrc.FullName $nssmExe }
Set-Alias nssm $nssmExe -Scope Script
if (-not (Get-Service -Name $ServiceName -ErrorAction SilentlyContinue)) {
	nssm install $ServiceName $nodeExe | Out-Null
}
# Point an existing service at the copy too.
sc.exe config $ServiceName binPath= "`"$nssmExe`"" | Out-Null
# 127.0.0.1, not "localhost": on Windows that can resolve to ::1 only, which
# Tailscale Serve (proxying to 127.0.0.1) would not reach.
nssm set $ServiceName AppParameters "`"$nextBin`" start -H 127.0.0.1 -p $Port" | Out-Null
nssm set $ServiceName AppDirectory $App | Out-Null
$envList = @(
	"NODE_ENV=production",
	"LH_DATA_DIR=$Data",
	"LH_AUTH_FILE=$(Join-Path $Auth 'auth.json')",
	"LH_ALLOWED_HOSTS=$TailnetHost")
# Keep a Claude Code token saved by set-claude-token.ps1 across re-runs.
$paramsKey = "HKLM:\SYSTEM\CurrentControlSet\Services\$ServiceName\Parameters"
$envList += @((Get-ItemProperty -Path $paramsKey -Name AppEnvironmentExtra -ErrorAction SilentlyContinue).AppEnvironmentExtra |
	Where-Object { $_ -like "CLAUDE_CODE_OAUTH_TOKEN=*" } | Select-Object -Last 1)
nssm set $ServiceName AppEnvironmentExtra @envList | Out-Null
nssm set $ServiceName AppStdout (Join-Path $Logs "server.log") | Out-Null
nssm set $ServiceName AppStderr (Join-Path $Logs "server.log") | Out-Null
nssm set $ServiceName AppRotateFiles 1 | Out-Null
nssm set $ServiceName AppRotateBytes 10485760 | Out-Null
nssm set $ServiceName AppExit Default Restart | Out-Null
nssm set $ServiceName Start SERVICE_AUTO_START | Out-Null
nssm set $ServiceName ObjectName ".\$ServiceUser" $plain | Out-Null
$plain = $null
nssm start $ServiceName | Out-Null

Start-Sleep -Seconds 8
try {
	$r = Invoke-WebRequest -UseBasicParsing -TimeoutSec 20 "http://127.0.0.1:$Port/"
	Write-Host "Server answered locally (HTTP $($r.StatusCode))."
} catch {
	Write-Warning "Server did not answer yet. Check $Logs\server.log and 'nssm status $ServiceName'."
}

# --- 3b. Claude Code CLI (optional) ------------------------------------------
# LearnHarness looks for claude.exe in the service account's ~\.local\bin.
# winget installs it under the admin's own profile, so copy it across.
# Sign it in afterwards with windows\set-claude-token.ps1.
$claudeCmd = Get-Command claude.exe -ErrorAction SilentlyContinue
if ($claudeCmd) {
	$claudeSrc = Get-Item $claudeCmd.Source
	if ($claudeSrc.LinkType -and $claudeSrc.Target) { $claudeSrc = Get-Item ($claudeSrc.Target | Select-Object -First 1) }
	# The service account's profile exists once the service has started.
	$svcHome = (Get-CimInstance Win32_UserProfile | Where-Object { $_.LocalPath -like "*\$ServiceUser" } | Select-Object -First 1).LocalPath
	if ($svcHome) {
		Step "Claude Code CLI for $ServiceUser"
		$claudeBin = Join-Path $svcHome ".local\bin"
		New-Item -ItemType Directory -Force -Path $claudeBin | Out-Null
		Copy-Item -Force $claudeSrc.FullName (Join-Path $claudeBin "claude.exe")
		icacls (Join-Path $svcHome ".local") /grant "${ServiceUser}:(OI)(CI)M" /T /Q | Out-Null
		Write-Host "Installed $(& (Join-Path $claudeBin 'claude.exe') --version). Sign it in with .\windows\set-claude-token.ps1"
	} else {
		Write-Warning "The $ServiceUser profile doesn't exist yet; re-run setup once the service has started to install Claude Code for it."
	}
}

# --- 4. Tailscale Serve -------------------------------------------------------
Step "Publishing to your tailnet with Tailscale Serve"
tailscale serve --bg "http://127.0.0.1:$Port"
if ($LASTEXITCODE -ne 0) {
	Write-Warning "tailscale serve failed. Enable MagicDNS and HTTPS Certificates in the Tailscale admin console (DNS page), then re-run."
}

# --- 5. Power -----------------------------------------------------------------
if ($ConfigurePower) {
	Step "Power: never sleep on AC, ignore lid close on AC"
	powercfg /change standby-timeout-ac 0
	powercfg /change hibernate-timeout-ac 0
	# Modern Standby (S0) laptops hide the lid setting; writing it while hidden
	# reports success but cannot be checked. Unhide it first.
	powercfg -attributes SUB_BUTTONS LIDACTION -ATTRIB_HIDE
	powercfg /setacvalueindex SCHEME_CURRENT SUB_BUTTONS LIDACTION 0
	powercfg /setactive SCHEME_CURRENT
}

if ($AutoUpdate) {
	Step "Weekly auto-update task"
	& (Join-Path $PSScriptRoot "auto-update.ps1") -Install -Root $Root -ServiceName $ServiceName -ServiceUser $ServiceUser -Port $Port
}

Write-Host "`nDone. Open https://$TailnetHost on any device signed in to your tailnet." -ForegroundColor Green
Write-Host "Logs: $Logs\server.log   Data: $Data   Keys: $Auth"
