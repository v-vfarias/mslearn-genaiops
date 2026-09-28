#requires -Version 5.1
# Run: powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\scripts\tests\setup-lab.tests.ps1
# No Azure calls, package installation, credentials, or Pester dependency.
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2
. "$PSScriptRoot\..\setup-lab.ps1"
$script:Tests = 0
$script:Failed = 0
$script:OriginalRunner = ${function:Invoke-SetupCli}
$script:OriginalWait = ${function:Wait-Budget}
$script:OriginalInitializer = ${function:Initialize-ChildRunner}
$script:OriginalEvidence = ${function:Write-Evidence}
$script:RunId = [Guid]::NewGuid().ToString('N')
$script:FixtureEnvironment = "setup-wrapper-test-$script:RunId"
$script:TestRoot = Join-Path $PSScriptRoot "work-$script:RunId"
$script:LogsRoot = Join-Path (Split-Path -Parent (Split-Path -Parent $PSScriptRoot)) 'logs\setup'
$script:FixtureLock = Join-Path $script:LogsRoot "$script:FixtureEnvironment.lock"
$script:CleanupSentinel = Join-Path $script:LogsRoot "$script:FixtureEnvironment-preserve.jsonl"
$script:OwnedDiagnostics = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
foreach ($path in @($script:TestRoot, $script:FixtureLock, $script:CleanupSentinel)) {
    if (Test-Path -LiteralPath $path) { throw "Test run path already exists; refusing to touch it: $path" }
}
$null = New-Item -ItemType Directory -Path $script:TestRoot

function script:Write-Evidence([string]$Event, $Data) {
    if ($script:LogPath) { $null = $script:OwnedDiagnostics.Add($script:LogPath) }
    & $script:OriginalEvidence $Event $Data
}

function Assert($Condition, [string]$Message) {
    if (!$Condition) { throw $Message }
}
function Test([string]$Name, [scriptblock]$Body) {
    $script:Tests++
    try { & $Body; Write-Host "PASS $Name" }
    catch { $script:Failed++; Write-Host "FAIL $Name : $($_.Exception.Message)" -ForegroundColor Red }
}
function Result($Value, [int]$Code = 0, [string]$ErrorText = '') {
    [pscustomobject]@{
        ExitCode = $Code
        StdOut = if ($Value -is [string]) { $Value } elseif ($null -eq $Value) { '' } else { ConvertTo-Json -InputObject $Value -Depth 20 -Compress }
        StdErr = $ErrorText
    }
}
function Reset-Fixture([string]$Scenario = 'success') {
    $script:Scenario = $Scenario
    $script:EnvironmentName = $script:FixtureEnvironment
    $script:SubscriptionId = '11111111-1111-1111-1111-111111111111'
    $script:ResourceGroup = 'rg-setup-offline'
    $script:Location = 'eastus2'
    $script:AccountName = 'offline-account'
    $script:ProjectName = 'offline-project'
    $script:PrincipalId = '22222222-2222-2222-2222-222222222222'
    $script:PrincipalType = 'User'
    $script:TimeoutSeconds = 1800
    $script:RequiredModelDeployment = @('gpt-5.1')
    $script:InitializeEnvironment = $false
    $script:CancelFile = ''
    $script:AccountId = "/subscriptions/$script:SubscriptionId/resourceGroups/$script:ResourceGroup/providers/Microsoft.CognitiveServices/accounts/$script:AccountName"
    $script:RemoteAccountId = $script:AccountId
    $script:ModelId = "$script:AccountId/deployments/gpt-5.1"
    $script:EnvValues = @{
        AZURE_ENV_NAME = $script:EnvironmentName; AZURE_SUBSCRIPTION_ID = $script:SubscriptionId
        AZURE_RESOURCE_GROUP = $script:ResourceGroup; AZURE_LOCATION = $script:Location
        AZURE_AI_ACCOUNT_NAME = $script:AccountName; AZURE_AI_PROJECT_NAME = $script:ProjectName
        AZURE_PRINCIPAL_ID = $script:PrincipalId; AZURE_PRINCIPAL_TYPE = $script:PrincipalType
        AZURE_AI_ACCOUNT_ID = $script:AccountId; AZURE_AI_PROJECT_ID = "$script:AccountId/projects/$script:ProjectName"
        AZURE_OPENAI_DEPLOYMENT_NAMES = '["gpt-5.1"]'
    }
    $script:Calls = [Collections.Generic.List[object]]::new()
    $script:Waits = [Collections.Generic.List[double]]::new()
    $script:ProvisionCalls = [Collections.Generic.List[string]]::new()
    $script:StateQueries = 0
    $script:EnvExists = $true
    $script:Failure = @{ code = 'ServiceUnavailable'; message = 'A transient service failure.' }
    $script:OutputFailure = "ERROR: error executing step command 'provision': deployment failed`nCode: ServiceUnavailable`nMessage: Try later."
    $script:DiagnosticsAvailable = $true
    $script:StaleDeployment = $false
    $script:StateQueryFaults = 0
    $script:ReadFaultCode = '503'
    $script:AuthType = 'user'
    $script:GraphDenied = $false
    $script:TenantId = '33333333-3333-3333-3333-333333333333'
    $script:DefaultTenantId = $script:TenantId
    $script:UserName = 'student@example.invalid'
    $script:DefaultUserName = $script:UserName
    $script:GraphCalls = 0
    $script:DriftDefaultAfterGraph = $false
}

function Install-FakeRunner {
    function script:Initialize-ChildRunner { }
    function script:Wait-Budget([double]$Seconds) {
        $script:Waits.Add($Seconds)
        Test-Budget
    }
    function script:Invoke-SetupCli([string]$Tool, [string[]]$Arguments, [switch]$Visible) {
        Test-Budget
        $script:Calls.Add([pscustomobject]@{ Tool = $Tool; Arguments = $Arguments })
        $prefix = ($Arguments | Select-Object -First 4) -join ' '
        if ($Tool -eq 'azd') {
            switch ($Arguments[0]) {
                'auth' {
                    if ($script:Scenario -eq 'auth') { return (Result '' 9 'Not logged in') }
                    return (Result 'authenticated')
                }
                'env' {
                    switch ($Arguments[1]) {
                        'select' {
                            if (!$script:EnvExists) { return (Result '' 1 'environment not found') }
                            return (Result '')
                        }
                        'new' { $script:EnvExists = $true; return (Result '') }
                        'set' { $script:EnvValues[$Arguments[2]] = $Arguments[3]; return (Result '') }
                        'get-value' {
                            if (!$script:EnvValues.ContainsKey($Arguments[2])) { return (Result '' 1 'key not found') }
                            return (Result $script:EnvValues[$Arguments[2]])
                        }
                    }
                }
                { $_ -in @('up', 'provision') } {
                    $script:ProvisionCalls.Add($Arguments[0])
                    if ($script:Scenario -eq 'timeout') { throw [TimeoutException]::new('fixture timeout') }
                    if ($script:Scenario -eq 'cancel') { throw [OperationCanceledException]::new('fixture cancellation') }
                    if ($script:Scenario -eq 'context-drift') { $script:EnvValues.AZURE_LOCATION = 'westus' }
                    if ($script:Scenario -in @('success', 'model-missing', 'wrong-output', 'bad-project', 'verification-auth') -or
                        ($script:Scenario -eq 'recover' -and $script:ProvisionCalls.Count -gt 1)) {
                        $script:EnvValues.AZURE_AI_ACCOUNT_NAME = $script:RemoteAccountId.Split('/')[-1]
                        $script:EnvValues.AZURE_AI_PROJECT_ID = "$script:RemoteAccountId/projects/$($script:EnvValues.AZURE_AI_PROJECT_NAME)"
                        if ($script:Scenario -eq 'wrong-output') { $script:EnvValues.AZURE_AI_ACCOUNT_ID = '/wrong/account' }
                        return (Result 'SUCCESS')
                    }
                    return (Result $script:OutputFailure 17)
                }
            }
        }
        if ($Tool -ne 'az') { throw "Unexpected tool $Tool" }
        if ($prefix -eq 'ad signed-in-user show --query') {
            Assert ($Arguments -notcontains '--subscription') 'az ad signed-in-user show does not support --subscription'
            $script:GraphCalls++
            if ($script:GraphDenied) { return (Result '' 1 'ERROR: (AuthorizationFailed) Graph lookup denied') }
            return (Result '"22222222-2222-2222-2222-222222222222"')
        }
        if ($prefix -like 'account show *' -and $Arguments -notcontains '--subscription') {
            $tenant = if ($script:DriftDefaultAfterGraph -and $script:GraphCalls) { '99999999-9999-9999-9999-999999999999' } else { $script:DefaultTenantId }
            return (Result @{ tenantId = $tenant; userType = 'user'; userName = $script:DefaultUserName })
        }
        Assert ($Arguments -contains '--subscription') 'Azure query must pin subscription'
        Assert ($Arguments[([array]::IndexOf($Arguments, '--subscription') + 1)] -eq $script:SubscriptionId) 'wrong subscription'
        if ($prefix -like 'account show *') { return (Result @{ id = $script:SubscriptionId; state = 'Enabled'; userType = $script:AuthType; userName = $script:UserName; tenantId = $script:TenantId }) }
        if ($prefix -eq 'deployment group show --resource-group') {
            if (!$script:DiagnosticsAvailable) { return (Result '' 1 'AuthorizationFailed') }
            $time = if ($script:StaleDeployment) { [DateTime]::UtcNow.AddDays(-1) } else { [DateTime]::UtcNow }
            return (Result @{ id = 'scoped-deployment-id'; state = 'Failed'; time = $time.ToString('o')
                correlationId = '33333333-3333-3333-3333-333333333333'; error = $script:Failure })
        }
        if ($prefix -eq 'deployment operation group list') {
            if ($Arguments -contains '[].{state:properties.provisioningState}') {
                return (Result @(@{ state = 'Failed' }))
            }
            $name = $Arguments[([array]::IndexOf($Arguments, '--name') + 1)]
            if ($script:Scenario -eq 'nested' -and $name -eq 'ai-project') {
                return (Result @(@{ state = 'Failed'; target = "/subscriptions/$script:SubscriptionId/resourceGroups/$script:ResourceGroup/providers/Microsoft.Resources/deployments/nested"
                    type = 'Microsoft.Resources/deployments'; status = $null; requestId = 'request-1' }))
            }
            return (Result @(@{ state = 'Succeeded'; target = $script:RemoteAccountId; type = 'Microsoft.CognitiveServices/accounts'
                status = $null; requestId = 'request-account' },
                @{ state = 'Failed'; target = $script:ModelId; type = 'Microsoft.CognitiveServices/accounts/deployments'
                status = @{ error = $script:Failure }; requestId = 'request-2' }))
        }
        if ($prefix -eq 'deployment group list --resource-group') {
            if ($script:Scenario -eq 'state-denied') { return (Result '' 1 'AuthorizationFailed') }
            return (Result @(@{ id = 'deployment'; state = 'Failed' }))
        }
        if ($prefix -eq 'cognitiveservices account show --resource-group') {
            $script:StateQueries++
            if ($script:Scenario -eq 'verification-auth') { return (Result '' 1 'AuthorizationFailed') }
            if ($script:StateQueryFaults -gt 0) {
                $script:StateQueryFaults--
                return (Result '' 1 "ERROR: ($script:ReadFaultCode) Read-only state query failed.")
            }
            $state = if ($script:Scenario -eq 'busy' -or ($script:Scenario -eq 'wait' -and $script:StateQueries -le 2)) { 'Updating' } else { 'Succeeded' }
            return (Result @{ id = $script:RemoteAccountId; state = $state; location = $script:Location })
        }
        if ($prefix -eq 'cognitiveservices account deployment list') {
            $name = if ($script:Scenario -eq 'model-missing') { 'wrong-model' } else { 'gpt-5.1' }
            return (Result @(@{ name = $name; state = 'Succeeded' }))
        }
        if ($prefix -like 'resource show --ids *') {
            $state = if ($script:Scenario -eq 'bad-project') { 'Failed' } else { 'Succeeded' }
            return (Result @{ id = "$script:RemoteAccountId/projects/$script:ProjectName"; state = $state })
        }
        throw "Unexpected fake command: $Tool $($Arguments -join ' ')"
    }
}

function Use-StudentDefaults {
    $script:AccountName = ''
    $script:ProjectName = ''
    $script:PrincipalId = ''
    $script:PrincipalType = ''
    $script:InitializeEnvironment = $true
    $script:EnvExists = $false
    foreach ($key in @('AZURE_AI_ACCOUNT_NAME', 'AZURE_AI_PROJECT_NAME', 'AZURE_PRINCIPAL_ID', 'AZURE_PRINCIPAL_TYPE')) {
        $script:EnvValues.Remove($key)
    }
}

function Get-OriginalConflictOutput {
    return @"
ERROR: A resource with this name already exists or is in a conflicting state.

Suggestion: Check for existing or soft-deleted resources in the Azure portal.

error executing step command 'provision': deployment failed: error deploying infrastructure: deploying to subscription:

Deployment Error Details:
RequestConflict: Another operation is in progress on the resource '$script:RemoteAccountId'. Please try again later.
"@
}

try {
    $null = New-Item -ItemType Directory -Path $script:LogsRoot -Force
    'cleanup-guard' | Set-Content -LiteralPath $script:CleanupSentinel
    Install-FakeRunner
    Test 'Windows child executable is resolved independently of the parent PSHOME' {
        $expected = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
        Assert ((Get-WindowsPowerShellExecutable) -eq $expected) 'child depends on parent PowerShell host'
        Assert (Test-Path -LiteralPath $expected -PathType Leaf) 'Windows PowerShell child does not exist'
        Assert ($script:OriginalRunner.ToString() -notmatch '\$PSHOME') 'runner still uses parent PSHOME'
    }
    Test 'Missing Windows child executable reports a useful prerequisite failure' {
        $originalRoot = $env:SystemRoot
        try {
            $env:SystemRoot = $script:TestRoot
            $failure = ''
            try { $null = Get-WindowsPowerShellExecutable } catch { $failure = $_.Exception.Message }
            Assert ($failure -match 'Windows PowerShell 5.1 is required' -and $failure -match 'Install or enable') 'missing-host error is not actionable'
        } finally { $env:SystemRoot = $originalRoot }
    }
    Test 'Full script help includes synopsis, description and examples without execution' {
        $help = Get-Help "$PSScriptRoot\..\setup-lab.ps1" -Full
        Assert ($help.Synopsis -match '^Provision this infrastructure-only lab') 'comment-based synopsis is not discoverable'
        Assert (($help.Description.Text -join "`n") -match 'PowerShell 7 on Windows') 'compatibility help is missing'
        Assert (@($help.Examples.Example).Count -eq 2) 'script help examples are missing'
    }
    Test 'Installed CLI help confirms supported account and Graph syntax without cloud queries' {
        $azPath = (Get-Command az -CommandType Application | Select-Object -First 1).Source
        $savedPreference = $ErrorActionPreference
        try {
            $ErrorActionPreference = 'Continue'
            $graphHelp = (& $azPath ad signed-in-user show --help 2>&1) -join "`n"
            $graphExit = $LASTEXITCODE
            $accountHelp = (& $azPath account show --help 2>&1) -join "`n"
            $accountExit = $LASTEXITCODE
        } finally { $ErrorActionPreference = $savedPreference }
        Assert ($graphExit -eq 0 -and $accountExit -eq 0) 'local CLI help failed'
        Assert ($graphHelp -notmatch '(?m)^\s+--.*subscription') 'Graph help changed; reconsider context guard'
        Assert ($accountHelp -match '(?m)^\s+--.*subscription') 'account show cannot select an explicit subscription'
    }
    Test 'First-attempt success verifies account project and models' {
        Reset-Fixture
        Assert ((Start-LabSetup) -eq 0) 'expected success'
        Assert ($script:ProvisionCalls.Count -eq 1 -and $script:ProvisionCalls[0] -eq 'up') 'must start with up'
        Assert ($script:StateQueries -eq 1) 'must verify live state'
    }
    Test '503 retries provisioning only, never repeats up' {
        Reset-Fixture recover
        Assert ((Start-LabSetup) -eq 0) 'expected recovery'
        Assert (($script:ProvisionCalls -join ',') -eq 'up,provision') 'wrong workflow'
        Assert ($script:Waits.Count -eq 1) 'one delay expected'
    }
    Test '429 recovery' {
        Reset-Fixture recover
        $script:Failure = @{ code = 'TooManyRequests'; message = 'Throttled' }
        $script:OutputFailure = "deployment failed`nCode: TooManyRequests`nMessage: Retry-After: 30"
        Assert ((Start-LabSetup) -eq 0) '429 should recover'
        Assert ($script:Waits[0] -ge 30) 'Retry-After ignored'
    }
    Test 'Cognitive account operation conflict checks state before retry' {
        Reset-Fixture recover
        $script:Failure = @{ code = 'RequestConflict'; message = 'Another operation is in progress.' }
        $script:OutputFailure = "deployment failed`nCode: RequestConflict`nMessage: Another Cognitive Services operation is in progress."
        Assert ((Start-LabSetup) -eq 0) 'conflict should recover'
        Assert ($script:StateQueries -eq 2) 'state check plus success verification expected'
    }
    Test 'Exact original azd summary and suggestion recover with recognized conflict details' {
        foreach ($diagnostics in @($true, $false)) {
            Reset-Fixture recover
            $script:DiagnosticsAvailable = $diagnostics
            $script:Failure = @{ code = 'RequestConflict'; message = 'Another operation is in progress.' }
            $script:OutputFailure = Get-OriginalConflictOutput
            Assert ((Start-LabSetup) -eq 0) "original output did not recover; diagnostics=$diagnostics"
            Assert (($script:ProvisionCalls -join ',') -eq 'up,provision') 'original conflict workflow changed'
        }
    }
    Test 'Original summary is contextual with structured leaves but unknown by itself' {
        Reset-Fixture recover
        $script:Failure = @{ code = 'RequestConflict'; message = 'Another operation is in progress.' }
        $script:OutputFailure = (Get-OriginalConflictOutput) -replace '(?m)^RequestConflict:.*$', ''
        Assert ((Start-LabSetup) -eq 0) 'recognized structured conflict was vetoed by presentation text'
        Reset-Fixture recover
        $script:DiagnosticsAvailable = $false
        $script:OutputFailure = (Get-OriginalConflictOutput) -replace '(?m)^RequestConflict:.*$', ''
        $parsed = @(Get-OutputLeaves $script:OutputFailure)
        Assert ($parsed.Count -eq 1 -and (Get-LeafKind $parsed[0]) -eq 'Unknown') 'standalone generic summary not unknown'
        Assert ((Start-LabSetup) -eq 17) 'unqualified summary was retried'
        Assert ($script:ProvisionCalls.Count -eq 1) 'unqualified summary resubmitted'
    }
    Test 'Original presentation wrappers never hide unrelated ERROR or permanent details' {
        foreach ($extra in @('ERROR: Unexpected credential-cache failure.',
            'AuthorizationFailed: Access denied.', 'ServiceUnavailable: Long-term capacity exhausted.')) {
            Reset-Fixture recover
            $script:Failure = @{ code = 'RequestConflict'; message = 'Another operation is in progress.' }
            $script:OutputFailure = (Get-OriginalConflictOutput) + "`n" + $extra
            Assert ((Start-LabSetup) -eq 17) "mixed detail was ignored: $extra"
            Assert ($script:ProvisionCalls.Count -eq 1) 'mixed original output retried'
        }
    }
    Test 'Nested deployment permanent leaf prevents retry' {
        Reset-Fixture nested
        $script:Failure = @{ code = 'DeploymentFailed'; message = 'wrapper'; details = @(
            @{ code = 'ResourceDeploymentFailure'; details = @(@{ code = 'InsufficientQuota'; message = 'No capacity' }) }) }
        Assert ((Start-LabSetup) -eq 17) 'preserve native failure'
        Assert ($script:ProvisionCalls.Count -eq 1) 'must not retry quota'
        Assert (@($script:Calls | Where-Object { ($_.Arguments -join ' ') -match '--name nested' }).Count -eq 1) 'must inspect nested deployment'
    }
    Test 'Mixed transient and permanent errors fail closed' {
        Reset-Fixture mixed
        $script:Failure = @{ code = 'DeploymentFailed'; details = @(
            @{ code = 'ServiceUnavailable'; message = 'temporary' },
            @{ code = 'AuthorizationFailed'; message = 'not authorized' }) }
        Assert ((Start-LabSetup) -eq 17) 'must fail mixed'
        Assert ($script:ProvisionCalls.Count -eq 1) 'must not retry mixed'
    }
    Test 'Distinct unknown CLI failure cannot be hidden by a transient deployment' {
        Reset-Fixture recover
        $script:OutputFailure += "`nERROR: Unrecognized internal failure."
        Assert ((Start-LabSetup) -eq 17) 'unknown CLI failure was hidden'
        Assert ($script:ProvisionCalls.Count -eq 1) 'unknown mixed failure retried'
    }
    Test 'Unknown, naming, quota, authorization and ambiguous 409 are not retried' {
        foreach ($code in @('Unexpected', 'RequestConflict', 'QuotaExceeded', 'AuthorizationFailed', '409', 'InvalidTemplate', 'NameUnavailable')) {
            Reset-Fixture permanent
            $script:Failure = @{ code = $code; message = 'Something failed' }
            Assert ((Start-LabSetup) -eq 17) "wrong exit for $code"
            Assert ($script:ProvisionCalls.Count -eq 1) "retried $code"
        }
    }
    Test 'A transient child cannot hide unknown or permanent parent code' {
        foreach ($code in @('AuthorizationFailed', 'UnexpectedFailure')) {
            $leaves = @(Get-ErrorLeaves @{ code = $code; details = @(@{ code = '503' }) })
            Assert ($leaves.Count -eq 2) 'parent was discarded'
            Assert ((Get-LeafKind $leaves[0]) -in @('Permanent', 'Unknown')) 'parent must veto retry'
            $leaves = @(Get-ErrorLeaves @{ code = $code; error = @{ code = '503' } })
            Assert ($leaves.Count -eq 2) 'outer error code was discarded'
            Assert ((Get-LeafKind $leaves[0]) -in @('Permanent', 'Unknown')) 'outer error must veto retry'
        }
    }
    Test 'Capacity or quota embedded in a 503 message is permanent' {
        Reset-Fixture
        foreach ($message in @('Insufficient capacity', 'Capacity constraints prevent allocation', 'Quota exceeded')) {
            $leaf = [pscustomobject]@{ code = 'ServiceUnavailable'; message = $message; target = '' }
            Assert ((Get-LeafKind $leaf) -eq 'Permanent') "retried $message"
        }
        Test 'ServiceUnavailable with long-term capacity fails without retry' {
            Reset-Fixture permanent
            $script:Failure = @{ code = 'ServiceUnavailable'; message = 'Long-term regional capacity exhausted; allocation is unavailable.' }
            Assert ((Start-LabSetup) -eq 17) 'long-term capacity was accepted'
            Assert ($script:ProvisionCalls.Count -eq 1) 'long-term capacity retried'
        }
    }
    Test 'Unavailable diagnostics allow only unambiguous captured error' {
        Reset-Fixture recover
        $script:DiagnosticsAvailable = $false
        Assert ((Start-LabSetup) -eq 0) 'known captured 503 should recover'
        Reset-Fixture unknown
        $script:DiagnosticsAvailable = $false
        $script:OutputFailure = 'deployment failed for an unknown reason'
        Assert ((Start-LabSetup) -eq 17) 'unknown output must fail'
        Assert ($script:ProvisionCalls.Count -eq 1) 'unknown retried'
    }
    Test 'Captured azd and ARM SDK error formats retain nested permanent vetoes' {
        Reset-Fixture
        $native = "ERROR: deployment failed`nDeployment Error Details:`nRequestConflict: Another operation is in progress on Cognitive Services."
        $leaves = @(Get-OutputLeaves $native)
        Assert ($leaves.Count -eq 1 -and (Get-LeafKind $leaves[0]) -eq 'Conflict') 'azd details format unsupported'
        $native = "ERROR: deployment failed`nRESPONSE 429: 429 Too Many Requests`nERROR CODE: TooManyRequests"
        $leaves = @(Get-OutputLeaves $native)
        Assert ($leaves.Count -eq 2) 'ARM SDK status/code not captured'
        Assert (@($leaves | Where-Object { (Get-LeafKind $_) -ne 'Throttle' }).Count -eq 0) '429 not classified'
        $native = 'ERROR: deployment failed' + "`n" + '{"error":{"code":"DeploymentFailed","details":[{"code":"503"},{"code":"QuotaExceeded"}]}}'
        $leaves = @(Get-OutputLeaves $native)
        Assert (@($leaves | Where-Object { (Get-LeafKind $_) -eq 'Permanent' }).Count -eq 1) 'trailing JSON quota lost'
        $native = "deployment failed`nServiceUnavailable: retry later`nUnrecognizedFailure: no"
        $leaves = @(Get-OutputLeaves $native)
        Assert (@($leaves | Where-Object { (Get-LeafKind $_) -eq 'Unknown' }).Count -eq 1) 'unknown mixed CLI leaf lost'
    }
    Test 'Conflict outside pinned account is not resubmitted' {
        Reset-Fixture
        $leaf = [pscustomobject]@{ code = 'RequestConflict'; message = 'Another operation is in progress.'
            target = '/subscriptions/99999999-9999-9999-9999-999999999999/resourceGroups/elsewhere/providers/Microsoft.CognitiveServices/accounts/other' }
        Assert ((Get-LeafKind $leaf) -eq 'Unknown') 'foreign conflict accepted'
    }
    Test 'Conflict without live state permissions fails rather than resubmitting' {
        Reset-Fixture state-denied
        $script:Failure = @{ code = 'RequestConflict'; message = 'Another operation is in progress.' }
        $script:OutputFailure = "deployment failed`nRequestConflict: Another Cognitive Services operation is in progress."
        Assert ((Start-LabSetup) -eq 1) 'unreadable live state accepted'
        Assert ($script:ProvisionCalls.Count -eq 1) 'conflict retried without state evidence'
    }
    Test 'Busy account polling consumes overall budget without resubmission' {
        Reset-Fixture busy
        $script:Failure = @{ code = 'RequestConflict'; message = 'Another operation is in progress.' }
        $script:OutputFailure = "deployment failed`nRequestConflict: Another Cognitive Services operation is in progress."
        $script:TimeoutSeconds = 1
        ${function:Wait-Budget} = $script:OriginalWait
        try {
            Assert ((Start-LabSetup) -eq 124) 'busy polling exceeded budget'
            Assert ($script:ProvisionCalls.Count -eq 1) 'busy account resubmitted'
        } finally { Install-FakeRunner }
    }
    Test 'Exactly three total attempts on persistent transient failure' {
        Reset-Fixture exhaust
        Assert ((Start-LabSetup) -eq 17) 'native failure lost'
        Assert (($script:ProvisionCalls -join ',') -eq 'up,provision,provision') 'attempt bound wrong'
        Assert ($script:Waits.Count -eq 2) 'must not wait after final failure'
    }
    Test 'Later workflow failure is not a provisioning retry' {
        Reset-Fixture later
        $script:StaleDeployment = $true
        $script:OutputFailure = "ERROR: error executing step command 'deploy': failed to deploy application`nCode: ServiceUnavailable`nMessage: temporary"
        Assert ((Start-LabSetup) -eq 17) 'native failure lost'
        Assert ($script:ProvisionCalls.Count -eq 1) 'later phase retried'
        Assert (@($script:Calls | Where-Object { ($_.Arguments -join ' ') -match '^deployment operation' }).Count -eq 0) 'read stale operations after a later-phase failure'
    }
    Test 'Context drift prevents a second attempt' {
        Reset-Fixture context-drift
        Assert ((Start-LabSetup) -eq 1) 'must reject drift'
        Assert ($script:ProvisionCalls.Count -eq 1) 'context drift retried'
    }
    Test 'Existing context mismatch is rejected before provisioning' {
        Reset-Fixture
        $script:EnvValues.AZURE_SUBSCRIPTION_ID = '99999999-9999-9999-9999-999999999999'
        Assert ((Start-LabSetup) -eq 1) 'context mismatch accepted'
        Assert ($script:ProvisionCalls.Count -eq 0) 'provisioned incorrect context'
        Assert (@($script:Calls | Where-Object { ($_.Arguments -join ' ') -match '^env set' }).Count -eq 0) 'mutated conflicting environment'
    }
    Test 'Inherited process context cannot override pinned target' {
        Reset-Fixture
        $old = $env:AZURE_LOCATION
        try {
            $env:AZURE_LOCATION = 'westus'
            Assert ((Start-LabSetup) -eq 1) 'inherited context accepted'
            Assert ($script:ProvisionCalls.Count -eq 0) 'inherited context provisioned'
        } finally { $env:AZURE_LOCATION = $old }
    }
    Test 'Authentication preflight failure makes zero provisioning attempts' {
        Reset-Fixture auth
        Assert ((Start-LabSetup) -eq 1) 'auth failure accepted'
        Assert ($script:ProvisionCalls.Count -eq 0) 'provisioned unauthenticated'
    }
    Test 'Explicit initialization creates one named environment before attempts' {
        Reset-Fixture
        $script:EnvExists = $false
        $script:InitializeEnvironment = $true
        Assert ((Start-LabSetup) -eq 0) 'explicit initialization failed'
        Assert (@($script:Calls | Where-Object {
            ($_.Arguments -join ' ') -match ('^env new ' + [regex]::Escape($script:FixtureEnvironment) + ' --subscription')
        }).Count -eq 1) 'wrong creation'
        Assert (@($script:Calls | Where-Object { ($_.Arguments -join ' ') -match '(delete|purge|reset|down|account set)' }).Count -eq 0) 'unsafe command'
    }
    Test 'Four-input student initialization resolves user and preserves template naming' {
        Reset-Fixture
        Use-StudentDefaults
        Assert ((Start-LabSetup) -eq 0) 'basic student path failed'
        Assert ($script:ProjectName -eq "ai-project-$script:EnvironmentName") 'wrong template project default'
        Assert ($script:PrincipalId -eq '22222222-2222-2222-2222-222222222222' -and $script:PrincipalType -eq 'User') 'signed-in user not resolved'
        Assert ($script:AccountId -eq $script:RemoteAccountId) 'account not adopted from successful azd outputs'
        Assert (@($script:Calls | Where-Object { ($_.Arguments -join ' ') -match '^env set AZURE_AI_ACCOUNT_NAME ' }).Count -eq 0) 'invented account input before first provisioning'
        Assert (@($script:Calls | Where-Object { ($_.Arguments -join ' ') -match '^ad signed-in-user show' }).Count -eq 1) 'wrong supported Graph lookup count'
        Assert (@($script:Calls | Where-Object { ($_.Arguments -join ' ') -match '^account set|^account get-access-token|^rest ' }).Count -eq 0) 'changed global account, exposed a token or used unsupported scoping'
    }
    Test 'Generated account is discovered only from current scoped deployment before retry' {
        Reset-Fixture recover
        Use-StudentDefaults
        Assert ((Start-LabSetup) -eq 0) 'generated-name recovery failed'
        Assert (($script:ProvisionCalls -join ',') -eq 'up,provision') 'wrong recovery phases'
        Assert ($script:Pinned.AZURE_AI_ACCOUNT_NAME -eq 'offline-account') 'discovered identity not pinned'
        $firstUp = -1
        $accountPin = -1
        for ($i = 0; $i -lt $script:Calls.Count; $i++) {
            $call = $script:Calls[$i]
            if ($call.Tool -eq 'azd' -and $call.Arguments[0] -eq 'up') { $firstUp = $i }
            if (($call.Arguments -join ' ') -match '^env set AZURE_AI_ACCOUNT_NAME ') { $accountPin = $i }
        }
        Assert ($firstUp -ge 0 -and $accountPin -gt $firstUp) 'account name was selected instead of discovered'
    }
    Test 'Generated account without current discovery fails explicitly, without guessing' {
        Reset-Fixture recover
        Use-StudentDefaults
        $script:DiagnosticsAvailable = $false
        Assert ((Start-LabSetup) -eq 1) 'missing generated identity accepted'
        Assert ($script:ProvisionCalls.Count -eq 1) 'retried without account identity'
    }
    Test 'Stale ai-project errors do not override a current unknown top-level failure' {
        Reset-Fixture unknown
        $script:StaleDeployment = $true
        $script:OutputFailure = 'ERROR: deployment failed for an unknown top-level reason'
        Assert ((Start-LabSetup) -eq 17) 'stale transient evidence accepted'
        Assert ($script:ProvisionCalls.Count -eq 1) 'stale evidence retried'
        Assert (@($script:Calls | Where-Object { ($_.Arguments -join ' ') -match '^deployment operation' }).Count -eq 0) 'read stale operations'
    }
    Test 'Non-user automatic identity and denied Graph resolution fail before provisioning' {
        foreach ($kind in @('servicePrincipal', 'denied')) {
            Reset-Fixture
            Use-StudentDefaults
            if ($kind -eq 'denied') { $script:GraphDenied = $true } else { $script:AuthType = $kind }
            Assert ((Start-LabSetup) -eq 1) "unsafe principal resolution: $kind"
            Assert ($script:ProvisionCalls.Count -eq 0) 'provisioned with unknown principal'
        }
    }
    Test 'Graph lookup rejects mismatched default tenant or user without changing context' {
        foreach ($kind in @('tenant', 'user', 'missing-tenant')) {
            Reset-Fixture
            Use-StudentDefaults
            if ($kind -eq 'tenant') { $script:DefaultTenantId = '99999999-9999-9999-9999-999999999999' }
            elseif ($kind -eq 'user') { $script:DefaultUserName = 'other@example.invalid' }
            else { $script:TenantId = '' }
            Assert ((Start-LabSetup) -eq 1) "unverified Graph context accepted: $kind"
            Assert ($script:GraphCalls -eq 0 -and $script:ProvisionCalls.Count -eq 0) 'queried Graph or provisioned using unverified tenant'
            Assert (@($script:Calls | Where-Object { ($_.Arguments -join ' ') -match '^account set' }).Count -eq 0) 'changed global context'
        }
    }
    Test 'Graph context drift after lookup fails, and explicit principal bypasses Graph safely' {
        Reset-Fixture
        Use-StudentDefaults
        $script:DriftDefaultAfterGraph = $true
        Assert ((Start-LabSetup) -eq 1) 'Graph context drift accepted'
        Assert ($script:GraphCalls -eq 1 -and $script:ProvisionCalls.Count -eq 0) 'drift should fail before provisioning'
        Reset-Fixture
        $script:DefaultTenantId = '99999999-9999-9999-9999-999999999999'
        Assert ((Start-LabSetup) -eq 0) 'explicit principal fallback failed'
        Assert ($script:GraphCalls -eq 0) 'explicit principal triggered Graph lookup'
    }
    Test 'Missing environment without initialization fails rather than selecting defaults' {
        Reset-Fixture
        $script:EnvExists = $false
        Assert ((Start-LabSetup) -eq 1) 'missing environment accepted'
        Assert ($script:ProvisionCalls.Count -eq 0) 'provisioned default'
    }
    Test 'Model, output, project and verification permissions must all pass' {
        foreach ($scenario in @('model-missing', 'wrong-output', 'bad-project', 'verification-auth')) {
            Reset-Fixture $scenario
            Assert ((Start-LabSetup) -eq 1) "verification incorrectly succeeded: $scenario"
            Assert ($script:ProvisionCalls.Count -eq 1) 'verification must not reprovision'
        }
    }
    Test 'Verification reads recover from bounded 429 and 503 without reprovisioning' {
        foreach ($code in @('429', '503')) {
            Reset-Fixture
            $script:StateQueryFaults = 2
            $script:ReadFaultCode = $code
            Assert ((Start-LabSetup) -eq 0) "verification read failed for $code"
            Assert ($script:StateQueries -eq 3) 'query retry count wrong'
            Assert ($script:ProvisionCalls.Count -eq 1) 'read failure reran provisioning'
        }
    }
    Test 'Verification read retries are bounded and permanent failures are not retried' {
        Reset-Fixture
        $script:StateQueryFaults = 10
        Assert ((Start-LabSetup) -eq 1) 'persistent 503 verification accepted'
        Assert ($script:StateQueries -eq 3) 'read retries unbounded'
        Reset-Fixture
        $script:StateQueryFaults = 10
        $script:ReadFaultCode = 'AuthorizationFailed'
        $result = Start-LabSetup
        Assert ($result -eq 1) "authorization verification accepted: $result"
        Assert ($script:StateQueries -eq 1) 'permanent read retried'
    }
    Test 'Timeout and cancellation return explicit statuses without retry' {
        Reset-Fixture timeout
        Assert ((Start-LabSetup) -eq 124) 'timeout status'
        Reset-Fixture cancel
        Assert ((Start-LabSetup) -eq 130) 'cancellation status'
        Assert ($script:ProvisionCalls.Count -eq 1) 'retried cancellation'
    }
    Test 'Local same-environment guard rejects duplicate invocation' {
        Reset-Fixture
        $held = [IO.File]::Open($script:FixtureLock, 'OpenOrCreate', 'ReadWrite', 'None')
        try {
            $result = Start-LabSetup
            Assert ($result -eq 1) "duplicate accepted: $result"
            Assert ($script:Calls.Count -eq 0) 'duplicate reached CLI'
        } finally { $held.Dispose() }
    }
    Test 'Account live work is polled before resubmitting' {
        Reset-Fixture wait
        $script:Clock = [Diagnostics.Stopwatch]::StartNew()
        $script:LogPath = Join-Path $script:TestRoot 'state.jsonl'
        Wait-AccountIdle
        Assert ($script:StateQueries -eq 3) 'did not wait for success'
        Assert (($script:Waits -join ',') -eq '5,5') 'poll delays missing'
    }
    Test 'Backoff is exponential, capped and jittered; server minimum wins' {
        $first = Get-RetryDelay 1 ''
        $second = Get-RetryDelay 2 ''
        $capped = Get-RetryDelay 10 ''
        Assert ($first -ge 5 -and $first -le 6 -and $second -ge 10 -and $second -le 11) 'wrong backoff'
        Assert ($capped -eq 60) 'cap missing'
        Assert ((Get-RetryDelay 1 'Retry-After: 120') -eq 120) 'server minimum was capped'
        $now = [DateTimeOffset]::Parse('2026-01-01T00:00:00Z')
        Assert ((Get-RetryDelay 1 'Retry-After: Thu, 01 Jan 2026 00:02:00 GMT' $now) -eq 120) 'HTTP date unsupported'
    }
    Test 'Diagnostics persist codes and identities but never raw secret messages' {
        Reset-Fixture permanent
        $script:Failure = @{ code = 'AuthorizationFailed'; message = 'secret-canary token=abc password=xyz' }
        $null = Start-LabSetup
        $saved = Get-Content -LiteralPath $script:LogPath -Raw
        Assert ($saved -match 'AuthorizationFailed') 'missing error code'
        Assert ($saved -notmatch 'secret-canary|token=abc|password=xyz') 'secret message persisted'
    }
    Test 'Real wait stops at hard budget including a long Retry-After' {
        Reset-Fixture
        $script:Clock = [Diagnostics.Stopwatch]::StartNew()
        $script:TimeoutSeconds = 1
        $caught = $false
        try { & $script:OriginalWait 120 } catch [TimeoutException] { $caught = $true }
        Assert $caught 'budget did not interrupt long wait'
        Assert ($script:Clock.Elapsed.TotalSeconds -lt 2) 'budget overrun'
    }
    Test 'Real process runner captures both streams and native exit from .cmd' {
        Reset-Fixture
        & $script:OriginalInitializer
        $script:RepoRoot = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
        $script:Clock = [Diagnostics.Stopwatch]::StartNew()
        $script:CliPaths = @{ fake = (Join-Path $PSScriptRoot 'fake-cli.cmd') }
        $r = & $script:OriginalRunner fake @('streams', 'space and ''quote')
        Assert ($r.ExitCode -eq 23) "wrong exit $($r.ExitCode)"
        Assert ($r.StdOut -match 'stdout-line' -and $r.StdOut -match "space and 'quote") 'stdout/argument lost'
        Assert ($r.StdErr -match 'stderr-line') 'stderr lost'
    }
    Test 'Real timeout kills only owned child tree and preserves unrelated process' {
        Reset-Fixture
        $script:Clock = [Diagnostics.Stopwatch]::StartNew()
        $script:TimeoutSeconds = 3
        $script:CliPaths = @{ fake = (Join-Path $PSScriptRoot 'fake-cli.cmd') }
        $pidFile = Join-Path $script:TestRoot 'descendant.pid'
        $other = Start-Process (Get-WindowsPowerShellExecutable) -ArgumentList '-NoProfile -NonInteractive -Command Start-Sleep -Seconds 30' -PassThru -WindowStyle Hidden
        try {
            $caught = $false
            try { & $script:OriginalRunner fake @('sleep', $pidFile) } catch [TimeoutException] { $caught = $true }
            Assert $caught 'expected process timeout'
            Assert (Test-Path $pidFile) 'fake descendant never started'
            $descendant = [int](Get-Content $pidFile)
            Start-Sleep -Milliseconds 300
            Assert (!(Get-Process -Id $descendant -ErrorAction SilentlyContinue)) 'owned descendant survived'
            Assert (!$other.HasExited) 'unrelated process was killed'
        } finally {
            if (!$other.HasExited) { Stop-Process -Id $other.Id -Force }
            $other.Dispose()
        }
    }
    Test 'Real cancel file interrupts owned CLI process' {
        Reset-Fixture
        $script:Clock = [Diagnostics.Stopwatch]::StartNew()
        $script:CancelFile = Join-Path $script:TestRoot 'cancel.signal'
        $script:CliPaths = @{ fake = (Join-Path $PSScriptRoot 'fake-cli.cmd') }
        $caught = $false
        try { & $script:OriginalRunner fake @('cancel', $script:CancelFile) }
        catch [OperationCanceledException] { $caught = $true }
        Assert $caught 'cancellation was not observed'
    }
    Test 'Real four-input student entry point initializes and recovers using process-level fakes' {
        Reset-Fixture
        Use-StudentDefaults
        $oldPath = $env:PATH
        $oldFakeRoot = $env:LAB_SETUP_FAKE_ROOT
        $oldInitialize = $env:LAB_SETUP_FAKE_INITIALIZE
        try {
            $env:PATH = "$PSScriptRoot\bin;$oldPath"
            $env:LAB_SETUP_FAKE_ROOT = $script:TestRoot
            $env:LAB_SETUP_FAKE_INITIALIZE = '1'
            $script:EnvValues | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $script:TestRoot 'environment.json')
            $output = & (Get-WindowsPowerShellExecutable) -NoProfile -ExecutionPolicy Bypass -File "$PSScriptRoot\..\setup-lab.ps1" `
                -EnvironmentName $script:EnvironmentName -SubscriptionId $script:SubscriptionId `
                -ResourceGroup $script:ResourceGroup -Location $script:Location -InitializeEnvironment -TimeoutSeconds 180
            $code = $LASTEXITCODE
            $receipts = [regex]::Matches(($output -join "`n"), '(?m)^Setup diagnostics:\s*(?<path>[^\r\n]+)$')
            foreach ($receipt in $receipts) {
                $path = $receipt.Groups['path'].Value.Trim()
                Assert ((Split-Path -Parent $path) -eq $script:LogsRoot -and
                    (Split-Path -Leaf $path).StartsWith("$script:FixtureEnvironment-", [StringComparison]::OrdinalIgnoreCase)) 'unexpected child diagnostic path'
                $null = $script:OwnedDiagnostics.Add($path)
            }
            Assert ($receipts.Count -eq 1) 'child did not report its exact diagnostic path'
            Assert ($code -eq 0) "real entry failed ($code): $($output -join '; ')"
            Assert (($output -join "`n") -match 'Provisioning verified') 'real verification did not run'
            $calls = @(Get-Content -LiteralPath (Join-Path $script:TestRoot 'calls.jsonl') | ForEach-Object { $_ | ConvertFrom-Json })
            $verbs = @($calls | Where-Object { $_.tool -eq 'azd' -and $_.arguments[0] -in @('up', 'provision') } |
                ForEach-Object { $_.arguments[0] })
            Assert (($verbs -join ',') -eq 'up,provision') 'real CLI workflow did not recover selectively'
        } finally {
            $env:PATH = $oldPath
            $env:LAB_SETUP_FAKE_ROOT = $oldFakeRoot
            $env:LAB_SETUP_FAKE_INITIALIZE = $oldInitialize
        }
    }
}
finally {
    ${function:Invoke-SetupCli} = $script:OriginalRunner
    ${function:Wait-Budget} = $script:OriginalWait
    ${function:Initialize-ChildRunner} = $script:OriginalInitializer
    ${function:Write-Evidence} = $script:OriginalEvidence
    foreach ($path in $script:OwnedDiagnostics) {
        if (Test-Path -LiteralPath $path) { Remove-Item -LiteralPath $path -Force }
    }
    if (Test-Path -LiteralPath $script:FixtureLock) { Remove-Item -LiteralPath $script:FixtureLock -Force }
    foreach ($name in @('state.jsonl', 'descendant.pid', 'cancel.signal', 'environment.json', 'calls.jsonl', 'created')) {
        $path = Join-Path $script:TestRoot $name
        if (Test-Path -LiteralPath $path) { Remove-Item -LiteralPath $path -Force }
    }
    # Nonrecursive deletion refuses to remove unexpected files.
    [IO.Directory]::Delete($script:TestRoot, $false)
    try {
        Test 'Cleanup removes exact run-owned diagnostics and preserves an untracked sentinel' {
            foreach ($path in $script:OwnedDiagnostics) {
                Assert (!(Test-Path -LiteralPath $path)) "test diagnostic remains: $path"
            }
            Assert (Test-Path -LiteralPath $script:CleanupSentinel) 'cleanup touched an untracked diagnostic'
            Assert ((Get-Content -LiteralPath $script:CleanupSentinel -Raw).Trim() -eq 'cleanup-guard') 'cleanup changed an untracked diagnostic'
        }
    } finally {
        if (Test-Path -LiteralPath $script:CleanupSentinel) { Remove-Item -LiteralPath $script:CleanupSentinel -Force }
    }
}
Write-Host "$($script:Tests - $script:Failed)/$script:Tests tests passed."
if ($script:Failed) { exit 1 }
exit 0
