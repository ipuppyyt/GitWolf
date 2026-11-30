using GitWolf.Core;
using Xunit;

namespace GitWolfCore.Tests;

public sealed class StatusSnapshotTests : IDisposable
{
    private readonly string _dir = Directory.CreateTempSubdirectory("gitwolf-partial-").FullName;

    public void Dispose()
    {
        foreach (var file in Directory.EnumerateFiles(_dir, "*", SearchOption.AllDirectories))
            File.SetAttributes(file, FileAttributes.Normal);
        Directory.Delete(_dir, recursive: true);
    }

    private async Task<GitRunner> CreateAsync()
    {
        var git = new GitRunner(_dir);
        await git.RunAsync(["init", "-b", "main"]);
        await CommitAsync(git, "base");
        return git;
    }

    private static Task CommitAsync(GitRunner git, string message) => git.RunAsync(
        ["-c", "user.name=T", "-c", "user.email=t@example.invalid", "commit", "--allow-empty", "-m", message]);

    [Fact]
    public async Task WorkingFileChangesKeepTheHistoryAlreadyRead()
    {
        await CreateAsync();
        var repo = new GitRepository(_dir);
        var first = await repo.SnapshotAsync(100);
        File.WriteAllText(Path.Combine(_dir, "new.txt"), "x");

        var next = await repo.StatusSnapshotAsync(first);

        Assert.NotNull(next);
        Assert.Single(next.Status.Untracked);
        Assert.Same(first.Commits, next.Commits);
        Assert.Same(first.LocalBranches, next.LocalBranches);
    }

    [Fact]
    public async Task AMovedHeadAsksForAFullRead()
    {
        var git = await CreateAsync();
        var repo = new GitRepository(_dir);
        var first = await repo.SnapshotAsync(100);
        await CommitAsync(git, "second");

        Assert.Null(await repo.StatusSnapshotAsync(first));
    }

    [Fact]
    public async Task ALinkedWorktreeIsAlwaysReadInFull()
    {
        var git = await CreateAsync();
        var linked = Path.Combine(_dir, "linked");
        await git.RunAsync(["worktree", "add", "-b", "side", linked]);
        var repo = new GitRepository(linked);

        Assert.Null(await repo.StatusSnapshotAsync(await repo.SnapshotAsync(100)));
    }
}
