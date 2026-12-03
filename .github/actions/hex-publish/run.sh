#!/usr/bin/env bash
set -euo pipefail

work="$HEX_RELEASE_WORK"
package="$HEX_RELEASE_PACKAGE"
directory="$HEX_RELEASE_DIRECTORY"
commit="$HEX_RELEASE_COMMIT"
if [ "$HEX_RELEASE_OPERATION" = qualify ]; then commit="$GITHUB_SHA"; fi
clean="$work/clean"

refuse() { printf 'Hex publication refused: %s\n' "$1" >&2; exit 1; }

[[ "$commit" =~ ^[0-9a-f]{40}$ ]] || refuse 'expected a full release commit SHA'
[[ "$directory" == . || "$directory" =~ ^[a-zA-Z0-9_][a-zA-Z0-9_.-]*(/[a-zA-Z0-9_][a-zA-Z0-9_.-]*)*$ ]] ||
  refuse 'package-directory must be . or a repository-relative directory'
mkdir "$clean"
cd "$GITHUB_WORKSPACE"

archive() (
  local operation="$1" path="$2"
  shift 2
  unset HEX_ORG_KEY_PUBLISH_API_READ ACTIONS_ID_TOKEN_REQUEST_TOKEN ACTIONS_ID_TOKEN_REQUEST_URL
  python3 -B -E -s "$HEX_ACTION_PATH/archive.py" "$operation" "$package" "$directory" "$commit" "$path" "$@"
)

hex() (
  local operation="$1" path="$2"
  unset GH_TOKEN
  case "$operation" in
    upload) ;;
    check-package) unset ACTIONS_ID_TOKEN_REQUEST_TOKEN ACTIONS_ID_TOKEN_REQUEST_URL ;;
    read-back) unset HEX_ORG_KEY_PUBLISH_API_READ ;;
    *) unset HEX_ORG_KEY_PUBLISH_API_READ ACTIONS_ID_TOKEN_REQUEST_TOKEN ACTIONS_ID_TOKEN_REQUEST_URL ;;
  esac
  cd "$clean"
  test ! -e mix.exs
  HEX_HOME="$work/hex" mix run --no-mix-exs "$HEX_ACTION_PATH/invoke.exs" \
    "$operation" "$package" "$directory" "$commit" "$path" "$HEX_RELEASE_QUALIFICATION_SHA"
)

case "$HEX_RELEASE_OPERATION" in
  qualify)
    hex check-client "$work"
    target="$GITHUB_WORKSPACE/$directory"
    test -f "$target/mix.exs" || refuse 'the package directory lacks mix.exs'
    mkdir "$work/qualified" "$work/consumer"
    (
      cd "$target"
      MIX_ENV=dev mix deps.get --check-locked
      MIX_ENV=dev mix compile --warnings-as-errors
      MIX_ENV=dev mix run --no-compile --no-start "$HEX_ACTION_PATH/docs.exs" "$work/qualified"
      MIX_ENV=dev mix hex.build --output "$work/qualified/package.tar"
      MIX_ENV=dev mix run --no-compile --no-deps-check --no-start -e '
        lockfile = Mix.Project.config()[:lockfile]
        if File.regular?(lockfile), do: File.cp!(lockfile, hd(System.argv()))
      ' -- "$work/consumer/mix.lock"
    )
    hex inspect "$work/qualified"
    archive qualify "$work/qualified"
    hex qualify "$work/qualified"

    app="$(cat "$work/qualified/app")"
    [[ "$app" =~ ^[a-z][a-z0-9_]*$ ]] || refuse 'invalid OTP application in the qualified archive'
    cat > "$work/consumer/mix.exs" <<EOF
defmodule HexArtifactConsumer.MixProject do
  use Mix.Project
  def project do
    [app: :hex_artifact_consumer, version: "0.0.0",
     deps: [{:$app, path: "../qualified/unpacked"}]]
  end
end
EOF
    (
      cd "$work/consumer"
      unset MIX_BUILD_PATH MIX_DEPS_PATH MIX_LOCKFILE
      MIX_ENV=prod mix deps.get --check-locked
      MIX_ENV=prod mix compile --warnings-as-errors
    )
    rm -rf -- "$work/qualified/docs" "$work/qualified/unpacked" "$work/qualified/app" \
      "$work/qualified/metadata.json" "$work/qualified/source-ref.json"
    ;;
  upload)
    run="$(archive fetch "$work" "$HEX_RELEASE_QUALIFICATION_RUN" "$HEX_RELEASE_DEFAULT_BRANCH")"
    hex check-package "$work"
    hex inspect "$work"
    archive plan "$work"
    hex upload "$work"
    unset HEX_ORG_KEY_PUBLISH_API_READ GH_TOKEN ACTIONS_ID_TOKEN_REQUEST_TOKEN ACTIONS_ID_TOKEN_REQUEST_URL
    qualification_sha="$(sha256sum "$work/qualified.json" | cut -d' ' -f1)"
    package_sha="$(sha256sum "$work/package.tar" | cut -d' ' -f1)"
    printf 'qualification-run=%s\nqualification-sha256=%s\npackage-sha256=%s\n' \
      "$run" "$qualification_sha" "$package_sha" >> "$GITHUB_OUTPUT"
    ;;
  read-back)
    [[ "$HEX_RELEASE_QUALIFICATION_RUN" =~ ^[1-9][0-9]*$ && "$HEX_RELEASE_QUALIFICATION_SHA" =~ ^[0-9a-f]{64}$ ]] ||
      refuse 'expected the upload job qualification run and manifest SHA-256'
    assets="$HEX_RELEASE_ASSETS"
    [[ "$assets" == /* ]] || refuse 'release-assets-directory must be absolute'
    archive fetch "$work" "$HEX_RELEASE_QUALIFICATION_RUN" "$HEX_RELEASE_DEFAULT_BRANCH" >/dev/null
    hex read-back "$work"
    version="$(python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1]))["version"])' "$work/qualified.json")"
    archive read-back "$work" "$version" "$assets"
    ;;
  *) refuse 'operation must be qualify, upload or read-back' ;;
esac
