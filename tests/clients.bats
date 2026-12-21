#!/usr/bin/env bats
# shellcheck disable=SC2030,SC2031

setup() {
  load "${BATS_PLUGIN_PATH}/load.bash"
  export TEST_ROOT
  TEST_ROOT="$(mktemp -d)"
  export TMPDIR="$TEST_ROOT/tmp"
  mkdir "$TMPDIR" "$TEST_ROOT/bin" "$TEST_ROOT/existing-docker"
  export TEST_CLIENT_LOG="$TEST_ROOT/clients.log"
  export TEST_VAULT_LOG="$TEST_ROOT/vault.log"
  touch "$TEST_CLIENT_LOG" "$TEST_VAULT_LOG"
  local client
  for client in vault docker buildah crane cosign podman skopeo; do
    ln -s "$PWD/tests/fixtures/registry-cli" "$TEST_ROOT/bin/$client"
  done
  export PATH="$TEST_ROOT/bin:$PATH"
  export DOCKER_CONFIG="$TEST_ROOT/existing-docker"
  export REGISTRY_AUTH_FILE="$TEST_ROOT/existing-auth.json"
  echo '{"auths":{"unrelated.example.com":{"auth":"keep"}},"credsStore":"keep"}' >"$DOCKER_CONFIG/config.json"
  echo '{"auths":{"other.example.com":{"auth":"keep"}}}' >"$REGISTRY_AUTH_FILE"
  export BUILDKITE_PLUGIN_VAULT_DOCKER_LOGIN_SECRET_PATH="kv/docker-login"
  export BUILDKITE_PLUGIN_VAULT_DOCKER_LOGIN_RETRIES=0
  export BUILDKITE_PLUGIN_VAULT_DOCKER_LOGIN_RETRY_DELAY=0
  export BUILDKITE_PLUGIN_VAULT_DOCKER_LOGIN_CLIENTS_0=buildah
  export BUILDKITE_PLUGIN_VAULT_DOCKER_LOGIN_CLIENTS_1=cosign
}

teardown() {
  rm -rf -- "$TEST_ROOT"
}

@test "Explicit buildah and cosign credentials survive into command and are removed by a separate pre-exit hook" {
  run bash -c '
    source hooks/pre-command
    directory="$BUILDKITE_VAULT_DOCKER_LOGIN_CREDENTIALS_DIR"
    test -s "$REGISTRY_AUTH_FILE" && test -s "$DOCKER_CONFIG/config.json"
    test "$(stat -c %a "$directory")" = 700
    export TEST_VAULT_UNAVAILABLE=true
    bash -c '"'"'
      source hooks/pre-exit
      test "$DOCKER_CONFIG" = "$TEST_ROOT/existing-docker"
      test "$REGISTRY_AUTH_FILE" = "$TEST_ROOT/existing-auth.json"
    '"'"'
    test ! -e "$directory"
    hooks/pre-exit
  '
  assert_success
  [ "$(wc -l <"$TEST_CLIENT_LOG")" -eq 2 ]
  grep -q '^buildah login --compat-auth-file .* --username username --password-stdin registry.example.com$' "$TEST_CLIENT_LOG"
  [ "$(tail -n 1 "$TEST_CLIENT_LOG")" = "cosign login --username username --password-stdin registry.example.com" ]
  [ "$(cat "$DOCKER_CONFIG/config.json")" = '{"auths":{"unrelated.example.com":{"auth":"keep"}},"credsStore":"keep"}' ]
  [ "$(cat "$REGISTRY_AUTH_FILE")" = '{"auths":{"other.example.com":{"auth":"keep"}}}' ]
}

@test "All supported clients use their expected login command" {
  export BUILDKITE_PLUGIN_VAULT_DOCKER_LOGIN_CLIENTS_0=docker
  export BUILDKITE_PLUGIN_VAULT_DOCKER_LOGIN_CLIENTS_1=buildah
  export BUILDKITE_PLUGIN_VAULT_DOCKER_LOGIN_CLIENTS_2=crane
  export BUILDKITE_PLUGIN_VAULT_DOCKER_LOGIN_CLIENTS_3=cosign
  export BUILDKITE_PLUGIN_VAULT_DOCKER_LOGIN_CLIENTS_4=podman
  export BUILDKITE_PLUGIN_VAULT_DOCKER_LOGIN_CLIENTS_5=skopeo
  run bash -c 'source hooks/pre-command; hooks/pre-exit'
  assert_success
  [ "$(wc -l <"$TEST_CLIENT_LOG")" -eq 6 ]
  grep -q '^crane auth login --username username --password-stdin registry.example.com$' "$TEST_CLIENT_LOG"
}

@test "Repeated explicit instances preserve both registries and clean shared credentials once" {
  run bash -c '
    source hooks/pre-command
    first_directory="$BUILDKITE_VAULT_DOCKER_LOGIN_CREDENTIALS_DIR"
    export TEST_REGISTRY_HOSTNAME=second.example.com
    export BUILDKITE_PLUGIN_VAULT_DOCKER_LOGIN_SECRET_PATH=kv/second-registry
    source hooks/pre-command
    test "$BUILDKITE_VAULT_DOCKER_LOGIN_CREDENTIALS_DIR" = "$first_directory"
    test "$(find "$TMPDIR" -name .vault-docker-login | wc -l)" -eq 1
    jq -e '"'"'.auths["registry.example.com"].auth and .auths["second.example.com"].auth'"'"' "$REGISTRY_AUTH_FILE"
    source hooks/pre-exit
    test ! -e "$first_directory"
    test "$DOCKER_CONFIG" = "$TEST_ROOT/existing-docker"
    test "$REGISTRY_AUTH_FILE" = "$TEST_ROOT/existing-auth.json"
    source hooks/pre-exit
    test -z "$(ls -A "$TMPDIR")"
  '
  assert_success
  [ "$(wc -l <"$TEST_CLIENT_LOG")" -eq 4 ]
  grep -q '"auth":"keep"' "$DOCKER_CONFIG/config.json"
  grep -q '"auth":"keep"' "$REGISTRY_AUTH_FILE"
}

@test "Failure in a later instance cleans earlier credentials even without propagating failed hook exports" {
  run bash -c '
    source hooks/pre-command
    directory="$BUILDKITE_VAULT_DOCKER_LOGIN_CREDENTIALS_DIR"
    export TEST_REGISTRY_HOSTNAME=second.example.com
    export TEST_FAIL_CLIENT=cosign
    export BUILDKITE_PLUGIN_VAULT_DOCKER_LOGIN_DISABLE_LOGOUT=true
    if bash -c "source hooks/pre-command"; then exit 1; fi
    test ! -e "$directory"
    export BUILDKITE_PLUGIN_VAULT_DOCKER_LOGIN_DISABLE_LOGOUT=false
    source hooks/pre-exit
    test "$DOCKER_CONFIG" = "$TEST_ROOT/existing-docker"
    test "$REGISTRY_AUTH_FILE" = "$TEST_ROOT/existing-auth.json"
    test -z "$(ls -A "$TMPDIR")"
  '
  assert_success
}

@test "Any instance disabling logout retains the shared store in either hook order" {
  local retain_first
  for retain_first in true false; do
    export TEST_RETAIN_FIRST="$retain_first"
    run bash -c '
      export BUILDKITE_PLUGIN_VAULT_DOCKER_LOGIN_DISABLE_LOGOUT="$TEST_RETAIN_FIRST"
      source hooks/pre-command
      directory="$BUILDKITE_VAULT_DOCKER_LOGIN_CREDENTIALS_DIR"
      export TEST_REGISTRY_HOSTNAME=second.example.com
      export BUILDKITE_PLUGIN_VAULT_DOCKER_LOGIN_DISABLE_LOGOUT="$([[ "$TEST_RETAIN_FIRST" == true ]] && echo false || echo true)"
      source hooks/pre-command
      source hooks/pre-exit
      export BUILDKITE_PLUGIN_VAULT_DOCKER_LOGIN_DISABLE_LOGOUT="$TEST_RETAIN_FIRST"
      source hooks/pre-exit
      test "$BUILDKITE_VAULT_DOCKER_LOGIN_CREDENTIALS_DIR" = "$directory"
      jq -e '"'"'.auths["registry.example.com"].auth and .auths["second.example.com"].auth'"'"' "$REGISTRY_AUTH_FILE"
      cleanup_client_credentials
    '
    assert_success
  done
}

@test "Docker Hub special handling does not change the hostname for later clients" {
  export TEST_REGISTRY_HOSTNAME=index.docker.io
  export BUILDKITE_PLUGIN_VAULT_DOCKER_LOGIN_CLIENTS_0=docker
  run bash -c 'source hooks/pre-command; hooks/pre-exit'
  assert_success
  grep -q '^docker login --username username --password-stdin $' "$TEST_CLIENT_LOG"
  grep -q '^cosign login --username username --password-stdin index.docker.io$' "$TEST_CLIENT_LOG"
}

@test "Missing or invalid clients fail before reading secrets or logging in" {
  export BUILDKITE_PLUGIN_VAULT_DOCKER_LOGIN_CLIENTS_1=unsupported
  run hooks/pre-command
  assert_failure
  assert_output --partial "Unsupported registry client: 'unsupported'"
  [ ! -s "$TEST_CLIENT_LOG" ]
  [ ! -s "$TEST_VAULT_LOG" ]

  export BUILDKITE_PLUGIN_VAULT_DOCKER_LOGIN_CLIENTS_1=cosign
  export TEST_UNAVAILABLE_CLIENT=cosign
  run hooks/pre-command
  assert_failure
  assert_output --partial "Requested registry client is not available: cosign"
  [ ! -s "$TEST_CLIENT_LOG" ]
  [ ! -s "$TEST_VAULT_LOG" ]
}

@test "Clients that cannot guarantee isolated file storage fail before fetching credentials" {
  export TEST_NO_COMPAT_CLIENT=buildah
  run hooks/pre-command
  assert_failure
  assert_output --partial 'Requested registry client must support login --compat-auth-file: buildah'
  [ ! -s "$TEST_CLIENT_LOG" ]
  [ ! -s "$TEST_VAULT_LOG" ]
}

@test "Empty scalar, duplicate, empty item and non-contiguous client lists fail clearly" {
  export BUILDKITE_PLUGIN_VAULT_DOCKER_LOGIN_CLIENTS=""
  run hooks/pre-command
  assert_failure
  assert_output --partial "clients must be a non-empty list"
  unset BUILDKITE_PLUGIN_VAULT_DOCKER_LOGIN_CLIENTS

  export BUILDKITE_PLUGIN_VAULT_DOCKER_LOGIN_CLIENTS_1=buildah
  run hooks/pre-command
  assert_failure
  assert_output --partial "Duplicate registry client: buildah"

  export BUILDKITE_PLUGIN_VAULT_DOCKER_LOGIN_CLIENTS_1=""
  run hooks/pre-command
  assert_failure
  assert_output --partial "Unsupported registry client: ''"

  unset BUILDKITE_PLUGIN_VAULT_DOCKER_LOGIN_CLIENTS_0
  run hooks/pre-command
  assert_failure
  assert_output --partial "clients must be a non-empty, contiguous list"
  [ ! -s "$TEST_CLIENT_LOG" ]
}

@test "Empty arrays and objects are rejected using Buildkite raw configuration" {
  unset BUILDKITE_PLUGIN_VAULT_DOCKER_LOGIN_CLIENTS_0 BUILDKITE_PLUGIN_VAULT_DOCKER_LOGIN_CLIENTS_1
  export BUILDKITE_PLUGIN_CONFIGURATION='{"secret_path":"kv/docker-login","clients":[]}'
  run hooks/pre-command
  assert_failure
  assert_output --partial 'clients must be a non-empty list'

  export BUILDKITE_PLUGIN_CONFIGURATION='{"secret_path":"kv/docker-login","clients":{}}'
  run hooks/pre-command
  assert_failure
  assert_output --partial 'clients must be a non-empty list'
  [ ! -s "$TEST_CLIENT_LOG" ]
  [ ! -s "$TEST_VAULT_LOG" ]
}

@test "Each requested client gets its own retry budget without repeating successful clients" {
  export BUILDKITE_PLUGIN_VAULT_DOCKER_LOGIN_RETRIES=1
  export TEST_RETRY_CLIENT=all
  run bash -c 'source hooks/pre-command; hooks/pre-exit'
  assert_success
  assert_output --partial 'Login attempt 1/2 failed, retrying in 0 second(s)...'
  [ "$(grep -c '^buildah ' "$TEST_CLIENT_LOG")" -eq 2 ]
  [ "$(grep -c '^cosign ' "$TEST_CLIENT_LOG")" -eq 2 ]
}

@test "First client failure removes credentials and does not attempt later clients" {
  export TEST_FAIL_CLIENT=buildah
  run hooks/pre-command
  assert_failure
  assert_output --partial 'Registry login failed for buildah'
  [ "$(wc -l <"$TEST_CLIENT_LOG")" -eq 1 ]
  [ -z "$(ls -A "$TMPDIR")" ]
}

@test "Partial failure cleans every owned credential even with disable_logout and conditional sourcing" {
  export BUILDKITE_PLUGIN_VAULT_DOCKER_LOGIN_RETRIES=1
  export BUILDKITE_PLUGIN_VAULT_DOCKER_LOGIN_DISABLE_LOGOUT=true
  export TEST_FAIL_CLIENT=cosign
  run bash -c 'if source hooks/pre-command; then exit 0; else exit 1; fi'
  assert_failure
  assert_output --partial 'Registry login failed for cosign'
  [ "$(grep -c '^buildah ' "$TEST_CLIENT_LOG")" -eq 1 ]
  [ "$(grep -c '^cosign ' "$TEST_CLIENT_LOG")" -eq 2 ]
  [ -z "$(ls -A "$TMPDIR")" ]
  grep -q '"auth":"keep"' "$DOCKER_CONFIG/config.json"
  grep -q '"auth":"keep"' "$REGISTRY_AUTH_FILE"

  export TEST_VAULT_UNAVAILABLE=true
  run hooks/pre-exit
  assert_success
  assert_output --partial 'No plugin-owned container registry credentials to clean up'
}

@test "Successful logins retain owned credentials when logout is disabled" {
  export BUILDKITE_PLUGIN_VAULT_DOCKER_LOGIN_DISABLE_LOGOUT=true
  run bash -c '
    source hooks/pre-command
    hooks/pre-exit
    test -s "$REGISTRY_AUTH_FILE" && test -s "$DOCKER_CONFIG/config.json"
  '
  assert_success
  assert_output --partial 'Skipping container registry logout'
}

@test "Cleanup preserves extra Docker state without failing or skipping environment restoration" {
  run bash -c '
    source hooks/pre-command
    directory="$BUILDKITE_VAULT_DOCKER_LOGIN_CREDENTIALS_DIR"
    mkdir -p "$DOCKER_CONFIG/buildx"
    echo keep >"$DOCKER_CONFIG/buildx/state"
    echo keep >"$directory/keep"
    source hooks/pre-exit
    test "$(cat "$directory/docker/buildx/state")" = keep
    test "$(cat "$directory/keep")" = keep
    test ! -e "$directory/docker/config.json"
    test ! -e "$directory/.vault-docker-login"
    test "$DOCKER_CONFIG" = "$TEST_ROOT/existing-docker"
    test "$REGISTRY_AUTH_FILE" = "$TEST_ROOT/existing-auth.json"
    test "${BUILDKITE_VAULT_DOCKER_LOGIN_CREDENTIALS_DIR+x}" != x
    source hooks/pre-exit
  '
  assert_success
  assert_output --partial 'WARNING: Credentials removed; could not remove temporary config directory'
  grep -q '"auth":"keep"' "$DOCKER_CONFIG/config.json"
  grep -q '"auth":"keep"' "$REGISTRY_AUTH_FILE"
}

@test "Cleanup warns about files at the temporary root and restores unset auth variables" {
  unset DOCKER_CONFIG REGISTRY_AUTH_FILE
  run bash -c '
    source hooks/pre-command
    directory="$BUILDKITE_VAULT_DOCKER_LOGIN_CREDENTIALS_DIR"
    touch "$directory/keep"
    source hooks/pre-exit
    test -f "$directory/keep"
    test ! -e "$directory/docker"
    test "${DOCKER_CONFIG+x}" != x
    test "${REGISTRY_AUTH_FILE+x}" != x
    test "${BUILDKITE_VAULT_DOCKER_LOGIN_CREDENTIALS_DIR+x}" != x
  '
  assert_success
  assert_output --partial 'WARNING: Credentials removed; could not remove temporary directory'
}

@test "Cleanup restores originally unset auth environment variables" {
  unset DOCKER_CONFIG REGISTRY_AUTH_FILE
  run bash -c '
    source hooks/pre-command
    source hooks/pre-exit
    test "${DOCKER_CONFIG+x}" != x
    test "${REGISTRY_AUTH_FILE+x}" != x
  '
  assert_success
}

@test "Missing Vault fields fail before any client login" {
  export TEST_MISSING_FIELD=username
  run hooks/pre-command
  assert_failure
  assert_output --partial 'No value found for username'
  [ ! -s "$TEST_CLIENT_LOG" ]
  [ -z "$(ls -A "$TMPDIR")" ]
}

@test "secret paths retain the existing vault read contract" {
  export BUILDKITE_PLUGIN_VAULT_DOCKER_LOGIN_SECRET_PATH=secret/registry
  run bash -c 'source hooks/pre-command; hooks/pre-exit'
  assert_success
  [ "$(head -n 1 "$TEST_VAULT_LOG")" = "read -field=username secret/registry" ]
}
