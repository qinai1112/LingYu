using System.Windows;
using System.Windows.Input;
using BoringNotchWin.Controls;

namespace BoringNotchWin.Views
{
    public partial class QrPopupWindow : Window
    {
        public QrPopupWindow(string title, string content, string subtitle = "")
        {
            InitializeComponent();
            TitleBlock.Text = title;
            SubtitleBlock.Text = string.IsNullOrWhiteSpace(subtitle) ? content : subtitle;
            QrImage.Source = QrCodeHelper.GenerateQrBitmap(content, 8);
            Deactivated += (_, _) => { try { Close(); } catch { } };
        }

        private void OnCloseClick(object sender, RoutedEventArgs e) => Close();

        private void OnKeyDown(object sender, KeyEventArgs e)
        {
            if (e.Key == Key.Escape) Close();
        }
    }
}
