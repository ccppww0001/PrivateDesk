#Requires -RunAsAdministrator
param([switch]$Remove)
$ErrorActionPreference='Stop'
$root='C:\Program Files\PrivateDeskVdd'
$key='HKLM:\SOFTWARE\MikeTheTech\VirtualDisplayDriver'
$tool="$env:SystemRoot\System32\pnputil.exe"
if ($Remove) {
    $id=(Get-Content "$root\device.txt" -Raw).Trim()
    if ($id -notmatch '^ROOT\\DISPLAY\\[0-9]{4}$' -or
        (Get-ItemProperty -LiteralPath "HKLM:\SYSTEM\CurrentControlSet\Enum\$id").HardwareID -notcontains 'Root\MttVDD') {
        throw 'Unexpected device'
    }
    & $tool /remove-device $id
    if ($LASTEXITCODE) { throw 'Could not remove display' }
    if ((Get-ItemProperty $key).VDDPATH -eq $root) { Remove-ItemProperty $key VDDPATH }
    foreach ($file in 'device.txt','control.ps1','defaults.xml','vdd_settings.xml') {
        Remove-Item -LiteralPath "$root\$file"
    }
    if (!(Get-ChildItem -Force $root)) { Remove-Item -LiteralPath $root }
    return
}
# 独占安装，保留已有第三方虚拟显示器及其全局配置。
function Find-Adapter {
    Get-PnpDevice -Class Display | Where-Object { $_.HardwareID -contains 'Root\MttVDD' -or $_.HardwareID -contains 'MttVDD' }
}
if ((Test-Path $root) -or (Find-Adapter) -or (Test-Path C:\VirtualDisplayDriver) -or
    ((Test-Path $key) -and (Get-ItemProperty $key).VDDPATH)) {
    throw 'An existing virtual display installation was found. No changes made.'
}
$zip="$PSScriptRoot\VirtualDisplayDriver-x64.Driver.Only.zip"
if ((Get-FileHash $zip).Hash -ne '9238068C6288E05445381E7BFB111D71E1A554D44F5F9293D5156D181C83C066') { throw 'Driver checksum mismatch' }
Add-Type -Path "$PSScriptRoot\DisplaySetup.cs"
New-Item -ItemType Directory $root | Out-Null
try {
    Expand-Archive $zip "$root\package"
    foreach ($file in 'MttVDD.dll','MttVDD.cat') {
        if ((Get-AuthenticodeSignature "$root\package\$file").Status -ne 'Valid') { throw 'Invalid driver signature' }
    }
    Copy-Item "$PSScriptRoot\control.ps1" $root
    Copy-Item "$root\package\vdd_settings.xml" "$root\defaults.xml"
    Copy-Item "$root\defaults.xml" "$root\vdd_settings.xml"
    if (!(Test-Path $key)) { New-Item $key -Force | Out-Null }
    New-ItemProperty $key VDDPATH -Value $root -PropertyType String -Force | Out-Null
    # 先让 Windows 正常确认发布者，取消安装时不创建设备。
    & $tool /add-driver "$root\package\MttVDD.inf"
    if ($LASTEXITCODE) { throw 'Driver installation cancelled or failed' }
    [DisplaySetup]::Register()
    $adapter=@(Find-Adapter)
    if ($adapter.Count -ne 1) { throw 'Unexpected display count' }
    $id=$adapter[0].InstanceId
    & $tool /add-driver "$root\package\MttVDD.inf" /install
    if ($LASTEXITCODE) { throw 'Driver binding failed' }
    & $tool /disable-device $id
    if ($LASTEXITCODE) { throw 'Cannot park display' }
    Set-Content "$root\device.txt" $id -Encoding Ascii
} catch {
    if ($id) { & $tool /remove-device $id }
    if ((Get-ItemProperty $key -ErrorAction SilentlyContinue).VDDPATH -eq $root) { Remove-ItemProperty $key VDDPATH }
    foreach ($file in 'control.ps1','defaults.xml','vdd_settings.xml') {
        if (Test-Path "$root\$file") { Remove-Item -LiteralPath "$root\$file" }
    }
    throw
} finally {
    if (Test-Path "$root\package") { Remove-Item -LiteralPath "$root\package" -Recurse -Force }
    if (!(Get-ChildItem -Force $root)) { Remove-Item -LiteralPath $root }
}
