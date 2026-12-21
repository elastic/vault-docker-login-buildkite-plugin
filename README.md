# Vault Docker Login Buildkite Plugin

Log into Docker, Buildah, Crane, Cosign, Podman or Skopeo with credentials stored in Vault.

## Properties

| Name             | Description                                               | Required | Default        |
|------------------|-----------------------------------------------------------|----------|----------------|
| `secret_path`    | The Vault secret path with `username`, `password` and `hostname` fields. | `true`   | ``             |
| `clients`        | Clients to log in. See [Multiple clients](#multiple-clients). | `false` | Auto-detect one client |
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

Set `clients` when a step needs more than one tool, for example to build and sign
an image:

`clients` is not in v0.8.1. Replace the version below with a release that includes it.

```yml
steps:
  - command: .buildkite/steps/container/push-manifest.sh
    plugins:
      - elastic/vault-docker-login#v0.8.1:
          secret_path: 'kv/ci/container-registry'
          clients: [buildah, cosign]
```

Supported names are `docker`, `buildah`, `crane`, `cosign`, `podman` and `skopeo`.
The list must be non-empty, with no duplicates, and every tool must be installed.
Clients log in in the listed order, each with its own retry limit. A failed login
fails the step. Buildah, Podman and Skopeo must support `login --compat-auth-file`.

With `clients` set, credentials go into a private temporary file, not your existing
credential store. The plugin exports `DOCKER_CONFIG` and `REGISTRY_AUTH_FILE` for
the step. Existing Docker settings, contexts, user-installed CLI plugins and other
logins are not copied. If your command runs in a container, pass both variables
through and mount the temporary directory.

Multiple plugin instances with `clients` set share this file, so a step can access
more than one registry.

### Cleanup

With `clients` set, the plugin removes its credentials at job exit and restores
the previous auth environment. Extra files such as Buildx state are left in place
with a warning; they do not fail the job. Failure to remove credentials is an error.

If any instance sets `disable_logout: true`, successful logins are kept and you
must clean them up yourself. A login failure removes all shared credentials,
even with logout disabled. Forced termination that prevents hooks from running
also requires agent-side cleanup.

### Without `clients`

The existing behavior is unchanged: log in with the first available tool in this
order: Docker, Buildah, Crane, Cosign, Podman, Skopeo. If none is installed, write
`$HOME/.docker/config.json`.

This mode uses existing credential locations. Cosign credentials are not removed
at exit; the no-client fallback deletes the whole Docker config file. Set `clients`
to keep plugin credentials separate from existing credentials.

### Vault secrets

Your secret must contain non-empty `username`, `password` and `hostname` fields.
Paths starting with `kv` use `vault kv get`; all others, including `secret/`, use
`vault read`.

A password-only secret is not enough, even if your script supplies the username
and hostname. Use a three-field secret readable through the path rules above.
Setting `clients` does not change how secrets are read.
