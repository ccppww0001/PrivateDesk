#Requires -RunAsAdministrator
param(
    [Parameter(Mandatory)][ValidateSet('Enable','Disable')][string]$Action,
    [ValidateRange(640,7680)][int]$Width=1920,
    [ValidateRange(640,7680)][int]$Height=1080,
    [ValidateRange(24,240)][int]$Hz=60
)
$ErrorActionPreference='Stop'
$device=(Get-Content "$PSScriptRoot\device.txt" -Raw).Trim()
if ($device -notmatch '^ROOT\\DISPLAY\\[0-9]{4}$') { throw 'Invalid display identity' }
$hardware=(Get-ItemProperty -LiteralPath "HKLM:\SYSTEM\CurrentControlSet\Enum\$device").HardwareID
if ($hardware -notcontains 'Root\MttVDD') { throw 'Display identity changed' }
$tool="$env:SystemRoot\System32\pnputil.exe"
if ($Action -eq 'Disable') {
    & $tool /disable-device $device
    exit $LASTEXITCODE
}
if ([long]$Width*$Height -gt 33177600) { throw 'Display too large' }
# 驱动设置按适配器共享，拒绝覆盖其他实例的配置。
$key='HKLM:\SOFTWARE\MikeTheTech\VirtualDisplayDriver'
if ((Get-ItemProperty $key).VDDPATH -ne $PSScriptRoot) { throw 'Driver path changed' }
[xml]$xml=Get-Content "$PSScriptRoot\defaults.xml" -Raw
$xml.vdd_settings.resolutions.InnerXml += "<resolution><width>$Width</width><height>$Height</height><refresh_rate>$Hz</refresh_rate></resolution>"
$xml.Save("$PSScriptRoot\vdd_settings.xml")
& $tool /enable-device $device
exit $LASTEXITCODE
