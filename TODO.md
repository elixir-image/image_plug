# TODO

Post-v0.1.0 feature gaps. Each adapter ships with a documented gap matrix (`✅` / `⚠️` / `❌`) in `guides/<provider>_conformance.md`; the items below would close the remaining `⚠️` and `❌` entries.

## Open

* [ ] **`pixelate_faces/2` adds an alpha band** — `Image.compose/3` returns a 4-band image when pasting the pixelated face back onto an opaque base (`{300, 328, 3}` in, `{300, 328, 4}` out), so PNG/WebP output gains an opaque alpha channel. Found 2026-12-11.

* [ ] **Overlay `opacity` and `background` ignored** — `Ops.Draw.Layer` carries `opacity` and `background` (Cloudflare `draw=…;opacity=0.5;background=#hex`) but `Interpreter.render_layer/4` never applies them; `repeat` is also unexecuted. Found 2026-12-11.

* [ ] **Variants from other providers** — Cloudinary `t_<name>` and ImageKit `n-<name>` name server-side transformations but are refused; they could resolve against the variant store, which needs a provider result that chains a variant with other ops. Found 2026-11-28.

* [ ] **ICC profile aliases** — `Image.to_colorspace/3` works through a directly constructed `Ops.IccTransform{profile, intent}`, but URL tokens like `cs_adobergb1998` still return `:unsupported_option` because custom ICC paths are deliberately never synthesised from URL strings. An application-level `:icc_aliases` option could map known tokens to local profile paths.

* [ ] **AI-driven background removal** — a new `Ops.RemoveBackground{}` IR op whose interpreter clause delegates to `Image.Background.remove/2` from `:image_vision` only when `Code.ensure_loaded?(Image.Background)`, following the `Image.Plug.FaceAware` pattern. Maps to ImageKit `e-bgremove` / `e-removedotbg`.

* [ ] **Animated-image frame trim** — ImageKit `tr=t-<from>-<to>`. Needs `Image.extract_frames/3` or a pages-by-time-range helper in `:image`.

* [ ] **Content-aware auto-contrast** — ImageKit `e-contrast` is approximated as `Adjust{contrast: 1.1}`; one of the `enhance/1` family would be sharper.

## Deferred

* [ ] **Auto-quality model** — a content-aware quality picker for Cloudinary `q_auto`. Out of scope for `Image`; would need a calibrated heuristic.

* [ ] **Other AI-driven calls** — super-resolution and generative edits. A permanent `:image` gap; they live in `:image_vision`, and only the face-aware wire-up pattern would transplant cleanly.

## Done

* [x] **Error placeholder without SVG** — the `:render_error_image` placeholder is drawn with `Image.new`, `Image.Draw` and `Image.Text`, so it renders with untrusted loaders blocked. 2026-12-11, v0.4.1.

* [x] **HTTP sources keyed on upstream validators** — `SourceResolver.HTTP` seeds from the upstream `ETag` or `Last-Modified` (GET for sources, HEAD for overlays). 2026-12-11, v0.4.1.

* [x] **`:otp_app` options resolved per request** — `Image.Plug` no longer memoises them in `:persistent_term`; resolution costs under a microsecond. 2026-12-11, v0.4.1.

* [x] **Capabilities probed at startup** — `Image.Plug.Capabilities` probes once when the renderer starts; accessors no longer write `:persistent_term` on first use. 2026-12-11, v0.4.1.

* [x] **ETag covers library versions and overlays** — the ETag and derivative cache key include the image_plug, image, vix, image_vision and libvips versions and each overlay's `etag_seed`. 2026-12-11, v0.4.1.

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
