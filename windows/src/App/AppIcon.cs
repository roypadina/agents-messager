using System.IO;
using System.Resources;
using System.Windows;
using System.Windows.Media;
using System.Windows.Media.Imaging;
using PadinaDesign;
using Icon = System.Drawing.Icon;

namespace AgentsMessager.App;

internal enum TrayState { Clear, Unread, NeedsYou }

internal static class AppIcon
{
    private static readonly ResourceManager Resources = new("AgentsMessager.App.Resources.AppIcon", typeof(AppIcon).Assembly);

    internal static BitmapSource Picture()
    {
        using var stream = Read("Png");
        return Decode(stream);
    }

    private static MemoryStream Read(string name) => new((byte[])Resources.GetObject(name)!);

    private static BitmapSource Decode(Stream stream)
    {
        var picture = BitmapFrame.Create(stream, BitmapCreateOptions.PreservePixelFormat, BitmapCacheOption.OnLoad);
        picture.Freeze();
        return picture;
    }

    internal static Icon TrayIcon(TrayState state)
    {
        // PNG entries retain the alpha channel and give Explorer a crisp image at each taskbar scale.
        int[] sizes = [16, 20, 24, 32, 48];
        using var ico = new MemoryStream();
        using var writer = new BinaryWriter(ico);
        writer.Write((ushort)0);
        writer.Write((ushort)1);
        writer.Write((ushort)sizes.Length);
        var offset = 6 + 16 * sizes.Length;
        var entries = sizes.Select(size =>
        {
            using var png = new MemoryStream();
            var encoder = new PngBitmapEncoder();
            encoder.Frames.Add(BitmapFrame.Create(TrayPicture(state, size)));
            encoder.Save(png);
            return png.ToArray();
        }).ToArray();
        for (var i = 0; i < sizes.Length; i++)
        {
            writer.Write((byte)sizes[i]);
            writer.Write((byte)sizes[i]);
            writer.Write((ushort)0);
            writer.Write((ushort)1);
            writer.Write((ushort)32);
            writer.Write(entries[i].Length);
            writer.Write(offset);
            offset += entries[i].Length;
        }
        foreach (var entry in entries) writer.Write(entry);
        ico.Position = 0;
        using var icon = new Icon(ico);
        return (Icon)icon.Clone();
    }

    internal static BitmapSource TrayPicture(TrayState state, int size = 16)
    {
        // A light edge against a dark taskbar, and a dark edge against a light one.
        var app = Application.Current;
        var ink = (Brush)app.FindResource(PDColor.CircleInk);
        var edge = (Brush)app.FindResource(PDColor.RoleCircle(PDRole.Quiet));
        var fill = (Brush)app.FindResource(PDColor.RoleCircle(state == TrayState.NeedsYou ? PDRole.Turn : PDRole.News));
        var visual = new DrawingVisual();
        using (var draw = visual.RenderOpen())
        {
            draw.PushTransform(new ScaleTransform(size / 16d, size / 16d));
            Bubble(draw, Geometry.Parse("M 4,5 L 15,5 15,12 12,12 12,15 9,12 4,12 Z"), ink, edge);
            Bubble(draw, Geometry.Parse("M 1,1 L 12,1 12,9 6,9 3,12 3,9 1,9 Z"), state == TrayState.Clear ? ink : fill, edge);
            if (state == TrayState.Clear)
                draw.DrawRectangle(edge, null, new Rect(3, 3, 7, 4));
            else if (state == TrayState.Unread)
            {
                draw.DrawRectangle(ink, null, new Rect(3, 4, 2, 2));
                draw.DrawRectangle(ink, null, new Rect(8, 4, 2, 2));
            }
            else
            {
                draw.DrawRectangle(ink, null, new Rect(6, 2, 2, 4));
                draw.DrawRectangle(ink, null, new Rect(6, 7, 2, 1));
            }
            draw.Pop();
        }
        var picture = new RenderTargetBitmap(size, size, 96, 96, PixelFormats.Pbgra32);
        picture.Render(visual);
        picture.Freeze();
        return picture;
    }

    private static void Bubble(DrawingContext draw, Geometry shape, Brush fill, Brush edge) =>
        draw.DrawGeometry(fill, new Pen(edge, 1), shape);
}
