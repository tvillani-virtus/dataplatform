<#
.SYNOPSIS
  Gives Databricks serverless compute a private connection to the environment's
  data lake and Zerobus landing storage, using a network connectivity
  configuration (NCC):
    1. creates NCC  ncc-central-<env>-<location>  in the environment's region
    2. adds private endpoint rules (dfs + blob) to both storage accounts
    3. approves the resulting private endpoint connections on them
    4. attaches the NCC to the environment's workspace

.DESCRIPTION
  Safe to re-run: existing NCC, rules and approvals are reused.

  Needs:
    - az login as someone who is a Databricks ACCOUNT admin and can approve
      private endpoint connections on the storage accounts (e.g. subscription Owner).
      No personal access token: account-level APIs use Entra ID sign-in.
    - Terraform outputs for envs/<env> (run terraform init there first).

  Serverless compute picks up a newly attached NCC within about 10 minutes.

  Why not Terraform: the Terraform Databricks provider is currently blocked on
  VIRTUS laptops by a Defender Attack Surface Reduction rule.

.EXAMPLE
  .\scripts\setup-serverless-ncc.ps1 -Environment dev -AccountId 77591c64-25ed-4a12-afb9-8dcf68c0e712
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter(Mandatory)] [ValidateSet('dev', 'test', 'prod')] [string] $Environment,
    [Parameter(Mandatory)] [string] $AccountId,
    [string[]] $GroupIds = @('dfs', 'blob'),
    [int] $ApprovalTimeoutMinutes = 10
)

$ErrorActionPreference = 'Stop'
$repoRoot = Split-Path $PSScriptRoot -Parent
$tfDir    = Join-Path $repoRoot "envs/$Environment"
$workDir  = Join-Path ([IO.Path]::GetTempPath()) "ncc-setup-$([guid]::NewGuid())"
New-Item -ItemType Directory -Path $workDir -WhatIf:$false | Out-Null

function Write-Step($msg) { Write-Host "`n=== $msg" -ForegroundColor Cyan }

function Invoke-Dbx {
    param([string[]] $Arguments)
    $WhatIfPreference = $false # internal temp files and CLI reads are never "what if"
    $out = & databricks @Arguments -o json 2>&1
    if ($LASTEXITCODE -ne 0) { throw "databricks $($Arguments[0..2] -join ' ') failed:`n$($out | Out-String)" }
    if ($out) { return ($out | Out-String | ConvertFrom-Json) }
}

function Write-JsonFile($name, $object) {
    $path = Join-Path $workDir $name
    $object | ConvertTo-Json -Depth 10 | Set-Content -Path $path -Encoding utf8 -WhatIf:$false
    return "@$path"
}

# Saved Databricks settings in this session, restored at the end.
$saved = @{}
foreach ($v in 'DATABRICKS_HOST', 'DATABRICKS_ACCOUNT_ID', 'DATABRICKS_AUTH_TYPE', 'DATABRICKS_TOKEN') {
    $saved[$v] = [Environment]::GetEnvironmentVariable($v)
}

try {
    # --- Settings from Terraform -------------------------------------------
    Write-Step "Reading Terraform outputs for $Environment"
    $tf = terraform "-chdir=$tfDir" output -json | ConvertFrom-Json
    $workspaceId = [string]$tf.databricks_workspace_id.value
    $lakeId      = $tf.lake_storage_account_id.value
    $landingId   = $tf.landing_storage_account_id.value
    $aiId        = $tf.ai_storage_account_id.value   # null unless the environment has the AI storage account (prod)
    $remoteIds   = @($tf.remote_storage_account_ids.value | Where-Object { $_ }) # other environments' storage read from here (dev/test: the prod lake)
    $region      = $tf.location.value
    $suffix      = $tf.name_suffix.value
    if (-not ($workspaceId -and $lakeId -and $landingId -and $region -and $suffix)) { throw 'Missing Terraform outputs; run terraform apply in envs/<env> first.' }
    $nccName = "ncc-central-$suffix"   # e.g. ncc-central-dev-uksouth

    Write-Host "Workspace ID: $workspaceId"
    Write-Host "Region:       $region"
    Write-Host "Data lake:    $lakeId"
    Write-Host "Landing:      $landingId"
    Write-Host "NCC:          $nccName"

    # --- Account-level sign-in (Entra ID via az login) ---------------------
    Remove-Item Env:DATABRICKS_TOKEN -ErrorAction SilentlyContinue -WhatIf:$false
    $env:DATABRICKS_HOST       = 'https://accounts.azuredatabricks.net'
    $env:DATABRICKS_ACCOUNT_ID = $AccountId
    $env:DATABRICKS_AUTH_TYPE  = 'azure-cli'

    # --- 1. NCC ----------------------------------------------------------------
    Write-Step "1. Network connectivity configuration $nccName"
    $ncc = @(Invoke-Dbx @('account', 'network-connectivity', 'list-network-connectivity-configurations')) |
        Where-Object { $_.name -eq $nccName } | Select-Object -First 1
    if ($ncc) {
        Write-Host 'Already exists - reusing it.'
    }
    elseif ($PSCmdlet.ShouldProcess($nccName, "Create network connectivity configuration in $region")) {
        $json = Write-JsonFile 'ncc.json' @{ name = $nccName; region = $region }
        $ncc = Invoke-Dbx @('account', 'network-connectivity', 'create-network-connectivity-configuration', '--json', $json)
        Write-Host 'Created.'
    }

    if (-not $ncc) {
        # Dry run and the NCC doesn't exist yet: nothing more can be checked.
        $ws = Invoke-Dbx @('account', 'workspaces', 'get', $workspaceId)
        Write-Host "Workspace $workspaceId currently has NCC: $(if ($ws.network_connectivity_config_id) { $ws.network_connectivity_config_id } else { '(none)' })"
        foreach ($id in @(@($lakeId, $landingId, $aiId) + $remoteIds | Where-Object { $_ })) {
            foreach ($group in $GroupIds) { Write-Host "What if: would add a private endpoint rule $(($id -split '/')[-1]) $group, then approve it on the storage account." }
        }
        Write-Host "What if: would attach $nccName to workspace $workspaceId."
        return
    }
    $nccId = $ncc.network_connectivity_config_id
    Write-Host "NCC ID: $nccId"

    # --- 2. Private endpoint rules ----------------------------------------
    # Data lake, plus the Zerobus landing account (Zerobus itself doesn't use
    # these endpoints; the serverless jobs and pipelines that read landing do).
    # And the AI storage account where there is one (serverless reads of the AI
    # catalog; the gateway's logging itself doesn't use these).
    # Plus other environments' storage read from here (dev/test read the prod
    # lake through virtus_lakehouse, bound read-only); approving those needs
    # rights on the other subscription too.
    $storageIds = @(@($lakeId, $landingId, $aiId) + $remoteIds | Where-Object { $_ })
    function Get-AccountName($id) { ($id -split '/')[-1] }

    Write-Step '2. Private endpoint rules to the storage accounts'
    $rules = @(Invoke-Dbx @('account', 'network-connectivity', 'list-private-endpoint-rules', $nccId))
    foreach ($storageId in $storageIds) {
        $account = Get-AccountName $storageId
        foreach ($group in $GroupIds) {
            $existing = $rules | Where-Object { $_.resource_id -eq $storageId -and $_.group_id -eq $group }
            if ($existing) {
                Write-Host "$account $group : already exists ($($existing.connection_state))."
            }
            elseif ($PSCmdlet.ShouldProcess("$nccName", "Add private endpoint rule $account $group")) {
                $json = Write-JsonFile "rule-$account-$group.json" @{ resource_id = $storageId; group_id = $group }
                Invoke-Dbx @('account', 'network-connectivity', 'create-private-endpoint-rule', $nccId, '--json', $json) | Out-Null
                Write-Host "$account $group : created."
            }
        }
    }

    # --- 3. Approve the private endpoint connections on the storage accounts --
    Write-Step '3. Approving private endpoint connections on the storage accounts'
    $deadline = (Get-Date).AddMinutes($ApprovalTimeoutMinutes)
    if ($WhatIfPreference) { Write-Host 'What if: would approve the pending connections (skipped in a dry run).' }
    else { do {
        $allRules = @(Invoke-Dbx @('account', 'network-connectivity', 'list-private-endpoint-rules', $nccId))
        $waiting = 0
        foreach ($storageId in $storageIds) {
            $account     = Get-AccountName $storageId
            $rules       = $allRules | Where-Object { $_.resource_id -eq $storageId -and $GroupIds -contains $_.group_id }
            $connections = az network private-endpoint-connection list --id $storageId -o json | ConvertFrom-Json
            if ($LASTEXITCODE -ne 0) { throw "Couldn't list private endpoint connections on $account." }

            foreach ($rule in $rules) {
                if (-not $rule.endpoint_name) { $waiting++; continue }
                # Only approve the connection that belongs to this rule's endpoint.
                $conn = $connections | Where-Object { $_.properties.privateEndpoint.id -like "*/$($rule.endpoint_name)" }
                if (-not $conn) { $waiting++; continue }
                $status = $conn.properties.privateLinkServiceConnectionState.status
                if ($status -eq 'Pending') {
                    az network private-endpoint-connection approve --id $conn.id --description "Databricks serverless ($nccName)" -o none
                    Write-Host "$account $($rule.group_id) : approved $($rule.endpoint_name)."
                }
                elseif ($status -eq 'Approved') {
                    Write-Host "$account $($rule.group_id) : already approved."
                }
                else {
                    throw "$account $($rule.group_id) : connection is '$status' - check it in the portal."
                }
            }
        }
        if ($waiting -gt 0) {
            if ((Get-Date) -gt $deadline) { throw "Timed out waiting for Databricks to create $waiting private endpoint(s). Re-run the script later." }
            Write-Host "Waiting for Databricks to create $waiting private endpoint(s)..."
            Start-Sleep -Seconds 20
        }
    } while ($waiting -gt 0) }

    # --- 4. Attach the NCC to the workspace ----------------------------------
    Write-Step "4. Attaching the NCC to workspace $workspaceId"
    $ws = Invoke-Dbx @('account', 'workspaces', 'get', $workspaceId)
    if ($ws.network_connectivity_config_id -eq $nccId) {
        Write-Host 'Already attached.'
    }
    elseif ($PSCmdlet.ShouldProcess("workspace $workspaceId", "Attach $nccName (currently: $(if ($ws.network_connectivity_config_id) { $ws.network_connectivity_config_id } else { 'none' }))")) {
        $json = Write-JsonFile 'workspace.json' @{ network_connectivity_config_id = $nccId }
        Invoke-Dbx @('account', 'workspaces', 'update', $workspaceId, '--json', $json) | Out-Null
        Write-Host 'Attached. Serverless compute picks this up within about 10 minutes.'
    }

    Write-Step 'Private endpoint rules now'
    Invoke-Dbx @('account', 'network-connectivity', 'list-private-endpoint-rules', $nccId) |
        ForEach-Object { '{0,-24} {1,-5} {2,-12} {3}' -f ($_.resource_id -split '/')[-1], $_.group_id, $_.connection_state, $_.endpoint_name }

    Write-Host "`nAll done." -ForegroundColor Green
}
finally {
    foreach ($v in $saved.Keys) { [Environment]::SetEnvironmentVariable($v, $saved[$v]) }
    Remove-Item -Recurse -Force $workDir -ErrorAction SilentlyContinue -WhatIf:$false
}
