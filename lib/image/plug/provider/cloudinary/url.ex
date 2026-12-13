defmodule Image.Plug.Provider.Cloudinary.URL do
  @moduledoc """
  URL-shape recognition for the [Cloudinary delivery URL grammar](https://cloudinary.com/documentation/transformation_reference).

  Cloudinary URLs have the shape:

      <host>/<account>/<resource-type>/<delivery>/[<signature>/]<transforms>/[<version>/]<source>

  with:

  * `<account>` — the cloud name (e.g. `demo`).

  * `<resource-type>` — `image`, `video`, `raw`. Only `image` is supported.

  * `<delivery>` — `upload`, `fetch`, `private`, `authenticated`, `sprite`,
    `facebook`, etc. Any value is recognised; `upload` and `fetch`
    are the ones tested.

  * `<signature>` — optional `s--<hex>--` segment for signed URLs.

  * `<transforms>` — zero or more comma-separated transform stages,
    each separated by `/`. The stages are passed on, still separated
    by `/`, to `Image.Plug.Provider.Cloudinary.Options.parse/2`.

  * `<source>` — the public id (with extension); for `delivery=fetch`
    it's a percent-encoded HTTPS URL.

  As on Cloudinary, a segment is a transform stage when each of its
  comma-separated parts is lowercase letters, an underscore and a value,
  and the source starts at the first segment that is not. A folder named
  like that, such as `my_photos`, is therefore read as a transform, and
  refused. Put a version before it: `v1/my_photos/cat.jpg`. Everything
  after a version is the source, and the version itself is dropped, since
  it only tells Cloudinary's caches apart.

  Unlike imgix and Cloudflare, Cloudinary embeds account + delivery
  segments in the path, so the recogniser strips them before reaching
  the source.

  """

  alias Image.Plug.{Error, Source}

  @signature_segment_re ~r/\As--[A-Za-z0-9_-]+--\z/
  @version_segment_re ~r/\Av\d+\z/

  # One parameter of a transform stage, or the definition of a variable.
  @parameter_re ~r/\A(?:[a-z]+|\$[a-zA-Z][a-zA-Z0-9]*)_./

  @typedoc """
  The recognised URL shape.

  * `:options` is the transform string, its stages separated by `/`,
    and may be empty.

  * `:source` is the resolved source.

  * `:account`, `:resource_type`, `:delivery`, `:signature` are the
    parsed path segments, the signature with its `s--` and `--`.

  """
  @type recognised :: %{
          shape: :cloudinary,
          options: String.t(),
          source: Source.t(),
          account: String.t() | nil,
          resource_type: String.t(),
          delivery: String.t(),
          signature: String.t() | nil
        }

  @doc """
  Parses the request path of a `Plug.Conn` into a recognised URL shape.

  ### Arguments

  * `conn` is a `Plug.Conn` struct.

  * `options` is a keyword list. The following keys are honoured:

  ### Options

  * `:mount` — string path prefix the plug is mounted under. Stripped
    before treating the rest as the cloudinary path. Defaults to `""`.

  * `:account` — when set, asserts the URL's account segment matches
    this value. When `nil` (default), any account is accepted and
    the parsed value is reported in the recognised shape.

  ### Returns

  * `{:ok, recognised}` on a successful match.

  * `:unrecognised` when the path is not under the configured mount.
    The caller should pass the request through untouched.

  * `{:error, %Image.Plug.Error{tag: :malformed_url}}` when the path
    is under the mount but has too few segments.

  ### Example

      iex> conn = %Plug.Conn{
      ...>   path_info: ["demo", "image", "upload", "w_200,c_fill", "sample.jpg"],
      ...>   request_path: "/demo/image/upload/w_200,c_fill/sample.jpg",
      ...>   query_string: ""
      ...> }
      iex> {:ok, parsed} = Image.Plug.Provider.Cloudinary.URL.parse(conn, [])
      iex> parsed.options
      "w_200,c_fill"
      iex> parsed.delivery
      "upload"
      iex> parsed.source.ref
      "/sample.jpg"

  """
  @spec parse(Plug.Conn.t(), keyword()) ::
          {:ok, recognised()} | :unrecognised | {:error, Error.t()}
  def parse(%Plug.Conn{path_info: path_info}, options) when is_list(options) do
    mount_segments = mount_segments(Keyword.get(options, :mount, ""))
    expected_account = Keyword.get(options, :account)

    # The segments are split as they stand in the URL and decoded once split,
    # so that a signature is checked over the very segments rendered.
    with {:ok, after_mount} <- strip_prefix(path_info, mount_segments),
         {:ok, parts} <- split_path(after_mount, expected_account) do
      with {:ok, source} <- build_source(parts.source_segments, parts.delivery) do
        {:ok,
         %{
           shape: :cloudinary,
           options: Enum.join(parts.transform_stages, "/"),
           source: source,
           account: parts.account,
           resource_type: parts.resource_type,
           delivery: parts.delivery,
           signature: parts.signature
         }}
      end
    end
  end

  defp mount_segments("") do
    []
  end

  defp mount_segments(mount) when is_binary(mount) do
    mount
    |> String.trim_leading("/")
    |> String.trim_trailing("/")
    |> String.split("/", trim: true)
  end

  defp strip_prefix(path_info, []) do
    {:ok, path_info}
  end

  defp strip_prefix(path_info, mount_segments) do
    decoded = Enum.map(path_info, &URI.decode/1)

    if List.starts_with?(decoded, mount_segments) do
      {:ok, Enum.drop(path_info, length(mount_segments))}
    else
      # Not under the configured mount: pass the request through.
      :unrecognised
    end
  end

  defp split_path([account, resource_type, delivery | rest], expected_account)
       when rest != [] do
    account = URI.decode(account)

    if expected_account != nil and account != expected_account do
      {:error,
       Error.new(:malformed_url, "cloudinary account segment does not match configured value",
         details: %{got: account, expected: expected_account}
       )}
    else
      {signature, after_signature} = pop_signature(rest)
      {transform_stages, _version, source_segments} = split_segments(after_signature)

      if source_segments == [] do
        {:error, Error.new(:malformed_url, "cloudinary URL has no source segment")}
      else
        {:ok,
         %{
           account: account,
           resource_type: URI.decode(resource_type),
           delivery: URI.decode(delivery),
           signature: signature,
           transform_stages: Enum.map(transform_stages, &URI.decode/1),
           source_segments: Enum.map(source_segments, &URI.decode/1)
         }}
      end
    end
  end

  defp split_path(_, _) do
    {:error,
     Error.new(
       :malformed_url,
       "cloudinary URL needs at least <account>/<resource>/<delivery>/<source>"
     )}
  end

  # Splits the segments after the delivery type and any signature into the
  # transformation, the version and the source, as they stand in the URL.
  # `Signing` splits a path with this too: what a signature covers has to be
  # what is rendered.
  @doc false
  def split_segments(segments) do
    {transforms, rest} = split_transforms_and_source(segments)
    {version, source} = split_version(rest)
    {transforms, version, source}
  end

  defp split_version([segment, next | rest]) do
    if Regex.match?(@version_segment_re, URI.decode(segment)) do
      {[segment], [next | rest]}
    else
      {[], [segment, next | rest]}
    end
  end

  defp split_version(source) do
    {[], source}
  end

  @doc false
  def pop_signature([first | rest] = segments) do
    if Regex.match?(@signature_segment_re, first) do
      {first, rest}
    else
      {nil, segments}
    end
  end

  # The last segment is always the source, even when it reads as a
  # transform stage. The stages before it run up to the first segment that
  # is not one.
  defp split_transforms_and_source(segments) do
    {candidates, last} = Enum.split(segments, -1)
    {transforms, folders} = Enum.split_while(candidates, &transform_stage?(URI.decode(&1)))
    {transforms, folders ++ last}
  end

  # Measured on the live CDN on 2026-12-12: `w_1.2` and `zz_1` are read as
  # transforms, and `W_100`, `2024_trip`, `w_` and `w_100,foo` as folders.
  defp transform_stage?(segment) do
    case String.split(segment, ",", trim: true) do
      [] -> false
      parameters -> Enum.all?(parameters, &Regex.match?(@parameter_re, &1))
    end
  end

  defp build_source(segments, "fetch") do
    # `delivery=fetch` is a web-proxy: the source is an absolute
    # http(s) URL. Cloudinary accepts it either fully percent-encoded
    # (one path segment) or written in the natural form (split into
    # multiple segments by `/`). Path-split collapses `https://` to
    # `https:/`, so we restore the missing slash on rejoin.
    rejoined = Enum.join(segments, "/")

    joined =
      case rejoined do
        "http:/" <> rest = original ->
          if String.starts_with?(rest, "/") do
            original
          else
            "http://" <> rest
          end

        "https:/" <> rest = original ->
          if String.starts_with?(rest, "/") do
            original
          else
            "https://" <> rest
          end

        other ->
          other
      end

    if String.starts_with?(joined, "http://") or String.starts_with?(joined, "https://") do
      Source.url(joined)
    else
      Source.path("/" <> Enum.join(segments, "/"))
    end
  end

  defp build_source(segments, _delivery) do
    Source.path("/" <> Enum.join(segments, "/"))
  end
end
