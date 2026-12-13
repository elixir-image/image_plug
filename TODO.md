# TODO

Post-v0.1.0 feature gaps. Each adapter ships with a documented gap matrix (`✅` / `⚠️` / `❌`) in `guides/<provider>_conformance.md`; the items below would close the remaining `⚠️` and `❌` entries.

## Open

* [ ] **Variants from other providers** — Cloudinary `t_<name>` and ImageKit `n-<name>` name server-side transformations but are refused; they could resolve against the variant store, which needs a provider result that chains a variant with other ops. Found 2026-11-28.

* [ ] **ICC profile aliases** — `Image.to_colorspace/3` works through a directly constructed `Operations.IccTransform{profile, intent}`, but Cloudinary `cs_icc:<public id>` still returns `:unsupported_option`, because custom ICC paths are deliberately never synthesised from URL strings. An application-level `:icc_aliases` option could map known ids to local profile paths.

* [ ] **AI-driven background removal** — a new `Operations.RemoveBackground{}` IR op whose interpreter clause delegates to `Image.Background.remove/2` from `:image_vision` only when `Code.ensure_loaded?(Image.Background)`, following the `Image.Plug.FaceAware` pattern. Maps to ImageKit `e-bgremove` / `e-removedotbg`.

* [ ] **Animated-image frame trim** — ImageKit `tr=t-<from>-<to>`. Animations are served frame by frame now (`Pipeline.Frames` cuts frames by number); this needs frames chosen by their delays.

* [ ] **Content-aware auto-contrast** — ImageKit `e-contrast` is approximated as `Adjust{contrast: 1.1}`; one of the `enhance/1` family would be sharper.

## Deferred

* [ ] **Cloudinary `g_auto` model and face crops** — `g_auto` uses libvips saliency, not Cloudinary's model, and `c_fill`/`c_thumb` with a face present crop differently from live. Kept out of 0.5.0 (Kip, 2026-12-13).

* [ ] **16-bit imgix tones** — the imgix tone operations run on 8 bits; only a 16-bit PNG output differs, and live serves 8 bits. Kept out of 0.5.0 (Kip, 2026-12-13).

* [ ] **ImageKit arithmetic and layer types** — `lx-bw_mul_0.2`-style arithmetic, `l-text`, `i-ik_canvas` solid blocks and `lm-` layer modes are refused. Kept out of 0.5.0 (Kip, 2026-12-12).

* [ ] **imgix JPEG tables** — imgix writes one quantisation table for both colour channels, so its quality numbers map only roughly onto ours. Found 2026-12-13.

* [ ] **Auto-quality model** — a content-aware quality picker for Cloudinary `q_auto`. Out of scope for `Image`; would need a calibrated heuristic.

* [ ] **Other AI-driven calls** — super-resolution and generative edits. A permanent `:image` gap; they live in `:image_vision`, and only the face-aware wire-up pattern would transplant cleanly.

## Done

* [x] **Shrink-on-load** — a JPEG or WebP source is decoded at a fraction of its size when the pipeline starts with a whole-image fit, a squeeze or a placed crop, on every provider; see [plans/0005-shrink-on-load.md](plans/0005-shrink-on-load.md). 2026-12-13, v0.5.0.

* [x] **Animated sources** — GIF and WebP output keep every frame on every provider, each frame running the whole URL; Cloudinary `pg_`, imgix `frame=1` and Cloudflare `anim=false` pick one. 2026-12-13, v0.5.0.

* [x] **Overlay fields and compass gravity** — `draw` layers apply `opacity`, `background`, `repeat`, `gravity` and every `fit`; cover/crop resizes honour compass and focal-point gravity. 2026-12-11, v0.5.0.

* [x] **`pixelate_faces/2` keeps its bands** — regions are drawn back with `Image.Draw.image/5` from the original image, so no alpha band is added and overlaps do not compound. 2026-12-11, v0.5.0.

* [x] **Error placeholder without SVG** — the `:render_error_image` placeholder is drawn with `Image.new`, `Image.Draw` and `Image.Text`, so it renders with untrusted loaders blocked. 2026-12-11, v0.5.0.

* [x] **HTTP sources keyed on upstream validators** — `SourceResolver.HTTP` seeds from the upstream `ETag` or `Last-Modified` (GET for sources, HEAD for overlays). 2026-12-11, v0.5.0.

* [x] **`:otp_app` options resolved per request** — `Image.Plug` no longer memoises them in `:persistent_term`; resolution costs under a microsecond. 2026-12-11, v0.5.0.

* [x] **Capabilities probed at startup** — `Image.Plug.Capabilities` probes once when the renderer starts; accessors no longer write `:persistent_term` on first use. 2026-12-11, v0.5.0.

* [x] **ETag covers library versions and overlays** — the ETag and derivative cache key include the image_plug, image, vix, image_vision and libvips versions and each overlay's `etag_seed`. 2026-12-11, v0.5.0.

* [x] **Image 1.0** — requires `image ~> 1.0`; a border trim of a uniform image is a no-op again; `never_require_signed_urls?` honoured. 2026-12-11, v0.4.0.

* [x] **Recognise TIFF without ImageMagick** — TIFF and BigTIFF sources are identified by magic bytes, so `allowed_formats: [:tiff]` works with the precompiled libvips. 2026-11-29, v0.3.0.

* [x] **Honour IIIF `upscale?`** — sizes without `^` never upscale: `!w,h` stops at the region size, other forms larger than the region get a 400. 2026-11-28, v0.3.0.

* [x] **Derivative cache** — `:derivative_cache` stores complete renders under their ETag; `DerivativeCache.File` with a supervised LRU janitor. 2026-11-28, v0.3.0.

* [x] **Render outside the request process** — `Image.Plug.Renderer` runs renders in supervised tasks under `:max_concurrency`; `:request_timeout` is enforced (503 waiting, 504 rendering). 2026-11-28, v0.3.0.

* [x] **README install version** — README and guides install `~> 0.3.0`; the face-aware guide names `image_vision ~> 0.4.0`. 2026-11-28, v0.3.0.

* [x] **No charset on image content types** — only `text/*` keeps `charset=utf-8`; Cloudflare output-only options no longer pass through as JPEG. 2026-11-28, v0.3.0.

* [x] **Hosted variants with the `File` resolver** — the file resolver serves hosted image ids as paths, ids may contain `/`, and `Composite` falls back to it. 2026-11-28, v0.3.0.

* [x] **Strip metadata in the production fallback** — the fallback follows the request's metadata policy, and `:copyright` fails closed on unreadable EXIF. 2026-11-28, v0.3.0.

* [x] **`File` resolver allow-lists** — `:allowed_paths` and content-sniffed `:allowed_formats` (raster by default, also on the HTTP resolver); symlinks out of the root are refused. 2026-11-28, v0.3.0.

* [x] **Enforce `:max_pixels`** — size-setting ops are refused with a 413 before libvips runs them, and `:max_source_pixels` bounds sources. 2026-11-28, v0.3.0.
