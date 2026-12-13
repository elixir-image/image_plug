defmodule Image.Plug.Provider.Imgix.SigningTest do
  use ExUnit.Case, async: true

  alias Image.Plug.Error
  alias Image.Plug.Provider.Imgix.Signing

  # The signed URLs of the imgix blueprint, for the token `FOO123bar`, and
  # URLs signed by imgix's js-core SDK 3 with the token `t`.
  @vendor_urls [
    {"FOO123bar", "/users/1.png?s=6797c24146142d5b40bde3141fd3600c"},
    {"FOO123bar", "/users/1.png?w=400&h=300&s=c7b86f666a832434dd38577e38cf86d1"},
    {"FOO123bar",
     "/http%3A%2F%2Favatars.com%2Fjohn-smith.png?w=400&h=300&s=61ea1cc7add87653bb0695fe25f2b534"},
    {"t", "/cat@2x.png?w=300&fit=crop&s=3e6b457ddcb457ca9619f9fe110bb0a2"},
    {"t", "/a%20b/c%2Bd.jpg?w=300&fit=crop&s=b30ab5b8c757e9a98b335302e9dbb8c3"},
    {"t", "/%C3%BC/%C3%A9&x=1;y.jpg?w=300&fit=crop&s=db840a11f0b02f2754f2ecc112a397b1"}
  ]

  doctest Signing

  test "signs and verifies as imgix does" do
    for {token, url} <- @vendor_urls do
      assert Signing.verify(url, [token], required?: true) == :ok

      assert url
             |> String.replace(~r/[?&]s=[0-9a-f]{32}$/, "")
             |> Signing.sign([token]) == url

      assert {:error, %Error{tag: :invalid_signature}} = Signing.verify(url, ["other"])
    end
  end

  test "the expiry is signed, and refused once past or when it is not a number" do
    url = Signing.sign("/cat.jpg?w=200", ["k"], expires_at: 1_800_000_000)
    assert url =~ ~r/\?w=200&expires=1800000000&s=[0-9a-f]{32}$/
    assert Signing.verify(url, ["k"], now: 1_800_000_000) == :ok

    assert {:error, %Error{tag: :signature_expired}} =
             Signing.verify(url, ["k"], now: 1_800_000_001)

    later = String.replace(url, "expires=1800000000", "expires=1900000000")
    assert {:error, %Error{tag: :invalid_signature}} = Signing.verify(later, ["k"], now: 0)

    never = Signing.sign("/cat.jpg?expires=never", ["k"])
    assert {:error, %Error{tag: :invalid_signature}} = Signing.verify(never, ["k"])
  end

  # The MD5 digest of a token and a URL can be carried on over the padding of
  # the digest by someone who does not know the token.
  test "parameters cannot be added to a signed URL without the token" do
    padding = <<0x80, 0::size(25)-unit(8), 240::little-64>>
    forged = "/cat.jpg?w=100" <> padding <> "&w=4000"
    signature = "461e24d6cdf5aaf93d36f612d3f7ecb0"

    assert :crypto.hash(:md5, "secret-token-16c" <> forged) ==
             Base.decode16!(signature, case: :lower)

    assert {:error, %Error{tag: :invalid_signature}} =
             Signing.verify(forged <> "&s=" <> signature, ["secret-token-16c"])
  end
end
