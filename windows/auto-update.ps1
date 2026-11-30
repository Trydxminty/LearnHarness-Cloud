<#
.SYNOPSIS
  Updates LearnHarness to its newest release (or to -Ref), with a data backup,
  a health check and automatic rollback.

.DESCRIPTION
  Install the weekly task (Sundays 04:00, runs as SYSTEM) from an elevated shell:
    .\windows\auto-update.ps1 -Install          (or: setup.ps1 -AutoUpdate)
    .\windows\auto-update.ps1 -Uninstall
  Run it by hand:
    .\windows\auto-update.ps1                   newest release, if newer
    .\windows\auto-update.ps1 -Ref v0.8.0       a specific release
    .\windows\auto-update.ps1 -CheckOnly        just report what it would do

  Each update: back up data\ and auth\ -> stop the service -> check out and
  build -> start -> health check. If the build or health check fails, it
  restores the backup, rebuilds the version that was running, starts it, and
  skips that release until a newer one appears. Log: logs\auto-update.log.
#>
[CmdletBinding()]
param(
	[string]$Ref = "",
	[string]$Root = "C:\LearnHarness",
	[string]$ServiceName = "LearnHarness",
	[string]$ServiceUser = "learnharness",
	[int]$Port = 3000,
	[int]$KeepBackups = 10,
	[switch]$CheckOnly,
	[switch]$Install,
	[switch]$Uninstall,
	[string]$At = "04:00",
	# Testing only: reinstall the current version, then act as if the health
	# check failed, to exercise restore + rollback.
	[switch]$TestRollback
)
$ErrorActionPreference = "Stop"
$TaskName = "LearnHarness auto-update"
$App = Join-Path $Root "app"
$Bin = Join-Path $Root "bin"
$Logs = Join-Path $Root "logs"
$Backups = Join-Path $Root "backups"
$SkipFile = Join-Path $Root "auto-update-skip.txt"

$principal = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) { throw "Run this from an elevated (administrator) PowerShell." }

# --- Install / uninstall the scheduled task ----------------------------------
if ($Uninstall) {
	Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false -ErrorAction SilentlyContinue
	Write-Host "Removed the '$TaskName' task."
	return
}
if ($Install) {
	# The task runs as SYSTEM, so it runs a copy in $Bin, which only admins can
	# change (setup.ps1 locks $Root down), not the repo checkout.
	New-Item -ItemType Directory -Force -Path $Bin | Out-Null
	$self = Join-Path $Bin "auto-update.ps1"
	if ($PSCommandPath -ne $self) { Copy-Item -Force $PSCommandPath $self }
	$action = New-ScheduledTaskAction -Execute "powershell.exe" `
		-Argument "-NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$self`" -Root `"$Root`" -ServiceName `"$ServiceName`" -ServiceUser `"$ServiceUser`" -Port $Port"
	$trigger = New-ScheduledTaskTrigger -Weekly -DaysOfWeek Sunday -At $At
	$settings = New-ScheduledTaskSettingsSet -StartWhenAvailable -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
		-ExecutionTimeLimit (New-TimeSpan -Hours 2) -MultipleInstances IgnoreNew
	$runAs = New-ScheduledTaskPrincipal -UserId "SYSTEM" -LogonType ServiceAccount -RunLevel Highest
	Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger $trigger -Settings $settings -Principal $runAs -Force | Out-Null
	Write-Host "Installed '$TaskName': Sundays at $At as SYSTEM. Log: $Logs\auto-update.log"
	return
}

# --- Helpers -----------------------------------------------------------------
New-Item -ItemType Directory -Force -Path $Logs, $Backups | Out-Null
Start-Transcript -Append -Path (Join-Path $Logs "auto-update.log") | Out-Null
function Log($msg) { Write-Host "[$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')] $msg" }

# Absolute paths: SYSTEM's PATH may not include what an admin's shell has.
function Find-Exe($name, $fallback) {
	$c = Get-Command $name -ErrorAction SilentlyContinue
	if ($c) { return $c.Source }
	if (Test-Path $fallback) { return $fallback }
	throw "$name not found"
}
$git = Find-Exe "git.exe" "C:\Program Files\Git\cmd\git.exe"
$node = Find-Exe "node.exe" "C:\Program Files\nodejs\node.exe"
$npm = Join-Path (Split-Path $node) "npm.cmd"

# Native tools write progress to stderr; keep it in the log without throwing.
function Run([string]$Exe, [string[]]$Arguments) {
	$old = $ErrorActionPreference; $ErrorActionPreference = "Continue"
	try { & $Exe @Arguments 2>&1 | ForEach-Object { Write-Host "    $_" } } finally { $ErrorActionPreference = $old }
	if ($LASTEXITCODE -ne 0) { throw "$(Split-Path -Leaf $Exe) $($Arguments -join ' ') failed (exit $LASTEXITCODE)" }
}
function GitOut([string[]]$Arguments) {
	$old = $ErrorActionPreference; $ErrorActionPreference = "Continue"
	try { $out = & $git -c safe.directory=* -C $App @Arguments 2>$null } finally { $ErrorActionPreference = $old }
	if ($LASTEXITCODE -ne 0) { return $null }
	return $out
}
function Git([string[]]$Arguments) { Run $git (@("-c", "safe.directory=*", "-C", $App) + $Arguments) }

function ReleaseVersion($tag) {
	if ($tag -notmatch '^v(\d+)\.(\d+)\.(\d+)$') { return $null }
	return [version]"$($Matches[1]).$($Matches[2]).$($Matches[3])"
}

function Set-AppPermissions {
	# The server only reads the app; Next.js may write its own cache.
	$cache = Join-Path $App ".next\cache"
	New-Item -ItemType Directory -Force -Path $cache | Out-Null
	icacls $cache /grant "${ServiceUser}:(OI)(CI)M" /Q | Out-Null
}

function Build([string]$target) {
	Log "Building $target"
	Push-Location $App
	try {
		Git @("checkout", "--force", $target)
		Run $npm @("ci", "--no-audit", "--no-fund")
		Run $npm @("run", "plugins:setup")
		Run $npm @("run", "build")
	} finally { Pop-Location }
	Set-AppPermissions
}

function Healthy {
	for ($i = 0; $i -lt 30; $i++) {
		Start-Sleep -Seconds 3
		try {
			$a = Invoke-WebRequest -UseBasicParsing -TimeoutSec 15 "http://127.0.0.1:$Port/"
			$b = Invoke-WebRequest -UseBasicParsing -TimeoutSec 15 "http://127.0.0.1:$Port/api/chats"
			if ($a.StatusCode -eq 200 -and $b.StatusCode -eq 200) { return $true }
		} catch { }
	}
	return $false
}

# --- Decide what to do ------------------------------------------------------
$exit = 0
try {
	Git @("fetch", "--tags", "--force", "origin")
	$current = GitOut @("describe", "--tags", "--exact-match", "HEAD")
	if (-not $current) { $current = GitOut @("rev-parse", "HEAD") }
	$current = "$current".Trim()

	if (-not $Ref) {
		$tags = GitOut @("tag", "--list", "v*") | ForEach-Object { "$_".Trim() } | Where-Object { ReleaseVersion $_ }
		$Ref = $tags | Sort-Object { ReleaseVersion $_ } | Select-Object -Last 1
		if (-not $Ref) { throw "No release tags found upstream." }
		$cur = ReleaseVersion $current
		if ($cur -and (ReleaseVersion $Ref) -le $cur -and -not $TestRollback) { Log "Up to date ($current)."; return }
		if ((Test-Path $SkipFile) -and ((Get-Content $SkipFile) -contains $Ref) -and -not $TestRollback) {
			Log "Newest release $Ref failed before and was rolled back; skipping it until a newer one appears."; return
		}
	}
	if ($TestRollback) { $Ref = $current }
	if (-not (GitOut @("rev-parse", "--verify", "--quiet", "$Ref^{commit}"))) { throw "Unknown release '$Ref'." }
	if ($CheckOnly) { Log "Would update $current -> $Ref."; return }

	Log "Updating $current -> $Ref"
	$stamp = Get-Date -Format "yyyyMMdd-HHmmss"
	$backup = Join-Path $Backups "pre-$Ref-$stamp.zip"
	Stop-Service -Name $ServiceName
	Compress-Archive -Path (Join-Path $Root "data"), (Join-Path $Root "auth") -DestinationPath $backup
	Log "Backed up data and auth to $backup"

	try {
		Build $Ref
		Start-Service -Name $ServiceName
		if ($TestRollback) { throw "TestRollback: pretending the health check failed." }
		if (-not (Healthy)) { throw "Health check failed after updating to $Ref." }
		Log "Now running $Ref."
		if (Test-Path $SkipFile) { (Get-Content $SkipFile) | Where-Object { $_ -ne $Ref } | Set-Content $SkipFile }
		Get-ChildItem $Backups -Filter "pre-*.zip" | Sort-Object LastWriteTime -Descending | Select-Object -Skip $KeepBackups | Remove-Item -Force
	} catch {
		Log "Update to $Ref failed: $($_.Exception.Message)"
		Log "Rolling back to $current"
		Stop-Service -Name $ServiceName -ErrorAction SilentlyContinue
		# The new version may have rewritten data before failing; restore it.
		foreach ($d in "data", "auth") { Remove-Item -Recurse -Force (Join-Path $Root $d) -ErrorAction SilentlyContinue }
		Expand-Archive -Path $backup -DestinationPath $Root -Force
		icacls (Join-Path $Root "data") /grant "${ServiceUser}:(OI)(CI)M" /T /Q | Out-Null
		icacls (Join-Path $Root "auth") /inheritance:r /grant:r "${ServiceUser}:(OI)(CI)M" "*S-1-5-32-544:(OI)(CI)F" "*S-1-5-18:(OI)(CI)F" /T /Q | Out-Null
		Log "Restored data and auth from $backup"
		Build $current
		Start-Service -Name $ServiceName
		if (Healthy) { Log "Rolled back: running $current again." } else { Log "ROLLBACK UNHEALTHY: check $Logs\server.log" }
		if (-not $TestRollback) { Add-Content -Path $SkipFile -Value $Ref }
		$exit = 1
	}
} catch {
	Log "Auto-update error: $($_.Exception.Message)"
	if ((Get-Service -Name $ServiceName).Status -ne "Running") { Start-Service -Name $ServiceName -ErrorAction SilentlyContinue }
	$exit = 1
} finally {
	Stop-Transcript | Out-Null
}
exit $exit
