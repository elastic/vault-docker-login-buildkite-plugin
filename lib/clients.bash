#!/usr/bin/env bash

explicit_clients_configured() {
  if [[ -n "$(compgen -A variable BUILDKITE_PLUGIN_VAULT_DOCKER_LOGIN_CLIENTS)" ]]; then
    return 0
  fi
  # Empty arrays/objects have no flattened variables. Buildkite also supplies
  # the configuration as JSON; look for the key, not its value or substrings.
  [[ "${BUILDKITE_PLUGIN_CONFIGURATION:-}" =~ \"clients\"[[:space:]]*: ]]
}

validate_clients() {
  local name client index help count=0
  CLIENTS=()
  while IFS= read -r name; do
    [[ "$name" =~ ^BUILDKITE_PLUGIN_VAULT_DOCKER_LOGIN_CLIENTS_[0-9]+$ ]] || {
      echo "clients must be a non-empty list of supported client names" >&2
      return 1
    }
    count=$((count + 1))
  done < <(compgen -A variable BUILDKITE_PLUGIN_VAULT_DOCKER_LOGIN_CLIENTS)

  if [[ "$count" -eq 0 ]]; then
    echo "clients must be a non-empty list of supported client names" >&2
    return 1
  fi
  for ((index = 0; index < count; index++)); do
    if ! client="$(printenv "BUILDKITE_PLUGIN_VAULT_DOCKER_LOGIN_CLIENTS_$index")"; then
      echo "clients must be a non-empty, contiguous list" >&2
      return 1
    fi
    case "$client" in
      docker | buildah | crane | cosign | podman | skopeo) ;;
      *)
        echo "Unsupported registry client: '$client' (expected docker, buildah, crane, cosign, podman or skopeo)" >&2
        return 1
        ;;
    esac
    if [[ " ${CLIENTS[*]:-} " == *" $client "* ]]; then
      echo "Duplicate registry client: $client" >&2
      return 1
    fi
    if ! client_available "$client"; then
      echo "Requested registry client is not available: $client" >&2
      return 1
    fi
    case "$client" in
      buildah | podman | skopeo)
        if ! help="$("$client" login --help 2>&1)" || [[ "$help" != *--compat-auth-file* ]]; then
          echo "Requested registry client must support login --compat-auth-file: $client" >&2
          return 1
        fi
        ;;
    esac
    CLIENTS+=("$client")
  done
}

client_available() {
  case "$1" in
    docker | buildah) "$1" --version >/dev/null 2>&1 ;;
    skopeo) skopeo version >/dev/null 2>&1 || skopeo --version >/dev/null 2>&1 ;;
    *) "$1" version >/dev/null 2>&1 ;;
  esac
}

cleanup_client_credentials() {
  local directory="${BUILDKITE_VAULT_DOCKER_LOGIN_CREDENTIALS_DIR:-}"
  [[ -n "$directory" ]] || return 0
  if [[ -e "$directory" ]]; then
    # Only remove files we own, never a user's config directory or credential helper.
    if [[ ! -f "$directory/.vault-docker-login" ]]; then
      echo "Refusing to clean unrecognized registry credentials directory: $directory" >&2
      return 1
    fi
    rm -f -- "$directory/docker/config.json" || return 1
    rm -f -- "$directory/.vault-docker-login" || return 1
    # Commands may add state under DOCKER_CONFIG. Preserve it without failing
    # the job or preventing restoration of the original auth environment.
    if [[ -d "$directory/docker" ]] && ! rmdir -- "$directory/docker"; then
      echo "WARNING: Credentials removed; could not remove temporary config directory (additional files may remain): $directory" >&2
    elif ! rmdir -- "$directory"; then
      echo "WARNING: Credentials removed; could not remove temporary directory (additional files may remain): $directory" >&2
    fi
  fi
  if [[ "${DOCKER_CONFIG:-}" == "$directory/docker" ]]; then
    if [[ "${BUILDKITE_VAULT_DOCKER_LOGIN_PREVIOUS_DOCKER_CONFIG_SET:-}" == x ]]; then
      export DOCKER_CONFIG="$BUILDKITE_VAULT_DOCKER_LOGIN_PREVIOUS_DOCKER_CONFIG"
    else
      unset DOCKER_CONFIG
    fi
  fi
  if [[ "${REGISTRY_AUTH_FILE:-}" == "$directory/docker/config.json" ]]; then
    if [[ "${BUILDKITE_VAULT_DOCKER_LOGIN_PREVIOUS_AUTH_FILE_SET:-}" == x ]]; then
      export REGISTRY_AUTH_FILE="$BUILDKITE_VAULT_DOCKER_LOGIN_PREVIOUS_AUTH_FILE"
    else
      unset REGISTRY_AUTH_FILE
    fi
  fi
  unset BUILDKITE_VAULT_DOCKER_LOGIN_CREDENTIALS_DIR
  unset BUILDKITE_VAULT_DOCKER_LOGIN_RETAIN_CREDENTIALS
  unset BUILDKITE_VAULT_DOCKER_LOGIN_PREVIOUS_DOCKER_CONFIG_SET BUILDKITE_VAULT_DOCKER_LOGIN_PREVIOUS_DOCKER_CONFIG
  unset BUILDKITE_VAULT_DOCKER_LOGIN_PREVIOUS_AUTH_FILE_SET BUILDKITE_VAULT_DOCKER_LOGIN_PREVIOUS_AUTH_FILE
}

login_requested_client() {
  local hostname="$REGISTRY_HOSTNAME"
  local -a command=("$client" login)
  if [[ "$client" == docker && "$hostname" == index.docker.io ]]; then
    hostname=""
  fi
  if [[ "$client" == crane ]]; then
    command=(crane auth login)
  fi
  case "$client" in
    buildah | podman | skopeo)
      command+=(--compat-auth-file "$DOCKER_CONFIG/config.json")
      ;;
  esac
  "${command[@]}" --username "$REGISTRY_USERNAME" --password-stdin "$hostname" <<<"$REGISTRY_PASSWORD"
}

login_requested_clients() {
  local client
  local directory="${BUILDKITE_VAULT_DOCKER_LOGIN_CREDENTIALS_DIR:-}"
  if [[ -n "$directory" ]]; then
    if [[ ! -f "$directory/.vault-docker-login" ||
      ! -f "$directory/docker/config.json" ||
      "${DOCKER_CONFIG:-}" != "$directory/docker" ||
      "${REGISTRY_AUTH_FILE:-}" != "$directory/docker/config.json" ]]; then
      echo "Cannot reuse plugin-owned registry credentials: inconsistent credential state" >&2
      return 1
    fi
  else
    if ! directory="$(mktemp -d "${TMPDIR:-/tmp}/vault-docker-login.XXXXXXXX")"; then
      echo "Could not create registry credentials directory" >&2
      return 1
    fi
    export BUILDKITE_VAULT_DOCKER_LOGIN_CREDENTIALS_DIR="$directory"
    if ! touch "$directory/.vault-docker-login"; then
      echo "Could not initialize registry credentials directory: $directory" >&2
      rmdir -- "$directory"
      return 1
    fi
    if ! mkdir "$directory/docker"; then
      echo "Could not initialize registry credentials directory: $directory" >&2
      cleanup_client_credentials
      return 1
    fi
    export BUILDKITE_VAULT_DOCKER_LOGIN_PREVIOUS_DOCKER_CONFIG_SET="${DOCKER_CONFIG+x}"
    export BUILDKITE_VAULT_DOCKER_LOGIN_PREVIOUS_DOCKER_CONFIG="${DOCKER_CONFIG:-}"
    export BUILDKITE_VAULT_DOCKER_LOGIN_PREVIOUS_AUTH_FILE_SET="${REGISTRY_AUTH_FILE+x}"
    export BUILDKITE_VAULT_DOCKER_LOGIN_PREVIOUS_AUTH_FILE="${REGISTRY_AUTH_FILE:-}"
    export DOCKER_CONFIG="$directory/docker"
    export REGISTRY_AUTH_FILE="$DOCKER_CONFIG/config.json"
    # A non-empty auths map prevents Docker from auto-selecting a native helper.
    # The reserved .invalid hostname contains no credentials.
    if ! printf '{"auths":{"vault-docker-login.invalid":{}}}\n' >"$DOCKER_CONFIG/config.json"; then
      cleanup_client_credentials
      return 1
    fi
  fi
  for client in "${CLIENTS[@]}"; do
    echo "Logging in to $REGISTRY_HOSTNAME as $REGISTRY_USERNAME with $client cli"
    if ! retry_login login_requested_client; then
      echo "Registry login failed for $client" >&2
      # Failed hooks may not propagate exports to pre-exit. Clean up here too,
      # even with disable_logout, so earlier successful logins cannot leak.
      cleanup_client_credentials
      return 1
    fi
  done
  if [[ "${BUILDKITE_PLUGIN_VAULT_DOCKER_LOGIN_DISABLE_LOGOUT:-false}" == true ]]; then
    export BUILDKITE_VAULT_DOCKER_LOGIN_RETAIN_CREDENTIALS=true
  fi
}
