using System.Collections.ObjectModel;
using System.Diagnostics;
using GitWolf.Core;
using GitWolf.Store;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Markup;
using Microsoft.UI.Xaml.Media;

namespace GitWolf.App.Views;

/// <summary>One file of a pull request, with its line comments. Choosing a line writes a comment on it.</summary>
public sealed class ReviewDiffView : UserControl
{
    private const int MaxLines = 5000;
    private static readonly FontFamily Mono = new("Consolas");

    /// <summary>A line and what was said about it; without a line, the comments whose line has changed.</summary>
    private sealed record Row(DiffLine? Line, LineAnchor? Anchor, IReadOnlyList<ReviewComment> Comments);

    private readonly ListView _list = new()
    {
        SelectionMode = ListViewSelectionMode.None, IsItemClickEnabled = true,
        ItemTemplate = (DataTemplate)XamlReader.Load(
            "<DataTemplate xmlns='http://schemas.microsoft.com/winfx/2006/xaml/presentation'><StackPanel/></DataTemplate>"),
        ItemContainerStyle = new Style(typeof(ListViewItem))
        {
            Setters =
            {
                new Setter(FrameworkElement.MinHeightProperty, 18d),
                new Setter(Control.HorizontalContentAlignmentProperty, HorizontalAlignment.Stretch),
            },
        },
    };
    private readonly TextBlock _note = Ui.Text("", secondary: true);
    private readonly TextBlock _target = Ui.Text("", 12, secondary: true);
    private readonly TextBox _text = new()
    {
        PlaceholderText = "Comment on this line (Markdown)", AcceptsReturn = true, TextWrapping = TextWrapping.Wrap,
        MinHeight = 56, MaxHeight = 110,
    };
    private readonly StackPanel _composer = new() { Spacing = 6, Visibility = Visibility.Collapsed };
    private readonly Button _remove;
    private ReviewStore? _review;
    private Dictionary<int, List<SyntaxToken>> _tokens = [];
    private ObservableCollection<Row> _rows = [];
    private int _editing = -1;
    private int _generation;

    public ReviewDiffView()
    {
        AutomationProperties.SetName(_list, "Changed lines");
        AutomationProperties.SetName(_text, "Line comment");
        _list.ContainerContentChanging += (_, e) =>
        {
            if (e.ItemContainer.ContentTemplateRoot is StackPanel panel && e.Item is Row row)
            {
                Fill(panel, row);
                AutomationProperties.SetName(e.ItemContainer, Spoken(row));
                e.Handled = true;
            }
        };
        _list.ItemClick += (_, e) => { if (e.ClickedItem is Row row) Edit(_rows.IndexOf(row)); };

        var save = Ui.Button("Add to review", () => Save(_text.Text));
        _remove = Ui.Button("Remove", () => Save(""));
        _text.TextChanged += (_, _) => save.IsEnabled = _text.Text.Trim().Length > 0;
        save.IsEnabled = false;
        _composer.Children.Add(_target);
        _composer.Children.Add(_text);
        _composer.Children.Add(Ui.Row(8, save, _remove, Ui.Button("Cancel", CloseComposer)));

        var root = new Grid
        {
            RowSpacing = 8,
            RowDefinitions =
            {
                new RowDefinition { Height = GridLength.Auto }, new RowDefinition(),
                new RowDefinition { Height = GridLength.Auto },
            },
        };
        Grid.SetRow(_list, 1);
        Grid.SetRow(_composer, 2);
        root.Children.Add(_list);
        root.Children.Add(_note);
        root.Children.Add(_composer);
        Content = root;
    }

    /// <summary>
    /// Closes the comment box, adding what was written to the review so it isn't lost. The box never
    /// stays open across a submit, which would bring a sent comment back as an unsent one.
    /// </summary>
    internal void Keep()
    {
        if (_editing >= 0 && _text.Text.Trim().Length > 0) Save(_text.Text);
        else CloseComposer();
    }

    internal async Task ShowAsync(ReviewStore review, PullFile? file)
    {
        Keep();
        var generation = ++_generation;
        _review = review;
        _rows = [];
        _list.ItemsSource = null;
        _note.Text = file is { Patch: null } ? "No text to show: the file is binary, too large, or only renamed." : "";
        if (file?.Patch is null) return;
        try
        {
            // Parsed and coloured off the UI thread; a file left meanwhile is dropped.
            var (diff, tokens) = await Task.Run(() =>
            {
                var parsed = file.Diff(MaxLines)!;
                return (parsed, SyntaxHighlighter.Tokens(parsed, file.Path));
            });
            if (generation != _generation) return;
            _tokens = tokens;
            var comments = review.Comments.Where(c => c.Path == file.Path)
                .OrderBy(c => c.Created).ToList();
            var byLine = comments.Where(c => c.Anchor is not null).ToLookup(c => c.Anchor!.Value);
            var placed = new HashSet<ReviewComment>(ReferenceEqualityComparer.Instance);
            var rows = new List<Row>();
            foreach (var line in diff.Lines)
            {
                var anchor = LineAnchor.For(file.Path, line);
                // A comment on the old side of an unchanged line is shown on that line too.
                var here = anchor is { } a ? byLine[a].ToList() : [];
                if (line.Kind == DiffLineKind.Context && line.OldNumber is { } old)
                    here.AddRange(byLine[new LineAnchor(file.Path, old, DiffSide.Left)]);
                foreach (var comment in here) placed.Add(comment);
                rows.Add(new Row(line, anchor, here));
            }
            var elsewhere = comments.Where(c => !placed.Contains(c)).ToList();
            if (elsewhere.Count > 0) rows.Insert(0, new Row(null, null, elsewhere));
            _rows = new ObservableCollection<Row>(rows);
            _list.ItemsSource = _rows;
            if (diff.IsTruncated) _note.Text = "This file is too long to show all of it. Open it on the web.";        }
        catch (Exception e)
        {
            Trace.TraceWarning($"Showing a pull request file failed: {e.GetType().Name}");
            if (generation == _generation) _note.Text = "This file couldn’t be shown.";
        }
    }

    private DraftComment? Draft(LineAnchor anchor) => _review?.Drafts.FirstOrDefault(d => d.Anchor == anchor);

    private void Edit(int index)
    {
        if (index < 0 || _rows[index].Anchor is not { } anchor) return;
        Keep();
        _editing = index;
        var draft = Draft(anchor);
        _target.Text = $"{anchor.Path}, {(anchor.Side == DiffSide.Left ? "removed line" : "line")} {anchor.Line}";
        _text.Text = draft?.Body ?? "";
        _remove.Visibility = draft is null ? Visibility.Collapsed : Visibility.Visible;
        _composer.Visibility = Visibility.Visible;
        _text.Focus(FocusState.Programmatic);
    }

    private void Save(string text)
    {
        if (_review is not { } review || _editing < 0 || _rows[_editing].Anchor is not { } anchor) return;
        var index = _editing;
        CloseComposer();
        review.SetDraft(anchor, text);
        // Replacing the one row redraws it without moving the list.
        _rows[index] = _rows[index] with { };
    }

    private void CloseComposer()
    {
        _editing = -1;
        _text.Text = "";
        _composer.Visibility = Visibility.Collapsed;
    }

    private string Spoken(Row row)
    {
        if (row.Line is not { } line) return $"{row.Comments.Count} comments on lines that have changed";
        var kind = line.Kind switch
        {
            DiffLineKind.Addition => "Added line", DiffLineKind.Deletion => "Removed line", _ => "Line",
        };
        var said = row.Comments.Count > 0 ? $", {row.Comments.Count} comments" : "";
        if (row.Anchor is { } a && Draft(a) is not null) said += ", your unsent comment";
        return row.Anchor is { } anchor ? $"{kind} {anchor.Line}: {line.Text}{said}" : line.Raw;
    }

    private void Fill(StackPanel panel, Row row)
    {
        panel.Children.Clear();
        if (row.Line is { } line)
        {
            var grid = new Grid
            {
                Background = DiffRowView.LineFill(line),
                ColumnDefinitions =
                {
                    new ColumnDefinition { Width = new GridLength(44) }, new ColumnDefinition { Width = new GridLength(44) },
                    new ColumnDefinition(),
                },
            };
            var code = new TextBlock { FontFamily = Mono, FontSize = 12, TextWrapping = TextWrapping.Wrap };
            DiffRowView.Fill(code, line, _tokens.GetValueOrDefault(line.Id), ActualTheme != ElementTheme.Light,
                line.Kind switch { DiffLineKind.Addition => "+ ", DiffLineKind.Deletion => "- ", DiffLineKind.Context => "  ", _ => "" });
            FrameworkElement[] cells = [Number(line.OldNumber), Number(line.NewNumber), code];
            for (var i = 0; i < cells.Length; i++)
            {
                Grid.SetColumn(cells[i], i);
                grid.Children.Add(cells[i]);
            }
            panel.Children.Add(grid);
        }
        else
        {
            panel.Children.Add(Ui.Text("On lines that have changed since", 12, bold: true));
        }
        foreach (var comment in row.Comments)
            panel.Children.Add(Note($"{comment.Author} · {Ui.Ago(comment.Created)}", MarkdownView.Create(comment.Body)));
        if (row.Anchor is { } anchor && Draft(anchor) is { } draft)
            panel.Children.Add(Note("Your comment · not sent yet", Ui.Text(draft.Body, 12.5)));
    }

    private static TextBlock Number(int? number) => new()
    {
        Text = number?.ToString() ?? "", FontFamily = Mono, FontSize = 11.5, Opacity = 0.5,
        TextAlignment = TextAlignment.Right, Padding = new Thickness(0, 0, 8, 0),
    };

    private static Border Note(string heading, UIElement content) => new()
    {
        CornerRadius = new CornerRadius(8), BorderThickness = new Thickness(1), Padding = new Thickness(12, 8, 12, 8),
        Margin = new Thickness(88, 4, 8, 6), BorderBrush = Ui.Theme("PillBorderBrush"),
        Child = new StackPanel { Spacing = 4, Children = { Ui.Text(heading, 11.5, secondary: true), content } },
    };
}
