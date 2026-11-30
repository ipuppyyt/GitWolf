using System.ComponentModel;
using System.Diagnostics;
using GitWolf.Core;

namespace GitWolf.Store;

/// <summary>
/// Reviewing one pull request: its files, line comments and reviewers, and the comments not yet sent.
/// UI thread only. Loaded when the review is opened, not with the list.
/// </summary>
public sealed class ReviewStore(Func<Task<ProviderConnection?>> connect) : INotifyPropertyChanged
{
    private sealed record Unsent(string HeadSha, List<DraftComment> Comments, string Summary);

    // Kept per pull request, so closing the review or looking at another one loses nothing.
    private readonly Dictionary<int, Unsent> _unsent = [];
    private int _generation;

    public event PropertyChangedEventHandler? PropertyChanged;

    public CollabItem? Item { get; private set; }
    public IReadOnlyList<PullFile> Files { get; private set; } = [];
    public IReadOnlyList<ReviewComment> Comments { get; private set; } = [];
    public IReadOnlyList<PullReview> Reviews { get; private set; } = [];
    public IReadOnlyList<string> RequestedReviewers { get; private set; } = [];
    public IReadOnlyList<string> Candidates { get; private set; } = [];
    public bool IsTruncated { get; private set; }
    public bool IsLoading { get; private set; }
    public bool IsWorking { get; private set; }
    public string? Error { get; private set; }
    public string? ActionError { get; private set; }
    /// <summary>Unsent line comments were discarded because the pull request has new commits.</summary>
    public bool DroppedDrafts { get; private set; }

    private Unsent? Current => Item is { } item ? _unsent.GetValueOrDefault(item.Number) : null;
    public IReadOnlyList<DraftComment> Drafts => Current?.Comments ?? [];

    public string Summary
    {
        get => Current?.Summary ?? "";
        set
        {
            if (Item is { } item && Current is { } unsent) _unsent[item.Number] = unsent with { Summary = value };
        }
    }

    /// <summary>Adds or replaces the unsent comment on a line; empty text removes it.</summary>
    public void SetDraft(LineAnchor anchor, string text)
    {
        if (Current is not { } unsent) return;
        var index = unsent.Comments.FindIndex(c => c.Anchor == anchor);
        if (text.Trim().Length == 0)
        {
            if (index < 0) return;
            unsent.Comments.RemoveAt(index);
        }
        else if (index < 0) unsent.Comments.Add(new DraftComment(anchor, text.Trim()));
        else unsent.Comments[index] = new DraftComment(anchor, text.Trim());
        Notify();
    }

    public async Task OpenAsync(CollabItem item)
    {
        var generation = ++_generation;
        var unsent = _unsent.GetValueOrDefault(item.Number);
        // Line numbers belong to the commit they were written on.
        DroppedDrafts = unsent is not null && unsent.HeadSha != item.HeadSha && unsent.Comments.Count > 0;
        if (unsent is null || unsent.HeadSha != item.HeadSha)
            _unsent[item.Number] = new Unsent(item.HeadSha, [], unsent?.Summary ?? "");
        Item = item;
        (Files, Comments, Reviews, RequestedReviewers, Candidates) = ([], [], [], [], []);
        (IsTruncated, IsLoading, Error, ActionError) = (false, true, null, null);
        Notify();
        var (signedIn, provider) = (false, "provider");
        try
        {
            if (await connect() is not { } connection)
                throw ProviderException.Unsupported("This repository’s remote isn’t on a supported hosting provider.");
            (signedIn, provider) = (connection.SignedIn, connection.Client.Account.Kind.Title());
            var (client, path, number) = (connection.Client, connection.Path, item.Number);
            var files = Task.Run(() => client.PullFilesAsync(path, number));
            var comments = Task.Run(() => client.ReviewCommentsAsync(path, number));
            var reviews = Task.Run(() => client.ReviewsAsync(path, number));
            var requested = Task.Run(() => client.RequestedReviewersAsync(path, number));
            await Task.WhenAll(files, comments, reviews, requested);
            if (generation != _generation) return;
            (Files, Comments, Reviews) = (files.Result.Items, comments.Result.Items, reviews.Result.Items);
            IsTruncated = files.Result.IsTruncated || comments.Result.IsTruncated || reviews.Result.IsTruncated;
            RequestedReviewers = requested.Result;
            if (connection.SignedIn) await LoadCandidatesAsync(client, path, generation);
        }
        catch (ProviderException e)
        {
            Trace.TraceWarning($"Loading a review failed (HTTP {e.Status}).");
            if (generation == _generation)
                Error = CollabStore.Describe(e, signedIn, provider);
        }
        finally
        {
            if (generation == _generation)
            {
                IsLoading = false;
                Notify();
            }
        }
    }

    /// <summary>Without the list nobody can be asked, but the review itself still works.</summary>
    private async Task LoadCandidatesAsync(ProviderClient client, string path, int generation)
    {
        try
        {
            var candidates = await Task.Run(() => client.ReviewerCandidatesAsync(path));
            if (generation == _generation) Candidates = candidates;
        }
        catch (ProviderException e)
        {
            Trace.TraceWarning($"Listing reviewers failed (HTTP {e.Status}).");
        }
    }

    /// <summary>Changes the server: the UI must confirm first.</summary>
    public Task<bool> SubmitAsync(ReviewVerdict verdict, string summary)
    {
        if (Item is not { } item) return Task.FromResult(false);
        Summary = summary;
        var drafts = Drafts.ToList();
        return ActAsync(async (client, path) =>
        {
            await client.SubmitReviewAsync(path, item.Number, item.HeadSha, verdict, summary, drafts);
        }, () =>
        {
            // Sent: it must not be offered for sending again.
            _unsent[item.Number] = new Unsent(item.HeadSha, [], "");
            // Another pull request may have been opened meanwhile; it stays on screen.
            return Item?.Number == item.Number ? OpenAsync(item) : Task.CompletedTask;
        });
    }

    /// <summary>Only the reviewers are read again, so the diff stays where it was.</summary>
    public Task<bool> SetReviewerAsync(string login, bool requested)
    {
        if (Item is not { } item) return Task.FromResult(false);
        List<string> now = [];
        return ActAsync(async (client, path) =>
        {
            await client.SetReviewerAsync(path, item.Number, login, requested);
            now = await client.RequestedReviewersAsync(path, item.Number);
        }, () =>
        {
            if (Item?.Number == item.Number) RequestedReviewers = now;
            return Task.CompletedTask;
        });
    }

    private async Task<bool> ActAsync(Func<ProviderClient, string, Task> work, Func<Task> done)
    {
        if (IsWorking || IsLoading || Item is not { } item) return false;
        IsWorking = true;
        ActionError = null;
        Notify();
        try
        {
            if (await connect() is not { SignedIn: true } connection)
            {
                ActionError = "Add an account for this host in Settings → Accounts.";
                return false;
            }
            await Task.Run(() => work(connection.Client, connection.Path));
            await done();
            return true;
        }
        catch (ProviderException e)
        {
            ActionError = e.Message;
            return false;
        }
        finally
        {
            IsWorking = false;
            Notify();
        }
    }

    /// <summary>Forgets everything, including unsent comments, when the account or the remote changed.</summary>
    public void Reset()
    {
        _generation++;
        _unsent.Clear();
        Item = null;
        (Files, Comments, Reviews, RequestedReviewers, Candidates) = ([], [], [], [], []);
        (IsTruncated, IsLoading, DroppedDrafts, Error, ActionError) = (false, false, false, null, null);
        Notify();
    }

    private void Notify() => PropertyChanged?.Invoke(this, new PropertyChangedEventArgs(null));
}
