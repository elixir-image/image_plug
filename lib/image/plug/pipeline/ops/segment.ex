defmodule Image.Plug.Pipeline.Ops.Segment do
  @moduledoc """
  Subject-segmentation placeholder operation. Cloudflare's `segment=foreground`
  isolates the subject and replaces the background with transparency.

  The interpreter carries the op through as a no-op, so a request using
  `segment=foreground` is served unsegmented rather than refused. The
  Cloudflare conformance guide marks it as a stub.

  """

  @type kind :: :foreground

  @type t :: %__MODULE__{kind: kind()}

  defstruct kind: :foreground
end
