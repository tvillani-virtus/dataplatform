<#
.SYNOPSIS
  Applies the Cyber Essentials settings agreed for a Databricks workspace,
  with the Databricks CLI:
    1. Compute policies: only supported LTS runtimes (Ubuntu 24.04 from 16.4 LTS),
       only VM sizes that support Azure virtual network encryption, no pools, no
       SSH keys, no legacy credential passthrough, and all-purpose compute
       switches off when idle. Data Engineers can use them.
    2. The built-in Personal Compute policy gets the same runtime and VM rules.
    3. Data Engineers create compute through those policies only (the
       unrestricted cluster-create and pool-create entitlements are removed).
    4. Personal access tokens: on with a 90-day maximum and limited to admins
       plus named users (dev/test), or switched off (prod).
    5. Automatic cluster update: restart every week, even without an update, so
       classic compute is never more than a week behind on patches.
    6. Audit logs system schema (system.access) enabled, so the antivirus and
       file integrity events of enhanced security monitoring can be reviewed.

.DESCRIPTION
  Safe to re-run: policies are created or updated to the definitions below,
  everything else is set to the values below. Run with -WhatIf first.

  Run it after `terraform apply` in envs/<env> (workspace URL comes from the
  Terraform outputs). Re-run it every few months so the runtime list picks up
  new LTS versions.

  Sign-in: your `az login` by default (must be a workspace admin; step 6 also
  needs metastore admin), or -TokenFile (token read from the file, never printed).

  Why not Terraform: the Terraform Databricks provider is blocked on VIRTUS
  laptops by a Defender ASR rule (01443614-cd74-433a-b99e-2ecdc07bfc25).

.EXAMPLE
  .\scripts\setup-workspace-security.ps1 -Environment dev -TokenUsers colin@virtusdcs.com,nick@virtusdcs.com -WhatIf
  .\scripts\setup-workspace-security.ps1 -Environment prod
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter(Mandatory)] [ValidateSet('dev', 'test', 'prod')] [string] $Environment,
    [string] $TokenFile,
    [string] $AdminGroup,
    [string] $EngineersGroup,

    # Personal access tokens: default on for dev/test, off for prod.
    [Nullable[bool]] $AllowTokens = $null,
    [string[]] $TokenUsers = @(),           # users (besides admins) who may create tokens
    [int] $MaxTokenLifetimeDays = 90,

    # Compute
    [string] $MinimumRuntime = '16.4',      # oldest LTS allowed (16.4 LTS = Ubuntu 24.04)
    [string] $NodeTypePattern = '^Standard_([DE][0-9]+[a-z]*_v[4-9]|L[0-9]+s_v3)$', # VNet-encryption sizes, no DC/EC confidential VMs
    [string] $DefaultNodeType = 'Standard_D4ds_v5',
    [int] $DefaultAutoTerminationMinutes = 30,
    [int] $MaxAutoTerminationMinutes = 120,

    # Automatic cluster update maintenance window (UTC)
    [ValidateSet('MONDAY', 'TUESDAY', 'WEDNESDAY', 'THURSDAY', 'FRIDAY', 'SATURDAY', 'SUNDAY')] [string] $MaintenanceDay = 'SUNDAY',
    [ValidateRange(0, 23)] [int] $MaintenanceHourUtc = 1
)

$ErrorActionPreference = 'Stop'
$envLabel = @{ dev = 'Development'; test = 'Test'; prod = 'Production' }[$Environment]
if (-not $AdminGroup)     { $AdminGroup     = "Data Platform ($envLabel) - Databricks Administrators" }
if (-not $EngineersGroup) { $EngineersGroup = "Data Platform ($envLabel) - Data Engineers" }
if ($null -eq $AllowTokens) { $AllowTokens = $Environment -ne 'prod' }

$repoRoot = Split-Path $PSScriptRoot -Parent
$tfDir    = Join-Path $repoRoot "envs/$Environment"
$workDir  = Join-Path ([IO.Path]::GetTempPath()) "ws-security-$([guid]::NewGuid())"
New-Item -ItemType Directory -Path $workDir -WhatIf:$false | Out-Null
$warnings = [Collections.Generic.List[string]]::new()

function Write-Step($msg) { Write-Host "`n=== $msg" -ForegroundColor Cyan }
function Add-Warning($msg) { Write-Warning $msg; $warnings.Add($msg) }

# Runs the Databricks CLI; returns parsed JSON, or $null if the object doesn't exist.
function Invoke-Dbx {
    param([string[]] $Arguments, [switch] $AllowNotFound)
    $WhatIfPreference = $false # internal temp files and CLI reads are never "what if"
    $errFile = Join-Path $workDir 'stderr.txt'   # CLI notices can't break the JSON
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
    $object | ConvertTo-Json -Depth 20 | Set-Content -Path $path -Encoding utf8 -WhatIf:$false
    return "@$path"
}

# list commands return either an array or an object wrapping one
function Get-Items($result, [string] $property) {
    if ($null -eq $result) { return @() }
    if ($result -is [array]) { return $result }
    if ($result.PSObject.Properties.Name -contains $property) { return @($result.$property) }
    return @($result)
}

try {
    # --- Settings from Terraform -------------------------------------------
    Write-Step "Reading Terraform outputs for $Environment"
    $tf = terraform "-chdir=$tfDir" output -json | ConvertFrom-Json
    $workspaceUrl = $tf.databricks_workspace_url.value
    if (-not $workspaceUrl) { throw 'Missing Terraform output databricks_workspace_url; run terraform apply in envs/<env> first.' }
    Write-Host "Workspace: $workspaceUrl"
    Write-Host "Tokens:    $(if ($AllowTokens) { "on, max $MaxTokenLifetimeDays days, admins + $($TokenUsers.Count) named user(s)" } else { 'off' })"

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

    # =====================================================================
    # 1. Compute policies
    # =====================================================================
    Write-Step "Supported LTS runtimes from $MinimumRuntime"
    $minVersion = [version]"$MinimumRuntime.0"
    $runtimes = @(Get-Items (Invoke-Dbx @('clusters', 'spark-versions')) 'versions' | Where-Object {
            $_.name -match 'LTS' -and $_.key -match '^(\d+)(?:\.(\d+))?\.x-' -and
            [version]"$($Matches[1]).$(if ($Matches[2]) { $Matches[2] } else { 0 }).0" -ge $minVersion
        } | Sort-Object key)
    if (-not $runtimes) { throw "No LTS runtime $MinimumRuntime or newer found in this workspace." }
    $runtimes | ForEach-Object { Write-Host "  $($_.key)  ($($_.name))" }
    $runtimeValues = @('auto:latest-lts', 'auto:latest-lts-ml', 'auto:prev-lts', 'auto:prev-lts-ml') + @($runtimes.key)

    $runtimeRule  = @{ type = 'allowlist'; values = $runtimeValues; defaultValue = 'auto:latest-lts' }
    $nodeRule     = @{ type = 'regex'; pattern = $NodeTypePattern; defaultValue = $DefaultNodeType }
    $driverRule   = @{ type = 'regex'; pattern = $NodeTypePattern; isOptional = $true }
    $noPools      = @{ type = 'forbidden'; hidden = $true }
    # Rules every policy gets (Databricks, 2026-12): SSH stays closed (it would use
    # customer keys), and no legacy credential passthrough (incompatible with the
    # compliance security profile).
    $common = [ordered]@{
        'ssh_public_keys.*'                             = @{ type = 'forbidden'; hidden = $true }
        'spark_conf.spark.databricks.passthrough.enabled' = @{ type = 'forbidden'; hidden = $true }
        data_security_mode                              = @{ type = 'blocklist'; values = @('LEGACY_PASSTHROUGH', 'LEGACY_SINGLE_USER'); isOptional = $true }
    }

    $policies = [ordered]@{
        'VIRTUS - All-purpose compute' = @{
            description = 'Interactive compute: supported LTS runtimes, VNet-encryption VM sizes, switches off when idle (Cyber Essentials).'
            definition  = [ordered]@{
                cluster_type            = @{ type = 'fixed'; value = 'all-purpose'; hidden = $true }
                spark_version           = $runtimeRule
                node_type_id            = $nodeRule
                driver_node_type_id     = $driverRule
                autotermination_minutes = @{ type = 'range'; minValue = 10; maxValue = $MaxAutoTerminationMinutes; defaultValue = $DefaultAutoTerminationMinutes }
                instance_pool_id        = $noPools
                driver_instance_pool_id = $noPools
            }
        }
        'VIRTUS - Job compute' = @{
            description = 'Job compute (created fresh for every run): supported LTS runtimes, VNet-encryption VM sizes (Cyber Essentials).'
            definition  = [ordered]@{
                cluster_type            = @{ type = 'fixed'; value = 'job'; hidden = $true }
                spark_version           = $runtimeRule
                node_type_id            = $nodeRule
                driver_node_type_id     = $driverRule
                instance_pool_id        = $noPools
                driver_instance_pool_id = $noPools
            }
        }
        'VIRTUS - Pipeline compute' = @{
            description = 'Lakeflow pipeline compute (runtime managed by Databricks): VNet-encryption VM sizes (Cyber Essentials).'
            definition  = [ordered]@{
                cluster_type            = @{ type = 'fixed'; value = 'dlt'; hidden = $true }
                node_type_id            = @{ type = 'regex'; pattern = $NodeTypePattern; isOptional = $true }
                driver_node_type_id     = $driverRule
                instance_pool_id        = $noPools
                driver_instance_pool_id = $noPools
            }
        }
    }

    $existing = @(Get-Items (Invoke-Dbx @('cluster-policies', 'list')) 'policies')
    foreach ($name in $policies.Keys) {
        Write-Step "Compute policy '$name'"
        $p = $policies[$name]
        $definition = [ordered]@{}
        foreach ($d in @($p.definition, $common)) { foreach ($k in $d.Keys) { $definition[$k] = $d[$k] } }
        $body = [ordered]@{ name = $name; description = $p.description; definition = ($definition | ConvertTo-Json -Depth 10 -Compress) }
        $current = $existing | Where-Object { $_.name -eq $name } | Select-Object -First 1
        if ($current) {
            if ($PSCmdlet.ShouldProcess($name, 'Update compute policy')) {
                $body.policy_id = $current.policy_id
                Invoke-Dbx @('cluster-policies', 'edit', '--json', (Write-JsonFile 'policy.json' $body)) | Out-Null
                Write-Host 'Updated.'
            }
            $policyId = $current.policy_id
        }
        elseif ($PSCmdlet.ShouldProcess($name, 'Create compute policy')) {
            $policyId = (Invoke-Dbx @('cluster-policies', 'create', '--json', (Write-JsonFile 'policy.json' $body))).policy_id
            Write-Host "Created ($policyId)."
        }
        if ($policyId -and $PSCmdlet.ShouldProcess($name, "Allow '$EngineersGroup' to use it")) {
            $acl = @{ access_control_list = @(@{ group_name = $EngineersGroup; permission_level = 'CAN_USE' }) }
            Invoke-Dbx @('cluster-policies', 'update-permissions', $policyId, '--json', (Write-JsonFile 'acl.json' $acl)) | Out-Null
            Write-Host "'$EngineersGroup' can use it."
        }
        $policyId = $null
    }

    # =====================================================================
    # 2. Built-in Personal Compute policy: same runtime and VM rules
    # =====================================================================
    Write-Step 'Personal Compute policy'
    $personal = $existing | Where-Object { $_.policy_family_id -eq 'personal-vm' } | Select-Object -First 1
    if (-not $personal) {
        Write-Host 'Not present in this workspace - nothing to do.'
    }
    elseif ($PSCmdlet.ShouldProcess($personal.name, 'Restrict runtimes and VM sizes')) {
        $overrides = [ordered]@{ spark_version = $runtimeRule; node_type_id = $nodeRule; instance_pool_id = $noPools }
        # data_security_mode can't be overridden on this built-in policy; it
        # already fixes single-user (dedicated) mode, so the legacy modes are
        # out anyway.
        foreach ($k in $common.Keys) { if ($k -ne 'data_security_mode') { $overrides[$k] = $common[$k] } }
        $body = [ordered]@{
            policy_id                          = $personal.policy_id
            name                               = $personal.name
            policy_family_id                   = 'personal-vm'
            policy_family_definition_overrides = ($overrides | ConvertTo-Json -Depth 10 -Compress)
        }
        Invoke-Dbx @('cluster-policies', 'edit', '--json', (Write-JsonFile 'personal.json' $body)) | Out-Null
        Write-Host "'$($personal.name)' now allows only the LTS runtimes and VM sizes above."
    }

    # =====================================================================
    # 3. Data Engineers: compute through the policies only
    # =====================================================================
    Write-Step "Entitlements of '$EngineersGroup'"
    $filter = "displayName eq `"$EngineersGroup`""
    $group = Get-Items (Invoke-Dbx @('groups', 'list', '--filter', $filter)) 'Resources' | Select-Object -First 1
    if (-not $group) {
        Add-Warning "Group '$EngineersGroup' isn't in this workspace yet; assign it to the workspace and re-run."
    }
    else {
        $group = Invoke-Dbx @('groups', 'get', $group.id)   # list may leave out entitlements
        $current = @($group.entitlements | ForEach-Object { $_.value })
        Write-Host "Current: $($current -join ', ')"
        foreach ($e in @('allow-cluster-create', 'allow-instance-pool-create') | Where-Object { $_ -in $current }) {
            if ($PSCmdlet.ShouldProcess($EngineersGroup, "Remove entitlement $e (compute is created through the policies)")) {
                $patch = @{
                    schemas    = @('urn:ietf:params:scim:api:messages:2.0:PatchOp')
                    Operations = @(@{ op = 'remove'; path = "entitlements[value eq `"$e`"]" })
                }
                Invoke-Dbx @('groups', 'patch', $group.id, '--json', (Write-JsonFile 'patch.json' $patch)) | Out-Null
                Write-Host "Removed $e."
            }
        }
    }

    # =====================================================================
    # 4. Personal access tokens
    # =====================================================================
    Write-Step 'Personal access tokens'
    $conf = [ordered]@{ enableTokensConfig = "$($AllowTokens.ToString().ToLower())" }
    if ($AllowTokens) { $conf.maxTokenLifetimeDays = "$MaxTokenLifetimeDays" }
    if ($PSCmdlet.ShouldProcess('workspace', "Set $(($conf.GetEnumerator() | ForEach-Object { "$($_.Key)=$($_.Value)" }) -join ', ')")) {
        Invoke-Dbx @('workspace-conf', 'set-status', '--json', (Write-JsonFile 'conf.json' $conf)) | Out-Null
        # The new values can take a few seconds to read back.
        for ($try = 1; $try -le 4; $try++) {
            $now = Invoke-Dbx @('workspace-conf', 'get-status', ($conf.Keys -join ','))
            if (-not @($conf.Keys | Where-Object { "$($now.$_)" -ne $conf[$_] })) { break }
            Start-Sleep -Seconds 5
        }
        foreach ($k in $conf.Keys) {
            if ("$($now.$k)" -ne $conf[$k]) { Add-Warning "$k is '$($now.$k)', not '$($conf[$k])'. Set it in Settings > Advanced > Personal access tokens." }
            else { Write-Host "$k = $($now.$k)" }
        }
    }
    if ($AllowTokens -and $PSCmdlet.ShouldProcess('token permissions', $(if ($TokenUsers) { "Admins + $($TokenUsers -join ', ') (replaces any other token permissions)" } else { 'Admins only (replaces any other token permissions)' }))) {
        $acl = @(@{ group_name = 'admins'; permission_level = 'CAN_MANAGE' }) +
               @($TokenUsers | ForEach-Object { @{ user_name = $_; permission_level = 'CAN_USE' } })
        try {
            Invoke-Dbx @('token-management', 'set-permissions', '--json', (Write-JsonFile 'tokens.json' @{ access_control_list = $acl })) | Out-Null
            Write-Host "Only admins$(if ($TokenUsers) { " and $($TokenUsers -join ', ')" }) can create tokens."
        }
        catch {
            # A new workspace has no token permissions object until they're
            # first set in the UI; the API then answers "tokens does not exist".
            if ("$_" -notmatch 'does not exist') { throw }
            Add-Warning "Token permissions can't be set by API yet in this workspace. Set them once in Settings > Advanced > Personal access tokens > Permission settings ($(if ($TokenUsers) { "admins + $($TokenUsers -join ', ')" } else { 'admins only: remove any other entries' })), then re-run this script."
        }
    }

    # =====================================================================
    # 5. Automatic cluster update: weekly restart
    # =====================================================================
    Write-Step "Automatic cluster update ($MaintenanceDay $('{0:00}' -f $MaintenanceHourUtc):00 UTC, every week)"
    try {
        $acu = Invoke-Dbx @('settings', 'automatic-cluster-update', 'get')
        if (-not $acu.automatic_cluster_update_workspace.enabled) {
            Add-Warning 'Automatic cluster update is off for this workspace: enable it in Terraform (databricks_enhanced_security) first.'
        }
        elseif ($PSCmdlet.ShouldProcess('automatic cluster update', 'Weekly maintenance window, always restart')) {
            $body = [ordered]@{
                allow_missing = $true
                field_mask    = 'automatic_cluster_update_workspace.maintenance_window,automatic_cluster_update_workspace.restart_even_if_no_updates_available'
                setting       = [ordered]@{
                    etag                               = $acu.etag
                    automatic_cluster_update_workspace = [ordered]@{
                        enabled                              = $true
                        restart_even_if_no_updates_available = $true
                        maintenance_window                   = @{
                            week_day_based_schedule = [ordered]@{
                                day_of_week       = $MaintenanceDay
                                frequency         = 'EVERY_WEEK'
                                window_start_time = @{ hours = $MaintenanceHourUtc; minutes = 0 }
                            }
                        }
                    }
                }
            }
            $r = Invoke-Dbx @('settings', 'automatic-cluster-update', 'update', '--json', (Write-JsonFile 'acu.json' $body))
            $s = $r.automatic_cluster_update_workspace
            Write-Host "Set: $($s.maintenance_window.week_day_based_schedule.frequency) $($s.maintenance_window.week_day_based_schedule.day_of_week), always restart = $($s.restart_even_if_no_updates_available)"
        }
    }
    catch {
        Add-Warning "Couldn't set the maintenance window ($($_.Exception.Message -split "`n" | Select-Object -First 1)). Set it in the account console: Workspaces > <workspace> > Security and compliance > Automatic cluster update: every week, $MaintenanceDay $('{0:00}' -f $MaintenanceHourUtc):00 UTC, Always restart."
    }

    # =====================================================================
    # 6. Audit logs system schema
    # =====================================================================
    Write-Step 'Audit logs (system.access)'
    try {
        $metastoreId = (Invoke-Dbx @('metastores', 'current')).metastore_id
        $schema = Get-Items (Invoke-Dbx @('system-schemas', 'list', $metastoreId)) 'schemas' | Where-Object { $_.schema -eq 'access' }
        # MANAGED = Databricks enables it itself (can't be enabled by customers).
        if ($schema.state -match 'ENABLE_COMPLETED|MANAGED') { Write-Host "Already enabled ($($schema.state))." }
        elseif ($PSCmdlet.ShouldProcess('system.access', 'Enable')) {
            Invoke-Dbx @('system-schemas', 'enable', $metastoreId, 'access') | Out-Null
            Write-Host 'Enabled. Antivirus and file integrity events appear in system.access.audit.'
        }
    }
    catch {
        Add-Warning "Couldn't check/enable system.access (needs metastore admin): $(($_.Exception.Message -split "`n" | Where-Object { $_.Trim() }) -join ' ')"
    }

    # --- Summary -----------------------------------------------------------
    Write-Step 'Enhanced security status (set by Terraform)'
    foreach ($s in 'compliance-security-profile', 'enhanced-security-monitoring') {
        try { Write-Host "$s : $((Invoke-Dbx @('settings', $s, 'get')) | ConvertTo-Json -Depth 5 -Compress)" }
        catch { Write-Host "$s : couldn't read" }
    }

    if ($warnings.Count) {
        Write-Host "`nFinished with $($warnings.Count) thing(s) to do by hand:" -ForegroundColor Yellow
        $warnings | ForEach-Object { Write-Host " - $_" -ForegroundColor Yellow }
        exit 1
    }
    Write-Host "`nAll done." -ForegroundColor Green
}
finally {
    # Never leave the token behind in this session or on disk.
    Remove-Item Env:DATABRICKS_TOKEN, Env:DATABRICKS_AUTH_TYPE, Env:DATABRICKS_HOST -ErrorAction SilentlyContinue -WhatIf:$false
    Remove-Item -Recurse -Force $workDir -ErrorAction SilentlyContinue -WhatIf:$false
}
