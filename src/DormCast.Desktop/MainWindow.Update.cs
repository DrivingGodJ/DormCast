using System.Diagnostics;
using DormCast.Hosting;
using DormCast.Updates;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace DormCast.Desktop;

public sealed partial class MainWindow
{
    CancellationTokenSource? _startupUpdateCancel;
    ReleaseUpdate? _pendingUpdate;
    bool _startupUpdateChecked;

    void SetPendingUpdate(ReleaseUpdate? release)
    {
        _pendingUpdate = release;
        if (release == null)
        {
            _aboutUpdateStatus.Text = $"已是最新版本 (v{CurrentVersion})";
            _aboutInstallUpdateBtn.Visibility = Visibility.Collapsed;
            return;
        }
        _aboutUpdateStatus.Text = release.IsImportant
            ? $"发现重要更新 v{release.Version}"
            : $"发现普通更新 v{release.Version}";
        _aboutInstallUpdateBtn.Visibility = Visibility.Visible;
    }

    async Task CheckUpdateOnStartupAsync()
    {
        if (_exiting || _startupUpdateChecked) return;
        _startupUpdateChecked = true;
        using var cts = CancellationTokenSource.CreateLinkedTokenSource(_exitCancel.Token);
        _startupUpdateCancel = cts;
        try
        {
            await Task.Delay(1500, cts.Token);
            using var client = new GitHubReleaseClient();
            var release = await client.CheckSilentlyAsync(CurrentVersion, cts.Token);
            if (_exiting || cts.IsCancellationRequested) return;
            if (release == null)
            {
                SetPendingUpdate(null);
                return;
            }
            SetPendingUpdate(release);
            if (release.IsImportant)
            {
                _tray.ShowNotification(
                    $"重要更新 v{release.Version}",
                    "点击查看更新并安装。",
                    () => { ShowMain(); _ = ShowDiscoveredUpdateAsync(release); });
                if (AppWindow.IsVisible && !_busy && !_dialogOpen && !_exiting && _root.XamlRoot != null)
                    await ShowDiscoveredUpdateAsync(release);
            }
            else
            {
                _tray.ShowNotification(
                    $"发现普通更新 v{release.Version}",
                    "点击前往“关于”查看更新。",
                    () => { ShowMain(); SelectNavPage("about"); });
            }
        }
        catch (OperationCanceledException) { }
        catch (Exception ex) { AppLog.Write("Silent startup update check", ex); }
        finally { if (ReferenceEquals(_startupUpdateCancel, cts)) _startupUpdateCancel = null; }
    }

    async Task ShowDiscoveredUpdateAsync(ReleaseUpdate release)
    {
        if (_busy || _exiting || _dialogOpen || !_update.IsEnabled || _root.XamlRoot == null) return;
        _update.IsEnabled = false;
        _aboutInstallUpdateBtn.IsEnabled = false;
        try { await PromptAndInstallUpdateAsync(release); }
        catch (OperationCanceledException) { _detail.Text = "更新已取消"; }
        catch (Exception ex) { await MessageAsync("更新未完成", ex.Message + "\n" + GitHubReleaseClient.ReleasePage); }
        finally { _update.IsEnabled = true; _update.Content = "检查更新"; _aboutInstallUpdateBtn.IsEnabled = true; }
    }

    async Task CheckUpdateAsync()
    {
        if (_busy || _exiting || _dialogOpen || !_update.IsEnabled) return;
        try { _startupUpdateCancel?.Cancel(); } catch (ObjectDisposedException) { }
        _update.IsEnabled = false;
        _aboutInstallUpdateBtn.IsEnabled = false;
        _update.Content = "正在检查…";
        try
        {
            using var client = new GitHubReleaseClient();
            var current = CurrentVersion;
            var release = await client.CheckAsync(current, _exitCancel.Token);
            if (release == null)
            {
                SetPendingUpdate(null);
                await MessageAsync("已是最新版本", $"当前版本 v{current}");
                return;
            }
            SetPendingUpdate(release);
            await PromptAndInstallUpdateAsync(release);
        }
        catch (OperationCanceledException) { _detail.Text = "更新已取消"; }
        catch (Exception ex) { await MessageAsync("更新未完成", ex.Message + "\n" + GitHubReleaseClient.ReleasePage); }
        finally { _update.IsEnabled = true; _update.Content = "检查更新"; _aboutInstallUpdateBtn.IsEnabled = true; }
    }

    async Task PromptAndInstallUpdateAsync(ReleaseUpdate release)
    {
        if (_exiting || _dialogOpen || _root.XamlRoot == null) return;
        _dialogOpen = true;
        try
        {
            var confirm = new ContentDialog
            {
                XamlRoot = _root.XamlRoot,
                RequestedTheme = _root.ActualTheme,
                Title = release.IsImportant ? $"重要更新 v{release.Version}" : $"普通更新 v{release.Version}",
                Content = new ScrollViewer
                {
                    MaxHeight = 300,
                    Content = Label($"当前版本 v{CurrentVersion}\n\n{release.Notes}\n\n下载校验完成后将退出程序并启动安装向导。", 14)
                },
                PrimaryButtonText = release.IsImportant ? "立即更新" : "下载并更新",
                CloseButtonText = "稍后",
                DefaultButton = ContentDialogButton.Primary
            };
            if (await confirm.ShowAsync() != ContentDialogResult.Primary) return;

            using var client = new GitHubReleaseClient();
            using var cancel = CancellationTokenSource.CreateLinkedTokenSource(_exitCancel.Token);
            var bar = new ProgressBar { Minimum = 0, Maximum = 100 };
            var label = Label("正在下载安装包…", 14);
            var dialog = new ContentDialog
            {
                XamlRoot = _root.XamlRoot,
                RequestedTheme = _root.ActualTheme,
                Title = "下载更新",
                Content = Stack(label, bar),
                CloseButtonText = "取消"
            };
            dialog.CloseButtonClick += (_, _) => cancel.Cancel();
            var shown = dialog.ShowAsync();
            string installer;
            try
            {
                installer = await client.DownloadAsync(
                    release,
                    Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "DormCast", "updates"),
                    new Progress<double>(p => { bar.Value = p * 100; label.Text = $"下载 {p:P0}"; }),
                    cancel.Token);
            }
            finally { dialog.Hide(); await shown; }

            var helper = Path.Combine(AppContext.BaseDirectory, "Updates", "Install-Update.ps1");
            if (!File.Exists(helper)) throw new FileNotFoundException("更新助手缺失，请重新下载安装包。", helper);
            var launch = new ProcessStartInfo(Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.System), "WindowsPowerShell", "v1.0", "powershell.exe"))
            {
                UseShellExecute = false,
                CreateNoWindow = true,
                WindowStyle = ProcessWindowStyle.Hidden
            };
            foreach (var argument in new[] { "-NoProfile", "-ExecutionPolicy", "Bypass", "-File", helper, "-ParentId", Environment.ProcessId.ToString(), "-Installer", installer, "-Sha256", release.Sha256 })
                launch.ArgumentList.Add(argument);
            using var process = Process.Start(launch) ?? throw new IOException("无法启动更新助手。");
            await ExitAsync();
        }
        finally { _dialogOpen = false; }
    }

    async Task MessageAsync(string title, string message)
    {
        if (_exiting || _dialogOpen || _root.XamlRoot == null) return;
        _dialogOpen = true;
        try
        {
            await new ContentDialog
            {
                XamlRoot = _root.XamlRoot,
                RequestedTheme = _root.ActualTheme,
                Title = title,
                Content = Label(message, 14),
                CloseButtonText = "确定"
            }.ShowAsync();
        }
        finally { _dialogOpen = false; }
    }

    static bool TryLaunchBundledVirtualCableInstaller(out string error)
    {
        error = "";
        var folder = Path.Combine(AppContext.BaseDirectory, "Drivers");
        var zip = Path.Combine(folder, "VBCABLE_Driver_Pack46.zip");
        if (!File.Exists(zip))
        {
            if (Directory.Exists(folder))
            {
                Process.Start(new ProcessStartInfo(folder) { UseShellExecute = true });
                error = "未找到内置驱动包，已打开 Drivers 目录";
                return false;
            }
            error = "未找到内置虚拟声卡安装包，请前往 https://vb-audio.com/Cable/ 下载。";
            return false;
        }
        try
        {
            var tempDir = Path.Combine(Path.GetTempPath(), "DormCast-VBCABLE");
            if (Directory.Exists(tempDir)) Directory.Delete(tempDir, true);
            System.IO.Compression.ZipFile.ExtractToDirectory(zip, tempDir, true);
            var setup = Path.Combine(tempDir, "VBCABLE_Setup_x64.exe");
            if (!File.Exists(setup)) { error = "驱动压缩包缺少 VBCABLE_Setup_x64.exe"; return false; }
            Process.Start(new ProcessStartInfo(setup) { UseShellExecute = true, Verb = "runas", WorkingDirectory = tempDir });
            return true;
        }
        catch (Exception ex)
        {
            error = $"无法启动虚拟声卡安装程序：{ex.Message}";
            return false;
        }
    }

    async Task DriverGuideAsync()
    {
        if (_exiting || _dialogOpen || _root.XamlRoot == null) return;
        _dialogOpen = true;
        ContentDialogResult answer;
        try
        {
            var guide = new ContentDialog
            {
                XamlRoot = _root.XamlRoot,
                RequestedTheme = _root.ActualTheme,
                Title = "未检测到虚拟声卡",
                Content = Label(
                    "需要安装虚拟声卡 (VB-CABLE) 或在“高级选项”中选择其他采集设备。\n\n" +
                    "点击“安装虚拟声卡”完成安装后，按提示重启电脑再点击“重新检测”。", 14),
                PrimaryButtonText = "安装虚拟声卡",
                SecondaryButtonText = "重新检测",
                CloseButtonText = "关闭",
                DefaultButton = ContentDialogButton.Primary
            };
            answer = await guide.ShowAsync();
        }
        finally { _dialogOpen = false; }

        if (answer == ContentDialogResult.Primary)
        {
            _detail.Text = TryLaunchBundledVirtualCableInstaller(out var err)
                ? "已启动 VB-CABLE 安装程序"
                : err;
        }
        else if (answer == ContentDialogResult.Secondary)
        {
            await RefreshNetworkAsync();
            _detail.Text = _virtualCable != null
                ? $"已检测到虚拟声卡：{_virtualCable.Name}"
                : "仍未检测到虚拟声卡";
        }
    }

    async Task DownloadLatestAssetToDesktopAsync(bool isApk)
    {
        if (_exiting || _dialogOpen || _receiver != null || _root.XamlRoot == null) return;
        _dialogOpen = true;
        _downloadingAsset = true;
        UpdateModeLockState();
        try
        {
            using var client = new GitHubReleaseClient();
            using var cancel = CancellationTokenSource.CreateLinkedTokenSource(_exitCancel.Token);
            var bar = new ProgressBar { Minimum = 0, Maximum = 100 };
            var label = Label(isApk ? "获取安卓 APK…" : "获取 Windows 安装包…", 14);
            var progressDialog = new ContentDialog
            {
                XamlRoot = _root.XamlRoot,
                RequestedTheme = _root.ActualTheme,
                Title = isApk ? "下载安卓 APK" : "下载 Windows EXE",
                Content = Stack(label, bar),
                CloseButtonText = "取消"
            };
            progressDialog.CloseButtonClick += (_, _) => cancel.Cancel();
            var shown = progressDialog.ShowAsync();
            string savedPath;
            try
            {
                var asset = isApk
                    ? await client.FindLatestApkAsync(CurrentVersion, cancel.Token)
                    : await client.FindLatestInstallerAsync(CurrentVersion, cancel.Token);
                var desktop = Environment.GetFolderPath(Environment.SpecialFolder.DesktopDirectory);
                var destination = Path.Combine(desktop, asset.Name);
                label.Text = $"正在下载 {asset.Name}…";
                savedPath = await client.DownloadAssetAsync(
                    asset,
                    destination,
                    new Progress<double>(p => { bar.Value = p * 100; label.Text = $"下载 {asset.Name}：{p:P0}"; }),
                    cancel.Token);
            }
            finally
            {
                progressDialog.Hide();
                await shown;
            }
            _detail.Text = $"已保存到桌面：{savedPath}";
            var done = new ContentDialog
            {
                XamlRoot = _root.XamlRoot,
                RequestedTheme = _root.ActualTheme,
                Title = "下载完成",
                Content = Label($"已保存并校验：\n{savedPath}", 14),
                PrimaryButtonText = "打开位置",
                CloseButtonText = "关闭",
                DefaultButton = ContentDialogButton.Primary
            };
            if (await done.ShowAsync() == ContentDialogResult.Primary)
                Process.Start(new ProcessStartInfo("explorer.exe", $"/select,\"{savedPath}\"") { UseShellExecute = true });
        }
        catch (OperationCanceledException) { _detail.Text = "下载已取消"; }
        catch (Exception ex)
        {
            _dialogOpen = false;
            await MessageAsync("下载未完成", ex.Message + "\n" + GitHubReleaseClient.ReleasePage);
        }
        finally
        {
            _dialogOpen = false;
            _downloadingAsset = false;
            UpdateModeLockState();
        }
    }
}
