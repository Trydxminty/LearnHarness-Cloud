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
	# The token is long, so terminals often wrap it and a copy brings the line
	# break along. Read lines until an empty one and join them.
	Write-Host "Paste the token from 'claude setup-token' (it won't be shown), press Enter, then press Enter again on the empty line."
	$token = ""
	for ($i = 0; $i -lt 10; $i++) {
		$secure = Read-Host -AsSecureString ($(if ($i -eq 0) { "Token" } else { "More (Enter to finish)" }))
		$part = [Runtime.InteropServices.Marshal]::PtrToStringAuto([Runtime.InteropServices.Marshal]::SecureStringToBSTR($secure))
		if (-not $part.Trim()) { if ($token) { break } else { continue } }
		$token += $part
	}
	# Drop whitespace, quotes and box-drawing characters a terminal copy can include.
	$token = $token -replace '[\s"''`\u2502\u2503|]', ''
	if ($token -notmatch '^sk-ant-oat\d+-[A-Za-z0-9_\-]{20,}$') {
		$why = if (-not $token) { "nothing was pasted" }
			elseif (-not $token.StartsWith("sk-ant-")) { "it doesn't start with sk-ant- (starts with '$($token.Substring(0, [Math]::Min(6, $token.Length)))')" }
			elseif (-not $token.StartsWith("sk-ant-oat")) { "it starts with '$($token.Substring(0, [Math]::Min(10, $token.Length)))', which is an API key, not a 'claude setup-token' token" }
			else { "after the prefix it has characters a token can't contain, or it's too short ($($token.Length) characters)" }
		$token = $null
		throw "That isn't a Claude Code token: $why. Nothing changed."
	}
	$next = $kept + "$name=$token"
	$token = $null
}
Set-ItemProperty -Path $key -Name AppEnvironmentExtra -Type MultiString -Value ([string[]]$next)

Restart-Service -Name $ServiceName
Write-Host $(if ($Remove) { "Removed the Claude Code token and restarted $ServiceName." } else { "Saved the Claude Code token and restarted $ServiceName. In LearnHarness, pick a Claude Code model." }) -ForegroundColor Green
