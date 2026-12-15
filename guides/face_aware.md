# Face-aware crops, zoom, and pixelation

This guide describes how `image_plug` integrates with the optional [`image_vision`](https://hex.pm/packages/image_vision) library to add face-aware behaviour to the IR. It covers the seam (`Image.Plug.FaceAware`), the per-provider URL grammar that drives it (`gravity=face`, `face-zoom=…`, `z_…`, `z-…`, `crop=faces`), the runtime model loading, and the graceful fallback when `image_vision` is not in the consumer's dependency tree.

## Why a seam, not a hard dep

`image_plug` declares `:image_vision` as an optional dependency (`~> 0.6`), so a host that adds it gets a version whose functions return `{:ok, value}` or `{:error, %Image.Error{}}`. Face detection itself also needs Ortex, which `image_vision` leaves optional: the YuNet ONNX model (~340 KB on disk) plus the Ortex / Nx / EXLA runtime add tens of megabytes to the dependency closure and a Rust build that not every consumer wants. Apps that don't need face-aware behaviour leave both out and pay nothing.

The integration point is `Image.Plug.FaceAware`. It calls into `Image.FaceDetection` only after a runtime `Code.ensure_loaded?/1` check, with `@compile {:no_warn_undefined, Image.FaceDetection}` so the build stays clean when it is absent. `image_vision` compiles `Image.FaceDetection` only when Ortex is configured, so the module is missing without either dependency. When it is not loaded, every function in the seam returns `{:error, :unavailable}` and the interpreter routes around it transparently — face-aware requests fall back to libvips' attention-based saliency crop, which is a reasonable approximation in most cases.

## What gets face-aware behaviour

Two operations in the IR consume face detections:

* `Operations.Resize{gravity: :face, face_zoom: float}` — pre-crops the image to the most prominent detected face plus padding (derived from `face_zoom`) before the regular thumbnail resize pass. The thumbnail then sees a face-centred region and produces a face-centred result. With `:image_vision` absent or with no detected face, `face_fallback` takes the place of `:face` (see below).

* `Operations.PixelateFaces{scale: float}` — detects every face above the confidence threshold and pixelates each region in place, leaving the rest of the image untouched. With `:image_vision` absent, the operation is a no-operation (the original image is returned unchanged).

## URL grammar across the four providers

The same IR field — `Resize.face_zoom`, a float in `[0.0, 1.0]` — is expressed differently in each provider's URL:

| Provider | Token | Range | Notes |
|---|---|---|---|
| Cloudflare | `face-zoom=<float>` | `[0.0, 1.0]` | Pairs with `gravity=face`. Default `0.0` is dropped from the URL. |
| Cloudinary | `z_<float>` | `[0.0, 1.0]` | Pairs with `g_face`. Added in this version of `image_plug`'s parser. |
| imgix | — | — | imgix's URL grammar has no face-zoom equivalent. The IR field is silently dropped on URL projection. |
| ImageKit | `z-<float>` | `[0.0, 1.0]` | Pairs with `fo-face`. |

Gravity itself rides alongside:

| Provider | Face gravity token |
|---|---|
| Cloudflare | `gravity=face` |
| Cloudinary | `g_face` |
| imgix | `crop=faces` |
| ImageKit | `fo-face` |

`Image.Components.URL.<provider>/2` emits the right token for each. The four URLs round-trip back to the same IR through the matching parser in `image_plug`.

## Semantics of `face_zoom`

`face_zoom` is the *tightness* of the face-aware crop, not a literal zoom factor:

* `face_zoom = 0.0` (the default) gives a loose crop — the bounding box is expanded by a full `padding = 1.0` on each side, which often means the entire image. The downstream resize pass then sees the same input as a normal `gravity=center` request, and the output is indistinguishable from a centred crop. **This is the most common reason a user reports "I picked `gravity=face` and nothing happened"** — the answer is to also give `face_zoom` a non-zero value.

* `face_zoom = 0.6` (Cloudflare's documented default) gives a moderately tight crop with some context around the face. This is a good general-purpose setting for portrait thumbnails.

* `face_zoom = 1.0` hugs the face bounding box — the resulting crop is essentially the face with no surrounding context.

The mapping inside `Image.Plug.FaceAware.face_crop/2` is `padding = max(1.0 - face_zoom, 0.0)`, so the relationship between `face_zoom` and bounding-box padding is linear and inverse.

## Behaviour when no face is detected

`Image.FaceDetection.crop_largest/2` returns `{:error, :no_face_detected}` when nothing scores above the YuNet confidence threshold (default `0.6`). The interpreter catches this and sizes the original image with the `Resize`'s `face_fallback` gravity in place of `:face`, as it does when `:image_vision` is not loaded. Each provider sets the fallback its CDN uses, measured on the live CDNs: the centre for Cloudflare `gravity=face` and ImageKit `fo-face`, the rest of the `crop` list for imgix (`crop=faces,top` is the top), and north for Cloudinary `g_face`, or the gravity after it (`g_face:center`, `g_face:auto`). The request still succeeds — you don't see a placeholder.

## Model loading

The first request that invokes face detection downloads the YuNet ONNX weights (`face_detection_yunet_2023mar.onnx`, ~340 KB) from HuggingFace into `image_vision`'s model cache directory:

* On macOS: `~/Library/Caches/image_vision/opencv/face_detection_yunet/`.

* In a container: configure via `:image_vision, :cache_dir` (typically a mounted volume — see the `image_playground` Dockerfile).

The download happens once per cache directory. The first face-aware request loads the model into `image_vision`'s model registry, an ETS table its application supervises; later requests reuse it and only run inference.

## Wiring it into your app

Add `:image_vision` and `:ortex`, the ONNX runtime its face detector runs on, to your dependencies, and `:exla` for the tensor work around each detection. `:nx` comes with `:image_vision`:

```elixir
def deps do
  [
    {:image_plug, "~> 0.6"},
    {:image_vision, "~> 0.6"},
    {:ortex, "~> 0.1"},
    {:exla, "~> 0.12"}
  ]
end
```

Then make EXLA Nx's default backend in `config/config.exs`:

```elixir
config :nx, default_backend: EXLA.Backend
```

Without EXLA, Nx uses its pure-Elixir `Nx.BinaryBackend` and a face detection pass takes about 400 ms instead of 30 ms; `image_vision` 0.7 and later no longer bring EXLA with them. Ortex builds its NIF from Rust source, so the build machine needs a Rust toolchain.

That's it — no further configuration is required. `Image.Plug.FaceAware.available?/0` flips to `true` on next boot and the interpreter starts honouring `gravity: :face` and `Operations.PixelateFaces`. To verify end-to-end, point a Cloudflare URL at a known face image:

```http
GET /cdn-cgi/image/width=300,height=300,fit=cover,gravity=face,face-zoom=0.6/portrait.jpg
```

Compare the bytes against the same URL with `gravity=center,face-zoom=0` (the default) on an image that has a face well off-centre — different MD5s prove face detection ran.

## Related

* `Image.Plug.FaceAware` — the seam itself; `available?/0`, `face_crop/2`, `pixelate_faces/2`.

* `Image.FaceDetection` — the underlying detector in `image_vision`.

* [The `image_components` usage guide](https://hexdocs.pm/image_components/usage.html) — how to drive `face_zoom` through the `<.image>` Phoenix.Component.

* `image_playground` — exercises this end-to-end with a slider per parameter.
