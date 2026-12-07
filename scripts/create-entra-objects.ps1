<#
.SYNOPSIS
  Creates the Entra ID objects for the test and production environments,
  copied from development:
    - service principal (app registration) sp-databricks-<env>-uksouth
    - every security group whose name starts with "Data Platform (Development)",
      recreated as "Data Platform (Test) ..." and "Data Platform (Production) ..."

.DESCRIPTION
  The development groups are read when the script runs, so new dev groups are
  picked up automatically. For each group the description is copied (with
  Development replaced by Test/Production) and the owners are copied.
  MEMBERS ARE NOT COPIED: test and production access should be granted on
  purpose.

  The service principal is created without a secret or certificate. Add one
  later, when it is needed (see scripts/connect-sp.ps1).

  Safe to re-run: groups and apps that already exist are left as they are.
  Run with -WhatIf first to see what would be created.

  Sign-in: uses your `az login` (Microsoft Graph). Your account needs rights
  to create groups and app registrations (for example Groups Administrator
  plus Application Developer, or Cloud Application Administrator).

.EXAMPLE
  .\scripts\create-entra-objects.ps1 -WhatIf
  .\scripts\create-entra-objects.ps1
  .\scripts\create-entra-objects.ps1 -Environment test
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [ValidateSet('test', 'prod')] [string[]] $Environment = @('test', 'prod'),
    [string] $Region = 'uksouth'
)

$ErrorActionPreference = 'Stop'
$labels     = @{ dev = 'Development'; test = 'Test'; prod = 'Production' }
$sourceName = "Data Platform ($($labels.dev))"
$graph      = 'https://graph.microsoft.com/v1.0'

# --- Microsoft Graph access (token kept in memory, never printed) ----------
$token = az account get-access-token --resource-type ms-graph --query accessToken -o tsv
if ($LASTEXITCODE -ne 0 -or -not $token) { throw 'Could not get a Microsoft Graph token. Run az login first.' }
$headers = @{ Authorization = "Bearer $token"; 'Content-Type' = 'application/json' }

function Invoke-Graph([string] $Method, [string] $Path, $Body) {
    $params = @{ Method = $Method; Uri = "$graph$Path"; Headers = $headers }
    if ($Body) { $params.Body = ($Body | ConvertTo-Json -Depth 5) }
    Invoke-RestMethod @params
}

# Returns all items, following paging links.
function Get-GraphAll([string] $Path) {
    $uri = "$graph$Path"
    while ($uri) {
        $page = Invoke-RestMethod -Method GET -Uri $uri -Headers $headers
        $page.value
        $uri = $page.'@odata.nextLink'
    }
}

function Get-ByName([string] $Collection, [string] $Name) {
    $escaped = $Name.Replace("'", "''")
    $filter  = [uri]::EscapeDataString("displayName eq '$escaped'")
    @(Get-GraphAll "/$Collection`?`$filter=$filter")
}

# mailNickname is required by Graph even for security groups: letters, digits, hyphens.
function New-MailNickname([string] $Name) {
    (($Name.ToLower() -replace '[^a-z0-9]+', '-').Trim('-'))
}

function Write-Step($msg) { Write-Host "`n=== $msg" -ForegroundColor Cyan }

# --- Read the development groups -----------------------------------------
Write-Step "Reading groups that start with '$sourceName'"
$filter = [uri]::EscapeDataString("startswith(displayName,'$sourceName')")
$sourceGroups = @(Get-GraphAll "/groups?`$filter=$filter&`$select=id,displayName,description,securityEnabled,mailEnabled,isAssignableToRole")
if (-not $sourceGroups) { throw "No groups found starting with '$sourceName'." }
$sourceGroups | Sort-Object displayName | ForEach-Object { Write-Host "  $($_.displayName)" }

$sourceApp = Get-ByName 'applications' "sp-databricks-dev-$Region" | Select-Object -First 1
if ($sourceApp) { Write-Host "Development service principal found: $($sourceApp.displayName)" }

foreach ($envName in $Environment) {
    $label = $labels[$envName]

    # --- Groups ------------------------------------------------------------
    foreach ($src in $sourceGroups) {
        $name = $src.displayName.Replace("($($labels.dev))", "($label)")
        Write-Step "Group '$name'"
        if (Get-ByName 'groups' $name) { Write-Host 'Already exists - left unchanged.'; continue }

        $owners = @(Get-GraphAll "/groups/$($src.id)/owners?`$select=id" | ForEach-Object { "$graph/directoryObjects/$($_.id)" })
        $body = [ordered]@{
            displayName     = $name
            description     = if ($src.description) { $src.description.Replace($labels.dev, $label) } else { $null }
            mailEnabled     = $false
            mailNickname    = New-MailNickname $name
            securityEnabled = $true
        }
        if ($src.isAssignableToRole) { $body.isAssignableToRole = $true }
        if ($owners) { $body.'owners@odata.bind' = $owners }

        if ($PSCmdlet.ShouldProcess($name, 'Create security group')) {
            $g = Invoke-Graph POST '/groups' $body
            Write-Host "Created: $($g.id) ($($owners.Count) owner(s) copied, no members)"
        }
    }

    # --- Service principal ---------------------------------------------------
    $spName = "sp-databricks-$envName-$Region"
    Write-Step "Service principal '$spName'"
    try {
    $app = Get-ByName 'applications' $spName | Select-Object -First 1
    if ($app) {
        Write-Host "App registration already exists (appId $($app.appId))."
    }
    elseif ($PSCmdlet.ShouldProcess($spName, 'Create app registration')) {
        $app = Invoke-Graph POST '/applications' ([ordered]@{
            displayName    = $spName
            signInAudience = 'AzureADMyOrg'
            notes          = "VIRTUS Data Platform ($label): Terraform and Databricks automation."
        })
        Write-Host "App registration created (appId $($app.appId))."

        # Same owners as the development app, if it has any.
        if ($sourceApp) {
            foreach ($o in @(Get-GraphAll "/applications/$($sourceApp.id)/owners?`$select=id")) {
                try { Invoke-Graph POST "/applications/$($app.id)/owners/`$ref" @{ '@odata.id' = "$graph/directoryObjects/$($o.id)" } | Out-Null }
                catch { Write-Warning "Could not add owner $($o.id): $($_.Exception.Message)" }
            }
        }
    }

    if ($app) {
        $sp = @(Get-GraphAll "/servicePrincipals?`$filter=$([uri]::EscapeDataString("appId eq '$($app.appId)'"))") | Select-Object -First 1
        if ($sp) {
            Write-Host "Service principal already exists (object id $($sp.id))."
        }
        elseif ($PSCmdlet.ShouldProcess($spName, 'Create service principal')) {
            $sp = Invoke-Graph POST '/servicePrincipals' @{ appId = $app.appId }
            Write-Host "Service principal created (object id $($sp.id))."
        }
    }
    }
    catch {
        # Usually: the account isn't allowed to create app registrations.
        # Carry on with the other objects; an Entra admin can create this one.
        Write-Warning "Could not create '$spName': $($_.ErrorDetails.Message ?? $_.Exception.Message)"
        $script:spFailed = $true
    }
}

if ($script:spFailed) {
    Write-Warning 'Some service principals were not created (see above). Ask an Entra admin with Application Developer or Cloud Application Administrator rights to re-run this script.'
}
Write-Host "`nAll done. Remember: no members were added to the new groups, and the service principals have no secret yet." -ForegroundColor Green
