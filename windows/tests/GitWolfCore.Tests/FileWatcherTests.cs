using GitWolf.Core;
using Xunit;

namespace GitWolfCore.Tests;

// No Swift tests exist for FileWatcher.swift (it's not covered in GitWolfCoreTests.swift), so
// these are new: a unit test for the pure IsRelevant filter, and an integration smoke test
// against a real FileSystemWatcher.
public sealed class FileWatcherTests
{
    [Theory]
    [InlineData(@"C:\repo\.git\objects\ab\cdef", false)]
    [InlineData(@"C:\repo\.git\lfs\objects\x", false)]
    [InlineData(@"C:\repo\.git\index.lock", false)]
    [InlineData(@"C:\repo\.DS_Store", false)]
    [InlineData(@"C:\repo\.git\FETCH_HEAD", false)]
    [InlineData(@"C:\repo\.git\logs\HEAD", false)]
    [InlineData(@"C:\repo\.git\HEAD", true)]
    [InlineData(@"C:\repo\src\main.cs", true)]
    [InlineData(@"C:\repo\.git\index", true)]
    public void IsRelevant_FiltersGitInternals(string path, bool expected)
    {
        Assert.Equal(expected, FileWatcher.IsRelevant(path));
    }

    [Theory]
    [InlineData(@"C:\repo\.git", true)]
    [InlineData(@"C:\repo\.git\refs\heads\main", true)]
    [InlineData(@"C:\repo\sub\.git\index", true)]
    [InlineData(@"C:\repo\.gitignore", false)]
    [InlineData(@"C:\repo\.github\workflows\ci.yml", false)]
    public void IsMetadata_MatchesOnlyTheGitFolder(string path, bool expected) =>
        Assert.Equal(expected, FileWatcher.IsMetadata(path));

    [Fact]
    public async Task Events_SayWhetherGitDataChanged()
    {
        var dir = Path.Combine(Path.GetTempPath(), $"gitwolf-watch-{Guid.NewGuid()}");
        Directory.CreateDirectory(Path.Combine(dir, ".git"));
        try
        {
            using var watcher = new FileWatcher(dir, latency: TimeSpan.FromMilliseconds(200));
            using var cts = new CancellationTokenSource(TimeSpan.FromSeconds(10));
            File.WriteAllText(Path.Combine(dir, "a.txt"), "hello");
            await watcher.Events.ReadAsync(cts.Token);
            Assert.False(watcher.TakeMetadataChange());

            File.WriteAllText(Path.Combine(dir, ".git", "HEAD"), "ref: refs/heads/main");
            await watcher.Events.ReadAsync(cts.Token);
            Assert.True(watcher.TakeMetadataChange());
            Assert.False(watcher.TakeMetadataChange());
        }
        finally
        {
            try { Directory.Delete(dir, recursive: true); } catch (IOException) { /* best effort */ }
        }
    }

    [Fact]
    public async Task Events_FiresOnFileChange()
    {
        var dir = Path.Combine(Path.GetTempPath(), $"gitwolf-watch-{Guid.NewGuid()}");
        Directory.CreateDirectory(dir);
        try
        {
            using var watcher = new FileWatcher(dir, latency: TimeSpan.FromMilliseconds(50));
            var path = Path.Combine(dir, "a.txt");
            File.WriteAllText(path, "hello");

            using var cts = new CancellationTokenSource(TimeSpan.FromSeconds(5));
            var fired = await watcher.Events.ReadAsync(cts.Token);
            Assert.True(fired);
        }
        finally
        {
            try { Directory.Delete(dir, recursive: true); } catch { /* best effort */ }
        }
    }
}
