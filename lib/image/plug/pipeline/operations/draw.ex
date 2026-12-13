defmodule Image.Plug.Pipeline.Operations.Draw do
  @moduledoc """
  Overlay/watermark operation. Wraps an ordered list of
  `Image.Plug.Pipeline.Operations.Draw.Layer` structs.

  Layers render in list order; later entries appear on top.

  """

  alias Image.Plug.Pipeline.Operations.Draw.Layer

  @type t :: %__MODULE__{layers: [Layer.t()]}

  defstruct layers: []
end
