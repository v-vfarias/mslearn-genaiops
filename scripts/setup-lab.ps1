#requires -Version 5.1


<#
.SYNOPSIS
Provision this infrastructure-only lab with bounded, selective recovery.
.DESCRIPTION
Authenticate Azure CLI and azd interactively BEFORE running this script. Supply the
same environment, subscription, resource group and location on every invocation.
The named azd environment is selected, or created with -InitializeEnvironment.
Optional names/principal settings are reused from the selected environment.
Otherwise, the project uses the template default ai-project-<environment>, and the
signed-in Azure CLI user's object ID is resolved in the explicitly named
subscription. Non-user identities require explicit PrincipalId and PrincipalType.
Graph's CLI command has no subscription flag: automatic lookup requires the
default CLI tenant/user to match the pinned subscription's tenant/user. Otherwise
supply PrincipalId/PrincipalType explicitly; the wrapper never changes the default.
Run from Windows PowerShell 5.1 or PowerShell 7 on Windows. CLI children always use
the installed Windows PowerShell executable under SystemRoot, not the parent host.
An omitted AccountName preserves Bicep's uniqueString naming. Its identity is
discovered from the current scoped deployment or successful azd outputs, never by
reimplementing the hash or choosing an arbitrary account in the resource group.

Attempt one runs azd up --no-prompt. Only verified provisioning failures can retry
with azd provision --no-prompt (three TOTAL attempts). There are no services or
hooks in this repository; a later app/restore/package/deploy failure is not retried.
No deletes, resets, purges, region changes or remote cancellation are performed.
The default 1800-second budget includes preflight, commands, queries and waits.
Ctrl+C, a CancelFile, or timeout terminates only owned local child processes.
Azure operations may continue. Provisioning success is NOT an inference smoke test.

Only selected identities, states, error codes and request/correlation IDs are saved
under logs\setup. Native provisioning output is visible but is NOT persisted.
The local environment lock cannot coordinate other machines or direct azd users.
.EXAMPLE
.\scripts\setup-lab.ps1 -EnvironmentName lab01 -SubscriptionId <subscription-guid> `
    -ResourceGroup rg-lab01 -Location eastus2
Use an existing named environment; preserve existing names and principal settings.
.EXAMPLE
.\scripts\setup-lab.ps1 -EnvironmentName lab01 -SubscriptionId <subscription-guid> `
    -ResourceGroup rg-lab01 -Location eastus2 -InitializeEnvironment
Student path: use the signed-in user and template naming. Optional explicit
AccountName/ProjectName/PrincipalId/PrincipalType remain available for custom setups.
.NOTES
Exit codes: 0 verified provisioning; native provisioning failure code on unrecovered
failure; 1 preflight/verification failure; 124 budget expired; 130 CancelFile.
Ctrl+C uses the hosting PowerShell cancellation status, and still runs cleanup.
RequiredModelDeployment defaults to the repository's gpt-5.1 deployment; specify it
when intentionally customizing infra. All names reported by azd are also verified.
Read-only queries retry only recognized 429/503 errors, at most three tries per
query within the same overall budget; this never re-runs provisioning.
#>
[CmdletBinding()]
param(
    [ValidatePattern('^[A-Za-z0-9][A-Za-z0-9_-]{0,63}$')][string]$EnvironmentName,
    [ValidatePattern('^[0-9a-fA-F-]{36}$')][string]$SubscriptionId,
    [ValidatePattern('^[A-Za-z0-9_.()-]{1,90}$')][string]$ResourceGroup,
    [ValidatePattern('^[a-z0-9]+$')][string]$Location,
    [ValidatePattern('^(?:[A-Za-z0-9][A-Za-z0-9_.-]*)?$')][string]$AccountName,
    [ValidatePattern('^(?:[A-Za-z0-9][A-Za-z0-9_.-]*)?$')][string]$ProjectName,
    [ValidatePattern('^(?:[0-9a-fA-F-]{36})?$')][string]$PrincipalId,
    [ValidateSet('', 'User', 'ServicePrincipal', 'Group')][string]$PrincipalType,
    [switch]$InitializeEnvironment,
    [ValidateRange(1, 86400)][int]$TimeoutSeconds = 1800,
    [ValidateNotNullOrEmpty()][string[]]$RequiredModelDeployment = @('gpt-5.1'),
    [string]$CancelFile
)

Set-StrictMode -Version 2
$ErrorActionPreference = 'Stop'

function Get-WindowsPowerShellExecutable {
    if ([string]::IsNullOrWhiteSpace($env:SystemRoot)) {
        throw 'This wrapper requires Windows with Windows PowerShell 5.1 installed; SystemRoot is unavailable.'
    }
    $executable = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    if (!(Test-Path -LiteralPath $executable -PathType Leaf)) {
        throw "Windows PowerShell 5.1 is required for CLI children but was not found at '$executable'. Install or enable Windows PowerShell before setup."
    }
    return $executable
}

function Test-Budget {
    if ($script:CancelFile -and (Test-Path -LiteralPath $script:CancelFile)) {
        throw [OperationCanceledException]::new('Cancellation requested.')
    }
    if ($script:Clock.Elapsed.TotalSeconds -ge $script:TimeoutSeconds) {
        throw [TimeoutException]::new('Overall setup budget expired.')
    }
}

function Wait-Budget([double]$Seconds) {
    $until = $script:Clock.Elapsed.TotalSeconds + $Seconds
    do {
        Test-Budget
        $remaining = $until - $script:Clock.Elapsed.TotalSeconds
        if ($remaining -gt 0) { Start-Sleep -Milliseconds ([int][Math]::Min(200, $remaining * 1000 + 1)) }
    } while ($remaining -gt 0)
}

function Initialize-ChildRunner {
    $null = Get-WindowsPowerShellExecutable
    if ('LabSetup.Child' -as [type]) { return }
    # A Windows job owns the full child tree. The child waits on a stdin gate until
    # assigned, so even a fast .cmd launcher cannot escape the job before assignment.
    Add-Type -TypeDefinition @'
using System;
using System.Collections.Concurrent;
using System.Diagnostics;
using System.Runtime.InteropServices;

namespace LabSetup {
    public sealed class Child : IDisposable {
        [StructLayout(LayoutKind.Sequential)]
        struct BasicLimits {
            public long PerProcessUserTimeLimit, PerJobUserTimeLimit;
            public uint LimitFlags;
            public UIntPtr MinimumWorkingSetSize, MaximumWorkingSetSize;
            public uint ActiveProcessLimit;
            public UIntPtr Affinity;
            public uint PriorityClass, SchedulingClass;
        }
        [StructLayout(LayoutKind.Sequential)]
        struct IoCounters {
            public ulong ReadOperationCount, WriteOperationCount, OtherOperationCount;
            public ulong ReadTransferCount, WriteTransferCount, OtherTransferCount;
        }
        [StructLayout(LayoutKind.Sequential)]
        struct Limits {
            public BasicLimits Basic;
            public IoCounters Io;
            public UIntPtr ProcessMemoryLimit, JobMemoryLimit, PeakProcessMemoryUsed, PeakJobMemoryUsed;
        }
        [DllImport("kernel32.dll", CharSet=CharSet.Unicode, SetLastError=true)]
        static extern IntPtr CreateJobObject(IntPtr attributes, string name);
        [DllImport("kernel32.dll", SetLastError=true)]
        static extern bool SetInformationJobObject(IntPtr job, int infoClass, ref Limits info, uint length);
        [DllImport("kernel32.dll", SetLastError=true)]
        static extern bool AssignProcessToJobObject(IntPtr job, IntPtr process);
        [DllImport("kernel32.dll")]
        static extern bool CloseHandle(IntPtr handle);

        public readonly ConcurrentQueue<string> Out = new ConcurrentQueue<string>();
        public readonly ConcurrentQueue<string> Err = new ConcurrentQueue<string>();
        public volatile bool OutClosed, ErrClosed;
        public Process Process { get; private set; }
        IntPtr job;
        public Child(string shell, string command, string directory) {
            try {
                job = CreateJobObject(IntPtr.Zero, null);
                var limits = new Limits();
                limits.Basic.LimitFlags = 0x2000; // JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE
                if (job == IntPtr.Zero || !SetInformationJobObject(job, 9, ref limits,
                        (uint)Marshal.SizeOf(typeof(Limits))))
                    throw new System.ComponentModel.Win32Exception();
                var start = new ProcessStartInfo(shell,
                    "-NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand " + command);
                start.WorkingDirectory = directory;
                start.UseShellExecute = false;
                start.CreateNoWindow = true;
                start.RedirectStandardInput = true;
                start.RedirectStandardOutput = true;
                start.RedirectStandardError = true;
                Process = new Process();
                Process.StartInfo = start;
                Process.OutputDataReceived += (s, e) => { if (e.Data == null) OutClosed = true; else Out.Enqueue(e.Data); };
                Process.ErrorDataReceived += (s, e) => { if (e.Data == null) ErrClosed = true; else Err.Enqueue(e.Data); };
                Process.Start();
                if (!AssignProcessToJobObject(job, Process.Handle)) {
                    Process.Kill();
                    throw new System.ComponentModel.Win32Exception();
                }
                Process.BeginOutputReadLine();
                Process.BeginErrorReadLine();
                Process.StandardInput.WriteLine("GO");
                Process.StandardInput.Close();
            } catch { Dispose(); throw; }
        }
        public void Dispose() {
            if (job != IntPtr.Zero) { CloseHandle(job); job = IntPtr.Zero; }
            if (Process != null) { Process.Dispose(); Process = null; }
        }
    }
}
'@
}

function Invoke-SetupCli([string]$Tool, [string[]]$Arguments, [switch]$Visible) {
    Test-Budget
    $path = $script:CliPaths[$Tool]
    $quoted = @($path) + $Arguments | ForEach-Object { "'" + $_.Replace("'", "''") + "'" }
    $command = @"
if ([Console]::ReadLine() -ne 'GO') { exit 130 }
`$ErrorActionPreference = 'Continue'
& $($quoted -join ' ')
if (`$null -eq `$LASTEXITCODE) { exit 1 }
exit `$LASTEXITCODE
"@
    $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($command))
    $child = $null
    $stdout = [Collections.Generic.List[string]]::new()
    $stderr = [Collections.Generic.List[string]]::new()
    try {
        $child = [LabSetup.Child]::new((Get-WindowsPowerShellExecutable), $encoded, $script:RepoRoot)
        do {
            Test-Budget
            $line = $null
            while ($child.Out.TryDequeue([ref]$line)) {
                Test-Budget
                $stdout.Add($line)
                if ($Visible) { [Console]::Out.WriteLine($line) }
            }
            while ($child.Err.TryDequeue([ref]$line)) {
                Test-Budget
                $stderr.Add($line)
                if ($Visible) { [Console]::Error.WriteLine($line) }
            }
            if ($child.Process.HasExited -and $child.OutClosed -and $child.ErrClosed) { break }
            Start-Sleep -Milliseconds 50
        } while ($true)
        while ($child.Out.TryDequeue([ref]$line)) {
            Test-Budget
            $stdout.Add($line)
            if ($Visible) { [Console]::Out.WriteLine($line) }
        }
        while ($child.Err.TryDequeue([ref]$line)) {
            Test-Budget
            $stderr.Add($line)
            if ($Visible) { [Console]::Error.WriteLine($line) }
        }
        Test-Budget
        return [pscustomobject]@{
            ExitCode = $child.Process.ExitCode
            StdOut = $stdout -join "`n"
            StdErr = $stderr -join "`n"
        }
    }
    finally { if ($child) { $child.Dispose() } }
}

function Invoke-AzJson([string[]]$Arguments, [switch]$Optional, [switch]$LocalProfile) {
    $scopeArguments = @('--subscription', $script:SubscriptionId)
    if ($LocalProfile) {
        $command = ($Arguments | Select-Object -First 3) -join ' '
        if ($command -ne 'ad signed-in-user show' -and $command -ne 'account show --query') {
            throw 'Only local account metadata and verified-tenant signed-in-user lookup may omit subscription.'
        }
        $scopeArguments = @()
    }
    for ($readAttempt = 1; $readAttempt -le 3; $readAttempt++) {
        $result = Invoke-SetupCli az ($Arguments + $scopeArguments + @('--only-show-errors', '--output', 'json'))
        if ($result.ExitCode -eq 0) {
            try { return ($result.StdOut | ConvertFrom-Json) }
            catch { if ($Optional) { return $null }; throw 'Azure CLI returned invalid JSON. No retry.' }
        }
        $text = $result.StdOut + "`n" + $result.StdErr
        $kinds = @(Get-OutputLeaves $text | ForEach-Object { Get-LeafKind $_ })
        if ($readAttempt -eq 3 -or !$kinds.Count -or @($kinds | Where-Object { $_ -notin @('Throttle', 'Unavailable') }).Count) {
            if ($Optional) { return $null }
            throw 'A scoped Azure query failed; check authentication, permissions and service status. No provisioning retry.'
        }
        $delay = Get-RetryDelay $readAttempt $text
        Write-Evidence queryRetry @{ attempt = $readAttempt; kinds = $kinds; delaySeconds = $delay }
        Wait-Budget $delay
    }
}

function Get-EnvValue([string]$Key, [switch]$Optional) {
    $result = Invoke-SetupCli azd @('env', 'get-value', $Key, '--environment', $script:EnvironmentName, '--no-prompt')
    if ($result.ExitCode -ne 0) {
        if ($Optional -and ($result.StdErr + $result.StdOut) -match '(?i)(not found|does not exist|not set|no value)') { return '' }
        throw "Cannot read required azd environment key $Key. Prepare the environment explicitly."
    }
    return $result.StdOut.Trim()
}

function Write-Evidence([string]$Event, $Data) {
    # Callers pass an allowlisted projection, never raw CLI output, error messages,
    # deployment parameters/outputs, tokens, or complete environment values.
    [pscustomobject]@{ utc = [DateTime]::UtcNow.ToString('o'); event = $Event; data = $Data } |
        ConvertTo-Json -Depth 15 -Compress | Add-Content -LiteralPath $script:LogPath -Encoding UTF8
}

function Get-SafeResourceId($Value) {
    if ($Value -is [string] -and
        $Value -match '^/subscriptions/[0-9a-fA-F-]{36}/resourceGroups/[A-Za-z0-9_.()-]+/providers/[A-Za-z0-9_./()-]+$') {
        return $Value
    }
    return '<unavailable>'
}

function Get-SafeGuid($Value) {
    $guid = [Guid]::Empty
    if ([Guid]::TryParse([string]$Value, [ref]$guid)) { return $guid.ToString() }
    return '<unavailable>'
}

function Get-Field($Object, [string]$Name) {
    if ($null -eq $Object) { return $null }
    if ($Object -is [Collections.IDictionary]) { return $Object[$Name] }
    $property = $Object.PSObject.Properties[$Name]
    if ($null -ne $property) { return $property.Value }
    return $null
}

function Get-ErrorLeaves($ErrorObject, [string]$Target = '') {
    if ($null -eq $ErrorObject) { return }
    if ($ErrorObject -is [string]) {
        try { $ErrorObject = $ErrorObject | ConvertFrom-Json }
        catch { return [pscustomobject]@{ code = 'Unknown'; message = $ErrorObject; target = $Target } }
    }
    $nested = Get-Field $ErrorObject 'error'
    if ($nested) {
        $outerCode = [string](Get-Field $ErrorObject 'code')
        if ($outerCode -and $outerCode -notmatch '^(DeploymentFailed|ResourceDeploymentFailure|InvalidTemplateDeployment|MultipleErrorsOccurred)$') {
            [pscustomobject]@{ code = $outerCode; message = [string](Get-Field $ErrorObject 'message'); target = $Target }
        }
        Get-ErrorLeaves $nested $Target
        return
    }
    $targetValue = Get-Field $ErrorObject 'target'
    if ($targetValue) { $Target = [string]$targetValue }
    $code = [string](Get-Field $ErrorObject 'code')
    $message = [string](Get-Field $ErrorObject 'message')
    $children = @(Get-Field $ErrorObject 'details') + @(Get-Field $ErrorObject 'innererror')
    $children = @($children | Where-Object { $null -ne $_ })
    # Only generic deployment wrappers may be replaced by their leaves. Keeping
    # unknown/permanent parent codes prevents a transient child masking a failure.
    if (!$children.Count -or $code -notmatch '^(DeploymentFailed|ResourceDeploymentFailure|InvalidTemplateDeployment|MultipleErrorsOccurred)$') {
        [pscustomobject]@{ code = $code; message = $message; target = $Target }
    }
    foreach ($item in $children) { Get-ErrorLeaves $item $Target }
}

function Get-LeafKind($Leaf) {
    $code = [string]$Leaf.code
    $message = [string]$Leaf.message
    if ($code -match '(?i)(quota|capacity|allocation|authoriz|forbidden|unauth|invalid|notfound|permission|deleted|nameunavailable)' -or
        $message -match '(?i)(quota|capacity|allocation|unauthorized|authentication fail|authorization fail|permission denied|soft.deleted)') {
        return 'Permanent'
    }
    if ($code -match '^(429|TooManyRequests|Throttled|Throttling|RequestRateTooLarge|TooManyRequestsForResources)$') { return 'Throttle' }
    if ($code -match '^(503|ServiceUnavailable)$') { return 'Unavailable' }
    if ($code -eq 'RequestConflict' -and
        ($Leaf.target + ' ' + $message) -match '(?i)(Microsoft\.CognitiveServices/accounts/|Cognitive Services)' -and
        $message -match '(?i)(another|other|ongoing|previous|existing|already)' -and
        $message -match '(?i)(operation|request)' -and
        $message -match '(?i)(in progress|ongoing|being processed|not.*completed)') {
        if ($Leaf.target -and $Leaf.target -match '^/subscriptions/' -and
            $Leaf.target -ne $script:AccountId -and
            !$Leaf.target.StartsWith("$script:AccountId/", [StringComparison]::OrdinalIgnoreCase)) { return 'Unknown' }
        return 'Conflict'
    }
    return 'Unknown'
}

function Get-OutputLeaves([string]$Text, [switch]$RecognizedStructuredLeaf) {
    # These exact azd presentation lines describe several unrelated failure types.
    # They are contextual wrappers only when a real detailed leaf supplies the
    # diagnosis. Unknown ERROR/Suggestion lines are never generally suppressed.
    $summary = '(?m)^\s*ERROR: A resource with this name already exists or is in a conflicting state\.\s*$'
    $suggestion = '(?m)^\s*Suggestion: Check for existing or soft-deleted resources in the Azure portal\.\s*$'
    if ($Text -match $summary -or $Text -match $suggestion) {
        $detailsText = ($Text -replace $summary, '') -replace $suggestion, ''
        $details = @(Get-OutputLeaves $detailsText)
        $recognized = @($details | Where-Object { (Get-LeafKind $_) -ne 'Unknown' })
        if (!$RecognizedStructuredLeaf -and !$recognized.Count) {
            [pscustomobject]@{ code = 'Unknown'; message = 'Unqualified azd summary without a recognized detailed error.'; target = '' }
        }
        return $details
    }
    # azd prints Code:/Message: leaf errors. Generic errors alone are never enough.
    $pattern = '(?ims)^\s*(?:ERROR:\s*)?Code:\s*(?<code>[A-Za-z0-9]+)\s*$\s*(?:Message:\s*)?(?<message>.*?)(?=^\s*(?:ERROR:\s*)?Code:|\z)'
    foreach ($match in [regex]::Matches($Text, $pattern)) {
        [pscustomobject]@{ code = $match.Groups['code'].Value; message = $match.Groups['message'].Value; target = '' }
    }
    foreach ($match in [regex]::Matches($Text, '(?im)^\s*ERROR:\s*(?<message>[^\r\n]+)$')) {
        $message = $match.Groups['message'].Value
        if ($message -match '(?i)^(error (executing|running) step (?:command [''"])?provision|deployment failed|failed (to )?(provision|deploy infrastructure))') { continue }
        $coded = [regex]::Match($message, '^\((?<code>[A-Za-z0-9]+)\)\s*(?<message>.*)$')
        if ($coded.Success) {
            [pscustomobject]@{ code = $coded.Groups['code'].Value; message = $coded.Groups['message'].Value; target = '' }
        } else {
            [pscustomobject]@{ code = 'Unknown'; message = $message; target = '' }
        }
    }
    # azd also renders leaf details as "RequestConflict: message"; the Go ARM SDK
    # renders "ERROR CODE:" and "RESPONSE 429:". Keep unknown codes/statuses as vetoes.
    foreach ($match in [regex]::Matches($Text, '(?im)^\s*ERROR CODE:\s*(?<code>[A-Za-z0-9]+)\s*$')) {
        [pscustomobject]@{ code = $match.Groups['code'].Value; message = $Text; target = '' }
    }
    foreach ($match in [regex]::Matches($Text, '(?im)^\s*(?:HTTP(?:/[0-9.]+)?|RESPONSE|Status(?:Code)?)\s*[: ]\s*(?<code>[1-5]\d\d)\b.*$')) {
        # A 409 status alone is ambiguous, but does not veto its explicit qualified
        # RequestConflict error. Every other unallowlisted status remains unknown.
        if ($match.Groups['code'].Value -eq '409' -and $Text -match '(?im)^\s*(?:ERROR CODE:\s*|Code:\s*)?RequestConflict\b') { continue }
        [pscustomobject]@{ code = $match.Groups['code'].Value; message = $match.Value; target = '' }
    }
    foreach ($match in [regex]::Matches($Text, '(?im)^\s*(?<code>[A-Z][A-Za-z0-9]{2,}):\s*(?<message>[^\r\n]+)$')) {
        if ($match.Groups['code'].Value -in @('ERROR', 'WARNING', 'INFO', 'SUCCESS', 'Message', 'Code',
            'Subscription', 'Location', 'Environment', 'Timestamp', 'CorrelationId', 'RequestId')) { continue }
        [pscustomobject]@{ code = $match.Groups['code'].Value; message = $match.Groups['message'].Value; target = '' }
    }
    # Accept a complete JSON error document, or an entire trailing JSON document
    # after the CLI's text header. Invalid/truncated JSON never grants a retry.
    $candidate = $Text.Trim()
    if (!$candidate.StartsWith('{')) {
        $start = [regex]::Match($candidate, '(?m)^\s*\{')
        if ($start.Success) { $candidate = $candidate.Substring($start.Index).Trim() }
    }
    if ($candidate.StartsWith('{')) {
        try { Get-ErrorLeaves ($candidate | ConvertFrom-Json) } catch { }
    }
}

function Get-RetryDelay([int]$Attempt, [string]$Text, [DateTimeOffset]$Now = [DateTimeOffset]::UtcNow) {
    $delay = [Math]::Min(60, 5 * [Math]::Pow(2, $Attempt - 1) + (Get-Random -Minimum 0 -Maximum 1001) / 1000.0)
    foreach ($match in [regex]::Matches($Text, '(?im)Retry-After\s*"?\s*[:=]\s*"?(?<value>[^\r\n]+)')) {
        $value = $match.Groups['value'].Value.Trim().Trim('"', ',', ' ')
        $seconds = 0.0
        $date = [DateTimeOffset]::MinValue
        if ([double]::TryParse($value, [Globalization.NumberStyles]::Float,
            [Globalization.CultureInfo]::InvariantCulture, [ref]$seconds)) {
            if ($seconds -ge 0) { $delay = [Math]::Max($delay, $seconds) }
        }
        elseif ([DateTimeOffset]::TryParse($value, [ref]$date)) {
            $delay = [Math]::Max($delay, ($date - $Now).TotalSeconds)
        }
    }
    # Retry-After is a server minimum, not capped to the exponential backoff cap.
    # If it exceeds the remaining budget, Wait-Budget times out without resubmitting.
    return $delay
}

function Set-AccountIdentity([string]$Id) {
    $prefix = "/subscriptions/$script:SubscriptionId/resourceGroups/$script:ResourceGroup/providers/Microsoft.CognitiveServices/accounts/"
    if (!$Id.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase) -or
        $Id.Substring($prefix.Length) -notmatch '^[A-Za-z0-9][A-Za-z0-9_.-]*$') {
        throw 'Discovered account is not an unambiguous account in the pinned subscription/resource group.'
    }
    if ($script:AccountId -and $script:AccountId -ne $Id) { throw 'Discovered account differs from the pinned identity.' }
    $script:AccountId = $Id
    $script:AccountName = $Id.Substring($prefix.Length)
}

function Get-DeploymentEvidence([DateTime]$Since) {
    $query = '{id:id,state:properties.provisioningState,time:properties.timestamp,correlationId:properties.correlationId,error:properties.error}'
    $root = Invoke-AzJson @('deployment', 'group', 'show', '--resource-group', $script:ResourceGroup,
        '--name', 'ai-project', '--query', $query) -Optional
    if (!$root -or !$root.time -or ([DateTime]$root.time).ToUniversalTime() -lt $Since) {
        Write-Evidence diagnostics @{ available = $false; reason = 'No readable current ai-project deployment' }
        return @()
    }
    Write-Evidence deployment @{ id = (Get-SafeResourceId $root.id); state = $root.state
        correlationId = (Get-SafeGuid $root.correlationId) }
    $leaves = [Collections.Generic.List[object]]::new()
    $pending = [Collections.Generic.Queue[string]]::new()
    $pending.Enqueue('ai-project')
    $seen = @{}
    while ($pending.Count) {
        Test-Budget
        $name = $pending.Dequeue()
        if ($seen.ContainsKey($name)) { continue }
        $seen[$name] = $true
        if ($seen.Count -gt 50) { throw 'Too many nested deployments; refusing ambiguous recovery.' }
        $ops = Invoke-AzJson @('deployment', 'operation', 'group', 'list', '--resource-group', $script:ResourceGroup,
            '--name', $name, '--query',
            '[].{state:properties.provisioningState,target:properties.targetResource.id,type:properties.targetResource.resourceType,status:properties.statusMessage,requestId:properties.requestId}') -Optional
        if ($null -eq $ops) {
            Write-Evidence diagnostics @{ available = $false; deployment = $name }
            if ($name -eq 'ai-project') {
                foreach ($leaf in @(Get-ErrorLeaves $root.error)) { $leaves.Add($leaf) }
            } else {
                $leaves.Add([pscustomobject]@{ code = 'Unknown'; message = 'Nested operations unreadable'; target = '' })
            }
            continue
        }
        if ($name -eq 'ai-project' -and !$script:AccountId) {
            $accountTargets = @($ops | Where-Object { $_.type -eq 'Microsoft.CognitiveServices/accounts' } |
                ForEach-Object { $_.target } | Select-Object -Unique)
            if ($accountTargets.Count -gt 1) { throw 'Multiple account targets in the current deployment; refusing to guess.' }
            if ($accountTargets.Count -eq 1) { Set-AccountIdentity $accountTargets[0] }
        }
        foreach ($op in @($ops)) {
            if ($op.state -ne 'Failed') { continue }
            Write-Evidence operation @{ target = (Get-SafeResourceId $op.target); state = $op.state
                requestId = (Get-SafeGuid $op.requestId) }
            if ($op.type -eq 'Microsoft.Resources/deployments') {
                $prefix = "/subscriptions/$script:SubscriptionId/resourceGroups/$script:ResourceGroup/providers/Microsoft.Resources/deployments/"
                if (!$op.target.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase)) {
                    $leaves.Add([pscustomobject]@{ code = 'Unknown'; message = 'Out-of-scope deployment'; target = '' })
                    continue
                }
                $pending.Enqueue($op.target.Substring($prefix.Length))
            } else {
                $errors = @(Get-ErrorLeaves $op.status $op.target)
                if (!$errors.Count) { $errors = @([pscustomobject]@{ code = 'Unknown'; message = ''; target = $op.target }) }
                foreach ($leaf in $errors) { $leaves.Add($leaf) }
            }
        }
    }
    if (!$leaves.Count -and $root.state -eq 'Failed') {
        foreach ($leaf in @(Get-ErrorLeaves $root.error)) { $leaves.Add($leaf) }
    }
    return $leaves.ToArray()
}

function Wait-AccountIdle {
    do {
        $account = Invoke-AzJson @('cognitiveservices', 'account', 'show', '--resource-group', $script:ResourceGroup,
            '--name', $script:AccountName, '--query', '{id:id,state:properties.provisioningState}')
        if (!$account -or $account.id -ne $script:AccountId) { throw 'Cannot establish the pinned account state. No conflict retry.' }
        $deployments = @(Invoke-AzJson @('deployment', 'group', 'list', '--resource-group', $script:ResourceGroup,
            '--query', '[].{id:id,state:properties.provisioningState}'))
        if (!$deployments.Count) { throw 'Cannot establish outstanding deployment state. No conflict retry.' }
        $operations = @(Invoke-AzJson @('deployment', 'operation', 'group', 'list',
            '--resource-group', $script:ResourceGroup, '--name', 'ai-project',
            '--query', '[].{state:properties.provisioningState}'))
        foreach ($entry in $deployments + $operations) {
            if (!$entry -or $entry.state -notmatch '^(Succeeded|Failed|Canceled|Cancelled|Accepted|Running|Creating|Updating|Deleting|InProgress)$') {
                throw 'Unknown outstanding deployment/operation state. No conflict retry.'
            }
        }
        $active = @($deployments | Where-Object { $_.state -match '^(Accepted|Running|Creating|Updating|Deleting|InProgress)$' })
        $activeOperations = @($operations | Where-Object { $_.state -match '^(Accepted|Running|Creating|Updating|Deleting|InProgress)$' })
        Write-Evidence state @{ account = $account.id; state = $account.state
            activeDeployments = @($active | ForEach-Object { Get-SafeResourceId $_.id }); activeOperations = $activeOperations.Count }
        if ($account.state -eq 'Succeeded' -and !$active.Count -and !$activeOperations.Count) { return }
        if ($account.state -notmatch '^(Accepted|Running|Creating|Updating|InProgress|Succeeded)$') {
            throw "Account state is not safely retryable: $($account.state)."
        }
        Write-Host 'Waiting for scoped deployment/account work to settle (account success alone is not proof of backend idleness).'
        Wait-Budget 5
    } while ($true)
}

function Assert-Context {
    foreach ($key in $script:Pinned.Keys) {
        $value = Get-EnvValue $key -Optional:([string]::IsNullOrEmpty($script:Pinned[$key]))
        if ($value -ne $script:Pinned[$key]) { throw "Pinned azd context changed: $key. No provisioning retry." }
        $inherited = [Environment]::GetEnvironmentVariable($key, 'Process')
        if ($inherited -and $inherited -ne $value) { throw "Process environment conflicts with pinned azd context: $key." }
    }
}

function Assert-Provisioned {
    $outputAccount = Get-EnvValue 'AZURE_AI_ACCOUNT_ID'
    Set-AccountIdentity $outputAccount
    $script:Pinned['AZURE_AI_ACCOUNT_NAME'] = $script:AccountName
    Assert-Context
    $expectedProject = "$script:AccountId/projects/$script:ProjectName"
    if ((Get-EnvValue 'AZURE_AI_PROJECT_ID') -ne $expectedProject) { throw 'azd resource outputs do not match the pinned target.' }
    $account = Invoke-AzJson @('cognitiveservices', 'account', 'show', '--resource-group', $script:ResourceGroup,
        '--name', $script:AccountName, '--query', '{id:id,state:properties.provisioningState,location:location}')
    $project = Invoke-AzJson @('resource', 'show', '--ids', $expectedProject, '--api-version', '2025-06-01',
        '--query', '{id:id,state:properties.provisioningState}')
    if (!$account -or $account.id -ne $script:AccountId -or $account.state -ne 'Succeeded' -or
        $account.location -ne $script:Location -or !$project -or $project.id -ne $expectedProject -or $project.state -ne 'Succeeded') {
        throw 'Required account/project provisioning checks failed.'
    }
    $outputModels = @(Get-EnvValue 'AZURE_OPENAI_DEPLOYMENT_NAMES' | ConvertFrom-Json)
    if (!$outputModels.Count) { throw 'azd returned no required model deployments.' }
    $models = @(Invoke-AzJson @('cognitiveservices', 'account', 'deployment', 'list', '--resource-group', $script:ResourceGroup,
        '--name', $script:AccountName, '--query', '[].{name:name,state:properties.provisioningState}'))
    foreach ($name in @($script:RequiredModelDeployment) + $outputModels) {
        if (!(@($models | Where-Object { $_.name -eq $name -and $_.state -eq 'Succeeded' }).Count)) {
            throw "Required model deployment is missing or not Succeeded: $name."
        }
    }
    Write-Evidence verified @{ account = $account.id; project = $project.id; models = @($models.name) }
}

function Start-LabSetup {
    $script:Clock = [Diagnostics.Stopwatch]::StartNew()
    $script:RepoRoot = Split-Path -Parent $PSScriptRoot
    $lock = $null
    $exitCode = 1
    $attempt = 0
    $verified = $false
    $script:LogPath = $null
    $script:AccountId = ''
    try {
        foreach ($key in @('EnvironmentName', 'SubscriptionId', 'ResourceGroup', 'Location')) {
            if (!(Get-Variable $key -ValueOnly)) { throw "Supply -$key explicitly. No interactive defaults are selected." }
        }
        $null = [Guid]::Parse($script:SubscriptionId)
        $manifest = Get-Content -LiteralPath (Join-Path $script:RepoRoot 'azure.yaml') -Raw
        if ($manifest -match '(?m)^\s*(services|hooks|workflows)\s*:') {
            throw 'This wrapper supports only the infrastructure-only azure.yaml without services, hooks or custom workflows.'
        }
        $directory = Join-Path $script:RepoRoot 'logs\setup'
        $null = New-Item -ItemType Directory -Path $directory -Force
        $lockPath = Join-Path $directory ($script:EnvironmentName.ToLowerInvariant() + '.lock')
        try { $lock = [IO.File]::Open($lockPath, 'OpenOrCreate', 'ReadWrite', 'None') }
        catch { throw 'Another local wrapper owns this environment lock. Other machines/direct azd are not covered by this guard.' }
        $script:LogPath = Join-Path $directory ("{0}-{1}-{2}.jsonl" -f $script:EnvironmentName,
            [DateTime]::UtcNow.ToString('yyyyMMddTHHmmss'), [Guid]::NewGuid().ToString('N'))
        Write-Host "Setup diagnostics: $script:LogPath"
        Write-Evidence target @{ environment = $script:EnvironmentName; subscription = $script:SubscriptionId
            resourceGroup = $script:ResourceGroup; location = $script:Location; timeoutSeconds = $script:TimeoutSeconds }
        $script:CliPaths = @{}
        foreach ($tool in @('az', 'azd')) {
            $script:CliPaths[$tool] = (Get-Command $tool -CommandType Application -ErrorAction Stop | Select-Object -First 1).Source
        }
        Initialize-ChildRunner
        $auth = Invoke-AzJson @('account', 'show', '--query', '{id:id,state:state,userType:user.type,userName:user.name,tenantId:tenantId}')
        if (!$auth -or $auth.id -ne $script:SubscriptionId -or $auth.state -ne 'Enabled') {
            throw 'Azure CLI is not authenticated to the explicit enabled subscription. Authenticate before setup.'
        }
        if ((Invoke-SetupCli azd @('auth', 'login', '--check-status', '--no-prompt')).ExitCode -ne 0) {
            throw 'azd is not authenticated. Run interactive azd auth login before setup.'
        }
        $select = Invoke-SetupCli azd @('env', 'select', $script:EnvironmentName, '--no-prompt')
        if ($select.ExitCode -ne 0) {
            if (!$script:InitializeEnvironment -or
                ($select.StdErr + $select.StdOut) -notmatch '(?i)(not found|does not exist)') {
                throw 'Cannot select the named environment. Prepare it, or explicitly use -InitializeEnvironment for a new environment.'
            }
            if ((Invoke-SetupCli azd @('env', 'new', $script:EnvironmentName, '--subscription',
                $script:SubscriptionId, '--location', $script:Location, '--no-prompt')).ExitCode -ne 0) {
                throw 'Could not initialize the named environment.'
            }
        }
        $script:Pinned = [ordered]@{
            AZURE_ENV_NAME = $script:EnvironmentName; AZURE_SUBSCRIPTION_ID = $script:SubscriptionId
            AZURE_RESOURCE_GROUP = $script:ResourceGroup; AZURE_LOCATION = $script:Location
        }
        $inputs = [ordered]@{ AZURE_AI_ACCOUNT_NAME = 'AccountName'; AZURE_AI_PROJECT_NAME = 'ProjectName'
            AZURE_PRINCIPAL_ID = 'PrincipalId'; AZURE_PRINCIPAL_TYPE = 'PrincipalType' }
        foreach ($key in $inputs.Keys) {
            $value = Get-Variable $inputs[$key] -ValueOnly
            if (!$value) { $value = Get-EnvValue $key -Optional }
            if ($value -and $value -notmatch '^[A-Za-z0-9_.-]+$') { throw "Invalid prepared value for $key." }
            Set-Variable -Name $inputs[$key] -Value $value -Scope Script
        }
        if (!$script:ProjectName) {
            $script:ProjectName = "ai-project-$script:EnvironmentName"
            Write-Host "Using the Bicep template project default: $script:ProjectName"
        }
        if (!$script:PrincipalId) {
            if ((Get-Field $auth 'userType') -ne 'user' -or
                ($script:PrincipalType -and $script:PrincipalType -ne 'User')) {
                throw 'Non-user authentication requires explicit PrincipalId (object ID) and PrincipalType.'
            }
            $tenant = [Guid]::Empty
            if (![Guid]::TryParse([string](Get-Field $auth 'tenantId'), [ref]$tenant)) {
                throw 'Cannot verify the subscription tenant. Supply PrincipalId and PrincipalType explicitly.'
            }
            # Graph's command cannot take --subscription. Guard its credential's
            # default tenant and user before AND after the read; never switch the
            # global account or retrieve/print a token to work around that limit.
            $profileQuery = @('account', 'show', '--query', '{tenantId:tenantId,userType:user.type,userName:user.name}')
            for ($check = 0; $check -lt 2; $check++) {
                $profile = Invoke-AzJson $profileQuery -LocalProfile
                if ((Get-Field $profile 'tenantId') -ne $tenant.ToString() -or
                    (Get-Field $profile 'userType') -ne 'user' -or
                    !(Get-Field $auth 'userName') -or
                    (Get-Field $profile 'userName') -ne (Get-Field $auth 'userName')) {
                    throw 'Default CLI tenant/user differs from the pinned subscription identity. Supply PrincipalId and PrincipalType explicitly; no account context was changed.'
                }
                if ($check -eq 0) {
                    $script:PrincipalId = Invoke-AzJson @('ad', 'signed-in-user', 'show', '--query', 'id') -LocalProfile
                }
            }
            $script:PrincipalType = 'User'
            Write-Evidence identity @{ tenantId = $tenant.ToString(); source = 'verified-tenant-graph' }
            Write-Host 'Using the signed-in user object ID resolved for the pinned subscription.'
        }
        if (!$script:PrincipalType) { throw 'Supply PrincipalType with an explicit or prepared PrincipalId.' }
        foreach ($key in $inputs.Keys) { $script:Pinned[$key] = Get-Variable $inputs[$key] -ValueOnly }
        $null = [Guid]::Parse($script:PrincipalId)
        if ($script:PrincipalType -notin @('User', 'ServicePrincipal', 'Group')) { throw 'Invalid prepared principal type.' }
        foreach ($key in $script:Pinned.Keys) {
            $inherited = [Environment]::GetEnvironmentVariable($key, 'Process')
            if ($inherited -and $inherited -ne $script:Pinned[$key]) { throw "Inherited $key conflicts with the explicit target." }
            $existing = Get-EnvValue $key -Optional
            if ($existing -and $existing -ne $script:Pinned[$key]) { throw "Existing $key conflicts with the explicit target; no values were reset." }
        }
        foreach ($key in $script:Pinned.Keys) {
            if ([string]::IsNullOrEmpty($script:Pinned[$key])) { continue }
            if ((Invoke-SetupCli azd @('env', 'set', $key, $script:Pinned[$key],
                '--environment', $script:EnvironmentName, '--no-prompt')).ExitCode -ne 0) { throw "Could not pin $key." }
        }
        if ($script:AccountName) {
            $script:AccountId = "/subscriptions/$script:SubscriptionId/resourceGroups/$script:ResourceGroup/providers/Microsoft.CognitiveServices/accounts/$script:AccountName"
        } else { Write-Host 'Leaving account naming to the Bicep template; recovery requires discovering its current deployment identity.' }
        for ($attempt = 1; $attempt -le 3; $attempt++) {
            Assert-Context
            $start = [DateTime]::UtcNow
            $verb = if ($attempt -eq 1) { 'up' } else { 'provision' }
            Write-Host "Setup attempt $attempt/3: azd $verb ($script:EnvironmentName). Budget: $script:TimeoutSeconds seconds overall."
            Write-Evidence attempt @{ attempt = $attempt; command = $verb }
            $result = Invoke-SetupCli azd @($verb, '--environment', $script:EnvironmentName, '--no-prompt') -Visible
            if ($result.ExitCode -eq 0) {
                Assert-Provisioned
                Write-Host "Provisioning verified. This does not validate model inference. Diagnostics: $script:LogPath"
                $verified = $true
                return 0
            }
            $exitCode = $result.ExitCode
            $text = ($result.StdOut + "`n" + $result.StdErr) -replace '\x1B\[[0-?]*[ -/]*[@-~]', ''
            $leaves = @(Get-DeploymentEvidence $start)
            $recognizedStructured = @($leaves | Where-Object { (Get-LeafKind $_) -ne 'Unknown' }).Count -gt 0
            $outputLeaves = @(Get-OutputLeaves $text -RecognizedStructuredLeaf:$recognizedStructured)
            if (!$leaves.Count) { $leaves = $outputLeaves }
            else {
                # Structured evidence must not hide a distinct permanent/unknown CLI leaf.
                $leaves += @($outputLeaves | Where-Object {
                    $_.code -notmatch '^(DeploymentFailed|ResourceDeploymentFailure|InvalidTemplateDeployment|MultipleErrorsOccurred)$' -or
                    (Get-LeafKind $_) -eq 'Permanent'
                })
            }
            $kinds = @($leaves | ForEach-Object { Get-LeafKind $_ })
            Write-Evidence failure @{ attempt = $attempt; exitCode = $exitCode
                errors = @($leaves | ForEach-Object {
                    $code = if ($_.code -match '^[A-Za-z0-9_.-]{1,128}$') { $_.code } else { 'Unknown' }
                    @{ code = $code; target = (Get-SafeResourceId $_.target); kind = (Get-LeafKind $_) }
                }) }
            # Require a provisioning phase failure, not a stale deployment error or
            # restore/package/app failure. azd's native error contains this phrase.
            $provisionFailure = $text -match '(?i)(failed (to )?(provision|deploy infrastructure)|error (executing|running) step (?:command [''"])?provision|deployment failed)'
            $laterFailure = $text -match '(?i)(failed to (restore|package|deploy (service|application))|error (executing|running) step (?:command [''"])?(restore|package|deploy)(?!ment))'
            if (!$provisionFailure -or $laterFailure -or !$kinds.Count -or
                $kinds -contains 'Permanent' -or $kinds -contains 'Unknown' -or $attempt -eq 3) {
                Write-Host "Setup stopped after $attempt attempt(s), native exit $exitCode. No safe further retry. Diagnostics: $script:LogPath"
                return $exitCode
            }
            if (!$script:AccountId) {
                throw 'Cannot discover the generated account from the current scoped deployment. No retry; inspect diagnostics or supply AccountName explicitly.'
            }
            if (!$script:Pinned['AZURE_AI_ACCOUNT_NAME']) {
                $existing = Get-EnvValue 'AZURE_AI_ACCOUNT_NAME' -Optional
                if ($existing -and $existing -ne $script:AccountName) { throw 'Discovered account conflicts with the current environment.' }
                if ((Invoke-SetupCli azd @('env', 'set', 'AZURE_AI_ACCOUNT_NAME', $script:AccountName,
                    '--environment', $script:EnvironmentName, '--no-prompt')).ExitCode -ne 0) { throw 'Could not pin the discovered account.' }
                $script:Pinned['AZURE_AI_ACCOUNT_NAME'] = $script:AccountName
                Write-Evidence identity @{ account = $script:AccountId; source = 'current-deployment' }
            }
            if ($kinds -contains 'Conflict') { Wait-AccountIdle }
            $delay = Get-RetryDelay $attempt ($text + "`n" + ($leaves.message -join "`n"))
            Write-Evidence retry @{ attempt = $attempt; delaySeconds = $delay }
            Write-Host ("Retrying only provisioning after {0:N1} seconds." -f $delay)
            Wait-Budget $delay
        }
        return $exitCode
    }
    catch {
        # Explicit type tests avoid Windows PowerShell 5.1 typed-catch caching
        # misclassifying later string-thrown errors when tests reuse this function.
        if ($_.Exception -is [OperationCanceledException]) {
            if ($script:LogPath) { Write-Evidence stopped @{ reason = 'cancelled'; attempt = $attempt } }
            Write-Warning 'Setup cancelled. Owned local children stopped; Azure deployment operations may still be running. No rollback was attempted.'
            return 130
        }
        if ($_.Exception -is [TimeoutException]) {
            if ($script:LogPath) { Write-Evidence stopped @{ reason = 'timeout'; attempt = $attempt } }
            Write-Warning 'Setup timed out. Owned local children stopped; Azure deployment operations may still be running. No rollback was attempted.'
            return 124
        }
        # Exception text is displayed, not persisted; never dump native query output.
        Write-Warning $_.Exception.Message
        if ($script:LogPath) { Write-Evidence stopped @{ reason = 'preflight-or-verification'; attempt = $attempt } }
        return 1
    }
    finally {
        if ($lock) { $lock.Dispose() }
        $script:Clock.Stop()
        if ($attempt -gt 0 -and !$verified) { Write-Warning 'Local completion/cancellation does not roll back Azure. Remote operations may still be running.' }
    }
}

# Dot-sourcing exposes functions for dependency-free offline tests, without CLI calls.
if ($MyInvocation.InvocationName -ne '.') { exit (Start-LabSetup) }
