# Vault Docker Login Buildkite Plugin

Log into Docker, Buildah, Crane, Cosign, Podman or Skopeo with credentials stored in Vault.

## Properties

| Name             | Description                                               | Required | Default        |
|------------------|-----------------------------------------------------------|----------|----------------|
| `secret_path`    | The Vault secret path with `username`, `password` and `hostname` fields. | `true`   | ``             |
| `clients`        | Non-empty list of clients to authenticate, in order: `docker`, `buildah`, `crane`, `cosign`, `podman`, `skopeo`. Every requested executable must be available. | `false` | Auto-detect one client |
| `disable_logout` | Whether to logout after running the command.              | `false`  | `false`        |
| `retries`        | Number of times to retry a failed login attempt.          | `false`  | `3`            |
| `retry_delay`    | Base delay in seconds between retries; doubles with each retry (exponential backoff). | `false`  | `5`            |

## Example

Add the following to your `pipeline.yml`:

```yml
steps:
  - command: ls
    plugins:
      - elastic/vault-docker-login#v0.8.1:
          secret_path: 'secret/ci/elastic-<<your-repo>>/container-registry/<<credentials>>'
          disable_logout: true
          retries: 3
          retry_delay: 5
```

### Multiple clients

```yml
steps:
  - command: .buildkite/steps/container/push-manifest.sh
    plugins:
      - elastic/vault-docker-login#<version-containing-clients>:
          secret_path: 'kv/ci/container-registry'
          clients: [buildah, cosign]
```

With `clients`, the plugin validates all names and executables before retrieving
credentials, then logs into each client in the listed order. An empty list,
unknown name, duplicate or unavailable client is an error. Each client gets its
own `retries` budget and exponential backoff; exhausting it fails the hook.
Passwords are passed on stdin.

Explicit client selection uses a private temporary directory and exports
`DOCKER_CONFIG` for Docker/Crane/Cosign and `REGISTRY_AUTH_FILE` for
Buildah/Podman/Skopeo, pointing to the same Docker-compatible credential file.
Buildah/Podman/Skopeo must support `login --compat-auth-file`; this option forces
file-backed storage instead of system-configured credential helpers. Docker's
automatic native helper selection is also disabled for this private config.
These variables carry authentication from Buildkite's
`pre-command` hook into the command and `pre-exit` hook. Existing config files,
credential helpers and unrelated credentials are not modified; existing
credentials are not copied into these isolated files. Commands must honor the
exported variables, and containerized commands must also mount the temporary
directory and pass the variables through.

Repeated explicit-mode instances in the same step share this private credential
file, so logins for multiple registries remain available together. Cleanup removes
the shared credentials once and restores the original environment. If any
successful instance sets `disable_logout: true`, the shared credentials are retained
for caller-managed cleanup. A login failure in any instance removes all shared
credentials, regardless of `disable_logout`.

The `pre-exit` hook removes the plugin-owned credential files and restores the
previous auth environment variables without needing Vault, the client executables
or a Cosign logout command. If any login fails,
the `pre-command` hook immediately removes all its credential files, including
those from earlier successful logins, even when `disable_logout: true`.
After successful login, `disable_logout: true` retains the temporary credentials;
the caller is responsible for removing them. Forced termination that prevents
hooks from running also requires agent-side cleanup.

Omitting `clients` preserves the legacy behavior: use only the first available
client in the order Docker, Buildah, Crane, Cosign, Podman, Skopeo; if none is
available, write `$HOME/.docker/config.json`. Legacy mode continues using the
clients' existing credential locations and logout behavior (including no Cosign
logout and whole-file removal for the no-client fallback). Use explicit clients
for isolated credentials and scoped cleanup.

### Vault secret contract

The secret must provide non-empty `username`, `password` and `hostname` fields.
The plugin still uses `vault kv get -field=...` for paths starting with `kv`,
and `vault read -field=...` for other paths, including `secret/`.

A password-only secret consumed with `vault kv get`, with username and hostname
supplied by the calling script, is **not** directly compatible. Before migrating
such a caller, decide whether to provision a plugin-compatible three-field
secret at a path supported by these rules or separately extend the plugin's
credential inputs and Vault method selection. Setting `clients` alone does not
change this contract or infer additional secret fields.
