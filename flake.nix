{
  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";

    keek.url = "github:mnmun/keek/main";
  };

  outputs = { keek, ... }: {
    nixosModules.default =
      {
        config,
        lib,
        pkgs,
        ...
      }:
      let
        cfg = config.services.catch;

        runtimeDir = "/run/${cfg.runtimeDirName}";
        pendingDir = "${runtimeDir}/pending";
        processingDir = "${runtimeDir}/processing";
        lockFile = "${runtimeDir}/catch.lock";

        namePattern = "^[A-Za-z0-9_-][A-Za-z0-9._-]*$";
        repoPattern = "^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$";

        inputsFile = pkgs.writeText "inputs.json" (
          builtins.toJSON (lib.mapAttrs (_: p: p.repository) (lib.filterAttrs (_: p: p.enable) cfg.inputs))
        );

        triggerScript = pkgs.writeShellApplication {
          name = "catch-trigger";
          runtimeInputs = [
            pkgs.coreutils
            pkgs.jq
          ];
          text = ''
            set -euo pipefail

            pending_dir=${lib.escapeShellArg pendingDir}
            inputs_file=${lib.escapeShellArg "${inputsFile}"}

            repo="''${1:?repository.full_name required}"

            if [[ ! "$repo" =~ ${repoPattern} ]]; then
              echo "catch-trigger: invalid repository name: $repo" >&2
              exit 1
            fi

            input="$(jq -r --arg repo "$repo" '
              to_entries[]
              | select(.value == $repo)
              | .key
            ' "$inputs_file" | head -n 1)"

            if [[ -z "$input" ]]; then
              echo "catch-trigger: no flake.nix input configured for repository '$repo'" >&2
              exit 1
            fi

            if [[ ! "$input" =~ ${namePattern} ]]; then
              echo "catch-trigger: invalid flake.nix input name in config: $input" >&2
              exit 1
            fi

            mkdir -p "$pending_dir"

            tmp="$pending_dir/.''${input}.tmp.$$"
            : > "$tmp"
            mv -f "$tmp" "$pending_dir/$input"

            echo "catch: queued $input (repo: $repo)"
          '';
        };

        deployScript = pkgs.writeShellApplication {
          name = "catch-deploy";
          runtimeInputs = [
            pkgs.coreutils
            pkgs.curl
            pkgs.git
            pkgs.gnugrep
            pkgs.jq
            pkgs.nix
            pkgs.nixos-rebuild
            pkgs.util-linux
          ];
          text = ''
            set -euo pipefail

            LOCK_FILE=${lib.escapeShellArg lockFile}

            PENDING_DIR=${lib.escapeShellArg pendingDir}
            PROCESSING_DIR=${lib.escapeShellArg processingDir}

            INPUTS_FILE=${lib.escapeShellArg "${inputsFile}"}

            NIXOS_REPO=${lib.escapeShellArg cfg.nixosRepo}
            FLAKE_HOST=${lib.escapeShellArg cfg.flakeHost}

            GIT_USER_NAME=${lib.escapeShellArg cfg.gitUserName}
            GIT_USER_EMAIL=${lib.escapeShellArg cfg.gitUserEmail}

            GITHUB_TOKEN_FILE=${
              lib.escapeShellArg (if cfg.githubTokenFile == null then "" else cfg.githubTokenFile)
            }

            RETRY_ATTEMPTS=${toString cfg.retryAttempts}
            RETRY_DELAY=${toString cfg.retryDelaySeconds}

            if [[ -z "''${GITHUB_TOKEN:-}" && -n "$GITHUB_TOKEN_FILE" && -r "$GITHUB_TOKEN_FILE" ]]; then
              # shellcheck disable=SC1090
              source "$GITHUB_TOKEN_FILE"
            fi

            resolve_sha() {
              local repo="$1"
              local api="https://api.github.com/repos/$repo/actions/runs?branch=main&event=push&status=success&per_page=1"
              local -a curl_args=(
                -fsSL
                --connect-timeout 10
                --max-time 30
                -H 'Accept: application/vnd.github+json'
                -H 'X-GitHub-Api-Version: 2022-11-28'
                -H 'User-Agent: catch-deploy'
              )

              if [[ -n "''${GITHUB_TOKEN:-}" ]]; then
                curl_args+=(-H "Authorization: Bearer ''${GITHUB_TOKEN}")
              fi

              curl "''${curl_args[@]}" "$api" \
              | jq -r '
                  [.workflow_runs[]? | .head_sha][0] // empty
                '
            }

            is_known_input() {
              local input="$1"
              jq -e --arg p "$input" '.[$p]' "$INPUTS_FILE" >/dev/null 2>&1
            }

            input_repo() {
              local input="$1"
              jq -r --arg p "$input" '.[$p]' "$INPUTS_FILE"
            }

            recover_processing() {
              local f base
              for f in "$PROCESSING_DIR"/*; do
                [[ -e "$f" ]] || continue
                base="$(basename "$f")"
                [[ "$base" == .* ]] && continue
                echo "catch: recovering interrupted marker '$base' back to pending"
                mv -f "$f" "$PENDING_DIR/$base"
              done
            }

            take_pending() {
              local f base
              for f in "$PENDING_DIR"/*; do
                [[ -e "$f" ]] || continue
                base="$(basename "$f")"
                [[ "$base" == .* ]] && continue
                mv -f "$f" "$PROCESSING_DIR/$base"
                printf '%s\n' "$base"
                return 0
              done
              return 1
            }

            clear_queue() {
              local dir f base
              for dir in "$PENDING_DIR" "$PROCESSING_DIR"; do
                for f in "$dir"/*; do
                  [[ -e "$f" ]] || continue
                  base="$(basename "$f")"
                  [[ "$base" == .* ]] && continue
                  rm -f -- "$f"
                done
              done
            }

            restore_flake_lock() {
              git -c safe.directory="$NIXOS_REPO" restore --source=HEAD --staged --worktree -- flake.lock \
                || echo "catch: failed to restore flake.lock from HEAD" >&2
            }

            mkdir -p "$PENDING_DIR" "$PROCESSING_DIR"
            exec 9>"$LOCK_FILE"
            echo "catch: waiting for deploy lock..."
            flock 9
            echo "catch: lock acquired"

            cd "$NIXOS_REPO"

            recover_processing

            while input="$(take_pending)"; do
              echo "catch: processing $input"

              if ! is_known_input "$input"; then
                echo "catch: unknown flake.nix input '$input', dropping marker" >&2
                rm -f -- "$PROCESSING_DIR/$input"
                continue
              fi

              if ! git -c safe.directory="$NIXOS_REPO" diff --quiet -- flake.lock \
                || ! git -c safe.directory="$NIXOS_REPO" diff --cached --quiet -- flake.lock; then
                echo "catch: flake.lock is dirty; refusing to deploy, clearing queue. current: $input" >&2
                clear_queue
                exit 1
              fi

              repo="$(input_repo "$input")"

              for ((attempt = 1; attempt <= RETRY_ATTEMPTS; attempt++)); do
                echo "catch: resolving latest successful CI commit for $input ($repo) (attempt $attempt/$RETRY_ATTEMPTS)"
                sha="$(resolve_sha "$repo" || true)"

                if [[ ! "$sha" =~ ^[0-9a-f]{40}$ ]]; then
                  echo "catch: failed to resolve a successful CI commit for '$input' ($repo): $sha" >&2

                  if [[ "$attempt" -lt "$RETRY_ATTEMPTS" ]]; then
                    echo "catch: retrying in $RETRY_DELAY s..."
                    sleep "$RETRY_DELAY"
                    continue
                  fi

                  echo "catch: giving up on '$input'; dropping marker" >&2
                  rm -f -- "$PROCESSING_DIR/$input"
                  continue 2
                fi

                echo "catch: $input target commit $sha"
                echo "catch: updating flake.lock for $input@$sha"

                if ! nix flake lock --override-input "$input" "github:$repo/$sha"; then
                  echo "catch: nix flake lock failed for $input@$sha; dropping marker" >&2
                  restore_flake_lock
                  rm -f -- "$PROCESSING_DIR/$input"
                  continue 2
                fi

                if ! git -c safe.directory="$NIXOS_REPO" diff --quiet -- flake.lock; then
                  break
                fi

                echo "catch: flake.lock unchanged for $input@$sha"
                if [[ "$attempt" -lt "$RETRY_ATTEMPTS" ]]; then
                  echo "catch: possible GitHub API consistency delay; retrying in $RETRY_DELAY s..."
                  sleep "$RETRY_DELAY"
                  continue
                fi

                echo "catch: nothing to rebuild for $input; dropping marker"
                rm -f -- "$PROCESSING_DIR/$input"
                continue 2
              done

              echo "catch: rebuilding system for $input@$sha..."
              if nixos-rebuild switch --flake "$NIXOS_REPO#$FLAKE_HOST"; then
                git -c safe.directory="$NIXOS_REPO" \
                    -c user.name="$GIT_USER_NAME" \
                    -c user.email="$GIT_USER_EMAIL" \
                    add flake.lock

                if ! git -c safe.directory="$NIXOS_REPO" diff --cached --quiet -- flake.lock; then
                  git -c safe.directory="$NIXOS_REPO" \
                      -c user.name="$GIT_USER_NAME" \
                      -c user.email="$GIT_USER_EMAIL" \
                      commit -m "catch: deploy $input@$sha"
                fi

                echo "catch: deploy complete $input@$sha; dropping marker"
                rm -f -- "$PROCESSING_DIR/$input"
              else
                echo "catch: rebuild failed for $input@$sha; dropping marker" >&2
                restore_flake_lock
                rm -f -- "$PROCESSING_DIR/$input"
                continue
              fi
            done

            echo "catch: queue is empty"
          '';
        };

        rebuildScript =
          let
            _keek = keek.packages.${pkgs.stdenv.hostPlatform.system}.default;
          in
          pkgs.writeShellApplication {
            name = "catch-rebuild";
            runtimeInputs =
              with pkgs;
              [
                coreutils
                git
                jq
                nix
                nixos-rebuild
                util-linux
              ]
              ++ [ _keek ];
            text = ''
              set -euo pipefail

              LOCK_FILE=${lib.escapeShellArg lockFile}

              NIXOS_REPO=${lib.escapeShellArg cfg.nixosRepo}
              FLAKE_HOST=${lib.escapeShellArg cfg.flakeHost}

              GIT_USER_NAME=${lib.escapeShellArg cfg.gitUserName}
              GIT_USER_EMAIL=${lib.escapeShellArg cfg.gitUserEmail}

              usage() {
                cat <<'EOF'
              Usage:
                catch-rebuild
                catch-rebuild input_1 input_2 ...

              With no arguments:
                Select root flake inputs interactively via keek, then rebuild.
                If no inputs are selected, rebuild without updating flake.lock.

              input_1 input_2 ...:
                Update selected flake inputs, then rebuild.
              EOF
              }

              if [[ "''${1:-}" == "-h" || "''${1:-}" == "--help" ]]; then
                usage
                exit 0
              fi

              if [[ "$(id -u)" -ne 0 ]]; then
                exec sudo "$0" "$@"
              fi

              cd "$NIXOS_REPO"

              if [[ ! -f flake.lock ]]; then
                echo "catch-rebuild: flake.lock not found in $NIXOS_REPO" >&2
                exit 1
              fi

              update_inputs=()

              if [[ $# -eq 0 ]]; then
                keek_out=""
                if keek_out="$(keek "flake.lock")"; then
                  if [[ -n "$keek_out" ]]; then
                    mapfile -t update_inputs <<<"$keek_out"
                  fi
                else
                  update_inputs=()
                fi
              else
                for input in "$@"; do
                  if [[ "$input" == -* ]]; then
                    echo "catch-rebuild: unknown option '$input'" >&2
                    usage >&2
                    exit 1
                  fi

                  update_inputs+=("$input")
                done
              fi

              mkdir -p "$(dirname "$LOCK_FILE")"
              exec 9>"$LOCK_FILE"
              echo "catch-rebuild: waiting for deploy lock..."
              flock 9
              echo "catch-rebuild: lock acquired"

              updated=0

              if [[ ''${#update_inputs[@]} -eq 0 ]]; then
                echo "catch-rebuild: no inputs selected, rebuilding system without updating flake.lock..."
              else
                if ! git -c safe.directory="$NIXOS_REPO" diff --quiet -- flake.lock \
                  || ! git -c safe.directory="$NIXOS_REPO" diff --cached --quiet -- flake.lock; then
                  echo "catch-rebuild: flake.lock is dirty; refusing to update inputs" >&2
                  exit 1
                fi

                echo "catch-rebuild: updating flake inputs: ''${update_inputs[*]}"
                if ! nix flake update "''${update_inputs[@]}"; then
                  echo "catch-rebuild: nix flake update failed, restoring flake.lock from HEAD" >&2
                  git -c safe.directory="$NIXOS_REPO" restore --source=HEAD --staged --worktree -- flake.lock || true
                  exit 1
                fi
                updated=1
              fi

              if nixos-rebuild switch --flake "$NIXOS_REPO#$FLAKE_HOST"; then
                if [[ "$updated" -eq 1 ]]; then
                  git -c safe.directory="$NIXOS_REPO" \
                      -c user.name="$GIT_USER_NAME" \
                      -c user.email="$GIT_USER_EMAIL" \
                      add flake.lock

                  if ! git -c safe.directory="$NIXOS_REPO" diff --cached --quiet -- flake.lock; then
                    git -c safe.directory="$NIXOS_REPO" \
                        -c user.name="$GIT_USER_NAME" \
                        -c user.email="$GIT_USER_EMAIL" \
                        commit -m "catch-rebuild: update inputs ''${update_inputs[*]}"

                    echo "catch-rebuild: flake.lock committed"
                  else
                    echo "catch-rebuild: flake.lock unchanged"
                  fi
                fi
                echo "catch-rebuild: rebuild complete"
              else
                if [[ "$updated" -eq 1 ]]; then
                  echo "catch-rebuild: rebuild failed, restoring flake.lock from HEAD" >&2
                  git -c safe.directory="$NIXOS_REPO" restore --source=HEAD --staged --worktree -- flake.lock || true
                else
                  echo "catch-rebuild: rebuild failed" >&2
                fi
                exit 1
              fi
            '';
          };

        hook = ''
          {
            "id": "deploy",
            "execute-command": "${triggerScript}/bin/catch-trigger",
            "http-methods": [ "POST" ],
            "incoming-payload-content-type": "application/json",
            "success-http-response-code": 202,
            "trigger-rule-mismatch-http-response-code": 404,
            "include-command-output-in-response": false,

            "pass-arguments-to-command": [
              { "source": "payload", "name": "repository.full_name" }
            ],

            "trigger-rule": {
              "and": [
                {
                  "match": {
                    "type": "payload-hmac-sha256",
                    "secret": "{{ getenv "WEBHOOK_SECRET" }}",
                    "parameter": {
                      "source": "header",
                      "name": "X-Hub-Signature-256"
                    }
                  }
                },
                {
                  "match": {
                    "type": "value",
                    "value": "workflow_run",
                    "parameter": {
                      "source": "header",
                      "name": "X-GitHub-Event"
                    }
                  }
                },
                {
                  "match": {
                    "type": "value",
                    "value": "completed",
                    "parameter": {
                      "source": "payload",
                      "name": "action"
                    }
                  }
                },
                {
                  "match": {
                    "type": "value",
                    "value": "success",
                    "parameter": {
                      "source": "payload",
                      "name": "workflow_run.conclusion"
                    }
                  }
                },
                {
                  "match": {
                    "type": "value",
                    "value": "main",
                    "parameter": {
                      "source": "payload",
                      "name": "workflow_run.head_branch"
                    }
                  }
                },
                {
                  "match": {
                    "type": "regex",
                    "regex": "^[0-9a-f]{40}$",
                    "parameter": {
                      "source": "payload",
                      "name": "workflow_run.head_sha"
                    }
                  }
                }
              ]
            }
          }
        '';
      in
      {
        options.services.catch = {
          enable = lib.mkEnableOption "Continuous delivery and deployment management";

          retryAttempts = lib.mkOption {
            type = lib.types.ints.positive;
            default = 10;
            description = "Maximum number of attempts to resolve the latest successful CI commit.";
          };

          retryDelaySeconds = lib.mkOption {
            type = lib.types.ints.unsigned;
            default = 60;
            description = "Delay in seconds between commit resolution attempts.";
          };

          port = lib.mkOption {
            type = lib.types.port;
            default = 8081;
            description = "Local port for the services.webhook receiver.";
          };

          runtimeDirName = lib.mkOption {
            type = lib.types.strMatching namePattern;
            default = "catch";
            description = "Name of the runtime directory under /run.";
          };

          webhookSecretFile = lib.mkOption {
            type = lib.types.str;
            default = "/etc/catch/secret";
            description = "Env-file with WEBHOOK_SECRET.";
          };

          githubTokenFile = lib.mkOption {
            type = lib.types.nullOr lib.types.str;
            default = null;
            description = "Optional env-file with GITHUB_TOKEN.";
          };

          nixosRepo = lib.mkOption {
            type = lib.types.str;
            example = "/home/user/NixOS";
            description = "Absolute path to the local NixOS configuration git repository.";
          };

          flakeHost = lib.mkOption {
            type = lib.types.str;
            example = "host";
            description = "nixosConfigurations host to rebuild.";
          };

          gitUserName = lib.mkOption {
            type = lib.types.str;
            default = "catch";
            description = "Git user.name for local flake.lock commits.";
          };

          gitUserEmail = lib.mkOption {
            type = lib.types.str;
            default = "@service";
            description = "Git user.email for local flake.lock commits.";
          };

          caddy = {
            enable = lib.mkOption {
              type = lib.types.bool;
              default = true;
              description = "Use Caddy to reverse proxy services.webhook.";
            };

            domain = lib.mkOption {
              type = lib.types.str;
              example = "catch.example.com";
              description = "Public domain for webhook endpoint.";
            };
          };

          inputs = lib.mkOption {
            type = lib.types.attrsOf (
              lib.types.submodule {
                options = {
                  enable = lib.mkOption {
                    type = lib.types.bool;
                    default = true;
                    description = "Enable this flake.nix input for automatic updates.";
                  };

                  repository = lib.mkOption {
                    type = lib.types.strMatching repoPattern;
                    example = "mnmun/link";
                    description = "GitHub repository: owner/repo.";
                  };
                };
              }
            );
            default = { };
            description = "flake.nix inputs handled by catch.";
          };
        };

        config = lib.mkIf cfg.enable {
          assertions = [
            {
              assertion = builtins.all (name: builtins.match namePattern name != null) (
                builtins.attrNames cfg.inputs
              );
              message = "services.catch.inputs: input names must start with a letter, digit, '_' or '-' and contain only [A-Za-z0-9._-].";
            }
          ];

          users.users.catch = {
            isSystemUser = true;
            group = "catch";
            home = "/var/empty";
            createHome = false;
          };

          users.groups.catch = { };

          systemd.tmpfiles.rules = [
            "d ${runtimeDir} 0750 root catch -"
            "d ${pendingDir} 0750 catch catch -"
            "d ${processingDir} 0750 root root -"
          ];

          services.webhook = {
            enable = true;
            ip = "127.0.0.1";
            port = cfg.port;
            urlPrefix = "";
            user = "catch";
            group = "catch";
            verbose = true;
            hooksTemplated.deploy = hook;
          };

          systemd.services.webhook = {
            after = [ "systemd-tmpfiles-setup.service" ];

            serviceConfig = {
              EnvironmentFile = [ cfg.webhookSecretFile ];
              NoNewPrivileges = true;
              PrivateTmp = true;
              ProtectSystem = "strict";
              ProtectHome = true;
              ReadWritePaths = [ pendingDir ];
              RestrictAddressFamilies = [
                "AF_INET"
                "AF_INET6"
              ];
            };
          };

          systemd.services.catch-deploy = {
            description = "Catch deploy worker";
            after = [ "network-online.target" ];
            wants = [ "network-online.target" ];

            restartIfChanged = false;

            serviceConfig = {
              Type = "oneshot";
              User = "root";
              EnvironmentFile = lib.optionals (cfg.githubTokenFile != null) [ cfg.githubTokenFile ];
              ExecStart = "${deployScript}/bin/catch-deploy";
            };
          };

          systemd.paths.catch-deploy = {
            description = "Watch catch pending deploy queue";
            after = [ "systemd-tmpfiles-setup.service" ];
            wantedBy = [ "multi-user.target" ];
            pathConfig = {
              DirectoryNotEmpty = pendingDir;
              Unit = "catch-deploy.service";
            };
          };

          services.caddy = lib.mkIf cfg.caddy.enable {
            enable = true;
            virtualHosts.${cfg.caddy.domain}.extraConfig = ''
              @hook {
                method POST
                path /
              }
              handle @hook {
                rewrite * /deploy
                reverse_proxy 127.0.0.1:${toString cfg.port}
              }

              handle {
                respond 404
              }
            '';
          };

          networking.firewall.allowedTCPPorts = lib.mkIf cfg.caddy.enable [
            80
            443
          ];

          environment.systemPackages = [ rebuildScript ];
        };
      };
  };
}
