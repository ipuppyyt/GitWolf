using System.Diagnostics;
using GitWolf.App.Views;
using GitWolf.Core;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using Windows.System;

namespace GitWolf.App.Services;

/// <summary>
/// Adding an account, with a token, a password or a browser sign-in. Ported from AccountsUI.swift and
/// OAuthSignIn.swift. Secrets only go to the account's own server and to Credential Manager.
/// </summary>
internal static class AccountDialogs
{
    private sealed class Form
    {
        public readonly ComboBox Kind = new() { Header = "Provider", HorizontalAlignment = HorizontalAlignment.Stretch };
        public readonly ComboBox Method = new() { Header = "Sign in with", HorizontalAlignment = HorizontalAlignment.Stretch };
        public readonly ToggleSwitch SelfHosted = new() { Header = "Self-hosted server" };
        public readonly TextBox Host = new() { Header = "Host", PlaceholderText = "git.company.com" };
        public readonly TextBlock HostHint = Ui.Text(
            "Your server, for example git.company.com or https://git.company.com:8443.", 12, secondary: true);
        public readonly TextBox Username = new() { Header = "Username" };
        public readonly PasswordBox Secret = new() { PlaceholderText = "Paste here" };
        public readonly TextBox ClientId = new() { Header = "OAuth client ID" };
        public readonly PasswordBox ClientSecret = new() { Header = "Client secret" };
        public readonly TextBlock Hint = Ui.Text("", 12, secondary: true);
        public readonly HyperlinkButton TokenPage = new() { Padding = new Thickness(0), FontSize = 12 };
        public readonly TextBox Redirect = new()
        {
            Header = "Redirect URI", Text = OAuthLoopback.RedirectUri, IsReadOnly = true,
        };
        public readonly TextBlock Code = new()
        {
            FontSize = 26, FontFamily = new FontFamily("Consolas"), IsTextSelectionEnabled = true,
        };
        public readonly StackPanel Device = new() { Spacing = 8, Visibility = Visibility.Collapsed };
        public readonly TextBlock Status = Ui.Text("", 12.5);
        public readonly ProgressBar Working = new() { IsIndeterminate = true, Visibility = Visibility.Collapsed };
    }

    /// <param name="again">A browser-signed-in account to fill the form with, to sign in to it again.</param>
    public static async Task AddAsync(XamlRoot root, AccountStore accounts, ProviderAccount? again = null)
    {
        var form = new Form();
        foreach (var kind in Enum.GetValues<ProviderKind>()) form.Kind.Items.Add(kind.Title());
        ProviderKind Kind() => (ProviderKind)Math.Max(0, form.Kind.SelectedIndex);
        SignInMethod Chosen() => (form.Method.SelectedItem as ComboBoxItem)?.Tag as SignInMethod? ?? SignInMethod.Token;
        // What the user picked, or the usual way for this kind of server until they pick.
        var wanted = SignInMethod.Browser;
        (string Host, string? Scheme)? Server() =>
            ProviderAccount.CleanHost(form.SelfHosted.IsOn ? form.Host.Text : Kind().DefaultHost());
        // The built-in application where there is one, otherwise the one typed.
        string ClientId() => (Server() is { } found ? OAuthClients.BuiltInFor(Kind(), found.Host) : null)
            ?? form.ClientId.Text.Trim();

        Uri? devicePage = null;
        var copy = Ui.Button("Copy code", () => Dialogs.Copy(form.Code.Text));
        var open = Ui.Button("Open page", () => { if (devicePage is not null) _ = Launcher.LaunchUriAsync(devicePage); });
        form.Device.Children.Add(Ui.Text("Enter this code in your browser, then approve GitWolf.", 12, secondary: true));
        form.Device.Children.Add(form.Code);
        form.Device.Children.Add(Ui.Row(8, copy, open));

        var content = new StackPanel { Spacing = 12, Width = 420 };
        foreach (var element in new UIElement[]
        {
            form.Kind, form.SelfHosted, form.Host, form.HostHint, form.Method, form.Username, form.ClientId,
            form.ClientSecret, form.Secret,
            form.Redirect, form.Hint, form.TokenPage, form.Device, form.Working, form.Status,
        })
            content.Children.Add(element);

        var dialog = new ContentDialog
        {
            RequestedTheme = (root.Content as FrameworkElement)?.ActualTheme ?? ElementTheme.Default,
            XamlRoot = root, Title = again is null ? "Add account" : "Sign in again", PrimaryButtonText = "Add", CloseButtonText = "Cancel",
            DefaultButton = ContentDialogButton.Primary,
            Content = new ScrollViewer { Content = content, MaxHeight = 520 },
        };
        CancellationTokenSource? running = null;
        var updating = false;

        void Update()
        {
            if (updating) return;
            updating = true;
            try
            {
                var kind = Kind();
                var server = Server();
                var host = server?.Host ?? "";
                Show(form.SelfHosted, kind.HasSelfHosted());
                Show(form.Host, form.SelfHosted.IsOn);
                Show(form.HostHint, form.SelfHosted.IsOn);

                var methods = kind.SignInMethods(host);
                if (!form.Method.Items.OfType<ComboBoxItem>().Select(i => (SignInMethod)i.Tag).SequenceEqual(methods))
                {
                    form.Method.Items.Clear();
                    foreach (var method in methods)
                        form.Method.Items.Add(new ComboBoxItem { Content = method.ToString(), Tag = method });
                }
                // A way that isn't offered here falls back to the first one that is.
                form.Method.SelectedIndex = Math.Max(0, methods.ToList().IndexOf(wanted));

                var chosen = Chosen();
                var browser = chosen == SignInMethod.Browser;
                var builtIn = browser && OAuthClients.BuiltInFor(kind, host) is not null;
                Show(form.Username, !browser && (kind.NeedsUsername() || chosen == SignInMethod.Password));
                Show(form.Secret, !browser);
                form.Secret.Header = chosen == SignInMethod.Password ? "Password" : kind.SecretName();
                Show(form.ClientId, browser && !builtIn);
                Show(form.ClientSecret, browser && kind.OAuthNeedsClientSecret());
                Show(form.Redirect, browser && !builtIn && kind.Flow() == OAuthFlow.Pkce);
                form.Hint.Text = builtIn
                    ? "You’ll approve GitWolf in your browser. No token to copy."
                    : browser
                        ? kind.OAuthSetupHint(host.Length > 0 ? host : kind.DefaultHost())
                        : chosen == SignInMethod.Password
                            ? "Some hosts no longer accept passwords for Git over HTTPS; use a token there."
                            : kind.ScopeHint();
                var page = chosen == SignInMethod.Token && server is { Scheme: null } plain
                    && Uri.TryCreate(kind.TokenPageUrl(plain.Host), UriKind.Absolute, out var url) ? url : null;
                form.TokenPage.NavigateUri = page;
                form.TokenPage.Content = $"Create a {kind.SecretName().ToLowerInvariant()} on {host}";
                Show(form.TokenPage, page is not null);

                dialog.PrimaryButtonText = browser ? "Sign in" : "Add";
                dialog.IsPrimaryButtonEnabled = running is null && server is not null && chosen switch
                {
                    SignInMethod.Browser => ClientId().Length > 0
                        && (!kind.OAuthNeedsClientSecret() || form.ClientSecret.Password.Trim().Length > 0),
                    SignInMethod.Password => form.Secret.Password.Trim().Length > 0
                        && form.Username.Text.Trim().Length > 0,
                    _ => form.Secret.Password.Trim().Length > 0
                        && (!kind.NeedsUsername() || form.Username.Text.Trim().Length > 0),
                };
            }
            finally
            {
                updating = false;
            }
        }

        // A client ID typed for a host before is filled in again.
        void RecallClientId() => form.ClientId.Text = Server() is { } s ? accounts.ClientId(s.Host) ?? "" : "";

        // Another provider or another kind of server starts over.
        void StartOver()
        {
            wanted = Kind().DefaultSignIn(form.SelfHosted.IsOn);
            // A secret typed for one server must not be sent to another.
            Clear(form);
            RecallClientId();
            Update();
        }
        form.Kind.SelectionChanged += (_, _) =>
        {
            if (!Kind().HasSelfHosted()) form.SelfHosted.IsOn = false;
            form.Host.Text = "";
            StartOver();
        };
        form.SelfHosted.Toggled += (_, _) =>
        {
            form.Host.Text = "";
            StartOver();
        };
        var lastHost = "";
        form.Host.TextChanged += (_, _) =>
        {
            var host = Server()?.Host ?? "";
            if (host != lastHost)
            {
                lastHost = host;
                Clear(form);
                RecallClientId();
            }
            Update();
        };
        form.Method.SelectionChanged += (_, _) =>
        {
            if (updating) return;
            wanted = Chosen();
            Update();
        };
        form.Username.TextChanged += (_, _) => Update();
        form.ClientId.TextChanged += (_, _) => Update();
        form.Secret.PasswordChanged += (_, _) => Update();
        form.ClientSecret.PasswordChanged += (_, _) => Update();
        AutomationProperties.SetName(form.Secret, "Secret");
        form.Kind.SelectedIndex = 0;
        if (again is not null)
        {
            // In this order: choosing the provider and typing the host reset what comes after them.
            form.Kind.SelectedIndex = (int)again.Kind;
            if (again.Host != again.Kind.DefaultHost() || again.Scheme is not null)
            {
                form.SelfHosted.IsOn = true;
                form.Host.Text = again.Scheme is { } scheme ? $"{scheme}://{again.Host}" : again.Host;
            }
            // The way the account was added, where it is still offered.
            wanted = again.UsesPassword == true ? SignInMethod.Password
                : again.OAuthClientId is not null ? SignInMethod.Browser : SignInMethod.Token;
        }
        Update();
        if (again?.OAuthClientId is { } known) form.ClientId.Text = known;

        // The dialog stays open while signing in, showing the code or the failure.
        dialog.PrimaryButtonClick += async (_, e) =>
        {
            e.Cancel = true;
            if (running is not null || Server() is not { } server) return;
            var (kind, method) = (Kind(), Chosen());
            var (username, secret) = (form.Username.Text.Trim(), form.Secret.Password.Trim());
            var (clientId, clientSecret) = (ClientId(), form.ClientSecret.Password.Trim());
            running = new CancellationTokenSource();
            var token = running.Token;
            Control[] inputs = [form.Kind, form.SelfHosted, form.Method, form.Host, form.Username, form.Secret, form.ClientId, form.ClientSecret];
            foreach (var input in inputs) input.IsEnabled = false;
            dialog.IsPrimaryButtonEnabled = false;
            Show(form.Working, true);
            form.Status.Foreground = Ui.Theme("TextFillColorPrimaryBrush");
            form.Status.Text = "";
            try
            {
                if (method == SignInMethod.Browser)
                {
                    var account = new ProviderAccount(kind, server.Host, "", scheme: server.Scheme, oauthClientId: clientId);
                    var tokens = await SignInAsync(account, clientId,
                        kind.OAuthNeedsClientSecret() ? clientSecret : null, form, page => devicePage = page, token);
                    form.Status.Text = "Finishing sign-in…";
                    var signedIn = account;
                    var login = await Task.Run(() => new ProviderClient(signedIn, tokens.AccessToken).CurrentUserAsync(), token);
                    token.ThrowIfCancellationRequested();
                    account = account.With(login);
                    // Only a typed ID is worth remembering.
                    if (OAuthClients.BuiltInFor(kind, account.Host) is null)
                        accounts.RememberClientId(account.Host, clientId);
                    accounts.AddOAuth(account, tokens);
                }
                else
                {
                    var password = method == SignInMethod.Password;
                    form.Status.Text = "Verifying…";
                    var account = await VerifyAsync(new ProviderAccount(kind, server.Host,
                        kind.NeedsUsername() || password ? username : "", password, server.Scheme), secret, token);
                    token.ThrowIfCancellationRequested();
                    accounts.Add(account, secret);
                }
                dialog.Hide();
            }
            catch (OperationCanceledException) when (token.IsCancellationRequested)
            {
                // Cancelled by the user.
            }
            catch (Exception error)
            {
                // An event handler can't pass the failure on, so every one is shown or logged here.
                Trace.TraceWarning($"Adding an account failed: {error.GetType().Name}");
                form.Status.Foreground = Palette.Orange;
                form.Status.Text = error is ProviderException or OAuthException or SecretStoreException
                    ? error.Message : "That didn’t work. Check the fields and try again.";
            }
            finally
            {
                running?.Dispose();
                running = null;
                foreach (var input in inputs) input.IsEnabled = true;
                Show(form.Working, false);
                Show(form.Device, false);
                Update();
            }
        };
        dialog.CloseButtonClick += (_, _) => running?.Cancel();
        try
        {
            await dialog.ShowAsync();
        }
        catch (Exception e)
        {
            Trace.TraceWarning($"The account dialog could not be shown: {e.GetType().Name}");
        }
        // Escape closes without the Cancel button.
        running?.Cancel();
        Clear(form);
    }

    private static void Show(UIElement element, bool visible) =>
        element.Visibility = visible ? Visibility.Visible : Visibility.Collapsed;

    private static void Clear(Form form)
    {
        form.Secret.Password = "";
        form.ClientSecret.Password = "";
        form.Status.Text = "";
    }

    /// <summary>The account with the name its secret belongs to; throws if the server rejects it.</summary>
    private static async Task<ProviderAccount> VerifyAsync(ProviderAccount account, string secret, CancellationToken token)
    {
        var password = account.UsesPassword == true;
        if (!account.Kind.SupportsRepositoryListing())
            return account.Username.Length == 0 ? account.With("git") : account;
        try
        {
            var login = await Task.Run(() => new ProviderClient(account, secret).CurrentUserAsync(), token);
            return account.Kind.NeedsUsername() || password ? account : account.With(login);
        }
        catch (ProviderException e) when (e.IsUnauthorized && password && account.Kind == ProviderKind.GitLab)
        {
            // GitLab's API rejects passwords; Git itself may still accept them, so the account is kept.
            return account;
        }
    }

    private static async Task<OAuthTokens> SignInAsync(
        ProviderAccount account, string clientId, string? clientSecret, Form form, Action<Uri> showPage,
        CancellationToken token)
    {
        var client = new OAuthClient(account.Kind, account.Origin, clientId, clientSecret);
        if (account.Kind.Flow() == OAuthFlow.Device)
        {
            var device = await client.StartDeviceFlowAsync(token);
            showPage(device.VerificationUrl);
            form.Code.Text = device.UserCode;
            Show(form.Device, true);
            form.Status.Text = $"Waiting for you to approve on {device.VerificationUrl.Host}… The code is already copied.";
            Dialogs.Copy(device.UserCode);
            await Launcher.LaunchUriAsync(device.VerificationUrl);
            return await client.PollDeviceFlowAsync(device, token);
        }
        // Listening starts before the browser opens.
        using var loopback = new OAuthLoopback();
        var pkce = Pkce.Generate();
        var state = Pkce.NewState();
        var url = client.AuthorizationUrl(OAuthLoopback.RedirectUri, state, pkce.Challenge)
            ?? throw new OAuthException("That server address can’t be used to sign in.");
        form.Status.Text = "Complete the sign-in in your browser…";
        await Launcher.LaunchUriAsync(url);
        var code = await loopback.WaitForCodeAsync(state, token);
        return await client.ExchangeAsync(code, pkce.Verifier, OAuthLoopback.RedirectUri, token);
    }
}
