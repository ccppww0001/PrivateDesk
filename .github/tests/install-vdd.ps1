# Only confirm this verified package on disposable hosted runners.
if ($env:GITHUB_ACTIONS -ne "true") { throw "Disposable runner required" }
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName UIAutomationClient,UIAutomationTypes
$p=Start-Process powershell.exe -ArgumentList "-NoProfile -File res\vdd\install.ps1" -PassThru -NoNewWindow
$null=$p.Handle
for($i=0;$i -lt 25 -and !$p.HasExited;$i++){
 Start-Sleep 1
 $wins=[Windows.Automation.AutomationElement]::RootElement.FindAll([Windows.Automation.TreeScope]::Children,[Windows.Automation.Condition]::TrueCondition)
 foreach($win in $wins){
 if($win.Current.Name -notmatch 'Windows Security|Device Software'){continue}
 $items=$win.FindAll([Windows.Automation.TreeScope]::Descendants,[Windows.Automation.Condition]::TrueCondition)
 $names=@($items | ForEach-Object {$_.Current.Name})
 if($i -in 3,10){$names | Where-Object {$_ -match 'SignPath|Install|trust|driver|display'} }
 if(($names -join ' ') -notmatch 'SignPath Foundation'){continue}
 foreach($item in $items){
 if($item.Current.Name -like '*Always trust*'){
 $toggle=$item.GetCurrentPattern([Windows.Automation.TogglePattern]::Pattern)
 if($toggle.Current.ToggleState -eq 'On'){$toggle.Toggle()}
 }
 }
 foreach($item in $items){
 if($item.Current.Name -match '^&?Install$'){
 'Confirm one installation for SignPath Foundation'
 $rect=$item.Current.BoundingRectangle
 if($rect.Width -le 0 -or $rect.Width -gt 300){throw 'missing install button'}
 Add-Type -Name Pointer -Namespace LabUI -MemberDefinition '[DllImport("user32.dll")] public static extern void mouse_event(int flags,int x,int y,int data,int extra);'
 [Windows.Forms.Cursor]::Position=New-Object Drawing.Point ([int]($rect.X+$rect.Width/2)),([int]($rect.Y+$rect.Height/2))
 [LabUI.Pointer]::mouse_event(6,0,0,0,0)
 break
 }
 }
 }
}
if (!$p.WaitForExit(60000) -or $p.ExitCode -ne 0) { throw "Driver setup failed" }
