defmodule Image.Plug.MixProject do
  use Mix.Project

  @version "0.5.0"
  @source_url "https://github.com/elixir-image/image_plug"

  def project do
    [
      app: :image_plug,
      version: @version,
      elixir: "~> 1.17",
      start_permanent: Mix.env() == :prod,
      elixirc_paths: elixirc_paths(Mix.env()),
      deps: deps(),
      package: package(),
      description: description(),
      source_url: @source_url,
      docs: docs(),
      dialyzer: [
        plt_add_apps: [:mix, :plug, :ex_unit],
        flags: [:error_handling, :unknown, :extra_return],
        ignore_warnings: ".dialyzer_ignore.exs"
      ]
    ]
  end

  def application do
    [
      extra_applications: [:logger],
      mod: {Image.Plug.Application, []}
    ]
  end

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_env), do: ["lib"]

  defp deps do
    [
      {:plug, "~> 1.20"},
      {:image, "~> 1.1"},
      {:image_vision, "~> 0.6", optional: true},
      {:color, "~> 1.3"},
      {:vix, "~> 0.44 and >= 0.44.1"},
      {:telemetry, "~> 1.4"},
      {:req, "~> 0.7", optional: true},
      {:bandit, "~> 1.16", only: [:dev, :test]},
      {:bypass, "~> 2.1", only: [:test]},
      {:stream_data, "~> 1.1", only: [:test]},
      {:ex_doc, "~> 0.34", only: [:dev, :release], runtime: false},
      {:dialyxir, "~> 1.4", only: [:dev], runtime: false},
      {:credo, "~> 1.7", only: [:dev, :test], runtime: false}
    ] ++ maybe_json_polyfill() ++ cowboy_for_otp_26()
  end

  # Cowboy comes with bypass, for the tests only. cowlib 2.20 and later,
  # which cowboy 2.19 and later need, use `maybe`, which OTP 26 does not
  # compile, so the tests run on cowboy 2.18 and cowlib 2.19 there.
  defp cowboy_for_otp_26 do
    if String.to_integer(System.otp_release()) < 27 do
      [
        {:cowboy, ">= 2.18.0 and < 2.19.0", only: [:test]},
        {:cowlib, ">= 2.19.0 and < 2.20.0", only: [:test]}
      ]
    else
      []
    end
  end

  defp maybe_json_polyfill do
    if Code.ensure_loaded?(:json) do
      []
    else
      [{:json_polyfill, "~> 0.2 or ~> 1.0"}]
    end
  end

  defp description do
    "A pluggable Plug-based image server. Maps URLs to a canonical image " <>
      "processing pipeline executed via the Image library, with named, " <>
      "stored variants. Ships URL providers for Cloudflare Images, imgix, " <>
      "Cloudinary, ImageKit and the IIIF Image API 3.0."
  end

  defp links do
    %{
      "GitHub" => @source_url,
      "Readme" => "#{@source_url}/blob/v#{@version}/README.md",
      "Changelog" => "#{@source_url}/blob/v#{@version}/CHANGELOG.md"
    }
  end

  defp package do
    [
      maintainers: ["Kip Cole"],
      licenses: ["Apache-2.0"],
      links: links(),
      files: [
        "lib",
        "mix.exs",
        "README.md",
        "CHANGELOG.md",
        "LICENSE*",
        "logo.jpg",
        "guides"
      ]
    ]
  end

  defp docs do
    [
      main: "readme",
      logo: "logo.jpg",
      extras: [
        "README.md",
        "guides/usage.md",
        "guides/sources.md",
        "guides/face_aware.md",
        "guides/cdn_origin.md",
        "guides/cloudflare_conformance.md",
        "guides/imgix_conformance.md",
        "guides/cloudinary_conformance.md",
        "guides/image_kit_conformance.md",
        "guides/iiif_conformance.md",
        "CHANGELOG.md"
      ],
      groups_for_extras: [
        Guides: ~r{guides/},
        About: ["README.md", "CHANGELOG.md"]
      ],
      source_ref: "v#{@version}",
      formatters: ["html", "markdown"],
      skip_undefined_reference_warnings_on: ["changelog", "CHANGELOG.md"],
      groups_for_modules: [
        "Public API": [
          Image.Plug,
          Image.Plug.Admin,
          Image.Plug.Pipeline,
          Image.Plug.Provider,
          Image.Plug.Source,
          Image.Plug.SourceResolver,
          Image.Plug.SourceFormat,
          Image.Plug.Renderer,
          Image.Plug.Variant,
          Image.Plug.VariantStore,
          Image.Plug.Capabilities,
          Image.Plug.Error
        ],
        "Pipeline operations": ~r/^Image\.Plug\.Pipeline\.Operations/,
        "Cloudflare provider": ~r/^Image\.Plug\.Provider\.Cloudflare/,
        "Cloudinary provider": ~r/^Image\.Plug\.Provider\.Cloudinary/,
        "imgix provider": ~r/^Image\.Plug\.Provider\.Imgix/,
        "ImageKit provider": ~r/^Image\.Plug\.Provider\.ImageKit/,
        "IIIF provider": ~r/^Image\.Plug\.Provider\.IIIF/,
        "Default source resolvers": ~r/^Image\.Plug\.SourceResolver\.[A-Z]/,
        "Default variant stores": ~r/^Image\.Plug\.VariantStore\.[A-Z]/,
        "Derivative cache": ~r/^Image\.Plug\.DerivativeCache/,
        Internals: ~r/^Image\.Plug\./
      ]
    ]
  end
end
