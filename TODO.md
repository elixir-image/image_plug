# TODO

Post-v0.1.0 feature gaps. Each adapter ships with a documented gap matrix (`✅` / `⚠️` / `❌`) in `guides/<provider>_conformance.md`; the items below would close the remaining `⚠️` and `❌` entries.

## Open

* [ ] **Render outside the request process** — run libvips work in a supervised task under a concurrency limit (`:max_concurrency`, 503 when saturated), so `:request_timeout` can be enforced and a libvips crash cannot take the connection. Decided 2026-11-28 (Mishka item 8).

* [ ] **Derivative cache** — an opt-in `:derivative_cache` behaviour keyed by the response ETag, with a bounded on-disk default and a supervised, host-ownable janitor. Decided 2026-11-28 (Mishka item 7).

* [ ] **Honour IIIF `upscale?`** — the IIIF parser sets `Resize.upscale?: false` for sizes without `^`, but the interpreter ignores it, so `!w,h` can upscale. Found 2026-11-28.

* [ ] **Variants from other providers** — Cloudinary `t_<name>` and ImageKit `n-<name>` name server-side transformations but are refused; they could resolve against the variant store, which needs a provider result that chains a variant with other ops. Found 2026-11-28.

* [ ] **ICC profile aliases** — `Image.to_colorspace/3` works through a directly constructed `Ops.IccTransform{profile, intent}`, but URL tokens like `cs_adobergb1998` still return `:unsupported_option` because custom ICC paths are deliberately never synthesised from URL strings. An application-level `:icc_aliases` option could map known tokens to local profile paths.

* [ ] **AI-driven background removal** — a new `Ops.RemoveBackground{}` IR op whose interpreter clause delegates to `Image.Background.remove/2` from `:image_vision` only when `Code.ensure_loaded?(Image.Background)`, following the `Image.Plug.FaceAware` pattern. Maps to ImageKit `e-bgremove` / `e-removedotbg`.

* [ ] **Animated-image frame trim** — ImageKit `tr=t-<from>-<to>`. Needs `Image.extract_frames/3` or a pages-by-time-range helper in `:image`.

* [ ] **Content-aware auto-contrast** — ImageKit `e-contrast` is approximated as `Adjust{contrast: 1.1}`; one of the `enhance/1` family would be sharper.

## Deferred

* [ ] **Auto-quality model** — a content-aware quality picker for Cloudinary `q_auto`. Out of scope for `Image`; would need a calibrated heuristic.

* [ ] **Other AI-driven calls** — super-resolution and generative edits. A permanent `:image` gap; they live in `:image_vision`, and only the face-aware wire-up pattern would transplant cleanly.

## Done

* [x] **README install version** — README and guides install `~> 0.2.1`; the face-aware guide names `image_vision ~> 0.4.0`. 2026-11-28, unreleased.

* [x] **No charset on image content types** — only `text/*` keeps `charset=utf-8`; Cloudflare output-only options no longer pass through as JPEG. 2026-11-28, unreleased.

* [x] **Hosted variants with the `File` resolver** — the file resolver serves hosted image ids as paths, ids may contain `/`, and `Composite` falls back to it. 2026-11-28, unreleased.

* [x] **Strip metadata in the production fallback** — the fallback follows the request's metadata policy, and `:copyright` fails closed on unreadable EXIF. 2026-11-28, unreleased.

* [x] **`File` resolver allow-lists** — `:allowed_paths` and content-sniffed `:allowed_formats` (raster by default, also on the HTTP resolver); symlinks out of the root are refused. 2026-11-28, unreleased.

* [x] **Enforce `:max_pixels`** — size-setting ops are refused with a 413 before libvips runs them, and `:max_source_pixels` bounds sources. 2026-11-28, unreleased.
