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

$PasswordPrompts = @{
    'current password' = '(?:(?:enter )?(?:(?:current|old)(?: UNIX)? password|\(current\) (?:UNIX )?password))'
    'new password' = '(?:(?:enter (?:a |your )?)?new (?:UNIX )?password)'
    'password confirmation' = '(?:(?:retype|repeat|re-enter|confirm) (?:your |the )?new (?:UNIX )?password)'
}
$PasswordFailure = 'authentication token manipulation error|password (?:is )?unchanged|(?:current |old )?password (?:is )?incorrect|(?:authentication|password change) fail(?:ed|ure)|configured password was not accepted|access denied|sorry, try again'

function Get-DeviceSteps([string]$Choice) {
    # Delay before each write, payload, and optional prompt expected after the write.
    # <Enter> is a single carriage return. Delays remain minimum pacing between writes.
    switch ($Choice) {
        '1' {
            @(0, '', 'current password'),
            @(0, '<Current><Enter>', 'new password'),
            @(0, '<New><Enter>', 'password confirmation'),
            @(0, '<New><Enter>', 'password result')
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

function Write-DeviceOutput($Channel, [string]$Text) {
    $writer = if ($Channel.IsError) { [Console]::Error } else { [Console]::Out }
    $writer.Write($Text)
    $writer.Flush()
}

function Read-DeviceOutput($Channels, [regex]$SecretPattern) {
    # One outstanding read per stream. Consume each chunk once, even during cleanup.
    foreach ($channel in $Channels) {
        if ($null -eq $channel.Pending -or -not $channel.Pending.IsCompleted) { continue }
        $count = $channel.Pending.GetAwaiter().GetResult()
        if ($count -eq 0) {
            $channel.Pending = $null
            if ($channel.DisplayTail) { Write-DeviceOutput $channel '[redacted]' }
            continue
        }
        $chunk = [string]::new($channel.Buffer, 0, $count)
        $channel.Pending = $channel.Reader.ReadAsync($channel.Buffer, 0, $channel.Buffer.Length)
        if ($SecretPattern) {
            $channel.Tail += $chunk
            if ($channel.Tail.Length -gt 8192) {
                $channel.Tail = $channel.Tail.Substring($channel.Tail.Length - 8192)
            }
            if ($channel.Tail -match $PasswordFailure) { $channel.Rejected = $true }

            # Keep an incomplete password prefix until the next chunk settles it.
            $display = $channel.DisplayTail + $chunk
            $channel.DisplayTail = ''
            $display = $SecretPattern.Replace($display, {
                param($match)
                if ($match.Groups['partial'].Success) {
                    $channel.DisplayTail = $match.Value
                    return ''
                }
                return '[redacted]'
            })
            Write-DeviceOutput $channel $display
        } else {
            Write-DeviceOutput $channel $chunk
            if (-not $channel.IsError) { $chunk }
        }
    }
}

function Invoke-PromptedDevicePlan(
    $Process, [object[]]$Steps, [Text.Encoding]$Encoding, [string]$Mode,
    [string]$Current, [string]$New
) {
    $Poweroff = $Mode -eq 'Poweroff'
    $private = $Mode -in 'Password', 'VerifyPassword'
    $secretPattern = $null
    if ($private) {
        $secrets = @($Current, $New | Where-Object { $_ } | Sort-Object -Property Length -Descending)
        $literal = ($secrets | ForEach-Object { [regex]::Escape($_) }) -join '|'
        $prefixes = foreach ($secret in $secrets) {
            for ($length = $secret.Length - 1; $length -gt 0; $length--) {
                [regex]::Escape($secret.Substring(0, $length))
            }
        }
        $pattern = "(?:$literal)"
        if ($prefixes) { $pattern = "(?<partial>(?:$($prefixes -join '|'))\z)|$pattern" }
        $secretPattern = [regex]::new($pattern)
    }
    $operation = if ($private) { 'password operation' } else { $Mode }
    $failureMessage = 'The device rejected the password operation (password unchanged, authentication error, or password rejected).'
    $escapePattern = '\x1B(?:\[[0-?]*[ -/]*[@-~]|\][^\x07\x1B]*(?:\x07|\x1B\\))'
    $inputStream = $Process.StandardInput.BaseStream
    $channels = @(
        @{ Reader = $Process.StandardOutput; Buffer = [char[]]::new(4096); IsError = $false; Pending = $null; Tail = ''; DisplayTail = ''; Rejected = $false },
        @{ Reader = $Process.StandardError; Buffer = [char[]]::new(4096); IsError = $true; Pending = $null; Tail = ''; DisplayTail = ''; Rejected = $false }
    )
    try {
        foreach ($channel in $channels) {
            $channel.Pending = $channel.Reader.ReadAsync($channel.Buffer, 0, $channel.Buffer.Length)
        }
        foreach ($step in $Steps) {
            if ($step[1]) {
                $delay = [Diagnostics.Stopwatch]::StartNew()
                do {
                    $null = Read-DeviceOutput $channels -SecretPattern $secretPattern
                    if ($private -and ($channels[0].Rejected -or $channels[1].Rejected)) { throw $failureMessage }
                    if ($Process.HasExited) { throw "Plink disconnected before $operation completed (code $($Process.ExitCode))." }
                    if ($delay.ElapsedMilliseconds -lt $step[0]) { Start-Sleep -Milliseconds 10 }
                } while ($delay.ElapsedMilliseconds -lt $step[0])

                if ($private) {
                    $channels[0].Tail = ''
                    $channels[1].Tail = ''
                }
                $payload = switch ($step[1]) {
                    '<Current><Enter>' { $Current + "`r" }
                    '<New><Enter>' { $New + "`r" }
                    default { $step[1].Replace('<Enter>', "`r") }
                }
                $bytes = $Encoding.GetBytes($payload)
                try {
                    $inputStream.Write($bytes, 0, $bytes.Length)
                    $inputStream.Flush()
                } finally {
                    if ($private) { [Array]::Clear($bytes, 0, $bytes.Length) }
                }
            }

            if ($step.Count -lt 3) { continue }
            $promptName = $step[2]
            $prompt = if ($Poweroff) {
                $PoweroffPrompt
            } elseif ($promptName -in 'password result', 'Admin Shell') {
                $ValidationPrompts.Main
            } elseif ($private) {
                $PasswordPrompts[$promptName] + '[ \t]*:'
            } else {
                $ValidationPrompts[$promptName]
            }
            $responseTimeout = if ($Poweroff) { 30000 } else { 60000 }
            $pattern = '(?:\A|[\r\n])[ \t]*' + $prompt + '[ \t\r\n]*\z'
            $tail = ''
            $response = [Diagnostics.Stopwatch]::StartNew()
            while ($true) {
                $chunk = Read-DeviceOutput $channels -SecretPattern $secretPattern
                if ($private) {
                    if ($channels[0].Rejected -or $channels[1].Rejected) { throw $failureMessage }
                    $normalOutput = $channels[0].Tail -replace $escapePattern, ''
                    $errorOutput = $channels[1].Tail -replace $escapePattern, ''
                    if ($promptName -eq 'Admin Shell') {
                        if ($normalOutput -match $pattern) { break }
                    } elseif ($promptName -eq 'password result') {
                        $updated = 'password (?:updated|changed) successfully|password (?:was )?successfully (?:updated|changed)'
                        if ($normalOutput -match $pattern -or $normalOutput -match $updated -or $errorOutput -match $updated) { break }
                    } elseif ($normalOutput -match $pattern -or $errorOutput -match $pattern) {
                        break
                    }
                } elseif ($chunk) {
                    $tail += $chunk
                    if ($tail.Length -gt 8192) { $tail = $tail.Substring($tail.Length - 8192) }
                    # Preserve terminal escapes on screen. Strip them only for matching.
                    $plain = $tail -replace $escapePattern, ''
                    if ($plain -match $pattern) { break }
                }
                if ($Process.HasExited -and $null -eq $channels[0].Pending -and
                    (-not $private -or $null -eq $channels[1].Pending)) {
                    # Some devices close the first session after a successful change. Verify separately.
                    if ($promptName -eq 'password result' -and $Process.ExitCode -eq 0) { break }
                    throw "Plink disconnected while waiting for the $promptName prompt (code $($Process.ExitCode))."
                }
                if ($response.ElapsedMilliseconds -ge $responseTimeout) {
                    $action = if ($step[1]) { " after $($step[1])" } else { '' }
                    throw "Timed out waiting for the $promptName prompt$action."
                }
                if (-not $chunk -and -not $channels[0].Pending.IsCompleted -and
                    -not $channels[1].Pending.IsCompleted) { Start-Sleep -Milliseconds 10 }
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
            $null = Read-DeviceOutput $channels -SecretPattern $secretPattern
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
        if ($private -and ($channels[0].Rejected -or $channels[1].Rejected)) { throw $failureMessage }
    }
}

function Invoke-DeviceSession {
    param(
        [string]$Ip, [string]$HostKey, [object[]]$Steps, [string]$Current, [string]$New,
        [ValidateSet('Password', 'VerifyPassword', 'Validation', 'Poweroff')][string]$Mode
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
        if ($Mode -eq 'VerifyPassword') {
            # Require authentication and clear any private-key path inherited from PuTTY defaults.
            $start.Arguments = '-no-trivial-auth -i "" ' + $start.Arguments
        }
        $start.RedirectStandardInput = $true
        $start.RedirectStandardOutput = $true
        $start.RedirectStandardError = $true
        $start.StandardOutputEncoding = $utf8
        $start.StandardErrorEncoding = $utf8
        $process = [Diagnostics.Process]::Start($start)
        try {
            Invoke-PromptedDevicePlan -Process $process -Steps $Steps -Encoding $utf8 -Mode $Mode -Current $Current -New $New
        } finally {
            $process.StandardOutput.Dispose()
            $process.StandardError.Dispose()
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
                Write-Host 'Change Password sends each hidden response only after the preceding device prompt.'
            } else {
                Write-Host 'Uses the configured production password.'
            }
            foreach ($step in $steps) {
                $payload = if ($step[1]) { $step[1] } else { '<No input>' }
                $line = '{0,4} ms  {1}' -f $step[0], $payload
                if ($step.Count -ge 3) { $line += "  [wait for $($step[2]) prompt]" }
                Write-Host $line
            }
            if ($choice -eq '1') {
                Write-Host 'Then reconnects with the production password and waits for the Admin Shell. Any password echo is redacted.'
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
            if ($mode -eq 'Password') {
                Write-Host 'Verifying the production password in a new SSH session...'
                $verification = ,@(0, '', 'Admin Shell')
                Invoke-DeviceSession -Ip $ip -HostKey $hostKey -Steps $verification -Current $new -New $current -Mode VerifyPassword
                Write-Host 'Password changed and verified by a new Admin Shell login.'
            }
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
