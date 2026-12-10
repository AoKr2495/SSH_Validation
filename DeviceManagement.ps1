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

function Get-DeviceSteps([string]$Choice) {
    # Each row gives the delay before a write, followed by its payload.
    # <Enter> is a single carriage return. Delays are in milliseconds.
    switch ($Choice) {
        '1' {
            @(1200, '<Enter>'), @(0, '<Current>'), @(300, '<Enter>'),
            @(300, '<New><Enter>'), @(300, '<New><Enter>'), @(300, '<Enter>')
        }
        '2' {
            @(1100, '<Enter>'), @(100, 'time show local<Enter>'),
            @(100, 'network show<Enter>'), @(100, 'ctd<Enter>'),
            @(100, 'version<Enter>'), @(100, 'exit<Enter>')
        }
        { $_ -in '3', '4' } {
            $module = if ($Choice -eq '3') { 'sra' } else { 'xsa' }
            @(1100, '<Enter>'), @(100, '<Enter>'),
            @(100, 'time show local'), @(100, '<Enter>'),
            @(200, 'network show'), @(100, '<Enter>'),
            @(200, $module), @(100, '<Enter>'),
            @(200, 'get_config -k shingimel'), @(100, '<Enter>'),
            @(200, 'exit'), @(100, '<Enter>')
        }
        '5' {
            @(1100, '<Enter>'), @(100, '<Enter>'), @(100, 'poweroff<Enter>')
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
        $process = [Diagnostics.Process]::Start($start)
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

        if ($Mode -eq 'Validation') {
            Write-Host ''
            $null = Read-Host 'Review or capture the device output, then press Enter to return to the menu'
            if (-not $process.HasExited) {
                $inputStream.Close()
                if (-not $process.WaitForExit(2000)) { return }
            }
            if ($process.ExitCode -ne 0) {
                Write-Warning "Plink ended with code $($process.ExitCode). Review device output."
            }
            return
        }

        if ($Mode -eq 'Poweroff') {
            if ($process.HasExited) { throw 'The SSH session ended before shutdown confirmation.' }
            Write-Host ''
            $confirmation = Read-Host "After the device displays its shutdown prompt, type y to confirm shutdown of $Ip, or press Enter to cancel"
            if ($confirmation -cne 'y') {
                Write-Host 'Shutdown confirmation cancelled.'
                return
            }
            if ($process.HasExited) { throw 'The SSH session ended before shutdown confirmation.' }
            # The operator supplies the confirmation byte. The device reads it without a line ending.
            $inputStream.WriteByte([byte][char]$confirmation)
            $inputStream.Flush()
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
            foreach ($step in $steps) { Write-Host ('{0,4} ms  {1}' -f $step[0], $step[1]) }
            if ($choice -eq '5') {
                Write-Host 'Live run requires manual y at the device shutdown prompt.'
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
            Write-Warning "Poweroff can shut down $ip. Confirm only after the device displays its shutdown prompt."
        }

        try {
            $hostKey = Get-DeviceHostKey $ip
            Invoke-DeviceSession -Ip $ip -HostKey $hostKey -Steps $steps -Current $current -New $new -Mode $mode
        } catch {
            Write-Warning $_.Exception.Message
        }
    }
}
