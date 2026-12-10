param([switch]$Preview)

$ErrorActionPreference = 'Stop'
$plink = Join-Path $PSScriptRoot 'plink.exe'

# Shared credentials for the isolated production line.
$InitialPassword = ''
$ProductionPassword = ''

function Resolve-DeviceIp([string]$InputText) {
    $value = $InputText.Trim()
    if ($value -match '^[0-9]{1,3}$' -and [int]$value -le 255) {
        return "192.168.5.$([int]$value)"
    }
    if ($value -notmatch '^(0|[1-9][0-9]{0,2})(\.(0|[1-9][0-9]{0,2})){3}$') {
        return
    }
    foreach ($octet in $value.Split('.')) {
        if ([int]$octet -gt 255) { return }
    }
    return $value
}

# Adjust module patterns here if a firmware version uses a different prompt.
# Patterns apply to the last output line after terminal escape sequences are removed.
$PoweroffPrompt = 'Performing Power Off\.\.\.[ \t]+Are you sure[ \t]+\[y/N\][?:]?'
$ValidationPrompts = @{
    Main = '\[admin@[^\]\r\n]+\]#'
    ctd  = '\[admin@[^\]\r\n]+\]\[ctd\]#'
    sra  = '(?:\[admin@[^\]\r\n]+\](?:\[[^\]\r\n]+\])+#|sra(?:[ /._-][\w .-]+)?[>#])'
    xsa  = '(?:\[admin@[^\]\r\n]+\](?:\[[^\]\r\n]+\])+#|xsa(?:[ /._-][\w .-]+)?[>#])'
}

function Get-DeviceSteps([string]$Choice) {
    # Delay before each write, payload, and optional prompt expected after the write.
    # <Enter> is a single carriage return. Delays remain minimum pacing between writes.
    switch ($Choice) {
        '1' {
            @(1200, '<Enter>'), @(0, '<Current>'), @(300, '<Enter>'),
            @(300, '<New><Enter>'), @(300, '<New><Enter>'), @(300, '<Enter>')
        }
        '2' {
            @(1100, '<Enter>', 'Main'), @(100, 'time show local<Enter>', 'Main'),
            @(100, 'network show<Enter>', 'Main'), @(100, 'ctd<Enter>', 'ctd'),
            @(100, 'version<Enter>', 'ctd'), @(100, 'exit<Enter>', 'Main')
        }
        { $_ -in '3', '4' } {
            $module = if ($Choice -eq '3') { 'sra' } else { 'xsa' }
            @(1100, '<Enter>'), @(100, '<Enter>', 'Main'),
            @(100, 'time show local'), @(100, '<Enter>', 'Main'),
            @(200, 'network show'), @(100, '<Enter>', 'Main'),
            @(200, $module), @(100, '<Enter>', $module),
            @(200, 'get_config -k shingimel'), @(100, '<Enter>', $module),
            @(200, 'exit'), @(100, '<Enter>', 'Main')
        }
        '5' {
            @(1100, '<Enter>'), @(100, '<Enter>'), @(100, 'poweroff<Enter>', 'Poweroff')
        }
    }
}

function Get-DeviceHostKey([string]$Ip) {
    # Query the current device under an unused logical host name so PuTTY's
    # normal cache cannot block an IP reused by a different device.
    $probeHost = 'DeviceManagement-' + [guid]::NewGuid().ToString('N')
    $start = New-Object Diagnostics.ProcessStartInfo
    $start.FileName = $plink
    $start.Arguments = "-ssh -P 22 -batch -noshare -noagent -a -x -N -loghost $probeHost admin@$Ip"
    $start.UseShellExecute = $false
    $start.RedirectStandardError = $true
    $probe = [Diagnostics.Process]::Start($start)
    try {
        $errorOutput = $probe.StandardError.ReadToEndAsync()
        if (-not $probe.WaitForExit(15000)) {
            throw "SSH host-key discovery timed out for $Ip."
        }
        $details = $errorOutput.GetAwaiter().GetResult().Trim()
        if ($probe.ExitCode -ne 0 -and $details -match 'Cannot confirm a host key in batch mode') {
            # Extract the key from Plink's local host-key diagnostic, before authentication.
            $key = [regex]::Match($details, '(?m)^ {2}[^\s]+ (?:[0-9]+ )?(SHA256:[A-Za-z0-9+/]+)[ \t]*\r?$')
            if ($key.Success) { return $key.Groups[1].Value }
        }
        if ($details) { Write-Host $details }
        throw "Could not discover the current SSH host key for $Ip. Check the connection and Plink version."
    } finally {
        try {
            if (-not $probe.HasExited) { $probe.Kill() }
        } finally {
            $probe.Dispose()
        }
    }
}

function Read-DeviceOutput($Channels) {
    # One outstanding read per stream. Consume each chunk once, even during cleanup.
    foreach ($channel in $Channels) {
        if ($null -eq $channel.Pending -or -not $channel.Pending.IsCompleted) { continue }
        $count = $channel.Pending.GetAwaiter().GetResult()
        if ($count -eq 0) {
            $channel.Pending = $null
            continue
        }
        $chunk = [string]::new($channel.Buffer, 0, $count)
        $channel.Pending = $channel.Reader.ReadAsync($channel.Buffer, 0, $channel.Buffer.Length)
        if ($channel.IsError) {
            [Console]::Error.Write($chunk)
            [Console]::Error.Flush()
        } else {
            [Console]::Out.Write($chunk)
            [Console]::Out.Flush()
            $chunk
        }
    }
}

function Invoke-PromptedDevicePlan($Process, [object[]]$Steps, [Text.Encoding]$Encoding, [switch]$Poweroff) {
    $operation = if ($Poweroff) { 'Poweroff' } else { 'Validation' }
    $inputStream = $Process.StandardInput.BaseStream
    $channels = @(
        @{ Reader = $Process.StandardOutput; Buffer = [char[]]::new(4096); IsError = $false; Pending = $null },
        @{ Reader = $Process.StandardError; Buffer = [char[]]::new(4096); IsError = $true; Pending = $null }
    )
    try {
        foreach ($channel in $channels) {
            $channel.Pending = $channel.Reader.ReadAsync($channel.Buffer, 0, $channel.Buffer.Length)
        }
        foreach ($step in $Steps) {
            $delay = [Diagnostics.Stopwatch]::StartNew()
            do {
                $null = Read-DeviceOutput $channels
                if ($Process.HasExited) { throw "Plink disconnected before $operation completed (code $($Process.ExitCode))." }
                if ($delay.ElapsedMilliseconds -lt $step[0]) { Start-Sleep -Milliseconds 10 }
            } while ($delay.ElapsedMilliseconds -lt $step[0])

            $bytes = $Encoding.GetBytes($step[1].Replace('<Enter>', "`r"))
            $inputStream.Write($bytes, 0, $bytes.Length)
            $inputStream.Flush()

            if ($step.Count -lt 3) { continue }
            $promptName = $step[2]
            $prompt = if ($Poweroff) { $PoweroffPrompt } else { $ValidationPrompts[$promptName] }
            $responseTimeout = if ($Poweroff) { 30000 } else { 60000 }
            $pattern = '(?:\A|[\r\n])[ \t]*' + $prompt + '[ \t\r\n]*\z'
            $tail = ''
            $response = [Diagnostics.Stopwatch]::StartNew()
            while ($true) {
                $chunk = Read-DeviceOutput $channels
                if ($chunk) {
                    $tail += $chunk
                    if ($tail.Length -gt 8192) { $tail = $tail.Substring($tail.Length - 8192) }
                    # Preserve terminal escapes on screen. Strip them only for matching.
                    $plain = $tail -replace '\x1B(?:\[[0-?]*[ -/]*[@-~]|\][^\x07\x1B]*(?:\x07|\x1B\\))', ''
                    if ($plain -match $pattern) { break }
                }
                if ($Process.HasExited -and $null -eq $channels[0].Pending) {
                    throw "Plink disconnected while waiting for the $promptName prompt (code $($Process.ExitCode))."
                }
                if ($response.ElapsedMilliseconds -ge $responseTimeout) {
                    throw "Timed out waiting for the $promptName prompt after $($step[1])."
                }
                if (-not $chunk -and -not $channels[1].Pending.IsCompleted) { Start-Sleep -Milliseconds 10 }
            }
        }

        if ($Poweroff) {
            do {
                if ($Process.HasExited) { throw 'The SSH session ended before shutdown confirmation.' }
                $confirmation = Read-Host
                if ($null -eq $confirmation) { return }
            } while ($confirmation -cnotin '', 'y', 'n')

            if ($Process.HasExited) { throw 'The SSH session ended before shutdown confirmation.' }
            # Submit confirmation as a complete line on this Plink process's input pipe.
            $reply = switch ($confirmation) {
                'y' { "y`r" }
                'n' { 'n' }
                default { "`r" }
            }
            $bytes = $Encoding.GetBytes($reply)
            $inputStream.Write($bytes, 0, $bytes.Length)
            $inputStream.Flush()

            if ($confirmation -ceq 'y') {
                $disconnect = [Diagnostics.Stopwatch]::StartNew()
                while (-not $Process.HasExited) {
                    $null = Read-DeviceOutput $channels
                    if ($disconnect.ElapsedMilliseconds -ge 30000) {
                        throw 'SSH did not disconnect within 30 seconds after confirmation. Check the device state.'
                    }
                    if (-not $channels[0].Pending.IsCompleted -and -not $channels[1].Pending.IsCompleted) {
                        Start-Sleep -Milliseconds 10
                    }
                }
            }
        }
    } finally {
        # Close only this local SSH session, and keep reading through end of stream.
        try { $inputStream.Close() } catch [IO.IOException] {
            if (-not $Process.HasExited) { throw }
        }
        $closing = [Diagnostics.Stopwatch]::StartNew()
        $killed = $false
        while (-not $Process.HasExited -or $null -ne $channels[0].Pending -or $null -ne $channels[1].Pending) {
            $null = Read-DeviceOutput $channels
            if ($closing.ElapsedMilliseconds -ge 2000 -and -not $killed -and -not $Process.HasExited) {
                try { $Process.Kill() } catch [InvalidOperationException] {
                    if (-not $Process.HasExited) { throw }
                }
                $killed = $true
            }
            if ($closing.ElapsedMilliseconds -ge 7000) { throw 'Timed out draining Plink output. Review the output captured so far.' }
            if (-not $channels[0].Pending.IsCompleted -and -not $channels[1].Pending.IsCompleted) {
                Start-Sleep -Milliseconds 10
            }
        }
    }
}

function Invoke-DeviceSession {
    param(
        [string]$Ip, [string]$HostKey, [object[]]$Steps, [string]$Current, [string]$New,
        [ValidateSet('Password', 'Validation', 'Poweroff')][string]$Mode
    )

    $process = $null
    $passwordDirectory = $null
    try {
        $utf8 = New-Object System.Text.UTF8Encoding($false)
        $user = [Security.Principal.WindowsIdentity]::GetCurrent()
        try {
            $acl = New-Object Security.AccessControl.DirectorySecurity
            $acl.SetAccessRuleProtection($true, $false)
            $rule = New-Object Security.AccessControl.FileSystemAccessRule(
                $user.User, 'FullControl', 'ContainerInherit,ObjectInherit', 'None', 'Allow')
            $acl.AddAccessRule($rule)
        } finally {
            $user.Dispose()
        }
        $localData = [Environment]::GetFolderPath('LocalApplicationData')
        if (-not $localData) { throw 'Could not locate the Windows local app data folder.' }
        $directory = Join-Path $localData ('DeviceManagement-' + [guid]::NewGuid().ToString('N'))
        $null = [IO.Directory]::CreateDirectory($directory, $acl)
        $passwordDirectory = $directory
        $passwordFile = Join-Path $directory 'login.txt'
        [IO.File]::WriteAllText($passwordFile, $Current + "`n", $utf8)

        $start = New-Object Diagnostics.ProcessStartInfo
        $start.FileName = $plink
        $start.Arguments = "-ssh -P 22 -t -batch -noshare -noagent -a -x -hostkey $HostKey -pwfile `"$passwordFile`" admin@$Ip"
        $start.UseShellExecute = $false
        $start.RedirectStandardInput = $true
        if ($Mode -in 'Validation', 'Poweroff') {
            $start.RedirectStandardOutput = $true
            $start.RedirectStandardError = $true
            $start.StandardOutputEncoding = $utf8
            $start.StandardErrorEncoding = $utf8
        }
        $process = [Diagnostics.Process]::Start($start)
        if ($Mode -in 'Validation', 'Poweroff') {
            try {
                Invoke-PromptedDevicePlan -Process $process -Steps $Steps -Encoding $utf8 -Poweroff:($Mode -eq 'Poweroff')
            } finally {
                $process.StandardOutput.Dispose()
                $process.StandardError.Dispose()
            }
            return
        }
        $inputStream = $process.StandardInput.BaseStream
        foreach ($step in $Steps) {
            if ($step[0]) { Start-Sleep -Milliseconds $step[0] }
            if ($process.HasExited) { throw "Plink exited before all input was sent (code $($process.ExitCode))." }

            # Expand placeholders in the template only. Passwords are literal bytes.
            $payload = switch ($step[1]) {
                '<Current>' { $Current }
                '<New><Enter>' { $New + "`r" }
                default { $step[1].Replace('<Enter>', "`r") }
            }
            $bytes = $utf8.GetBytes($payload)
            try {
                $inputStream.Write($bytes, 0, $bytes.Length)
                $inputStream.Flush()
            } finally {
                [Array]::Clear($bytes, 0, $bytes.Length)
            }
        }

        if (-not $process.WaitForExit(15000)) {
            Write-Warning 'Input sent. The SSH session stayed open for 15 seconds and will be closed locally. Review device output.'
        } elseif ($process.ExitCode -ne 0) {
            Write-Warning "Plink ended with code $($process.ExitCode) after input was sent. Review device output."
        } else {
            Write-Host 'SSH session ended. Review device output to verify the result.'
        }
    } finally {
        try {
            if ($null -ne $process) {
                try {
                    if (-not $process.HasExited) {
                        try { $process.Kill() } catch [InvalidOperationException] {
                            if (-not $process.HasExited) { throw }
                        }
                    }
                } finally {
                    $process.Dispose()
                }
            }
        } finally {
            if ($passwordDirectory) {
                try {
                    Remove-Item -LiteralPath $passwordDirectory -Recurse -Force
                } catch {
                    Write-Warning "Remove the temporary password folder manually: $passwordDirectory"
                }
            }
        }
    }
}

if (-not $Preview) {
    if (-not $InitialPassword -or -not $ProductionPassword) {
        throw 'Set InitialPassword and ProductionPassword in DeviceManagement.ps1 before use.'
    }
    if (-not (Test-Path -LiteralPath $plink -PathType Leaf)) {
        throw 'Place the official standalone plink.exe next to DeviceManagement.bat and run it again.'
    }
}

while ($true) {
    $answer = Read-Host 'Enter device IPv4 (short form allowed, Q to quit)'
    if ($null -eq $answer -or $answer.Trim() -eq 'q') { break }
    $ip = Resolve-DeviceIp $answer
    if (-not $ip) {
        Write-Host 'Invalid IPv4 address.'
        continue
    }

    while ($true) {
        Write-Host ""
        Write-Host "Device Management | $ip"
        Write-Host '1. Change Password'
        Write-Host '2. Validation CTD'
        Write-Host '3. Validation SRA 5.1'
        Write-Host '4. Validation SRA 5.2 / 5.2.3'
        Write-Host '5. Poweroff'
        Write-Host '0. Exit'
        $choice = (Read-Host 'Enter your choice').Trim()
        if ($choice -eq '0') { break }
        if ($choice -notin '1', '2', '3', '4', '5') {
            Write-Host 'Choose 0 through 5.'
            continue
        }

        $steps = @(Get-DeviceSteps $choice)
        if ($Preview) {
            Write-Host "Preview for $ip. No SSH connection."
            Write-Host 'Live run automatically accepts the target host key for this operation.'
            if ($choice -eq '1') {
                Write-Host 'Uses the configured initial password and sets the configured production password.'
            } else {
                Write-Host 'Uses the configured production password.'
            }
            foreach ($step in $steps) {
                $line = '{0,4} ms  {1}' -f $step[0], $step[1]
                if ($step.Count -ge 3) { $line += "  [wait for $($step[2]) prompt]" }
                Write-Host $line
            }
            if ($choice -eq '5') {
                Write-Host 'At the device prompt Performing Power Off... Are you sure [y/N], enter y, n, or press Enter.'
                Write-Host 'Manual y sends y plus CR to the current session, then waits for SSH to disconnect.'
            }
            continue
        }

        $mode = 'Validation'
        $current = $ProductionPassword
        $new = $null
        if ($choice -eq '1') {
            $mode = 'Password'
            $current = $InitialPassword
            $new = $ProductionPassword
        }
        if ($choice -eq '5') {
            $mode = 'Poweroff'
        }

        try {
            $hostKey = Get-DeviceHostKey $ip
            Invoke-DeviceSession -Ip $ip -HostKey $hostKey -Steps $steps -Current $current -New $new -Mode $mode
            if ($mode -eq 'Validation') {
                Write-Host "`nValidation commands completed."
                Write-Host 'You can now capture the device output.'
            }
        } catch {
            Write-Host ''
            Write-Warning $_.Exception.Message
            if ($mode -eq 'Validation') { Write-Host 'You can capture the device output received so far.' }
        }
        if ($mode -eq 'Validation') {
            Write-Host 'Press ENTER to return to the menu...'
            $null = Read-Host
        }
    }
}
