<#
.SYNOPSIS
  Gives a new environment's Databricks workspace its people and its own Unity
  Catalog objects, with the Databricks CLI:
    1. Workspace assignments (account level): the Databricks Administrators group
       as ADMIN, the Data Engineers group and the environment's service principal
       (sp-databricks-<env>-uksouth) as USER. Groups and service principal are
       added to the Databricks account first if they aren't there yet (linked to
       their Entra objects).
    2. Binds the environment's catalogs, external locations and storage
       credential to this workspace only (ISOLATED), so no other workspace on the
       shared metastore (e.g. dev seeing test) can use them.
    3. Sets the workspace's default catalog (virtus_lakehouse_<env>; virtus_lakehouse in prod).
    4. Creates the Key Vault-backed secret scope dbk_secret_scope on
       kv-central-<env>-uksouth: every secret added to the Key Vault is readable
       in Databricks straight away (dbutils.secrets.get("dbk_secret_scope", ...)).
       Secrets are managed in the Key Vault only (the scope is read-only from
       Databricks). Access: Data Engineers MANAGE, the service principal READ,
       plus whoever creates the scope. Needs: the AzureDatabricks app with Key
       Vault Secrets User on the vault (Terraform) and an Entra user sign-in.
    5. Prod only (by default): binds virtus_lakehouse and virtus_landing READ-ONLY to the dev and
       test workspaces and gives their Data Engineers groups and service
       principals USE CATALOG; -ReadOnlySchemas (<schema> = lakehouse,
       <catalog>.<schema> = either catalog) adds USE SCHEMA + SELECT on the
       schemas governance has cleared (restricted schemas get nothing). Nothing
       in dev/test can write to them. The network route is separate: dev/test
       Terraform remote_storage_accounts + their NCC rules.

.DESCRIPTION
  Run it after setup-unity-catalog.ps1 and setup-landing-catalog.ps1 (and
  setup-ai-catalog.ps1 in prod), straight away: until step 2 runs, the new
  catalogs are visible to every workspace on the metastore.

  Objects bound (only those that exist):
    catalogs            virtus_lakehouse_<env>, virtus_landing_<env>, virtus_ai_service_<env>
    external locations  el_lakehouse_<env>, el_landing_<env>, el_ai_<env>
    storage credential  sc_lakehouse_<env>
  Catalog names are <base>_<env>, plain in prod (virtus_lakehouse, virtus_landing,
  virtus_ai_service). There is no AI catalog in test; the dev one is
  virtus_ai_service_dev (renamed 10 Dec 2026). Models are served from prod only.

  The binding is added before the object is isolated, so we never lock
  ourselves out. Safe to re-run: anything already in place is left as it is.
  Run with -WhatIf first.

  Sign-in: your az login, which must be a Databricks account admin (step 1)
  and workspace admin + owner or metastore admin of the objects (steps 2-3).
  No token. Reads the workspace from the environment's Terraform outputs.

.EXAMPLE
  .\scripts\setup-workspace-access.ps1 -Environment test -WhatIf
  .\scripts\setup-workspace-access.ps1 -Environment test
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter(Mandatory)] [ValidateSet('dev', 'test', 'prod')] [string] $Environment,
    [string] $AccountId = '77591c64-25ed-4a12-afb9-8dcf68c0e712',
    [string] $AdminGroup,        # default: "Data Platform (<Env>) - Databricks Administrators"
    [string] $EngineersGroup,    # default: "Data Platform (<Env>) - Data Engineers"
    [string] $ServicePrincipal,  # default: sp-databricks-<env>-uksouth
    [string] $DefaultCatalog,    # default: virtus_lakehouse_<env>, virtus_lakehouse in prod
    [string] $SecretScope = 'dbk_secret_scope',
    [switch] $SkipAssignments,
    [switch] $SkipBindings,
    [switch] $SkipSecretScope,
    # Step 5 (prod): environments whose engineers and service principal may read
    # this environment's lakehouse catalog. Default: dev and test for prod, none otherwise.
    [string[]] $ReadOnlyEnvironments,
    [string[]] $ReadOnlySchemas = @()   # cleared for those environments: <schema> (lakehouse) or <catalog>.<schema>
)

$ErrorActionPreference = 'Stop'
$envLabel = @{ dev = 'Development'; test = 'Test'; prod = 'Production' }[$Environment]
if (-not $AdminGroup)       { $AdminGroup       = "Data Platform ($envLabel) - Databricks Administrators" }
if (-not $EngineersGroup)   { $EngineersGroup   = "Data Platform ($envLabel) - Data Engineers" }
if (-not $ServicePrincipal) { $ServicePrincipal = "sp-databricks-$Environment-uksouth" }
if (-not $DefaultCatalog)   { $DefaultCatalog   = if ($Environment -eq 'prod') { 'virtus_lakehouse' } else { "virtus_lakehouse_$Environment" } }
if (-not $PSBoundParameters.ContainsKey('ReadOnlyEnvironments')) { $ReadOnlyEnvironments = if ($Environment -eq 'prod') { @('dev', 'test') } else { @() } }
$bad = @($ReadOnlyEnvironments | Where-Object { $_ -notin 'dev', 'test', 'prod' -or $_ -eq $Environment })
if ($bad) { throw "-ReadOnlyEnvironments: $($bad -join ', ') isn't another environment (dev, test, prod)." }

$repoRoot = Split-Path $PSScriptRoot -Parent
$tfDir    = Join-Path $repoRoot "envs/$Environment"
$workDir  = Join-Path ([IO.Path]::GetTempPath()) "workspace-access-$([guid]::NewGuid())"
New-Item -ItemType Directory -Path $workDir -WhatIf:$false | Out-Null
$accountHost = 'https://accounts.azuredatabricks.net'
$warnings = [System.Collections.Generic.List[string]]::new()

function Write-Step($msg) { Write-Host "`n=== $msg" -ForegroundColor Cyan }
function Add-Warning($msg) { $warnings.Add($msg); Write-Warning $msg }

# Runs the Databricks CLI against the workspace, or the account with -Account.
function Invoke-Dbx {
    param([string[]] $Arguments, [switch] $AllowNotFound, [switch] $Account)
    $WhatIfPreference = $false # internal temp files and CLI reads are never "what if"
    $saved = $env:DATABRICKS_HOST
    if ($Account) { $env:DATABRICKS_HOST = $accountHost; $env:DATABRICKS_ACCOUNT_ID = $AccountId }
    try {
        $errFile = Join-Path $workDir 'stderr.txt'
        $out = & databricks @Arguments -o json 2>$errFile
        if ($LASTEXITCODE -ne 0) {
            $text = ($out | Out-String) + (Get-Content -Raw -Path $errFile -ErrorAction SilentlyContinue)
            if ($AllowNotFound -and $text -match 'does not exist|NOT_FOUND|RESOURCE_DOES_NOT_EXIST|not found') { return $null }
            throw "databricks $($Arguments[0..2] -join ' ') failed:`n$text"
        }
        if ($out) { return ($out | Out-String | ConvertFrom-Json) }
    }
    finally {
        $env:DATABRICKS_HOST = $saved
        if ($Account) { Remove-Item Env:DATABRICKS_ACCOUNT_ID -ErrorAction SilentlyContinue -WhatIf:$false }
    }
}

function Write-JsonFile($name, $object) {
    $path = Join-Path $workDir $name
    $object | ConvertTo-Json -Depth 10 | Set-Content -Path $path -Encoding utf8 -WhatIf:$false
    return "@$path"
}

# Entra lookups (az login, Microsoft Graph)
function Get-EntraGroup([string] $Name) {
    $g = az ad group list --filter "displayName eq '$($Name.Replace("'", "''"))'" --query '[0].{id:id,name:displayName}' -o json | ConvertFrom-Json
    if (-not $g) { throw "Entra group '$Name' not found." }
    return $g
}
function Get-EntraSp([string] $Name) {
    $sp = az ad sp list --filter "displayName eq '$Name'" --query '[0].{id:id,appId:appId,name:displayName}' -o json | ConvertFrom-Json
    if (-not $sp) { throw "Entra service principal '$Name' not found." }
    return $sp
}

try {
    Write-Step "Reading Terraform outputs for $Environment"
    $tf = terraform "-chdir=$tfDir" output -json | ConvertFrom-Json
    $workspaceUrl = $tf.databricks_workspace_url.value
    $workspaceId  = [long]$tf.databricks_workspace_id.value
    if (-not ($workspaceUrl -and $workspaceId)) { throw "Missing Terraform outputs for envs/$Environment (run terraform apply first)." }
    Write-Host "Workspace: $workspaceUrl ($workspaceId)"

    $env:DATABRICKS_HOST      = $workspaceUrl
    $env:DATABRICKS_AUTH_TYPE = 'azure-cli'
    Remove-Item Env:DATABRICKS_TOKEN -ErrorAction SilentlyContinue -WhatIf:$false
    Write-Host "Signed in as $((Invoke-Dbx @('current-user', 'me')).userName)"

    # =====================================================================
    # 1. Workspace assignments
    # =====================================================================
    if (-not $SkipAssignments) {
        Write-Step '1. Workspace assignments'
        $current = @((Invoke-Dbx @('account', 'workspace-assignment', 'list', "$workspaceId") -Account))
        $wanted = @(
            @{ kind = 'group'; name = $AdminGroup;       permission = 'ADMIN' }
            @{ kind = 'group'; name = $EngineersGroup;   permission = 'USER' }
            @{ kind = 'sp';    name = $ServicePrincipal; permission = 'USER' }
        )
        foreach ($w in $wanted) {
            # Find the principal in the Databricks account (add it if missing).
            if ($w.kind -eq 'group') {
                $entra  = Get-EntraGroup $w.name
                $lookup = @('account', 'groups', 'list', '--filter', "displayName eq `"$($w.name)`"")
                $match  = { $_.displayName -eq $w.name }
                $create = @('account', 'groups', 'create', '--json', (Write-JsonFile 'group.json' @{ displayName = $w.name; externalId = $entra.id }))
            }
            else {
                $entra  = Get-EntraSp $w.name
                $lookup = @('account', 'service-principals', 'list', '--filter', "applicationId eq `"$($entra.appId)`"")
                $match  = { $_.applicationId -eq $entra.appId }
                $create = @('account', 'service-principals', 'create', '--json', (Write-JsonFile 'sp.json' @{ applicationId = $entra.appId; displayName = $w.name; externalId = $entra.id; active = $true }))
            }
            $principal = @(Invoke-Dbx $lookup -Account) | Where-Object $match | Select-Object -First 1

            if (-not $principal) {
                if (-not $PSCmdlet.ShouldProcess($w.name, 'Add to the Databricks account (linked to Entra)')) {
                    Write-Host "$($w.name): would be added to the Databricks account, then assigned $($w.permission)."
                    continue
                }
                $createError = $null
                try {
                    $principal = Invoke-Dbx $create -Account
                    Write-Host "$($w.name): added to the Databricks account (id $($principal.id))."
                }
                catch {
                    # The account's search lags a minute or so behind a new group or
                    # service principal: if it already exists, look it up again.
                    $createError = $_.Exception.Message.Split("`n") | Where-Object { $_ -match 'Error' } | Select-Object -First 1
                    for ($try = 1; $try -le 6 -and -not $principal; $try++) {
                        Start-Sleep -Seconds 10
                        $principal = @(Invoke-Dbx $lookup -Account) | Where-Object $match | Select-Object -First 1
                    }
                    if ($principal) { Write-Host "$($w.name): already in the Databricks account (id $($principal.id))." }
                }
                if (-not $principal) {
                    Add-Warning ("$($w.name) couldn't be added to the Databricks account by API ($createError). " +
                                 "Add it in the account console (User management > $(if ($w.kind -eq 'group') { 'Groups' } else { 'Service principals' }) > Add, pick it from Entra ID), then re-run.")
                    continue
                }
            }

            $have = $current | Where-Object { "$($_.principal.principal_id)" -eq "$($principal.id)" } | Select-Object -First 1
            # ADMIN includes USER: never downgrade an existing ADMIN.
            if ($have -and (($have.permissions -contains $w.permission) -or ($have.permissions -contains 'ADMIN'))) { Write-Host "$($w.name): already $($have.permissions -join ', ')."; continue }
            if ($PSCmdlet.ShouldProcess($w.name, "Assign to workspace $workspaceId as $($w.permission)")) {
                $json = Write-JsonFile 'assign.json' @{ permissions = @($w.permission) }
                Invoke-Dbx @('account', 'workspace-assignment', 'update', "$workspaceId", "$($principal.id)", '--json', $json) -Account | Out-Null
                Write-Host "$($w.name): assigned $($w.permission)."
            }
        }
    }

    # =====================================================================
    # 2. Bind this environment's Unity Catalog objects to this workspace only
    # =====================================================================
    if (-not $SkipBindings) {
        Write-Step "2. Binding the $Environment catalogs, external locations and storage credential to workspace $workspaceId only"
        $e = $Environment
        $cat = { param($base) if ($e -eq 'prod') { $base } else { "${base}_$e" } } # catalogs: plain in prod
        $bound = @(
            @{ type = 'catalog';            cli = 'catalogs';            name = (& $cat 'virtus_lakehouse'); isolated = 'ISOLATED' }
            @{ type = 'catalog';            cli = 'catalogs';            name = (& $cat 'virtus_landing');   isolated = 'ISOLATED' }
            @{ type = 'catalog';            cli = 'catalogs';            name = (& $cat 'virtus_ai_service'); isolated = 'ISOLATED' }
            @{ type = 'external_location';  cli = 'external-locations';  name = "el_lakehouse_$e";     isolated = 'ISOLATION_MODE_ISOLATED' }
            @{ type = 'external_location';  cli = 'external-locations';  name = "el_landing_$e";       isolated = 'ISOLATION_MODE_ISOLATED' }
            @{ type = 'external_location';  cli = 'external-locations';  name = "el_ai_$e";            isolated = 'ISOLATION_MODE_ISOLATED' }
            @{ type = 'storage_credential'; cli = 'storage-credentials'; name = "sc_lakehouse_$e";     isolated = 'ISOLATION_MODE_ISOLATED' }
        )
        foreach ($b in $bound) {
            $what = "$($b.type -replace '_', ' ') $($b.name)"
            $item = Invoke-Dbx @($b.cli, 'get', $b.name) -AllowNotFound
            if (-not $item) { Write-Host "$what : doesn't exist, skipped."; continue }
            $bindings = Invoke-Dbx @('workspace-bindings', 'get-bindings', $b.type, $b.name) -AllowNotFound
            # The CLI returns the list itself (the raw API wraps it in .bindings)
            $list = if ($bindings -and ($bindings.PSObject.Properties.Name -contains 'bindings')) { $bindings.bindings } else { $bindings }
            $hasBinding = @($list) | Where-Object { "$($_.workspace_id)" -eq "$workspaceId" }
            $isolated = "$($item.isolation_mode)" -match 'ISOLATED$'
            if ($hasBinding -and $isolated) { Write-Host "$what : already bound to this workspace only."; continue }
            if ($PSCmdlet.ShouldProcess($what, "Bind to workspace $workspaceId (read/write) and isolate")) {
                if (-not $hasBinding) {
                    $json = Write-JsonFile 'bind.json' @{ add = @(@{ workspace_id = $workspaceId; binding_type = 'BINDING_TYPE_READ_WRITE' }) }
                    Invoke-Dbx @('workspace-bindings', 'update-bindings', $b.type, $b.name, '--json', $json) | Out-Null
                }
                if (-not $isolated) { Invoke-Dbx @($b.cli, 'update', $b.name, '--isolation-mode', $b.isolated) | Out-Null }
                Write-Host "$what : bound to this workspace only."
            }
        }
    }

    # =====================================================================
    # 3. Default catalog
    # =====================================================================
    Write-Step "3. Default catalog: $DefaultCatalog"
    $ns = Invoke-Dbx @('settings', 'default-namespace', 'get') -AllowNotFound
    if ("$($ns.namespace.value)" -eq $DefaultCatalog) { Write-Host 'Already set.' }
    elseif ($PSCmdlet.ShouldProcess('default catalog', "Set to $DefaultCatalog (was '$($ns.namespace.value)')")) {
        $setting = @{ namespace = @{ value = $DefaultCatalog } }
        if ($ns.etag) { $setting.etag = $ns.etag }
        $json = Write-JsonFile 'ns.json' @{ allow_missing = $true; field_mask = 'namespace.value'; setting = $setting }
        Invoke-Dbx @('settings', 'default-namespace', 'update', '--json', $json) | Out-Null
        Write-Host "Default catalog set to $DefaultCatalog (applies to new sessions and compute starts)."
    }

    # =====================================================================
    # 4. Key Vault-backed secret scope
    # =====================================================================
    if (-not $SkipSecretScope) {
        $vaultName = "kv-central-$Environment-uksouth"
        Write-Step "4. Secret scope $SecretScope -> Key Vault $vaultName"
        $subscription = [regex]::Match((Get-Content -Raw (Join-Path $tfDir 'terraform.tfvars')), 'subscription_id\s*=\s*"([^"]+)"').Groups[1].Value
        $vault = az keyvault show --name $vaultName --subscription $subscription --query '{id:id,uri:properties.vaultUri}' -o json | ConvertFrom-Json
        if (-not $vault) { throw "Key Vault $vaultName not found in subscription $subscription." }
        $scope = @(Invoke-Dbx @('secrets', 'list-scopes')) | Where-Object { $_.name -eq $SecretScope } | Select-Object -First 1
        if ($scope) {
            if ($scope.backend_type -ne 'AZURE_KEYVAULT' -or $scope.keyvault_metadata.resource_id -ne $vault.id) {
                throw "Secret scope $SecretScope exists but isn't backed by $vaultName ($($scope.backend_type) $($scope.keyvault_metadata.resource_id)). Check it by hand."
            }
            Write-Host "Already exists, backed by $vaultName."
        }
        elseif ($PSCmdlet.ShouldProcess($SecretScope, "Create, backed by Key Vault $vaultName")) {
            $json = Write-JsonFile 'scope.json' @{ scope = $SecretScope; scope_backend_type = 'AZURE_KEYVAULT'; backend_azure_keyvault = @{ resource_id = $vault.id; dns_name = $vault.uri } }
            Invoke-Dbx @('secrets', 'create-scope', '--json', $json) | Out-Null
            Write-Host "Created, backed by $vaultName."
        }

        $sp = Get-EntraSp $ServicePrincipal
        $acls = @(
            @{ principal = $EngineersGroup; permission = 'MANAGE' }
            @{ principal = $sp.appId;       permission = 'READ'; label = $ServicePrincipal }
        )
        $currentAcls = if ($scope -or -not $WhatIfPreference) { @(Invoke-Dbx @('secrets', 'list-acls', $SecretScope) -AllowNotFound) } else { @() }
        foreach ($a in $acls) {
            $label = if ($a.label) { $a.label } else { $a.principal }
            if ($currentAcls | Where-Object { $_.principal -eq $a.principal -and $_.permission -eq $a.permission }) { Write-Host "$label : already $($a.permission)."; continue }
            if ($PSCmdlet.ShouldProcess($SecretScope, "Give $label $($a.permission)")) {
                Invoke-Dbx @('secrets', 'put-acl', $SecretScope, $a.principal, $a.permission) | Out-Null
                Write-Host "$label : $($a.permission)."
            }
        }
    }

    # =====================================================================
    # 5. Read-only access to this environment's lakehouse and landing catalogs
    #    from other ones
    # =====================================================================
    if ($ReadOnlyEnvironments) {
        $roCatalogs = foreach ($base in 'virtus_lakehouse', 'virtus_landing') { if ($Environment -eq 'prod') { $base } else { "${base}_$Environment" } }
        # -ReadOnlySchemas: "<schema>" = a lakehouse schema; "<catalog>.<schema>" = a
        # schema of one of the catalogs above (e.g. virtus_landing.bronze_x in prod).
        $roSchemas = foreach ($s in $ReadOnlySchemas) {
            if ($s -match '^([a-z0-9_]+)\.([a-z0-9_]+)$') {
                if ($Matches[1] -notin $roCatalogs) { throw "-ReadOnlySchemas: $s isn't in $($roCatalogs -join ' or ')." }
                $s
            }
            elseif ($s -match '^[a-z0-9_]+$') { "$($roCatalogs[0]).$s" }
            else { throw "-ReadOnlySchemas: '$s' isn't <schema> or <catalog>.<schema>." }
        }
        foreach ($roCatalog in $roCatalogs) {
            Write-Step "5. $roCatalog read-only from $($ReadOnlyEnvironments -join ', ')"
            if (-not (Invoke-Dbx @('catalogs', 'get', $roCatalog) -AllowNotFound)) { Write-Host "$roCatalog doesn't exist, skipped."; continue }
            $bindings = Invoke-Dbx @('workspace-bindings', 'get-bindings', 'catalog', $roCatalog) -AllowNotFound
            $list = if ($bindings -and ($bindings.PSObject.Properties.Name -contains 'bindings')) { $bindings.bindings } else { $bindings }
            foreach ($other in $ReadOnlyEnvironments) {
                $otherLabel = @{ dev = 'Development'; test = 'Test'; prod = 'Production' }[$other]
                $otherTf = terraform "-chdir=$(Join-Path $repoRoot "envs/$other")" output -json | ConvertFrom-Json
                $otherWs = [long]$otherTf.databricks_workspace_id.value
                if (-not $otherWs) { throw "Missing Terraform output databricks_workspace_id for envs/$other." }

                # Read-only binding: nothing running in the other workspace can write to
                # this catalog, whatever its grants.
                $have = @($list) | Where-Object { "$($_.workspace_id)" -eq "$otherWs" }
                if ($have) { Write-Host "$other workspace $otherWs : already bound ($($have.binding_type))." }
                elseif ($PSCmdlet.ShouldProcess($roCatalog, "Bind read-only to the $other workspace $otherWs")) {
                    $json = Write-JsonFile 'robind.json' @{ add = @(@{ workspace_id = $otherWs; binding_type = 'BINDING_TYPE_READ_ONLY' }) }
                    Invoke-Dbx @('workspace-bindings', 'update-bindings', 'catalog', $roCatalog, '--json', $json) | Out-Null
                    Write-Host "$other workspace $otherWs : bound read-only."
                }

                # USE CATALOG on the catalog; USE SCHEMA + SELECT only on the schemas
                # governance has cleared for non-prod (restricted schemas get nothing).
                $otherSp = Get-EntraSp "sp-databricks-$other-uksouth"
                foreach ($p in @("Data Platform ($otherLabel) - Data Engineers", $otherSp.appId)) {
                    $label = if ($p -eq $otherSp.appId) { "sp-databricks-$other-uksouth" } else { $p }
                    if ($PSCmdlet.ShouldProcess($roCatalog, "Grant USE CATALOG to $label")) {
                        $json = Write-JsonFile 'rogrant.json' @{ changes = @(@{ principal = $p; add = @('USE_CATALOG') }) }
                        Invoke-Dbx @('grants', 'update', 'catalog', $roCatalog, '--json', $json) | Out-Null
                        Write-Host "$label : USE CATALOG on $roCatalog."
                    }
                    foreach ($schema in @($roSchemas | Where-Object { $_ -like "$roCatalog.*" })) {
                        if ($PSCmdlet.ShouldProcess($schema, "Grant USE SCHEMA, SELECT to $label")) {
                            $json = Write-JsonFile 'rogrant.json' @{ changes = @(@{ principal = $p; add = @('USE_SCHEMA', 'SELECT') }) }
                            Invoke-Dbx @('grants', 'update', 'schema', $schema, '--json', $json) | Out-Null
                            Write-Host "$label : USE SCHEMA, SELECT on $schema."
                        }
                    }
                }
            }
        }
        if (-not $ReadOnlySchemas) { Write-Host 'No schemas cleared yet: add them with -ReadOnlySchemas <schema>,<catalog>.<schema> (USE SCHEMA + SELECT for the same principals).' }
        Write-Host "Reads also need the network route: the other environment's Terraform remote_storage_accounts (private endpoints) and its NCC rules (setup-serverless-ncc.ps1)."
    }

    Write-Host ''
    if ($warnings.Count) {
        Write-Host "Done, with $($warnings.Count) thing(s) to finish by hand:" -ForegroundColor Yellow
        $warnings | ForEach-Object { Write-Host " - $_" -ForegroundColor Yellow }
    }
    else { Write-Host 'All done.' -ForegroundColor Green }
}
finally {
    Remove-Item Env:DATABRICKS_TOKEN, Env:DATABRICKS_AUTH_TYPE, Env:DATABRICKS_HOST, Env:DATABRICKS_ACCOUNT_ID -ErrorAction SilentlyContinue -WhatIf:$false
    Remove-Item -Recurse -Force $workDir -ErrorAction SilentlyContinue -WhatIf:$false
}
