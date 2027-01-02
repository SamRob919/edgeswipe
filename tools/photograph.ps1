# Opens TQ Shelf, visits its pages, puts some things on the shelf and saves a picture of each.
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Windows.Forms, System.Drawing, UIAutomationClient, UIAutomationTypes
New-Item -ItemType Directory photos -Force | Out-Null
$auto = [System.Windows.Automation.AutomationElement]
function Photo($name) {
    Start-Sleep -Milliseconds 1800
    $b = [System.Windows.Forms.Screen]::PrimaryScreen.Bounds
    $i = New-Object System.Drawing.Bitmap $b.Width, $b.Height
    $g = [System.Drawing.Graphics]::FromImage($i)
    $g.CopyFromScreen($b.Location, [System.Drawing.Point]::Empty, $b.Size)
    $i.Save("$pwd\photos\$name.png")
    $g.Dispose(); $i.Dispose()
}
function Window($title) {
    $c = New-Object System.Windows.Automation.PropertyCondition($auto::NameProperty, $title)
    for ($n = 0; $n -lt 40; $n++) {
        $w = $auto::RootElement.FindFirst('Children', $c)
        if ($w) { return $w }
        Start-Sleep 1
    }
    Photo "$title - did not open"
    Get-WinEvent -FilterHashtable @{ LogName = 'Application'; Level = 2 } -MaxEvents 5 -ErrorAction SilentlyContinue | Format-List TimeCreated, ProviderName, Message
    throw "$title did not open"
}
function Press($window, $name) {
    $c = New-Object System.Windows.Automation.PropertyCondition($auto::NameProperty, $name)
    $e = $window.FindFirst('Descendants', $c)
    if (-not $e) { Write-Warning "$name not found"; return }
    $p = $null
    if ($e.TryGetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern, [ref]$p)) { $p.Invoke(); return }
    $r = $e.Current.BoundingRectangle
    [System.Windows.Forms.Cursor]::Position = New-Object System.Drawing.Point ([int]($r.X + $r.Width / 2)), ([int]($r.Y + $r.Height / 2))
    $m = Add-Type -PassThru -Name Mouse -Namespace Win -MemberDefinition '[DllImport("user32.dll")] public static extern void mouse_event(uint f, uint x, uint y, uint d, System.UIntPtr e);'
    $m::mouse_event(2, 0, 0, 0, [UIntPtr]::Zero); $m::mouse_event(4, 0, 0, 0, [UIntPtr]::Zero)
}

$p = Start-Process release\TQShelf.exe -PassThru
$w = Window 'TQ Shelf'
foreach ($page in 'Home', 'Converting', 'Settings', 'About') { Press $w $page; Photo "TQ Shelf - $page" }

# Some things to put on the shelf: the test pictures, a text file and a folder.
$demo = "$pwd\demo"
New-Item -ItemType Directory $demo -Force | Out-Null
Copy-Item selftest\* $demo -Include *.png, *.jpg, *.pdf, *.zip
"Meeting notes for Monday" | Set-Content "$demo\Notes.txt"
New-Item -ItemType Directory "$demo\Team photos" -Force | Out-Null
[System.Windows.Forms.Cursor]::Position = New-Object System.Drawing.Point 700, 400
$files = Get-ChildItem $demo | Select-Object -First 7 | ForEach-Object { '"' + $_.FullName + '"' }
Start-Process release\TQShelf.exe -ArgumentList (@('/add') + $files) -Wait
Start-Sleep 3
"--- after /add"
Get-Process TQShelf -ErrorAction SilentlyContinue | Format-Table Id, MainWindowTitle, StartTime
"incoming exists: " + (Test-Path "$env:LOCALAPPDATA\TQShelf\incoming.txt")
Get-Content "$env:LOCALAPPDATA\TQShelf\shelf.txt" -ErrorAction SilentlyContinue
$all = $auto::RootElement.FindAll('Children', [System.Windows.Automation.Condition]::TrueCondition)
foreach ($x in $all) { "window: " + $x.Current.Name + " | " + $x.Current.BoundingRectangle }
Get-WinEvent -FilterHashtable @{ LogName = 'Application'; Level = 2 } -MaxEvents 3 -ErrorAction SilentlyContinue | Format-List TimeCreated, ProviderName, Message
Photo 'TQ Shelf - shelf'
# The wheel, as "Send to > Convert with TQ Shelf" opens it, for a picture and for a video.
[System.Windows.Forms.Cursor]::Position = New-Object System.Drawing.Point 512, 384
Start-Process release\TQShelf.exe -ArgumentList '/convert', ('"' + (Resolve-Path 'selftest\Wide picture.jpg') + '"') -Wait
Photo 'TQ Shelf - wheel for a picture'
$m = Add-Type -PassThru -Name Mouse2 -Namespace Win -MemberDefinition '[DllImport("user32.dll")] public static extern void mouse_event(uint f, int x, int y, uint d, System.UIntPtr e);'
[System.Windows.Forms.Cursor]::Position = New-Object System.Drawing.Point 512, 280
$m::mouse_event(1, 1, 0, 0, [UIntPtr]::Zero)
Photo 'TQ Shelf - wheel hover'
[System.Windows.Forms.SendKeys]::SendWait('{ESC}')
Start-Sleep 1
Start-Process release\TQShelf.exe -ArgumentList '/convert', ('"' + (Resolve-Path 'selftest\Test clip.mov') + '"') -Wait
Photo 'TQ Shelf - wheel for a video'
Get-Content "$env:LOCALAPPDATA\TQShelf\problems.txt" -ErrorAction SilentlyContinue
Stop-Process -Id $p.Id -Force -ErrorAction SilentlyContinue
