defmodule Image.Plug.Provider.Cloudinary.Signing do
  @moduledoc """
  Cloudinary URL signing, as
  [Cloudinary specifies it](https://cloudinary.com/documentation/delivery_url_signatures).

  The signature is the SHA-256 digest of the transformation and source
  followed by the API secret, in URL-safe base64 cut to 32 characters:
  the long signature of Cloudinary's own SDKs (`long_url_signature`). It
  is inserted as `s--<signature>--` between the delivery type (`upload`)
  and the first transformation.

  A version (`v1234`) before the source is not signed, and neither is a
  query. The source is signed escaped as the SDKs escape it, so
  `cat@2x.png` is signed as `cat%402x.png`. The SDKs do not agree on
  brackets and a few other characters: `sign/3` writes them as the Node
  SDK does, and `verify/3` accepts a signature over the source as the
  URL writes it, as every SDK signs it, or as the Node SDK would.

  URLs signed by Cloudinary's own SDKs verify here with the same secret,
  and URLs signed here verify on Cloudinary. The SDKs' default signature,
  cut to 8 characters, is refused: sign with `long_url_signature: true`.

  """

  alias Image.Plug.Error
  alias Image.Plug.Provider.Cloudinary.URL

  @digest_length 32

  @resource_types ~w(image video raw)
  @delivery_types ~w(upload private authenticated fetch facebook twitter gravatar youtube
                     hulu vimeo animoto worldstarhiphop dailymotion list multi text sprite
                     asset)

  @doc """
  Signs a Cloudinary path with the first key in `keys`.

  ### Arguments

  * `path` is the path of a Cloudinary URL, optionally with a query,
    **without** an `s--<sig>--` segment.

  * `keys` is a non-empty list of API secrets.

  ### Options

  * `:expires_at` — unused. A Cloudinary delivery signature has no
    expiry.

  ### Returns

  * The path with `s--<signature>--/` inserted between the delivery
    type and the transformation.

  ### Example

      iex> Image.Plug.Provider.Cloudinary.Signing.sign("/demo/image/upload/sample.jpg", ["b"])
      "/demo/image/upload/s--2hbrSMPOjj5BJ4xV7SgFbRDevFaQNUFf--/sample.jpg"

  """
  @spec sign(String.t(), [String.t(), ...], keyword()) :: String.t()
  def sign(path, [primary_key | _] = _keys, _options \\ [])
      when is_binary(path) and is_binary(primary_key) do
    {signed_path, query} = split_query(path)
    {prefix, rest} = split_at_delivery(signed_path)

    {transformation, version, source} =
      rest
      |> String.split("/")
      |> URL.split_segments()

    source = Enum.map(source, &escape/1)
    signature = compute_signature(Enum.join(transformation ++ source, "/"), primary_key)

    Enum.join([prefix, "s--#{signature}--"] ++ transformation ++ version ++ source, "/") <> query
  end

  @doc """
  Verifies the signature on a Cloudinary path.

  ### Arguments

  * `path` is the path of a Cloudinary URL, with or without an
    `s--<sig>--` segment.

  * `keys` is a list of API secrets; a signature made with any of them
    is accepted, so a secret can be rotated.

  * `options` is a keyword list of options.

  ### Options

  * `:required?` — when `true`, a path with no `s--<sig>--` segment is
    refused. Defaults to `false`.

  ### Returns

  * `:ok` when the signature matches, or when there is none and none
    is required, or

  * `{:error, %Image.Plug.Error{tag: :signature_required}}` when a
    signature is required and missing, or

  * `{:error, %Image.Plug.Error{tag: :invalid_signature}}` when it
    does not match.

  ### Example

      iex> alias Image.Plug.Provider.Cloudinary.Signing
      iex> signed = Signing.sign("/demo/image/upload/w_200/sample.jpg", ["secret"])
      iex> Signing.verify(signed, ["secret"])
      :ok
      iex> {:error, error} = Signing.verify(signed, ["other"])
      iex> error.tag
      :invalid_signature

  """
  @spec verify(String.t(), [String.t(), ...], keyword()) :: :ok | {:error, Error.t()}
  def verify(path, keys, options \\ [])
      when is_binary(path) and is_list(keys) do
    {signed_path, _query} = split_query(path)
    {_prefix, rest} = split_at_delivery(signed_path)
    verify_segments(String.split(rest, "/"), keys, options)
  end

  # Verifies the segments after the delivery type, as they stand in the URL.
  # The provider knows where those start, whatever it is mounted under.
  @doc false
  def verify_segments(segments, keys, options) do
    required? = Keyword.get(options, :required?, false)

    case URL.pop_signature(segments) do
      {nil, _segments} when required? ->
        {:error,
         Error.new(
           :signature_required,
           "request must carry a Cloudinary `s--<sig>--` segment"
         )}

      {nil, _segments} ->
        :ok

      {"s--" <> signature, signed_segments} ->
        signature
        |> String.replace_suffix("--", "")
        |> check_signature(signed_texts(signed_segments), keys)
    end
  end

  @doc """
  Splits a Cloudinary path after its delivery type, where the part that is
  signed starts.

  ### Arguments

  * `path` is the path of a Cloudinary URL.

  ### Returns

  * `{prefix, transforms_and_source}`, where `prefix` ends with the
    resource and delivery type, `image/upload`, with the account and any
    other path before them, and the remainder has no leading `/`. A path
    with no resource and delivery type gives an empty prefix.

  ### Examples

      iex> Image.Plug.Provider.Cloudinary.Signing.split_at_delivery("/demo/image/upload/w_200/sample.jpg")
      {"/demo/image/upload", "w_200/sample.jpg"}

      iex> Image.Plug.Provider.Cloudinary.Signing.split_at_delivery("/img/demo/image/upload/sample.jpg")
      {"/img/demo/image/upload", "sample.jpg"}

  """
  @spec split_at_delivery(String.t()) :: {String.t(), String.t()}
  def split_at_delivery(path) when is_binary(path) do
    segments = String.split(path, "/")
    delivery = delivery_index(segments, 0)

    if is_nil(delivery) do
      {"", String.replace_prefix(path, "/", "")}
    else
      {prefix, rest} = Enum.split(segments, delivery + 1)
      {Enum.join(prefix, "/"), Enum.join(rest, "/")}
    end
  end

  defp delivery_index([resource_type, delivery_type | _rest], index)
       when resource_type in @resource_types and delivery_type in @delivery_types do
    index + 1
  end

  defp delivery_index([_segment | rest], index) do
    delivery_index(rest, index + 1)
  end

  defp delivery_index([], _index) do
    nil
  end

  defp split_query(path) do
    case String.split(path, "?", parts: 2) do
      [signed_path, query] -> {signed_path, "?" <> query}
      [signed_path] -> {signed_path, ""}
    end
  end

  # The transformation as written, with the source as written and as `escape/1`
  # writes it, without the version. Both name the image that is served.
  defp signed_texts(segments) do
    {transformation, _version, source} = URL.split_segments(segments)

    [source, Enum.map(source, &escape/1)]
    |> Enum.uniq()
    |> Enum.map(&Enum.join(transformation ++ &1, "/"))
  end

  # As `encodeURIComponent/1` of the decoded source with `:` kept, which is
  # what the Node SDK writes and signs.
  defp escape(segment) do
    segment
    |> URI.decode()
    |> URI.encode(&(URI.char_unreserved?(&1) or &1 in ~c"!*'():/"))
  end

  defp check_signature(provided, texts, keys) do
    signatures = for key <- keys, text <- texts, do: compute_signature(text, key)

    if Enum.any?(signatures, &Plug.Crypto.secure_compare(provided, &1)) do
      :ok
    else
      {:error, Error.new(:invalid_signature, "request signature does not match")}
    end
  end

  defp compute_signature(to_sign, secret) do
    :sha256
    |> :crypto.hash(to_sign <> secret)
    |> Base.url_encode64(padding: false)
    |> String.slice(0, @digest_length)
  end
end
