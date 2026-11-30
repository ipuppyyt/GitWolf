using System.ComponentModel;
using System.Diagnostics;
using GitWolf.App.Views;
using GitWolf.Core;
using GitWolf.Store;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;

namespace GitWolf.App.Services;

/// <summary>Reading a pull request's changes, commenting on lines, submitting a review and asking reviewers.</summary>
internal static class ReviewDialog
{
    /// <returns>Whether a review was sent or reviewers changed, so the list is worth reloading.</returns>
    public static async Task<bool> ShowAsync(XamlRoot root, ReviewStore review, CollabItem item)
    {
        var changed = false;
        var width = Math.Clamp(root.Size.Width - 160, 560, 1200);
        var height = Math.Clamp(root.Size.Height - 420, 200, 700);
        var dialog = new ContentDialog
        {
            RequestedTheme = (root.Content as FrameworkElement)?.ActualTheme ?? ElementTheme.Default,
            XamlRoot = root, Title = $"Review #{item.Number}: {item.Title}", CloseButtonText = "Close",
        };
        dialog.Resources["ContentDialogMaxWidth"] = 1300d;

        var loading = new ProgressBar { IsIndeterminate = true };
        var messages = new StackPanel { Spacing = 4 };
        var history = Ui.Text("", 12, secondary: true);
        history.MaxLines = 3;
        history.TextTrimming = TextTrimming.CharacterEllipsis;
        var reviewers = new DropDownButton { Content = "Reviewers" };
        var files = new ListView { Width = 240 };
        AutomationProperties.SetName(files, "Changed files");
        var diff = new ReviewDiffView();
        var summary = new TextBox
        {
            PlaceholderText = "Review summary (Markdown)", AcceptsReturn = true, TextWrapping = TextWrapping.Wrap,
            MinHeight = 56, MaxHeight = 100,
        };
        AutomationProperties.SetName(summary, "Review summary");
        var verdict = new ComboBox { MinWidth = 170 };
        verdict.Items.Add("Comment");
        verdict.Items.Add("Approve");
        verdict.Items.Add("Request changes");
        verdict.SelectedIndex = 0;
        AutomationProperties.SetName(verdict, "Verdict");
        var count = Ui.Text("", 12, secondary: true, wrap: false);
        count.VerticalAlignment = VerticalAlignment.Center;
        var submit = new Button { Content = "Submit review" };

        // Dialogs can't be stacked, so the confirmation is a flyout on the button.
        var question = Ui.Text("", 13);
        question.MaxWidth = 300;
        var flyout = new Flyout();
        var send = Ui.Button("Submit", () =>
        {
            flyout.Hide();
            _ = SubmitAsync();
        });
        flyout.Content = new StackPanel { Spacing = 10, Children = { question, send } };
        flyout.Opening += (_, _) =>
        {
            diff.Keep();
            question.Text = $"Send “{verdict.SelectedItem}” with {CountLabel.Text(review.Drafts.Count, "line comment")} "
                + $"to #{item.Number}? Others will see it.";
        };
        submit.Flyout = flyout;

        async Task SubmitAsync()
        {
            if (!await review.SubmitAsync((ReviewVerdict)verdict.SelectedIndex, summary.Text)) return;
            changed = true;
            summary.Text = review.Summary;
            verdict.SelectedIndex = 0;
        }

        IReadOnlyList<PullFile>? shownFiles = null;
        (IReadOnlyList<string>, IReadOnlyList<string>)? shownReviewers = null;
        files.SelectionChanged += (_, _) =>
            _ = diff.ShowAsync(review, files.SelectedItem is FrameworkElement { Tag: PullFile file } ? file : null);
        summary.TextChanged += (_, _) => review.Summary = summary.Text;

        void Render()
        {
            loading.Visibility = review.IsLoading || review.IsWorking ? Visibility.Visible : Visibility.Collapsed;
            submit.IsEnabled = !review.IsLoading && !review.IsWorking && review.Error is null;
            // Nothing is written while a review is on its way: it would be cleared with the sent one.
            summary.IsEnabled = verdict.IsEnabled = diff.IsEnabled = !review.IsWorking;
            count.Text = review.Drafts.Count == 0 ? "Choose a line to comment on it"
                : CountLabel.Text(review.Drafts.Count, "unsent line comment");

            messages.Children.Clear();
            if (review.Error is { } error)
            {
                messages.Children.Add(Ui.Error(error));
                messages.Children.Add(Ui.Button("Try again", () => _ = review.OpenAsync(item)));
            }
            if (review.ActionError is { } failure) messages.Children.Add(Ui.Error(failure));
            if (review.DroppedDrafts)
                messages.Children.Add(Ui.Error("New commits were pushed, so your unsent line comments were removed."));
            if (review.IsTruncated)
                messages.Children.Add(Ui.Text("This pull request is too large to show all of it. Open it on the web.", 12));

            history.Text = string.Join('\n', review.Reviews.TakeLast(3).Select(r =>
                $"{r.Author}: {r.StateTitle} {Ui.Ago(r.Submitted)}"
                + (r.Body.Trim().Length > 0 ? $" · {r.Body.ReplaceLineEndings(" ")}" : "")));

            reviewers.IsEnabled = !review.IsWorking && !review.IsLoading
                && (review.Candidates.Count > 0 || review.RequestedReviewers.Count > 0);
            reviewers.Content = review.RequestedReviewers.Count == 0 ? "Reviewers"
                : $"Reviewers: {string.Join(", ", review.RequestedReviewers)}";
            if (shownReviewers != (review.Candidates, review.RequestedReviewers))
            {
                shownReviewers = (review.Candidates, review.RequestedReviewers);
                var menu = new MenuFlyout();
                // The author can't review their own pull request.
                foreach (var login in review.RequestedReviewers.Union(review.Candidates).Where(l => l != item.Author))
                {
                    var toggle = new ToggleMenuFlyoutItem { Text = login, IsChecked = review.RequestedReviewers.Contains(login) };
                    toggle.Click += async (_, _) =>
                    {
                        if (await review.SetReviewerAsync(login, toggle.IsChecked)) changed = true;
                        else toggle.IsChecked = review.RequestedReviewers.Contains(login);
                    };
                    menu.Items.Add(toggle);
                }
                reviewers.Flyout = menu;
            }

            if (ReferenceEquals(shownFiles, review.Files)) return;
            shownFiles = review.Files;
            var selected = (files.SelectedItem as FrameworkElement)?.Tag as PullFile;
            files.Items.Clear();
            foreach (var file in review.Files) files.Items.Add(FileRow(file, review));
            if (files.Items.Count > 0)
                files.SelectedIndex = Math.Max(0, review.Files.ToList().FindIndex(f => f.Path == selected?.Path));
        }

        void OnChanged(object? sender, PropertyChangedEventArgs e) => Render();

        var panes = new Grid
        {
            Height = height, ColumnSpacing = 10,
            ColumnDefinitions = { new ColumnDefinition { Width = GridLength.Auto }, new ColumnDefinition() },
            Children = { files, diff },
        };
        Grid.SetColumn(diff, 1);
        dialog.Content = new StackPanel
        {
            Width = width, Spacing = 8,
            Children = { loading, messages, reviewers, history, panes, summary, Ui.Row(8, verdict, submit, count) },
        };

        review.PropertyChanged += OnChanged;
        try
        {
            var opening = review.OpenAsync(item);
            summary.Text = review.Summary;
            Render();
            await dialog.ShowAsync();
            // A comment still in the box is kept with the other unsent ones.
            diff.Keep();
            await opening;
        }
        catch (Exception e)
        {
            Trace.TraceWarning($"The review failed: {e.GetType().Name}");
        }
        finally
        {
            review.PropertyChanged -= OnChanged;
        }
        return changed;
    }

    private static StackPanel FileRow(PullFile file, ReviewStore review)
    {
        var comments = review.Comments.Count(c => c.Path == file.Path);
        var detail = $"{file.Status} · +{file.Additions} −{file.Deletions}"
            + (comments > 0 ? $" · {CountLabel.Text(comments, "comment")}" : "");
        var name = Ui.Text(file.Path[(file.Path.LastIndexOf('/') + 1)..], 13, wrap: false);
        var row = new StackPanel
        {
            Tag = file, Padding = new Thickness(0, 4, 0, 4),
            Children = { name, Ui.Text(detail, 11.5, secondary: true, wrap: false) },
        };
        ToolTipService.SetToolTip(row, file.PreviousPath is { } old ? $"{old} → {file.Path}" : file.Path);
        AutomationProperties.SetName(row, $"{file.Path}, {detail}");
        return row;
    }
}
