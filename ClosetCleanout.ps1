Add-Type -AssemblyName System.Windows.Forms, System.Drawing, Microsoft.VisualBasic
[System.Windows.Forms.Application]::EnableVisualStyles()

$script:files = New-Object System.Collections.ArrayList
$script:busy = $false
$script:stop = $false
$script:dupes = $null
$script:all = New-Object System.Collections.ArrayList
$script:searching = $false
$skip = @('AppData','Windows','Program Files','Program Files (x86)','ProgramData','$Recycle.Bin','System Volume Information','Recovery')

$types = @{
  'Videos'     = '.mp4 .mkv .mov .avi .wmv .webm .m4v'
  'Photos'     = '.jpg .jpeg .png .gif .heic .bmp .tif .tiff .raw .cr2 .nef'
  'Music'      = '.mp3 .wav .flac .m4a .aac .ogg'
  'Installers' = '.exe .msi .iso .msix'
  'Zip files'  = '.zip .rar .7z .tar .gz'
  'Documents'  = '.pdf .doc .docx .xls .xlsx .ppt .pptx .txt'
}
$lookup = @{}
foreach ($k in $types.Keys) { foreach ($e in $types[$k].Split(' ')) { $lookup[$e] = $k } }

function Format-Size($b) {
  if ($b -ge 1GB) { '{0:N1} GB' -f ($b / 1GB) } elseif ($b -ge 1MB) { '{0:N0} MB' -f ($b / 1MB) } else { '{0:N0} KB' -f ($b / 1KB) }
}

$form = New-Object System.Windows.Forms.Form
$form.Text = 'Closet Cleanout'
$form.Size = '1100,650'
$form.StartPosition = 'CenterScreen'

function New-Button($text, $x, $width) {
  $b = New-Object System.Windows.Forms.Button
  $b.Text = $text
  $b.Location = "$x,10"
  $b.Size = "$width,30"
  $form.Controls.Add($b)
  $b
}
$btnScan   = New-Button 'Scan my files' 10 110
$btnPick   = New-Button 'Scan a folder...' 125 110
$btnOpen   = New-Button 'Show in folder' 240 110
$btnDelete = New-Button 'Move ticked to Recycle Bin' 355 180

$filter = New-Object System.Windows.Forms.ComboBox
$filter.DropDownStyle = 'DropDownList'
$filter.Location = '545,14'
$filter.Width = 200
[void]$filter.Items.AddRange(@('Biggest files','Probably safe to delete','Duplicates','In Downloads','Not changed in 1 year','Videos','Photos','Music','Installers','Zip files','Documents','Other'))
$filter.SelectedIndex = 0
$form.Controls.Add($filter)

$search = New-Object System.Windows.Forms.TextBox
$search.Location = '760,15'
$search.Width = 220
$form.Controls.Add($search)
$btnSearch = New-Button 'Find by name' 990 85
$form.AcceptButton = $btnSearch   # pressing Enter searches

$summary = New-Object System.Windows.Forms.TextBox
$summary.Multiline = $true
$summary.ReadOnly = $true
$summary.ScrollBars = 'Vertical'
$summary.Font = New-Object System.Drawing.Font('Consolas', 10)
$summary.Location = '10,50'
$summary.Size = '1065,160'
$summary.Anchor = 'Top,Left,Right'
$summary.Text = 'Click "Scan my files" to start.'
$form.Controls.Add($summary)

$list = New-Object System.Windows.Forms.ListView
$list.View = 'Details'
$list.CheckBoxes = $true
$list.FullRowSelect = $true
$list.Location = '10,220'
$list.Size = '1065,355'
$list.Anchor = 'Top,Bottom,Left,Right'
[void]$list.Columns.Add('File', 250)
[void]$list.Columns.Add('Size', 80)
[void]$list.Columns.Add('Why / copy of', 260)
[void]$list.Columns.Add('Last changed', 100)
[void]$list.Columns.Add('Folder', 350)
$form.Controls.Add($list)

$status = New-Object System.Windows.Forms.Label
$status.Location = '10,585'
$status.Size = '1065,20'
$status.Anchor = 'Bottom,Left,Right'
$form.Controls.Add($status)

function Set-Busy($on) {
  $script:busy = $on
  foreach ($c in @($btnScan, $btnPick, $btnOpen, $btnDelete, $filter, $search, $btnSearch)) { $c.Enabled = -not $on }
}

# true if the file sits inside a game or code project
$script:projects = @{}
function Test-InProject($path) {
  $dir = Split-Path $path
  while ($dir -and $dir -ne $env:USERPROFILE) {
    if (-not $script:projects.ContainsKey($dir)) {
      $hit = $false
      foreach ($mark in @('.git','.svn','.plastic','*.uproject','*.sln','*.csproj','project.godot','ProjectSettings','package.json')) {
        if (Test-Path -Path (Join-Path ([System.Management.Automation.WildcardPattern]::Escape($dir)) $mark)) { $hit = $true; break }
      }
      $script:projects[$dir] = $hit
    }
    if ($script:projects[$dir]) { return $true }
    $dir = Split-Path $dir
  }
  $false
}

function Get-SafeReason($f) {
  if (Test-InProject $f.Path) { return '' }
  if ($f.Path -notlike (Join-Path $env:USERPROFILE 'Downloads\*')) { return '' }
  # downloads often keep the website's old date, so use whichever date is newer
  $date = $f.Changed
  if ($f.Created -gt $date) { $date = $f.Created }
  $days = [int]((Get-Date) - $date).TotalDays
  $ext = [System.IO.Path]::GetExtension($f.Name).ToLower()
  if ($f.Type -eq 'Installers' -and $days -ge 90) { return "Installer or program, $days days old" }
  if (@('.zip','.rar','.7z') -contains $ext) {
    $folder = Join-Path (Split-Path $f.Path) ([System.IO.Path]::GetFileNameWithoutExtension($f.Name))
    if (Test-Path -LiteralPath $folder -PathType Container) { return 'Looks already unzipped' }
  }
  if (@('.crdownload','.part','.tmp') -contains $ext -and $days -ge 7) { return 'Unfinished or temporary download' }
  ''
}

function Find-Duplicates {
  Set-Busy $true
  $script:dupes = New-Object System.Collections.ArrayList
  # only files with the exact same size can be identical, so only those get read
  $same = @($script:files | Where-Object { -not (Test-InProject $_.Path) } | Group-Object Size | Where-Object { $_.Count -gt 1 })
  $total = ($same | Measure-Object Count -Sum).Sum
  $done = 0
  foreach ($group in $same) {
    $hashed = foreach ($f in $group.Group) {
      if ($script:stop) { return }
      $done++
      $status.Text = "Comparing file $done of $total (big files take a while): $($f.Name)"
      [System.Windows.Forms.Application]::DoEvents()
      $h = (Get-FileHash -LiteralPath $f.Path -ErrorAction SilentlyContinue).Hash
      if ($h) { [pscustomobject]@{ Hash = $h; File = $f } }
    }
    foreach ($match in @($hashed | Group-Object Hash | Where-Object { $_.Count -gt 1 })) {
      # keep the copy that is outside Downloads and has the shortest path
      $sorted = @($match.Group.File | Sort-Object @{ Expression = { $_.Path -like '*\Downloads\*' } }, @{ Expression = { $_.Path.Length } })
      foreach ($extra in ($sorted | Select-Object -Skip 1)) {
        $extra.Keep = $sorted[0].Path
        [void]$script:dupes.Add($extra)
      }
    }
  }
  Set-Busy $false
}

function Show-Rows($shown) {
  $list.BeginUpdate()
  $list.Items.Clear()
  foreach ($f in $shown) {
    $item = New-Object System.Windows.Forms.ListViewItem($f.Name)
    [void]$item.SubItems.Add((Format-Size $f.Size))
    $why = $f.Safe
    if ($filter.SelectedItem -eq 'Duplicates' -and -not $script:searching) { $why = $f.Keep }
    [void]$item.SubItems.Add([string]$why)
    [void]$item.SubItems.Add($f.Changed.ToString('yyyy-MM-dd'))
    [void]$item.SubItems.Add((Split-Path $f.Path))
    $item.Tag = $f
    [void]$list.Items.Add($item)
  }
  $list.EndUpdate()
}

function Search-Files {
  $words = @($search.Text.Trim() -split '\s+' | Where-Object { $_ })
  if (-not $words.Count) { Update-List; return }
  if (-not $script:all.Count) { $status.Text = 'Scan first, then search.'; return }
  $script:searching = $true
  $found = New-Object System.Collections.ArrayList
  foreach ($x in $script:all) {
    $hit = $true
    foreach ($w in $words) {
      if ($x.Name.IndexOf($w, [System.StringComparison]::OrdinalIgnoreCase) -lt 0) { $hit = $false; break }
    }
    if ($hit -and [System.IO.File]::Exists($x.FullName)) {
      [void]$found.Add([pscustomobject]@{ Name = $x.Name; Path = $x.FullName; Size = $x.Length; Changed = $x.LastWriteTime; Safe = ''; Keep = '' })
      if ($found.Count -ge 500) { break }
    }
  }
  Show-Rows @($found | Sort-Object Changed -Descending)
  $status.Text = "Found $($found.Count) files matching '$($search.Text.Trim())' (newest first, 500 at most). Click one, then Show in folder."
}

function Update-List {
  $script:searching = $false
  $old = (Get-Date).AddYears(-1)
  $downloads = Join-Path $env:USERPROFILE 'Downloads\*'
  $choice = $filter.SelectedItem
  if ($choice -eq 'Duplicates' -and $script:files.Count) {
    if ($null -eq $script:dupes) { Find-Duplicates }
    if ($script:stop) { return }
  }
  $shown = $script:files | Where-Object {
    switch ($choice) {
      'Biggest files'         { $true }
      'Probably safe to delete' { $_.Safe }
      'Duplicates'            { $_.Keep -and $script:dupes.Contains($_) -and (Test-Path -LiteralPath $_.Keep) }
      'In Downloads'          { $_.Path -like $downloads }
      'Not changed in 1 year' { $_.Changed -lt $old }
      default                 { $_.Type -eq $choice }
    }
  } | Sort-Object Size -Descending | Select-Object -First 500

  Show-Rows $shown
  $status.Text = "Showing $($list.Items.Count) files (1 MB and up, 500 at most). Tick the ones you want gone."
  if ($choice -eq 'Duplicates') { $status.Text = "$($list.Items.Count) extra copies. The column shows the copy being kept. Leave game and program files alone." }
}

function Update-Summary {
  $total = ($script:files | Measure-Object Size -Sum).Sum
  $drive = New-Object System.IO.DriveInfo([System.IO.Path]::GetPathRoot($script:root))
  $lines = @(
    "Drive $($drive.Name)  $(Format-Size ($drive.TotalSize - $drive.TotalFreeSpace)) used, $(Format-Size $drive.TotalFreeSpace) free",
    "Scanned $($script:root): $($script:count) files, $(Format-Size $script:bytes)",
    "Files 1 MB and up, by type ($(Format-Size $total)):"
  )
  $script:files | Group-Object Type | ForEach-Object {
    [pscustomobject]@{ Name = $_.Name; Size = ($_.Group | Measure-Object Size -Sum).Sum; Count = $_.Count }
  } | Sort-Object Size -Descending | ForEach-Object {
    $lines += '   {0,-12} {1,10}   {2} files' -f $_.Name, (Format-Size $_.Size), $_.Count
  }
  $safe = @($script:files | Where-Object { $_.Safe })
  $safeSize = ($safe | Measure-Object Size -Sum).Sum
  $lines = @($lines[0], "Probably safe to delete: $($safe.Count) files, $(Format-Size $safeSize)") + @($lines | Select-Object -Skip 1)
  $summary.Text = $lines -join "`r`n"
}

function Start-Scan($root) {
  $full = [System.IO.Path]::GetFullPath($root)
  if ($full.Split('\') | Where-Object { $skip -contains $_ }) {
    [void][System.Windows.Forms.MessageBox]::Show('That is a system or app folder. Pick a different one.')
    return
  }
  Set-Busy $true
  $script:root = $full
  $script:files.Clear()
  $script:all.Clear()
  $search.Text = ''
  $script:dupes = $null
  $script:projects = @{}
  $list.Items.Clear()
  $script:count = 0
  $script:bytes = 0
  $folders = New-Object System.Collections.Stack
  $folders.Push((New-Object System.IO.DirectoryInfo($full)))
  $timer = [System.Diagnostics.Stopwatch]::StartNew()

  while ($folders.Count -gt 0 -and -not $script:stop) {
    $dir = $folders.Pop()
    try {
      foreach ($x in $dir.EnumerateFileSystemInfos()) {
        $attr = [int]$x.Attributes
        if ($x -is [System.IO.DirectoryInfo]) {
          $isLink = ($attr -band 0x400) -and ((Get-Item -LiteralPath $x.FullName -Force).LinkType)
          if (-not $isLink -and $skip -notcontains $x.Name) { $folders.Push($x) }
        }
        # skip system files and online-only cloud files (they use no disk space)
        elseif (-not ($attr -band 0x4) -and -not ($attr -band 0x1000) -and -not ($attr -band 0x400000)) {
          $script:count++
          [void]$script:all.Add($x)
          $script:bytes += $x.Length
          if ($x.Length -ge 1MB) {
            $type = $lookup[$x.Extension.ToLower()]
            if (-not $type) { $type = 'Other' }
            [void]$script:files.Add([pscustomobject]@{ Name = $x.Name; Path = $x.FullName; Size = $x.Length; Changed = $x.LastWriteTime; Created = $x.CreationTime; Type = $type; Safe = ''; Keep = '' })
          }
        }
        if ($timer.ElapsedMilliseconds -gt 200) {
          $status.Text = "Scanning... $($script:count) files  -  $($dir.FullName)"
          [System.Windows.Forms.Application]::DoEvents()
          $timer.Restart()
        }
      }
    } catch { }  # folders Windows won't let us open
  }

  if (-not $script:stop) {
    foreach ($f in $script:files) { $f.Safe = Get-SafeReason $f }
    Update-Summary; Update-List
  }
  Set-Busy $false
}

$btnScan.Add_Click({ Start-Scan $env:USERPROFILE })
$btnPick.Add_Click({
  $d = New-Object System.Windows.Forms.FolderBrowserDialog
  if ($d.ShowDialog() -eq 'OK') { Start-Scan $d.SelectedPath }
})
$filter.Add_SelectedIndexChanged({ $search.Text = ''; Update-List })
$btnSearch.Add_Click({ Search-Files })
$btnOpen.Add_Click({
  if ($list.SelectedItems.Count) {
    Start-Process explorer.exe "/select,`"$($list.SelectedItems[0].Tag.Path)`""
  }
})
$list.Add_ItemChecked({
  $sum = 0
  foreach ($i in $list.CheckedItems) { $sum += $i.Tag.Size }
  $status.Text = "Ticked: $($list.CheckedItems.Count) files, $(Format-Size $sum)"
})

$btnDelete.Add_Click({
  $picked = @($list.CheckedItems | ForEach-Object { $_.Tag })
  if (-not $picked.Count) { return }
  $size = Format-Size (($picked | Measure-Object Size -Sum).Sum)
  $msg = "Move $($picked.Count) files ($size) to the Recycle Bin?`r`n`r`nFiles in OneDrive are also removed from your cloud and other devices."
  if ([System.Windows.Forms.MessageBox]::Show($msg, 'Are you sure?', 'YesNo', 'Warning', 'Button2') -ne 'Yes') { return }
  Set-Busy $true
  $failed = 0
  foreach ($f in $picked) {
    try {
      # for duplicates, check again that the kept copy exists and still matches
      if ($filter.SelectedItem -eq 'Duplicates' -and -not $script:searching) {
        $a = (Get-FileHash -LiteralPath $f.Path -ErrorAction Stop).Hash
        $b = (Get-FileHash -LiteralPath $f.Keep -ErrorAction Stop).Hash
        if ($a -ne $b) { throw 'No longer a duplicate' }
      }
      # AllDialogs lets Windows warn you if a file is too big for the Recycle Bin
      [Microsoft.VisualBasic.FileIO.FileSystem]::DeleteFile($f.Path, 'AllDialogs', 'SendToRecycleBin', 'ThrowException')
      $gone = @($script:files | Where-Object { $_.Path -eq $f.Path })
      foreach ($g in $gone) { $script:files.Remove($g) }
    } catch { $failed++ }
  }
  Update-Summary
  if ($script:searching) { Search-Files } else { Update-List }
  Set-Busy $false
  $status.Text = "Done. $($picked.Count - $failed) moved, $failed skipped. Empty the Recycle Bin to get the space back."
})

$form.Add_FormClosing({ $script:stop = $true })
[void]$form.ShowDialog()
