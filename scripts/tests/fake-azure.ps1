# Strict, process-level Azure/azd stand-ins. Unknown commands fail; never delegates.
$ErrorActionPreference = 'Stop'
if (!$env:LAB_SETUP_FAKE_ROOT -or !(Test-Path -LiteralPath $env:LAB_SETUP_FAKE_ROOT)) { exit 91 }
$tool = $args[0]
$arguments = @($args | Select-Object -Skip 1)
$statePath = Join-Path $env:LAB_SETUP_FAKE_ROOT 'environment.json'
$state = Get-Content -LiteralPath $statePath -Raw | ConvertFrom-Json
@{ tool = $tool; arguments = $arguments } | ConvertTo-Json -Compress |
    Add-Content -LiteralPath (Join-Path $env:LAB_SETUP_FAKE_ROOT 'calls.jsonl')
function Json($Value) { ConvertTo-Json -InputObject $Value -Compress -Depth 10 }
$accountId = $state.AZURE_AI_ACCOUNT_ID
if ($tool -eq 'azd') {
    switch ($arguments[0]) {
        'auth' { Write-Output 'Authenticated (offline fake)'; exit 0 }
        'env' {
            switch ($arguments[1]) {
                'select' {
                    if ($env:LAB_SETUP_FAKE_INITIALIZE -eq '1' -and !(Test-Path (Join-Path $env:LAB_SETUP_FAKE_ROOT 'created'))) {
                        [Console]::Error.WriteLine('environment not found')
                        exit 1
                    }
                    exit 0
                }
                'new' { 'created' | Set-Content -LiteralPath (Join-Path $env:LAB_SETUP_FAKE_ROOT 'created'); exit 0 }
                'get-value' {
                    $value = $state.PSObject.Properties[$arguments[2]]
                    if ($null -eq $value) { [Console]::Error.WriteLine('key not found'); exit 1 }
                    Write-Output $value.Value
                    exit 0
                }
                'set' {
                    $state | Add-Member -NotePropertyName $arguments[2] -NotePropertyValue $arguments[3] -Force
                    $state | ConvertTo-Json | Set-Content -LiteralPath $statePath
                    exit 0
                }
            }
        }
        'up' {
            Write-Output "ERROR: error executing step command 'provision': deployment failed"
            Write-Output 'Code: ServiceUnavailable'
            Write-Output 'Message: Offline transient fixture.'
            exit 17
        }
        'provision' {
            $state | Add-Member -NotePropertyName AZURE_AI_ACCOUNT_NAME -NotePropertyValue $accountId.Split('/')[-1] -Force
            $state.AZURE_AI_PROJECT_ID = "$accountId/projects/$($state.AZURE_AI_PROJECT_NAME)"
            $state | ConvertTo-Json | Set-Content -LiteralPath $statePath
            Write-Output 'SUCCESS: offline fake provision'
            exit 0
        }
    }
}
if ($tool -eq 'az') {
    $prefix = ($arguments | Select-Object -First 4) -join ' '
    if ($prefix -eq 'ad signed-in-user show --query') {
        if ($arguments -contains '--subscription') { exit 94 }
        Json '22222222-2222-2222-2222-222222222222'
        exit 0
    }
    if ($arguments -notcontains '--subscription' -and $prefix -notlike 'account show *') { exit 92 }
    if ($arguments -contains '--subscription' -and $arguments -notcontains $state.AZURE_SUBSCRIPTION_ID) { exit 92 }
    switch -Wildcard ($prefix) {
        'account show *' { Json @{ id = $state.AZURE_SUBSCRIPTION_ID; state = 'Enabled'; userType = 'user'; userName = 'student@example.invalid'; tenantId = '33333333-3333-3333-3333-333333333333' }; exit 0 }
        'deployment group show --resource-group' {
            Json @{ id = "/subscriptions/$($state.AZURE_SUBSCRIPTION_ID)/resourceGroups/$($state.AZURE_RESOURCE_GROUP)/providers/Microsoft.Resources/deployments/ai-project"
                state = 'Failed'; time = [DateTime]::UtcNow.ToString('o'); correlationId = [Guid]::Empty.ToString()
                error = @{ code = 'DeploymentFailed' } }
            exit 0
        }
        'deployment operation group list' {
            Json @(
                @{ state = 'Succeeded'; type = 'Microsoft.CognitiveServices/accounts'; target = $accountId; status = $null; requestId = '' },
                @{ state = 'Failed'; type = 'Microsoft.CognitiveServices/accounts/deployments'; target = "$accountId/deployments/gpt-5.1"
                    status = @{ error = @{ code = 'ServiceUnavailable'; message = 'Offline transient fixture.' } }; requestId = '' }
            )
            exit 0
        }
        'cognitiveservices account show --resource-group' {
            Json @{ id = $accountId; location = $state.AZURE_LOCATION; state = 'Succeeded' }; exit 0
        }
        'resource show --ids *' { Json @{ id = $state.AZURE_AI_PROJECT_ID; state = 'Succeeded' }; exit 0 }
        'cognitiveservices account deployment list' { Json @(@{ name = 'gpt-5.1'; state = 'Succeeded' }); exit 0 }
    }
}
[Console]::Error.WriteLine("Unexpected fake command: $tool $($arguments -join ' ')")
exit 93
