# Local process-tree fixture only. Never calls Azure.
param([string]$Mode, [string]$Value)
switch ($Mode) {
    'streams' {
        [Console]::Out.WriteLine('stdout-line')
        [Console]::Out.WriteLine($Value)
        [Console]::Error.WriteLine('stderr-line')
        exit 23
    }
    'sleep' {
        $hostPath = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
        $child = Start-Process $hostPath -ArgumentList '-NoProfile -NonInteractive -Command Start-Sleep -Seconds 30' -PassThru -WindowStyle Hidden
        $child.Id | Set-Content -LiteralPath $Value
        Start-Sleep -Seconds 30
    }
    'cancel' {
        'cancel' | Set-Content -LiteralPath $Value
        Start-Sleep -Seconds 30
    }
    default { exit 2 }
}
