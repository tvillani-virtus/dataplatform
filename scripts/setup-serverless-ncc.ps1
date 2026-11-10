<#
.SYNOPSIS
  Gives Databricks serverless compute a private connection to the environment's
  data lake, using a network connectivity configuration (NCC):
    1. creates NCC  <prefix>-ncc-vrtdp-<env>-001  in the environment's region
    2. adds private endpoint rules to the data lake (dfs + blob)
    3. approves the resulting private endpoint connections on the data lake
    4. attaches the NCC to the environment's workspace

.DESCRIPTION
  Safe to re-run: existing NCC, rules and approvals are reused.

  Needs:
    - az login as someone who is a Databricks ACCOUNT admin and can approve
      private endpoint connections on the data lake (e.g. subscription Owner).
      No personal access token: account-level APIs use Entra ID sign-in.
    - Terraform outputs for envs/<env> (run terraform init there first).

  Serverless compute picks up a newly attached NCC within about 10 minutes.

  Why not Terraform: the Terraform Databricks provider is currently blocked on
  VIRTUS laptops by a Defender Attack Surface Reduction rule.

.EXAMPLE
  .\scripts\setup-serverless-ncc.ps1 -Environment dev -AccountId 77591c64-25ed-4a12-afb9-8dcf68c0e712
#>
[CmdletBinding()]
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
New-Item -ItemType Directory -Path $workDir | Out-Null

function Write-Step($msg) { Write-Host "`n=== $msg" -ForegroundColor Cyan }

function Invoke-Dbx {
    param([string[]] $Arguments)
    $out = & databricks @Arguments -o json 2>&1
    if ($LASTEXITCODE -ne 0) { throw "databricks $($Arguments[0..2] -join ' ') failed:`n$($out | Out-String)" }
    if ($out) { return ($out | Out-String | ConvertFrom-Json) }
}

function Write-JsonFile($name, $object) {
    $path = Join-Path $workDir $name
    $object | ConvertTo-Json -Depth 10 | Set-Content -Path $path -Encoding utf8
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
    $region      = $tf.location.value
    $prefix      = $tf.name_prefix.value
    if (-not ($workspaceId -and $lakeId -and $region -and $prefix)) { throw 'Missing Terraform outputs; run terraform apply in envs/<env> first.' }
    $nccName = "$prefix-ncc-vrtdp-$Environment-001"

    Write-Host "Workspace ID: $workspaceId"
    Write-Host "Region:       $region"
    Write-Host "Data lake:    $lakeId"
    Write-Host "NCC:          $nccName"

    # --- Account-level sign-in (Entra ID via az login) ---------------------
    Remove-Item Env:DATABRICKS_TOKEN -ErrorAction SilentlyContinue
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
    else {
        $json = Write-JsonFile 'ncc.json' @{ name = $nccName; region = $region }
        $ncc = Invoke-Dbx @('account', 'network-connectivity', 'create-network-connectivity-configuration', '--json', $json)
        Write-Host 'Created.'
    }
    $nccId = $ncc.network_connectivity_config_id
    Write-Host "NCC ID: $nccId"

    # --- 2. Private endpoint rules ----------------------------------------
    Write-Step '2. Private endpoint rules to the data lake'
    $rules = @(Invoke-Dbx @('account', 'network-connectivity', 'list-private-endpoint-rules', $nccId))
    foreach ($group in $GroupIds) {
        $existing = $rules | Where-Object { $_.resource_id -eq $lakeId -and $_.group_id -eq $group }
        if ($existing) {
            Write-Host "$group : already exists ($($existing.connection_state))."
        }
        else {
            $json = Write-JsonFile "rule-$group.json" @{ resource_id = $lakeId; group_id = $group }
            Invoke-Dbx @('account', 'network-connectivity', 'create-private-endpoint-rule', $nccId, '--json', $json) | Out-Null
            Write-Host "$group : created."
        }
    }

    # --- 3. Approve the private endpoint connections on the data lake --------
    Write-Step '3. Approving private endpoint connections on the data lake'
    $deadline = (Get-Date).AddMinutes($ApprovalTimeoutMinutes)
    do {
        $rules = @(Invoke-Dbx @('account', 'network-connectivity', 'list-private-endpoint-rules', $nccId)) |
            Where-Object { $_.resource_id -eq $lakeId -and $GroupIds -contains $_.group_id }
        $connections = az network private-endpoint-connection list --id $lakeId -o json | ConvertFrom-Json

        $waiting = 0
        foreach ($rule in $rules) {
            if (-not $rule.endpoint_name) { $waiting++; continue }
            # Only approve the connection that belongs to this rule's endpoint.
            $conn = $connections | Where-Object { $_.properties.privateEndpoint.id -like "*/$($rule.endpoint_name)" }
            if (-not $conn) { $waiting++; continue }
            $status = $conn.properties.privateLinkServiceConnectionState.status
            if ($status -eq 'Pending') {
                az network private-endpoint-connection approve --id $conn.id --description "Databricks serverless ($nccName)" -o none
                Write-Host "$($rule.group_id) : approved $($rule.endpoint_name)."
            }
            elseif ($status -eq 'Approved') {
                Write-Host "$($rule.group_id) : already approved."
            }
            else {
                throw "$($rule.group_id) : connection is '$status' - check it in the portal."
            }
        }
        if ($waiting -gt 0) {
            if ((Get-Date) -gt $deadline) { throw "Timed out waiting for Databricks to create $waiting private endpoint(s). Re-run the script later." }
            Write-Host "Waiting for Databricks to create $waiting private endpoint(s)..."
            Start-Sleep -Seconds 20
        }
    } while ($waiting -gt 0)

    # --- 4. Attach the NCC to the workspace ----------------------------------
    Write-Step "4. Attaching the NCC to workspace $workspaceId"
    $ws = Invoke-Dbx @('account', 'workspaces', 'get', $workspaceId)
    if ($ws.network_connectivity_config_id -eq $nccId) {
        Write-Host 'Already attached.'
    }
    else {
        $json = Write-JsonFile 'workspace.json' @{ network_connectivity_config_id = $nccId }
        Invoke-Dbx @('account', 'workspaces', 'update', $workspaceId, '--json', $json) | Out-Null
        Write-Host 'Attached. Serverless compute picks this up within about 10 minutes.'
    }

    Write-Step 'Private endpoint rules now'
    Invoke-Dbx @('account', 'network-connectivity', 'list-private-endpoint-rules', $nccId) |
        ForEach-Object { '{0,-5} {1,-12} {2}' -f $_.group_id, $_.connection_state, $_.endpoint_name }

    Write-Host "`nAll done." -ForegroundColor Green
}
finally {
    foreach ($v in $saved.Keys) { [Environment]::SetEnvironmentVariable($v, $saved[$v]) }
    Remove-Item -Recurse -Force $workDir -ErrorAction SilentlyContinue
}
