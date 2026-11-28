defmodule Image.Plug.Application do
  @moduledoc false

  use Application

  @impl true
  def start(_type, _args) do
    Image.Plug.Capabilities.probe()

    seeds = Application.get_env(:image_plug, :variants, [])

    children =
      [
        {Image.Plug.VariantStore.ETS.Server, [seed: seeds]},
        Image.Plug.Renderer
      ] ++ derivative_cache_janitor()

    opts = [strategy: :one_for_one, name: Image.Plug.Supervisor]
    Supervisor.start_link(children, opts)
  end

  # The janitor runs only when `config :image_plug, :derivative_cache`
  # names a directory; a cache configured per mount alone needs the
  # host to start its janitor.
  defp derivative_cache_janitor do
    config = Application.get_env(:image_plug, :derivative_cache, [])

    if Keyword.has_key?(config, :dir) do
      [Image.Plug.DerivativeCache.File]
    else
      []
    end
  end
end
