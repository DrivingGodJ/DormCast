namespace DormCast.Desktop;

public sealed partial class MainWindow
{
    async Task SaveDiagnosticsAsync()
    {
        try
        {
            var picker = new Windows.Storage.Pickers.FileSavePicker
            {
                SuggestedFileName = $"DormCast-诊断-{DateTime.Now:yyyyMMdd-HHmmss}"
            };
            picker.FileTypeChoices.Add("JSON", new List<string> { ".json" });
            WinRT.Interop.InitializeWithWindow.Initialize(picker, _window);
            var file = await picker.PickSaveFileAsync();
            if (file == null) return;
            var json = await Task.Run(_host.Diagnostics);
            await Windows.Storage.FileIO.WriteTextAsync(file, json);
            _detail.Text = "诊断已保存";
        }
        catch (Exception ex) { _detail.Text = ex.Message; }
    }
}
