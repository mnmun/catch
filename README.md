# catch

![](https://github.com/mnmun/images/blob/main/handle_with_care.png?raw=true)

A NixOS module that makes continuous delivery from GitHub and deployment simple:

1. Receives a webhook from the GitHub repository;
2. Requests the GitHub API for the latest commit that passed testing in the workflow;
3. Updates the `flake.lock` input to this commit and rebuilds the configuration.

Used to deploy [link](https://github.com/mnmun/link).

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

2. Add `catch` to your `flake.nix` `inputs`:


```nix
inputs = {
  catch.url = "github:mnmun/catch/main";
}
```

3. Import the NixOS module:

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

    # Path to configuration local git repo
    nixosRepo = "/home/user/NixOS";

    # Flake host to rebuild
    flakeHost = "host";

    # Common secret with the GitHub webhook
    webhookSecretFile = "/etc/catch/secret";

    caddy = {
      enable = true;
      
      # Domain that receives webhooks
      domain = "www.example.com";
    };

    # Projects that can be updated using the service
    projects = {
      link = {
        repository = "mnmun/link";
        flakeInput = "link";
      };

      catch = {
        repository = "mnmun/catch";
        flakeInput = "catch";
      };
    };
  };
};
```

5. Set up webhook in your repository settings:

| Setting          | Value                            |
|------------------|----------------------------------|
| Payload URL      | `${services.catch.caddy.domain}` |
| Content type     | application/json                 |
| Secret           | `$WEBHOOK_SECRET`                |
| SSL verification | Enable SSL verification          |
| Trigger events   | Workflow runs                    |
| Active           | true                             |

## License

[MIT](LICENSE)
