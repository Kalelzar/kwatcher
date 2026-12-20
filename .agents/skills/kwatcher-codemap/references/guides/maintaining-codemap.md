# Maintaining the Kwatcher Codemap

Keep this skill strictly 1:1 with the repository (`packages/<name>` <-> `references/packages/<name>.md`) and grounded in the actual source code—never in stale comments or assumptions.

---

## When to Update

Update the relevant codemap file(s) in the same change whenever you:

- **Change a public API or build surface:** added, renamed, or removed exports, `build.zig` options (especially `.metrics`), modules, executables, build helpers, route syntax/modifiers, DI extensions, config fields, or CLI flags.
- **Change runtime or compile-time behavior:** error handling, cancellation (`!?T`), clock usage, allocator ownership, thread safety, queue saturation/panic rules, wire formats, or defaults.
- **Discover a non-obvious gotcha:** compile-time traps (e.g. tuple-vs-DI parameter rules), silent no-ops/unwired modifiers, latent bugs, spec-vs-code divergences, or hidden ordering constraints that would save future work.
- **Add, rename, or remove a package** under `packages/`.
- **Change Layer 0 app wiring:** root `build.zig`, `src/main.zig`, or the shared driver pipeline -> update [app-wiring.md](./app-wiring.md) (and `SKILL.md` if conventions/CLI flags change).

---

## Package Document Format (`references/packages/<name>.md`)

Follow this structure so every package subdocument stays uniform, compact, and scannable:

```markdown
# <name> (`packages/<name>`)

- **Module(s)**: `@import("...")` (`.zon`: `.<zon_name>`, vX.Y.Z)
- **Executable(s)**: `<exe>` *(omit if none)*
- **Build Helper(s)** (`build.zig`): `<helper>` *(omit if none)*
- **Layer**: <1–5> (<layer label>)
- **Build Options**: `.metrics` (`bool`, default `false`), ... *(explicitly note if `.metrics` is absent)*
- **Internal Dependencies**: `kw-...` *(note per-module splits if a package exports multiple modules)*
- **Driver Kind**: `.<kind>` (`shared.DriverBuilder(..., <has_config>)`) *(drivers only)*

1–2 sentence summary of what the package does.

---

## <Core API / Route Syntax / Driver / CLI sections>

- Group by responsibility (e.g. Route Declarations, Driver & Scheduler, DI, Gotchas).
- Use exact symbol names, signatures, defaults, and error names verified in source.
- Highlight gotchas and constraints with bold lead-ins (e.g. **Gotcha:** ...).

---

## File Map (`packages/<name>/`)

- `build.zig`, `build.zig.zon` — Modules, options, steps, dependency wiring
- `src/...` — Concise per-file (or grouped) responsibility list (non-vendored files only)

## Related Packages
- [<other>.md](./<other>.md) — Brief reason for the relationship
```

### Style Guidelines
- **Source-verified only:** Read the actual `.zig` / `build.zig` / `build.zig.zon` / `.ztl` / `.zmpl` files before editing a claim. Flag header comments or `MISSING-FEATURES.md`/`SPEC.md` docs if they disagree with code.
- **High signal, low noise:** Document contracts, constraints, ownership/lifetimes, and traps; omit boilerplate getters or vendored internals unless they directly affect public behavior.
- **Keep `SKILL.md` lean:** Put package-specific details and gotchas in `references/packages/<name>.md`, not in `SKILL.md`. Only update `SKILL.md` for global Zig 0.17 conventions, CLI cheatsheet changes, or the package index table.

---

## Adding or Removing a Package

1. **Create (or delete)** `references/packages/<name>.md` matching the exact directory name under `packages/`.
2. **Update `SKILL.md`:**
   - Add/remove the row in alphabetical order in the **Package Reference Index** table.
   - Update the subpackage count in `SKILL.md`'s frontmatter `description`.
3. **Update cross-links:** Add/remove links in the `Related Packages` section of directly coupled packages (e.g. a new driver and its `docgen-*` backend).

---

## Quick Verification Checklist

- [ ] Every edited claim is verified against current source code.
- [ ] `packages/` directories and `references/packages/*.md` remain 1:1.
- [ ] All relative markdown links (`./...`, `../...`) resolve to existing files.
