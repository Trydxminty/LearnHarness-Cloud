<#
.SYNOPSIS
  Moves the LearnHarness service to another upstream release and rebuilds it,
  with a data backup, health check and automatic rollback.
  Same as auto-update.ps1 -Ref; omit -Ref for the newest release.

.EXAMPLE
  powershell -ExecutionPolicy Bypass -File .\windows\update.ps1 -Ref v0.8.0
#>
[CmdletBinding()]
param(
	[string]$Ref = "",
	[string]$Root = "C:\LearnHarness",
	[string]$ServiceName = "LearnHarness",
	[string]$ServiceUser = "learnharness"
)
& (Join-Path $PSScriptRoot "auto-update.ps1") -Ref $Ref -Root $Root -ServiceName $ServiceName -ServiceUser $ServiceUser
exit $LASTEXITCODE
