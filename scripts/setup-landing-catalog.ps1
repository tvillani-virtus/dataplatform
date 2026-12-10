<#
.SYNOPSIS
  Creates the managed catalog for Zerobus Ingest target tables with the
  Databricks CLI:
    - external location el_landing_<env>    (the "zerobus" container in the
                                             landing storage account
                                             stlanding<env><location>, created
                                             by Terraform: platform module)
    - catalog           virtus_landing_<env> managed: all its tables live in
                                             the landing account, none in the
                                             data lake
    - grants: Databricks Administrators group gets ALL PRIVILEGES on both;
              Data Engineers group gets ALL PRIVILEGES on the catalog (they
              create the Zerobus target tables, grant the ingest service
              principal access to them and build the pipelines that copy the
              data into the lakehouse). Nobody gets direct file access to the
              container.

.DESCRIPTION
  Why a separate account and a managed catalog: Zerobus Ingest only writes to
  managed tables and can't write to storage secured through a private
  endpoint, so its tables can't live in the data lake without opening the
  lake's firewall.

  Each Zerobus feed then needs (done per feed, not by this script):
    - the target table, created before the producer connects
    - its ingest service principal granted USE CATALOG, USE SCHEMA, SELECT
      and MODIFY on that table only

  Needs setup-unity-catalog.ps1 to have run first (it reuses that script's
  storage credential sc_lakehouse_<env>: the access connector, which has
  access to both storage accounts).

  -NameSuffix: same value as for setup-unity-catalog.ps1 (e.g. _new). It only
  changes which storage credential is used (sc_lakehouse_dev_new). The landing
  names are new, so they never need a suffix: that avoids renaming Zerobus
  target tables later, which would break the producers.

  Safe to re-run: existing objects are left as they are; grants are added
  (never removed). Stops if an existing external location or catalog points at
  a different storage account. Sign-in works the same way as
  setup-unity-catalog.ps1.

.EXAMPLE
  .\scripts\setup-landing-catalog.ps1 -Environment dev -NameSuffix _new
  .\scripts\setup-landing-catalog.ps1 -Environment test -WhatIf
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter(Mandatory)] [ValidateSet('dev', 'test', 'prod')] [string] $Environment,
    [string] $TokenFile, # optional: without it, your az login is used
    [ValidatePattern('^(_[a-z0-9]+)?$')] [string] $NameSuffix = '', # credential only, e.g. _new
    [string] $Container = 'zerobus',
    [string] $AdminGroup,
    [string] $EngineersGroup
)

$ErrorActionPreference = 'Stop'
$envLabel = @{ dev = 'Development'; test = 'Test'; prod = 'Production' }[$Environment]
if (-not $AdminGroup)     { $AdminGroup     = "Data Platform ($envLabel) - Databricks Administrators" }
if (-not $EngineersGroup) { $EngineersGroup = "Data Platform ($envLabel) - Data Engineers" }

$repoRoot = Split-Path $PSScriptRoot -Parent
$tfDir    = Join-Path $repoRoot "envs/$Environment"
$workDir  = Join-Path ([IO.Path]::GetTempPath()) "landing-setup-$([guid]::NewGuid())"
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
    $workspaceUrl   = $tf.databricks_workspace_url.value
    $landingAccount = $tf.landing_storage_account_name.value
    if (-not ($workspaceUrl -and $landingAccount)) { throw 'Missing Terraform outputs; run terraform init/apply in envs/<env> first.' }

    $credentialName = "sc_lakehouse_$Environment$NameSuffix"
    $locationName   = "el_landing_$Environment"
    $catalogName    = if ($Environment -eq 'prod') { 'virtus_landing' } else { "virtus_landing_$Environment" } # unique across the shared metastore; plain in prod
    $containerUrl   = "abfss://$Container@$landingAccount.dfs.core.windows.net/"
    Write-Host "Workspace:         $workspaceUrl"
    Write-Host "External location: $locationName -> $containerUrl"
    Write-Host "Catalog:           $catalogName (managed storage -> $containerUrl)"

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
            throw "$locationName already exists but points at $($location.url), not $containerUrl."
        }
        Write-Host 'Already exists - left unchanged.'
    }
    elseif ($PSCmdlet.ShouldProcess($locationName, "Create external location -> $containerUrl")) {
        $json = Write-JsonFile 'location.json' @{
            name            = $locationName
            url             = $containerUrl
            credential_name = $credentialName
            comment         = "$Container container in $landingAccount (managed storage of $catalogName only: Zerobus Ingest tables)."
        }
        Invoke-Dbx @('external-locations', 'create', '--json', $json) | Out-Null
        Write-Host 'Created (Databricks validated access to the container).'
    }

    Write-Step "Catalog $catalogName"
    $catalog = Invoke-Dbx @('catalogs', 'get', $catalogName) -AllowNotFound
    if ($catalog) {
        if ($catalog.storage_root.TrimEnd('/') -ne $containerUrl.TrimEnd('/')) {
            throw "$catalogName already exists but its managed storage is $($catalog.storage_root), not $containerUrl."
        }
        Write-Host "Already exists - left unchanged (managed storage: $($catalog.storage_root))."
    }
    elseif ($PSCmdlet.ShouldProcess($catalogName, "Create catalog with managed storage $containerUrl")) {
        $json = Write-JsonFile 'catalog.json' @{
            name         = $catalogName
            storage_root = $containerUrl
            comment      = "VIRTUS landing ($Environment): Zerobus Ingest target tables. Pipelines copy them on into the lakehouse."
        }
        Invoke-Dbx @('catalogs', 'create', '--json', $json) | Out-Null
        Write-Host 'Created.'
    }

    $grants = @(
        @{ type = 'external_location'; name = $locationName; principal = $AdminGroup;     privileges = @('ALL_PRIVILEGES') }
        @{ type = 'catalog';           name = $catalogName;  principal = $AdminGroup;     privileges = @('ALL_PRIVILEGES') }
        @{ type = 'catalog';           name = $catalogName;  principal = $EngineersGroup; privileges = @('ALL_PRIVILEGES') }
    )
    foreach ($g in $grants) {
        Write-Step "Grant $($g.privileges -join ', ') on $($g.type) $($g.name) to '$($g.principal)'"
        if (-not $PSCmdlet.ShouldProcess("$($g.type) $($g.name)", "Grant $($g.privileges -join ', ') to '$($g.principal)'")) { continue }
        $json = Write-JsonFile 'grant.json' @{ changes = @(@{ principal = $g.principal; add = $g.privileges }) }
        Invoke-Dbx @('grants', 'update', $g.type, $g.name, '--json', $json) | Out-Null
        Write-Host 'Done.'
    }

    if (Invoke-Dbx @('catalogs', 'get', $catalogName) -AllowNotFound) {
        Write-Step 'Effective permissions on the catalog'
        (Invoke-Dbx @('grants', 'get', 'catalog', $catalogName)).privilege_assignments |
            ForEach-Object { '{0,-60} {1}' -f $_.principal, ($_.privileges -join ', ') }
    }

    Write-Host "`nAll done." -ForegroundColor Green
}
finally {
    # Never leave the token behind in this session or on disk.
    Remove-Item Env:DATABRICKS_TOKEN, Env:DATABRICKS_AUTH_TYPE, Env:DATABRICKS_HOST -ErrorAction SilentlyContinue -WhatIf:$false
    Remove-Item -Recurse -Force $workDir -ErrorAction SilentlyContinue -WhatIf:$false
}
