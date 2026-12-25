# sesh-bar

Native macOS menu-bar switcher for AWS SSO accounts and roles — the fastest way to change which AWS account your terminal talks to.

Built on the same on-disk state as [`awsesh`](https://github.com/elva-labs/awsesh): sessions, cached tokens, preferred roles, access sets, and `~/.aws/credentials` are fully shared, so the CLI and the menu bar stay in sync. No CLI dependency — SSO device-code login, account/role listing, and credential fetch run natively over URLSession, without the AWS SDK.

awsesh doesn't have to be installed. If you use both, you need **awsesh 1.6 or later**: older releases can't read the credential state sesh-bar writes.

## Features

- Menu-bar title shows the **active account** (or the current access set); popover lists accounts grouped by SSO session, with search across accounts, sets, roles, and sessions
- One click switches your **default AWS profile** (role and region fall back to your remembered preferences); right-click for other roles
- **Several live profiles at once**: give each SSO session, or each role of an account, its own **CLI profile name** (with a suggested name one click away) and pick one per terminal with `AWS_PROFILE` — the header lists every live profile with copy, console and clear actions
- **Access sets** assume a named group of accounts and roles in one go, each under its own profile, leaving `[default]` alone; create and edit them in Settings, shared with the awsesh CLI
- **Starred accounts** pinned on top; token-expiry indicators per session and for the active credential
- Sign in via the standard **SSO device-code browser flow**; sign out and session management (add/edit/remove) in Settings
- Open the AWS console for any live profile from the menu

## Install

Build from source (macOS 13+, Xcode 15+):

```sh
git clone https://github.com/elva-labs/sesh-bar.git
cd sesh-bar
make app     # builds build/sesh-bar.app
make run
```

A signed/notarized release and a Homebrew cask (`elva-labs/elva`) are on the way.

## Architecture

- `AwseshCore` — Swift port of [`@awsesh/core`](https://github.com/elva-labs/awsesh): byte-format-compatible storage (`~/.config/awsesh` incl. access sets, `~/.local/share/awsesh`, `~/.aws/credentials`) plus the few SSO and SSO-OIDC calls it needs (`SSOClient`). Fully unit-tested, including an opt-in `AWSESH_REAL=1` suite against real files.
- `SeshBar` — AppKit status item + SwiftUI popover/settings.

## License

[MIT](LICENSE) © Elva Group AB
