# Session agent for the win-mcp outbound session bridge.
#
# Runs INSIDE a bounded windows-latest job. It initiates every connection
# outbound to the Mac broker (no inbound SSH/RDP):
#   1. Mint a GitHub OIDC token (audience win-mcp-broker) and join the
#      pre-registered session. The broker verifies the OIDC signature,
#      repository, workflow, and run binding, then issues a short-lived
#      per-session token. No long-lived secret exists on the runner.
#   2. Poll for queued commands (exec / file_read / file_write /
#      screenshot / agent_run / finish), execute them sequentially in
#      the workspace, and post bounded results back.
#   3. Exit on explicit finish, broker idle/hard deadlines, or errors.
#      The job then ends and GitHub reclaims the ephemeral runner.
#
# File access is confined to the workspace root. Paths traversing into
# .git or matching credential-like names (.env, *token*, *secret*,
# *.pem, *.key, id_rsa*) are refused. Child processes do not inherit
# the OIDC request token variables.
param(
  [string]$BrokerBase = $env:BROKER_BASE,
  [string]$Workspace = $PWD.Path,
  [string]$SummaryPath = (Join-Path $PWD 'summary-session.json')
)
$ErrorActionPreference = 'Stop'
if (-not $BrokerBase) { $BrokerBase = 'https://lume-mac.tail813103.ts.net:10000' }
$BrokerBase = $BrokerBase.TrimEnd('/')
$script:SessionToken = $null
$script:Counts = @{ exec = 0; file_read = 0; file_write = 0; screenshot = 0; agent_run = 0; errors = 0 }
$script:StartedAt = [DateTimeOffset]::UtcNow
$script:JoinInfo = $null
$WsFull = [IO.Path]::GetFullPath($Workspace)

function Write-Summary([string]$Reason) {
  $s = @{
    reason = $Reason
    started_utc = $script:StartedAt.ToString('o')
    finished_utc = [DateTimeOffset]::UtcNow.ToString('o')
    hostname = $env:COMPUTERNAME
    workspace = $Workspace
    counts = $script:Counts
    session_id = if ($script:JoinInfo) { $script:JoinInfo.session_id } else { $null }
    run_id = $env:GITHUB_RUN_ID
  }
  $s | ConvertTo-Json -Depth 5 | Out-File -Encoding utf8 $SummaryPath
  "summary written: $SummaryPath ($Reason)"
}

function Get-OidcToken {
  $url = "${env:ACTIONS_ID_TOKEN_REQUEST_URL}&audience=win-mcp-broker"
  $r = Invoke-RestMethod -Uri $url -Headers @{ Authorization = "Bearer $env:ACTIONS_ID_TOKEN_REQUEST_TOKEN" } -Method Get -TimeoutSec 30
  return $r.value
}

function Invoke-Broker([string]$Method, [string]$Path, $Body = $null, [int]$TimeoutSec = 30) {
  $uri = "$BrokerBase$Path"
  $headers = @{}
  if ($script:SessionToken) { $headers['Authorization'] = "Bearer $script:SessionToken" }
  if ($Body -ne $null) {
    $json = $Body | ConvertTo-Json -Depth 6 -Compress
    return Invoke-RestMethod -Uri $uri -Method $Method -Headers $headers -ContentType 'application/json' -Body $json -TimeoutSec $TimeoutSec
  }
  return Invoke-RestMethod -Uri $uri -Method $Method -Headers $headers -TimeoutSec $TimeoutSec
}

function Resolve-WorkspacePath([string]$Path) {
  if ([IO.Path]::IsPathRooted($Path)) { throw "absolute paths are not allowed: $Path" }
  $full = [IO.Path]::GetFullPath((Join-Path $WsFull $Path))
  $prefix = $WsFull.TrimEnd('\') + '\'
  if (-not ($full -eq $WsFull -or $full.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase))) {
    throw "path escapes workspace: $Path"
  }
  $segments = $full.Substring($WsFull.Length) -split '[\\/]+' | Where-Object { $_ }
  foreach ($seg in $segments) {
    if ($seg -eq '.git') { throw "refusing .git paths: $Path" }
    if ($seg -match '^(?i)(\.env|.*token.*|.*secret.*|.*credential.*|id_rsa.*|.*\.pem|.*\.key)$') {
      throw "refusing credential-like path: $Path"
    }
  }
  return $full
}

function Get-TailText([string]$File, [int]$MaxChars = 65536) {
  if (-not (Test-Path $File)) { return '' }
  $t = Get-Content $File -Raw -ErrorAction SilentlyContinue
  if ($null -eq $t) { return '' }
  if ($t.Length -gt $MaxChars) { return $t.Substring($t.Length - $MaxChars) }
  return $t
}

function Invoke-BoundedProcess([string]$Exe, [string[]]$ArgList, [int]$TimeoutS, [string]$Tag) {
  # Scrub OIDC request credentials from the child environment.
  $saved = @{}
  foreach ($n in @('ACTIONS_ID_TOKEN_REQUEST_TOKEN', 'ACTIONS_ID_TOKEN_REQUEST_URL')) {
    $saved[$n] = [Environment]::GetEnvironmentVariable($n)
    Remove-Item "Env:$n" -ErrorAction SilentlyContinue
  }
  try {
    $outFile = Join-Path $env:RUNNER_TEMP "sess-$Tag-out.txt"
    $errFile = Join-Path $env:RUNNER_TEMP "sess-$Tag-err.txt"
    $p = Start-Process -FilePath $Exe -ArgumentList $ArgList -WorkingDirectory $WsFull `
      -RedirectStandardOutput $outFile -RedirectStandardError $errFile -PassThru -WindowStyle Hidden -NoNewWindow
    $exited = $p.WaitForExit($TimeoutS * 1000)
    if (-not $exited) {
      & taskkill.exe /PID $p.Id /T /F 2>$null | Out-Null
      try { $p.WaitForExit(5000) | Out-Null } catch {}
      return @{ status = 'timeout'; exit_code = -1; stdout_tail = (Get-TailText $outFile); stderr_tail = (Get-TailText $errFile) }
    }
    $code = 0
    try { $code = $p.ExitCode } catch { $code = -1 }
    return @{ status = 'ok'; exit_code = $code; stdout_tail = (Get-TailText $outFile); stderr_tail = (Get-TailText $errFile) }
  } finally {
    foreach ($n in $saved.Keys) {
      if ($null -ne $saved[$n]) { [Environment]::SetEnvironmentVariable($n, $saved[$n]) }
    }
  }
}

function Invoke-ExecCommand($Cmd) {
  $script:Counts.exec++
  $timeoutS = [int]($Cmd.timeout_s ?? 120)
  if ($timeoutS -lt 1 -or $timeoutS -gt 300) { throw "timeout_s out of range (1..300): $timeoutS" }
  $scriptFile = Join-Path $env:RUNNER_TEMP "sess-cmd-$($Cmd.id).ps1"
  ($Cmd.command | Out-String) | Out-File -Encoding utf8 $scriptFile
  $r = Invoke-BoundedProcess 'pwsh.exe' @('-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', $scriptFile) $timeoutS "cmd-$($Cmd.id)"
  Remove-Item $scriptFile -ErrorAction SilentlyContinue
  return @{ command_id = $Cmd.id; status = $r.status; exit_code = $r.exit_code; stdout_tail = $r.stdout_tail; stderr_tail = $r.stderr_tail }
}

function Invoke-FileRead($Cmd) {
  $script:Counts.file_read++
  $full = Resolve-WorkspacePath $Cmd.path
  if (-not (Test-Path $full -PathType Leaf)) { throw "file not found: $($Cmd.path)" }
  $bytes = [IO.File]::ReadAllBytes($full)
  if ($bytes.Length -gt 524288) { throw "file too large (max 512KB): $($Cmd.path) has $($bytes.Length) bytes" }
  return @{
    command_id = $Cmd.id; status = 'ok'; exit_code = 0
    content_b64 = [Convert]::ToBase64String($bytes)
    bytes = $bytes.Length
    sha256 = (Get-FileHash $full -Algorithm SHA256).Hash.ToLower()
  }
}

function Invoke-FileWrite($Cmd) {
  $script:Counts.file_write++
  $full = Resolve-WorkspacePath $Cmd.path
  $bytes = [Convert]::FromBase64String($Cmd.content_b64)
  if ($bytes.Length -gt 524288) { throw "content too large (max 512KB): $($bytes.Length) bytes" }
  $parent = Split-Path $full
  if ($parent -and -not (Test-Path $parent)) { New-Item -ItemType Directory -Force $parent | Out-Null }
  [IO.File]::WriteAllBytes($full, $bytes)
  return @{
    command_id = $Cmd.id; status = 'ok'; exit_code = 0
    bytes = $bytes.Length
    sha256 = (Get-FileHash $full -Algorithm SHA256).Hash.ToLower()
  }
}

function Invoke-Screenshot($Cmd) {
  $script:Counts.screenshot++
  Add-Type -AssemblyName System.Windows.Forms, System.Drawing
  [System.Windows.Forms.Cursor]::Position = New-Object System.Drawing.Point(5, 5)
  Start-Sleep -Seconds 1
  $bounds = [System.Windows.Forms.Screen]::PrimaryScreen.Bounds
  $bmp = New-Object System.Drawing.Bitmap($bounds.Width, $bounds.Height)
  $gfx = [System.Drawing.Graphics]::FromImage($bmp)
  $gfx.CopyFromScreen($bounds.Location, [System.Drawing.Point]::Empty, $bounds.Size)
  $ms = New-Object IO.MemoryStream
  $bmp.Save($ms, [System.Drawing.Imaging.ImageFormat]::Png)
  $bytes = $ms.ToArray()
  if ($bytes.Length -gt 2097152) { throw "screenshot too large: $($bytes.Length) bytes" }
  return @{
    command_id = $Cmd.id; status = 'ok'; exit_code = 0
    content_b64 = [Convert]::ToBase64String($bytes)
    bytes = $bytes.Length
    width = $bounds.Width; height = $bounds.Height
  }
}

function Invoke-AgentRun($Cmd) {
  $script:Counts.agent_run++
  $agent = [string]($Cmd.agent ?? 'opencode')
  if ($agent -ne 'opencode') { throw "unsupported agent on runner: $agent (only opencode is installed by the session workflow)" }
  $exe = $null
  $exeFile = Join-Path $WsFull 'opencode-exe.txt'
  if (Test-Path $exeFile) { $exe = (Get-Content $exeFile | Select-Object -First 1).Trim() }
  if (-not $exe -or -not (Test-Path $exe)) {
    $found = Get-Command opencode.exe -ErrorAction SilentlyContinue
    if ($found) { $exe = $found.Source }
  }
  if (-not $exe) { throw "opencode.exe not installed in this session (start session with agent=opencode)" }
  $model = [string]($Cmd.model ?? '')
  if (-not $model) { $model = 'opencode/deepseek-v4.1-flash-free' }
  $timeoutS = [int]($Cmd.timeout_s ?? 300)
  if ($timeoutS -lt 1 -or $timeoutS -gt 600) { throw "timeout_s out of range (1..600): $timeoutS" }
  # Task travels as a single argv message from the broker payload; the
  # broker validated length and rejected credential patterns. It is
  # never interpolated into a script file.
  $r = Invoke-BoundedProcess $exe @('run', '--archived', '-m', $model, [string]$Cmd.task) $timeoutS "agent-$($Cmd.id)"
  return @{ command_id = $Cmd.id; status = $r.status; exit_code = $r.exit_code; stdout_tail = $r.stdout_tail; stderr_tail = $r.stderr_tail; model = $model }
}

function Post-Result($Result) {
  try { Invoke-Broker 'POST' '/win-session/result' $Result | Out-Null }
  catch { "warning: result post failed for $($Result.command_id): $($_.Exception.Message)" }
}

# --- Join -------------------------------------------------------------------
$exitReason = 'error'
try {
  $oidc = Get-OidcToken
  $joinBody = @{ oidc_token = $oidc; run_id = $env:GITHUB_RUN_ID }
  # First call carries no session token yet.
  $script:SessionToken = $null
  $script:JoinInfo = Invoke-Broker 'POST' '/win-session/join' $joinBody 30
  $script:SessionToken = $script:JoinInfo.session_token
  "joined session=$($script:JoinInfo.session_id) idle_timeout_s=$($script:JoinInfo.idle_timeout_s) hard_deadline_epoch=$($script:JoinInfo.hard_deadline_epoch_s)"
  $idleTimeoutS = [int]$script:JoinInfo.idle_timeout_s
  $hardDeadline = [int64]$script:JoinInfo.hard_deadline_epoch_s
  $lastCommandDoneAt = [DateTimeOffset]::UtcNow
  $consecutivePollErrors = 0
  $exitReason = 'hard-deadline'

  while ([DateTimeOffset]::UtcNow.ToUnixTimeSeconds() -lt $hardDeadline) {
    try {
      $poll = Invoke-Broker 'GET' '/win-session/poll' $null 30
      $consecutivePollErrors = 0
      if ($poll.should_exit) {
        $exitReason = "broker-exit:$($poll.reason)"
        break
      }
      # Adopt broker-refreshed deadlines if present.
      if ($poll.idle_timeout_s) { $idleTimeoutS = [int]$poll.idle_timeout_s }
      if ($poll.hard_deadline_epoch_s) { $hardDeadline = [int64]$poll.hard_deadline_epoch_s }
      $commands = @($poll.commands)
      if ($commands.Count -eq 0) {
        $idleFor = ([DateTimeOffset]::UtcNow - $lastCommandDoneAt).TotalSeconds
        if ($idleFor -gt $idleTimeoutS) { $exitReason = 'idle-timeout'; break }
        Start-Sleep -Seconds 2
        continue
      }
      foreach ($cmd in $commands) {
        $type = [string]$cmd.type
        if ($type -eq 'finish') {
          Post-Result @{ command_id = $cmd.id; status = 'ok'; exit_code = 0; stdout_tail = 'session finished by caller'; stderr_tail = '' }
          $exitReason = 'finished-by-caller'
          break
        }
        try {
          $result = switch ($type) {
            'exec' { Invoke-ExecCommand $cmd }
            'file_read' { Invoke-FileRead $cmd }
            'file_write' { Invoke-FileWrite $cmd }
            'screenshot' { Invoke-Screenshot $cmd }
            'agent_run' { Invoke-AgentRun $cmd }
            default { throw "unknown command type: $type" }
          }
          $exitCode = $result.exit_code
          if ($result.status -eq 'ok' -and $null -ne $exitCode -and [int]$exitCode -ne 0 -and $type -eq 'exec') {
            # Nonzero exit is a legitimate exec outcome, reported as-is;
            # only agent failures surface as error status below via broker.
          }
        } catch {
          $script:Counts.errors++
          $result = @{ command_id = $cmd.id; status = 'error'; exit_code = -1; stdout_tail = ''; stderr_tail = ''; error = "$type failed: $($_.Exception.Message)" }
        }
        Post-Result $result
        $lastCommandDoneAt = [DateTimeOffset]::UtcNow
        if ($exitReason -eq 'finished-by-caller') { break }
      }
      if ($exitReason -eq 'finished-by-caller') { break }
    } catch {
      $consecutivePollErrors++
      "poll error ($consecutivePollErrors consecutive): $($_.Exception.Message)"
      $statusCode = $null
      try { $statusCode = [int]$_.Exception.Response.StatusCode } catch {}
      if ($statusCode -eq 401 -or $statusCode -eq 404) {
        $exitReason = "broker-rejected-session ($statusCode)"
        break
      }
      if ($consecutivePollErrors -ge 5) { $exitReason = 'poll-errors-exhausted'; break }
      Start-Sleep -Seconds 3
    }
  }
} catch {
  $script:Counts.errors++
  $exitReason = "fatal: $($_.Exception.Message)"
  "session agent fatal: $($_.Exception.Message)"
} finally {
  Write-Summary $exitReason
}
"session agent exiting: $exitReason"


