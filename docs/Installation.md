# Installation Guide

## Prerequisites

### System Requirements
- Windows Server 2012 R2 or later
- PowerShell 5.1 or higher
- Python 3.11 or higher
- .NET Framework 4.7.2 or higher
- 4GB RAM minimum
- 10GB free disk space

### Network Requirements
- Outbound connectivity to Azure services
- Required endpoints:
  - *.management.azure.com
  - *.login.microsoftonline.com
  - *.servicebus.windows.net
  - *.ods.opinsights.azure.com
  - *.oms.opinsights.azure.com

### Azure Requirements
- Azure subscription
- Service Principal with appropriate permissions
- Azure Monitor Log Analytics workspace
- Required resource providers registered

## Installation Options

### 1. Automated Installation

(Note: Run the following commands from the root of the repository)
```powershell
# Download and run installer
.\install.ps1 -InstallPath "C:\Program Files\AzureArcFramework" -Dev
```

### 2. Manual Installation

```powershell
# 1. Install PowerShell Dependencies
# On older Windows versions the session can start without TLS 1.2, and the PowerShell Gallery needs it
if ([int][Net.ServicePointManager]::SecurityProtocol -ne 0) { [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12 }
Install-Module -Name Az.Accounts -Force
Install-Module -Name Az.Resources -Force
Install-Module -Name Az.ConnectedMachine -Force
Install-Module -Name Az.Monitor -Force

# 2. Install Python Dependencies
# (Run from the root of the repository)
pip install -r requirements.txt

# 3. Import PowerShell Module
# (Path relative to the root of the repository)
Import-Module src/Powershell/AzureArcFramework.psd1
```

## Configuration

### Prepare the Azure resource group

`Initialize-ArcDeployment` requires the subscription, resource group and Azure region for the Arc resources (its three mandatory parameters). Run it after `Connect-AzAccount`, with the `Az.Accounts` and `Az.Resources` modules installed (it needs both). Preview it with `-WhatIf` first; with `-WhatIf` it does not create the resource group:

```powershell
Initialize-ArcDeployment -SubscriptionId "<subscription-id>" -ResourceGroupName "<arc-resource-group>" -Location "eastus" -WhatIf
```

Run the same command without `-WhatIf` to create the resource group when it does not exist.

## Validation

### 1. Module Commands
```powershell
# List the commands the module exports (after the Import-Module step above)
Get-Command -Module AzureArcFramework
```

### 2. Python Engine
```powershell
# Show the AI engine's options (run from the root of the repository).
# The script imports its Python dependencies (numpy, pandas, scikit-learn and others) before it prints them,
# so without them it stops with ModuleNotFoundError; pip install -r requirements.txt installs them.
python src/Python/invoke_ai_engine.py --help
```

## Troubleshooting

### Logging

Logs are stored in:
- PowerShell: `C:\ProgramData\AzureArcFramework\Logs`
- Python: `C:\ProgramData\AzureArcFramework\Python\Logs`

### Support

For support:
1. Check logs
2. Review documentation
3. Submit issues on GitHub
4. Contact support team

## Uninstallation

### Clean Uninstall
(Note: Run the following command from the root of the repository)
```powershell
# Run uninstaller
.\uninstall.ps1 -RemoveData
```

### Manual Cleanup
```powershell
# Remove modules
Remove-Module AzureArcFramework
Uninstall-Module Az.ConnectedMachine

# Remove Python packages
pip uninstall azure-arc-framework

# Clean up data
Remove-Item -Path "C:\ProgramData\AzureArcFramework" -Recurse -Force
```