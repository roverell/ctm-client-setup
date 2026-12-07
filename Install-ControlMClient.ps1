#Requires -RunAsAdministrator
<#
.SYNOPSIS
  Install Control-M Workload Automation client (EM) with Java if missing.

.NOTES
  ASCII-only console output for Windows PowerShell 5.1 compatibility.
  Sources:
  - https://kmartau.atlassian.net/wiki/spaces/CDO/pages/57245776/Control-M+BMC
  - https://kmartau.atlassian.net/wiki/spaces/CDO/pages/78250017/Getting+started+with+Control-M
  - https://kmartau.atlassian.net/wiki/spaces/ITPC/pages/4003758162/Oracle+Java+JRE+1.8+-+Change+process+and+app+deployment
  - https://kmartau.atlassian.net/wiki/spaces/ITPC/pages/3745611785/Application+Setup+Procedure+SCCM
#>

$ErrorActionPreference = 'Stop'
$ScriptVersion = '2026-03-23-v11'
$Host.UI.RawUI.WindowTitle = "Control-M client setup $ScriptVersion"

function Write-Step {
  param([string]$Tag, [string]$Message, [ConsoleColor]$Color = 'Cyan')
  Write-Host ''
  Write-Host ('[{0}]  {1}' -f $Tag, $Message) -ForegroundColor $Color
}

function Write-Ok([string]$Message) {
  Write-Host ('  [OK]  {0}' -f $Message) -ForegroundColor Green
}

function Write-Info([string]$Message) {
  Write-Host ('  [..]  {0}' -f $Message) -ForegroundColor Gray
}

function Write-WarnLine([string]$Message) {
  Write-Host ('  [!]  {0}' -f $Message) -ForegroundColor Yellow
}

function Write-Fail([string]$Message) {
  Write-Host ('  [X]  {0}' -f $Message) -ForegroundColor Red
}

function Write-RewriteLine {
  param([string]$Text)
  try {
    $width = [Math]::Max(20, $Host.UI.RawUI.WindowSize.Width - 1)
  }
  catch {
    $width = 100
  }
  $safe = if ($Text.Length -ge $width) { $Text.Substring(0, $width - 1) } else { $Text }
  $pad = ' ' * [Math]::Max(0, $width - $safe.Length)
  Write-Host ("`r$safe$pad") -NoNewline
}

function Write-ProgressBarLine {
  param(
    [string]$Label,
    [double]$Percent,
    [string]$Detail = ''
  )
  $pct = [Math]::Max(0, [Math]::Min(100, [int][Math]::Round($Percent)))
  $width = 24
  $filled = [int][Math]::Round(($pct / 100.0) * $width)
  $bar = ('#' * $filled) + ('-' * ($width - $filled))
  $suffix = if ($Detail) { "  $Detail" } else { '' }
  Write-RewriteLine ('  >> {0} [{1}] {2,3}%{3}' -f $Label, $bar, $pct, $suffix)
  if ($pct -ge 100) {
    Write-Host ''
  }
}

function Get-FileCountFast {
  param([string]$Root)
  if (-not (Test-Path -LiteralPath $Root)) { return 0 }
  $n = 0
  foreach ($null in [System.IO.Directory]::EnumerateFiles($Root, '*', [System.IO.SearchOption]::AllDirectories)) {
    $n++
  }
  return $n
}

function Copy-TreeWithProgress {
  param(
    [Parameter(Mandatory)][string]$Source,
    [Parameter(Mandatory)][string]$Destination,
    [string]$Label = 'Copying'
  )

  if (Test-Path -LiteralPath $Destination) {
    Remove-Item -LiteralPath $Destination -Recurse -Force
  }
  New-Item -ItemType Directory -Path $Destination -Force | Out-Null

  Write-Info ("{0}: scanning source..." -f $Label)
  $totalFiles = Get-FileCountFast -Root $Source
  if ($totalFiles -lt 1) { $totalFiles = 1 }
  Write-Info ("{0}: {1} files - robocopy /MT:16" -f $Label, $totalFiles)

  $sw = [System.Diagnostics.Stopwatch]::StartNew()

  # Single ArgumentList string keeps quoted UNC paths with spaces intact
  $argLine = '"{0}" "{1}" /E /MT:16 /R:1 /W:1 /NFL /NDL /NP /NJH /NJS' -f $Source, $Destination
  $p = Start-Process -FilePath 'robocopy.exe' -ArgumentList $argLine -PassThru -WindowStyle Hidden

  while (-not $p.HasExited) {
    $done = Get-FileCountFast -Root $Destination
    $pct = [Math]::Min(99.0, (100.0 * $done / $totalFiles))
    $secs = [int]$sw.Elapsed.TotalSeconds
    Write-ProgressBarLine -Label $Label -Percent $pct -Detail ('{0}/{1} files  {2}s' -f $done, $totalFiles, $secs)
    Start-Sleep -Milliseconds 400
  }

  $code = $p.ExitCode
  # robocopy: 0-7 = success with varying copy stats
  if ($code -ge 8) {
    Write-Host ''
    throw ("{0} failed (robocopy exit {1})" -f $Label, $code)
  }

  $secs = [Math]::Max(1, [int]$sw.Elapsed.TotalSeconds)
  $final = Get-FileCountFast -Root $Destination
  Write-ProgressBarLine -Label $Label -Percent 100 -Detail ('{0}/{1} files  {2}s' -f $final, $totalFiles, $secs)
}

function Wait-ProcessWithPulse {
  param(
    [Parameter(Mandatory)][System.Diagnostics.Process]$Process,
    [string]$Label = 'Working'
  )
  $frames = @('|', '/', '-', '\')
  $i = 0
  $sw = [System.Diagnostics.Stopwatch]::StartNew()
  while (-not $Process.HasExited) {
    $frame = $frames[$i % $frames.Count]
    $elapsed = [int]$sw.Elapsed.TotalSeconds
    Write-RewriteLine ('  ({0}) {1}  ({2} sec)' -f $frame, $Label, $elapsed)
    Start-Sleep -Milliseconds 120
    $i++
  }
  Write-Host ''
  return $Process.ExitCode
}

Write-Host ''
Write-Host '=== Control-M Workload Automation client setup ===' -ForegroundColor Magenta
Write-Host ('    script {0}' -f $ScriptVersion) -ForegroundColor DarkGray
if ($MyInvocation.MyCommand.Path) {
  Write-Host ('    {0}' -f $MyInvocation.MyCommand.Path) -ForegroundColor DarkGray
}

$pkgs = '\\syscifs\pkgsource$\AboveStore\Client'

function Update-SessionPath {
  $env:Path = [Environment]::GetEnvironmentVariable('Path', 'Machine') + ';' +
              [Environment]::GetEnvironmentVariable('Path', 'User')
}

function Get-JavaVersionText {
  param([Parameter(Mandatory)][string]$JavaExe)
  $prev = $ErrorActionPreference
  $ErrorActionPreference = 'Continue'
  try {
    return ((& $JavaExe -version 2>&1 | ForEach-Object { "$_" }) -join "`n")
  }
  finally {
    $ErrorActionPreference = $prev
  }
}

function Test-RealJavaExe {
  param([Parameter(Mandatory)][string]$JavaExe)
  if (-not (Test-Path -LiteralPath $JavaExe)) { return $false }
  if ($JavaExe -match '\\Common Files\\Oracle\\Java\\') { return $false }
  $v = Get-JavaVersionText -JavaExe $JavaExe
  return [bool]($v -match 'version "(1\.8|11|17|21)\.')
}

function Test-Java64Bit {
  param([Parameter(Mandatory)][string]$JavaExe)
  $v = Get-JavaVersionText -JavaExe $JavaExe
  return [bool]($v -match '64-Bit')
}

function Find-JavaHome64 {
  $roots = @(
    (Join-Path $env:ProgramFiles 'Java'),
    (Join-Path $env:ProgramFiles 'Oracle'),
    (Join-Path $env:ProgramFiles 'Eclipse Adoptium'),
    (Join-Path $env:ProgramFiles 'Microsoft'),
    (Join-Path $env:ProgramFiles 'Amazon Corretto')
  )

  $dirs = foreach ($root in $roots) {
    if (Test-Path -LiteralPath $root) {
      Get-ChildItem -LiteralPath $root -Directory -ErrorAction SilentlyContinue
    }
  }

  foreach ($dir in ($dirs | Sort-Object {
        if ($_.Name -match 'jre1\.8|jdk1\.8') { 0 }
        elseif ($_.Name -match 'jre|jdk') { 1 }
        else { 2 }
      }, Name -Descending)) {
    $javaExe = Join-Path $dir.FullName 'bin\java.exe'
    if (-not (Test-RealJavaExe $javaExe)) { continue }
    if (Test-Java64Bit $javaExe) { return $dir.FullName }
  }

  return $null
}

function Format-InstallOutcome {
  param([Nullable[int]]$Code, [string]$What)
  if ($null -eq $Code) {
    Write-Info "$What finished (no status reported)."
    return
  }
  switch ($Code) {
    0     { Write-Ok "$What completed." }
    3010  { Write-WarnLine "$What completed - reboot recommended later." }
    1641  { Write-WarnLine "$What completed - reboot was initiated." }
    -1    { Write-WarnLine "$What did not report success (often already installed). Checking disk..." }
    default { Write-WarnLine "$What finished with status $Code. Checking disk..." }
  }
}

function Find-VendorJreX64Installer {
  param([Parameter(Mandatory)][string]$Root)
  Get-ChildItem -LiteralPath $Root -Recurse -File -ErrorAction SilentlyContinue |
    Where-Object {
      $_.Extension -eq '.exe' -and
      $_.Name -notmatch 'Deploy-Application|Uninstall|uninstall' -and
      (
        $_.Name -match 'windows-x64' -or
        $_.Name -match 'x64\.exe$' -or
        $_.Name -match 'jre-8u\d+-windows-x64'
      )
    } |
    Select-Object -First 1
}

function Install-OracleJre18 {
  Write-Step 'JAVA' '64-bit Java not detected - installing Oracle JRE 1.8'

  $jre = Get-ChildItem $pkgs -Directory -Filter '*Oracle*JRE*1.8*' |
    Sort-Object Name -Descending |
    Select-Object -First 1
  if (-not $jre) {
    Write-Fail "Could not find an Oracle JRE 1.8 package under $pkgs"
    exit 1
  }
  Write-Info "Package: $($jre.FullName)"

  $localJre = Join-Path $env:TEMP 'Oracle-JRE-1.8'
  Copy-TreeWithProgress -Source $jre.FullName -Destination $localJre -Label 'Java package'
  Write-Ok "Staged at $localJre"

  $vendor = Find-VendorJreX64Installer -Root $localJre
  if ($vendor) {
    Write-Info "Silent install: $($vendor.Name)"
    $args = @(
      'INSTALL_SILENT=1'
      'AUTO_UPDATE=0'
      'SPONSORS=0'
      'REBOOT=0'
      'NOSTARTMENU=0'
      'WEB_JAVA=1'
      'WEB_ANALYTICS=0'
    )
    $p = Start-Process -FilePath $vendor.FullName -ArgumentList $args -PassThru
    $code = Wait-ProcessWithPulse -Process $p -Label 'Installing Oracle JRE x64'
    Format-InstallOutcome -Code $code -What 'Oracle JRE x64'
    Update-SessionPath
    Start-Sleep -Seconds 2
    if (Find-JavaHome64) { return }
  }
  else {
    Write-WarnLine 'No Oracle x64 installer found in the package.'
  }

  $deploy = Get-ChildItem -LiteralPath $localJre -Recurse -Filter 'Deploy-Application.exe' |
    Select-Object -First 1
  if ($deploy) {
    Write-Info 'Trying workplace package installer...'
    $p = Start-Process -FilePath $deploy.FullName `
      -WorkingDirectory $deploy.DirectoryName `
      -ArgumentList @('Install', '-DeployMode', 'Silent') `
      -PassThru
    $code = Wait-ProcessWithPulse -Process $p -Label 'Deploy-Application (Java)'
    Format-InstallOutcome -Code $code -What 'Workplace Java package'
    Update-SessionPath
    Start-Sleep -Seconds 3
  }
}

function Show-JavaProbe {
  Write-Info 'java.exe search:'
  foreach ($p in @(
      (Join-Path $env:ProgramFiles 'Java'),
      (Join-Path ${env:ProgramFiles(x86)} 'Java'),
      (Join-Path ${env:ProgramFiles(x86)} 'Common Files\Oracle\Java')
    )) {
    if (-not (Test-Path -LiteralPath $p)) {
      Write-Host ('     - missing  {0}' -f $p) -ForegroundColor DarkGray
      continue
    }
    $found = @(Get-ChildItem -LiteralPath $p -Recurse -Filter 'java.exe' -ErrorAction SilentlyContinue |
      Select-Object -First 10 -ExpandProperty FullName)
    if ($found.Count -eq 0) {
      Write-Host ('     - empty    {0}' -f $p) -ForegroundColor DarkGray
    }
    else {
      $found | ForEach-Object { Write-Host ('     - {0}' -f $_) -ForegroundColor DarkGray }
    }
  }
}

# --- main ---
Write-Step 'CHECK' 'Checking for 64-bit Java'
Update-SessionPath
$javaHome = Find-JavaHome64
if ($javaHome) {
  Write-Ok "Found $javaHome"
}
else {
  Write-WarnLine 'Not found yet'
  Install-OracleJre18
  $javaHome = Find-JavaHome64
}

if (-not $javaHome) {
  Show-JavaProbe
  Write-Host ''
  Write-Fail 'Could not detect a working 64-bit Java under "C:\Program Files\Java".'
  Write-Info 'Install "Oracle Java Runtime Environment 1.8" from Software Center, then confirm:'
  Write-Host '     & "C:\Program Files\Java\jre1.8.0_431\bin\java.exe" -version' -ForegroundColor DarkGray
  Write-Info 'You should see "64-Bit", then re-run this script.'
  exit 1
}

if ($javaHome -match 'Common Files\\Oracle\\Java') {
  Write-Fail "Refusing Oracle PATH shim: $javaHome"
  exit 1
}

$javaBin = Join-Path $javaHome 'bin'
$javaExe = Join-Path $javaBin 'java.exe'
if (-not (Test-RealJavaExe $javaExe)) {
  Show-JavaProbe
  Write-Fail "Found $javaHome but could not run $javaExe"
  exit 1
}
if (-not (Test-Java64Bit $javaExe)) {
  Write-Fail "Java at $javaHome is 32-bit - Control-M needs 64-bit"
  exit 1
}

$env:Path = "$javaBin;$env:Path"
$env:JAVA_HOME = $javaHome
Write-Ok "JAVA_HOME=$javaHome"
Get-JavaVersionText -JavaExe $javaExe | ForEach-Object {
  foreach ($line in ($_ -split "`n")) {
    if ($line.Trim()) { Write-Host ('     {0}' -f $line.Trim()) -ForegroundColor DarkGray }
  }
}

Write-Step 'COPY' 'Staging Control-M client installer'
$src = Join-Path $pkgs 'Bmc Software Control M Enterprise Manager 9.0.21.200\Files'
$dst = Join-Path $env:TEMP 'ctm-em'
Write-Info "From: $src"
Write-Info "To:   $dst"
Copy-TreeWithProgress -Source $src -Destination $dst -Label 'Control-M files'
Write-Ok 'Installer staged'

Write-Step 'SETUP' 'Launching Control-M setup'
Write-Host @'
  When the wizard asks for config / EM host, enter:  CTM-TEST
  Connection test may fail - continue anyway
  Step 2/13 is slow - wait it out

  After install, add Environments (login -> Environment):
    Kmart Test  -> ctmem-test.core.kmtltd.net.au : 8443
    Kmart Prod  -> ctmem-prod.core.kmtltd.net.au : 8443
    Target Test -> ctm-test.tnet.internal       : 8443
    Target Prod -> ctm-prod.tnet.internal       : 8443
'@ -ForegroundColor Gray

$setupBat = Join-Path $dst 'setup.bat'
$setup = Join-Path $dst 'setup.exe'
if (Test-Path -LiteralPath $setupBat) {
  Write-Info 'Starting setup.bat (passing JAVA_HOME)...'
  & $setupBat '-BMC_INST_JAVA_HOME' $javaHome
}
else {
  Write-Info 'Starting setup.exe...'
  & $setup
}

Write-Host ''
Write-Ok 'Setup process launched - finish the wizard, then add your environments.'
Write-Host ''
