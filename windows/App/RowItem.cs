using System.Windows;

namespace QQInvoice.Desktop;

public sealed class RowItem
{
    public required Row Row { get; init; }
    public required string DayHeader { get; init; }
    public required bool IsChecked { get; set; }
    public required bool CanSelect { get; init; }
    public required string ExpandGlyph { get; init; }

    private Resource Resource => Row.Resource;

    public Visibility ExpandVisibility => Row.CanExpand ? Visibility.Visible : Visibility.Hidden;
    public Visibility WebVisibility => Resource.Url is null ? Visibility.Collapsed : Visibility.Visible;
    public Thickness Indent => new(Row.IsChild ? 24 : 0, 0, 0, 0);
    public string Heading => Row.IsChild ? Resource.Name : $"{Resource.Merchant}  {Library.Clock(Resource)}";
    public string Detail => Row.IsChild ? Resource.KindLabel : Resource.Subject;
    public string FileName => Row.IsChild ? "" : Row.SiblingCount > 1 ? $"{Resource.Name}（共 {Row.SiblingCount} 项）" : Resource.Name;
    public string Kind => Resource.KindLabel;
    public string Amount => Resource.Amount is null ? "—" : Library.Money(Library.Sum([Resource]));
    public string Status => Library.StatusLabel(Resource);
    public string Action => Library.ActionTitle(Resource);
}
