using System.Net;
using System.Text;
using System.Text.Json;
using GitWolf.Core;
using GitWolf.Store;
using Xunit;

namespace GitWolf.Core.Tests;

public sealed class PullReviewTests
{
    private sealed record Sent(string Method, string Url, string Body);

    private static ProviderClient Client(
        Func<Sent, string> reply, List<Sent> log, ProviderKind kind = ProviderKind.GitHub,
        Func<Sent, HttpStatusCode>? status = null) =>
        new(new ProviderAccount(kind, kind.DefaultHost(), "me"), "secret", async request =>
        {
            var sent = new Sent(request.Method.Method, request.RequestUri!.PathAndQuery,
                request.Content is null ? "" : await request.Content.ReadAsStringAsync());
            lock (log) log.Add(sent);
            return (Encoding.UTF8.GetBytes(reply(sent)), status?.Invoke(sent) ?? HttpStatusCode.OK);
        });

    [Fact]
    public async Task FilesArePagedAndPatchesBecomeNumberedLines()
    {
        var log = new List<Sent>();
        var full = "[" + string.Join(',', Enumerable.Range(0, 100).Select(i => $$"""{"filename":"f{{i}}"}""")) + "]";
        var client = Client(s => s.Url.EndsWith("page=1", StringComparison.Ordinal) ? full
            : """[{"filename":"a.txt","status":"modified","additions":1,"deletions":1,"patch":"@@ -3,2 +3,2 @@\n same\n-old\n+new"}]""", log);

        var files = await client.PullFilesAsync("o/r", 7);

        Assert.False(files.IsTruncated);
        Assert.Equal(101, files.Items.Count);
        Assert.Equal("/repos/o/r/pulls/7/files?per_page=100&page=2", log[1].Url);
        Assert.Null(files.Items[0].Diff(100));
        var lines = files.Items[^1].Diff(100)!.Lines;
        Assert.Null(LineAnchor.For("a.txt", lines[0]));
        Assert.Equal(new LineAnchor("a.txt", 3, DiffSide.Right), LineAnchor.For("a.txt", lines[1]));
        Assert.Equal(new LineAnchor("a.txt", 4, DiffSide.Left), LineAnchor.For("a.txt", lines[2]));
        Assert.Equal(new LineAnchor("a.txt", 4, DiffSide.Right), LineAnchor.For("a.txt", lines[3]));
    }

    [Fact]
    public async Task OutdatedCommentsHaveNoLineAndPendingReviewsAreLeftOut()
    {
        var client = Client(s => s.Url.Contains("/comments", StringComparison.Ordinal)
            ? """[{"id":1,"path":"a","body":"x","line":5,"side":"LEFT","user":{"login":"sam"}},{"id":2,"path":"a","body":"y","line":null}]"""
            : """[{"id":3,"state":"PENDING"},{"id":4,"state":"APPROVED","user":{"login":"sam"}}]""", []);

        var comments = (await client.ReviewCommentsAsync("o/r", 1)).Items;
        var review = Assert.Single((await client.ReviewsAsync("o/r", 1)).Items);

        Assert.Equal(new LineAnchor("a", 5, DiffSide.Left), comments[0].Anchor);
        Assert.Null(comments[1].Anchor);
        Assert.Equal("Approved", review.StateTitle);
    }

    [Fact]
    public async Task AReviewIsOneRequestForTheCommitThatWasRead()
    {
        var log = new List<Sent>();
        await Client(_ => "{}", log).SubmitReviewAsync("o/r", 2, "abc", ReviewVerdict.RequestChanges, " fix ",
            [new DraftComment(new LineAnchor("a.txt", 4, DiffSide.Left), "why?")]);

        var sent = Assert.Single(log);
        Assert.Equal(("POST", "/repos/o/r/pulls/2/reviews"), (sent.Method, sent.Url));
        using var json = JsonDocument.Parse(sent.Body);
        var root = json.RootElement;
        Assert.Equal("abc", root.GetProperty("commit_id").GetString());
        Assert.Equal("REQUEST_CHANGES", root.GetProperty("event").GetString());
        Assert.Equal("fix", root.GetProperty("body").GetString());
        var comment = root.GetProperty("comments")[0];
        Assert.Equal("LEFT", comment.GetProperty("side").GetString());
        Assert.Equal(4, comment.GetProperty("line").GetInt32());
    }

    [Theory]
    [InlineData(ReviewVerdict.RequestChanges, "", "abc")]
    [InlineData(ReviewVerdict.Comment, " ", "abc")]
    [InlineData(ReviewVerdict.Approve, "", "")]
    public async Task IncompleteReviewsAreNotSent(ReviewVerdict verdict, string body, string head)
    {
        var log = new List<Sent>();
        await Assert.ThrowsAsync<ProviderException>(
            () => Client(_ => "{}", log).SubmitReviewAsync("o/r", 2, head, verdict, body, []));
        Assert.Empty(log);
    }

    [Fact]
    public async Task ARefusedReviewSaysWhy()
    {
        var client = Client(_ => """{"message":"Unprocessable Entity","errors":["Can not approve your own pull request"]}""",
            [], status: _ => HttpStatusCode.UnprocessableEntity);
        var error = await Assert.ThrowsAsync<ProviderException>(
            () => client.SubmitReviewAsync("o/r", 2, "abc", ReviewVerdict.Approve, "", []));
        Assert.Contains("your own pull request", error.Message);
    }

    [Fact]
    public async Task OtherProvidersAreRefusedWithoutARequest()
    {
        var log = new List<Sent>();
        var client = Client(_ => "[]", log, ProviderKind.GitLab);
        await Assert.ThrowsAsync<ProviderException>(() => client.PullFilesAsync("o/r", 1));
        Assert.Empty(await client.ReviewerCandidatesAsync("o/r"));
        Assert.Empty(log);
    }

    [Fact]
    public async Task ReviewersAreAskedAndWithdrawn()
    {
        var log = new List<Sent>();
        var client = Client(s => s.Method == "GET" ? """{"users":[{"login":"sam"}],"teams":[]}""" : "{}", log);
        Assert.Equal(["sam"], await client.RequestedReviewersAsync("o/r", 3));
        await client.SetReviewerAsync("o/r", 3, "kim", true);
        await client.SetReviewerAsync("o/r", 3, "kim", false);
        Assert.Equal(["GET", "POST", "DELETE"], log.Select(s => s.Method));
        Assert.Equal("""{"reviewers":["kim"]}""", log[2].Body);
    }

    private static ReviewStore Store(List<Sent> log, Func<HttpStatusCode>? submit = null)
    {
        var client = Client(s => s.Url.Contains("requested_reviewers", StringComparison.Ordinal) ? """{"users":[]}"""
            : s.Method == "GET" ? "[]" : """{"message":"no"}""", log,
            status: s => s.Method == "POST" ? submit?.Invoke() ?? HttpStatusCode.OK : HttpStatusCode.OK);
        return new ReviewStore(() => Task.FromResult<ProviderConnection?>(new(client, "o/r", true)));
    }

    private static CollabItem Pull(string head) => new() { Number = 1, Title = "t", HeadSha = head };

    [Fact]
    public async Task DraftsSurviveAFailedSubmitAndGoAfterASuccessfulOne()
    {
        var code = HttpStatusCode.InternalServerError;
        var store = Store([], () => code);
        await store.OpenAsync(Pull("a"));
        store.SetDraft(new LineAnchor("f", 1, DiffSide.Right), "note");

        Assert.False(await store.SubmitAsync(ReviewVerdict.Comment, ""));
        Assert.Single(store.Drafts);
        Assert.NotNull(store.ActionError);

        code = HttpStatusCode.OK;
        Assert.True(await store.SubmitAsync(ReviewVerdict.Comment, ""));
        Assert.Empty(store.Drafts);
    }

    [Fact]
    public async Task DraftsAreKeptPerCommit()
    {
        var store = Store([]);
        var anchor = new LineAnchor("f", 1, DiffSide.Right);
        await store.OpenAsync(Pull("a"));
        store.SetDraft(anchor, "note");

        await store.OpenAsync(Pull("a"));
        Assert.Single(store.Drafts);
        Assert.False(store.DroppedDrafts);

        // New commits move lines, so old line numbers could land on the wrong code.
        await store.OpenAsync(Pull("b"));
        Assert.Empty(store.Drafts);
        Assert.True(store.DroppedDrafts);
    }
}
