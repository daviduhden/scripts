#requires -Version 5.1
# Exercise the shared CLI and service contract without running an updater.
# See the LICENSE file at the top of the project tree for copyright and license details.
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$source = Get-Content -Raw (Join-Path $PSScriptRoot '../update-ai-clis.ps1')
$tokens = $null
$errors = $null
$ast = [Management.Automation.Language.Parser]::ParseInput($source, [ref]$tokens, [ref]$errors)
if ($errors.Count) { throw 'Updater syntax errors' }
foreach ($line in $source.Split("`n")) {
    if ($line -match '^\$script:StableAgents') { . ([scriptblock]::Create($line)) }
}
foreach ($definition in $ast.FindAll({ param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] }, $false)) {
    . ([scriptblock]::Create($definition.Extent.Text))
}

function Invoke-ServiceFixture {
    $global:LASTEXITCODE = 0
    switch ($args -join ' ') {
        'service status' {
            if ($script:Running -eq 'stopped') { return 'stopped' }
            return 'http://localhost:1234'
        }
        'debug paths' {
            $registration = @{ url = 'http://localhost:1234'; version = $script:Running }
            Set-Content -LiteralPath (Join-Path $root 'service.json') -Value ($registration | ConvertTo-Json)
            return "state      $root"
        }
        'service restart' {
            $script:Changes++
            $script:Running = $case.After
        }
        'app-server daemon version' {
            return (@{ appServerVersion = $script:Running; managedCodexVersion = $script:Running } | ConvertTo-Json)
        }
        'app-server daemon update --from-cli --yes' {
            $script:Changes++
            return (@{ status = 'updated'; installedVersion = '2.0.0'; runningVersion = $case.After } | ConvertTo-Json)
        }
        default { throw "Unexpected command: $args" }
    }
}

$Target = @()
$root = New-CliDownloadDirectory
try {
    foreach ($path in @('relative', 'C:relative', '\relative')) {
        if (Test-OpenCodeStatePath $path) { throw "Accepted relative state path: $path" }
    }
    if ([IO.Path]::DirectorySeparatorChar -eq '\') {
        foreach ($path in @('C:\local state', '\\server\share\state')) {
            if (-not (Test-OpenCodeStatePath $path)) { throw "Rejected absolute state path: $path" }
        }
    }
    $cases = Import-Csv -LiteralPath (Join-Path $PSScriptRoot '../../tests/fixtures/ai-cli-contract.csv')
    foreach ($case in $cases) {
        $Agent = $case.Selectors.Split(' ')
        $Check = $case.Check -eq '1'
        $script:Running = $case.Running
        $script:Changes = 0
        $status = 0
        try { $selected = @(Get-SelectedCli) }
        catch {
            if ($_.Exception.Message -notlike 'Unknown agent or invalid selection:*') { throw }
            $status = 2
        }
        if ($status -eq 0) {
            try {
                foreach ($name in $selected) {
                    switch ($name) {
                        'opencode' { Sync-OpenCodeService 'Invoke-ServiceFixture' '2.0.0' }
                        'codex' { Invoke-CodexDaemonUpdate 'Invoke-ServiceFixture' '2.0.0' }
                        default { throw "Unexpected selection: $name" }
                    }
                }
            }
            catch {
                if ($_.Exception.Message -notlike '*failed version verification*') { throw }
                $status = 1
            }
        }
        if ($status -ne [int]$case.Exit -or $script:Changes -ne [int]$case.Changes) {
            throw "Unexpected service result for $case (status $status, changes $script:Changes)"
        }
    }
    Write-Output 'PASS: offline agent selector and service contract'
}
finally {
    Remove-Item -LiteralPath $root -Recurse -Force
}
