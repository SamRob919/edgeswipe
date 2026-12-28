# Opens each app, visits its pages and saves a picture of each. Fails if an app doesn't start.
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
    if ($e.TryGetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern, [ref]$p)) { $p.Select(); return }
    if ($e.TryGetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern, [ref]$p)) { $p.Invoke(); return }
    $r = $e.Current.BoundingRectangle
    [System.Windows.Forms.Cursor]::Position = New-Object System.Drawing.Point ([int]($r.X + $r.Width / 2)), ([int]($r.Y + $r.Height / 2))
    $m = Add-Type -PassThru -Name Mouse -Namespace Win -MemberDefinition '[DllImport("user32.dll")] public static extern void mouse_event(uint f, uint x, uint y, uint d, System.UIntPtr e);'
    $m::mouse_event(2, 0, 0, 0, [UIntPtr]::Zero); $m::mouse_event(4, 0, 0, 0, [UIntPtr]::Zero)
}

$p = Start-Process release\EdgeSwipe.exe -PassThru
$w = Window 'EdgeSwipe'
foreach ($page in 'Home', 'Gestures', 'Apps', 'Settings', 'About') { Press $w $page; Photo "EdgeSwipe - $page" }
Stop-Process -Id $p.Id -Force
