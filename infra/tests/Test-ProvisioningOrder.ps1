[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$infraRoot = Split-Path $PSScriptRoot -Parent
$compiledPath = Join-Path ([IO.Path]::GetTempPath()) ("lab-bicep-{0}.json" -f [guid]::NewGuid())

function Assert-True {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) {
        throw $Message
    }
}

function Assert-Dependency {
    param([object]$Resources, [string]$Resource, [string]$Dependency)
    Assert-True (@($Resources.$Resource.dependsOn) -contains $Dependency) "$Resource must depend on $Dependency."
}

try {
    # Windows PowerShell treats redirected native stderr warnings as errors.
    $ErrorActionPreference = 'Continue'
    & az bicep build --file (Join-Path $infraRoot 'main.bicep') --outfile $compiledPath
    $buildExitCode = $LASTEXITCODE
    $ErrorActionPreference = 'Stop'
    if ($buildExitCode -ne 0) {
        throw "Bicep compilation failed with exit code $buildExitCode."
    }

    $template = Get-Content $compiledPath -Raw | ConvertFrom-Json
    $module = @($template.resources | Where-Object { $_.type -eq 'Microsoft.Resources/deployments' })
    Assert-True ($module.Count -eq 1) 'Expected one top-level project module.'
    $projectTemplate = $module[0].properties.template
    $resources = $projectTemplate.resources
    Assert-True ($null -ne $resources.aiAccount) 'Expected symbolic resource names in the compiled project module.'

    foreach ($child in @('modelDeployments', 'project', 'aiFoundryAccountCapabilityHost')) {
        Assert-Dependency $resources $child 'aiAccount'
    }
    Assert-Dependency $resources 'project' 'modelDeployments'
    Assert-Dependency $resources 'aiFoundryAccountCapabilityHost' 'project'
    $connectionWriters = @('appInsightConnection', 'aiConnections', 'storage', 'acr', 'bingGrounding', 'bingCustomGrounding', 'azureAiSearch')
    foreach ($writer in $connectionWriters) {
        Assert-Dependency $resources $writer 'project'
        Assert-Dependency $resources $writer 'aiFoundryAccountCapabilityHost'
    }

    foreach ($loop in @('modelDeployments', 'aiConnections')) {
        Assert-True ($resources.$loop.copy.mode -eq 'serial') "$loop must remain sequential."
        Assert-True ($resources.$loop.copy.batchSize -eq 1) "$loop must deploy one entry per batch."
    }
    Assert-True ($resources.modelDeployments.copy.count -eq "[length(coalesce(parameters('deployments'), createArray()))]") 'Empty model lists must remain supported.'
    Assert-True ($resources.aiFoundryAccountCapabilityHost.condition -eq "[parameters('enableHostedAgents')]") 'Hosted agents must remain conditional.'
    Assert-True ($resources.appInsightConnection.condition -eq "[parameters('enableMonitoring')]") 'Monitoring connections must remain conditional.'
    foreach ($optional in @('storage', 'acr', 'bingGrounding', 'bingCustomGrounding', 'azureAiSearch')) {
        Assert-True (-not [string]::IsNullOrWhiteSpace($resources.$optional.condition)) "$optional must remain conditional."
    }

    Assert-True ($null -eq $resources.logAnalytics.dependsOn) 'Log Analytics must not wait for account operations.'
    Assert-True (@($resources.applicationInsights.dependsOn).Count -eq 1) 'Application Insights should only wait for Log Analytics.'
    Assert-Dependency $resources 'applicationInsights' 'logAnalytics'
    Assert-True ($null -eq $resources.localUserAiDeveloperRoleAssignment.dependsOn) 'Independent resource group RBAC must not be serialized.'

    $parameters = Get-Content (Join-Path $infraRoot 'main.parameters.json') -Raw | ConvertFrom-Json
    Assert-True ($parameters.parameters.enableHostedAgents.value -eq '${ENABLE_HOSTED_AGENTS=true}') 'Do not silently disable hosted agents.'
    Assert-True ($parameters.parameters.enableMonitoring.value -eq '${ENABLE_MONITORING=true}') 'Do not silently disable monitoring.'

    # Check the emitted graph, including the collection-wide model dependency.
    $visiting = @{}
    $visited = @{}
    function Visit-Resource {
        param([string]$Name)
        if ($visited[$Name]) { return }
        if ($visiting[$Name]) { throw "Dependency cycle at $Name." }
        $visiting[$Name] = $true
        foreach ($dependency in @($resources.$Name.dependsOn)) {
            if ($null -eq $dependency) { continue }
            Assert-True ($null -ne $resources.PSObject.Properties[$dependency]) "Unknown dependency $dependency."
            Visit-Resource $dependency
        }
        $visiting[$Name] = $false
        $visited[$Name] = $true
    }
    foreach ($resource in $resources.PSObject.Properties.Name) {
        Visit-Resource $resource
    }

    Write-Host 'PASS: compiled account ordering, connection gates, serial loops, conditional resources, unchanged defaults, and acyclic dependency graph.'
    Write-Host 'Static checks only: hosted-on/off and empty/multiple-model deployments still require an Azure pilot.'
}
finally {
    if (Test-Path -LiteralPath $compiledPath) {
        Remove-Item -LiteralPath $compiledPath
    }
}
