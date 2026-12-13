defmodule Image.Plug.Provider do
  @moduledoc """
  Behaviour for URL-API providers.

  A provider parses an inbound `Plug.Conn` into a canonical
  `Image.Plug.Pipeline` plus an `Image.Plug.Source` reference. It
  may also resolve the request to a named variant lookup or to a
  passthrough that keeps the source as it is, in its own format.

  Providers are stateless. All configuration is passed in by
  `Image.Plug` as the second argument to `c:parse/2`.

  A provider whose API asks for headers on every response it answers,
  such as the CORS and `Link` headers of the IIIF Image API, implements
  the optional `c:response_headers/2`.

  """

  alias Image.Plug.{Error, Pipeline, Source}

  @typedoc """
  An override applied on top of a resolved variant. The provider
  produces these from per-request options that should win over the
  stored variant's defaults.

  """
  @type override :: {atom(), term()}

  @typedoc """
  The shape returned by `c:parse/2` on success.

  * `{:pipeline, pipeline, source}` — fully-formed pipeline; resolve
    the source and execute.

  * `{:variant, name, overrides, source}` — look up the variant by
    name in the configured `Image.Plug.VariantStore`, then merge
    overrides on top before executing.

  * `{:passthrough, source}` — no transforms. The plug serves the image
    in the source's own format. It is still encoded again, so that its
    metadata is removed as it is from every other response.

  * `{:info, info_kind, source}` — the request is for a metadata
    document. For `:iiif_image_info`, the IIIF Image API 3.0
    `info.json`, the plug builds the document by reading the source's
    dimensions and serialises it as JSON. For `:iiif_base_uri`, a
    bare IIIF identifier, it redirects to that `info.json`. For
    `:cors_preflight`, an `OPTIONS` request, it answers the CORS
    preflight with a 204 and the methods and headers it allows.

  * `:skip` — the request is not addressed to this plug (its URL
    matches none of the provider's recognised shapes). The plug
    returns the connection untouched and un-halted so the host
    application's remaining plugs handle it. This is what makes
    `plug Image.Plug` safe to mount at the root of a Phoenix
    endpoint. Reserve `{:error, ...}` for URLs that clearly *intend*
    an image request but are malformed.

  """
  @type info_kind :: :iiif_image_info | :iiif_base_uri | :cors_preflight

  @type result ::
          {:pipeline, Pipeline.t(), Source.t()}
          | {:variant, name :: String.t(), [override()], Source.t()}
          | {:passthrough, Source.t()}
          | {:info, info_kind(), Source.t()}
          | :skip

  @doc """
  Parses a request into one of the `t:result/0` shapes.

  Implementations must be pure URL/header parsing. They must not fetch
  source bytes or look up variants — those are the responsibilities of
  `Image.Plug.SourceResolver` and `Image.Plug.VariantStore`.

  Implementations must not raise on malformed input; return a tagged
  `Image.Plug.Error` instead.

  """
  @callback parse(Plug.Conn.t(), options :: keyword()) ::
              {:ok, result()} | {:error, Error.t()}

  @doc """
  Returns the headers to add to a response to a request this provider
  recognised, given the response as it is about to be sent.

  Called for every such response, errors included, once its status
  is set. Optional: a provider without it adds no headers.

  """
  @callback response_headers(Plug.Conn.t(), options :: keyword()) :: [{String.t(), String.t()}]

  @optional_callbacks response_headers: 2
end
