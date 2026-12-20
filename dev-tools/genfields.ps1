param($s, $w)
$utf = New-Object Text.UTF8Encoding($false); $ErrorActionPreference = 'Stop'
$rows = Get-Content "$s\dcsdata.txt" -Encoding UTF8 | ForEach-Object { , ($_.Split('|')) }
[Net.ServicePointManager]::SecurityProtocol = 'Tls12'; $wc = New-Object Net.WebClient; $wc.Encoding = [Text.Encoding]::UTF8
$ci = [Globalization.CultureInfo]::InvariantCulture
function Num($x) { [double]::Parse($x, $ci) }
# A localizer stands at the far end of its runway, and ILS receivers tune 108 to 112 MHz.
function Test-Beam($b, $side, $x, $z) { $h = [int]($side -replace "\D", "") * [math]::PI / 18; $mhz = (Num $b[5]) / 1e6; $along = ((Num $b[7]) - $x) * [math]::Cos($h) + ((Num $b[8]) - $z) * [math]::Sin($h); $script:last = "$([int]$along) m, $mhz MHz"; $along -gt 300 -and $mhz -ge 108 -and $mhz -lt 112 }
$maps = [ordered]@{Caucasus = 'caucasus'; Syria = 'syria'; PersianGulf = 'persiangulf'; MarianaIslands = 'marianaislands'; Kola = 'kola' }
$cs = New-Object Text.StringBuilder
[void]$cs.Append("// Generated. Tower frequencies and beacons: the files DCS ships with each map. Positions and runways: pydcs (github.com/pydcs/dcs), exported from DCS.`n// Each line: map x, map z, then the rest of its JSON object.`nstatic class Airfields`n{`n    public static string[] For(string theatre)`n    {`n        switch (theatre)`n        {`n")
$dis = 0; $same = 0; $notes = @()
foreach ($map in $maps.Keys) {
  $py = $wc.DownloadString("https://raw.githubusercontent.com/pydcs/dcs/master/dcs/terrain/$($maps[$map])/airports.py")
  $lines = @(); $radioOf = @{}; $beaconOf = @{}; $nav = @()
  foreach ($x in $rows) {
    if ($x[0] -ne $map) { continue }
    if ($x[1] -eq 'R') { $radioOf[($x[2] -replace '_\d+$', '')] = $x }
    else { $beaconOf[$x[2]] = $x; if ($x[3] -match '^(TACAN|VORTAC|VOR|VOR_DME)$') { $nav += , $x } }
  }
  $cnt = @{ils = 0; tac = 0; vor = 0; atc = 0; ndb = 0 }
  foreach ($cls in [regex]::Matches($py, '(?ms)^class (\w+)\(Airport\):\n(.*?)(?=^class |^ALL_|\z)')) {
    $txt = $cls.Groups[2].Value
    $id = [regex]::Match($txt, '(?m)^    id = (\d+)').Groups[1].Value
    $name = [regex]::Match($txt, '(?m)^    name = [''"](.+?)[''"]\s*$').Groups[1].Value
    $pos = [regex]::Match($txt, '__init__\(mapping\.Point\((-?[\d.]+), (-?[\d.]+)')
    $px = Num $pos.Groups[1].Value; $pz = Num $pos.Groups[2].Value
    $rw = @(); $ils = @(); $ndb = @(); $linked = @()
    foreach ($ap in [regex]::Matches($txt, "RunwayApproach\(name='(\w+)', heading=(\d+), beacons=\[(.*?)\]\)")) {
      $side = $ap.Groups[1].Value; $rw += $side
      foreach ($bid in [regex]::Matches($ap.Groups[3].Value, "id='([^']+)'")) {
        $bc = $beaconOf[$bid.Groups[1].Value]
        if (-not $bc) { continue }
        $linked += $bc[2]
        if ($bc[3] -eq 'ILS_LOCALIZER') {
          $turned = [math]::Abs((((Num $bc[9]) - [int]($side -replace '\D', '') * 10 + 1260) % 360) - 180) -ge 155; $good = Test-Beam $bc $side $px $pz; if (-not $good -and -not ($turned -and (Num $bc[5]) -lt 112e6)) { $notes += "$map $name DROPPED linked $side $($bc[4]) $last"; continue }
          $ils += "$side on $(((Num $bc[5])/1e6).ToString('0.00',$ci))"
          $diff = [math]::Abs((((Num $bc[9]) - [int]($side -replace '\D', '') * 10 + 1260) % 360) - 180)
          if ($diff -lt 155) { $notes += "$map $name ILS $side beacon dir $($bc[9]) off $([int]$diff)" }
        }
        elseif ($bc[3] -match 'HOMER') { $ndb += "$(((Num $bc[5])/1e3).ToString('0.#',$ci)) $($bc[4])" }
      }
    }
    if (-not $rw.Count) { continue }
    foreach ($bc in $beaconOf.Values) { # beams without a runway in pydcs: match by direction, leave out L/R
      if ($bc[3] -ne 'ILS_LOCALIZER' -or $bc[2] -notlike "airfield$($id)_*" -or $linked -contains $bc[2]) { continue }
      $course = ((Num $bc[9]) + 540) % 360
      $hit = @($rw | ForEach-Object { $_ -replace '\D', '' } | Select-Object -Unique | Where-Object { [math]::Abs((([int]$_ * 10 - $course + 900) % 360) - 180) -le 18 })
      if ($hit.Count -eq 1 -and -not (Test-Beam $bc $hit[0] $px $pz)) { $notes += "$map $name DROPPED matched $($hit[0]) $($bc[4]) $last" } elseif ($hit.Count -eq 1) { $ils += "$($hit[0]) on $(((Num $bc[5])/1e6).ToString('0.00',$ci)) $($bc[4])"; $notes += "$map $name matched $($ils[-1])" } else { $notes += "$map $name UNMATCHED $($bc[4]) course $course runways $rw" }
    }
    $o = @("`"n`":`"$($name -replace '_',' ')`"", "`"rw`":`"$(($rw|Sort-Object -Unique) -join ', ')`"")
    $m = [regex]::Match($txt, 'vhf_low_hz=(\d+), vhf_high_hz=(\d+), uhf_hz=(\d+)'); $theirs = @()
    if ($m.Success) { $theirs = @(3, 2, 1 | ForEach-Object { ([double]$m.Groups[$_].Value / 1e6).ToString('0.000', $ci) }) }
    $rd = $radioOf["airfield$id"]; $f = $theirs
    if ($rd) {
      $f = @($rd[3], $rd[4], $rd[5])
      if ($theirs.Count) { if ("$theirs" -eq "$f") { $same++ } else { $dis++; $notes += "$map $name radio dcs $f pydcs $theirs" } }
    }
    $f = @($f | Where-Object { $_ }); if ($f.Count) { $cnt.atc++; $o += "`"atc`":`"$($f -join ', ')`"" }
    $tac = @(); $vor = @()
    foreach ($v in $nav) {
      $d = [math]::Sqrt([math]::Pow((Num $v[7]) - $px, 2) + [math]::Pow((Num $v[8]) - $pz, 2))
      if ($d -gt 6000 -or ($v[2] -like 'airfield*' -and $v[2] -notlike "airfield$($id)_*")) { continue }
      if ($v[3] -match 'TAC') { $tac += "$($v[6])X $($v[4])" }
      if ($v[3] -match 'VOR') { $vor += "$(((Num $v[5])/1e6).ToString('0.00',$ci)) $($v[4])" }
    }
    if ($tac.Count) { $cnt.tac++; $o += "`"tac`":`"$($tac -join ', ')`"" }
    if ($vor.Count) { $cnt.vor++; $o += "`"vor`":`"$(($vor|Select-Object -Unique) -join ', ')`"" }
    if ($ils.Count) { $cnt.ils++; $o += "`"ils`":`"$(($ils|Select-Object -Unique) -join ', ')`"" }
    if ($ndb.Count) { $cnt.ndb++; $o += "`"ndb`":`"$(($ndb|Select-Object -Unique) -join ', ')`"" }
    $pt = [regex]::Match($txt, "(?m)^    tacan = (.+)$").Groups[1].Value.Trim()
    if ($pt -and $pt -ne 'None') { $notes += "$map $name tacan ours [$($tac -join ', ')] pydcs $pt" }
    $lines += "                `"$($px.ToString('0',$ci))|$($pz.ToString('0',$ci))|$(($o -join ',').Replace('\','\\').Replace('"','\"'))`""
  }
  "$map fields $($lines.Count) tower $($cnt.atc) tacan $($cnt.tac) vor $($cnt.vor) ils $($cnt.ils) ndb $($cnt.ndb)"
  [void]$cs.Append("            case `"$map`": return new[] {`n$($lines -join ",`n")`n            };`n")
}
[void]$cs.Append("            default: return new string[0];`n        }`n    }`n}`n")
[IO.File]::WriteAllText("$w\src\Airfields.cs", $cs.ToString(), $utf)
"radios agree: $same, differ: $dis"; $notes | Select-Object -First 45
Get-Content "$w\src\Airfields.cs" | Select-String 'Batumi|Incirlik|Akrotiri|Al Dhafra|Andersen|Kutaisi|Bodo' | ForEach-Object { $_.Line.Trim() }
