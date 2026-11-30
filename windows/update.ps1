<#
.SYNOPSIS
  Moves the LearnHarness service to another upstream release and rebuilds it.
  Data in C:\LearnHarness\data is untouched. Back it up first anyway: a newer
  release may upgrade the on-disk format, and older ones refuse newer files.

.EXAMPLE
  powershell -ExecutionPolicy Bypass -File .\windows\update.ps1 -Ref v0.8.0
#>
[CmdletBinding()]
param(
	[Parameter(Mandatory = $true)][string]$Ref,
	[string]$Root = "C:\LearnHarness",
	[string]$ServiceName = "LearnHarness",
	[string]$ServiceUser = "learnharness"
)
$ErrorActionPreference = "Stop"
$App = Join-Path $Root "app"

$stamp = Get-Date -Format "yyyyMMdd-HHmmss"
$backup = Join-Path $Root "backups\data-$stamp.zip"
New-Item -ItemType Directory -Force -Path (Split-Path $backup) | Out-Null

nssm stop $ServiceName | Out-Null
try {
	Write-Host "Backing up data to $backup"
	Compress-Archive -Path (Join-Path $Root "data\*") -DestinationPath $backup

	Push-Location $App
	try {
		git fetch --tags origin
		git checkout --force $Ref;   if ($LASTEXITCODE -ne 0) { throw "git checkout $Ref failed" }
		npm ci --no-audit --no-fund; if ($LASTEXITCODE -ne 0) { throw "npm ci failed" }
		npm run plugins:setup;       if ($LASTEXITCODE -ne 0) { throw "plugins:setup failed" }
		npm run build;               if ($LASTEXITCODE -ne 0) { throw "build failed" }
	} finally { Pop-Location }
	icacls $App /grant "${ServiceUser}:(OI)(CI)M" /T /Q | Out-Null
} finally {
	nssm start $ServiceName | Out-Null
}
Write-Host "Now running $Ref." -ForegroundColor Green
