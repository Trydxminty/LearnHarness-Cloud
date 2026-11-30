<#
.SYNOPSIS
  Signs the LearnHarness service's Claude Code CLI in with a long-lived token.

.DESCRIPTION
  The service runs as the "learnharness" account, which nobody can sign in as,
  so `claude /login` is not an option. Instead:
    1. On any computer where Claude Code is signed in to your Claude account,
       run:  claude setup-token   (it prints a token valid for a year)
    2. On this laptop, from an elevated shell (ssh -t works):
       powershell -ExecutionPolicy Bypass -File .\windows\set-claude-token.ps1
       and paste the token at the prompt. It is not echoed.

  The token is stored as CLAUDE_CODE_OAUTH_TOKEN in the service's environment
  (registry), and that registry key is locked down to Administrators, SYSTEM
  and the service account. Run with -Remove to delete it.
#>
[CmdletBinding()]
param(
	[string]$ServiceName = "LearnHarness",
	[string]$ServiceUser = "learnharness",
	[switch]$Remove
)
$ErrorActionPreference = "Stop"
$name = "CLAUDE_CODE_OAUTH_TOKEN"
$key = "HKLM:\SYSTEM\CurrentControlSet\Services\$ServiceName\Parameters"
if (-not (Test-Path $key)) { throw "Service '$ServiceName' is not installed. Run setup.ps1 first." }

# Lock the key first: by default any local user can read service parameters.
$acl = New-Object System.Security.AccessControl.RegistrySecurity
$acl.SetAccessRuleProtection($true, $false)
$inherit = [System.Security.AccessControl.InheritanceFlags]::ContainerInherit
$none = [System.Security.AccessControl.PropagationFlags]::None
foreach ($rule in @(
	@("BUILTIN\Administrators", "FullControl"),
	@("NT AUTHORITY\SYSTEM", "FullControl"),
	@("$env:COMPUTERNAME\$ServiceUser", "ReadKey"))) {
	$acl.AddAccessRule((New-Object System.Security.AccessControl.RegistryAccessRule($rule[0], $rule[1], $inherit, $none, "Allow")))
}
Set-Acl -Path $key -AclObject $acl

$current = @((Get-ItemProperty -Path $key -Name AppEnvironmentExtra -ErrorAction SilentlyContinue).AppEnvironmentExtra)
$kept = @($current | Where-Object { $_ -and -not $_.StartsWith("$name=") })

if ($Remove) {
	$next = $kept
} else {
	$secure = Read-Host -AsSecureString "Paste the token from 'claude setup-token'"
	$token = [Runtime.InteropServices.Marshal]::PtrToStringAuto([Runtime.InteropServices.Marshal]::SecureStringToBSTR($secure)).Trim()
	if ($token -notmatch '^sk-ant-oat\d*-[A-Za-z0-9_\-]+$') { throw "That doesn't look like a Claude Code token (sk-ant-oat...). Nothing changed." }
	$next = $kept + "$name=$token"
	$token = $null
}
Set-ItemProperty -Path $key -Name AppEnvironmentExtra -Type MultiString -Value ([string[]]$next)

Restart-Service -Name $ServiceName
Write-Host $(if ($Remove) { "Removed the Claude Code token and restarted $ServiceName." } else { "Saved the Claude Code token and restarted $ServiceName. In LearnHarness, pick a Claude Code model." }) -ForegroundColor Green
