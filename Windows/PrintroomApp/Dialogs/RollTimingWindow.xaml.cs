using System;
using System.ComponentModel;
using System.Windows;
using PrintroomApp.Models;
using PrintroomApp.Theme;
using PrintroomApp.ViewModels;

namespace PrintroomApp.Dialogs;

public partial class RollTimingWindow : Window
{
    private readonly EditorViewModel _vm;
    private bool _lastConfirmationShown;
    private bool _lastRevExpConfirmationShown;
    private bool _closingFromState;

    public bool OpenAutoCropAfterClose { get; private set; }

    public RollTimingWindow(EditorViewModel vm)
    {
        _vm = vm ?? throw new ArgumentNullException(nameof(vm));
        InitializeComponent();

        SourceInitialized += (_, _) => ThemeManager.ApplyWindowChrome(this);
        _vm.StateUpdated += OnStateUpdated;
        Closing += OnWindowClosing;
        Closed += OnWindowClosed;

        SyncState(_vm.State);
    }

    public static bool AnyRollModalActive(WinUIStateSnapshot s) =>
        s.ShowMissingFilmBaseDialog
        || s.ShowRollTimingConfirmation
        || s.ShowRollTimingDialog
        || s.ShowMissingReversalCropDialog
        || s.ShowMissingReversalCalibrationDialog
        || s.ShowReversalAutoWhiteConfirmation
        || s.ShowReversalAutoWhiteDialog
        || s.ShowReversalAutoExposureConfirmation
        || s.ShowReversalAutoExposureDialog;

    private void OnStateUpdated(WinUIStateSnapshot s)
    {
        if (!Dispatcher.CheckAccess())
        {
            Dispatcher.BeginInvoke(() => OnStateUpdated(s));
            return;
        }

        if (!AnyRollModalActive(s))
        {
            _closingFromState = true;
            CloseSafely();
            return;
        }

        SyncState(s);
    }

    private void SyncState(WinUIStateSnapshot s)
    {
        if (s.ShowRollTimingConfirmation && !_lastConfirmationShown)
        {
            AutoExposureCheckBox.IsChecked = true;
            PreserveEditedCheckBox.IsChecked = false;
        }
        _lastConfirmationShown = s.ShowRollTimingConfirmation;

        if (s.ShowReversalAutoExposureConfirmation && !_lastRevExpConfirmationShown)
        {
            PreserveEditedCheckBox.IsChecked = false;
        }
        _lastRevExpConfirmationShown = s.ShowReversalAutoExposureConfirmation;

        MissingBaseHintText.Visibility = Visibility.Collapsed;
        AutoExposureCheckBox.Visibility = Visibility.Collapsed;
        ProgressPanel.Visibility = Visibility.Collapsed;
        PreserveEditedCheckBox.Visibility = Visibility.Collapsed;
        ErrorText.Visibility = Visibility.Collapsed;

        bool isReversal = string.Equals(s.FilmType, "reversal", StringComparison.OrdinalIgnoreCase);

        if (s.ShowMissingReversalCropDialog)
        {
            Title = "请先完成裁剪";
            TitleText.Text = "请先完成裁剪";
            TitleText.HorizontalAlignment = System.Windows.HorizontalAlignment.Left;
            MissingBaseHintText.Text = $"整卷还有 {s.UncroppedReversalFrameCount} 张未裁剪照片，边缘杂光会干扰分析。";
            MissingBaseHintText.Visibility = Visibility.Visible;
            PrimaryBtn.Content = "自动裁剪";
            PrimaryBtn.Visibility = Visibility.Visible;
            PrimaryBtn.IsEnabled = s.CanStartAutoCrop;
            CancelBtn.Content = "取消";
        }
        else if (s.ShowMissingReversalCalibrationDialog)
        {
            Title = "请先完成校准";
            TitleText.Text = "请先完成校准";
            TitleText.HorizontalAlignment = System.Windows.HorizontalAlignment.Left;
            MissingBaseHintText.Text = "自动曝光需要先完成片基与白色校准。";
            MissingBaseHintText.Visibility = Visibility.Visible;
            PrimaryBtn.Content = s.HasReversalBorder ? "白色对齐" : "框选片基";
            PrimaryBtn.Visibility = Visibility.Visible;
            PrimaryBtn.IsEnabled = s.HasReversalBorder ? s.CanOpenReversalAutoWhite : s.HasImage;
            CancelBtn.Content = "取消";
        }
        else if (s.ShowMissingFilmBaseDialog)
        {
            Title = "请先框选片基";
            TitleText.Text = "请先框选片基";
            TitleText.HorizontalAlignment = System.Windows.HorizontalAlignment.Center;
            MissingBaseHintText.Text = isReversal
                ? "需要先在预览图中框选未曝光片基区域，才能进行白色对齐。"
                : "需要先在预览图中框选片基区域，才能进行整卷色罩分析。";
            MissingBaseHintText.Visibility = Visibility.Visible;
            PrimaryBtn.Content = "框选片基";
            PrimaryBtn.Visibility = Visibility.Visible;
            PrimaryBtn.IsEnabled = s.HasImage;
            CancelBtn.Content = "取消";
        }
        else if (s.ShowReversalAutoWhiteConfirmation)
        {
            Title = "白色对齐";
            TitleText.Text = "白色对齐";
            TitleText.HorizontalAlignment = System.Windows.HorizontalAlignment.Left;
            MissingBaseHintText.Text = "将分析整卷已裁剪画面并对齐白色校准。";
            MissingBaseHintText.Visibility = Visibility.Visible;
            PrimaryBtn.Content = "开始分析";
            PrimaryBtn.Visibility = Visibility.Visible;
            PrimaryBtn.IsEnabled = true;
            CancelBtn.Content = "取消";
        }
        else if (s.ShowReversalAutoWhiteDialog)
        {
            TitleText.HorizontalAlignment = System.Windows.HorizontalAlignment.Left;
            if (s.IsAnalyzingReversalAutoWhite)
            {
                Title = "白色对齐";
                TitleText.Text = "白色对齐";
                ProgressPanel.Visibility = Visibility.Visible;
                ProgressText.Text = s.ReversalAutoWhiteProgress;
                PrimaryBtn.Visibility = Visibility.Collapsed;
                CancelBtn.Content = "取消分析";
            }
            else if (s.ReversalAutoWhiteError == null)
            {
                Title = "分析成功";
                TitleText.Text = "分析成功";
                PrimaryBtn.Content = "应用到整卷";
                PrimaryBtn.Visibility = Visibility.Visible;
                PrimaryBtn.IsEnabled = true;
                CancelBtn.Content = "取消";
            }
            else
            {
                Title = "分析未完成";
                TitleText.Text = "分析未完成";
                ErrorText.Text = s.ReversalAutoWhiteError;
                ErrorText.Visibility = Visibility.Visible;
                PrimaryBtn.Visibility = Visibility.Collapsed;
                CancelBtn.Content = "取消";
            }
        }
        else if (s.ShowReversalAutoExposureConfirmation)
        {
            Title = "自动曝光";
            TitleText.Text = "自动曝光";
            TitleText.HorizontalAlignment = System.Windows.HorizontalAlignment.Left;
            MissingBaseHintText.Text = "将逐帧分析已裁剪画面并独立调整整卷曝光。";
            MissingBaseHintText.Visibility = Visibility.Visible;
            PrimaryBtn.Content = "开始分析";
            PrimaryBtn.Visibility = Visibility.Visible;
            PrimaryBtn.IsEnabled = true;
            CancelBtn.Content = "取消";
        }
        else if (s.ShowReversalAutoExposureDialog)
        {
            TitleText.HorizontalAlignment = System.Windows.HorizontalAlignment.Left;
            if (s.IsAnalyzingReversalAutoExposure)
            {
                Title = "自动曝光";
                TitleText.Text = "自动曝光";
                ProgressPanel.Visibility = Visibility.Visible;
                ProgressText.Text = s.ReversalAutoExposureProgress;
                PrimaryBtn.Visibility = Visibility.Collapsed;
                CancelBtn.Content = "取消分析";
            }
            else if (s.ReversalAutoExposureError == null)
            {
                Title = "分析成功";
                TitleText.Text = "分析成功";
                PreserveEditedCheckBox.Visibility = Visibility.Visible;
                PrimaryBtn.Content = "应用到整卷";
                PrimaryBtn.Visibility = Visibility.Visible;
                PrimaryBtn.IsEnabled = true;
                CancelBtn.Content = "取消";
            }
            else
            {
                Title = "分析未完成";
                TitleText.Text = "分析未完成";
                ErrorText.Text = s.ReversalAutoExposureError;
                ErrorText.Visibility = Visibility.Visible;
                PrimaryBtn.Visibility = Visibility.Collapsed;
                CancelBtn.Content = "取消";
            }
        }
        else if (s.ShowRollTimingConfirmation)
        {
            Title = "色罩分析";
            TitleText.Text = "色罩分析";
            TitleText.HorizontalAlignment = System.Windows.HorizontalAlignment.Left;
            AutoExposureCheckBox.Visibility = Visibility.Visible;
            PrimaryBtn.Content = "开始分析";
            PrimaryBtn.Visibility = Visibility.Visible;
            PrimaryBtn.IsEnabled = true;
            CancelBtn.Content = "取消";
        }
        else if (s.ShowRollTimingDialog)
        {
            TitleText.HorizontalAlignment = System.Windows.HorizontalAlignment.Left;
            if (s.IsAnalyzingRollTiming)
            {
                Title = "色罩分析";
                TitleText.Text = "色罩分析";
                ProgressPanel.Visibility = Visibility.Visible;
                ProgressText.Text = s.RollTimingProgress;
                PrimaryBtn.Visibility = Visibility.Collapsed;
                CancelBtn.Content = "取消分析";
            }
            else if (s.RollTimingError == null)
            {
                Title = "分析成功";
                TitleText.Text = "分析成功";
                PreserveEditedCheckBox.Visibility = Visibility.Visible;
                PrimaryBtn.Content = "应用到整卷";
                PrimaryBtn.Visibility = Visibility.Visible;
                PrimaryBtn.IsEnabled = true;
                CancelBtn.Content = "取消";
            }
            else
            {
                Title = "分析未完成";
                TitleText.Text = "分析未完成";
                ErrorText.Text = s.RollTimingError;
                ErrorText.Visibility = Visibility.Visible;
                PrimaryBtn.Visibility = Visibility.Collapsed;
                CancelBtn.Content = "取消";
            }
        }
    }

    private void CloseSafely()
    {
        try
        {
            Close();
        }
        catch (InvalidOperationException)
        {
        }
    }

    private void PrimaryBtn_Click(object sender, RoutedEventArgs e)
    {
        var s = _vm.State;
        if (s.ShowMissingReversalCropDialog)
        {
            OpenAutoCropAfterClose = true;
            _vm.Dispatch(new { action = "dismissReversalMissingDialogs" });
        }
        else if (s.ShowMissingReversalCalibrationDialog)
        {
            _vm.Dispatch(new { action = "dismissReversalMissingDialogs" });
            if (s.HasReversalBorder)
                _vm.Dispatch(new { action = "requestReversalAutoWhite" });
            else
                _vm.Dispatch(new { action = "beginFilmBaseSelection", boolValue = false });
        }
        else if (s.ShowMissingFilmBaseDialog)
        {
            _vm.Dispatch(new { action = "beginFilmBaseSelection", boolValue = true });
        }
        else if (s.ShowReversalAutoWhiteConfirmation)
        {
            _vm.Dispatch(new { action = "startReversalAutoWhite" });
        }
        else if (s.ShowReversalAutoWhiteDialog && !s.IsAnalyzingReversalAutoWhite && s.ReversalAutoWhiteError == null)
        {
            _vm.Dispatch(new { action = "applyReversalAutoWhite" });
        }
        else if (s.ShowReversalAutoExposureConfirmation)
        {
            _vm.Dispatch(new { action = "startReversalAutoExposure" });
        }
        else if (s.ShowReversalAutoExposureDialog && !s.IsAnalyzingReversalAutoExposure && s.ReversalAutoExposureError == null)
        {
            _vm.Dispatch(new
            {
                action = "applyReversalAutoExposure",
                preserveEdited = PreserveEditedCheckBox.IsChecked == true
            });
        }
        else if (s.ShowRollTimingConfirmation)
        {
            _vm.Dispatch(new
            {
                action = "startRollTiming",
                autoExposure = AutoExposureCheckBox.IsChecked == true
            });
        }
        else if (s.ShowRollTimingDialog && !s.IsAnalyzingRollTiming && s.RollTimingError == null)
        {
            _vm.Dispatch(new
            {
                action = "applyRollTiming",
                preserveEdited = PreserveEditedCheckBox.IsChecked == true
            });
        }
    }

    private void CancelBtn_Click(object sender, RoutedEventArgs e)
    {
        var s = _vm.State;
        if (s.ShowMissingReversalCropDialog || s.ShowMissingReversalCalibrationDialog)
            _vm.Dispatch(new { action = "dismissReversalMissingDialogs" });
        else if (s.ShowReversalAutoWhiteConfirmation || s.ShowReversalAutoWhiteDialog)
            _vm.Dispatch(new { action = "cancelReversalAutoWhite" });
        else if (s.ShowReversalAutoExposureConfirmation || s.ShowReversalAutoExposureDialog)
            _vm.Dispatch(new { action = "cancelReversalAutoExposure" });
        else if (s.ShowMissingFilmBaseDialog)
            _vm.Dispatch(new { action = "dismissRollTimingModals" });
        else
            _vm.Dispatch(new { action = "cancelRollTiming" });
    }

    private void OnWindowClosing(object? sender, CancelEventArgs e)
    {
        if (!_closingFromState && AnyRollModalActive(_vm.State))
        {
            var s = _vm.State;
            if (s.ShowMissingReversalCropDialog || s.ShowMissingReversalCalibrationDialog)
                _vm.Dispatch(new { action = "dismissReversalMissingDialogs" });
            if (s.ShowReversalAutoWhiteConfirmation || s.ShowReversalAutoWhiteDialog)
                _vm.Dispatch(new { action = "cancelReversalAutoWhite" });
            if (s.ShowReversalAutoExposureConfirmation || s.ShowReversalAutoExposureDialog)
                _vm.Dispatch(new { action = "cancelReversalAutoExposure" });
            if (s.ShowMissingFilmBaseDialog || s.ShowRollTimingConfirmation || s.ShowRollTimingDialog)
                _vm.Dispatch(new { action = "cancelRollTiming" });
        }
    }

    private void OnWindowClosed(object? sender, EventArgs e)
    {
        _vm.StateUpdated -= OnStateUpdated;
    }
}
