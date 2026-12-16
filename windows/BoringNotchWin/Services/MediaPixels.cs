using System;
namespace BoringNotchWin.Services;

internal static class MediaPixels
{
    // Premultiplied BGRA, rendered as BGR over black. Ignore alpha in the difference view.
    internal static byte[] Center(byte[] data,int width,int height,int w,int h)
    {
        if(width>w||height>h||data.Length!=checked(width*height*4))throw new ArgumentException();
        if(w==width&&h==height)return data;
        var result=new byte[checked(w*h*4)];
        int offset=((h-height)/2*w+(w-width)/2)*4;
        for(int y=0;y<height;y++)Buffer.BlockCopy(data,y*width*4,result,offset+y*w*4,width*4);
        return result;
    }

    internal static void Highlight(byte[] left,byte[] right)
    {
        if(left.Length!=right.Length)throw new ArgumentException();
        for(int i=0;i<left.Length;i++)left[i]=(byte)Math.Min(255,4*Math.Abs(left[i]-right[i]));
    }
}
