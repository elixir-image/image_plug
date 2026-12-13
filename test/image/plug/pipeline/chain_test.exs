defmodule Image.Plug.Pipeline.ChainTest do
  use ExUnit.Case, async: true

  alias Image.Plug.Error
  alias Image.Plug.Pipeline.Chain
  alias Image.Plug.Pipeline.Operations

  doctest Chain

  # Answers the requests of `urls` and returns their statuses. A chain that
  # is too long ends the VM it is in, so a VM of its own runs this.
  @requests """
  layer = Image.new!(60, 40, color: [0, 0, 255, 99])
  File.write!(Path.join(root, "b.png"), Image.write!(layer, :memory, suffix: ".png"))

  for {extension, color} <- [{"png", [90, 120, 60, 200]}, {"jpg", [90, 120, 60]}] do
    image = Image.new!(300, 200, color: color)
    Image.write!(image, Path.join(root, "p." <> extension))
  end

  # A photo that keeps its colour profile takes more steps for a colour.
  wide = Image.new!(300, 200, color: [90, 120, 60])
  {:ok, wide} = Image.to_colorspace(wide, :p3, [])
  Image.write!(wide, Path.join(root, "wide.png"))

  for {provider, url} <- urls do
    options =
      Image.Plug.init(
        provider: {provider, []},
        source_resolver: {Image.Plug.SourceResolver.File, root: root},
        on_error: :status_text,
        request_timeout: 300_000
      )

    conn = Image.Plug.call(Plug.Test.conn(:get, url), options)
    Enum.each(Process.list(), &:erlang.garbage_collect/1)
    conn.status
  end
  """

  @effects "w-200,h-150,c-force,rt-30,fl-h,bl-2,e-sharpen-5,e-grayscale,e-contrast," <>
             "e-usm-2-2-0.8-0.024,o-80,r-20,b-5_FF0000,bg-00FF00"

  defp statuses(urls, root) do
    arguments = Enum.flat_map(:code.get_path(), &[~c"-pa", &1])
    {:ok, peer, _node} = :peer.start_link(%{connection: :standard_io, args: arguments})

    {:ok, _started} =
      :peer.call(peer, :application, :ensure_all_started, [:image_plug], :infinity)

    {statuses, _bindings} =
      :peer.call(peer, Code, :eval_string, [@requests, [urls: urls, root: root]], :infinity)

    :peer.stop(peer)
    statuses
  end

  defp nested_layer(0) do
    ""
  end

  defp nested_layer(depth) do
    ",l-image,i-b.png,#{@effects}#{nested_layer(depth - 1)},l-end"
  end

  defp repeat(step, separator) do
    step
    |> List.duplicate(100)
    |> Enum.join(separator)
  end

  describe "reduce/4" do
    test "applies every operation, in order, whether or not the image is computed between" do
      image = Image.new!(4, 4, color: [0])

      operations =
        List.duplicate(%Operations.Opacity{factor: 2}, 50) ++ [%Operations.Opacity{factor: 3}]

      add_then_multiply = fn
        %Operations.Opacity{factor: 2}, image -> Image.Math.add(image, 2)
        %Operations.Opacity{factor: 3}, image -> Image.Math.multiply(image, 3)
      end

      assert {:ok, result} = Chain.reduce(operations, image, add_then_multiply)
      assert Image.get_pixel!(result, 0, 0) == [300.0]
    end

    test "stops at the first operation that fails" do
      image = Image.new!(4, 4, color: [0])

      operations = [
        %Operations.Opacity{factor: 1},
        %Operations.Enhance{},
        %Operations.Opacity{factor: 2}
      ]

      fail = fn
        %Operations.Enhance{}, _image -> {:error, :failed}
        %Operations.Opacity{factor: 1}, image -> {:ok, image}
      end

      assert Chain.reduce(operations, image, fail) == {:error, :failed}
    end

    test "lets the chain of an image over :max_pixels grow a little before refusing it" do
      image = Image.new!(10, 10, color: [0])
      keep = fn _op, image -> {:ok, image} end
      costly = %Operations.Adjust{method: :encoded, saturation: 1.2}

      assert {:ok, _image} =
               Chain.reduce([costly, %Operations.Sharpen{}, %Operations.Blur{}], image, keep,
                 max_pixels: 99
               )

      assert {:error, %Error{tag: :output_too_large}} =
               Chain.reduce([costly, costly], image, keep, max_pixels: 99)
    end

    test "refuses to compute an image over :max_pixels, and only then" do
      image = Image.new!(10, 10, color: [0])
      few = List.duplicate(%Operations.Resize{width: 10}, 3)
      many = List.duplicate(%Operations.Resize{width: 10}, 30)
      keep = fn _op, image -> {:ok, image} end

      assert {:ok, _image} = Chain.reduce(few, image, keep, max_pixels: 99)
      assert {:ok, _image} = Chain.reduce(many, image, keep, max_pixels: 100)

      assert {:error, %Error{tag: :output_too_large} = error} =
               Chain.reduce(many, image, keep, max_pixels: 99)

      assert error.details == %{width: 10, height: 10, max_pixels: 99}
    end
  end

  describe "a URL with many or costly steps" do
    @tag :tmp_dir
    @tag timeout: 600_000
    test "does not end the VM", %{tmp_dir: root} do
      urls = [
        {Image.Plug.Provider.ImageKit, "/tr:#{repeat("w-200:w-201", ":")}/p.png"},
        {Image.Plug.Provider.ImageKit, "/tr:#{repeat("bl-1", ":")}/p.jpg"},
        {Image.Plug.Provider.ImageKit, "/tr:#{repeat("l-image,i-b.png,l-end", ":")}/p.jpg"},
        {Image.Plug.Provider.ImageKit, "/tr:#{@effects}#{nested_layer(3)}/p.png"},
        {Image.Plug.Provider.Cloudinary, "/d/image/upload/#{repeat("e_sepia", "/")}/p.jpg"},
        {Image.Plug.Provider.Cloudinary, "/d/image/upload/#{repeat("w_200/w_201", "/")}/p.png"},
        {Image.Plug.Provider.Cloudinary,
         "/d/image/upload/#{repeat("e_replace_color:804020", "/")}/p.jpg"},
        {Image.Plug.Provider.Cloudinary,
         "/d/image/upload/#{repeat("e_replace_color:5a7840:50:5a783c", "/")}/p.png"},
        {Image.Plug.Provider.Cloudinary,
         "/d/image/upload/#{repeat("bo_1px_solid_rgb:ff000080/r_20,b_red", "/")}/wide.png"},
        # Four ordinary effects on a transparent image ended the VM on Linux.
        {Image.Plug.Provider.Cloudflare,
         "/cdn-cgi/image/saturation=1.2,blur=2,sharpen=2,width=300/p.png"}
      ]

      assert statuses(urls, root) == List.duplicate(200, length(urls))
    end
  end
end
