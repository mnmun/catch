# catch

![](https://github.com/mnmun/images/blob/main/handle_with_care.png?raw=true)

A NixOS module that makes continuous delivery from GitHub simple.

The `catch` service accepts webhooks on `services.catch.caddy.domain` from GitHub repositories specified in `services.catch.projects` and starts updating them in `flake.lock` with subsequent rebuilding of the system.

## Running

The service can be deployed easily on NixOS.

1. Create `/etc/catch/secret`:

```bash
sudo mkdir -p /etc/catch && sudo install -m 600 /dev/null /etc/catch/secret
```

with secret:

```dotenv
WEBHOOK_SECRET=0000000000000000000000000000000000000000000000000000000000000000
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

    nixosRepo = "/home/user/NixOS";
    flakeHost = "host";

    webhookSecretFile = "/etc/catch/secret";

    caddy = {
      enable = true;
      domain = "www.example.com";
    };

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

- Payload URL: `${services.caddy.domain}`
- Content type: application/json
- Secret: `$WEBHOOK_SECRET`
- SSL verification: Enable SSL verification
- Which events would you like to trigger this webhook: Let me select individual events (Workflow runs)
- Active: true

## License

[MIT](LICENSE)
