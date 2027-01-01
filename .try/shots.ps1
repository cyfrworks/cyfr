Add-Type -AssemblyName System.Windows.Forms, System.Drawing
New-Item -ItemType Directory shots -Force | Out-Null
for ($i = 0; $i -lt 90; $i++) {
  $b = [Windows.Forms.SystemInformation]::VirtualScreen
  $p = [Drawing.Bitmap]::new($b.Width, $b.Height); $g = [Drawing.Graphics]::FromImage($p)
  try { $g.CopyFromScreen($b.Location, [Drawing.Point]::Empty, $b.Size); $p.Save("$PWD\shots\{0:d3}.png" -f $i) } catch {}
  Start-Sleep -Milliseconds 700
}
