defmodule Image.Plug.Pipeline.Operations.Threshold do
  @moduledoc """
  Turns the image black and white. A pixel whose grey value is at
  least `:level`, in `0..255`, becomes white and any other black;
  an alpha band is kept. Maps to the IIIF `bitonal` quality, with
  the default level of `128`. Applied with `Image.threshold/2`.

  """

  @type t :: %__MODULE__{level: 0..255}
  defstruct level: 128
end
