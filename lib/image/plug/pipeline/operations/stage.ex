defmodule Image.Plug.Pipeline.Operations.Stage do
  @moduledoc """
  The boundary between two stages of a chained transformation.

  A Cloudinary URL chains transformations with `/`
  (`c_crop,w_400,h_400/c_scale,w_200`): each stage is applied to the
  result of the one before it. A pipeline holds the stages in order,
  separated by `%Stage{}`. `Image.Plug.Pipeline.Normaliser` puts the
  operations of each stage in canonical order on their own and never moves an
  operation across a boundary, and the interpreter passes over a boundary
  without changing the image. A chain may have any number of stages: see
  `Image.Plug.Pipeline.Chain`.

  A pipeline with one stage has no boundary, so the pipelines of
  providers without chained transformations are unchanged by it.

  """

  @type t :: %__MODULE__{}

  defstruct []
end
