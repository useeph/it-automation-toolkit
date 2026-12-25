@{
    Severity     = @('Error', 'Warning')
    ExcludeRules = @(
        # Tests define global stubs and use Pester's dynamic variables
        'PSAvoidGlobalFunctions',
        'PSUseDeclaredVarsMoreThanAssignments'
    )
    Rules        = @{
        PSUseCompatibleSyntax = @{
            Enable         = $true
            TargetVersions = @('5.1', '7.4')
        }
    }
}
