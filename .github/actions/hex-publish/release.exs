unless is_nil(Mix.Project.get()), do: Mix.raise("Hex release operations require a clean directory")

defmodule BaseLabs.HexRelease do
  @api "https://hex.pm/api"
  @name ~r/\A[a-z][a-z0-9_]*\z/
  @sha256 ~r/\A[0-9a-f]{64}\z/

  def start! do
    expected = Path.join(__DIR__, "hex-version") |> File.read!() |> String.trim()
    check(Regex.match?(~r/\A[0-9]+\.[0-9]+\.[0-9]+\z/, expected), "invalid Hex action pin")
    check(Code.ensure_loaded?(Hex) and Hex.version() == expected,
          "installed Hex does not match the Hex action pin (expected #{expected})")
    Hex.start()
    check(Hex.API.Client.build_config(nil, []).api_url == @api, "unexpected Hex API origin")
  end

  def main(["check-client" | _]), do: start!()
  def main([operation, package, directory, commit, work, qualification_sha]) do
    start!()
    [name | rest] = package |> String.split("/") |> Enum.reverse()
    check(Regex.match?(@name, name) and rest in [[], ["baselabs"]], "invalid Hex package identity")
    repo = List.first(rest)
    if operation == "check-package" do
      config = if repo, do: organization_config!(), else: api_config(nil, nil)
      require_existing_package!(config, name)
    else
      tar = File.read!(Path.join(work, "package.tar"))
      %{metadata: %{"app" => app, "name" => ^name, "version" => version} = metadata} =
        Hex.Tar.unpack!({:binary, tar}, :memory)

      check(is_binary(app) and Regex.match?(@name, app), "invalid OTP application in package metadata")
      check(is_binary(version) and match?({:ok, _}, Version.parse(version)), "invalid package version")
      target = %{repo: repo, name: name, app: app, version: version, checksum: digest(tar)}
      identity = %{"package" => package, "directory" => directory, "commit" => commit, "version" => version}
      operate(operation, {target, identity, work, tar}, qualification_sha, metadata)
    end
  rescue
    e in Mix.Error -> Mix.raise(e.message)
    _ -> Mix.raise("could not read the archive or complete the Hex release operation")
  catch
    _, _ -> Mix.raise("could not complete the Hex release operation")
  end

  defp operate("inspect", {target, _identity, work, _tar}, _sha, metadata) do
    requirements =
      Map.new(Map.fetch!(metadata, "requirements"), fn {name, fields} ->
        check(is_map(fields) and Map.keys(fields) -- ["app", "optional", "requirement", "repository"] == [],
              "invalid archive requirement metadata")
        defaults = %{"app" => name, "optional" => false, "repository" => "hexpm"}
        fields = Map.merge(defaults, fields)
        {name, Map.update!(fields, "repository", &(&1 || "hexpm"))}
      end)

    inspection = %{"name" => target.name, "version" => target.version, "app" => target.app,
                   "requirements" => requirements, "files" => Map.fetch!(metadata, "files")}
    File.write!(Path.join(work, "metadata.json"), JSON.encode!(inspection))
  end

  defp operate("qualify", {target, identity, work, _tar}, _sha, _metadata) do
    root = Path.join(work, "docs")
    check(File.regular?(Path.join(root, "index.html")), "qualified docs lack root index.html")
    source_ref = JSON.decode!(File.read!(Path.join(work, "source-ref.json")))
    record = %{"package" => target.name, "version" => target.version, "commit" => identity["commit"],
               "source_ref" => source_ref}

    files =
      Path.join(root, "**")
      |> Path.wildcard()
      |> Enum.flat_map(fn path ->
        case File.lstat!(path).type do
          :directory -> []
          :regular -> [{String.to_charlist(Path.relative_to(path, root)), File.read!(path)}]
          _ -> Mix.raise("qualified docs contain a linked or nonregular file")
        end
      end)
      |> List.keystore(~c"release.json", 0, {~c"release.json", JSON.encode!(record)})

    {:ok, docs} = :mix_hex_tarball.create_docs(files)
    File.write!(Path.join(work, "docs.tar.gz"), docs)
    File.write!(Path.join(work, "qualified.json"), JSON.encode!(qualified_manifest(target, identity, docs)))
    File.write!(Path.join(work, "app"), target.app)
  end

  defp operate("upload", {target, _identity, work, tar}, _sha, _metadata) do
    docs = File.read!(Path.join(work, "docs.tar.gz"))
    aliases = JSON.decode!(File.read!(Path.join(work, "aliases.json")))
    check(valid_aliases?(aliases), "invalid package aliases")
    upload(target, tar, docs, aliases)
  end

  defp operate("read-back", {target, identity, work, tar}, qualification_sha, _metadata) do
    docs = File.read!(Path.join(work, "docs.tar.gz"))
    manifest = File.read!(Path.join(work, "qualified.json"))
    check(digest(manifest) == qualification_sha, "qualified manifest differs from the upload job's SHA-256")
    check(JSON.decode!(manifest) == qualified_manifest(target, identity, docs),
          "qualified artifact identity or archive checksums differ")
    read_back!(target, tar, docs)
    File.write!(Path.join(work, "served-docs.tar.gz"), docs)
  end

  defp qualified_manifest(target, identity, docs) do
    Map.merge(identity, %{"package_sha256" => target.checksum, "docs_sha256" => digest(docs)})
  end

  defp repo_id(%{repo: nil}), do: "hexpm"
  defp repo_id(%{repo: repo}), do: "hexpm:" <> repo

  defp registry_state!(target, attempts) do
    case Hex.Repo.get_package(repo_id(target), target.name, nil) do
      {:ok, {200, _, %{releases: releases}}} when is_list(releases) ->
        case Enum.find(releases, &(&1.version == target.version)) do
          nil when attempts > 1 ->
            Process.sleep(5_000)
            registry_state!(target, attempts - 1)
          nil -> :missing
          release ->
            check(not Map.has_key?(release, :retired), "Hex release is retired")
            check(Base.encode16(release.outer_checksum, case: :lower) == target.checksum,
                  "served package differs from the qualified archive")
            :served
        end

      {:ok, {404, _, _}} when attempts > 1 ->
        Process.sleep(5_000)
        registry_state!(target, attempts - 1)

      response ->
        read_error!("signed registry", response)
    end
  end

  def read_back!(target, tar, docs) do
    repo = repo_id(target)
    case wait_for("package archive", fn -> Hex.Repo.get_tarball(repo, target.name, target.version) end) do
      ^tar -> :ok
      _ -> Mix.raise("served package bytes differ from the qualified archive")
    end
    check(registry_state!(target, 30) == :served, "the signed registry does not list the served package")

    case wait_for("docs archive", fn -> Hex.Repo.get_docs(repo, target.name, target.version) end) do
      ^docs -> :ok
      _ -> Mix.raise("served docs bytes differ from the qualified archive")
    end
  end

  defp wait_for(resource, request, attempts \\ 30) do
    case request.() do
      {:ok, {200, _, bytes}} when is_binary(bytes) -> bytes
      {:ok, {404, _, _}} when attempts > 1 ->
        Process.sleep(5_000)
        wait_for(resource, request, attempts - 1)
      response -> read_error!(resource, response)
    end
  end

  defp read_error!(resource, response) do
    reason =
      case response do
        {:error, {:auth_error, _}} -> "authentication failed"
        {:ok, {status, _, _}} when status in [401, 403] -> "authentication failed"
        {:ok, {404, _, _}} -> "absent from Hex"
        _ -> "unexpected registry response"
      end

    Mix.raise("Hex #{resource} read failed: #{reason}")
  end

  def organization_config! do
    key = System.get_env("HEX_ORG_KEY_PUBLISH_API_READ", "")
    check(String.trim(key) != "", "missing organization API-read key")
    org = api_config("baselabs", key)
    # Hex uses the same 404 for absence and for a key of another organization.
    case :mix_hex_api.get(org, ["repos", "baselabs"]) do
      {:ok, {200, _, %{"name" => "baselabs"}}} -> org
      _ -> Mix.raise("could not confirm access to the BaseLabs Hex organization")
    end
  end

  defp require_existing_package!(config, name) do
    check(package_status!(config, name) == :present,
          "Hex does not serve package #{name}; first publication is the owner's decision")
  end

  def package_status!(config, name) do
    case :mix_hex_api_package.get(config, name) do
      {:ok, {200, _, %{"name" => ^name}}} -> :present
      {:ok, {404, _, _}} -> :absent
      _ -> Mix.raise("Hex did not confirm package #{name}; publication refused")
    end
  end

  defp upload(target, tar, docs, aliases) do
    org = organization_config!()
    config = if target.repo, do: org, else: api_config(nil, nil)
    require_existing_package!(config, target.name)
    check_collision!(target, org, aliases)
    IO.puts("Hex collision check passed")
    target = Map.put(target, :read, config)
    # Plan against the API-read view before minting any package token.
    case live!(target) do
      {:served, true} -> IO.puts("Hex already serves the qualified package and its docs")
      planned -> with_upload_token(target, fn target -> apply_upload(target, planned, tar, docs) end)
    end
  end

  defp valid_aliases?(aliases) do
    is_list(aliases) and Enum.all?(aliases, fn alias_name ->
      is_binary(alias_name) and Regex.match?(~r/\A(?:baselabs\/)?[a-z][a-z0-9_]*\z/, alias_name)
    end)
  end

  def check_collision!(target, org, aliases, scope \\ :counterpart) do
    public = api_config(nil, nil)
    names = [target.app, target.name | Enum.map(aliases, &(String.split(&1, "/") |> List.last()))]
    names = names ++ Enum.map(names, &(&1 <> "_private"))
    if scope == :both or not is_nil(target.repo) do
      check_registry_collision!(target, public, names ++ public_names!(public))
    end
    if scope == :both or is_nil(target.repo) do
      check_registry_collision!(target, org, names ++ organization_names!(org, target.version))
    end
  end

  defp check_registry_collision!(target, registry, names) do
    for name <- Enum.uniq(names) do
      case :mix_hex_api_release.get(registry, name, target.version) do
        {:ok, {404, _, _}} -> :ok
        {:ok, {200, _, %{"meta" => %{"app" => app}}}} when is_binary(app) ->
          check(app != target.app, "Hex collision check refused version #{target.version}: already listed")
        _ -> Mix.raise("Hex collision check refused version #{target.version}: registry result unknown")
      end
    end
  end

  defp public_names!(config) do
    case :mix_hex_api.get(config, ["users", "baselabs"]) do
      {:ok, {200, _, %{"packages" => packages}}} when is_list(packages) ->
        Enum.map(packages, fn
          %{"repository" => "hexpm", "name" => name} -> registry_name!(name)
          _ -> Mix.raise("invalid Hex public package ownership inventory")
        end)
      _ -> Mix.raise("could not read Hex public package ownership inventory")
    end
  end

  defp organization_names!(config, version, page \\ 1, names \\ [])

  defp organization_names!(config, version, page, names) when page <= 1_000 do
    case :mix_hex_api_package.search(config, "", [page: page, per_page: 100, sort: "name"]) do
      {:ok, {200, _, packages}} when is_list(packages) and length(packages) <= 100 ->
        names = Enum.reduce(packages, names, fn
          %{"repository" => "baselabs", "name" => name, "releases" => releases}, acc when is_list(releases) ->
            name = registry_name!(name)
            versions = Enum.map(releases, fn
              %{"version" => published} when is_binary(published) -> published
              _ -> Mix.raise("invalid Hex organization release inventory")
            end)
            if version in versions, do: [name | acc], else: acc
          _, _ -> Mix.raise("invalid Hex organization package inventory")
        end)
        if length(packages) == 100, do: organization_names!(config, version, page + 1, names), else: names
      _ -> Mix.raise("could not read Hex organization package inventory")
    end
  end
  defp organization_names!(_config, _version, _page, _names),
    do: Mix.raise("Hex organization package inventory did not finish")

  defp registry_name!(name) do
    check(is_binary(name) and Regex.match?(@name, name), "invalid Hex package name in registry inventory")
    name
  end

  def api_config(repo, key) do
    config = :mix_hex_core.default_config()
    %{config |
      api_url: @api,
      api_repository: repo || :undefined,
      api_key: key || :undefined,
      http_adapter: {:mix_hex_http_httpc, %{http_options: [autoredirect: false, timeout: 30_000]}},
      http_headers: Map.put(config.http_headers, "cache-control", "no-cache")}
  end

  # Names the exchange step that failed with closed, credential-free fields only: the HTTP status
  # and, from Hex's OAuth refusal, its RFC 6749 error code. No token, assertion or free text.
  @oauth_errors ~w(invalid_request invalid_client invalid_grant unauthorized_client
                   unsupported_grant_type invalid_scope access_denied)
  defp exchange_error!(step, scope, response) do
    detail =
      case {step, response} do
        {:provider, _} -> "no GitHub OIDC provider in this job (permissions: id-token: write)"
        {_, {:ok, {status, _, %{"error" => code}}}} when code in @oauth_errors -> "HTTP #{status} #{code}"
        {_, {:ok, {status, _, _}}} when is_integer(status) -> "HTTP #{status}"
        {_, {:error, _}} -> "request failed"
        _ -> "unexpected response"
      end

    Mix.raise("could not exchange GitHub OIDC for the Hex scope #{scope}: #{step}: #{detail}")
  end

  defp with_upload_token(target, action) do
    config = api_config(nil, nil)
    scope = "package:#{target.repo || "hexpm"}/#{target.name}"
    {token, ttl} =
      with {:audience, {:ok, {200, _, %{"audience" => audience}}}} when is_binary(audience) and audience != "" <-
             {:audience, :mix_hex_api_oauth.oidc_audience(config)},
           {:provider, {:ok, provider}} <- {:provider, :mix_hex_oidc.detect_provider()},
           {:github_token, {:ok, assertion}} <-
             {:github_token, :mix_hex_oidc.fetch_token(config, provider, audience)},
           {:exchange, {:ok, {200, _, %{"access_token" => value} = grant}}} when is_binary(value) and value != "" <-
             {:exchange, :mix_hex_api_oauth.jwt_bearer_token(config, assertion, scope)} do
        {value, grant["expires_in"]}
      else
        {step, response} -> exchange_error!(step, scope, response)
      end
    target = Map.merge(target, %{auth: [key: token, oauth: true],
                                 stage: api_config(target.repo, "Bearer " <> token)})
    try do
      check(is_integer(ttl) and ttl in 1..900, "unexpected Hex workload token lifetime")
      action.(target)
    after
      # Hexpm workload tokens have no client ID. The null field uses its no-client branch.
      # RFC 7009 returns 200 even when the token is still active.
      with {:ok, {200, _, _}} <- :mix_hex_api_oauth.revoke_token(config, nil, token),
           {:ok, {401, %{"www-authenticate" => authenticate}, _}} <- stage_response(target, "release"),
           true <- String.contains?(authenticate, ~s(error="invalid_token")) do
        :ok
      else
        _ -> Mix.raise("could not verify Hex package token revocation")
      end
    end
  end

  def live!(target) do
    %{name: name, version: version, checksum: checksum} = target
    case :mix_hex_api_release.get(target.read, name, version) do
      {:ok, {404, _, _}} -> :missing
      {:ok, {200, _, %{"version" => ^version, "retirement" => nil, "checksum" => ^checksum,
                       "has_docs" => has_docs}}} when is_boolean(has_docs) -> {:served, has_docs}
      _ -> Mix.raise("Hex release checksum, retirement or documentation state could not be confirmed")
    end
  end

  defp stage_response(target, kind) do
    suffix = if kind == "release", do: ["staged"], else: ["docs", "staged"]
    path = :mix_hex_api.build_repository_path(target.stage,
             ["packages", target.name, "releases", target.version] ++ suffix)
    :mix_hex_api.get(target.stage, path)
  end

  def stage!(target, kind, include_approved \\ false) do
    case stage_response(target, kind) do
      {:ok, {404, _, _}} -> :absent
      {:ok, {200, _, body}} -> stage_state!(body, target, kind, include_approved)
      _ -> Mix.raise("could not confirm Hex stage state")
    end
  end

  defp stage_state!(%{"status" => "approved"} = body, target, kind, true) do
    {:approved, _, _} = staged_receipt!(body, target, kind, :approved)
    :approved
  end
  defp stage_state!(%{"name" => name, "version" => version, "kind" => kind, "status" => status},
                    %{name: name, version: version}, kind, _include_approved)
       when status in ["approved", "expired", "rejected"], do: :absent
  defp stage_state!(body, target, kind, _include_approved), do: staged_receipt!(body, target, kind)

  defp staged_receipt!(body, target, kind, phase \\ :staged) do
    %{name: name, version: version} = target
    status = Atom.to_string(phase)
    case body do
      %{"name" => ^name, "version" => ^version, "status" => ^status, "kind" => ^kind,
        "checksum" => checksum, "approval_checksum" => approval}
        when is_binary(approval) and is_binary(checksum) ->
        check(Regex.match?(@sha256, approval) and Regex.match?(@sha256, checksum) and
              (kind != "release" or checksum == target.checksum), "Hex stage differs from the qualified release")
        {phase, approval, checksum}
      _ -> Mix.raise("could not confirm Hex staged receipt")
    end
  end

  def publish_package!(target, tar) do
    case Hex.API.Release.publish(target.repo, tar, target.auth, fn _ -> :ok end, replace: false) do
      {:ok, {status, _, %{"status" => "staged"} = body}} when status in 200..299 ->
        staged_receipt!(body, target, "release")
      _ ->
        # A lost response or a concurrently served identical release may already be live.
        case live!(target) do
          {:served, _} -> :live
          :missing -> Mix.raise("Hex package POST did not confirm the qualified package")
        end
    end
  end

  # A fresh read supplies the entire first-publication decision, including after an interrupted POST.
  def first_action({:served, true}, _), do: :verify
  def first_action(:missing, :absent), do: :publish
  def first_action(:missing, {:staged, _, _} = stage), do: {:docs, stage}
  def first_action(:missing, :approved), do: :wait
  def first_action({:served, false}, {:staged, _, _}), do: :wait
  def first_action({:served, false}, stage) when stage in [:absent, :approved], do: {:docs, :live}

  defp apply_upload(target, planned, tar, docs) do
    stage = case {stage!(target, "release"), stage!(target, "docs"), live!(target)} do
      {_, _, {:served, _}} -> :live
      {:absent, :absent, :missing} when planned == :missing -> publish_package!(target, tar)
      {{:staged, approval, _}, _, :missing} -> awaiting_approval!(target, "release", approval)
      _ -> held!()
    end

    case publish_docs!(target, docs, stage) do
      :live -> IO.puts("Hex serves or accepted the qualified docs archive")
      {:staged, kind, approval} -> awaiting_approval!(target, kind, approval)
    end
  end

  # The organization requires owner approval: name the page, the stage and Hex's approval checksum.
  def approval_message(target, kind, approval) when kind in ["release", "docs"] do
    page = "https://hex.pm/dashboard/staged-releases/#{target.repo || "hexpm"}/#{target.name}/" <>
             URI.encode(target.version, &URI.char_unreserved?/1) <> if(kind == "docs", do: "/docs", else: "")
    subject = if kind == "release", do: "package and docs", else: "docs"
    "Owner approval required for #{subject} of #{target.repo || "hexpm"}/#{target.name} #{target.version}: " <>
      "#{page} (approval checksum #{approval}); after approval dispatch again on the same commit"
  end

  defp awaiting_approval!(target, kind, approval) do
    message = approval_message(target, kind, approval)
    IO.puts("::notice::" <> message)
    Mix.raise(message)
  end

  def publish_docs!(target, docs, stage) do
    # Reread live checksum and docs state after both stage reads and immediately before any POST.
    case {stage!(target, "release"), stage!(target, "docs"), live!(target)} do
      {_, _, {:served, true}} ->
        :live

      {^stage, :absent, :missing} when is_tuple(stage) ->
        case post_docs(target, docs) do
          {:ok, {status, _, body}} when status in 200..299 ->
            {:staged, approval, _} = staged_receipt!(body, target, "release")
            {:staged, "release", approval}
          _ -> Mix.raise("Hex did not attach docs to the qualified package stage")
        end

      {:absent, :absent, {:served, false}} when stage == :live ->
        case post_docs(target, docs) do
          {:ok, {201, _, body}} when body in [nil, ""] -> :live
          {:ok, {status, _, body}} when status in 200..299 ->
            {:staged, approval, staged_checksum} = staged_receipt!(body, target, "docs")
            check(staged_checksum == digest(docs), "staged docs differ from the qualified docs archive")
            {:staged, "docs", approval}
          _ -> Mix.raise("Hex did not confirm the docs upload")
        end

      {:absent, {:staged, approval, staged_checksum}, {:served, false}} when stage == :live ->
        check(staged_checksum == digest(docs), "staged docs differ from the qualified docs archive")
        {:staged, "docs", approval}

      _ -> held!()
    end
  end

  defp post_docs(target, docs) do
    Hex.API.ReleaseDocs.publish(target.repo, target.name, target.version, docs, target.auth)
  end

  defp held! do
    Mix.raise("Hex release or docs are held or changed; after approval dispatch again on the same commit")
  end

  defp check(true, _message), do: :ok
  defp check(false, message), do: Mix.raise(message)
  defp digest(bytes), do: :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)
end
