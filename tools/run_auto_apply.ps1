<#
.SYNOPSIS
  Runs the /auto-apply batch headless (or -Interactive to watch it in a Claude Code session).

.EXAMPLE
  powershell -File tools\run_auto_apply.ps1              # mode from config.json (dry run until you flip it)
  powershell -File tools\run_auto_apply.ps1 -DryRun -Max 3
  powershell -File tools\run_auto_apply.ps1 -Live
  powershell -File tools\run_auto_apply.ps1 -Interactive  # opens Claude Code with the Playwright MCP loaded

  Live runs: one prep session reads the sheets and writes the queue file, then one fresh headless session
  per queued application (--item N), so no session carries the sheet dumps or another form's context. Create documents\auto-apply\STOP to end the loop after the current application.
  After the loop, one more session writes the company brief (documents\auto-apply\company_brief_<date>.md).
  powershell -File tools\run_auto_apply.ps1 -Brief       # (re)build today's company brief only
#>
param(
  [switch]$DryRun,
  [switch]$Live,
  [int]$Max = 0,
  [switch]$Interactive,
  [switch]$Brief,
  [string]$Model = 'sonnet'
)

$ErrorActionPreference = 'Stop'
$repo = Split-Path -Parent $PSScriptRoot
Set-Location $repo
$env:Path = "$env:ProgramFiles\nodejs;$env:Path"
$env:TRANSFORMERS_VERBOSITY = 'error'
$env:HF_HUB_DISABLE_PROGRESS_BARS = '1'

$mcp = Join-Path $repo '.claude\skills\auto-apply\mcp.json'
$prompt = '/auto-apply'
if ($DryRun) { $prompt += ' --dry-run' }
if ($Live) { $prompt += ' --live' }
if ($Max -gt 0) { $prompt += " --max $Max" }

$allowed = @(
  'mcp__playwright',
  'mcp__claude_ai_Google_Sheets__get_values',
  'mcp__claude_ai_Google_Sheets__get_spreadsheet',
  'mcp__claude_ai_Google_Sheets__update_values',
  'mcp__claude_ai_Google_Sheets__append_values',
  'mcp__claude_ai_Google_Sheets__update_spreadsheet',
  'mcp__claude_ai_Gmail__search_threads',
  'mcp__claude_ai_Gmail__get_thread',
  'WebFetch', 'WebSearch', 'Read', 'Glob', 'Grep', 'Skill(auto-apply)',
  'Edit(documents/auto-apply/**)',
  'Bash(python tools/auto_apply.py:*)',
  'Bash(~/.venvs/ai-detector/Scripts/python tools/ai_detector.py:*)',
  'Bash(mkdir -p documents/auto-apply:*)'
)
$denied = @(
  'mcp__claude_ai_Gmail__send_message', 'mcp__claude_ai_Gmail__reply', 'mcp__claude_ai_Gmail__forward',
  'mcp__claude_ai_Gmail__create_draft', 'mcp__claude_ai_Gmail__trash_message', 'mcp__claude_ai_Gmail__trash_thread',
  'mcp__claude_ai_Google_Sheets__batch_clear_values', 'mcp__claude_ai_Google_Drive__trash_file',
  'mcp__claude_ai_Google_Drive__share_file',
  # token guards: one screenshot or PNG read cost 50-500k chars of context (2026-11-30)
  'mcp__playwright__browser_take_screenshot', 'Read(**/*.png)', 'Read(**/*.jpg)'
)

if ($Interactive) {
  claude --model $Model --mcp-config $mcp --allowedTools $allowed --disallowedTools $denied
  exit $LASTEXITCODE
}

$logDir = Join-Path $repo 'documents\auto-apply\logs'
New-Item -ItemType Directory -Force $logDir | Out-Null
$log = Join-Path $logDir ("run_{0}.log" -f (Get-Date -Format 'yyyy-MM-dd_HHmm'))
"[$(Get-Date -Format s)] $prompt" | Out-File $log -Encoding utf8
# Windows PowerShell turns any native stderr line into an error record; with 'Stop'
# a harmless CLI warning would abort the run, so relax it for the claude call.
$ErrorActionPreference = 'Continue'

function Invoke-Batch([string]$p) {
  "[$(Get-Date -Format s)] session: $p" | Out-File $log -Encoding utf8 -Append
  $out = claude -p $p --model $Model --mcp-config $mcp --allowedTools $allowed --disallowedTools $denied 2>&1 |
    Tee-Object -FilePath $log -Append
  return @{ code = $LASTEXITCODE; text = ($out | Out-String) }
}

if ($Brief) { exit (Invoke-Batch '/auto-apply --brief').code }

$cfg = Get-Content (Join-Path $repo '.claude\skills\auto-apply\config.json') -Raw | ConvertFrom-Json
if ($DryRun -or (-not $Live -and $cfg.dry_run)) {
  # dry runs write nothing to the sheet, so per-app sessions would re-open the same row: keep one session
  $r = Invoke-Batch $prompt
  exit $r.code
}

# Live: one prep session builds the queue, then one fresh session per queued application
$n = if ($Max -gt 0) { $Max } else { [int]$cfg.max_applications_per_day }
$lo, $hi = $cfg.delay_between_apps_sec
$stop = Join-Path $repo 'documents\auto-apply\STOP'
$runDir = "documents/auto-apply/$(Get-Date -Format 'yyyy-MM-dd')"
$queue = Join-Path $repo ($runDir.Replace('/', '\') + '\queue.json')
New-Item -ItemType Directory -Force (Split-Path $queue) | Out-Null
Remove-Item $queue -ErrorAction SilentlyContinue
$r = Invoke-Batch "/auto-apply --live --prep --max $n --run-dir $runDir"
if ($r.code -ne 0) { "[$(Get-Date -Format s)] prep exited $($r.code), ending (run -Brief later)" | Tee-Object -FilePath $log -Append; exit $r.code }
if (-not (Test-Path $queue)) { "[$(Get-Date -Format s)] prep wrote no queue file, ending" | Tee-Object -FilePath $log -Append; exit 1 }
$forms = @((Get-Content $queue -Raw | ConvertFrom-Json).forms)
$count = [Math]::Min($n, $forms.Count)
"[$(Get-Date -Format s)] queue: $($forms.Count) form(s), running $count" | Tee-Object -FilePath $log -Append
for ($i = 0; $i -lt $count; $i++) {
  if (Test-Path $stop) { "[$(Get-Date -Format s)] STOP file found, ending loop" | Tee-Object -FilePath $log -Append; break }
  $r = Invoke-Batch "/auto-apply --live --item $i --run-dir $runDir"
  if ($r.code -ne 0) { "[$(Get-Date -Format s)] session exited $($r.code), ending loop (brief skipped; run -Brief later)" | Tee-Object -FilePath $log -Append; exit $r.code }
  if ($i -lt $count - 1) { Start-Sleep -Seconds (Get-Random -Minimum $lo -Maximum ($hi + 1)) }
}
exit (Invoke-Batch '/auto-apply --brief').code
