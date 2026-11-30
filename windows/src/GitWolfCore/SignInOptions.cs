namespace GitWolf.Core;

// The sign-in choices of apple/Sources/GitWolfApp/AccountsUI.swift and OAuthSignIn.swift, kept here so
// they can be tested.

public enum SignInMethod { Browser, Token, Password }

/// <summary>
/// OAuth application client IDs. They are public identifiers, not secrets, and the same ones the Mac
/// app ships. Other servers use an application the user registered.
/// </summary>
public static class OAuthClients
{
    private static readonly Dictionary<string, string> BuiltIn = new(StringComparer.OrdinalIgnoreCase)
    {
        ["github.com"] = "Ov23lir62T7trMJh2u2v",
        ["codeberg.org"] = "b95477b9-cb15-41f9-a908-6f66144466fc",
        ["dev.azure.com"] = "7f7887ce-43ba-46ce-a447-dbe9f093d84d",
    };

    /// <summary>
    /// The ID GitWolf ships for this provider on this host, if any. The provider has to match too: an
    /// application registered on one service means nothing to another that is set to the same name.
    /// </summary>
    public static string? BuiltInFor(ProviderKind kind, string host) =>
        host.Equals(kind.DefaultHost(), StringComparison.OrdinalIgnoreCase) ? BuiltIn.GetValueOrDefault(host) : null;
}

public static class SignInExtensions
{
    /// <summary>Azure DevOps is only offered as the hosted service.</summary>
    public static bool HasSelfHosted(this ProviderKind kind) => kind != ProviderKind.Azure;

    /// <summary>GitHub, gitlab.com and Bitbucket Cloud no longer take account passwords.</summary>
    public static bool AllowsPassword(this ProviderKind kind, string host) => kind switch
    {
        ProviderKind.GitHub => false,
        ProviderKind.GitLab or ProviderKind.Bitbucket => host != kind.DefaultHost(),
        _ => true,
    };

    /// <summary>What can be chosen for a server, in the order it is listed.</summary>
    public static IReadOnlyList<SignInMethod> SignInMethods(this ProviderKind kind, string host)
    {
        var methods = new List<SignInMethod>();
        if (kind.SupportsOAuth(host)) methods.Add(SignInMethod.Browser);
        methods.Add(SignInMethod.Token);
        if (kind.AllowsPassword(host)) methods.Add(SignInMethod.Password);
        return methods;
    }

    /// <summary>A self-managed GitLab usually has no application registered, so it starts with a password.</summary>
    public static SignInMethod DefaultSignIn(this ProviderKind kind, bool selfHosted) =>
        kind == ProviderKind.GitLab && selfHosted ? SignInMethod.Password : SignInMethod.Browser;
}
