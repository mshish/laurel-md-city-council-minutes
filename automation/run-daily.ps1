[CmdletBinding()]
param(
    [string]$RepositoryRoot = (Split-Path -Parent $PSScriptRoot),
    [string]$CodexPath = 'C:\Users\mscis\.bun\install\global\node_modules\@openai\codex-win32-x64\vendor\x86_64-pc-windows-msvc\bin\codex.exe',
    # Claude Code CLI used when Codex is unavailable. Empty means: find `claude` on PATH,
    # then fall back to the native installer location under the user profile.
    [string]$ClaudePath = '',
    # Total time for the whole run, Codex plus any Claude fallback. Keep it under the
    # scheduled task's one-hour execution limit.
    [ValidateRange(1, 180)]
    [int]$TimeoutMinutes = 55,
    # Most of the budget Codex may use before the run gives up on it and falls back.
    [ValidateRange(1, 180)]
    [int]$CodexTimeoutMinutes = 35,
    [switch]$SkipCodex
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$utf8 = [System.Text.UTF8Encoding]::new($false)
$budget = [System.Diagnostics.Stopwatch]::StartNew()

$resolvedRoot = (Resolve-Path -LiteralPath $RepositoryRoot -ErrorAction Stop).Path
$setupStatePath = Join-Path $resolvedRoot '.local\setup-state.json'
try {
    $setupState = [System.IO.File]::ReadAllText($setupStatePath, [System.Text.Encoding]::UTF8) | ConvertFrom-Json -ErrorAction Stop
} catch {
    throw 'Private setup state is missing or invalid JSON.'
}
$transcriptFolderId = [string]$setupState.transcript_folder_id
$archiveFolderId = [string]$setupState.archive_folder_id
if ($transcriptFolderId -notmatch '\A[A-Za-z0-9_-]+\z' -or
    $archiveFolderId -notmatch '\A[A-Za-z0-9_-]+\z') {
    throw 'Configured private Drive folder references are missing or invalid.'
}

$promptPath = Join-Path $PSScriptRoot 'prompt.md'
if (-not (Test-Path -LiteralPath $promptPath -PathType Leaf)) {
    throw "Automation prompt not found at $promptPath"
}
$agentNotesPaths = @{
    codex  = Join-Path $PSScriptRoot 'agent-notes-codex.md'
    claude = Join-Path $PSScriptRoot 'agent-notes-claude.md'
}
foreach ($notesPath in $agentNotesPaths.Values) {
    if (-not (Test-Path -LiteralPath $notesPath -PathType Leaf)) {
        throw "Agent notes not found at $notesPath"
    }
}

$runId = [DateTime]::UtcNow.ToString('yyyyMMdd-HHmmssfffZ')
$runsRoot = Join-Path $resolvedRoot '.local\runs'
$runDirectory = Join-Path $runsRoot $runId
New-Item -ItemType Directory -Path $runDirectory -Force | Out-Null
$resultPath = Join-Path $runDirectory 'result.txt'
$agentPath = Join-Path $runDirectory 'agent.txt'

function New-AgentPrompt([string]$Agent) {
    $text = [System.IO.File]::ReadAllText($promptPath, [System.Text.Encoding]::UTF8)
    $notes = [System.IO.File]::ReadAllText($agentNotesPaths[$Agent], [System.Text.Encoding]::UTF8)
    $text = $text.Replace('{{AGENT_NOTES}}', $notes.TrimEnd())
    $text = $text.Replace('{{RUN_ID}}', $runId).Replace('{{RUN_DIR}}', $runDirectory)
    $text = $text.Replace('<run-id>', $runId).Replace('<run-dir>', $runDirectory)
    $text = $text.Replace('{{TRANSCRIPT_FOLDER_ID}}', $transcriptFolderId)
    $text = $text.Replace('{{ARCHIVE_FOLDER_ID}}', $archiveFolderId)
    foreach ($placeholder in @('{{AGENT_NOTES}}', '{{RUN_ID}}', '{{RUN_DIR}}', '<run-id>', '<run-dir>',
                               '{{TRANSCRIPT_FOLDER_ID}}', '{{ARCHIVE_FOLDER_ID}}')) {
        if ($text.Contains($placeholder)) {
            throw 'The automation prompt contains an unresolved private context placeholder.'
        }
    }
    return $text
}

function Get-RemainingMinutes {
    return [Math]::Max(0, $TimeoutMinutes - [int][Math]::Ceiling($budget.Elapsed.TotalMinutes))
}

# Runs one agent CLI with the prompt on stdin. Returns exit code, or $null on timeout.
function Invoke-AgentProcess {
    param(
        [string]$FileName,
        [string[]]$Arguments,
        [string]$PromptText,
        [int]$Minutes,
        [string]$StdoutPath,
        [string]$StderrPath
    )
    $startInfo = [System.Diagnostics.ProcessStartInfo]::new()
    $startInfo.FileName = $FileName
    $startInfo.WorkingDirectory = $resolvedRoot
    $startInfo.UseShellExecute = $false
    $startInfo.CreateNoWindow = $true
    $startInfo.RedirectStandardInput = $true
    $startInfo.RedirectStandardOutput = $true
    $startInfo.RedirectStandardError = $true
    $startInfo.StandardInputEncoding = $utf8
    $startInfo.StandardOutputEncoding = $utf8
    $startInfo.StandardErrorEncoding = $utf8
    foreach ($argument in $Arguments) { $startInfo.ArgumentList.Add($argument) }

    $process = [System.Diagnostics.Process]::new()
    $process.StartInfo = $startInfo
    try {
        if (-not $process.Start()) { throw "Could not start $FileName." }
        $stdoutTask = $process.StandardOutput.ReadToEndAsync()
        $stderrTask = $process.StandardError.ReadToEndAsync()
        $process.StandardInput.Write($PromptText)
        $process.StandardInput.Close()

        $timedOut = -not $process.WaitForExit($Minutes * 60 * 1000)
        if ($timedOut) {
            try { $process.Kill($true) } catch { }
            $process.WaitForExit()
        }
        [System.IO.File]::WriteAllText($StdoutPath, $stdoutTask.GetAwaiter().GetResult(), $utf8)
        [System.IO.File]::WriteAllText($StderrPath, $stderrTask.GetAwaiter().GetResult(), $utf8)
        if ($timedOut) { return $null }
        return $process.ExitCode
    } finally {
        $process.Dispose()
    }
}

function Test-ResultWritten {
    if (-not (Test-Path -LiteralPath $resultPath -PathType Leaf)) { return $false }
    return ([System.IO.File]::ReadAllText($resultPath, $utf8).Trim().Length -gt 0)
}

function Resolve-ClaudePath {
    if ($ClaudePath) { return (Resolve-Path -LiteralPath $ClaudePath -ErrorAction Stop).Path }
    $command = Get-Command claude -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($command) { return $command.Source }
    $native = Join-Path $env:USERPROFILE '.local\bin\claude.exe'
    if (Test-Path -LiteralPath $native -PathType Leaf) { return $native }
    return $null
}

# 1. Codex, the primary agent.
$codexReason = $null
if ($SkipCodex) {
    $codexReason = 'skipped'
} elseif (-not (Test-Path -LiteralPath $CodexPath -PathType Leaf)) {
    $codexReason = 'codex_not_found'
} else {
    $codexEvents = Join-Path $runDirectory 'codex.jsonl'
    $codexMinutes = [Math]::Min($CodexTimeoutMinutes, (Get-RemainingMinutes))
    $exitCode = Invoke-AgentProcess -FileName (Resolve-Path -LiteralPath $CodexPath).Path `
        -Arguments @('exec', '--approve-for-me', '--cd', $resolvedRoot, '--json', '--output-last-message', $resultPath, '-') `
        -PromptText (New-AgentPrompt 'codex') -Minutes $codexMinutes `
        -StdoutPath $codexEvents -StderrPath (Join-Path $runDirectory 'codex.stderr.log')

    # A usage-limit or sign-in failure ends the turn with "turn.failed" and no final message,
    # sometimes with exit code 0, so check the result file and the event log too.
    $turnFailed = (Test-Path -LiteralPath $codexEvents) -and
        ([System.IO.File]::ReadAllText($codexEvents, $utf8) -match '"type"\s*:\s*"turn\.failed"')
    if ($null -eq $exitCode) { $codexReason = 'codex_timeout' }
    elseif ($exitCode -ne 0) { $codexReason = "codex_exit_$exitCode" }
    elseif ($turnFailed) { $codexReason = 'codex_turn_failed' }
    elseif (-not (Test-ResultWritten)) { $codexReason = 'codex_no_result' }
}

if ($null -eq $codexReason) {
    [System.IO.File]::WriteAllText($agentPath, 'codex', $utf8)
    Write-Output "run_id=$runId agent=codex status=complete result=$resultPath"
    return
}

# 2. Claude Code fallback. The prompt is idempotent: it re-lists Drive before uploading and
# honors dispatch-attempt markers, so it is safe after a Codex run that stopped part way.
$claude = Resolve-ClaudePath
if (-not $claude) {
    throw "Codex failed ($codexReason) and the Claude Code CLI was not found; see .local\runs\$runId."
}
$claudeMinutes = Get-RemainingMinutes
if ($claudeMinutes -lt 5) {
    throw "Codex failed ($codexReason) with too little time left for the Claude fallback; see .local\runs\$runId."
}
if (Test-Path -LiteralPath $resultPath) { Remove-Item -LiteralPath $resultPath -Force }

$claudeOutput = Join-Path $runDirectory 'claude.json'
$exitCode = Invoke-AgentProcess -FileName $claude `
    -Arguments @('-p', '--permission-mode', 'auto', '--output-format', 'json') `
    -PromptText (New-AgentPrompt 'claude') -Minutes $claudeMinutes `
    -StdoutPath $claudeOutput -StderrPath (Join-Path $runDirectory 'claude.stderr.log')

if ($null -eq $exitCode) {
    throw "Codex failed ($codexReason) and Claude timed out after $claudeMinutes minutes; see .local\runs\$runId."
}
try {
    $claudeResult = [System.IO.File]::ReadAllText($claudeOutput, $utf8) | ConvertFrom-Json -ErrorAction Stop
} catch {
    throw "Codex failed ($codexReason) and Claude returned no readable result (exit $exitCode); see .local\runs\$runId."
}
$finalText = [string]$claudeResult.result
if ($exitCode -ne 0 -or $claudeResult.is_error -or -not $finalText.Trim()) {
    throw "Codex failed ($codexReason) and Claude failed (exit $exitCode); see .local\runs\$runId."
}
[System.IO.File]::WriteAllText($resultPath, $finalText.Trim(), $utf8)
[System.IO.File]::WriteAllText($agentPath, "claude (codex: $codexReason)", $utf8)
Write-Output "run_id=$runId agent=claude codex=$codexReason status=complete result=$resultPath"
