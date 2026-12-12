defmodule Image.Plug.Provider.ImageKit.LayerTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  doctest Image.Plug.Provider.ImageKit.Layer

  alias Image.Plug.Error
  alias Image.Plug.Provider.ImageKit.Layer

  describe "split/1" do
    test "a layer keeps its commas, its colons and the layers in it" do
      assert Layer.split("l-image,i-a.png,w-200:w-50,l-image,i-b.png,l-end,l-end,bl-3:rt-90") ==
               {:ok,
                [
                  [{:layer, "image", "i-a.png,w-200:w-50,l-image,i-b.png,l-end"}, "bl-3"],
                  ["rt-90"]
                ]}
    end

    test "empty parameters and stages are left out" do
      assert Layer.split("") == {:ok, []}
      assert Layer.split(",w-1,,h-2::rt-90:") == {:ok, [["w-1", "h-2"], ["rt-90"]]}
    end

    test "a layer is at most three deep, and has its own end" do
      nested = fn depth ->
        String.duplicate("l-image,i-a.png,", depth) <> String.duplicate("l-end,", depth)
      end

      assert {:ok, [[{:layer, "image", _contents}]]} = Layer.split(nested.(3))

      for string <- [nested.(4), "l-end", "l-image,i-a.png", "l-image,l-image,l-end"] do
        assert {^string, {:error, %Error{tag: :invalid_option}}} = {string, Layer.split(string)}
      end
    end

    property "any run of tokens is split or refused" do
      tokens = member_of(["l-image", "l-text", "l-end", "l-", "i-a.png", "w-5", ",", ":", "-"])

      check all(parts <- list_of(tokens, max_length: 40)) do
        case Layer.split(Enum.join(parts, ",")) do
          {:ok, stages} -> assert Enum.all?(stages, &match?([_ | _], &1))
          {:error, error} -> assert %Error{tag: :invalid_option} = error
        end
      end
    end
  end

  describe "source/1" do
    test "i is a path, with @@ for /" do
      for {path, ref} <- [
            {"a.png", "/a.png"},
            {"@@a.png", "/a.png"},
            {"x@@y@@a.png", "/x/y/a.png"}
          ] do
        assert {:ok, %{kind: :path, ref: ^ref}} = Layer.source(%{"i" => path})
      end
    end

    test "ie is base64, of either alphabet, padded or not, with a newline or not" do
      url = "https://example.com/a?b>>~~.png"

      for encoded <- [
            Base.encode64(url),
            Base.encode64(url, padding: false),
            Base.url_encode64(url),
            Base.encode64(url <> "\n"),
            url
            |> Base.encode64()
            |> String.replace("+", " ")
          ] do
        assert {:ok, %{kind: :url, ref: ^url}} = Layer.source(%{"ie" => encoded})
      end

      assert {:ok, %{kind: :path, ref: "/x/a.png"}} =
               Layer.source(%{"ie" => Base.encode64("x/a.png")})
    end

    test "what cannot be read is refused" do
      for parameters <- [
            %{},
            %{"i" => ""},
            %{"ie" => ""},
            %{"ie" => "***"},
            %{"ie" => Base.encode64(<<255, 0, 1>>)},
            %{"i" => "..@@secret.png"},
            %{"ie" => Base.encode64("../secret.png")},
            %{"ie" => Base.encode64("https://")}
          ] do
        assert {^parameters, {:error, %Error{tag: :invalid_option}}} =
                 {parameters, Layer.source(parameters)}
      end

      assert {:error, %Error{tag: :unsupported_option}} = Layer.source(%{"i" => "ik_canvas"})
    end
  end

  # Where each stands on a live image is in the tests of the interpreter.
  describe "position/1" do
    test "an offset and an anchor" do
      for {parameters, across, down} <- [
            {%{"lx" => "10"}, {0.0, 0.0, 10}, {0.0, 0.0, 0}},
            {%{"lx" => "10.9"}, {0.0, 0.0, 10}, {0.0, 0.0, 0}},
            {%{"ly" => "N10"}, {0.0, 0.0, 0}, {1.0, 1.0, -10}},
            {%{"lxc" => "100", "lyc" => "N50"}, {0.0, 0.5, 100}, {1.0, 0.5, -50}},
            {%{"lap" => "right", "lx" => "N50"}, {1.0, 1.0, -50}, {0.5, 0.0, 0}},
            {%{"lap" => "top_left", "lx" => "N10"}, {0.0, 1.0, -10}, {0.0, 0.0, 0}},
            {%{"lap" => "bottom", "lxc" => "135", "lyc" => "N150"}, {0.5, 0.5, 135},
             {1.0, 0.5, -150}},
            {%{"lfo" => "bottom_right", "lx" => "10"}, {0.0, 0.0, 10}, {0.0, 0.0, 0}},
            {%{"lfo" => "bottom_right"}, {1.0, 1.0, 0}, {1.0, 1.0, 0}},
            {%{"lfo" => "top"}, :center, {0.0, 0.0, 0}},
            {%{"lfo" => "bogus"}, :center, :center}
          ] do
        assert {parameters, Layer.position(parameters)} ==
                 {parameters, {:ok, {:inside, across, down}}}
      end
    end

    test "what ImageKit refuses is refused" do
      for parameters <- [
            %{"lx" => "abc"},
            %{"lx" => ""},
            %{"lx" => "-10"},
            %{"lx" => "99999999999999"},
            %{"lx" => "10", "lxc" => "10"},
            %{"lap" => "right"},
            %{"lap" => "bogus", "lx" => "5"}
          ] do
        assert {^parameters, {:error, %Error{tag: :invalid_option}}} =
                 {parameters, Layer.position(parameters)}
      end
    end

    test "arithmetic is not implemented, and says so" do
      for value <- ["bw_mul_0.2", "bw_div_2_sub_iw_div_2"] do
        assert {:error, %Error{tag: :unsupported_option}} = Layer.position(%{"lx" => value})
      end
    end
  end
end
