# Tooling, lints and CI

## Recommended `[lints]` table

Put in `[workspace.lints]` (workspace) or `[lints]` (single crate). Lint groups need `priority = -1` so individual overrides win.

```toml
[workspace.lints.rust]
unsafe_code = "forbid"                 # drop in crates that need unsafe
missing_debug_implementations = "warn"
rust_2018_idioms = { level = "warn", priority = -1 }
unreachable_pub = "warn"               # catches pub items that aren't actually exported

[workspace.lints.clippy]
all = { level = "warn", priority = -1 }
pedantic = { level = "warn", priority = -1 }
nursery = { level = "warn", priority = -1 }   # optional; some lints are noisy
# pedantic lints commonly turned back off:
module_name_repetitions = "allow"
must_use_candidate = "allow"
missing_errors_doc = "allow"           # a published library drops these two allows: its exported items carry `///`
missing_panics_doc = "allow"
# stricter than the defaults:
unwrap_used = "warn"                   # `expect("why")` stays allowed for invariants
undocumented_unsafe_blocks = "deny"
dbg_macro = "warn"
todo = "warn"
print_stdout = "warn"                  # for libraries/services that use tracing
cast_possible_truncation = "warn"
cast_sign_loss = "warn"
```

Adjust to taste; the point is that policy is declared once, in the manifest, and applies identically to every developer and CI job.

## Silencing lints

```rust
#[expect(clippy::too_many_arguments, reason = "mirrors the C API signature")]
fn ffi_shim(...)
```

`#[expect]` (stable since 1.81) is preferred over `#[allow]`: it warns if the lint stops firing, so stale suppressions are cleaned up. Always give a `reason`. Scope attributes as narrowly as possible (item, not module or crate).

## rustfmt

`rustfmt.toml` at repo root:

```toml
style_edition = "2024"
# Everything below is optional. Stable options only unless the team runs nightly fmt.
max_width = 100
use_field_init_shorthand = true
use_try_shorthand = true
# nightly-only, popular:
# imports_granularity = "Module"
# group_imports = "StdExternalCrate"
# wrap_comments = true
# format_code_in_doc_comments = true
```

Run `cargo fmt --all` before every commit; CI runs `cargo fmt --all --check`. Never fight rustfmt with `#[rustfmt::skip]` outside of tables/matrices that genuinely need it.

## Dependency hygiene

- `cargo add <crate>` / `cargo add --dev` / `cargo add --features x` instead of hand-editing.
- `cargo update` regularly; `cargo outdated` or Renovate/Dependabot to notice major bumps.
- `cargo audit` (RustSec advisories) and `cargo deny check` (advisories + licenses + duplicate versions + source allowlist) in CI.
- `cargo tree -d` to find duplicate versions; `cargo machete` or `cargo udeps` to find unused deps.
- Prefer crates from [blessed.rs](https://blessed.rs) for the standard tasks (serde, tokio, thiserror/anyhow, clap, tracing, reqwest, sqlx/diesel, regex, chrono/jiff, rand, uuid, itertools, rayon).

Minimal `deny.toml`:

```toml
[advisories]
yanked = "deny"
unmaintained = "workspace"

[licenses]
allow = ["MIT", "Apache-2.0", "BSD-2-Clause", "BSD-3-Clause", "ISC", "Unicode-3.0", "Zlib"]

[bans]
multiple-versions = "warn"
wildcards = "deny"

[sources]
unknown-registry = "deny"
unknown-git = "deny"
```

## Build profiles

```toml
[profile.dev]
debug = false           # panic messages keep their file and line without it
strip = "symbols"
incremental = false     # its state often outgrows the crate it speeds up

[profile.release]
opt-level = "z"         # 3 for a crate measured to be too slow
lto = "fat"
codegen-units = 1
strip = "symbols"
panic = "abort"         # "unwind" where code catches panics or Tokio must outlive a panicked task
```

Raise one crate's speed with `[profile.release.package.<name>] opt-level = 3` and leave the rest small. Where tests spend their time in dependencies, `[profile.dev.package."*"] opt-level = 2` speeds them up.

The settings that change neither speed nor panics can cover a whole machine. In `~/.cargo/config.toml` they win over the same keys in a project's manifest:

```toml
[profile.dev]
debug = false
strip = "symbols"
incremental = false

[profile.release]
debug = false
strip = "symbols"
```

Merge them into the file if it exists. To check, run `cargo build -v` in a new crate: the `rustc` line has `strip=symbols` and neither `debuginfo` nor `incremental`. Keep `opt-level`, `lto` and `panic` in the project, because a program that relies on unwinding breaks under a machine-wide `abort`.

## CI baseline

```bash
cargo fmt --all --check
cargo clippy --all-targets --all-features --locked -- -D warnings
cargo test --all-features --locked          # or: cargo nextest run
cargo doc --no-deps --all-features          # with RUSTDOCFLAGS="-D warnings" for libraries
cargo audit
cargo deny check
# extra for crates with unsafe:
cargo +nightly miri test -p <crate>
# extra for libraries with an MSRV:
cargo +1.88 check --all-features            # matches rust-version
```

Cache `~/.cargo/registry`, `~/.cargo/git` and `target/`; `Swatinem/rust-cache` does this on GitHub Actions. Use `dtolnay/rust-toolchain@stable`.

`rust-toolchain.toml` pins the toolchain for everyone:

```toml
[toolchain]
channel = "stable"      # or "1.90.0" for reproducibility
components = ["rustfmt", "clippy"]
```

## Useful cargo extensions

| Tool | Purpose |
|---|---|
| `cargo nextest` | faster, per-test-process runner |
| `cargo llvm-cov` | coverage |
| `cargo insta` | snapshot tests |
| `cargo fuzz` | libFuzzer targets for parsers |
| `cargo semver-checks` | catch accidental breaking changes before publish |
| `cargo expand` | see macro output |
| `cargo flamegraph` | profiling |
| `cargo watch -x check` / `bacon` | continuous checking |
| `cargo release` | version bump + tag + publish |

## Docs

- `cargo doc --open` locally; enable `#![doc = include_str!("../README.md")]` on `lib.rs` so README and crate docs stay in sync.
- Intra-doc links in the `//!` module doc: `` [`Config`] ``, `` [`Self::parse`] ``; never bare URLs to docs.rs.
- A published library documents the items it exports with `///`, one summary sentence and the `# Errors`, `# Panics` and `# Safety` sections that apply, and sets `missing_docs = "warn"` under `[lints.rust]`. Other items carry no `///`; the `writing:comments` skill has the rule.
