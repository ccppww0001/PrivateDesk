#Requires -RunAsAdministrator
param([switch]$Remove)
$ErrorActionPreference='Stop'
$root='C:\Program Files\PrivateDeskVdd'
$key='HKLM:\SOFTWARE\MikeTheTech\VirtualDisplayDriver'
$tool="$env:SystemRoot\System32\pnputil.exe"
$ready="$root\swd.ready"
$legacy="$root\device.txt"
$registered=(Get-ItemProperty $key -ErrorAction SilentlyContinue).VDDPATH
if ((Test-Path $root) -and ((Get-Item $root -Force).Attributes -band [IO.FileAttributes]::ReparsePoint)) {
    throw 'Unexpected driver directory'
}
# 仅迁移旧版记录的专用设备，旧编号已经被其他驱动复用时不操作它。
function Remove-LegacyDisplay {
    if (!(Test-Path $legacy)) { return }
    $id=(Get-Content $legacy -Raw).Trim()
    if ($id -notmatch '^ROOT\\DISPLAY\\[0-9]{4}$') { throw 'Invalid previous device identity' }
    $hardware=(Get-ItemProperty -LiteralPath "HKLM:\SYSTEM\CurrentControlSet\Enum\$id" -ErrorAction SilentlyContinue).HardwareID
    if ($hardware -contains 'Root\MttVDD') {
        & $tool /remove-device $id
        if ($LASTEXITCODE) { throw 'Could not remove previous display' }
    }
    Remove-Item -LiteralPath $legacy
    if (Test-Path "$root\control.ps1") { Remove-Item -LiteralPath "$root\control.ps1" }
}
if ($Remove) {
    if ($registered -ne $root) { throw 'Unexpected driver path' }
    Remove-LegacyDisplay
    Remove-ItemProperty $key VDDPATH
    foreach ($file in 'swd.ready','defaults.xml','vdd_settings.xml') {
        if (Test-Path "$root\$file") { Remove-Item -LiteralPath "$root\$file" }
    }
    if (!(Get-ChildItem -Force $root)) { Remove-Item -LiteralPath $root }
    return
}
$existing=Test-Path $root
if (($registered -and $registered -ne $root) -or
    ($existing -and ($registered -ne $root -or (!(Test-Path $ready) -and !(Test-Path $legacy)))) -or
    (Test-Path C:\VirtualDisplayDriver)) {
    throw 'Existing third-party display configuration'
}
$previous=if(Test-Path $legacy){(Get-Content $legacy -Raw).Trim()}
if (Get-PnpDevice -Class Display -PresentOnly | Where-Object {
    ($_.HardwareID -contains 'Root\MttVDD' -or $_.HardwareID -contains 'MttVDD') -and $_.InstanceId -ne $previous
}) { throw 'Another display driver instance is in use' }
$zip="$PSScriptRoot\VirtualDisplayDriver-x64.Driver.Only.zip"
if ((Get-FileHash $zip).Hash -ne '9238068C6288E05445381E7BFB111D71E1A554D44F5F9293D5156D181C83C066') { throw 'Driver checksum mismatch' }
if (!$existing) { New-Item -ItemType Directory $root | Out-Null }
$package=Join-Path $root ([guid]::NewGuid().ToString())
try {
    Expand-Archive $zip $package
    foreach ($file in 'MttVDD.dll','MttVDD.cat') {
        if ((Get-AuthenticodeSignature "$package\$file").Status -ne 'Valid') { throw 'Invalid driver signature' }
    }
    # 只预装已签名驱动。桌面窗口管理器占用活动输出时，停用常驻设备会失败。
    & $tool /add-driver "$package\MttVDD.inf"
    if ($LASTEXITCODE) { throw 'Driver installation cancelled or failed' }
    if (!(Test-Path $key)) { New-Item $key -Force | Out-Null }
    New-ItemProperty $key VDDPATH -Value $root -PropertyType String -Force | Out-Null
    Copy-Item "$package\vdd_settings.xml" "$root\defaults.xml" -Force
    Remove-LegacyDisplay
    Set-Content $ready 'PrivateDesk' -Encoding Ascii
} catch {
    if (!$existing) {
        if ((Get-ItemProperty $key -ErrorAction SilentlyContinue).VDDPATH -eq $root) { Remove-ItemProperty $key VDDPATH }
        if (Test-Path "$root\defaults.xml") { Remove-Item -LiteralPath "$root\defaults.xml" }
    }
    throw
} finally {
    if (Test-Path $package) { Remove-Item -LiteralPath $package -Recurse -Force }
    if (!(Get-ChildItem -Force $root)) { Remove-Item -LiteralPath $root }
}
