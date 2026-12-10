<#
.SYNOPSIS
  Creates the Unity Catalog objects for one environment with the Databricks CLI:
    - storage credential  sc_lakehouse_<env>   (the environment's access connector)
    - external location   el_lakehouse_<env>   (lakehouse container in our data lake)
    - catalog             virtus_lakehouse_<env>
                          (managed tables, if any, go to the _managed/ folder, so
                          the rest of the container is free for external tables)
    - grants: Databricks Administrators group gets ALL PRIVILEGES on all three;
              Data Engineers group gets ALL PRIVILEGES on the catalog, plus
              CREATE EXTERNAL TABLE, READ FILES and WRITE FILES on the external
              location (so they can create external tables in any folder).

.DESCRIPTION
  Safe to re-run: objects that already exist are left as they are; grants are
  added (never removed). Stops if an existing credential, external location or
  catalog points at a different access connector or storage account (usually a
  missing -NameSuffix).

  -NameSuffix is added to all three names. Use _new while the old dev platform
  still owns the plain names in the shared metastore (sc_lakehouse_dev_new,
  el_lakehouse_dev_new, virtus_lakehouse_dev_new); rename them once the old
  platform is gone.

  Workspace URL, access connector and data lake name are read from the
  Terraform outputs of envs/<env>, so run `terraform init` there first.

  Sign-in: by default your `az login` is used (needs to be a workspace admin).
  Alternatively pass -TokenFile: the personal access token is read from the
  file and never printed. Delete the file (and revoke the token) afterwards.

  Why not Terraform: the Terraform Databricks provider is currently blocked on
  VIRTUS laptops by a Defender Attack Surface Reduction rule
  (01443614-cd74-433a-b99e-2ecdc07bfc25). Once IT allows it, these objects can
  be imported into Terraform.

.EXAMPLE
  .\scripts\setup-unity-catalog.ps1 -Environment dev -NameSuffix _new
  .\scripts\setup-unity-catalog.ps1 -Environment test
  .\scripts\setup-unity-catalog.ps1 -Environment test -TokenFile C:\temp\PAT.txt
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter(Mandatory)] [ValidateSet('dev', 'test', 'prod')] [string] $Environment,
    [string] $TokenFile, # optional: without it, your az login is used (no token needed)
    [ValidatePattern('^(_[a-z0-9]+)?$')] [string] $NameSuffix = '', # e.g. _new
    [string] $Container = 'lakehouse',
    [string] $ManagedFolder = '_managed',
    [string] $AdminGroup,
    [string] $EngineersGroup
)

$ErrorActionPreference = 'Stop'
$envLabel = @{ dev = 'Development'; test = 'Test'; prod = 'Production' }[$Environment]
if (-not $AdminGroup)     { $AdminGroup     = "Data Platform ($envLabel) - Databricks Administrators" }
if (-not $EngineersGroup) { $EngineersGroup = "Data Platform ($envLabel) - Data Engineers" }

$repoRoot = Split-Path $PSScriptRoot -Parent
$tfDir    = Join-Path $repoRoot "envs/$Environment"
$workDir  = Join-Path ([IO.Path]::GetTempPath()) "uc-setup-$([guid]::NewGuid())"
New-Item -ItemType Directory -Path $workDir -WhatIf:$false | Out-Null

function Write-Step($msg) { Write-Host "`n=== $msg" -ForegroundColor Cyan }

# Runs the Databricks CLI; returns parsed JSON, or $null if the object doesn't exist.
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
    # --- Settings from Terraform -------------------------------------------
    Write-Step "Reading Terraform outputs for $Environment"
    $tf = terraform "-chdir=$tfDir" output -json | ConvertFrom-Json
    $workspaceUrl      = $tf.databricks_workspace_url.value
    $accessConnectorId = $tf.access_connector_id.value
    $lakeAccount       = $tf.lake_storage_account_name.value
    if (-not ($workspaceUrl -and $accessConnectorId -and $lakeAccount)) { throw 'Missing Terraform outputs; run terraform init/apply in envs/<env> first.' }

    $credentialName = "sc_lakehouse_$Environment$NameSuffix"
    $locationName   = "el_lakehouse_$Environment$NameSuffix"
    # Catalog names are unique across the shared metastore: <base>_<env>, plain in prod.
    $catalogName    = $(if ($Environment -eq 'prod') { 'virtus_lakehouse' } else { "virtus_lakehouse_$Environment" }) + $NameSuffix
    $lakehouseUrl   = "abfss://$Container@$lakeAccount.dfs.core.windows.net/"
    $managedUrl     = "$lakehouseUrl$ManagedFolder/"

    Write-Host "Workspace:          $workspaceUrl"
    Write-Host "Storage credential: $credentialName"
    Write-Host "External location:  $locationName -> $lakehouseUrl"
    Write-Host "Catalog:            $catalogName (managed tables -> $managedUrl)"

    # --- Authentication (token never printed) ------------------------------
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

    # --- Storage credential -------------------------------------------------
    Write-Step "Storage credential $credentialName"
    $credential = Invoke-Dbx @('storage-credentials', 'get', $credentialName) -AllowNotFound
    if ($credential) {
        # Resource IDs are case-insensitive; so is -ne.
        if ($credential.azure_managed_identity.access_connector_id -ne $accessConnectorId) {
            throw "$credentialName already exists but uses access connector $($credential.azure_managed_identity.access_connector_id), not $accessConnectorId. Wrong -NameSuffix?"
        }
        Write-Host 'Already exists - left unchanged.'
    }
    elseif ($PSCmdlet.ShouldProcess($credentialName, "Create storage credential (access connector $accessConnectorId)")) {
        $json = Write-JsonFile 'credential.json' @{
            name                   = $credentialName
            comment                = "Access connector for the $Environment data lake."
            azure_managed_identity = @{ access_connector_id = $accessConnectorId }
        }
        Invoke-Dbx @('storage-credentials', 'create', '--json', $json) | Out-Null
        Write-Host 'Created.'
    }

    # --- External location --------------------------------------------------
    Write-Step "External location $locationName"
    $location = Invoke-Dbx @('external-locations', 'get', $locationName) -AllowNotFound
    if ($location) {
        if ($location.url.TrimEnd('/') -ne $lakehouseUrl.TrimEnd('/')) {
            throw "$locationName already exists but points at $($location.url), not $lakehouseUrl. Wrong -NameSuffix?"
        }
        Write-Host 'Already exists - left unchanged.'
    }
    elseif ($PSCmdlet.ShouldProcess($locationName, "Create external location -> $lakehouseUrl")) {
        $json = Write-JsonFile 'location.json' @{
            name            = $locationName
            url             = $lakehouseUrl
            credential_name = $credentialName
            comment         = "$Container container in $lakeAccount."
        }
        Invoke-Dbx @('external-locations', 'create', '--json', $json) | Out-Null
        Write-Host 'Created (Databricks validated access to the container).'
    }

    # --- Catalog -------------------------------------------------------------
    Write-Step "Catalog $catalogName"
    $catalog = Invoke-Dbx @('catalogs', 'get', $catalogName) -AllowNotFound
    if ($catalog) {
        if ($catalog.storage_root.TrimEnd('/') -ne $managedUrl.TrimEnd('/')) {
            throw "$catalogName already exists but its managed storage is $($catalog.storage_root), not $managedUrl. Wrong -NameSuffix?"
        }
        Write-Host 'Already exists - left unchanged.'
    }
    elseif ($PSCmdlet.ShouldProcess($catalogName, "Create catalog with managed storage $managedUrl")) {
        $json = Write-JsonFile 'catalog.json' @{
            name         = $catalogName
            storage_root = $managedUrl
            comment      = "VIRTUS lakehouse ($Environment)."
        }
        Invoke-Dbx @('catalogs', 'create', '--json', $json) | Out-Null
        Write-Host 'Created.'
    }

    # --- Grants (added, never removed) -------------------------------------
    $all = @('ALL_PRIVILEGES')
    $grants = @(
        @{ type = 'storage_credential'; name = $credentialName; principal = $AdminGroup;     privileges = $all }
        @{ type = 'external_location';  name = $locationName;   principal = $AdminGroup;     privileges = $all }
        @{ type = 'catalog';            name = $catalogName;    principal = $AdminGroup;     privileges = $all }
        @{ type = 'catalog';            name = $catalogName;    principal = $EngineersGroup; privileges = $all }
        @{ type = 'external_location';  name = $locationName;   principal = $EngineersGroup; privileges = @('CREATE_EXTERNAL_TABLE', 'READ_FILES', 'WRITE_FILES') }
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
