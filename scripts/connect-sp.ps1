<#
.SYNOPSIS
  Signs the current PowerShell session in as the platform service principal,
  so Terraform runs as the app registration instead of as you.

.DESCRIPTION
  Sets the ARM_* environment variables Terraform reads, and turns off the
  fallback to your own Azure CLI login, so a missing variable fails instead
  of silently using your account. Nothing is written to disk.

  Run it "dot-sourced" (note the leading dot and space) so the variables
  stay in your session:

    . .\scripts\connect-sp.ps1 -TenantId <guid> -ClientId <guid> -SubscriptionId <guid>

  You are prompted for the client secret (input is hidden). To use a
  certificate instead, pass -CertificatePath <file.pfx>.

  -AlsoAzCli additionally signs the Azure CLI in as the service principal,
  for running az commands by hand.

  To sign out again:   . .\scripts\connect-sp.ps1 -Disconnect
#>
[CmdletBinding(DefaultParameterSetName = 'Connect')]
param(
    [Parameter(Mandatory, ParameterSetName = 'Connect')] [string] $TenantId,
    [Parameter(Mandatory, ParameterSetName = 'Connect')] [string] $ClientId,
    [Parameter(Mandatory, ParameterSetName = 'Connect')] [string] $SubscriptionId,
    [Parameter(ParameterSetName = 'Connect')] [string] $CertificatePath,
    [Parameter(ParameterSetName = 'Connect')] [switch] $AlsoAzCli,
    [Parameter(Mandatory, ParameterSetName = 'Disconnect')] [switch] $Disconnect
)

$armVars = 'ARM_TENANT_ID', 'ARM_CLIENT_ID', 'ARM_SUBSCRIPTION_ID', 'ARM_CLIENT_SECRET',
           'ARM_CLIENT_CERTIFICATE_PATH', 'ARM_CLIENT_CERTIFICATE_PASSWORD', 'ARM_USE_CLI'

if ($Disconnect) {
    foreach ($v in $armVars) { Remove-Item "Env:$v" -ErrorAction SilentlyContinue }
    if (Get-Command az -ErrorAction SilentlyContinue) { az logout 2>$null }
    Write-Host 'Service principal variables cleared.' -ForegroundColor Green
    return
}

function ConvertFrom-Secure([securestring] $s) {
    [Runtime.InteropServices.Marshal]::PtrToStringBSTR(
        [Runtime.InteropServices.Marshal]::SecureStringToBSTR($s))
}

# Start clean so values from an earlier session can't mix in.
foreach ($v in $armVars) { Remove-Item "Env:$v" -ErrorAction SilentlyContinue }

$env:ARM_TENANT_ID       = $TenantId
$env:ARM_CLIENT_ID       = $ClientId
$env:ARM_SUBSCRIPTION_ID = $SubscriptionId
$env:ARM_USE_CLI         = 'false' # never fall back to your personal login

if ($CertificatePath) {
    if (-not (Test-Path $CertificatePath)) { throw "Certificate not found: $CertificatePath" }
    $env:ARM_CLIENT_CERTIFICATE_PATH     = (Resolve-Path $CertificatePath).Path
    $env:ARM_CLIENT_CERTIFICATE_PASSWORD = ConvertFrom-Secure (Read-Host 'Certificate password (blank if none)' -AsSecureString)
}
else {
    $env:ARM_CLIENT_SECRET = ConvertFrom-Secure (Read-Host 'Client secret' -AsSecureString)
    if (-not $env:ARM_CLIENT_SECRET) { throw 'No secret entered.' }
}

if ($AlsoAzCli) {
    if ($CertificatePath) {
        az login --service-principal --username $ClientId --tenant $TenantId --certificate $env:ARM_CLIENT_CERTIFICATE_PATH --output none
    }
    else {
        az login --service-principal --username $ClientId --tenant $TenantId --password $env:ARM_CLIENT_SECRET --output none
    }
    az account set --subscription $SubscriptionId
    az account show --query '{subscription:name, signedInAs:user.name, type:user.type}' -o table
}

Write-Host "Terraform will run as service principal $ClientId in subscription $SubscriptionId." -ForegroundColor Green
Write-Host 'These settings last until you close this window (or run with -Disconnect).'
