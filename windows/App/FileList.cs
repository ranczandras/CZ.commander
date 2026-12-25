using System.Globalization;
using Avalonia;
using Avalonia.Controls;
using Avalonia.Input;
using Avalonia.Media;
using Avalonia.Styling;
using CZCommander.Core;

namespace CZCommander.App;

/// <summary>
/// The file rows. Drawn directly: only the visible rows cost anything, so a folder with 100,000
/// files moves like one with ten.
/// </summary>
public sealed class FileList : Control
{
    const double RowHeight = 21, HeaderHeight = 23, SizeWidth = 82, DateWidth = 122, ExtensionWidth = 56, Gap = 8;
    static readonly Typeface Regular = new("Inter, Segoe UI"), Bold = new("Inter, Segoe UI", FontStyle.Normal, FontWeight.SemiBold);

    readonly FilePanel panel;
    int top;

    public FileList(FilePanel panel)
    {
        this.panel = panel;
        Focusable = true;
        ClipToBounds = true;
        panel.Changed += () => { Follow(); InvalidateVisual(); Scrolled?.Invoke(); };
        ActualThemeVariantChanged += (_, _) => InvalidateVisual();
    }

    bool isActive;
    public bool IsActive { get => isActive; set { isActive = value; InvalidateVisual(); } }
    public int VisibleRows => Math.Max(1, (int)((Bounds.Height - HeaderHeight) / RowHeight));
    public int Top { get => top; set { top = Math.Clamp(value, 0, Math.Max(0, panel.Items.Count - VisibleRows)); InvalidateVisual(); Scrolled?.Invoke(); } }

    public event Action? Scrolled;
    public event Action? Activated;
    public event Action? Opened;

    void Follow()
    {
        if (panel.Cursor < top) top = panel.Cursor;
        else if (panel.Cursor >= top + VisibleRows) top = panel.Cursor - VisibleRows + 1;
        top = Math.Clamp(top, 0, Math.Max(0, panel.Items.Count - VisibleRows));
    }

    protected override void OnSizeChanged(SizeChangedEventArgs e) { base.OnSizeChanged(e); Follow(); Scrolled?.Invoke(); }

    // ---- mouse

    protected override void OnPointerWheelChanged(PointerWheelEventArgs e) { Top -= (int)Math.Round(e.Delta.Y * 3); e.Handled = true; }

    protected override void OnPointerPressed(PointerPressedEventArgs e)
    {
        base.OnPointerPressed(e);
        Activated?.Invoke();
        var point = e.GetPosition(this);
        if (point.Y < HeaderHeight)
        {
            double right = Bounds.Width;
            panel.SortBy(point.X > right - DateWidth ? SortColumn.Modified : point.X > right - DateWidth - SizeWidth ? SortColumn.Size
                : point.X > right - DateWidth - SizeWidth - ExtensionWidth ? SortColumn.Extension : SortColumn.Name);
            return;
        }
        int row = top + (int)((point.Y - HeaderHeight) / RowHeight);
        if (row >= panel.Items.Count) return;
        panel.MoveTo(row);
        // Total Commander: the right button selects.
        if (e.GetCurrentPoint(this).Properties.IsRightButtonPressed || e.KeyModifiers.HasFlag(KeyModifiers.Control)) panel.Toggle(false);
        else if (e.ClickCount == 2) Opened?.Invoke();
    }

    // ---- drawing

    sealed record Colors(IBrush Back, IBrush Alternate, IBrush Text, IBrush Folder, IBrush Selected, IBrush Hidden, IBrush Cursor, IPen CursorEdge, IBrush Header, IPen Line);
    static IBrush B(string color) => new Avalonia.Media.Immutable.ImmutableSolidColorBrush(Color.Parse(color));
    static readonly Colors Light = new(B("#FFFFFF"), B("#F6F8FB"), B("#1B1F24"), B("#0B4FA8"), B("#C8102E"), B("#8A929C"), B("#CFE3FF"),
                                       new Pen(B("#2F6FDE"), 1.2), B("#ECEFF3"), new Pen(B("#D5DAE1")));
    static readonly Colors Dark = new(B("#1C1F24"), B("#21252B"), B("#E3E6EA"), B("#8DBBFF"), B("#FF7B87"), B("#7A828C"), B("#2B4A78"),
                                      new Pen(B("#6EA3FF"), 1.2), B("#2A2F36"), new Pen(B("#3A4049")));

    static FormattedText Text(string text, Typeface face, IBrush brush, double width) =>
        new(text, CultureInfo.CurrentCulture, FlowDirection.LeftToRight, face, 13, brush) { MaxTextWidth = Math.Max(1, width), MaxLineCount = 1, Trimming = TextTrimming.CharacterEllipsis };

    public override void Render(DrawingContext g)
    {
        var c = ActualThemeVariant == ThemeVariant.Dark ? Dark : Light;
        double width = Bounds.Width, date = width - DateWidth, size = date - SizeWidth, extension = size - ExtensionWidth;
        g.FillRectangle(c.Back, new Rect(Bounds.Size));

        for (int i = 0; i <= VisibleRows && top + i < panel.Items.Count; i++)
        {
            var item = panel.Items[top + i];
            double y = HeaderHeight + i * RowHeight;
            var row = new Rect(0, y, width, RowHeight);
            if (top + i == panel.Cursor)
            {
                if (IsActive) g.DrawRectangle(c.Cursor, c.CursorEdge, row.Deflate(0.6), 3, 3);
                else g.DrawRectangle(null, c.Line, row.Deflate(0.6), 3, 3);
            }
            else if ((top + i) % 2 == 1) g.FillRectangle(c.Alternate, row);

            var brush = panel.Selected.Contains(item.Name) ? c.Selected : item.IsHidden ? c.Hidden : item.IsDirectory ? c.Folder : c.Text;
            void Right(string text, double end, double room, Typeface face)
            {
                var t = Text(text, face, brush, room);
                g.DrawText(t, new Point(end - Math.Min(t.Width, room) - Gap, y + 3));
            }
            Icon(g, item, new Point(8, y + 4), c);
            g.DrawText(Text(item.IsDirectory ? item.Name : item.Stem, item.IsDirectory ? Bold : Regular, brush, extension - 34), new Point(29, y + 3));
            if (item.Extension.Length > 0) g.DrawText(Text(item.Extension, Regular, brush, ExtensionWidth - Gap), new Point(extension + 4, y + 3));
            Right(item.IsDirectory ? item.FolderSize is { } measured ? FileItem.FormatSize(measured) : "<DIR>" : FileItem.FormatSize(item.Size), date, SizeWidth - 2, Regular);
            if (!item.IsParent) Right(item.Modified.ToString("yyyy-MM-dd HH:mm"), width, DateWidth - 2, Regular);
        }

        g.FillRectangle(c.Header, new Rect(0, 0, width, HeaderHeight));
        g.DrawLine(c.Line, new Point(0, HeaderHeight), new Point(width, HeaderHeight));
        void Title(string name, SortColumn column, double x) =>
            g.DrawText(Text(name + (panel.Current.Sort == column ? panel.Current.Ascending ? " ▲" : " ▼" : ""), Bold, c.Text, 110), new Point(x, 4));
        Title("Name", SortColumn.Name, 8);
        Title("Ext", SortColumn.Extension, extension + 4);
        Title("Size", SortColumn.Size, size + 32);
        Title("Date", SortColumn.Modified, date + 10);
        if (panel.Error is { } error) g.DrawText(Text(error, Regular, c.Selected, width - 24), new Point(12, HeaderHeight + RowHeight + 10));
    }

    static void Icon(DrawingContext g, FileItem item, Point at, Colors c)
    {
        if (item.IsParent) { g.DrawText(Text("↑", Bold, c.Text, 16), new Point(at.X + 2, at.Y - 2)); return; }
        if (item.IsDirectory)
        {
            g.DrawRectangle(B("#E0A21B"), null, new Rect(at.X, at.Y + 1, 7, 5), 1.5, 1.5);
            g.DrawRectangle(B("#F4BE45"), null, new Rect(at.X, at.Y + 3, 14, 10), 2, 2);
        }
        else g.DrawRectangle(B("#8FA3BC"), null, new Rect(at.X + 2, at.Y, 10, 13), 2, 2);
    }
}
