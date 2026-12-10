<#
.SYNOPSIS
  Cutover between an old and a rebuilt environment that share the Unity
  Catalog metastore: swaps the Unity Catalog names in one go:
    1. old objects get _old  (virtus_lakehouse_dev -> virtus_lakehouse_dev_old, ...)
    2. new objects lose _new (virtus_lakehouse_dev_new -> virtus_lakehouse_dev, ...)
    3. the new catalogs, external locations and storage credential (plus the
       landing ones) are bound to the new workspace only, so nothing left in the
       old workspace can use them under their plain names
  -Rollback reverses all three, as long as the _old objects still exist.

.DESCRIPTION
  Objects handled (catalogs, external locations, storage credential), dev names:
    virtus_lakehouse_dev, virtus_ai_service, el_lakehouse_dev, el_ai_dev,
    sc_lakehouse_dev
  test/prod: virtus_lakehouse_<env>, virtus_ai_service_<env>, el_lakehouse_<env>,
  el_ai_<env>, sc_lakehouse_<env> (only needed if test/prod are ever rebuilt
  next to an old copy; pass -OldLakeAccount).
  Grants and ownership move with the objects; data and storage paths don't
  change.

  DEV STATUS: the dev cutover was done on 7 Dec 2026 and the _old objects were
  dropped afterwards. Running it for dev now only reports "done" and checks the
  catalog bindings; -Rollback refuses, because there is nothing to roll back to.

  Run it only in the agreed cutover window, after every job, pipeline and
  Zerobus producer in the old workspace is stopped and the final data top-up is
  done (docs/migration-to-new-dev.md, section 5). Renaming a catalog breaks
  everything that refers to it by name.

  Safety:
    - Checks every object before changing anything: which one is old and which
      is new is decided from its storage (old lake account vs the new one) or,
      for the credential, its access connector. If anything doesn't match an
      expected state, it stops without changing anything.
    - Safe to re-run: steps already done are skipped, so a run that stopped
      halfway can be finished (or rolled back) by running it again.
    - Run with -WhatIf first.

  Needs: az login as the owner of these objects or a metastore admin (the adm
  account), and the Terraform outputs of envs/dev.

  Afterwards (platform side): move the gateway inference tables to the new AI
  catalog (scripts/setup-inference-table.ps1 -MoveFrom), and consider making
  the lakehouse catalog the new workspace's default catalog.

.EXAMPLE
  .\scripts\cutover-rename.ps1 -WhatIf
  .\scripts\cutover-rename.ps1
  .\scripts\cutover-rename.ps1 -Rollback -WhatIf
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [ValidateSet('dev', 'test', 'prod')] [string] $Environment = 'dev',
    [switch] $Rollback,
    [switch] $SkipBinding,     # rename only, don't bind the catalogs to the new workspace
    [string] $TokenFile,       # optional: without it, your az login is used
    [string] $OldLakeAccount   # the old environment's data lake; dev default: muksstvrtdpdevlake001
)

$ErrorActionPreference = 'Stop'
if (-not $OldLakeAccount) {
    if ($Environment -ne 'dev') { throw "-OldLakeAccount is required for $Environment (the old environment's data lake account)." }
    $OldLakeAccount = 'muksstvrtdpdevlake001'
}
$repoRoot = Split-Path $PSScriptRoot -Parent
$tfDir    = Join-Path $repoRoot "envs/$Environment"
$workDir  = Join-Path ([IO.Path]::GetTempPath()) "cutover-$([guid]::NewGuid())"
New-Item -ItemType Directory -Path $workDir -WhatIf:$false | Out-Null

function Write-Step($msg) { Write-Host "`n=== $msg" -ForegroundColor Cyan }

function Invoke-Dbx {
    param([string[]] $Arguments, [switch] $AllowNotFound)
    $WhatIfPreference = $false # internal temp files and CLI reads are never "what if"
    $errFile = Join-Path $workDir 'stderr.txt'
    $out = & databricks @Arguments -o json 2>$errFile
    if ($LASTEXITCODE -ne 0) {
        $text = ($out | Out-String) + (Get-Content -Raw -Path $errFile -ErrorAction SilentlyContinue)
        if ($AllowNotFound -and $text -match 'does not exist|NOT_FOUND|RESOURCE_DOES_NOT_EXIST') { return $null }
        throw "databricks $($Arguments[0..2] -join ' ') failed:`n$text"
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
    $workspaceUrl      = $tf.databricks_workspace_url.value
    $workspaceId       = [long]$tf.databricks_workspace_id.value
    $newLakeAccount    = $tf.lake_storage_account_name.value
    $accessConnectorId = $tf.access_connector_id.value
    if (-not ($workspaceUrl -and $workspaceId -and $newLakeAccount -and $accessConnectorId)) { throw "Missing Terraform outputs for envs/$Environment." }
    Write-Host "New workspace: $workspaceUrl ($workspaceId)"
    Write-Host "Old lake:      $OldLakeAccount"
    Write-Host "New lake:      $newLakeAccount"
    Write-Host "Direction:     $(if ($Rollback) { 'ROLLBACK (back to _new / plain old names)' } else { 'cutover (old -> _old, new -> plain)' })"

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
    Write-Host "Signed in as $((Invoke-Dbx @('current-user', 'me')).userName)"

    # ---------------------------------------------------------------------
    # What we rename, and how to tell the old object from the new one
    # ---------------------------------------------------------------------
    $e = $Environment
    $aiCatalog      = if ($e -eq 'prod') { 'virtus_ai_service' } else { "virtus_ai_service_$e" } # dev: virtus_ai_service_dev since 10 Dec 2026
    $landingCatalog = "virtus_landing_$e"
    $objects = @(
        @{ cli = 'catalogs';            kind = 'catalog';            plain = "virtus_lakehouse_$e" }
        @{ cli = 'catalogs';            kind = 'catalog';            plain = $aiCatalog }
        @{ cli = 'external-locations';  kind = 'external location';  plain = "el_lakehouse_$e" }
        @{ cli = 'external-locations';  kind = 'external location';  plain = "el_ai_$e" }
        @{ cli = 'storage-credentials'; kind = 'storage credential'; plain = "sc_lakehouse_$e" }
    )

    # 'old', 'new' or 'unknown' for an existing object
    function Get-Generation($o, $item) {
        switch ($o.cli) {
            'catalogs'            { $where = "$($item.storage_root)" }
            'external-locations'  { $where = "$($item.url)" }
            'storage-credentials' { return $(if ($item.azure_managed_identity.access_connector_id -eq $accessConnectorId) { 'new' } else { 'old' }) }
        }
        if ($where -match "@$([regex]::Escape($newLakeAccount))\.") { return 'new' }
        if ($where -match "@$([regex]::Escape($OldLakeAccount))\.") { return 'old' }
        return 'unknown'
    }

    # Current state of one object across its three possible names
    function Get-State($o) {
        $s = [ordered]@{}
        foreach ($suffix in '', '_old', '_new') {
            $item = Invoke-Dbx @($o.cli, 'get', "$($o.plain)$suffix") -AllowNotFound
            $s[$suffix] = if ($item) { Get-Generation $o $item } else { $null }
        }
        # Recognised states (name -> generation found there)
        $before = ($s[''] -eq 'old') -and ($s['_new'] -eq 'new') -and (-not $s['_old'])
        $half   = ($s['_old'] -eq 'old') -and ($s['_new'] -eq 'new') -and (-not $s[''])
        $after  = ($s['_old'] -eq 'old') -and ($s[''] -eq 'new') -and (-not $s['_new'])
        $done   = (-not $s['_old']) -and ($s[''] -eq 'new') -and (-not $s['_new'])  # cut over, old object dropped
        $name = if ($before) { 'before' } elseif ($half) { 'halfway' } elseif ($after) { 'after' } elseif ($done) { 'done' } else { 'UNEXPECTED' }
        return [pscustomobject]@{ object = $o; state = $name; detail = $s }
    }

    Write-Step 'Checking every object before changing anything'
    $states = foreach ($o in $objects) { Get-State $o }
    foreach ($st in $states) {
        $d = $st.detail
        '{0,-20} {1,-22} {2,-10}  plain:{3,-4} _old:{4,-4} _new:{5,-4}' -f $st.object.kind, $st.object.plain, $st.state,
            ($d[''] ?? '-'), ($d['_old'] ?? '-'), ($d['_new'] ?? '-')
    }
    Write-Host "(before = not cut over yet, halfway = stopped between the renames, after = cut over, done = cut over and the old object dropped)"
    $bad = @($states | Where-Object { $_.state -eq 'UNEXPECTED' })
    if ($bad) { throw "Stopped, nothing changed: $($bad.object.plain -join ', ') not in an expected state (see above)." }

    $dropped = @($states | Where-Object { $_.state -eq 'done' })
    if ($Rollback -and $dropped) {
        throw ("Rollback not possible, nothing changed: the old $($dropped.object.plain -join ', ') no longer exist(s) (dropped after the cutover), " +
               "so there is nothing to give the plain names back to. The new objects keep the plain names.")
    }
    if (-not $Rollback -and @($states | Where-Object { $_.state -notin 'after', 'done' }).Count -eq 0) {
        Write-Host "`nThe cutover is already complete$(if ($dropped) { ', and the old objects have been dropped' }). No renames needed; checking the catalog bindings only." -ForegroundColor Green
    }

    function Rename($o, $from, $to) {
        if ($PSCmdlet.ShouldProcess("$($o.kind) $from", "Rename to $to")) {
            Invoke-Dbx @($o.cli, 'update', $from, '--new-name', $to) | Out-Null
            Write-Host "Renamed $($o.kind) $from -> $to"
        }
    }

    # Securables bound to the new workspace only after the cutover. Catalogs, and also
    # the external locations and the storage credential (these are metastore-wide too,
    # so without a binding the old workspace still sees them). "match" says how to tell
    # new from old (index into $objects); the landing ones only exist in the new
    # environment.
    $bound = @(
        @{ type = 'catalog';            cli = 'catalogs';            name = $objects[0].plain; match = 0; isolated = 'ISOLATED';                open = 'OPEN' }
        @{ type = 'catalog';            cli = 'catalogs';            name = $aiCatalog;        match = 0; isolated = 'ISOLATED';                open = 'OPEN' }
        @{ type = 'catalog';            cli = 'catalogs';            name = $landingCatalog;   match = -1; isolated = 'ISOLATED';               open = 'OPEN' }
        @{ type = 'external_location';  cli = 'external-locations';  name = $objects[2].plain; match = 2; isolated = 'ISOLATION_MODE_ISOLATED'; open = 'ISOLATION_MODE_OPEN' }
        @{ type = 'external_location';  cli = 'external-locations';  name = $objects[3].plain; match = 2; isolated = 'ISOLATION_MODE_ISOLATED'; open = 'ISOLATION_MODE_OPEN' }
        @{ type = 'external_location';  cli = 'external-locations';  name = "el_landing_$e";   match = -1; isolated = 'ISOLATION_MODE_ISOLATED'; open = 'ISOLATION_MODE_OPEN' }
        @{ type = 'storage_credential'; cli = 'storage-credentials'; name = $objects[4].plain; match = 4; isolated = 'ISOLATION_MODE_ISOLATED'; open = 'ISOLATION_MODE_OPEN' }
    )
    function Test-IsNew($b, $item) { $item -and (($b.match -lt 0) -or ((Get-Generation $objects[$b.match] $item) -eq 'new')) }
    function Test-Isolated($item) { "$($item.isolation_mode)" -match 'ISOLATED$' }

    if (-not $Rollback) {
        # 1. old -> _old
        Write-Step '1. Old objects get _old'
        foreach ($st in $states | Where-Object { $_.state -eq 'before' }) { Rename $st.object $st.object.plain "$($st.object.plain)_old" }
        # 2. _new -> plain
        Write-Step '2. New objects lose _new'
        foreach ($st in $states | Where-Object { $_.state -in 'before', 'halfway' }) { Rename $st.object "$($st.object.plain)_new" $st.object.plain }

        # 3. bind the new catalogs, external locations and credential to the new workspace only
        if (-not $SkipBinding) {
            Write-Step "3. Binding the new catalogs, external locations and storage credential to workspace $workspaceId only"
            foreach ($b in $bound) {
                $what = "$($b.type -replace '_', ' ') $($b.name)"
                $item = Invoke-Dbx @($b.cli, 'get', $b.name) -AllowNotFound
                # Only ever bind a NEW object (never lock the old one to the new workspace).
                $isNew = Test-IsNew $b $item
                if (-not $isNew -and $WhatIfPreference) { Write-Host "What if: after the renames, would bind the new $what to workspace $workspaceId and isolate it."; continue }
                if (-not $isNew) { throw "Stopped before binding: $what is not the new one. Check the renames above." }
                if (Test-Isolated $item) { Write-Host "$what : already bound."; continue }
                if ($PSCmdlet.ShouldProcess($what, "Bind to workspace $workspaceId (read/write) and isolate")) {
                    # Add the binding first, so we never lock ourselves out.
                    $json = Write-JsonFile 'bind.json' @{ add = @(@{ workspace_id = $workspaceId; binding_type = 'BINDING_TYPE_READ_WRITE' }) }
                    Invoke-Dbx @('workspace-bindings', 'update-bindings', $b.type, $b.name, '--json', $json) | Out-Null
                    Invoke-Dbx @($b.cli, 'update', $b.name, '--isolation-mode', $b.isolated) | Out-Null
                    Write-Host "$what : bound to the new workspace only."
                }
            }
        }
    }
    else {
        # 3. open up first (objects still have their plain names)
        Write-Step '3. Opening the catalogs, external locations and storage credential to all workspaces again'
        foreach ($b in $bound) {
            $what = "$($b.type -replace '_', ' ') $($b.name)"
            $item = Invoke-Dbx @($b.cli, 'get', $b.name) -AllowNotFound
            if (-not (Test-IsNew $b $item)) { continue } # missing, or the plain name is the old object again
            if (-not (Test-Isolated $item)) { Write-Host "$what : already open."; continue }
            if ($PSCmdlet.ShouldProcess($what, 'Set OPEN (all workspaces)')) {
                Invoke-Dbx @($b.cli, 'update', $b.name, '--isolation-mode', $b.open) | Out-Null
                Write-Host "$what : open again."
            }
        }
        # 2. plain -> _new
        Write-Step '2. New objects get _new back'
        foreach ($st in $states | Where-Object { $_.state -eq 'after' }) { Rename $st.object $st.object.plain "$($st.object.plain)_new" }
        # 1. _old -> plain
        Write-Step '1. Old objects get their plain names back'
        foreach ($st in $states | Where-Object { $_.state -in 'after', 'halfway' }) { Rename $st.object "$($st.object.plain)_old" $st.object.plain }
    }

    if (-not $WhatIfPreference) {
        Write-Step 'Now'
        foreach ($o in $objects) { $st = Get-State $o; '{0,-20} {1,-22} {2}' -f $o.kind, $o.plain, $st.state }
    }

    Write-Host "`nAll done." -ForegroundColor Green
    if (-not $Rollback -and -not $WhatIfPreference -and @($states | Where-Object { $_.state -in 'before', 'halfway' })) {
        Write-Host "Next (platform side): move the gateway inference tables to the new $aiCatalog (setup-inference-table.ps1 -MoveFrom)."
    }
}
finally {
    Remove-Item Env:DATABRICKS_TOKEN, Env:DATABRICKS_AUTH_TYPE, Env:DATABRICKS_HOST -ErrorAction SilentlyContinue -WhatIf:$false
    Remove-Item -Recurse -Force $workDir -ErrorAction SilentlyContinue -WhatIf:$false
}
