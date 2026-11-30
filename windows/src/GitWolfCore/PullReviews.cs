using System.Text;
using System.Text.Json;

namespace GitWolf.Core;

/// <summary>What a review says about the pull request as a whole.</summary>
public enum ReviewVerdict { Comment, Approve, RequestChanges }

/// <summary>The version of a file a line comment is on: before the change, or after it.</summary>
public enum DiffSide { Left, Right }

/// <summary>A file a pull request changes. <see cref="Patch"/> is null for binary and very large files.</summary>
public sealed record PullFile(string Path, string? PreviousPath, string Status, int Additions, int Deletions, string? Patch)
{
    public FileDiff? Diff(int maxLines) =>
        Patch is null ? null : DiffParser.Parse(Encoding.UTF8.GetBytes(Patch), maxLines);
}

/// <summary>A line of the diff that a comment can be attached to.</summary>
public readonly record struct LineAnchor(string Path, int Line, DiffSide Side)
{
    /// <summary>Removed lines belong to the old file, everything else to the new one.</summary>
    public static LineAnchor? For(string path, DiffLine line) => line switch
    {
        { Kind: DiffLineKind.Deletion, OldNumber: { } old } => new(path, old, DiffSide.Left),
        { Kind: DiffLineKind.Addition or DiffLineKind.Context, NewNumber: { } added } => new(path, added, DiffSide.Right),
        _ => null,
    };
}

/// <summary>A line comment already on the server. <see cref="Anchor"/> is null once its line has changed.</summary>
public sealed record ReviewComment(
    string Id, string Author, string Body, DateTimeOffset? Created, string Path, LineAnchor? Anchor);

/// <summary>A line comment written here and not yet sent.</summary>
public sealed record DraftComment(LineAnchor Anchor, string Body);

/// <summary>A review someone submitted. <see cref="State"/> is GitHub's word, such as APPROVED.</summary>
public sealed record PullReview(string Id, string Author, string State, string Body, DateTimeOffset? Submitted)
{
    public string StateTitle => State switch
    {
        "APPROVED" => "Approved",
        "CHANGES_REQUESTED" => "Requested changes",
        "DISMISSED" => "Dismissed",
        _ => "Commented",
    };
}

/// <summary>A list the server pages, with whether it held more than was read.</summary>
public sealed record Paged<T>(IReadOnlyList<T> Items, bool IsTruncated);

public sealed partial class ProviderClient
{
    private const int ReviewPageSize = 100;
    private const int ReviewMaxPages = 10;

    /// <summary>Reviews, line comments and reviewers are GitHub only for now.</summary>
    public bool SupportsReviews => Account.Kind == ProviderKind.GitHub;

    private string PullUrl(string repoPath, int number)
    {
        if (!SupportsReviews)
            throw ProviderException.Unsupported($"Reviewing isn’t supported for {Account.Kind.Title()} yet.");
        return $"{Repo(repoPath)}/pulls/{number}";
    }

    private async Task<Paged<T>> ReviewPagesAsync<T>(string url, Func<JsonElement, T?> parse) where T : class
    {
        var result = new List<T>();
        for (var page = 1; page <= ReviewMaxPages; page++)
        {
            var rows = ArrayOf(await FetchAsync($"{url}?per_page={ReviewPageSize}&page={page}"));
            result.AddRange(rows.Select(parse).OfType<T>());
            if (rows.Count < ReviewPageSize) return new Paged<T>(result, false);
        }
        return new Paged<T>(result, true);
    }

    public Task<Paged<PullFile>> PullFilesAsync(string repoPath, int number) =>
        ReviewPagesAsync(PullUrl(repoPath, number) + "/files", r =>
            GetString(r, "filename") is { Length: > 0 } path
                ? new PullFile(path, GetString(r, "previous_filename"), GetString(r, "status") ?? "modified",
                    GetInt(r, "additions") ?? 0, GetInt(r, "deletions") ?? 0, GetString(r, "patch"))
                : null);

    public Task<Paged<ReviewComment>> ReviewCommentsAsync(string repoPath, int number) =>
        ReviewPagesAsync(PullUrl(repoPath, number) + "/comments", r =>
        {
            if (GetString(r, "path") is not { } path || GetString(r, "body") is not { } body) return null;
            var side = GetString(r, "side") == "LEFT" ? DiffSide.Left : DiffSide.Right;
            LineAnchor? anchor = GetInt(r, "line") is { } line ? new LineAnchor(path, line, side) : null;
            return new ReviewComment(Property(r, "id")?.ToString() ?? "", Nested(r, "user", "login"), body,
                Iso(GetString(r, "created_at")), path, anchor);
        });

    public Task<Paged<PullReview>> ReviewsAsync(string repoPath, int number) =>
        ReviewPagesAsync(PullUrl(repoPath, number) + "/reviews", r =>
            // A pending review is the user's own unsent one; it isn't part of the conversation.
            GetString(r, "state") is { } state && state != "PENDING"
                ? new PullReview(Property(r, "id")?.ToString() ?? "", Nested(r, "user", "login"), state,
                    GetString(r, "body") ?? "", Iso(GetString(r, "submitted_at")))
                : null);

    /// <summary>
    /// Sends a review and its line comments in one request, so either all of it arrives or none of it.
    /// <paramref name="headSha"/> is the commit that was read: the review counts for that one, not for
    /// anything pushed since.
    /// </summary>
    public async Task SubmitReviewAsync(
        string repoPath, int number, string headSha, ReviewVerdict verdict, string body,
        IReadOnlyList<DraftComment> comments)
    {
        var url = PullUrl(repoPath, number) + "/reviews";
        if (headSha.Length == 0)
            throw ProviderException.Unsupported("Reload the pull request before reviewing it.");
        if (comments.Any(c => c.Anchor.Line < 1 || c.Anchor.Path.Length == 0 || c.Body.Trim().Length == 0))
            throw ProviderException.Unsupported("A line comment is empty or isn’t on a line.");
        var empty = body.Trim().Length == 0;
        if (verdict == ReviewVerdict.RequestChanges && empty)
            throw ProviderException.Unsupported("Say what should change in the review summary.");
        if (verdict == ReviewVerdict.Comment && empty && comments.Count == 0)
            throw ProviderException.Unsupported("Write a summary or comment on a line first.");

        await SendAsync(HttpMethod.Post, url, new Dictionary<string, object>
        {
            ["commit_id"] = headSha,
            ["event"] = verdict switch
            {
                ReviewVerdict.Approve => "APPROVE",
                ReviewVerdict.RequestChanges => "REQUEST_CHANGES",
                _ => "COMMENT",
            },
            ["body"] = body.Trim(),
            ["comments"] = comments.Select(c => new
            {
                path = c.Anchor.Path, line = c.Anchor.Line,
                side = c.Anchor.Side == DiffSide.Left ? "LEFT" : "RIGHT", body = c.Body.Trim(),
            }).ToList(),
        });
    }

    /// <summary>People asked to review who haven't yet. Teams aren't listed.</summary>
    public async Task<List<string>> RequestedReviewersAsync(string repoPath, int number)
    {
        using var doc = ParseJson(await FetchAsync(PullUrl(repoPath, number) + "/requested_reviewers"));
        return Items(doc.RootElement, "users").Select(u => GetString(u, "login")).OfType<string>().ToList();
    }

    /// <summary>People who can be asked to review (the first 100).</summary>
    public async Task<List<string>> ReviewerCandidatesAsync(string repoPath) =>
        SupportsReviews
            ? ArrayOf(await FetchAsync($"{Repo(repoPath)}/assignees?per_page={ReviewPageSize}"))
                .Select(u => GetString(u, "login")).OfType<string>().ToList()
            : [];

    public async Task SetReviewerAsync(string repoPath, int number, string login, bool requested)
    {
        var url = PullUrl(repoPath, number) + "/requested_reviewers";
        await SendAsync(requested ? HttpMethod.Post : HttpMethod.Delete, url, new { reviewers = new[] { login } });
    }
}
