defmodule Image.Plug.Provider.ImageKit.SigningTest do
  use ExUnit.Case, async: true

  alias Image.Plug.Error
  alias Image.Plug.Provider.ImageKit.Signing

  # The signed URLs of ImageKit's Node SDK tests, for the private key
  # `dummy-key` and the URL endpoint `https://ik.imagekit.io/demo/`.
  @sdk_urls [
    "/demo/sdk-testing-files/future-search.png?ik-s=32dbbbfc5f945c0403c71b54c38e76896ef2d6b0",
    "/demo/sdk-testing-files/%E0%A4%B9%E0%A4%BF%E0%A4%A8%E0%A5%8D%E0%A4%A6%E0%A5%80.png?ik-s=3fff2f31da1f45e007adcdbe95f88c8c330e743c",
    "/demo/sdk-testing-files/future-search.png?version=1.0&cache=false&ik-s=f2e5a1b8b6a0b03fd63789dfc6413a94acef9fd8",
    "/demo/sdk-testing-files/future-search.png?version=2.0&tr=w-300,h-200&ik-s=601d97a7834b7554f4dabf0d3fc3a219ceeb6b31",
    "/demo/tr:w-300,h-200/sdk-testing-files/future-search.png?version=2.0&ik-s=dd1ee8f83d019bc59fd57a5fc4674a11eb8a3496"
  ]

  doctest Signing

  test "signs and verifies as ImageKit's SDK does" do
    for url <- @sdk_urls, options <- [[], [endpoint: "/demo"], [endpoint: "/demo/"]] do
      unsigned = String.replace(url, ~r/[?&]ik-s=[0-9a-f]{40}$/, "")
      assert Signing.sign(unsigned, ["dummy-key"], options) == url
      assert Signing.verify(url, ["dummy-key"], [required?: true] ++ options) == :ok
      assert {:error, %Error{tag: :invalid_signature}} = Signing.verify(url, ["other"], options)
    end
  end

  test "the endpoint is not signed, and everything after it is" do
    "/demo" <> url = Signing.sign("/demo/tr:w-200/cat.jpg", ["k"])

    for {endpoint, result} <- [{"/img/demo", :ok}, {"", :ok}, {"/a/b/c", :ok}] do
      assert Signing.verify(endpoint <> url, ["k"], endpoint: endpoint) == result
    end

    assert {:error, %Error{tag: :invalid_signature}} =
             Signing.verify("/img/demo" <> url, ["k"], endpoint: "/img")
  end

  test "the expiry is signed, and refused once past or when it is not a number" do
    url = Signing.sign("/demo/cat.jpg", ["k"], expires_at: 1_900_000_000)
    assert Signing.verify(url, ["k"], now: 1_900_000_000) == :ok

    assert {:error, %Error{tag: :signature_expired}} =
             Signing.verify(url, ["k"], now: 1_900_000_001)

    for value <- ["1900000001", "never", ""] do
      changed = String.replace(url, "ik-t=1900000000", "ik-t=" <> value)
      assert {:error, %Error{tag: :invalid_signature}} = Signing.verify(changed, ["k"], now: 0)
    end

    # Leaving the expiry out does not make the URL one that never expires.
    without = String.replace(url, "ik-t=1900000000&", "")
    assert {:error, %Error{tag: :invalid_signature}} = Signing.verify(without, ["k"], now: 0)
  end
end
