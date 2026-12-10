<#
.SYNOPSIS
  Sets up, or moves, the inference table (full request/response logging) of a
  Unity Gateway model service such as system.ai.claude-opus-5-5, with the
  Databricks CLI.

.DESCRIPTION
  An inference table is a gateway setting on the model service, not a table you
  create yourself: the gateway creates <prefix>_payload in the target schema
  (after the first logged request, which can take up to an hour) and writes to it.

  How the setting behaves (found during the dev cutover, 7 Dec 2026):
    - The API field is config.inference_table.parent = "schemas/<catalog>.<schema>"
      plus table_name_prefix (not catalog_name / schema_name any more).
    - The setting can't be changed or removed while its table exists
      ("inference_table is immutable after create"). Once the table is dropped
      the setting shows is_deleted: true and can be set again.
    - The target table must NOT exist: the gateway creates it itself and refuses
      a table you created (or cloned) in advance.
    - system.ai model services are metastore-wide: the setting applies to every
      workspace. Requests made through a workspace that can't see the target
      catalog (e.g. it is bound to another workspace) are not logged.

  Three modes:
    (default)      first-time setup: point the service at <catalog>.<schema>.
                   Refuses if the service already logs somewhere else (use
                   -MoveFrom) or if the target table already exists.
    -MoveFrom      move the logging from another schema, keeping the history:
                     1. DEEP CLONE the current table to <prefix>_payload_migrated
                        in the target schema (staging)
                     2. DROP the current table (it must be a managed table, so
                        UNDROP can restore it)
                     3. set the new parent; if that fails, UNDROP the old table
                        straight away (automatic rollback) and stop
                     4. UNDROP the old table, so the old schema is unchanged
                        (skip with -DropOldTable)
                   Then wait for the gateway to create the new table and run
                   again with -MergeHistory.
    -MergeHistory  (with -MoveFrom) copy the staging rows, plus anything still
                   in the old table, into the gateway's new table (rows already
                   there, by request_id, are skipped), then drop the staging
                   table. Safe to re-run.

  -MoveFrom and -MergeHistory run SQL, so they need -WarehouseId (any running
  or auto-starting SQL warehouse in the workspace). Run them with -WhatIf first.

  Who can run it:
    - owner of the model service or MANAGE on it. system.ai services are owned
      by a Databricks system user, so in practice a metastore admin grants
      MANAGE first (-GrantManageTo does that);
    - USE_CATALOG / USE_SCHEMA on the model service's catalog and schema;
    - CREATE_TABLE (plus USE_CATALOG / USE_SCHEMA) on the target schema, and
      for -MoveFrom: ownership of (or MANAGE on) the old table, to drop/undrop it.

  Sign-in: your az login (default) or a PAT file, as in the other setup scripts.

.EXAMPLE
  .\scripts\setup-inference-table.ps1 -Environment test -GrantManageTo 'adm-tommaso.villani@virtusdatacentres.onmicrosoft.com'

.EXAMPLE
  # move Haiku's logging from virtus_ai_service_old.agents to virtus_ai_service.agents
  .\scripts\setup-inference-table.ps1 -Environment dev -ModelService system.ai.claude-haiku-5-5 -MoveFrom virtus_ai_service_old.agents -WarehouseId <id> -WhatIf
  .\scripts\setup-inference-table.ps1 -Environment dev -ModelService system.ai.claude-haiku-5-5 -MoveFrom virtus_ai_service_old.agents -WarehouseId <id>
  # later, once virtus_ai_service.agents.claude_haiku_5_5_payload exists:
  .\scripts\setup-inference-table.ps1 -Environment dev -ModelService system.ai.claude-haiku-5-5 -MoveFrom virtus_ai_service_old.agents -WarehouseId <id> -MergeHistory
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter(Mandatory)] [ValidateSet('dev', 'test', 'prod')] [string] $Environment,
    [string] $ModelService = 'system.ai.claude-opus-5-5',
    [string] $CatalogName,   # default: virtus_ai_service (prod), virtus_ai_service_<env> (dev/test)
    [string] $SchemaName = 'agents',
    [string] $TablePrefix,   # default: model service name with - replaced by _
    [string] $GrantManageTo, # optional: user/group to get MANAGE on the model service first (needs metastore admin)
    [string] $TokenFile,
    [ValidatePattern('^(_[a-z0-9]+)?$')] [string] $NameSuffix = '', # appended to the default catalog name, e.g. _new
    [ValidatePattern('^[a-z0-9_]+\.[a-z0-9_]+$')] [string] $MoveFrom, # <catalog>.<schema> the service logs to now
    [switch] $MergeHistory,
    [switch] $DropOldTable,  # with -MoveFrom: don't UNDROP the old table at the end
    [string] $WarehouseId
)

$ErrorActionPreference = 'Stop'
if (-not $CatalogName) { $CatalogName = $(if ($Environment -eq 'prod') { 'virtus_ai_service' } else { "virtus_ai_service_$Environment" }) + $NameSuffix }
if (-not $TablePrefix) { $TablePrefix = ($ModelService.Split('.')[-1]) -replace '-', '_' }
if ($MergeHistory -and -not $MoveFrom) { throw '-MergeHistory needs -MoveFrom (the schema the history comes from).' }
if ($MoveFrom -and -not $WarehouseId) { throw '-MoveFrom needs -WarehouseId (a SQL warehouse to run the clone/drop/undrop on).' }

$resourceName = "model-services/$ModelService"
$target       = "$CatalogName.$SchemaName"
$newParent    = "schemas/$target"
$newTable     = "$target.${TablePrefix}_payload"
$stageTable   = "$target.${TablePrefix}_payload_migrated"
$oldTable     = if ($MoveFrom) { "$MoveFrom.${TablePrefix}_payload" }

$repoRoot = Split-Path $PSScriptRoot -Parent
$tfDir    = Join-Path $repoRoot "envs/$Environment"
$workDir  = Join-Path ([IO.Path]::GetTempPath()) "inference-setup-$([guid]::NewGuid())"
New-Item -ItemType Directory -Path $workDir -WhatIf:$false | Out-Null

function Write-Step($msg) { Write-Host "`n=== $msg" -ForegroundColor Cyan }

function Invoke-Dbx {
    param([string[]] $Arguments, [switch] $AllowNotFound, [switch] $NoThrow)
    $WhatIfPreference = $false # internal temp files and CLI reads are never "what if"
    $errFile = Join-Path $workDir 'stderr.txt'
    $out = & databricks @Arguments -o json 2>$errFile
    if ($LASTEXITCODE -ne 0) {
        $text = ($out | Out-String) + (Get-Content -Raw -Path $errFile -ErrorAction SilentlyContinue)
        if ($AllowNotFound -and $text -match 'does not exist|NOT_FOUND|RESOURCE_DOES_NOT_EXIST') { return $null }
        if ($NoThrow) { return [pscustomobject]@{ failed = $true; error = $text.Trim() } }
        throw "databricks $($Arguments[0..1] -join ' ') failed:`n$text"
    }
    if ($out) { return ($out | Out-String | ConvertFrom-Json) }
}

function Write-JsonFile($name, $object) {
    $path = Join-Path $workDir $name
    $object | ConvertTo-Json -Depth 10 | Set-Content -Path $path -Encoding utf8 -WhatIf:$false
    return "@$path"
}

# Runs one SQL statement on the warehouse and returns its rows (arrays of strings).
function Invoke-Sql([string] $Statement) {
    $json = Write-JsonFile 'sql.json' @{ warehouse_id = $WarehouseId; statement = $Statement; wait_timeout = '50s'; on_wait_timeout = 'CONTINUE' }
    $r = Invoke-Dbx @('api', 'post', '/api/2.0/sql/statements', '--json', $json)
    while ($r.status.state -in 'PENDING', 'RUNNING') {
        Start-Sleep -Seconds 5
        $r = Invoke-Dbx @('api', 'get', "/api/2.0/sql/statements/$($r.statement_id)")
    }
    if ($r.status.state -ne 'SUCCEEDED') { throw "SQL failed ($($r.status.state)): $Statement`n$($r.status.error.message)" }
    return , @($r.result.data_array)
}

function Get-Service { Invoke-Dbx @('ai-gateway', 'get-model-service', $resourceName) }
function Show-Setting($label) {
    $it = (Get-Service).config.inference_table
    Write-Host "$label $(if ($it) { $it | ConvertTo-Json -Compress } else { '(no inference table)' })"
}
function Get-Table($name) { Invoke-Dbx @('tables', 'get', $name) -AllowNotFound }

# Sets the inference table parent; returns $null on success or the error text.
function Set-Parent {
    $svc  = Get-Service
    $json = Write-JsonFile 'update.json' @{ config = @{ inference_table = @{ parent = $newParent; table_name_prefix = $TablePrefix } } }
    $r = Invoke-Dbx @('ai-gateway', 'update-model-service', $resourceName, 'config.inference_table', '--etag', $svc.etag, '--json', $json) -NoThrow
    if ($r -and $r.failed) { return $r.error }
    return $null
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
        Remove-Item Env:DATABRICKS_TOKEN -ErrorAction SilentlyContinue -WhatIf:$false
        $env:DATABRICKS_AUTH_TYPE = 'azure-cli'
    }
    Write-Host "Signed in to $workspaceUrl as $((Invoke-Dbx @('current-user', 'me')).userName)"

    if ($GrantManageTo -and $PSCmdlet.ShouldProcess($ModelService, "Grant MANAGE to '$GrantManageTo'")) {
        Write-Step "Grant MANAGE on $ModelService to '$GrantManageTo'"
        $json = Write-JsonFile 'grant.json' @{ changes = @(@{ principal = $GrantManageTo; add = @('MANAGE') }) }
        Invoke-Dbx @('grants', 'update', 'model_service', $ModelService, '--json', $json) | Out-Null
        Write-Host 'Done.'
    }

    Write-Step "Current settings of $ModelService"
    $current = (Get-Service).config.inference_table
    Show-Setting 'Now:'
    if (-not (Invoke-Dbx @('schemas', 'get', $target) -AllowNotFound)) { throw "Target schema $target doesn't exist (or you can't see it). Create it first." }

    # ------------------------------------------------------------------
    if ($MergeHistory) {
        Write-Step "Merging history into $newTable"
        if (-not (Get-Table $newTable)) { throw "$newTable doesn't exist yet: the gateway creates it after the first logged request. Try again later." }
        $sources = @($stageTable, $oldTable) | Where-Object { Get-Table $_ }
        if (-not $sources) { Write-Host 'Nothing to merge: neither the staging table nor the old table exists.'; return }
        $union = ($sources | ForEach-Object { "SELECT * FROM $_" }) -join ' UNION ALL '
        $missing = "SELECT * FROM ($union) s WHERE NOT EXISTS (SELECT 1 FROM $newTable x WHERE x.request_id = s.request_id)"
        $n = (Invoke-Sql "SELECT count(DISTINCT request_id) FROM ($missing)")[0][0]
        Write-Host "Rows to copy (distinct request_id) from $($sources -join ' + '): $n"
        if ([long]$n -gt 0 -and $PSCmdlet.ShouldProcess($newTable, "Insert $n history rows")) {
            Invoke-Sql "INSERT INTO $newTable SELECT * EXCEPT (_rn) FROM (SELECT *, row_number() OVER (PARTITION BY request_id ORDER BY event_time) AS _rn FROM ($missing)) WHERE _rn = 1" | Out-Null
            Write-Host "Copied $n rows."
        }
        if ((Get-Table $stageTable) -and $PSCmdlet.ShouldProcess($stageTable, 'Drop the staging table')) {
            Invoke-Sql "DROP TABLE $stageTable" | Out-Null
            Write-Host "Dropped $stageTable."
        }
        Write-Host "`nAll done." -ForegroundColor Green
        return
    }

    # ------------------------------------------------------------------
    if ($current -and -not $current.is_deleted -and $current.parent -eq $newParent) {
        Write-Host "`nAlready logging to $target. Nothing to do." -ForegroundColor Green
        return
    }
    if (Get-Table $newTable) { throw "$newTable already exists. The gateway must create it itself: drop or rename it first (or use -MergeHistory if this is a move in progress)." }

    if (-not $MoveFrom) {
        if ($current -and -not $current.is_deleted) {
            throw "$ModelService already logs to $($current.parent -replace '^schemas/', ''). Use -MoveFrom $($current.parent -replace '^schemas/', '') to move it (keeps the history)."
        }
        Write-Step "Setting the inference table -> $newTable"
        if ($PSCmdlet.ShouldProcess($ModelService, "Log to $target (prefix $TablePrefix)")) {
            $err = Set-Parent
            if ($err) { throw "Setting the inference table failed:`n$err" }
            Show-Setting 'After:'
            Write-Host "`nAll done. The table appears after the first request is logged (can take up to an hour)." -ForegroundColor Green
        }
        return
    }

    # ------------------------------------------------------------------ move
    Write-Step "Moving the inference table: $oldTable -> $newTable"
    if (-not $current -or $current.parent -ne "schemas/$MoveFrom") { throw "$ModelService doesn't log to $MoveFrom (see 'Now' above). Check -MoveFrom." }
    $old = Get-Table $oldTable
    if (-not $old) { throw "$oldTable doesn't exist. If it was already dropped by an earlier run, UNDROP it first (UNDROP TABLE $oldTable) and run again." }
    if ($old.table_type -ne 'MANAGED') { throw "$oldTable is $($old.table_type), not MANAGED: UNDROP couldn't restore it, so the move would not be reversible. Stopping." }

    if (-not $PSCmdlet.ShouldProcess($ModelService, "Clone $oldTable to $stageTable, drop $oldTable, log to $target$(if (-not $DropOldTable) { ", then UNDROP $oldTable" })")) {
        Write-Host 'What if: on failure to set the new schema, the old table would be UNDROPped straight away.'
        return
    }

    Invoke-Sql "CREATE OR REPLACE TABLE $stageTable DEEP CLONE $oldTable" | Out-Null
    Write-Host "1. Cloned $oldTable to $stageTable."

    Invoke-Sql "DROP TABLE $oldTable" | Out-Null
    Write-Host "2. Dropped $oldTable (table ID $($old.table_id); UNDROP restores it within 7 days)."
    Start-Sleep -Seconds 5
    Show-Setting '   Gateway now:'

    $err = Set-Parent
    if ($err) {
        Write-Warning "3. Setting the new schema FAILED: $err"
        Invoke-Sql "UNDROP TABLE $oldTable" | Out-Null
        Write-Warning "   Rolled back: $oldTable undropped. The history copy $stageTable is still there (drop it, or keep it for the next try)."
        Show-Setting '   Gateway now:'
        throw 'Move failed and was rolled back.'
    }
    Show-Setting '3. Inference table set:'

    if (-not $DropOldTable) {
        Invoke-Sql "UNDROP TABLE $oldTable" | Out-Null
        Write-Host "4. Undropped $oldTable (the old schema is unchanged; the gateway now logs to $target)."
    }
    else {
        Write-Host "4. $oldTable left dropped (UNDROP TABLE $oldTable within 7 days restores it)."
    }

    Write-Host "`nNext: once the gateway has created $newTable (after the first logged request, up to an hour), run again with -MergeHistory." -ForegroundColor Green
}
finally {
    Remove-Item Env:DATABRICKS_TOKEN, Env:DATABRICKS_AUTH_TYPE, Env:DATABRICKS_HOST -ErrorAction SilentlyContinue -WhatIf:$false
    Remove-Item -Recurse -Force $workDir -ErrorAction SilentlyContinue -WhatIf:$false
}
