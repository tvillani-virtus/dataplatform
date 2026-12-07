<#
.SYNOPSIS
  Turns on the inference table (full request/response logging) for a Unity
  Gateway model service, e.g. system.ai.claude-opus-5-5, with the Databricks CLI.

.DESCRIPTION
  An inference table is a gateway setting on the model service, not a table you
  create yourself: Databricks creates <prefix>_payload in the target schema and
  writes to it.

  Who can run it (Databricks CLI help for ai-gateway update-model-service):
    - owner of the model service or MANAGE on it. system.ai services are owned
      by a Databricks system user, so in practice: a metastore admin grants
      MANAGE first (this script does that with -GrantManageTo);
    - USE_CATALOG / USE_SCHEMA on the model service's catalog and schema;
    - CREATE_TABLE (plus USE_CATALOG / USE_SCHEMA) on the target schema.

  Safe to re-run. Sign-in: your az login (default) or a PAT file, as in the
  other setup scripts.

.EXAMPLE
  .\scripts\setup-inference-table.ps1 -Environment dev -GrantManageTo 'adm-tommaso.villani@virtusdatacentres.onmicrosoft.com'
  .\scripts\setup-inference-table.ps1 -Environment dev -Disable
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)] [ValidateSet('dev', 'test', 'prod')] [string] $Environment,
    [string] $ModelService = 'system.ai.claude-opus-5-5',
    [string] $CatalogName,  # default: virtus_ai_service (dev), virtus_ai_service_<env> (test/prod)
    [string] $SchemaName = 'agents',
    [string] $TablePrefix,  # default: model service name with - replaced by _
    [string] $GrantManageTo, # optional: user/group to get MANAGE on the model service first (needs metastore admin)
    [string] $TokenFile,
    [ValidatePattern('^(_[a-z0-9]+)?$')] [string] $NameSuffix = '', # same as setup-ai-catalog.ps1, e.g. _new
    [switch] $Disable
)

$ErrorActionPreference = 'Stop'
if (-not $CatalogName) { $CatalogName = $(if ($Environment -eq 'dev') { 'virtus_ai_service' } else { "virtus_ai_service_$Environment" }) + $NameSuffix }
if (-not $TablePrefix) { $TablePrefix = ($ModelService.Split('.')[-1]) -replace '-', '_' }
$resourceName = "model-services/$ModelService"

$repoRoot = Split-Path $PSScriptRoot -Parent
$tfDir    = Join-Path $repoRoot "envs/$Environment"
$workDir  = Join-Path ([IO.Path]::GetTempPath()) "inference-setup-$([guid]::NewGuid())"
New-Item -ItemType Directory -Path $workDir | Out-Null

function Write-Step($msg) { Write-Host "`n=== $msg" -ForegroundColor Cyan }

function Invoke-Dbx {
    param([string[]] $Arguments)
    $errFile = Join-Path $workDir 'stderr.txt'
    $out = & databricks @Arguments -o json 2>$errFile
    if ($LASTEXITCODE -ne 0) {
        $text = ($out | Out-String) + (Get-Content -Raw -Path $errFile -ErrorAction SilentlyContinue)
        throw "databricks $($Arguments[0..1] -join ' ') failed:`n$text"
    }
    if ($out) { return ($out | Out-String | ConvertFrom-Json) }
}

function Write-JsonFile($name, $object) {
    $path = Join-Path $workDir $name
    $object | ConvertTo-Json -Depth 10 | Set-Content -Path $path -Encoding utf8
    return "@$path"
}

try {
    Write-Step "Reading Terraform outputs for $Environment"
    $workspaceUrl = (terraform "-chdir=$tfDir" output -json | ConvertFrom-Json).databricks_workspace_url.value
    if (-not $workspaceUrl) { throw 'Missing Terraform output databricks_workspace_url.' }

    $env:DATABRICKS_HOST = $workspaceUrl
    if ($TokenFile) {
        if (-not (Test-Path $TokenFile)) { throw "Token file not found: $TokenFile" }
        $env:DATABRICKS_TOKEN     = (Get-Content -Raw -Path $TokenFile).Trim()
        $env:DATABRICKS_AUTH_TYPE = 'pat'
    }
    else {
        Remove-Item Env:DATABRICKS_TOKEN -ErrorAction SilentlyContinue
        $env:DATABRICKS_AUTH_TYPE = 'azure-cli'
    }
    Write-Host "Signed in to $workspaceUrl as $((Invoke-Dbx @('current-user', 'me')).userName)"

    if ($GrantManageTo) {
        Write-Step "Grant MANAGE on $ModelService to '$GrantManageTo'"
        $json = Write-JsonFile 'grant.json' @{ changes = @(@{ principal = $GrantManageTo; add = @('MANAGE') }) }
        Invoke-Dbx @('grants', 'update', 'model_service', $ModelService, '--json', $json) | Out-Null
        Write-Host 'Done.'
    }

    Write-Step "Current settings of $ModelService"
    $svc = Invoke-Dbx @('ai-gateway', 'get-model-service', $resourceName)
    if ($svc.config.inference_table) { $svc.config.inference_table | Format-List } else { Write-Host 'No inference table configured.' }

    $state = if ($Disable) { 'Disabling' } else { 'Enabling' }
    Write-Step "$state inference table -> $CatalogName.$SchemaName.${TablePrefix}_payload"
    $json = Write-JsonFile 'update.json' @{
        config = @{
            inference_table = @{
                enabled           = (-not $Disable)
                catalog_name      = $CatalogName
                schema_name       = $SchemaName
                table_name_prefix = $TablePrefix
            }
        }
    }
    Invoke-Dbx @('ai-gateway', 'update-model-service', $resourceName, 'config.inference_table',
                 '--etag', $svc.etag, '--json', $json) | Out-Null

    Write-Step 'Settings after the update'
    (Invoke-Dbx @('ai-gateway', 'get-model-service', $resourceName)).config.inference_table | Format-List

    Write-Host "`nAll done. The table appears after the first request is logged (can take up to an hour)." -ForegroundColor Green
}
finally {
    Remove-Item Env:DATABRICKS_TOKEN, Env:DATABRICKS_AUTH_TYPE, Env:DATABRICKS_HOST -ErrorAction SilentlyContinue
    Remove-Item -Recurse -Force $workDir -ErrorAction SilentlyContinue
}
