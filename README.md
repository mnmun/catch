# catch

![](https://github.com/mnmun/images/blob/main/handle_with_care.png?raw=true)

A [NixOS](https://nixos.org/) module that makes continuous delivery from GitHub and deployment simple:

1. Receives a signed webhook from GitHub after a successful workflow run on the `main` branch;
2. Puts the corresponding `flake.nix` input into the pending update queue;
3. Takes the input from the update queue, updates it to the latest successful commit and runs `nixos-rebuild switch`;
4. Commits `flake.lock` on success, or restores it from `HEAD` on an update failure.

The `catch` relies on **systemd** for process supervision, path-triggered queue activation, and runtime directory setup. It **will not work** on non-systemd systems or standalone [Nix](https://nix.dev/) installations outside [NixOS](https://nixos.org/).

Current limitations:

- GitHub only: webhook rules and commit resolution depend on GitHub's webhook payload format and REST API;
- No workflow-name filtering: every successful `workflow` run on the `main` branch queues a `flake.lock` update;
- Clean `flake.lock` required: a dirty `flake.lock` (staged or unstaged) in `nixosRepo` directory aborts the update and clears the pending queue.

Used to deploy [`link`](https://github.com/mnmun/link).

For more information about the module structure and design decisions, see [here](https://www.link.mnmun.space/qQKh5Hh).

## Running

The service can be deployed easily on NixOS.

1. Create `/etc/catch/secret`:

```bash
sudo mkdir -p /etc/catch && sudo install -m 600 /dev/null /etc/catch/secret
```

with secret:

```dotenv
WEBHOOK_SECRET=...
```

Generate `WEBHOOK_SECRET` with `openssl rand -hex 32`. This key will later need to be specified in GitHub when setting up a webhook.

If the default file path `/etc/catch/secret` is already in use, you can reassign it using the `services.catch.webhookSecretFile` option.

2. Add `catch` to your `flake.nix` `inputs`:

```nix
inputs = {
  catch.url = "github:mnmun/catch/main";
};
```

3. Import the [NixOS](https://nixos.org/) module:

```nix
nixosConfigurations = {
  host = nixpkgs.lib.nixosSystem {
    modules = [
      inputs.catch.nixosModules.default
    ];
  };
};
```

4. Enable and configure the service:

```nix
services = {
  catch = {
    enable = true;

    # Absolute path to the local git repo containing flake.nix and flake.lock
    nixosRepo = "/home/user/NixOS";

    # nixosConfigurations host to rebuild
    flakeHost = "host";

    # Maximum number of attempts to resolve the latest successful CI commit (default: 10)
    # retryAttempts = 10;

    # Delay in seconds between commit resolution attempts (default: 60)
    # retryDelaySeconds = 60;

    # Local port for the services.webhook receiver (default: 8081)
    # port = 8081;

    # Name of the runtime directory under /run (default: "catch")
    # runtimeDirName = "catch";

    # Env-file with WEBHOOK_SECRET (default: "/etc/catch/secret")
    # webhookSecretFile = "/etc/catch/secret";

    # Optional env-file with GITHUB_TOKEN (default: null)
    # githubTokenFile = "/etc/catch/github-token";

    # Git user.name for local flake.lock commits (default: "catch")
    # gitUserName = "catch";

    # Git user.email for local flake.lock commits (default: "@service")
    # gitUserEmail = "@service";

    caddy = {
      # Use Caddy to reverse proxy services.webhook (default: true)
      # enable = true;

      # Domain that receives webhooks
      domain = "https://www.example.com/";
    };

    # flake.nix inputs that can be updated using the service
    inputs = {
      # Name in flake.nix inputs
      link = {
        # GitHub repository: owner/repo
        repository = "mnmun/link";

        # Enable this flake.nix input for automatic updates (default: true)
        # enable = true;
      };

      # Name in flake.nix inputs
      catch = {
        # GitHub repository: owner/repo
        repository = "mnmun/catch";

        # Enable this flake.nix input for automatic updates (default: true)
        # enable = true;
      };
    };
  };
};
```

5. Set up a webhook in your repository settings:

| Setting          | Value                            |
|------------------|----------------------------------|
| Payload URL      | `${services.catch.caddy.domain}` |
| Content type     | application/json                 |
| Secret           | `$WEBHOOK_SECRET`                |
| SSL verification | Enable SSL verification          |
| Trigger events   | Workflow runs                    |
| Active           | true                             |

## Manual rebuilds

The module also installs `catch-rebuild` into `environment.systemPackages` for manual system rebuilds.

```bash
catch-rebuild                 # rebuild current configuration without updating flake.lock
catch-rebuild nixpkgs catch   # update selected root flake.nix inputs, then rebuild
catch-rebuild --help          # show usage
```

## License

[MIT](LICENSE)
