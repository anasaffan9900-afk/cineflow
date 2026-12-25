param(
    [string]$WirelessTarget = ""
)

$ErrorActionPreference = "Stop"
$apk = "c:\test\CineFlowMobile\CineFlow-MX-24fps.apk"
if (!(Test-Path $apk)) {
    throw "APK not found at $apk"
}

$adb = "$env:LOCALAPPDATA\Android\Sdk\platform-tools\adb.exe"
if (Test-Path $adb) {
    if ($WirelessTarget) {
        Write-Host "Connecting Wireless ADB to $WirelessTarget..." -ForegroundColor Cyan
        & $adb connect $WirelessTarget
    }
    $devOut = & $adb devices
    $attached = $devOut | Select-String -Pattern "\tdevice$"
    if ($attached) {
        Write-Host "Phone connected via ADB! Installing update in-place (data preserved)..." -ForegroundColor Green
        & $adb install -r -d $apk
        if ($LASTEXITCODE -eq 0) {
            Write-Host "SUCCESS: CineFlow updated directly on phone!" -ForegroundColor Green
            exit 0
        }
    }
}

Write-Host ""
Write-Host "No ADB phone attached — starting Wi-Fi OTA Update Server on port 8765..." -ForegroundColor Yellow
$ips = (Get-NetIPAddress -AddressFamily IPv4 | Where-Object { $_.IPAddress -notlike "127.*" -and $_.IPAddress -notlike "169.254.*" }).IPAddress
Write-Host ("Laptop IPs: " + ($ips -join ", ")) -ForegroundColor Cyan
Write-Host "Phone par CineFlow MX khol kar 'Update' button dabayein (ya IP daalein)!" -ForegroundColor Green

& 'C:\Users\hurairah\AppData\Local\Programs\Python\Python315\python.exe' 'c:\test\CineFlow60\apk_ota_server.py'
