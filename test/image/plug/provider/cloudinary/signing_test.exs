defmodule Image.Plug.Provider.Cloudinary.SigningTest do
  use ExUnit.Case, async: true

  alias Image.Plug.Error
  alias Image.Plug.Provider.Cloudinary.Signing

  # URLs signed by the Cloudinary Node SDK 2 with `long_url_signature` and
  # the API secret `b`.
  @sdk_urls [
    "/demo/image/upload/s--_fidY1CL_Wk_qi31pvw7DH5K-HhCoAHB--/c_fit,h_200,w_300/cat.jpg",
    "/demo/image/upload/s--1cmIeW6vDA62iKA1MDxuETY26JYhSOeo--/c_fit,h_200,w_300/cat%402x.png",
    "/demo/image/upload/s--RBYqrRfA6lmfYa-hoxqFh6oy2SNflI3o--/c_fit,h_200,w_300/a%20b/c%2Bd.jpg",
    "/demo/image/upload/s--KRZPaMxjqBEvpDQCMHrylyZPHAXVoJZJ--/c_fit,h_200,w_300/%C3%BC/%C3%A9%26x%3D1%3By.jpg",
    "/demo/image/upload/s--W8eT3d3CL1ZsmknnIVeOjiePZYg5XzdM--/c_fit,h_200,w_300/products/v2/cat.jpg",
    "/demo/image/upload/s--OMhRd38hocAYnFGwWL3YyaOEznh09HKo--/c_fit,h_200,w_300/it's%20(1)!.jpg",
    "/demo/image/upload/s--A7-X_XPvRSMw3jZ8TwmHF1-SY_7mW76L--/c_fit,h_200,w_300/a%2Cb%24c.jpg",
    "/demo/image/upload/s--kAeQxeWHA_Ut-VoOVcxJm0AMHG35e0I---/c_fit,h_200,w_300/v1234/a/cat.jpg"
  ]

  # The same from the Python SDK 1.48, which escapes more characters than the
  # Node SDK does. The Ruby SDK escapes as it does.
  @python_sdk_urls [
    "/demo/image/upload/s--kmL9Z6PnRPrhxLthCnwZbxAzc630Eztj--/c_fit,h_200,w_300/cat%20%281%29.jpg",
    "/demo/image/upload/s--UmAKro3pimWc5AUSI8azoMkAiz8rQxSK--/c_fit,h_200,w_300/it%27s%21%2A.jpg",
    "/demo/image/upload/s--fcJn_kb1-TV5sysfVU2HAtUVP5sQ0BKA--/c_fit,h_200,w_300/a%7Eb.jpg",
    "/demo/image/upload/s--fw2l1WUrNLyJ5znDfM6RCOZwDrjvNBOb--/c_fit,h_200,w_300/%C3%A9/b%20c%2Bd.jpg"
  ]

  # From the same SDK, with decimal values and folders with an underscore.
  @decimal_sdk_urls [
    "/demo/image/upload/s--Buv027DfhaJzMl8AMIjVs7I9tfp7aSMY--/dpr_2.0,w_100/v1/a/cat.jpg",
    "/demo/image/upload/s--TzHGAsxhBv279trTB128C4LHAkVSi5y2--/dpr_1.5,w_0.5/v1/my_photos/cat.jpg",
    "/demo/image/upload/s--KjkN_L-cHusjUuoXuDUgf3UKvn5ak-uM--/dpr_2.0,w_100/v1/2024_trip/cat.jpg"
  ]

  doctest Signing

  test "signs and verifies as Cloudinary's SDK does" do
    for url <- @sdk_urls do
      unsigned = String.replace(url, ~r"/s--[A-Za-z0-9_-]{32}--", "")
      assert Signing.sign(unsigned, ["b"]) == url
      assert Signing.verify(url, ["b"], required?: true) == :ok
      assert {:error, %Error{tag: :invalid_signature}} = Signing.verify(url, ["other"])
    end
  end

  test "verifies what the Python SDK signs, and only for the image it signed" do
    for url <- @python_sdk_urls do
      assert Signing.verify(url, ["b"], required?: true) == :ok
      assert Signing.verify(String.replace(url, "w_300/", "w_300/v12/"), ["b"]) == :ok

      for changed <- [
            String.replace(url, "w_300", "w_3000"),
            String.replace(url, ".jpg", ".png"),
            String.replace(url, "w_300/", "w_300/x/"),
            String.replace(url, "%2", "%252")
          ],
          changed != url do
        assert {:error, %Error{tag: :invalid_signature}} = Signing.verify(changed, ["b"])
      end
    end
  end

  test "verifies signed URLs whose transformations have a decimal point" do
    for url <- @decimal_sdk_urls do
      assert {url, Signing.verify(url, ["b"], required?: true)} == {url, :ok}
    end
  end

  test "does not sign the version, the query, what is before the delivery type or how the source is escaped" do
    signature = "s--1cmIeW6vDA62iKA1MDxuETY26JYhSOeo--/c_fit,h_200,w_300"

    for path <- [
          "/demo/image/upload/#{signature}/cat@2x.png",
          "/demo/image/upload/#{signature}/v12/cat%402x.png",
          "/demo/image/upload/#{signature}/cat%402x.png?vsn=d",
          "/img/demo/image/private/#{signature}/c%61t%402x.png"
        ] do
      assert Signing.verify(path, ["b"], required?: true) == :ok
    end
  end

  test "a signature for one image is not one for another" do
    signature = "s--W8eT3d3CL1ZsmknnIVeOjiePZYg5XzdM--"

    for rest <- [
          "c_fit,h_200,w_300/products/cat.jpg",
          "c_fit,h_200,w_300/v2/products/cat.jpg",
          "c_fit,h_200,w_301/products/v2/cat.jpg",
          "products/v2/cat.jpg"
        ] do
      assert {:error, %Error{tag: :invalid_signature}} =
               Signing.verify("/demo/image/upload/#{signature}/#{rest}", ["b"])
    end
  end

  test "a signature that ends in hyphens verifies" do
    secrets = Stream.map(1..20_000, &"secret#{&1}")
    path = "/demo/image/upload/cat.jpg"
    secret = Enum.find(secrets, &(Signing.sign(path, [&1]) =~ ~r"[A-Za-z0-9_]----/"))
    assert Signing.verify(Signing.sign(path, [secret]), [secret]) == :ok
  end

  test "a path that is not a Cloudinary one, or is badly escaped, does not raise" do
    for path <- ["", "/", "/cat.jpg", "/demo/image/upload", "/demo/image/upload/%zz.jpg"] do
      assert path
             |> Signing.sign(["k"])
             |> Signing.verify(["k"], required?: true) == :ok

      assert {:error, %Error{tag: :signature_required}} =
               Signing.verify(path, ["k"], required?: true)
    end
  end
end
