using GitWolf.Core;
using Xunit;

namespace GitWolf.Core.Tests;

public sealed class SignInOptionsTests
{
    [Theory]
    [InlineData(ProviderKind.GitHub, "github.com", true)]
    [InlineData(ProviderKind.Gitea, "codeberg.org", true)]
    [InlineData(ProviderKind.Azure, "dev.azure.com", true)]
    [InlineData(ProviderKind.GitLab, "gitlab.com", false)]
    [InlineData(ProviderKind.Bitbucket, "bitbucket.org", false)]
    [InlineData(ProviderKind.GitHub, "github.example.com", false)]
    // Another provider on a name that has a built-in ID must not borrow it.
    [InlineData(ProviderKind.GitLab, "github.com", false)]
    public void BuiltInClientIdsBelongToTheirProviderAndHost(ProviderKind kind, string host, bool expected) =>
        Assert.Equal(expected, OAuthClients.BuiltInFor(kind, host) is { Length: > 0 });

    [Theory]
    [InlineData(ProviderKind.GitHub, "github.com", "Browser Token")]
    [InlineData(ProviderKind.GitHub, "git.corp.io", "Browser Token")]
    [InlineData(ProviderKind.GitLab, "gitlab.com", "Browser Token")]
    [InlineData(ProviderKind.GitLab, "git.corp.io", "Browser Token Password")]
    [InlineData(ProviderKind.Bitbucket, "bitbucket.org", "Browser Token")]
    [InlineData(ProviderKind.Bitbucket, "git.corp.io", "Token Password")]
    public void PasswordsAreOfferedOnlyWhereTheyWork(ProviderKind kind, string host, string expected) =>
        Assert.Equal(expected, string.Join(' ', kind.SignInMethods(host)));

    [Fact]
    public void OnlySelfHostedGitLabStartsWithAPassword()
    {
        Assert.Equal(SignInMethod.Password, ProviderKind.GitLab.DefaultSignIn(selfHosted: true));
        Assert.Equal(SignInMethod.Browser, ProviderKind.GitLab.DefaultSignIn(selfHosted: false));
        Assert.Equal(SignInMethod.Browser, ProviderKind.GitHub.DefaultSignIn(selfHosted: true));
        Assert.False(ProviderKind.Azure.HasSelfHosted());
    }
}
