defmodule Image.Plug.IncompleteResponseError do
  @moduledoc """
  Raised when a response body ends early, after its status line has been
  sent.

  The status can no longer change, so the one way to tell the client that
  the image is incomplete is to end the response abruptly. `Image.Plug`
  raises this exception, emits its `[:request, :exception]` telemetry
  event and has the server drop the connection or, for HTTP/2, reset the
  stream. A client, proxy or CDN then treats the response as failed and
  does not cache it. Had the plug returned as usual, the server would have
  marked the cut-off image as complete.

  `:tag` says why the body ended:

  * `:request_timeout` — the `:request_timeout` ran out, usually because
    the client reads slowly. The exception's `:plug_status` is 408, so
    that a server does not log it as a server error.

  * `:pipeline_failed` — libvips failed part-way through the encode.
    Its `:plug_status` is 500.

  * `:send_failed` — the server could not send a chunk to a client that
    is still connected. Its `:plug_status` is 408.

  """

  defexception [:message, :tag, plug_status: 500]

  @type t :: %__MODULE__{
          message: String.t(),
          tag: :request_timeout | :pipeline_failed | :send_failed,
          plug_status: 408 | 500
        }

  @impl Exception
  def exception(options) do
    tag = Keyword.fetch!(options, :tag)
    reason = Keyword.fetch!(options, :reason)

    %__MODULE__{
      message: "image_plug: the response was cut short: #{reason}",
      tag: tag,
      plug_status: plug_status(tag)
    }
  end

  defp plug_status(:pipeline_failed) do
    500
  end

  defp plug_status(_tag) do
    408
  end
end
