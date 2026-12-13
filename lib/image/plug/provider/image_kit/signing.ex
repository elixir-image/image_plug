defmodule Image.Plug.Provider.ImageKit.Signing do
  @moduledoc """
  ImageKit URL signing, as
  [ImageKit specifies it](https://imagekit.io/docs/media-delivery-basic-security#signed-urls).

  The signature is the HMAC-SHA1, in lowercase hex and keyed with the
  account's private key, of the URL after its URL endpoint, without a
  leading slash, followed directly by the expiry in unix seconds. It is
  appended as `ik-s=<hex>`, after `ik-t=<expiry>`. A URL that does not
  expire is signed with the expiry `9999999999`, as ImageKit's own SDKs
  do, and has no `ik-t`.

  An expiry is always 10 digits here. Nothing separates it from the URL in
  what is signed, so with any other length a digit could be moved from the
  end of a signed URL to the front of its expiry, which would extend it.

  URLs signed by ImageKit's own SDKs verify here with the same key, and
  URLs signed here verify on ImageKit.

  """

  alias Image.Plug.Error

  @signature_param "ik-s"
  @expiry_param "ik-t"

  # The expiry ImageKit assumes for a signed URL with no `ik-t`, which is also
  # the last one with 10 digits.
  @no_expiry 9_999_999_999
  @expiry_length 10

  @doc """
  Signs a request path with the first key in `keys`.

  ### Arguments

  * `path_with_query` is a request path, optionally with a query
    string.

  * `keys` is a non-empty list of private keys.

  * `options` is a keyword list of options.

  ### Options

  * `:expires_at` — a `DateTime` or unix seconds. Adds an
    `ik-t=<unix>` parameter; the verifier refuses the URL after that
    time. It is written with 10 digits: an earlier time has leading
    zeros, and one after `9999999999` is that.

  * `:endpoint` — the path of the URL endpoint, which is not signed,
    such as `"/demo"` for `https://ik.imagekit.io/demo`, or `""` for a
    custom domain. Defaults to the path's first segment, or to `""`
    when that is the transformation (`tr:…`) or the source.

  ### Returns

  * The path with `?ik-s=<hex>` appended, or `?ik-t=<unix>&ik-s=<hex>`
    with an expiry.

  ### Examples

      iex> Image.Plug.Provider.ImageKit.Signing.sign("/demo/tr:w-200/cat.jpg", ["k"])
      "/demo/tr:w-200/cat.jpg?ik-s=3b6e1d43a6aa706d166338f25333e7137ffdf215"

      iex> Image.Plug.Provider.ImageKit.Signing.sign("/demo/cat.jpg", ["k"], expires_at: 1_900_000_000)
      "/demo/cat.jpg?ik-t=1900000000&ik-s=096766c8ee23c014ec7423915c30c8ead1c0d760"

  """
  @spec sign(String.t(), [String.t(), ...], keyword()) :: String.t()
  def sign(path_with_query, [primary_key | _] = _keys, options \\ [])
      when is_binary(path_with_query) and is_binary(primary_key) do
    expiry = expiry(Keyword.get(options, :expires_at))
    to_sign = to_sign(path_with_query, Keyword.get(options, :endpoint))
    signature = hmac(primary_key, to_sign, expiry)

    path_with_query
    |> append_expiry(expiry)
    |> append_query("#{@signature_param}=#{signature}")
  end

  @doc """
  Verifies the signature on a request path.

  ### Arguments

  * `path_with_query` is a request path, optionally with a query
    string.

  * `keys` is a list of private keys; a signature made with any of
    them is accepted, so a key can be rotated.

  * `options` is a keyword list of options.

  ### Options

  * `:required?` — when `true`, a path with no `ik-s` parameter is
    refused. Defaults to `false`.

  * `:endpoint` — the path of the URL endpoint, as for `sign/3`.

  * `:now` — the current time in unix seconds, for the expiry check.
    Defaults to `System.system_time(:second)`; meant for tests.

  ### Returns

  * `:ok` when the signature matches and has not expired, or when
    there is none and none is required, or

  * `{:error, %Image.Plug.Error{}}` tagged `:signature_required`,
    `:invalid_signature` or `:signature_expired`.

  ### Example

      iex> alias Image.Plug.Provider.ImageKit.Signing
      iex> signed = Signing.sign("/demo/tr:w-200/sample.jpg", ["secret"])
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
      {nil, _expiry, _path} when required? ->
        {:error, Error.new(:signature_required, "request must carry an `ik-s` query parameter")}

      {nil, _expiry, _path} ->
        :ok

      {provided, expiry, path} ->
        with {:ok, expiry} <- check_expiry(expiry, now) do
          to_sign = to_sign(path, Keyword.get(options, :endpoint))
          check_signature(to_sign, expiry, provided, keys)
        end
    end
  end

  defp expiry(nil) do
    nil
  end

  defp expiry(%DateTime{} = expires_at) do
    expires_at
    |> DateTime.to_unix()
    |> expiry()
  end

  defp expiry(expires_at) when is_integer(expires_at) do
    expires_at
    |> max(0)
    |> min(@no_expiry)
    |> Integer.to_string()
    |> String.pad_leading(@expiry_length, "0")
  end

  defp append_expiry(path, nil) do
    path
  end

  defp append_expiry(path, expiry) do
    append_query(path, "#{@expiry_param}=#{expiry}")
  end

  defp append_query(path, param) do
    if String.contains?(path, "?") do
      "#{path}&#{param}"
    else
      "#{path}?#{param}"
    end
  end

  # The URL after its endpoint, without a leading slash.
  defp to_sign(path, endpoint) do
    path
    |> String.replace_prefix(endpoint(path, endpoint), "")
    |> String.replace_prefix("/", "")
  end

  defp endpoint(path, endpoint) when is_binary(endpoint) do
    endpoint = String.trim_trailing(endpoint, "/")

    if String.starts_with?(path, endpoint <> "/") do
      endpoint
    else
      endpoint(path, nil)
    end
  end

  defp endpoint(path, _endpoint) do
    case String.split(path, "/", parts: 3) do
      ["", "tr:" <> _transformation, _source] -> ""
      ["", endpoint, _rest] -> "/" <> endpoint
      _other -> ""
    end
  end

  # The signature and the expiry, and the path and query without them.
  defp extract_signature(path_with_query) do
    case String.split(path_with_query, "?", parts: 2) do
      [path] ->
        {nil, nil, path}

      [path, query] ->
        {signing, kept} =
          query
          |> String.split("&")
          |> Enum.split_with(&(parameter(&1) in [@signature_param, @expiry_param]))

        {value(signing, @signature_param), value(signing, @expiry_param), rebuild(path, kept)}
    end
  end

  defp parameter(entry) do
    entry
    |> String.split("=", parts: 2)
    |> hd()
  end

  defp value(entries, name) do
    Enum.find_value(entries, fn entry ->
      case String.split(entry, "=", parts: 2) do
        [^name, value] -> value
        _other -> nil
      end
    end)
  end

  defp rebuild(path, []) do
    path
  end

  defp rebuild(path, params) do
    "#{path}?#{Enum.join(params, "&")}"
  end

  defp check_expiry(nil, _now) do
    {:ok, nil}
  end

  defp check_expiry(expiry, now) do
    if Regex.match?(~r/\A[0-9]{#{@expiry_length}}\z/, expiry) do
      check_not_expired(expiry, String.to_integer(expiry), now)
    else
      {:error, Error.new(:invalid_signature, "`ik-t` is not #{@expiry_length} digits")}
    end
  end

  defp check_not_expired(expiry, seconds, now) when seconds >= now do
    {:ok, expiry}
  end

  defp check_not_expired(_expiry, seconds, now) do
    {:error,
     Error.new(:signature_expired, "signed URL has expired",
       details: %{expired_at: seconds, now: now}
     )}
  end

  defp check_signature(to_sign, expiry, provided, keys) do
    if Enum.any?(keys, &Plug.Crypto.secure_compare(provided, hmac(&1, to_sign, expiry))) do
      :ok
    else
      {:error, Error.new(:invalid_signature, "request signature does not match")}
    end
  end

  defp hmac(key, to_sign, expiry) do
    :hmac
    |> :crypto.mac(:sha, key, "#{to_sign}#{expiry || @no_expiry}")
    |> Base.encode16(case: :lower)
  end
end
