defmodule Image.Plug.DerivativeCache.FileTest do
  use ExUnit.Case, async: true
  doctest Image.Plug.DerivativeCache.File
  doctest Image.Plug.DerivativeCache.File.Janitor

  alias Image.Plug.DerivativeCache.File, as: Cache
  alias Image.Plug.DerivativeCache.File.Janitor
  alias Image.Plug.Error

  @entry %{content_type: "image/webp", headers: [{"x-image-plug-format-fallback", "avif->webp"}]}

  @moduletag :tmp_dir

  defp key(n), do: "key#{n}-#{String.duplicate("a", 20)}"

  # Ages an entry's `.meta` file, which is what eviction orders by.
  defp age(dir, key, seconds_ago) do
    File.touch!(Cache.meta_path(dir, key), System.os_time(:second) - seconds_ago)
  end

  describe "put/4 and get/2" do
    test "stores a body and its response headers", %{tmp_dir: dir} do
      assert :ok = Cache.put(key(1), ["RIFF", "body"], @entry, dir: dir)

      assert {:ok, {:file, path}, @entry} = Cache.get(key(1), dir: dir)
      assert File.read!(path) == "RIFFbody"
    end

    test "misses an unknown key", %{tmp_dir: dir} do
      assert {:error, :not_found} = Cache.get(key(2), dir: dir)
    end

    test "misses an entry whose body is gone", %{tmp_dir: dir} do
      :ok = Cache.put(key(3), "body", @entry, dir: dir)
      File.rm!(Cache.body_path(dir, key(3)))

      assert {:error, :not_found} = Cache.get(key(3), dir: dir)
    end

    test "leaves no temporary files behind", %{tmp_dir: dir} do
      :ok = Cache.put(key(4), "body", @entry, dir: dir)

      files = File.ls!(Cache.shard_dir(dir, key(4)))
      assert Enum.sort(files) == [key(4), key(4) <> ".meta"]
    end

    test "refuses keys that are not ETags", %{tmp_dir: dir} do
      for bad <- ["../escape", "a/b", "", "x", "has space", nil] do
        assert {:error, :invalid_key} = Cache.get(bad, dir: dir)
        assert {:error, :invalid_key} = Cache.put(bad, "body", @entry, dir: dir)
      end
    end

    test "needs an absolute :dir" do
      assert {:error, %Error{tag: :invalid_option}} = Cache.get(key(5), dir: "relative/dir")
      assert {:error, %Error{tag: :invalid_option}} = Cache.get(key(5), [])
    end
  end

  describe "Janitor" do
    defp start_janitor(dir, max_bytes) do
      name = :"janitor_#{System.unique_integer([:positive])}"

      start_supervised!(
        Cache.child_spec(dir: dir, max_bytes: max_bytes, interval: 60_000, name: name)
      )
    end

    test "evicts the least recently used entries down to 90% of the limit", %{tmp_dir: dir} do
      for n <- 1..5 do
        :ok =
          Cache.put(key(n), String.duplicate("x", 290), %{content_type: "image/png", headers: []},
            dir: dir
          )

        age(dir, key(n), 100 - n)
      end

      # Each entry is 290 bytes of body plus a 9-byte `.meta`: 1495 in all.
      janitor = start_janitor(dir, 1_000)

      # 1495 -> 1196 -> 897, which is within 90% of the limit.
      assert %{evicted: 2, bytes: 897} = Janitor.sweep(janitor)

      assert {:error, :not_found} = Cache.get(key(1), dir: dir)
      assert {:error, :not_found} = Cache.get(key(2), dir: dir)
      assert {:ok, _, _} = Cache.get(key(3), dir: dir)
      assert {:ok, _, _} = Cache.get(key(4), dir: dir)
      assert {:ok, _, _} = Cache.get(key(5), dir: dir)
    end

    test "keeps an entry that was read recently", %{tmp_dir: dir} do
      for n <- 1..3 do
        :ok =
          Cache.put(key(n), String.duplicate("x", 290), %{content_type: "image/png", headers: []},
            dir: dir
          )

        age(dir, key(n), 100 - n)
      end

      # Reading the oldest entry makes it the most recently used.
      {:ok, _, _} = Cache.get(key(1), dir: dir)

      janitor = start_janitor(dir, 700)
      assert %{evicted: 1} = Janitor.sweep(janitor)

      assert {:ok, _, _} = Cache.get(key(1), dir: dir)
      assert {:error, :not_found} = Cache.get(key(2), dir: dir)
    end

    test "does nothing under the limit", %{tmp_dir: dir} do
      :ok = Cache.put(key(1), "small", @entry, dir: dir)
      janitor = start_janitor(dir, 1_000_000)

      assert %{evicted: 0} = Janitor.sweep(janitor)
      assert {:ok, _, _} = Cache.get(key(1), dir: dir)
    end

    test "removes stale temporary files and orphaned bodies, not fresh ones", %{tmp_dir: dir} do
      shard = Path.join(dir, "ab")
      File.mkdir_p!(shard)
      old = System.os_time(:second) - 3_600

      for name <- ["abstale.1.tmp", "aborphan"] do
        path = Path.join(shard, name)
        File.write!(path, "left")
        File.touch!(path, old)
      end

      File.write!(Path.join(shard, "abfresh.2.tmp"), "writing")

      janitor = start_janitor(dir, 1_000_000)
      Janitor.sweep(janitor)

      assert File.ls!(shard) == ["abfresh.2.tmp"]
    end

    test "refuses to start without a :dir" do
      assert {:error, _} =
               start_supervised(Cache.child_spec(dir: nil, name: :janitor_without_dir))
    end
  end
end
