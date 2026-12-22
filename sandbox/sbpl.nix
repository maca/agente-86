# Nix DSL for macOS Seatbelt Profile Language (SBPL / sandbox-exec profiles).
#
# Rules are Nix lists that mirror SBPL S-expressions:
#   string atom  → rendered as-is
#   nested list  → rendered as (elem0 elem1 …)
#
# Shell variable references like "$PROJECT_DIR" in string atoms pass through
# unchanged and are expanded by the shell heredoc at sandbox launch time —
# they are NOT Nix interpolations.
#
# Usage:
#   let sbpl = import ./sbpl.nix { inherit lib; };
#       inherit (sbpl) render allow deny subpath literal …;
#   in render [ version1 denyDefault (allow [ "process-fork" ] []) … ]
{ lib }:

let
  # Render one SBPL node recursively: string → atom, list → (a b c …)
  node = x:
    if builtins.isString x then x
    else if builtins.isList x then
      "(${lib.concatMapStringsSep " " node x})"
    else throw "sbpl.node: unexpected type '${builtins.typeOf x}'";

  q  = s: ''"${s}"'';    # quoted string  → "foo"
  rx = s: ''#"${s}"'';   # regex literal  → #"foo"

in rec {

  # Render a list of top-level rules to a SBPL string, one rule per line.
  # Rules that contain list-typed elements (filter predicates) have those
  # filters placed on separate indented lines for readability.
  render = rules:
    lib.concatMapStringsSep "\n"
      (rule:
        let
          strs    = lib.filter builtins.isString rule;
          filters = lib.filter builtins.isList  rule;
          head    = lib.concatStringsSep " " (map node strs);
        in
        if filters == [] then
          "(${head})"
        else
          "(${head}\n${
            lib.concatMapStringsSep "\n" (f: "  ${node f}") filters
          })")
      rules;

  # ── Qualifiers (SBPL filter predicates) ──────────────────────────────────
  subpath          = p: [ "subpath"             (q p) ];
  literal          = p: [ "literal"             (q p) ];
  regex            = p: [ "regex"               (rx p) ];
  iokitUserClientClass      = c: [ "iokit-user-client-class"       (q c)  ];
  iokitUserClientClassRegex = r: [ "iokit-user-client-class-regex" (rx r) ];
  globalName       = n: [ "global-name"         (q n) ];
  globalNamePrefix = p: [ "global-name-prefix"  (q p) ];
  pathLiteral      = p: [ "path-literal"        (q p) ];
  pathPrefix       = p: [ "path-prefix"         (q p) ];
  sysctlName       = n: [ "sysctl-name"         (q n) ];
  sysctlNameRegex  = r: [ "sysctl-name-regex"   (rx r) ];

  # (remote unix-socket)  /  (remote unix-socket (path-literal "…"))
  remoteUnixSocket   = [ "remote" "unix-socket" ];
  remoteUnixSocketAt = p: [ "remote" "unix-socket" (pathLiteral p) ];
  remoteUnixSocketPrefix = p: [ "remote" "unix-socket" (pathPrefix p) ];

  # ── Rule builders ─────────────────────────────────────────────────────────
  # ops     :: [string] — operation names,     e.g. [ "file-read*" "file-write*" ]
  # filters :: [list]   — qualifier predicates, e.g. [ (subpath "/nix") ]
  allow = ops: filters: [ "allow" ] ++ ops ++ filters;
  deny  = ops: filters: [ "deny"  ] ++ ops ++ filters;

  # ── Common top-level directives ───────────────────────────────────────────
  version1     = [ "version" "1"       ];
  denyDefault  = [ "deny"    "default" ];
  allowDefault = [ "allow"   "default" ];
}
