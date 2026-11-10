<#
.SYNOPSIS
  Installs the command-line tools used by the VIRTUS data platform repo.

.DESCRIPTION
  No admin rights needed: everything installs for the current user only.
  Uses winget (built into Windows 10/11), except Azure CLI, which winget
  only offers as an admin install, so it comes from Microsoft's official
  ZIP package instead. Safe to re-run: existing tools are upgraded.

  Tools:
    Terraform       - infrastructure-as-code
    Azure CLI       - Azure login for Terraform when running locally
    GitHub CLI      - repo, secrets/variables and workflow management
    Databricks CLI  - Databricks workspace and Asset Bundles (later)
#>

$ErrorActionPreference = 'Stop'

$packages = @(
    @{ Id = 'Hashicorp.Terraform';      Name = 'Terraform' }
    @{ Id = 'GitHub.cli';               Name = 'GitHub CLI' }
    @{ Id = 'Databricks.DatabricksCLI'; Name = 'Databricks CLI' }
)

if (-not (Get-Command winget -ErrorAction SilentlyContinue)) {
    throw 'winget not found. Install "App Installer" from the Microsoft Store, then re-run.'
}

foreach ($p in $packages) {
    Write-Host "`n=== $($p.Name) ($($p.Id)) ===" -ForegroundColor Cyan

    winget list --id $p.Id --exact --accept-source-agreements | Out-Null
    if ($LASTEXITCODE -eq 0) {
        Write-Host 'Already installed - checking for upgrade...'
        winget upgrade --id $p.Id --exact --scope user --silent --accept-package-agreements --accept-source-agreements
    }
    else {
        winget install --id $p.Id --exact --scope user --silent --accept-package-agreements --accept-source-agreements
    }
}

# --- Azure CLI (official ZIP package, per-user) ---
Write-Host "`n=== Azure CLI (ZIP package) ===" -ForegroundColor Cyan

$azDir  = Join-Path $env:LOCALAPPDATA 'Programs\AzureCLI'
$azBin  = Join-Path $azDir 'bin'
$azZip  = Join-Path $env:TEMP 'azure-cli.zip'

Write-Host 'Downloading (about 90 MB)...'
$ProgressPreference = 'SilentlyContinue' # makes Invoke-WebRequest much faster
Invoke-WebRequest -Uri 'https://aka.ms/installazurecliwindowszipx64' -OutFile $azZip

if (Test-Path $azDir) { Remove-Item $azDir -Recurse -Force } # clean upgrade
Expand-Archive -Path $azZip -DestinationPath $azDir -Force
Remove-Item $azZip

# Add to the user PATH (once).
$userPath = [Environment]::GetEnvironmentVariable('Path', 'User')
if (($userPath -split ';') -notcontains $azBin) {
    [Environment]::SetEnvironmentVariable('Path', "$userPath;$azBin", 'User')
    Write-Host "Added $azBin to your PATH."
}

# Pick up PATH changes in this session so the checks below work.
$env:Path = [Environment]::GetEnvironmentVariable('Path', 'Machine') + ';' +
            [Environment]::GetEnvironmentVariable('Path', 'User')

Write-Host "`n=== Installed versions ===" -ForegroundColor Cyan
terraform version
az version --query '\"azure-cli\"' -o tsv
gh --version | Select-Object -First 1
databricks --version

Write-Host "`nDone. Open a new terminal (and restart VS Code) so every window sees the new tools." -ForegroundColor Green
Write-Host 'Next: az login   |   gh auth login --hostname <your GitHub host>'
