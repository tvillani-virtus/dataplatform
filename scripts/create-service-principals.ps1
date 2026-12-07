<#
.SYNOPSIS
  Creates the Databricks service principals for the test and production
  environments, copied from development:
    - sp-databricks-test-uksouth
    - sp-databricks-prod-uksouth

.DESCRIPTION
  Reads sp-databricks-dev-uksouth and, for each environment:
    1. creates the app registration (VIRTUS tenant only) with the same API
       permissions as the development app,
    2. copies the owners of the development app onto it,
    3. creates the service principal (the identity that gets Azure and
       Databricks roles),
    4. adds it to the same Entra groups as the development service principal,
       using the environment's version of each group, e.g.
       "Data Platform (Development) - Databricks Administrators" becomes
       "Data Platform (Test) - Databricks Administrators".

  Not copied:
    - Secrets and certificates. Add one when it is needed; never reuse the dev one.
    - Admin consent for API permissions. If the dev app has any, a Global or
      Privileged Role Administrator must grant consent in the portal afterwards.
    - Azure and Databricks roles. Those come from Terraform and the setup scripts.

  Safe to re-run: anything that already exists is left as it is. Run with
  -WhatIf first to see what would be created.

  Sign-in: uses your `az login` (Microsoft Graph). Your account needs rights
  to create app registrations (Application Developer or Cloud Application
  Administrator) and to be an owner of the test/prod groups. Needs PowerShell 7.

.EXAMPLE
  .\scripts\create-service-principals.ps1 -WhatIf
  .\scripts\create-service-principals.ps1
  .\scripts\create-service-principals.ps1 -Environment test
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [ValidateSet('test', 'prod')] [string[]] $Environment = @('test', 'prod'),
    [string] $Region = 'uksouth'
)

$ErrorActionPreference = 'Stop'
$labels = @{ dev = 'Development'; test = 'Test'; prod = 'Production' }
$graph  = 'https://graph.microsoft.com/v1.0'

# --- Microsoft Graph access (token kept in memory, never printed) ----------
$token = az account get-access-token --resource-type ms-graph --query accessToken -o tsv
if ($LASTEXITCODE -ne 0 -or -not $token) { throw 'Could not get a Microsoft Graph token. Run az login first.' }
$headers = @{ Authorization = "Bearer $token"; 'Content-Type' = 'application/json' }

function Invoke-Graph([string] $Method, [string] $Path, $Body) {
    $params = @{ Method = $Method; Uri = "$graph$Path"; Headers = $headers }
    if ($Body) { $params.Body = ($Body | ConvertTo-Json -Depth 10) }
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
    $filter = [uri]::EscapeDataString("displayName eq '$($Name.Replace("'", "''"))'")
    @(Get-GraphAll "/$Collection`?`$filter=$filter") | Select-Object -First 1
}

function Get-SpByAppId([string] $AppId) {
    $filter = [uri]::EscapeDataString("appId eq '$AppId'")
    @(Get-GraphAll "/servicePrincipals?`$filter=$filter") | Select-Object -First 1
}

function Write-Step($msg) { Write-Host "`n=== $msg" -ForegroundColor Cyan }

# --- Read the development app (the template) -------------------------------
$sourceName = "sp-databricks-dev-$Region"
$sourceApp  = Get-ByName 'applications' $sourceName
if (-not $sourceApp) { throw "$sourceName not found; it is the template for test and prod." }

$owners = @(Get-GraphAll "/applications/$($sourceApp.id)/owners?`$select=id,userPrincipalName,displayName")
$apiPermissions = @($sourceApp.requiredResourceAccess)

$sourceSp = Get-SpByAppId $sourceApp.appId
$devGroups = @()
if ($sourceSp) {
    $devGroups = @(Get-GraphAll "/servicePrincipals/$($sourceSp.id)/memberOf/microsoft.graph.group?`$select=id,displayName" |
        Where-Object { $_.displayName -like '*(Development)*' })
}

Write-Host "Template: $sourceName"
Write-Host "  owners:          $(($owners | ForEach-Object { $_.userPrincipalName ?? $_.displayName }) -join ', ')"
Write-Host "  API permissions: $(($apiPermissions | ForEach-Object { $_.resourceAccess.Count } | Measure-Object -Sum).Sum)"
Write-Host "  groups:          $(($devGroups.displayName) -join ', ')"

$failed = $false
foreach ($envName in $Environment) {
    $spName = "sp-databricks-$envName-$Region"
    Write-Step "Service principal '$spName'"
    try {
        # 1. App registration (same API permissions as dev)
        $app = Get-ByName 'applications' $spName
        if ($app) {
            Write-Host "App registration already exists (appId $($app.appId))."
        }
        elseif ($PSCmdlet.ShouldProcess($spName, 'Create app registration')) {
            $app = Invoke-Graph POST '/applications' ([ordered]@{
                displayName            = $spName
                signInAudience         = 'AzureADMyOrg'
                notes                  = "VIRTUS Data Platform ($($labels[$envName])): Terraform and Databricks automation."
                requiredResourceAccess = $apiPermissions
            })
            Write-Host "App registration created (appId $($app.appId))."
        }
        if (-not $app) { continue } # -WhatIf

        # 2. Owners (same as dev; existing owners are kept)
        $current = @(Get-GraphAll "/applications/$($app.id)/owners?`$select=id" | ForEach-Object { $_.id })
        foreach ($o in $owners | Where-Object { $_.id -notin $current }) {
            if ($PSCmdlet.ShouldProcess($spName, "Add owner $($o.userPrincipalName ?? $o.displayName)")) {
                Invoke-Graph POST "/applications/$($app.id)/owners/`$ref" @{ '@odata.id' = "$graph/directoryObjects/$($o.id)" } | Out-Null
                Write-Host "Owner added: $($o.userPrincipalName ?? $o.displayName)"
            }
        }

        # 3. Service principal
        $sp = Get-SpByAppId $app.appId
        if ($sp) {
            Write-Host "Service principal already exists (object id $($sp.id))."
        }
        elseif ($PSCmdlet.ShouldProcess($spName, 'Create service principal')) {
            $sp = Invoke-Graph POST '/servicePrincipals' @{ appId = $app.appId }
            Write-Host "Service principal created (object id $($sp.id))."
        }
        if (-not $sp) { continue } # -WhatIf

        # 4. Group memberships (dev group -> same group for this environment)
        $memberOf = @(Get-GraphAll "/servicePrincipals/$($sp.id)/memberOf?`$select=id" | ForEach-Object { $_.id })
        foreach ($g in $devGroups) {
            $targetName = $g.displayName.Replace('(Development)', "($($labels[$envName]))")
            $target = Get-ByName 'groups' $targetName
            if (-not $target) { Write-Warning "Group '$targetName' not found (run create-entra-objects.ps1 first)."; $failed = $true; continue }
            if ($target.id -in $memberOf) { Write-Host "Already a member of '$targetName'."; continue }
            if ($PSCmdlet.ShouldProcess($targetName, "Add $spName as member")) {
                Invoke-Graph POST "/groups/$($target.id)/members/`$ref" @{ '@odata.id' = "$graph/directoryObjects/$($sp.id)" } | Out-Null
                Write-Host "Added to '$targetName'."
            }
        }
    }
    catch {
        Write-Warning "Could not finish '$spName': $($_.ErrorDetails.Message ?? $_.Exception.Message)"
        $failed = $true
    }
}

if ($apiPermissions.Count) {
    Write-Host "`nThe dev app has API permissions: if they needed admin consent in dev, grant it for the new apps too (Entra > App registrations > API permissions)." -ForegroundColor Yellow
}
if ($failed) {
    Write-Warning 'Not everything was created (see above). Creating apps needs Application Developer or Cloud Application Administrator rights.'
    exit 1
}
Write-Host "`nAll done. The service principals have no secret or certificate yet." -ForegroundColor Green
