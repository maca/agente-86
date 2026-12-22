# Style

The reference is maca/form-toolkit; the rules below are the parts of it that
apply to an Elm application.

## Modules

- Every module opens with a doc comment listing its public API in `@docs`
  groups, e.g.

  ```elm
  module PiWebchat.Session exposing
      ( Session
      , fromSnapshot, apply
      , id, meta, messages
      )

  {-| Session state reduced from wire events.

  # Build

  @docs Session, fromSnapshot, apply

  # Read

  @docs id, meta, messages

  -}
  ```

- Exposing lists are explicit and grouped; never `exposing (..)`.
- Public modules keep a small surface. Anything an outside caller cannot
  reasonably need lives in `PiWebchat.Internal.<Name>` (or a tail module of the
  same area). Public modules re-export only the types and functions needed.
- Opaque types are wrapped when the internals would otherwise leak:
  `type Session = Session Internal.Session`.
- One module per concern; no catch-all "Utils" module. Small helpers stay in
  the module that uses them.

## Code

- Every top-level value has a type annotation.
- Functions have a doc comment (`{-| -}`) when exposed; one line is enough.
- Prefer `case` over chained ifs, `List.foldl`/`List.map` over manual recursion
  when it is clearer; avoid over-abstracting.
- `let` bindings only when used more than once or when a name makes the code
  clearer; no dummy `let`.
- No `Debug.*`, no `Todo`, no unused imports/vars.
- Formatting: whatever `elm-format` produces; pipelines broken at `|>`.
- Custom type constructors are named for their meaning, not their shape
  (`Idle`, `Running`, not `StatusA`).
- Accessors are named by what they return (`meta`, `messages`, `tools`).

## Tests

- One module per area: `module SessionTest exposing (suite)`.
- `suite : Test suite = describe "Session" [ ... ]`; each group a named
  `let`/top-level value, `test "does x" <| \_ -> ...`.
- Tests build inputs through small helpers or a `tests/Support/*.elm` module,
  never by repeating five-case fixtures inline.
- Test behaviour at the public API, not internals.

## Backend (TypeScript)

- Node standard library only; no dependencies.
- Small exported functions with explicit types; side effects at the edges
  (CLI entry, socket setup), pure logic in named helpers.
- Async everywhere in the extension; no sync fs/child process calls in paths
  that run during a pi turn.
