using System;
using System.IO;
using System.Threading.Tasks;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Media;
using System.Windows.Media.Imaging;
using Rectangle=System.Windows.Shapes.Rectangle;
using BoringNotchWin.Services;

namespace BoringNotchWin.Views;

internal sealed class CompareWindow : Window
{
    private readonly Grid canvas=new(){Background=Brushes.Black,ClipToBounds=true};
    private readonly ScrollViewer viewer=new(){HorizontalScrollBarVisibility=ScrollBarVisibility.Auto,VerticalScrollBarVisibility=ScrollBarVisibility.Auto};
    private readonly ComboBox mode=new(){ItemsSource=new[]{"滑动对比","并排","差异高亮"},SelectedIndex=0,Width=120};
    private readonly Slider zoom=new(){Minimum=1,Maximum=4,Value=1,Width=148,VerticalAlignment=VerticalAlignment.Center};
    private readonly Image left=new(), right=new();
    private readonly Rectangle divider=new(){Fill=Brushes.Turquoise,Width=2,HorizontalAlignment=HorizontalAlignment.Left};
    private BitmapSource[]? images;
    private bool swapped;
    private double ratio=.5;
    public CompareWindow(string a,string b)
    {
        Width=920;Height=610;MinWidth=600;MinHeight=400;
        Background=new SolidColorBrush(Color.FromRgb(16,19,24));
        WindowStartupLocation=WindowStartupLocation.CenterOwner;
        var main=new DockPanel{Margin=new Thickness(16)};
        Content=main;
        var bar=new StackPanel{Orientation=Orientation.Horizontal,Margin=new Thickness(0,0,0,12)};
        DockPanel.SetDock(bar,Dock.Top);main.Children.Add(bar);
        var flip=new Button{Content="交换",Margin=new Thickness(12,0,12,0),Padding=new Thickness(15,4,15,4),Style=(Style)FindResource("NotchPillButton")};
        bar.Children.Add(mode);bar.Children.Add(flip);bar.Children.Add(zoom);
        var hint=new TextBlock{Foreground=Brushes.LightGray,VerticalAlignment=VerticalAlignment.Center,Margin=new Thickness(14,0,0,0),Text="正在加载…"};
        bar.Children.Add(hint);
        main.Children.Add(viewer);viewer.Content=canvas;
        canvas.Children.Add(right);canvas.Children.Add(left);canvas.Children.Add(divider);
        void Update()
        {
            Title=$"灵屿 · {Path.GetFileName(swapped?b:a)}   /   {Path.GetFileName(swapped?a:b)}";
            if(images==null)return;
            double w=canvas.Width=Math.Max(1,viewer.ActualWidth-20)*zoom.Value;
            double h=canvas.Height=Math.Max(1,viewer.ActualHeight-20)*zoom.Value;
            int m=mode.SelectedIndex;
            left.Source=images[m==2?2:swapped?1:0];
            right.Source=images[swapped?0:1];
            right.Visibility=m==2?Visibility.Collapsed:Visibility.Visible;
            left.Width=right.Width=m==1?w/2:w;
            left.Height=right.Height=h;
            left.HorizontalAlignment=HorizontalAlignment.Left;
            right.HorizontalAlignment=HorizontalAlignment.Right;
            divider.Visibility=m==0?Visibility.Visible:Visibility.Collapsed;
            canvas.Cursor=m==0?Cursors.SizeWE:Cursors.Arrow;
            divider.Margin=new Thickness(w*ratio,0,0,0);
            left.Clip=m==0?new RectangleGeometry(new Rect(0,0,w*ratio,h)):null;
            hint.Text=m==2?"黑色表示相同，差异增强 4 倍":"居中预览 · 长边上限 3072 px";
        }
        void Move(MouseEventArgs e){ratio=Math.Clamp(e.GetPosition(canvas).X/canvas.Width,0,1);Update();}
        canvas.MouseLeftButtonDown+=(_,e)=>{if(images!=null&&mode.SelectedIndex==0){canvas.CaptureMouse();Move(e);}};
        canvas.MouseMove+=(_,e)=>{if(canvas.IsMouseCaptured)Move(e);};
        canvas.MouseLeftButtonUp+=(_,_)=>canvas.ReleaseMouseCapture();
        flip.Click+=(_,_)=>{swapped=!swapped;Update();};
        mode.SelectionChanged+=(_,_)=>Update();zoom.ValueChanged+=(_,_)=>Update();viewer.SizeChanged+=(_,_)=>Update();
        PreviewKeyDown+=(_,e)=>{if(e.Key==Key.Escape)Close();};
        Loaded+=async (_,_)=>{
            try{images=await Task.Run(()=>Build(a,b));Update();}
            catch(Exception ex){hint.Text="无法载入图片";hint.ToolTip=ex.Message;}
        };
    }
    private static BitmapSource[] Build(string a,string b)
    {
        var x=MediaThumbs.Load(a,3072);var y=MediaThumbs.Load(b,3072);
        int w=Math.Max(x.PixelWidth,y.PixelWidth),h=Math.Max(x.PixelHeight,y.PixelHeight);
        byte[] Pixels(BitmapSource img)
        {
            var source=new FormatConvertedBitmap(img,PixelFormats.Pbgra32,null,0);
            var buffer=new byte[img.PixelWidth*img.PixelHeight*4];
            source.CopyPixels(buffer,img.PixelWidth*4,0);
            return MediaPixels.Center(buffer,img.PixelWidth,img.PixelHeight,w,h);
        }
        BitmapSource Picture(byte[] buffer)
        {
            var src=BitmapSource.Create(w,h,96,96,PixelFormats.Bgr32,null,buffer,w*4);
            src.Freeze();return src;
        }
        var first=Pixels(x);var second=Pixels(y);
        var l=Picture(first);var r=Picture(second);
        MediaPixels.Highlight(first,second);
        return new[]{l,r,Picture(first)};
    }
}
