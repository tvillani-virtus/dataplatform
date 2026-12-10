<#
.SYNOPSIS
  Creates the managed catalog for AI services (model services, AI functions,
  inference tables) with the Databricks CLI:
    - external location el_ai_<env>   (the "ai-service" container of the AI
                                       storage account staiservice<env><location>
                                       when Terraform created one (envs/<env>
                                       ai_storage_enabled, prod), otherwise of the
                                       data lake)
    - catalog   virtus_ai_service      (prod) / virtus_ai_service_<env> (dev; no AI catalog in test)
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
  (never removed). Stops if an existing external location or catalog points at
  a different storage account (usually a missing -NameSuffix). Sign-in works
  the same way as setup-unity-catalog.ps1.

  -NameSuffix: same value as for setup-unity-catalog.ps1 (e.g. _new while the
  old dev platform still owns the plain names). Added to the credential it
  uses, the external location and the default catalog name.

.EXAMPLE
  .\scripts\setup-ai-catalog.ps1 -Environment prod   # prod only: models are served from prod
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter(Mandatory)] [ValidateSet('dev', 'test', 'prod')] [string] $Environment,
    [string] $CatalogName, # default: virtus_ai_service (prod), virtus_ai_service_<env> (dev/test)
    [string] $TokenFile, # optional: without it, your az login is used
    [ValidatePattern('^(_[a-z0-9]+)?$')] [string] $NameSuffix = '', # e.g. _new
    [string] $Container = 'ai-service',
    [string] $SchemaName = 'agents', # inference tables (setup-inference-table.ps1)
    [string] $AdminGroup,
    [string] $EngineersGroup
)

$ErrorActionPreference = 'Stop'
$envLabel = @{ dev = 'Development'; test = 'Test'; prod = 'Production' }[$Environment]
# Catalog names are unique across the whole metastore, which test and prod share with dev.
if (-not $CatalogName) { $CatalogName = $(if ($Environment -eq 'prod') { 'virtus_ai_service' } else { "virtus_ai_service_$Environment" }) + $NameSuffix }
if (-not $AdminGroup)     { $AdminGroup     = "Data Platform ($envLabel) - Databricks Administrators" }
if (-not $EngineersGroup) { $EngineersGroup = "Data Platform ($envLabel) - Data Engineers" }

$repoRoot = Split-Path $PSScriptRoot -Parent
$tfDir    = Join-Path $repoRoot "envs/$Environment"
$workDir  = Join-Path ([IO.Path]::GetTempPath()) "ai-setup-$([guid]::NewGuid())"
New-Item -ItemType Directory -Path $workDir -WhatIf:$false | Out-Null

function Write-Step($msg) { Write-Host "`n=== $msg" -ForegroundColor Cyan }

function Invoke-Dbx {
    param([string[]] $Arguments, [switch] $AllowNotFound)
    $WhatIfPreference = $false # internal temp files and CLI reads are never "what if"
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
    $object | ConvertTo-Json -Depth 10 | Set-Content -Path $path -Encoding utf8 -WhatIf:$false
    return "@$path"
}

try {
    Write-Step "Reading Terraform outputs for $Environment"
    $tf = terraform "-chdir=$tfDir" output -json | ConvertFrom-Json
    $workspaceUrl = $tf.databricks_workspace_url.value
    # The AI storage account if there is one (the gateway writes the inference
    # tables from Databricks' own service, which can't get through the data
    # lake's Deny firewall), otherwise the data lake.
    $lakeAccount  = if ($tf.ai_storage_account_name.value) { $tf.ai_storage_account_name.value } else { $tf.lake_storage_account_name.value }
    if (-not ($workspaceUrl -and $lakeAccount)) { throw 'Missing Terraform outputs; run terraform init/apply in envs/<env> first.' }

    $credentialName = "sc_lakehouse_$Environment$NameSuffix"
    $locationName   = "el_ai_$Environment$NameSuffix"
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
        Remove-Item Env:DATABRICKS_TOKEN -ErrorAction SilentlyContinue -WhatIf:$false
        $env:DATABRICKS_AUTH_TYPE = 'azure-cli'
    }
    $me = Invoke-Dbx @('current-user', 'me')
    Write-Host "Signed in to Databricks as $($me.userName)"

    if (-not (Invoke-Dbx @('storage-credentials', 'get', $credentialName) -AllowNotFound)) {
        if (-not $WhatIfPreference) { throw "Storage credential $credentialName not found; run setup-unity-catalog.ps1 first." }
        Write-Warning "Storage credential $credentialName doesn't exist yet (setup-unity-catalog.ps1 creates it)."
    }

    Write-Step "External location $locationName"
    $location = Invoke-Dbx @('external-locations', 'get', $locationName) -AllowNotFound
    if ($location) {
        if ($location.url.TrimEnd('/') -ne $containerUrl.TrimEnd('/')) {
            throw "$locationName already exists but points at $($location.url), not $containerUrl. Wrong -NameSuffix?"
        }
        Write-Host 'Already exists - left unchanged.'
    }
    elseif ($PSCmdlet.ShouldProcess($locationName, "Create external location -> $containerUrl")) {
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
        if ($catalog.storage_root.TrimEnd('/') -ne $containerUrl.TrimEnd('/')) {
            throw "$CatalogName already exists but its managed storage is $($catalog.storage_root), not $containerUrl. Wrong -NameSuffix?"
        }
        Write-Host "Already exists - left unchanged (managed storage: $($catalog.storage_root))."
    }
    elseif ($PSCmdlet.ShouldProcess($CatalogName, "Create catalog with managed storage $containerUrl")) {
        $json = Write-JsonFile 'catalog.json' @{
            name         = $CatalogName
            storage_root = $containerUrl
            comment      = "VIRTUS AI services ($Environment): model services, AI functions and their logs."
        }
        Invoke-Dbx @('catalogs', 'create', '--json', $json) | Out-Null
        Write-Host 'Created.'
    }

    # Schema the Unity Gateway inference tables go in (setup-inference-table.ps1).
    Write-Step "Schema $CatalogName.$SchemaName"
    if (Invoke-Dbx @('schemas', 'get', "$CatalogName.$SchemaName") -AllowNotFound) { Write-Host 'Already exists - left unchanged.' }
    elseif ($PSCmdlet.ShouldProcess("$CatalogName.$SchemaName", 'Create schema')) {
        Invoke-Dbx @('schemas', 'create', $SchemaName, $CatalogName, '--comment', "Unity Gateway inference tables ($Environment).") | Out-Null
        Write-Host 'Created.'
    }

    $grants = @(
        @{ type = 'external_location'; name = $locationName; principal = $AdminGroup;     privileges = @('ALL_PRIVILEGES') }
        @{ type = 'catalog';           name = $CatalogName;  principal = $AdminGroup;     privileges = @('ALL_PRIVILEGES') }
        @{ type = 'catalog';           name = $CatalogName;  principal = $EngineersGroup; privileges = @('USE_CATALOG', 'USE_SCHEMA', 'EXECUTE', 'SELECT') }
    )
    foreach ($g in $grants) {
        Write-Step "Grant $($g.privileges -join ', ') on $($g.type) $($g.name) to '$($g.principal)'"
        if (-not $PSCmdlet.ShouldProcess("$($g.type) $($g.name)", "Grant $($g.privileges -join ', ') to '$($g.principal)'")) { continue }
        $json = Write-JsonFile 'grant.json' @{ changes = @(@{ principal = $g.principal; add = $g.privileges }) }
        Invoke-Dbx @('grants', 'update', $g.type, $g.name, '--json', $json) | Out-Null
        Write-Host 'Done.'
    }

    if (Invoke-Dbx @('catalogs', 'get', $CatalogName) -AllowNotFound) {
        Write-Step 'Effective permissions on the catalog'
        (Invoke-Dbx @('grants', 'get', 'catalog', $CatalogName)).privilege_assignments |
            ForEach-Object { '{0,-60} {1}' -f $_.principal, ($_.privileges -join ', ') }
    }

    Write-Host "`nAll done." -ForegroundColor Green
}
finally {
    Remove-Item Env:DATABRICKS_TOKEN, Env:DATABRICKS_AUTH_TYPE, Env:DATABRICKS_HOST -ErrorAction SilentlyContinue -WhatIf:$false
    Remove-Item -Recurse -Force $workDir -ErrorAction SilentlyContinue -WhatIf:$false
}
