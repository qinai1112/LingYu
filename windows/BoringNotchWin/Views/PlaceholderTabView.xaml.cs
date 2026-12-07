using System.Windows.Controls;

namespace BoringNotchWin.Views
{
    public partial class PlaceholderTabView : UserControl
    {
        public PlaceholderTabView()
        {
            InitializeComponent();
        }

        public void Configure(string title, string description)
        {
            TitleText.Text = title;
            DescText.Text = description;
        }
    }
}
