# A model directory that passes Test-ModelDirectoryTrust (PR-66) on any host: a new container folder whose ACL
# is protected (inherited ACEs dropped) and grants full control only to the current user, SYSTEM and
# Administrators, with the models folder created inside it, so that both the directory and its parent pass.
# CI's Pester sandbox puts TEMP under RUNNER_TEMP (D:\a\_temp), where a new folder inherits write access for
# BUILTIN\Users (PR-66 CI@da278bc), so a plain TestDrive or TEMP folder is refused there.
function New-TrustedModelDirectory {
    param([Parameter(Mandatory)][string]$Container, [string]$Leaf = 'models')
    [void][System.IO.Directory]::CreateDirectory($Container)
    $acl = Microsoft.PowerShell.Security\Get-Acl -LiteralPath $Container
    $acl.SetAccessRuleProtection($true, $false)
    $principals = @(
        [System.Security.Principal.WindowsIdentity]::GetCurrent().User
        [System.Security.Principal.SecurityIdentifier]::new('S-1-5-18')
        [System.Security.Principal.SecurityIdentifier]::new('S-1-5-32-544')
    )
    foreach ($principal in $principals) {
        $acl.AddAccessRule([System.Security.AccessControl.FileSystemAccessRule]::new(
                $principal, 'FullControl', 'ContainerInherit,ObjectInherit', 'None', 'Allow'))
    }
    Microsoft.PowerShell.Security\Set-Acl -LiteralPath $Container -AclObject $acl
    $models = Join-Path $Container $Leaf
    [void][System.IO.Directory]::CreateDirectory($models)
    $models
}
