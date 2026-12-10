# Generates agent/Resources/engine.ps1 and apps.json from the hpctech-installer repo.
# The engine is the $script:EngineSource scriptblock of Install-Apps.ps1, found with
# the real PowerShell parser, so the installer stays the single source of truth.
param(
    [Parameter(Mandatory)] [string]$Installer,   # path to Install-Apps.ps1
    [Parameter(Mandatory)] [string]$Catalog,     # path to apps.json
    [Parameter(Mandatory)] [string]$OutDir
)
$ErrorActionPreference = 'Stop'
$tokens = $null; $errors = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile((Resolve-Path $Installer), [ref]$tokens, [ref]$errors)
if ($errors) { throw "Install-Apps.ps1 has parse errors: $($errors | Out-String)" }

$assign = $ast.Find({ param($n)
    $n -is [System.Management.Automation.Language.AssignmentStatementAst] -and $n.Left.Extent.Text -eq '$script:EngineSource'
}, $true)
if (-not $assign) { throw 'EngineSource not found in Install-Apps.ps1' }
$sb = $assign.Right.Find({ param($n) $n -is [System.Management.Automation.Language.ScriptBlockExpressionAst] }, $true)
$text = $sb.ScriptBlock.Extent.Text
$text = $text.Substring(1, $text.Length - 2)    # strip { }

$header = "# GENERATED from hpctech-installer/Install-Apps.ps1 (EngineSource). Do not edit.`r`n"
New-Item -ItemType Directory -Force -Path $OutDir | Out-Null
[IO.File]::WriteAllText((Join-Path $OutDir 'engine.ps1'), $header + $text, (New-Object Text.UTF8Encoding $false))
Copy-Item -LiteralPath $Catalog -Destination (Join-Path $OutDir 'apps.json') -Force

# Parse-check the generated engine and the agent's job script
foreach ($f in @((Join-Path $OutDir 'engine.ps1'), (Join-Path $OutDir 'jobs.ps1'))) {
    [void][System.Management.Automation.Language.Parser]::ParseFile((Resolve-Path $f), [ref]$tokens, [ref]$errors)
    if ($errors) { throw "$f has parse errors: $($errors | Out-String)" }
}
$null = ConvertFrom-Json (Get-Content -Raw -LiteralPath $Catalog)
Write-Host "engine.ps1: $($text.Length) chars, apps.json copied, parse OK"
