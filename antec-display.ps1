# ============================================================
# Antec Flux Pro Display Driver for Windows
# Open-source replacement for Antec iUnity
#
# Sends CPU and GPU temperatures to the side-panel display
# (Vortex View Screen) on Antec Flux Pro cases.
#
# Repo:    https://github.com/motiop/antec-flux-pro-display-windows
# License: MIT
# ============================================================

param(
    [int]$PollSeconds = 1,
    [string]$LhmPath = "$PSScriptRoot\lhm",
    [string]$LogPath = "$env:LOCALAPPDATA\AntecDisplay\antec_display.log",
    [switch]$ShowSensors
)

# === Logging ===
function Write-Log($msg, $level = "INFO") {
    try {
        $logDir = Split-Path -Parent $LogPath
        if (-not (Test-Path $logDir)) {
            New-Item -ItemType Directory -Path $logDir -Force | Out-Null
        }
        $ts = Get-Date -Format "yyyy-MM-dd HH:mm:ss.fff"
        $line = "$ts | $level | $msg"
        if ($ShowSensors) { Write-Host $line }
        Add-Content -Path $LogPath -Value $line -Encoding UTF8
    } catch {}
}

# Reset log on each run
try { Remove-Item $LogPath -Force -ErrorAction SilentlyContinue } catch {}

Write-Log "==================================================="
Write-Log "Antec Display Driver - Starting"
Write-Log "PID: $PID | LhmPath: $LhmPath | PollSeconds: $PollSeconds | ShowSensors: $ShowSensors"
Write-Log "Working dir: $(Get-Location)"
Write-Log "PowerShell: $($PSVersionTable.PSVersion)"
Write-Log "User: $([System.Security.Principal.WindowsIdentity]::GetCurrent().Name)"

$ErrorActionPreference = "Stop"
trap {
    Write-Log "FATAL: $_" "ERROR"
    Write-Log "STACK: $($_.ScriptStackTrace)" "ERROR"
    exit 1
}

# === Load DLLs ===
try {
    Add-Type -Path "$LhmPath\LibreHardwareMonitorLib.dll"
    Write-Log "LibreHardwareMonitorLib.dll loaded"
    Add-Type -Path "$LhmPath\HidSharp.dll"
    Write-Log "HidSharp.dll loaded"
} catch {
    Write-Log "DLL load failed: $_" "ERROR"
    exit 1
}

# === Initialize sensors ===
try {
    $computer = New-Object LibreHardwareMonitor.Hardware.Computer
    $computer.IsCpuEnabled = $true
    $computer.IsGpuEnabled = $true
    $computer.IsMotherboardEnabled = $true
    $computer.IsMemoryEnabled = $true
    $computer.IsStorageEnabled = $false
    $computer.IsNetworkEnabled = $false
    $computer.IsControllerEnabled = $false
    $computer.Open()
    Write-Log "Computer opened, $($computer.Hardware.Count) hardware items"
    foreach ($hw in $computer.Hardware) {
        Write-Log "  Hardware: $($hw.HardwareType) - $($hw.Name)"
    }
} catch {
    Write-Log "Computer.Open failed: $_" "ERROR"
    Write-Log "Make sure PawnIO is installed and running for CPU sensor support" "ERROR"
    exit 1
}

# === USB constants ===
$VID = 0x2022
$PID_DEVICE = 0x0522

# === HID device finder ===
function Find-DisplayDevice {
    try {
        $list = [HidSharp.DeviceList]::Local
        foreach ($d in $list.GetHidDevices()) {
            if ($d.VendorID -eq $VID -and $d.ProductID -eq $PID_DEVICE) {
                return $d
            }
        }
    } catch {
        Write-Log "Find-DisplayDevice error: $_" "ERROR"
    }
    return $null
}

# === Protocol encoding ===
function Encode-Temp {
    param([Nullable[float]]$temp)
    if ($null -eq $temp) {
        return @([byte]0xEE, [byte]0xEE, [byte]0xEE)
    }
    $t = [Math]::Min(99.9, [Math]::Max(0, [float]$temp))
    if ([float]::IsNaN($t) -or [float]::IsInfinity([float]$temp)) {
        return @([byte]0xEE, [byte]0xEE, [byte]0xEE)
    }
    # Round once to the display's precision, then split integer digits.
    # PowerShell's [int] cast rounds each digit independently.
    $scaled = [int][Math]::Round($t * 10, 0, [MidpointRounding]::AwayFromZero)
    $tens = [int][Math]::Floor($scaled / 100)
    $ones = [int][Math]::Floor($scaled / 10) % 10
    $tenths = $scaled % 10
    return @([byte]$tens, [byte]$ones, [byte]$tenths)
}

function Build-Payload {
    param([Nullable[float]]$cpu, [Nullable[float]]$gpu)
    $bytes = [byte[]]@(0x55, 0xAA, 0x01, 0x01, 0x06)
    $cpuEnc = Encode-Temp $cpu
    $gpuEnc = Encode-Temp $gpu
    $bytes += $cpuEnc
    $bytes += $gpuEnc
    $sum = 0
    foreach ($b in $bytes) { $sum = ($sum + $b) -band 0xFF }
    $bytes += [byte]$sum
    return ,$bytes
}

# === Sensor reading ===
function Read-CpuTemp {
    $rawCandidate = $null
    foreach ($hw in $computer.Hardware) {
        if ($hw.HardwareType -eq [LibreHardwareMonitor.Hardware.HardwareType]::Cpu) {
            $hw.Update()
            # Ryzen's control/die reading is the useful package temperature;
            # Intel retains CPU Package and Core Max fallbacks.
            foreach ($name in @("Core (Tctl/Tdie)", "Core (Tdie)", "CPU Package", "Core Max")) {
                foreach ($s in $hw.Sensors) {
                    if ($s.SensorType -eq [LibreHardwareMonitor.Hardware.SensorType]::Temperature -and
                        $s.Name -eq $name -and $null -ne $s.Value) {
                        if ($null -eq $rawCandidate) {
                            $rawCandidate = "$($hw.Name) / $($s.Name): $($s.Value) C"
                        }
                        if ([float]$s.Value -le 0 -or [float]$s.Value -gt 125) {
                            continue
                        }
                        if ($script:cpuSensorName -ne $s.Name -or $script:cpuHardwareName -ne $hw.Name) {
                            $script:cpuHardwareName = $hw.Name
                            $script:cpuSensorName = $s.Name
                            Write-Log "Using CPU temperature sensor: $($hw.Name) / $($s.Name) ($($s.Identifier))"
                        }
                        return [float]$s.Value
                    }
                }
            }
        }
    }
    if ($ShowSensors -and $rawCandidate) {
        Write-Host "CPU sensor raw $rawCandidate (unavailable for display)"
    }
    return $null
}

function Read-GpuTemp {
    # If an NVIDIA card is present, never silently show an AMD iGPU instead.
    $nvidia = @($computer.Hardware | Where-Object {
        $_.HardwareType -eq [LibreHardwareMonitor.Hardware.HardwareType]::GpuNvidia
    })
    $candidates = if ($nvidia.Count -gt 0) { $nvidia } else {
        @($computer.Hardware | Where-Object {
            $_.HardwareType -eq [LibreHardwareMonitor.Hardware.HardwareType]::GpuAmd
        })
    }
    foreach ($hw in $candidates) {
        $hw.Update()
        foreach ($s in $hw.Sensors) {
            if ($s.SensorType -eq [LibreHardwareMonitor.Hardware.SensorType]::Temperature -and
                $s.Name -eq "GPU Core" -and $null -ne $s.Value -and
                [float]$s.Value -gt 0 -and [float]$s.Value -le 125) {
                if ($script:gpuHardwareName -ne $hw.Name -or $script:gpuSensorName -ne $s.Name) {
                    $script:gpuHardwareName = $hw.Name
                    $script:gpuSensorName = $s.Name
                    Write-Log "Using GPU temperature: $($hw.Name) / $($s.Name)"
                }
                return [float]$s.Value
            }
        }
    }
    return $null
}

# === Main loop ===
Write-Log "Entering main loop"
$stream = $null
$lastLog = [DateTime]::MinValue
$consecutiveErrors = 0

while ($true) {
    try {
        if (-not $stream) {
            $dev = Find-DisplayDevice
            if (-not $dev) {
                Write-Log "Display device not found, retry in 5s" "WARN"
                Start-Sleep 5
                continue
            }
            $tempStream = $null
            if (-not $dev.TryOpen([ref]$tempStream)) {
                Write-Log "Could not open device, retry in 5s" "WARN"
                Start-Sleep 5
                continue
            }
            $stream = $tempStream
            Write-Log "Display device opened"
            $consecutiveErrors = 0
        }

        $cpu = Read-CpuTemp
        $gpu = Read-GpuTemp
        $payload = Build-Payload $cpu $gpu

        # HID Output Report - byte 0 is Report ID
        $buffer = [byte[]]::new($payload.Length + 1)
        $buffer[0] = 0
        [Array]::Copy($payload, 0, $buffer, 1, $payload.Length)

        $stream.Write($buffer, 0, $buffer.Length)
        $consecutiveErrors = 0
        if ($ShowSensors) {
            $cpuText = if ($null -ne $cpu) {
                "CPU $($script:cpuHardwareName) / $($script:cpuSensorName): $cpu C"
            } else { "CPU: N/A" }
            $gpuText = if ($null -ne $gpu) {
                "GPU $($script:gpuHardwareName) / $($script:gpuSensorName): $gpu C"
            } else { "GPU: N/A" }
            Write-Host "$cpuText | $gpuText"
        }

        # Log once per minute (avoid log spam)
        $now = Get-Date
        if (($now - $lastLog).TotalSeconds -ge 60) {
            $cpuStr = if ($null -ne $cpu) { "$([Math]::Round($cpu, 1))C" } else { "N/A" }
            $gpuStr = if ($null -ne $gpu) { "$([Math]::Round($gpu, 1))C" } else { "N/A" }
            $hexStr = ($payload | ForEach-Object { '{0:x2}' -f $_ }) -join ' '
            Write-Log "CPU=$cpuStr GPU=$gpuStr | bytes: $hexStr"
            $lastLog = $now
        }

        Start-Sleep -Seconds $PollSeconds
    }
    catch {
        $consecutiveErrors++
        Write-Log "Loop error: $_" "ERROR"
        try { if ($stream) { $stream.Dispose() } } catch {}
        $stream = $null
        if ($consecutiveErrors -gt 10) {
            Write-Log "Too many errors, exiting" "FATAL"
            break
        }
        Start-Sleep 5
    }
}

# Cleanup
try { if ($stream) { $stream.Dispose() } } catch {}
try { $computer.Close() } catch {}
Write-Log "Exiting"
