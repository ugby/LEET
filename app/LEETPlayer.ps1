param([string]$InitialFile)

# LEET Player: reproductor de video simple y liviano.
# Usa el mismo motor que el editor (LeetNative.ClipPlayer: imagen y sonido con FFmpeg), en calidad completa.

Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase

trap {
    [Windows.MessageBox]::Show("LEET Player no pudo arrancar:`n`n$($_.Exception.Message)", 'LEET Player', 'OK', 'Error') | Out-Null
    exit 1
}

Add-Type -Path (Join-Path $PSScriptRoot 'LeetNative.dll')
try { [LeetNative.Shell]::SetCurrentProcessExplicitAppUserModelID('LEET.Player') | Out-Null } catch {}

$ff = Join-Path $PSScriptRoot 'ffmpeg.exe'
if (-not (Test-Path -LiteralPath $ff)) { $c = Get-Command ffmpeg.exe -ErrorAction SilentlyContinue; if ($c) { $ff = $c.Source } }

$xaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="LEET Player" Width="1120" Height="680" MinWidth="480" MinHeight="300"
        Background="#000000" Foreground="#ECECF1" FontFamily="Segoe UI" FontSize="13"
        AllowDrop="True" WindowStartupLocation="CenterScreen" UseLayoutRounding="True">
  <Window.Resources>
    <FontFamily x:Key="Icons">Segoe MDL2 Assets</FontFamily>
    <FontFamily x:Key="Num">Bahnschrift, Segoe UI</FontFamily>
    <Style x:Key="Ctl" TargetType="Button">
      <Setter Property="Foreground" Value="#ECECF1"/>
      <Setter Property="FontFamily" Value="{StaticResource Icons}"/>
      <Setter Property="FontSize" Value="16"/>
      <Setter Property="Width" Value="40"/>
      <Setter Property="Height" Value="40"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Focusable" Value="False"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="Button">
            <Grid Background="Transparent">
              <Ellipse x:Name="hl" Fill="#FFFFFF" Opacity="0"/>
              <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/>
            </Grid>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="hl" Property="Opacity" Value="0.12"/></Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
    <Style x:Key="TextBtn" TargetType="Button">
      <Setter Property="Foreground" Value="#ECECF1"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Focusable" Value="False"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="Button">
            <Border x:Name="bd" Background="#33FFFFFF" CornerRadius="6" Padding="12,6">
              <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/>
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="bd" Property="Background" Value="#55FFFFFF"/></Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
    <Style x:Key="Fill" TargetType="RepeatButton">
      <Setter Property="Focusable" Value="False"/>
      <Setter Property="Template"><Setter.Value><ControlTemplate TargetType="RepeatButton">
        <Border Background="Transparent"><Border Height="4" CornerRadius="2" Background="#FF8A1F" VerticalAlignment="Center"/></Border>
      </ControlTemplate></Setter.Value></Setter>
    </Style>
    <Style x:Key="Empty" TargetType="RepeatButton">
      <Setter Property="Focusable" Value="False"/>
      <Setter Property="Template"><Setter.Value><ControlTemplate TargetType="RepeatButton"><Border Background="Transparent"/></ControlTemplate></Setter.Value></Setter>
    </Style>
    <Style TargetType="Slider">
      <Setter Property="Focusable" Value="False"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="IsMoveToPointEnabled" Value="True"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="Slider">
            <Grid Height="18" Background="Transparent">
              <Border Height="4" CornerRadius="2" Background="#55FFFFFF" VerticalAlignment="Center" Margin="6,0"/>
              <Track x:Name="PART_Track">
                <Track.DecreaseRepeatButton><RepeatButton Style="{StaticResource Fill}" Command="Slider.DecreaseLarge"/></Track.DecreaseRepeatButton>
                <Track.IncreaseRepeatButton><RepeatButton Style="{StaticResource Empty}" Command="Slider.IncreaseLarge"/></Track.IncreaseRepeatButton>
                <Track.Thumb><Thumb><Thumb.Template><ControlTemplate TargetType="Thumb"><Ellipse Width="12" Height="12" Fill="#FFFFFF"/></ControlTemplate></Thumb.Template></Thumb></Track.Thumb>
              </Track>
            </Grid>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
  </Window.Resources>

  <Grid x:Name="Root" Background="#000000">
    <Image x:Name="Frame" Stretch="Uniform" RenderOptions.BitmapScalingMode="Linear"/>
    <TextBlock x:Name="TxtCenter" Text="Arrastra un video aquí o pulsa el botón de abrir" Foreground="#8B8E99" FontSize="16"
               HorizontalAlignment="Center" VerticalAlignment="Center" TextAlignment="Center" TextWrapping="Wrap" Margin="30" IsHitTestVisible="False"/>

    <!-- título (arriba) -->
    <Border x:Name="TopBar" VerticalAlignment="Top" Padding="16,12" IsHitTestVisible="False">
      <Border.Background>
        <LinearGradientBrush StartPoint="0,0" EndPoint="0,1"><GradientStop Color="#C0000000" Offset="0"/><GradientStop Color="#00000000" Offset="1"/></LinearGradientBrush>
      </Border.Background>
      <TextBlock x:Name="TxtTitle" FontSize="14" Foreground="#ECECF1" TextTrimming="CharacterEllipsis"/>
    </Border>

    <!-- controles (abajo) -->
    <Border x:Name="Bar" VerticalAlignment="Bottom" Padding="16,26,16,10">
      <Border.Background>
        <LinearGradientBrush StartPoint="0,0" EndPoint="0,1"><GradientStop Color="#00000000" Offset="0"/><GradientStop Color="#D0000000" Offset="1"/></LinearGradientBrush>
      </Border.Background>
      <StackPanel>
        <Slider x:Name="Seek" Minimum="0" Maximum="1"/>
        <DockPanel Margin="0,4,0,0">
          <Button x:Name="BtnPlay" Style="{StaticResource Ctl}" Content="&#xE768;" ToolTip="Reproducir / pausa (Espacio)" DockPanel.Dock="Left"/>
          <Button x:Name="BtnBack" Style="{StaticResource Ctl}" Content="&#xEB9E;" FontSize="14" ToolTip="Atrás 10 s (J / ←)" DockPanel.Dock="Left"/>
          <Button x:Name="BtnFwd" Style="{StaticResource Ctl}" Content="&#xEB9D;" FontSize="14" ToolTip="Adelante 10 s (L / →)" DockPanel.Dock="Left"/>
          <Button x:Name="BtnMute" Style="{StaticResource Ctl}" Content="&#xE767;" ToolTip="Silenciar (M)" DockPanel.Dock="Left" Margin="6,0,0,0"/>
          <Slider x:Name="Vol" Width="96" Minimum="0" Maximum="1" Value="1" VerticalAlignment="Center" DockPanel.Dock="Left"/>
          <TextBlock x:Name="TxtTime" Text="0:00 / 0:00" FontFamily="{StaticResource Num}" FontSize="14" VerticalAlignment="Center" Margin="14,0,0,0" DockPanel.Dock="Left"/>
          <Button x:Name="BtnFull" Style="{StaticResource Ctl}" Content="&#xE740;" ToolTip="Pantalla completa (F / doble clic)" DockPanel.Dock="Right"/>
          <Button x:Name="BtnOpen" Style="{StaticResource Ctl}" Content="&#xE8E5;" ToolTip="Abrir video (Ctrl+O)" DockPanel.Dock="Right"/>
          <Button x:Name="BtnEdit" Style="{StaticResource TextBtn}" DockPanel.Dock="Right" Margin="0,0,8,0" ToolTip="Abrir este clip en el editor LEET para recortarlo">
            <StackPanel Orientation="Horizontal">
              <TextBlock Text="&#xE8C6;" FontFamily="{StaticResource Icons}" FontSize="12" VerticalAlignment="Center" Margin="0,0,8,0"/>
              <TextBlock Text="Editar en LEET" FontSize="12"/>
            </StackPanel>
          </Button>
          <Border/>
        </DockPanel>
      </StackPanel>
    </Border>
  </Grid>
</Window>
'@

$win = [Windows.Markup.XamlReader]::Parse($xaml)
$ui = @{}
foreach ($n in 'Root','Frame','TxtCenter','TopBar','TxtTitle','Bar','Seek','BtnPlay','BtnBack','BtnFwd','BtnMute','Vol','TxtTime','BtnFull','BtnOpen','BtnEdit') { $ui[$n] = $win.FindName($n) }

$iconPath = Join-Path $PSScriptRoot 'leet.png'
if (Test-Path -LiteralPath $iconPath) {
    $ic = New-Object Windows.Media.Imaging.BitmapImage
    $ic.BeginInit(); $ic.UriSource = New-Object Uri($iconPath); $ic.CacheOption = 'OnLoad'; $ic.EndInit()
    $win.Icon = $ic
}
try {
    $win.Add_SourceInitialized({
        $h = (New-Object Windows.Interop.WindowInteropHelper($win)).Handle
        $on = 1; [LeetNative.Dwm]::DwmSetWindowAttribute($h, 20, [ref]$on, 4) | Out-Null
        $col = 0x00000000; [LeetNative.Dwm]::DwmSetWindowAttribute($h, 35, [ref]$col, 4) | Out-Null
    })
} catch {}

# ---- reproductor (calidad completa: hasta 1920 px y 120 FPS) ----
$player = New-Object LeetNative.ClipPlayer
$player.FfmpegPath = $ff
$player.MaxSize = 1920
$player.MaxFps = 120
$script:file = $null
$script:sync = $false
$script:lastSeek = [DateTime]::MinValue
$script:pendingSeek = $null
$script:lastMove = Get-Date
$script:full = $false
$script:prevState = $null

# volumen recordado entre usos
$regPath = 'HKCU:\Software\LEET\Player'
try { $v = (Get-ItemProperty -Path $regPath -Name Volume -ErrorAction Stop).Volume; $ui.Vol.Value = [double]::Parse($v, [Globalization.CultureInfo]::InvariantCulture) } catch {}
try { $m = (Get-ItemProperty -Path $regPath -Name Muted -ErrorAction Stop).Muted; $player.IsMuted = ($m -eq 1) } catch {}
$player.Volume = $ui.Vol.Value

function Format-T([double]$s) {
    if ($s -lt 0) { $s = 0 }
    $t = [TimeSpan]::FromSeconds([math]::Floor($s))
    if ($t.TotalHours -ge 1) { '{0}:{1:00}:{2:00}' -f [int][math]::Floor($t.TotalHours), $t.Minutes, $t.Seconds } else { '{0}:{1:00}' -f $t.Minutes, $t.Seconds }
}

function Set-PlayIcon { $ui.BtnPlay.Content = if ($player.IsPlaying) { [string][char]0xE769 } else { [string][char]0xE768 } }
function Set-MuteIcon {
    $ui.BtnMute.Content = if ($player.IsMuted -or $ui.Vol.Value -le 0.001) { [string][char]0xE74F } elseif ($ui.Vol.Value -lt 0.5) { [string][char]0xE993 } else { [string][char]0xE767 }
}

function Open-Video([string]$path) {
    if (-not $path -or -not (Test-Path -LiteralPath $path)) { return }
    $script:file = $path
    $ui.TxtTitle.Text = [IO.Path]::GetFileName($path)
    $win.Title = [IO.Path]::GetFileName($path) + ' — LEET Player'
    $ui.TxtCenter.Text = 'Cargando…'; $ui.TxtCenter.Visibility = 'Visible'
    $ui.Frame.Source = $null
    $player.Source = New-Object Uri($path)
}

function Switch-Play {
    if (-not $script:file -or $player.DurationSeconds -le 0) { return }
    if ($player.IsPlaying) { $player.Pause() } else { $player.Play() }
    Set-PlayIcon
}

function Move-By([double]$d) {
    if ($player.DurationSeconds -le 0) { return }
    $t = [math]::Max(0.0, [math]::Min($player.DurationSeconds, $player.Position.TotalSeconds + $d))
    $player.Position = [TimeSpan]::FromSeconds($t)
}

function Set-Volume([double]$v) {
    $v = [math]::Max(0.0, [math]::Min(1.0, $v))
    $ui.Vol.Value = $v
}

function Switch-Mute { $player.IsMuted = -not $player.IsMuted; Set-MuteIcon; Save-Prefs }

function Save-Prefs {
    try {
        if (-not (Test-Path $regPath)) { New-Item -Path $regPath -Force | Out-Null }
        Set-ItemProperty -Path $regPath -Name Volume -Value ($ui.Vol.Value.ToString([Globalization.CultureInfo]::InvariantCulture))
        Set-ItemProperty -Path $regPath -Name Muted -Value ([int]$player.IsMuted)
    } catch {}
}

function Switch-Full {
    if (-not $script:full) {
        $script:prevState = @{ Style = $win.WindowStyle; State = $win.WindowState; Resize = $win.ResizeMode }
        $win.WindowState = 'Normal'
        $win.WindowStyle = 'None'; $win.ResizeMode = 'NoResize'; $win.WindowState = 'Maximized'
        $script:full = $true
        $ui.BtnFull.Content = [string][char]0xE73F
    } else {
        $win.WindowStyle = $script:prevState.Style; $win.ResizeMode = $script:prevState.Resize; $win.WindowState = $script:prevState.State
        $script:full = $false
        $ui.BtnFull.Content = [string][char]0xE740
    }
    Show-Controls
}

function Show-Controls {
    $script:lastMove = Get-Date
    $ui.Bar.Visibility = 'Visible'; $ui.TopBar.Visibility = 'Visible'
    $win.Cursor = $null
}

# ---- eventos del reproductor ----
$player.Add_MediaOpened({
    $ui.Frame.Source = $player.Bitmap
    $ui.TxtCenter.Visibility = if ($player.HasVideo) { 'Collapsed' } else { 'Visible' }
    if (-not $player.HasVideo) { $ui.TxtCenter.Text = '♪  Solo audio' }
    $ui.Seek.Maximum = [math]::Max(0.001, $player.DurationSeconds)
    $player.Play()
    Set-PlayIcon
})
$player.Add_MediaFailed({
    $ui.TxtCenter.Text = "No se pudo abrir este archivo.`n" + [IO.Path]::GetFileName($script:file)
    $ui.TxtCenter.Visibility = 'Visible'
})
$player.Add_MediaEnded({ Set-PlayIcon; Show-Controls })

# ---- controles ----
$ui.BtnPlay.Add_Click({ Switch-Play })
$ui.BtnBack.Add_Click({ Move-By -10 })
$ui.BtnFwd.Add_Click({ Move-By 10 })
$ui.BtnMute.Add_Click({ Switch-Mute })
$ui.BtnFull.Add_Click({ Switch-Full })
$ui.BtnOpen.Add_Click({
    $dlg = New-Object Microsoft.Win32.OpenFileDialog
    $dlg.Filter = 'Videos|*.mp4;*.mkv;*.mov;*.webm;*.m4v;*.avi;*.ts;*.flv;*.wmv|Todos los archivos|*.*'
    if ($script:file) { $dlg.InitialDirectory = Split-Path -LiteralPath $script:file }
    if ($dlg.ShowDialog($win)) { Open-Video $dlg.FileName }
})
$ui.BtnEdit.Add_Click({
    if (-not $script:file) { return }
    $player.Pause(); Set-PlayIcon
    $exe = Join-Path $PSScriptRoot 'LEET.exe'
    if (Test-Path -LiteralPath $exe) { Start-Process $exe -ArgumentList "`"$($script:file)`"" }
})
$ui.Vol.Add_ValueChanged({ $player.Volume = $ui.Vol.Value; if ($ui.Vol.Value -gt 0.001 -and $player.IsMuted) { $player.IsMuted = $false }; Set-MuteIcon })
$ui.Vol.Add_PreviewMouseUp({ Save-Prefs })

# barra de tiempo: mueve el video mientras arrastras (como mucho cada 60 ms)
$ui.Seek.Add_ValueChanged({
    if ($script:sync -or $player.DurationSeconds -le 0) { return }
    $now = Get-Date
    if (($now - $script:lastSeek).TotalMilliseconds -ge 60) { $player.Position = [TimeSpan]::FromSeconds($ui.Seek.Value); $script:lastSeek = $now; $script:pendingSeek = $null }
    else { $script:pendingSeek = $ui.Seek.Value }
})

# clic en el video = play/pausa; doble clic = pantalla completa
$ui.Root.Add_MouseLeftButtonDown({
    param($s, $e)
    if ($e.OriginalSource -ne $ui.Root -and $e.OriginalSource -ne $ui.Frame) { return }
    if ($e.ClickCount -eq 2) { Switch-Full } else { Switch-Play }
})
$win.Add_MouseMove({ Show-Controls })

$win.Add_Drop({
    param($s, $e)
    $f = $e.Data.GetData([Windows.DataFormats]::FileDrop)
    if ($f) { Open-Video $f[0] }
})

$win.Add_PreviewKeyDown({
    param($s, $e)
    $ctrl = ([Windows.Input.Keyboard]::Modifiers -band [Windows.Input.ModifierKeys]::Control) -ne 0
    $k = $e.Key.ToString()
    switch ($k) {
        { $_ -in 'Space', 'K', 'MediaPlayPause' } { Switch-Play; $e.Handled = $true }
        { $_ -in 'Left', 'J' } { Move-By -10; Show-Controls; $e.Handled = $true }
        { $_ -in 'Right', 'L' } { Move-By 10; Show-Controls; $e.Handled = $true }
        'Up'     { Set-Volume ($ui.Vol.Value + 0.1); Save-Prefs; Show-Controls; $e.Handled = $true }
        'Down'   { Set-Volume ($ui.Vol.Value - 0.1); Save-Prefs; Show-Controls; $e.Handled = $true }
        'M'      { Switch-Mute; Show-Controls; $e.Handled = $true }
        { $_ -in 'F', 'F11' } { Switch-Full; $e.Handled = $true }
        'Escape' { if ($script:full) { Switch-Full; $e.Handled = $true } }
        'Home'   { $player.Position = [TimeSpan]::Zero; $e.Handled = $true }
        'O'      { if ($ctrl) { $ui.BtnOpen.RaiseEvent((New-Object Windows.RoutedEventArgs([Windows.Controls.Primitives.ButtonBase]::ClickEvent))); $e.Handled = $true } }
    }
})

$win.Add_Closing({ Save-Prefs; $player.Close() })

# ---- temporizador: barra de tiempo, texto y ocultar controles ----
$timer = New-Object Windows.Threading.DispatcherTimer
$timer.Interval = [TimeSpan]::FromMilliseconds(100)
$timer.Add_Tick({
    if ($null -ne $script:pendingSeek -and ((Get-Date) - $script:lastSeek).TotalMilliseconds -ge 60) {
        $player.Position = [TimeSpan]::FromSeconds($script:pendingSeek); $script:pendingSeek = $null; $script:lastSeek = Get-Date
    }
    $d = $player.DurationSeconds
    if ($d -gt 0) {
        $p = $player.Position.TotalSeconds
        if (-not $ui.Seek.IsMouseCaptureWithin -and [math]::Abs($ui.Seek.Value - $p) -gt 0.05) { $script:sync = $true; $ui.Seek.Value = $p; $script:sync = $false }
        $txt = (Format-T $p) + ' / ' + (Format-T $d)
        if ($ui.TxtTime.Text -ne $txt) { $ui.TxtTime.Text = $txt }
    }
    # mientras reproduce, los controles y el puntero se esconden a los 2,5 s sin mover el mouse
    if ($player.IsPlaying -and -not $ui.Bar.IsMouseOver -and ((Get-Date) - $script:lastMove).TotalSeconds -gt 2.5) {
        if ($ui.Bar.Visibility -eq 'Visible') { $ui.Bar.Visibility = 'Hidden'; $ui.TopBar.Visibility = 'Hidden'; $win.Cursor = [Windows.Input.Cursors]::None }
    }
    $icon = if ($player.IsPlaying) { [string][char]0xE769 } else { [string][char]0xE768 }
    if ([string]$ui.BtnPlay.Content -ne $icon) { $ui.BtnPlay.Content = $icon }
})
$timer.Start()

Set-MuteIcon
if ($InitialFile) { $win.Add_ContentRendered({ Open-Video $InitialFile }) }
$win.ShowDialog() | Out-Null
