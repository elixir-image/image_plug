defmodule Image.Plug.Provider.Imgix.Signing do
  @moduledoc """
  imgix URL signing, as
  [imgix specifies it](https://github.com/imgix/imgix-blueprint#securing-urls)
  for a source with secure URLs.

  The signature is the MD5 digest, in lowercase hex, of the source's
  secure URL token followed by the path and query as they stand in the
  URL, without the signature itself. It is the last parameter,
  `?s=<hex>`, or `&s=<hex>` after a query. An expiry, `expires=<unix>`,
  is signed with the rest of the query.

  URLs signed by imgix's own SDKs verify here with the same token, and
  URLs signed here verify on imgix.

  """

  alias Image.Plug.Error

  @signature_param "s"
  @expiry_param "expires"

  @doc """
  Signs a request path with the first key in `keys`.

  ### Arguments

  * `path_with_query` is a request path, optionally with a query
    string.

  * `keys` is a non-empty list of signing tokens.

  * `options` is a keyword list of options.

  ### Options

  * `:expires_at` — a `DateTime` or unix seconds. Adds an
    `expires=<unix>` parameter; the verifier refuses the URL after
    that time.

  ### Returns

  * The path with `?s=<hex>` appended, or `&s=<hex>` when it already
    has a query.

  ### Example

      iex> Image.Plug.Provider.Imgix.Signing.sign("/sample.jpg?w=200", ["secret"])
      "/sample.jpg?w=200&s=7b0adbd5ce66bfb01fc214860c64e195"

  """
  @spec sign(String.t(), [String.t(), ...], keyword()) :: String.t()
  def sign(path_with_query, [primary_key | _] = _keys, options \\ [])
      when is_binary(path_with_query) and is_binary(primary_key) do
    base =
      case encode_expiry(Keyword.get(options, :expires_at)) do
        nil -> path_with_query
        param -> append_query(path_with_query, param)
      end

    signature = digest(primary_key, base)
    append_query(base, "#{@signature_param}=#{signature}")
  end

  @doc """
  Verifies the signature on a request path.

  ### Arguments

  * `path_with_query` is a request path, optionally with a query
    string.

  * `keys` is a list of signing tokens; a signature made with any of
    them is accepted, so a token can be rotated.

  * `options` is a keyword list of options.

  ### Options

  * `:required?` — when `true`, a path with no `s` parameter is
    refused. Defaults to `false`: a bad signature is always refused,
    but a missing one only when the deployment requires it.

  * `:now` — the current time in unix seconds, for the expiry check.
    Defaults to `System.system_time(:second)`; meant for tests.

  ### Returns

  * `:ok` when the signature matches and has not expired, or when
    there is none and none is required, or

  * `{:error, %Image.Plug.Error{}}` tagged `:signature_required`,
    `:invalid_signature` or `:signature_expired`.

  ### Example

      iex> alias Image.Plug.Provider.Imgix.Signing
      iex> signed = Signing.sign("/sample.jpg?w=200", ["secret"])
      iex> Signing.verify(signed, ["secret"])
      :ok
      iex> {:error, error} = Signing.verify(signed, ["other"])
      iex> error.tag
      :invalid_signature

  """
  @spec verify(String.t(), [String.t(), ...], keyword()) :: :ok | {:error, Error.t()}
  def verify(path_with_query, keys, options \\ [])
      when is_binary(path_with_query) and is_list(keys) do
    required? = Keyword.get(options, :required?, false)
    now = Keyword.get(options, :now, System.system_time(:second))

    case extract_signature(path_with_query) do
      {nil, _} when required? ->
        {:error, Error.new(:signature_required, "request must carry an `s` query parameter")}

      {nil, _} ->
        :ok

      {provided, path_without_sig} ->
        with :ok <- check_characters(path_without_sig),
             :ok <- check_expiry(path_without_sig, now) do
          check_signature(path_without_sig, provided, keys)
        end
    end
  end

  defp encode_expiry(nil) do
    nil
  end

  defp encode_expiry(value) when is_integer(value) do
    "#{@expiry_param}=#{value}"
  end

  defp encode_expiry(%DateTime{} = dt) do
    "#{@expiry_param}=#{DateTime.to_unix(dt)}"
  end

  defp append_query(path, param) do
    case String.contains?(path, "?") do
      true -> "#{path}&#{param}"
      false -> "#{path}?#{param}"
    end
  end

  # Extract the `s` parameter and rebuild the path-with-query
  # *without* it. The verifier signs over the rebuild result.
  defp extract_signature(path_with_query) do
    case String.split(path_with_query, "?", parts: 2) do
      [path] ->
        {nil, path}

      [path, query] ->
        {sig, kept_params} =
          query
          |> String.split("&")
          |> Enum.reduce({nil, []}, fn entry, {sig_acc, kept_acc} ->
            case String.split(entry, "=", parts: 2) do
              [@signature_param, value] -> {value, kept_acc}
              _ -> {sig_acc, kept_acc ++ [entry]}
            end
          end)

        {sig, rebuild(path, kept_params)}
    end
  end

  defp rebuild(path, []) do
    path
  end

  defp rebuild(path, params) do
    "#{path}?#{Enum.join(params, "&")}"
  end

  # An MD5 digest can be carried on without the token, which would allow
  # parameters to be added to a signed URL. What is added then follows the
  # padding of the digest, which always has a zero byte. No URL has one.
  defp check_characters(path_without_sig) do
    if String.contains?(path_without_sig, <<0>>) do
      {:error, Error.new(:invalid_signature, "request has a character no URL can have")}
    else
      :ok
    end
  end

  defp check_expiry(path_without_sig, now) do
    case extract_expiry(path_without_sig) do
      nil ->
        :ok

      expiry when is_integer(expiry) and expiry >= now ->
        :ok

      expiry when is_integer(expiry) ->
        {:error,
         Error.new(:signature_expired, "signed URL has expired",
           details: %{expired_at: expiry, now: now}
         )}

      :error ->
        {:error, Error.new(:invalid_signature, "could not parse `expires` parameter")}
    end
  end

  defp extract_expiry(path_with_query) do
    case String.split(path_with_query, "?", parts: 2) do
      [_path] ->
        nil

      [_path, query] ->
        query
        |> String.split("&")
        |> Enum.find_value(fn entry ->
          case String.split(entry, "=", parts: 2) do
            [@expiry_param, value] -> parse_integer(value)
            _ -> nil
          end
        end)
    end
  end

  defp parse_integer(value) do
    case Integer.parse(value) do
      {integer, ""} -> integer
      _other -> :error
    end
  end

  defp check_signature(path_without_sig, provided, keys) do
    if Enum.any?(keys, &Plug.Crypto.secure_compare(provided, digest(&1, path_without_sig))) do
      :ok
    else
      {:error, Error.new(:invalid_signature, "request signature does not match")}
    end
  end

  defp digest(token, path_with_query) do
    :md5
    |> :crypto.hash(token <> path_with_query)
    |> Base.encode16(case: :lower)
  end
end
