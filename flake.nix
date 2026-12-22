{
  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
  };

  outputs = _: {
    nixosModules.default =
      {
        config,
        lib,
        pkgs,
        ...
      }:
      let
        cfg = config.services.catch;

        projectsFile = pkgs.writeText "projects.json" (
          builtins.toJSON (
            lib.mapAttrs (_: p: {
              repository = p.repository;
              flakeInput = p.flakeInput;
            }) (lib.filterAttrs (_: p: p.enable) cfg.projects)
          )
        );

        triggerScript = pkgs.writeShellApplication {
          name = "catch-trigger";
          runtimeInputs = [
            pkgs.coreutils
            pkgs.jq
          ];
          text = ''
            set -euo pipefail

            pending_dir="/run/catch/pending"
            projects_file=${lib.escapeShellArg "${projectsFile}"}

            repo="''${1:?repository.full_name required}"
            head_repo="''${2:-$repo}"

            if [[ ! "$repo" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ ]]; then
              echo "catch-trigger: invalid repository name: $repo" >&2
              exit 1
            fi

            if [[ "$head_repo" != "$repo" ]]; then
              echo "catch-trigger: repository mismatch: repository='$repo' head_repository='$head_repo'" >&2
              exit 1
            fi

            project="$(jq -r --arg repo "$repo" '
              to_entries[]
              | select(.value.repository == $repo)
              | .key
            ' "$projects_file" | head -n 1)"

            if [[ -z "$project" ]]; then
              echo "catch-trigger: no project configured for repository '$repo'" >&2
              exit 1
            fi

            if [[ ! "$project" =~ ^[A-Za-z0-9._-]+$ ]]; then
              echo "catch-trigger: invalid project name in config: $project" >&2
              exit 1
            fi

            mkdir -p "$pending_dir"

            tmp="$pending_dir/.''${project}.tmp.$$"
            : > "$tmp"
            mv -f "$tmp" "$pending_dir/$project"

            echo "catch: queued $project (repo: $repo)"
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

            LOCK_FILE="/run/lock/catch.lock"

            PENDING_DIR="/run/catch/pending"
            PROCESSING_DIR="/run/catch/processing"

            PROJECTS_FILE=${lib.escapeShellArg "${projectsFile}"}

            NIXOS_REPO=${lib.escapeShellArg cfg.nixosRepo}
            FLAKE_HOST=${lib.escapeShellArg cfg.flakeHost}

            GIT_USER_NAME=${lib.escapeShellArg cfg.gitUserName}
            GIT_USER_EMAIL=${lib.escapeShellArg cfg.gitUserEmail}

            GITHUB_TOKEN_FILE=${
              lib.escapeShellArg (if cfg.githubTokenFile == null then "" else cfg.githubTokenFile)
            }

            if [[ -z "''${GITHUB_TOKEN:-}" && -n "$GITHUB_TOKEN_FILE" && -r "$GITHUB_TOKEN_FILE" ]]; then
              # shellcheck disable=SC1090
              source "$GITHUB_TOKEN_FILE"
            fi

            mkdir -p /run/lock "$PENDING_DIR" "$PROCESSING_DIR"

            exec 9>"$LOCK_FILE"
            echo "catch: waiting for deploy lock..."
            flock 9
            echo "catch: lock acquired"

            cd "$NIXOS_REPO"

            resolve_sha() {
              local repo="$1"
              local api="https://api.github.com/repos/$repo/actions/runs?branch=main&event=push&status=success&per_page=20"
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
              | jq -r --arg repo "$repo" '
                  [.workflow_runs[]?
                    | select(.head_repository.full_name == $repo)
                    | .head_sha][0] // empty
                '
            }

            is_known_project() {
              local project="$1"
              jq -e --arg p "$project" '.[$p]' "$PROJECTS_FILE" >/dev/null 2>&1
            }

            project_repo() {
              local project="$1"
              jq -r --arg p "$project" '.[$p].repository' "$PROJECTS_FILE"
            }

            project_input() {
              local project="$1"
              jq -r --arg p "$project" '.[$p].flakeInput' "$PROJECTS_FILE"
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

            snapshot_pending() {
              local moved=1
              local f base
              for f in "$PENDING_DIR"/*; do
                [[ -e "$f" ]] || continue
                base="$(basename "$f")"
                [[ "$base" == .* ]] && continue
                mv -f "$f" "$PROCESSING_DIR/$base"
                moved=0
              done
              return "$moved"
            }

            clear_processing() {
              local f
              for f in "$PROCESSING_DIR"/*; do
                [[ -e "$f" ]] || continue
                rm -f -- "$f"
              done
            }

            list_processing() {
              local f base
              for f in "$PROCESSING_DIR"/*; do
                [[ -e "$f" ]] || continue
                base="$(basename "$f")"
                [[ "$base" == .* ]] && continue
                printf '%s\n' "$base"
              done
            }

            restore_flake_lock() {
              git -c safe.directory="$NIXOS_REPO" restore --source=HEAD --staged --worktree -- flake.lock \
                || echo "catch: failed to restore flake.lock from HEAD" >&2
            }

            recover_processing

            while true; do
              if ! snapshot_pending; then
                break
              fi

              mapfile -t queued_projects < <(list_processing)

              if [[ ''${#queued_projects[@]} -eq 0 ]]; then
                clear_processing
                continue
              fi

              echo "catch: processing queued projects: ''${queued_projects[*]}"

              for project in "''${queued_projects[@]}"; do
                if ! is_known_project "$project"; then
                  echo "catch: unknown project '$project', dropping marker" >&2
                  rm -f -- "$PROCESSING_DIR/$project"
                  continue
                fi

                if ! git -c safe.directory="$NIXOS_REPO" diff --quiet -- flake.lock \
                  || ! git -c safe.directory="$NIXOS_REPO" diff --cached --quiet -- flake.lock; then
                  echo "catch: flake.lock is dirty; refusing to deploy. current: $project; dropped markers for queued projects: $(IFS=', '; echo "''${queued_projects[*]}")" >&2
                  clear_processing
                  exit 1
                fi

                repo="$(project_repo "$project")"
                input="$(project_input "$project")"

                for attempt in 1 2 3; do
                  echo "catch: resolving latest successful CI commit for $project ($repo) (attempt $attempt/3)"
                  sha="$(resolve_sha "$repo" || true)"

                  if [[ ! "$sha" =~ ^[0-9a-f]{40}$ ]]; then
                    echo "catch: failed to resolve a successful CI commit for '$project' ($repo): $sha" >&2

                    if [[ "$attempt" -lt 3 ]]; then
                      echo "catch: retrying in 20s..."
                      sleep 20
                      continue
                    fi
                    
                    echo "catch: giving up on '$project'; dropping marker" >&2
                    rm -f -- "$PROCESSING_DIR/$project"
                    continue 2
                  fi

                  echo "catch: $project target commit $sha"
                  echo "catch: updating flake.lock for $project@$sha"

                  if ! nix flake lock --override-input "$input" "github:$repo/$sha"; then
                    echo "catch: nix flake lock failed for $project@$sha; dropping marker" >&2
                    restore_flake_lock
                    rm -f -- "$PROCESSING_DIR/$project"
                    continue 2
                  fi

                  if ! git -c safe.directory="$NIXOS_REPO" diff --quiet -- flake.lock; then
                    break
                  fi

                  echo "catch: flake.lock unchanged for $project@$sha"
                  if [[ "$attempt" -lt 3 ]]; then
                    echo "catch: possible GitHub API consistency delay; retrying in 20s..."
                    sleep 20
                    continue
                  fi

                  echo "catch: nothing to rebuild for $project; dropping marker"
                  rm -f -- "$PROCESSING_DIR/$project"
                  continue 2
                done

                echo "catch: rebuilding system for $project@$sha..."
                if nixos-rebuild switch --flake "$NIXOS_REPO#$FLAKE_HOST"; then
                  git -c safe.directory="$NIXOS_REPO" \
                      -c user.name="$GIT_USER_NAME" \
                      -c user.email="$GIT_USER_EMAIL" \
                      add flake.lock

                  if ! git -c safe.directory="$NIXOS_REPO" diff --cached --quiet -- flake.lock; then
                    git -c safe.directory="$NIXOS_REPO" \
                        -c user.name="$GIT_USER_NAME" \
                        -c user.email="$GIT_USER_EMAIL" \
                        commit -m "catch: deploy $project@$sha"
                  fi

                  echo "catch: deploy complete $project@$sha; dropping marker"
                  rm -f -- "$PROCESSING_DIR/$project"
                else
                  echo "catch: rebuild failed for $project@$sha; dropping marker" >&2
                  restore_flake_lock
                  rm -f -- "$PROCESSING_DIR/$project"
                  continue
                fi
              done
            done

            echo "catch: queue is empty"
          '';
        };

        updateScript = pkgs.writeShellApplication {
          name = "catch-update";
          runtimeInputs = [
            pkgs.coreutils
            pkgs.git
            pkgs.jq
            pkgs.nix
            pkgs.nixos-rebuild
            pkgs.util-linux
          ];
          text = ''
            set -euo pipefail

            LOCK_FILE="/run/lock/catch.lock"

            NIXOS_REPO=${lib.escapeShellArg cfg.nixosRepo}
            FLAKE_HOST=${lib.escapeShellArg cfg.flakeHost}

            GIT_USER_NAME=${lib.escapeShellArg cfg.gitUserName}
            GIT_USER_EMAIL=${lib.escapeShellArg cfg.gitUserEmail}

            usage() {
              cat <<'EOF'
            Usage:
              catch-update
              catch-update --all
              catch-update <input> [input ...]

            With no arguments:
              Rebuild the system using the current NixOS config and current flake.lock.

            --all:
              Update all flake inputs, then rebuild.

            <input> ...:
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

            mkdir -p /run/lock
            exec 9>"$LOCK_FILE"
            echo "catch: waiting for deploy lock..."
            flock 9
            echo "catch: lock acquired"

            cd "$NIXOS_REPO"

            update_inputs=()
            updated=0

            if [[ $# -eq 0 ]]; then
              echo "catch: rebuilding system without updating flake.lock..."
            else
              if [[ ! -f flake.lock ]]; then
                echo "catch-update: flake.lock not found in $NIXOS_REPO" >&2
                exit 1
              fi

              if [[ "''${1:-}" == "--all" ]]; then
                if [[ $# -ne 1 ]]; then
                  echo "catch-update: --all does not take input names" >&2
                  exit 1
                fi
                mapfile -t update_inputs < <(jq -r '.nodes.root.inputs | keys[]' flake.lock)
              else
                for input in "$@"; do
                  if [[ "$input" == --* ]]; then
                    echo "catch-update: unknown option '$input'" >&2
                    usage >&2
                    exit 1
                  fi
                  if ! jq -e --arg p "$input" '.nodes.root.inputs[$p]' flake.lock >/dev/null 2>&1; then
                    echo "catch-update: unknown root input '$input'" >&2
                    echo "catch-update: available root inputs:" >&2
                    jq -r '.nodes.root.inputs | keys[]' flake.lock >&2
                    exit 1
                  fi
                  update_inputs+=("$input")
                done
              fi

              if [[ ''${#update_inputs[@]} -eq 0 ]]; then
                echo "catch-update: no inputs to update" >&2
                exit 1
              fi

              if ! git -c safe.directory="$NIXOS_REPO" diff --quiet -- flake.lock \
                || ! git -c safe.directory="$NIXOS_REPO" diff --cached --quiet -- flake.lock; then
                echo "catch-update: flake.lock is dirty; refusing to update inputs" >&2
                exit 1
              fi

              lock_args=()
              for input in "''${update_inputs[@]}"; do
                lock_args+=(--update-input "$input")
              done

              echo "catch: updating flake inputs: ''${update_inputs[*]}"
              if ! nix flake lock "''${lock_args[@]}"; then
                echo "catch-update: nix flake lock failed, restoring flake.lock from HEAD" >&2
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
                      commit -m "catch: update inputs ''${update_inputs[*]}"
                      
                  echo "catch: flake.lock committed"
                else
                  echo "catch: flake.lock unchanged"
                fi
              fi
              echo "catch: rebuild complete"
            else
              if [[ "$updated" -eq 1 ]]; then
                echo "catch: rebuild failed, restoring flake.lock from HEAD" >&2
                git -c safe.directory="$NIXOS_REPO" restore --source=HEAD --staged --worktree -- flake.lock || true
              else
                echo "catch: rebuild failed" >&2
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
              { "source": "payload", "name": "repository.full_name" },
              { "source": "payload", "name": "workflow_run.head_repository.full_name" }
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
                    "value": "push",
                    "parameter": {
                      "source": "payload",
                      "name": "workflow_run.event"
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
          enable = lib.mkEnableOption "deployment management";

          port = lib.mkOption {
            type = lib.types.port;
            default = 8081;
            description = "Local port for the services.webhook receiver.";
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

          projects = lib.mkOption {
            type = lib.types.attrsOf (
              lib.types.submodule (
                { name, ... }:
                {
                  options = {
                    enable = lib.mkOption {
                      type = lib.types.bool;
                      default = true;
                      description = "Enable this project for automatic deployment.";
                    };

                    repository = lib.mkOption {
                      type = lib.types.str;
                      example = "mnmun/link";
                      description = "GitHub repository: owner/repo.";
                    };

                    flakeInput = lib.mkOption {
                      type = lib.types.str;
                      default = name;
                      example = "link";
                      description = "Name of the input in the flake.nix.";
                    };
                  };
                }
              )
            );
            default = { };
            description = "Projects handled by catch.";
          };
        };

        config = lib.mkIf cfg.enable {
          users.users.catch = {
            isSystemUser = true;
            group = "catch";
            home = "/var/empty";
            createHome = false;
          };

          users.groups.catch = { };

          systemd.tmpfiles.rules = [
            "d /run/catch 0750 catch catch -"
            "d /run/catch/pending 0750 catch catch -"
            "d /run/catch/processing 0750 root root -"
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
              ReadWritePaths = [ "/run/catch/pending" ];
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

            serviceConfig = {
              Type = "oneshot";
              User = "root";
              EnvironmentFile = lib.optionals (cfg.githubTokenFile != null) [ cfg.githubTokenFile ];
              ExecStart = "${deployScript}/bin/catch-deploy";
            };
          };

          systemd.paths.catch-deploy = {
            description = "Watch catch pending deploy queue";
            wantedBy = [ "multi-user.target" ];
            pathConfig = {
              DirectoryNotEmpty = "/run/catch/pending";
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

          environment.systemPackages = [ updateScript ];
        };
      };
  };
}
