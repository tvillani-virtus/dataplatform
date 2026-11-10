<#
.SYNOPSIS
  Creates the managed catalog for AI services (model services, AI functions,
  inference tables) with the Databricks CLI:
    - external location el_ai_<env>   (the "ai-service" container in our data
                                       lake, created by Terraform: platform
                                       module, lake_containers)
    - catalog   virtus_ai_service      (dev) / virtus_ai_service_<env> (test, prod)
                                       managed: Databricks stores all its tables
                                       and volumes in ai-service; nothing goes
                                       to the lakehouse container.
    - grants: Databricks Administrators group gets ALL PRIVILEGES on both;
              Data Engineers group gets USE CATALOG, USE SCHEMA, EXECUTE and
              SELECT on the catalog (they can call AI services and read their
              logs, but not create or change services). Nobody else gets
              direct file access to the ai-service container.

.DESCRIPTION
  Needs setup-unity-catalog.ps1 to have run first (it reuses that script's
  storage credential sc_lakehouse_<env>, which is the access connector for the
  whole data lake).

  Safe to re-run: existing objects are left as they are; grants are added
  (never removed). Sign-in works the same way as setup-unity-catalog.ps1.

.EXAMPLE
  .\scripts\setup-ai-catalog.ps1 -Environment dev
  .\scripts\setup-ai-catalog.ps1 -Environment test
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)] [ValidateSet('dev', 'test', 'prod')] [string] $Environment,
    [string] $CatalogName, # default: virtus_ai_service (dev), virtus_ai_service_<env> (test/prod)
    [string] $TokenFile, # optional: without it, your az login is used
    [string] $Container = 'ai-service',
    [string] $AdminGroup,
    [string] $EngineersGroup
)

$ErrorActionPreference = 'Stop'
$envLabel = @{ dev = 'Development'; test = 'Test'; prod = 'Production' }[$Environment]
# Catalog names are unique across the whole metastore, which test and prod share with dev.
if (-not $CatalogName) { $CatalogName = if ($Environment -eq 'dev') { 'virtus_ai_service' } else { "virtus_ai_service_$Environment" } }
if (-not $AdminGroup)     { $AdminGroup     = "Data Platform ($envLabel) - Databricks Administrators" }
if (-not $EngineersGroup) { $EngineersGroup = "Data Platform ($envLabel) - Data Engineers" }

$repoRoot = Split-Path $PSScriptRoot -Parent
$tfDir    = Join-Path $repoRoot "envs/$Environment"
$workDir  = Join-Path ([IO.Path]::GetTempPath()) "ai-setup-$([guid]::NewGuid())"
New-Item -ItemType Directory -Path $workDir | Out-Null

function Write-Step($msg) { Write-Host "`n=== $msg" -ForegroundColor Cyan }

function Invoke-Dbx {
    param([string[]] $Arguments, [switch] $AllowNotFound)
    # stderr kept apart, so CLI notices/warnings can't break the JSON
    $errFile = Join-Path $workDir 'stderr.txt'
    $out = & databricks @Arguments -o json 2>$errFile
    if ($LASTEXITCODE -ne 0) {
        $text = ($out | Out-String) + (Get-Content -Raw -Path $errFile -ErrorAction SilentlyContinue)
        if ($AllowNotFound -and $text -match 'does not exist|NOT_FOUND|RESOURCE_DOES_NOT_EXIST') { return $null }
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
    $tf = terraform "-chdir=$tfDir" output -json | ConvertFrom-Json
    $workspaceUrl = $tf.databricks_workspace_url.value
    $lakeAccount  = $tf.lake_storage_account_name.value
    if (-not ($workspaceUrl -and $lakeAccount)) { throw 'Missing Terraform outputs; run terraform init/apply in envs/<env> first.' }

    $credentialName = "sc_lakehouse_$Environment"
    $locationName   = "el_ai_$Environment"
    $containerUrl   = "abfss://$Container@$lakeAccount.dfs.core.windows.net/"
    Write-Host "Workspace:         $workspaceUrl"
    Write-Host "External location: $locationName -> $containerUrl"
    Write-Host "Catalog:           $CatalogName (managed storage -> $containerUrl)"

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
    $me = Invoke-Dbx @('current-user', 'me')
    Write-Host "Signed in to Databricks as $($me.userName)"

    if (-not (Invoke-Dbx @('storage-credentials', 'get', $credentialName) -AllowNotFound)) {
        throw "Storage credential $credentialName not found; run setup-unity-catalog.ps1 first."
    }

    Write-Step "External location $locationName"
    if (Invoke-Dbx @('external-locations', 'get', $locationName) -AllowNotFound) {
        Write-Host 'Already exists - left unchanged.'
    }
    else {
        $json = Write-JsonFile 'location.json' @{
            name            = $locationName
            url             = $containerUrl
            credential_name = $credentialName
            comment         = "$Container container in $lakeAccount (managed storage of $CatalogName only)."
        }
        Invoke-Dbx @('external-locations', 'create', '--json', $json) | Out-Null
        Write-Host 'Created (Databricks validated access to the container).'
    }

    Write-Step "Catalog $CatalogName"
    $catalog = Invoke-Dbx @('catalogs', 'get', $CatalogName) -AllowNotFound
    if ($catalog) {
        Write-Host "Already exists - left unchanged (managed storage: $($catalog.storage_root))."
    }
    else {
        $json = Write-JsonFile 'catalog.json' @{
            name         = $CatalogName
            storage_root = $containerUrl
            comment      = "VIRTUS AI services ($Environment): model services, AI functions and their logs."
        }
        Invoke-Dbx @('catalogs', 'create', '--json', $json) | Out-Null
        Write-Host 'Created.'
    }

    $grants = @(
        @{ type = 'external_location'; name = $locationName; principal = $AdminGroup;     privileges = @('ALL_PRIVILEGES') }
        @{ type = 'catalog';           name = $CatalogName;  principal = $AdminGroup;     privileges = @('ALL_PRIVILEGES') }
        @{ type = 'catalog';           name = $CatalogName;  principal = $EngineersGroup; privileges = @('USE_CATALOG', 'USE_SCHEMA', 'EXECUTE', 'SELECT') }
    )
    foreach ($g in $grants) {
        Write-Step "Grant $($g.privileges -join ', ') on $($g.type) $($g.name) to '$($g.principal)'"
        $json = Write-JsonFile 'grant.json' @{ changes = @(@{ principal = $g.principal; add = $g.privileges }) }
        Invoke-Dbx @('grants', 'update', $g.type, $g.name, '--json', $json) | Out-Null
        Write-Host 'Done.'
    }

    Write-Step 'Effective permissions on the catalog'
    (Invoke-Dbx @('grants', 'get', 'catalog', $CatalogName)).privilege_assignments |
        ForEach-Object { '{0,-60} {1}' -f $_.principal, ($_.privileges -join ', ') }

    Write-Host "`nAll done." -ForegroundColor Green
}
finally {
    Remove-Item Env:DATABRICKS_TOKEN, Env:DATABRICKS_AUTH_TYPE, Env:DATABRICKS_HOST -ErrorAction SilentlyContinue
    Remove-Item -Recurse -Force $workDir -ErrorAction SilentlyContinue
}
