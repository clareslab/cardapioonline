param(
  [ValidateSet('admin-only', 'complete')]
  [string]$Phase = 'complete',
  [string]$PublicBaseRef
)

$ErrorActionPreference = 'Stop'
$repo = 'clareslab/cardapioonline'
$workflow = 'pages.yml'
$stateFile = Join-Path $PSScriptRoot '.publish-base-ref'
$initialPublicBase = 'b4009b852cfc1bb184dad72dbce5b149a8c9e367'

function Invoke-Git([string[]]$Arguments) {
  $result = & git -C $PSScriptRoot @Arguments
  if ($LASTEXITCODE -ne 0) { throw "Falha no Git: git $($Arguments -join ' ')" }
  return ($result | Out-String).Trim()
}

if ((Invoke-Git @('branch', '--show-current')) -ne 'main') {
  throw 'Mude para a branch main antes de publicar.'
}

Invoke-Git @('fetch', '--quiet', 'origin', 'main') | Out-Null
$gitStatus = Invoke-Git @('status', '--porcelain')
$dirtyPaths = @($gitStatus -split '\r?\n' | Where-Object { $_ } | ForEach-Object { $_.Substring(3) })
$allowedHelperChanges = @('.gitignore', 'publicar.ps1')
$unexpectedChanges = @($dirtyPaths | Where-Object { $_ -notin $allowedHelperChanges })
if ($unexpectedChanges.Count -gt 0) {
  throw 'Há alterações locais. Faça commit e push antes de publicar.'
}

$commit = Invoke-Git @('rev-parse', 'HEAD')
$remoteCommit = Invoke-Git @('rev-parse', 'origin/main')
if ($commit -ne $remoteCommit) {
  throw 'A branch main local não está igual à main do GitHub. Envie os commits antes de publicar.'
}

if (-not $PublicBaseRef) {
  if (Test-Path -LiteralPath $stateFile) {
    $PublicBaseRef = (Get-Content -LiteralPath $stateFile -Raw).Trim()
  } else {
    $PublicBaseRef = $initialPublicBase
  }
}
if ($PublicBaseRef -notmatch '^[0-9a-fA-F]{40}$') {
  throw 'PublicBaseRef deve ser um SHA completo de commit (40 caracteres hexadecimais).'
}

$credentialLines = @('protocol=https', 'host=github.com', '') | & git credential fill
if ($LASTEXITCODE -ne 0) { throw 'Não foi possível obter a autenticação do GitHub. Configure o Git Credential Manager.' }
$passwordLine = $credentialLines | Where-Object { $_ -like 'password=*' } | Select-Object -First 1
if (-not $passwordLine) { throw 'Não encontrei credenciais do GitHub no Git Credential Manager.' }
$token = $passwordLine.Substring('password='.Length)
$headers = @{
  Authorization = "Bearer $token"
  Accept = 'application/vnd.github+json'
  'X-GitHub-Api-Version' = '2022-11-28'
}

$api = "https://api.github.com/repos/$repo/actions"
$startedAt = [DateTime]::UtcNow
$body = @{
  ref = 'main'
  inputs = @{ phase = $Phase; public_base_ref = $PublicBaseRef }
} | ConvertTo-Json -Depth 4

Invoke-RestMethod -Uri "$api/workflows/$workflow/dispatches" -Headers $headers -Method Post -Body $body -ContentType 'application/json' | Out-Null
Write-Host "Publicação iniciada para $commit ($Phase). Acompanhando o workflow..."

$run = $null
$deadline = [DateTime]::UtcNow.AddMinutes(45)
while ([DateTime]::UtcNow -lt $deadline) {
  $runs = Invoke-RestMethod -Uri "$api/runs?branch=main&event=workflow_dispatch&per_page=20" -Headers $headers
  $run = $runs.workflow_runs | Where-Object {
    $_.path -eq ".github/workflows/$workflow" -and
    $_.head_sha -eq $commit -and
    [DateTime]::Parse($_.created_at).ToUniversalTime() -ge $startedAt.AddMinutes(-1)
  } | Select-Object -First 1

  if ($run) {
    $run = Invoke-RestMethod -Uri "$api/runs/$($run.id)" -Headers $headers
    if ($run.status -eq 'completed') { break }
  }
  Start-Sleep -Seconds 5
}

if (-not $run -or $run.status -ne 'completed') {
  throw 'Não consegui confirmar o fim do workflow em 45 minutos.'
}
if ($run.conclusion -ne 'success') {
  throw "A publicação falhou: $($run.html_url)"
}

if ($Phase -eq 'complete') {
  Set-Content -LiteralPath $stateFile -Value $commit -NoNewline
}
Write-Host "Publicação concluída: $($run.html_url)"
