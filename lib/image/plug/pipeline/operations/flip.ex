defmodule Image.Plug.Pipeline.Operations.Flip do
  @moduledoc """
  Flip operation. Mirrors the working image along one or both axes.

  By default the flip runs after the pipeline's resize and rotation, as
  imgix applies it. `before_resize: true` flips first, before rotation
  and resize, which is Cloudflare's documented order.

  """

  @type direction :: :horizontal | :vertical | :both
  @type t :: %__MODULE__{direction: direction(), before_resize: boolean()}

  @enforce_keys [:direction]
  defstruct [:direction, before_resize: false]
end
