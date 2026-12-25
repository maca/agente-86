module HighlightLanguageTest exposing (suite)

import Expect
import PiWebchat.Internal.Highlight as Highlight
import Test exposing (Test, describe, test)


suite : Test
suite =
    describe "language-aware highlighting"
        [ describe "language resolution" resolutionTests
        , describe "language lexers" languageTests
        , describe "multiline state" multilineTests
        , describe "code after a lookalike quote or heredoc" recoveryTests
        , describe "text preservation" preservationTests
        ]


resolutionTests : List Test
resolutionTests =
    [ test "resolves fence names, aliases, and file extensions" <|
        \_ ->
            [ ( "Elm", Just Highlight.Elm )
            , ( "language-nix", Just Highlight.Nix )
            , ( "golang", Just Highlight.Go )
            , ( "TSX", Just Highlight.TypeScript )
            , ( ".jsx", Just Highlight.JavaScript )
            , ( "py3", Just Highlight.Python )
            , ( "bash", Just Highlight.Shell )
            , ( "yml", Just Highlight.Yaml )
            , ( "postgres", Just Highlight.Sql )
            , ( "rs", Just Highlight.Rust )
            , ( "markdown", Just Highlight.MarkdownLanguage )
            ]
                |> List.map (Tuple.mapFirst Highlight.language)
                |> Expect.equal
                    [ ( Just Highlight.Elm, Just Highlight.Elm )
                    , ( Just Highlight.Nix, Just Highlight.Nix )
                    , ( Just Highlight.Go, Just Highlight.Go )
                    , ( Just Highlight.TypeScript, Just Highlight.TypeScript )
                    , ( Just Highlight.JavaScript, Just Highlight.JavaScript )
                    , ( Just Highlight.Python, Just Highlight.Python )
                    , ( Just Highlight.Shell, Just Highlight.Shell )
                    , ( Just Highlight.Yaml, Just Highlight.Yaml )
                    , ( Just Highlight.Sql, Just Highlight.Sql )
                    , ( Just Highlight.Rust, Just Highlight.Rust )
                    , ( Just Highlight.MarkdownLanguage, Just Highlight.MarkdownLanguage )
                    ]
    , test "resolves complete paths and leaves unknown languages plain" <|
        \_ ->
            [ Highlight.language "/src/client/view.tsx"
            , Highlight.language "flake.nix"
            , Highlight.language "scripts\\build.sh"
            , Highlight.language "mystery"
            , Highlight.language "file.unknown"
            ]
                |> Expect.equal
                    [ Just Highlight.TypeScript
                    , Just Highlight.Nix
                    , Just Highlight.Shell
                    , Nothing
                    , Nothing
                    ]
    ]


languageTests : List Test
languageTests =
    [ languageCase "Elm" Highlight.Elm "module Main exposing (main)\n\ntype alias Model = { count : Int }" Highlight.KeywordToken "module"
    , languageCase "Nix" Highlight.Nix "let value = 42; in inherit value;" Highlight.KeywordToken "inherit"
    , languageCase "Go" Highlight.Go "package main\n\nfunc main() { var count int = 42 }" Highlight.KeywordToken "func"
    , languageCase "TypeScript and JSX" Highlight.TypeScript "const view = <div className=\"x\">{value}</div>;" Highlight.KeywordToken "const"
    , languageCase "JavaScript" Highlight.JavaScript "export const answer = 42;" Highlight.KeywordToken "export"
    , languageCase "Python" Highlight.Python "def render(value: str) -> str:\n    return value" Highlight.KeywordToken "def"
    , languageCase "shell" Highlight.Shell "if true; then\n  echo ok\nfi" Highlight.KeywordToken "then"
    , languageCase "JSON" Highlight.Json "{\"enabled\": true, \"count\": 2}" Highlight.KeywordToken "true"
    , languageCase "YAML" Highlight.Yaml "enabled: true\ncount: 2" Highlight.KeywordToken "true"
    , languageCase "TOML" Highlight.Toml "enabled = true\ncount = 2" Highlight.KeywordToken "true"
    , languageCase "HTML" Highlight.HtmlLanguage "<div class=\"panel\">text</div>" Highlight.TypeToken "div"
    , languageCase "CSS" Highlight.Css ".panel { color: red; display: grid; }" Highlight.TypeToken "color"
    , languageCase "SQL" Highlight.Sql "SELECT name FROM users WHERE active = true;" Highlight.KeywordToken "SELECT"
    , languageCase "Rust" Highlight.Rust "fn main() { let value: u32 = 42; }" Highlight.KeywordToken "fn"
    , test "Markdown highlights code spans and comments without treating prose quotes as strings" <|
        \_ ->
            let
                tokens =
                    Highlight.tokenize Highlight.MarkdownLanguage "Say \"hello\" and use `code <x>`.\n<!-- note -->"
            in
            Expect.all
                [ \_ -> expectToken Highlight.StringToken "`code <x>`" tokens
                , \_ -> expectToken Highlight.CommentToken "<!-- note -->" tokens
                , \_ -> expectNoToken Highlight.StringToken "\"hello\"" tokens
                ]
                ()
    , test "keywords inside identifiers stay plain" <|
        \_ ->
            Highlight.tokenize Highlight.Python "definition returning classify iffy"
                |> List.filter (\token -> token.kind == Highlight.KeywordToken)
                |> Expect.equal []
    , test "JSON does not invent JavaScript comments" <|
        \_ ->
            Highlight.tokenize Highlight.Json "{\"x\": 1} // not a comment"
                |> List.filter (\token -> token.kind == Highlight.CommentToken)
                |> Expect.equal []
    ]


multilineTests : List Test
multilineTests =
    [ test "C-style block comments and escaped quotes span lines" <|
        \_ ->
            let
                source =
                    "const value = \"escaped \\\" quote\"; /* first\nsecond \" not a string\nthird */ const after = 1;"

                tokens =
                    Highlight.tokenize Highlight.JavaScript source
            in
            Expect.all
                [ \_ -> expectToken Highlight.StringToken "\"escaped \\\" quote\"" tokens
                , \_ -> expectToken Highlight.CommentToken "second \" not a string" tokens
                , \_ -> expectToken Highlight.KeywordToken "const" tokens
                , \_ -> Expect.equal source (Highlight.tokenText tokens)
                ]
                ()
    , test "Nix indented strings retain quotes and escaped interpolation" <|
        \_ ->
            let
                source =
                    "''\n  literal ' and \" quotes\n  ''${notInterpolation}\n  ${value}\n''"

                tokens =
                    Highlight.tokenize Highlight.Nix source
            in
            Expect.all
                [ \_ ->
                    tokens
                        |> List.filter (\token -> token.kind /= Highlight.PlainText)
                        |> List.map .kind
                        |> List.all ((==) Highlight.StringToken)
                        |> Expect.equal True
                , \_ -> Expect.equal source (Highlight.tokenText tokens)
                ]
                ()
    , test "JavaScript templates and regexes respect escapes and character classes" <|
        \_ ->
            let
                source =
                    "const text = `first \\` tick\n${value}`; const pattern = /a\\/b[c/]+/gi; const ratio = total / count;"

                tokens =
                    Highlight.tokenize Highlight.JavaScript source
            in
            Expect.all
                [ \_ -> expectToken Highlight.StringToken "first \\` tick" tokens
                , \_ -> expectToken Highlight.StringToken "${value}" tokens
                , \_ -> expectToken Highlight.StringToken "/a\\/b[c/]+/gi" tokens
                , \_ -> expectNoToken Highlight.StringToken "/ count" tokens
                , \_ -> Expect.equal source (Highlight.tokenText tokens)
                ]
                ()
    , test "JSX closing tags are not regex literals" <|
        \_ ->
            let
                source =
                    "const view = <div className=\"x\">{value}</div>;"

                tokens =
                    Highlight.tokenize Highlight.TypeScript source
            in
            Expect.all
                [ \_ -> expectNoToken Highlight.StringToken "/div>" tokens
                , \_ -> Expect.equal source (Highlight.tokenText tokens)
                ]
                ()
    , test "Python triple strings and prefixes do not end at interior quotes or comments" <|
        \_ ->
            let
                source =
                    "def f():\n    return rf\"\"\"raw \" quote\n# still a string\n{value}\"\"\"  # real comment"

                tokens =
                    Highlight.tokenize Highlight.Python source
            in
            Expect.all
                [ \_ -> expectToken Highlight.StringToken "# still a string" tokens
                , \_ -> expectToken Highlight.StringToken "{value}" tokens
                , \_ -> expectToken Highlight.CommentToken "# real comment" tokens
                , \_ -> Expect.equal source (Highlight.tokenText tokens)
                ]
                ()
    , test "shell heredocs protect hash lines and hash needs a comment boundary" <|
        \_ ->
            let
                source =
                    "cat <<'EOF'\n# not a comment\n$HOME\nEOF\nprintf foo#bar # real comment"

                tokens =
                    Highlight.tokenize Highlight.Shell source
            in
            Expect.all
                [ \_ -> expectToken Highlight.StringToken "# not a comment" tokens
                , \_ -> expectNoToken Highlight.CommentToken "# not a comment" tokens
                , \_ -> expectToken Highlight.CommentToken "# real comment" tokens
                , \_ -> expectNoToken Highlight.CommentToken "foo#bar" tokens
                , \_ -> Expect.equal source (Highlight.tokenText tokens)
                ]
                ()
    , test "YAML doubles single quotes and only starts comments at boundaries" <|
        \_ ->
            let
                source =
                    "name: 'it''s # text'\nvalue: foo#bar # note"

                tokens =
                    Highlight.tokenize Highlight.Yaml source
            in
            Expect.all
                [ \_ -> expectToken Highlight.StringToken "'it''s # text'" tokens
                , \_ -> expectToken Highlight.CommentToken "# note" tokens
                , \_ -> expectNoToken Highlight.CommentToken "foo#bar" tokens
                ]
                ()
    , test "TOML multiline basic strings protect hashes" <|
        \_ ->
            let
                source =
                    "value = \"\"\"first\n# string\n\"\"\" # comment"

                tokens =
                    Highlight.tokenize Highlight.Toml source
            in
            Expect.all
                [ \_ -> expectToken Highlight.StringToken "# string" tokens
                , \_ -> expectToken Highlight.CommentToken "# comment" tokens
                , \_ -> Expect.equal source (Highlight.tokenText tokens)
                ]
                ()
    , test "Rust raw strings and lifetimes use different lexical rules" <|
        \_ ->
            let
                source =
                    "fn f<'a>(value: &'a str) { let raw = r#\"first \" quote\n# still raw\"#; let char = 'x'; let bytes = b\"bytes\"; }"

                tokens =
                    Highlight.tokenize Highlight.Rust source
            in
            Expect.all
                [ \_ -> expectToken Highlight.StringToken "# still raw" tokens
                , \_ -> expectToken Highlight.StringToken "'x'" tokens
                , \_ -> expectToken Highlight.StringToken "b\"bytes\"" tokens
                , \_ -> expectNoToken Highlight.StringToken "'a" tokens
                , \_ -> Expect.equal source (Highlight.tokenText tokens)
                ]
                ()
    , test "Elm nested block comments remain comments after inner close" <|
        \_ ->
            let
                tokens =
                    Highlight.tokenize Highlight.Elm "{- outer {- inner -} still outer -} module Main exposing (main)"
            in
            Expect.all
                [ \_ -> expectToken Highlight.CommentToken "still outer" tokens
                , \_ -> expectToken Highlight.KeywordToken "module" tokens
                ]
                ()
    , test "deeply nested Elm comments preserve text without rebuilding suffixes" <|
        \_ ->
            let
                source =
                    String.repeat 500 "{-" ++ "value" ++ String.repeat 500 "-}"

                tokens =
                    Highlight.tokenize Highlight.Elm source
            in
            Expect.all
                [ \_ -> Expect.equal [ Highlight.CommentToken ] (List.map .kind tokens)
                , \_ -> Expect.equal source (Highlight.tokenText tokens)
                ]
                ()
    , test "SQL strings double quotes and block comments span lines" <|
        \_ ->
            let
                source =
                    "SELECT 'it''s -- text', 42 /* first\nsecond */ -- note"

                tokens =
                    Highlight.tokenize Highlight.Sql source
            in
            Expect.all
                [ \_ -> expectToken Highlight.StringToken "'it''s -- text'" tokens
                , \_ -> expectToken Highlight.CommentToken "second */" tokens
                , \_ -> expectToken Highlight.CommentToken "-- note" tokens
                ]
                ()
    ]


preservationTests : List Test
preservationTests =
    [ test "concatenated tokens equal representative input in every required language" <|
        \_ ->
            let
                samples =
                    [ ( Highlight.Elm, "module A exposing (..)\n{- c -}\nx = \"s\"" )
                    , ( Highlight.Nix, "{ x }: ''\n${x}\n''\n" )
                    , ( Highlight.Go, "package p\nvar s = `raw\ntext`\n" )
                    , ( Highlight.TypeScript, "const x = <div>{`/x/${1}`}</div>" )
                    , ( Highlight.JavaScript, "let r = /[/]+/g;\n" )
                    , ( Highlight.Python, "x = '''a\nb'''\n" )
                    , ( Highlight.Shell, "cat <<EOF\nhello\nEOF\n" )
                    , ( Highlight.Json, "{\"x\": [1, true, null]}\n" )
                    , ( Highlight.Yaml, "x: 'a''b'\n" )
                    , ( Highlight.Toml, "x = '''a\nb'''\n" )
                    , ( Highlight.HtmlLanguage, "<div title=\"x\">&amp;</div>\n" )
                    , ( Highlight.Css, "/* c */\nx { content: \";\"; }\n" )
                    , ( Highlight.Sql, "SELECT 'x' /* c */;\n" )
                    , ( Highlight.Rust, "let x = r#\"a\nb\"#;\n" )
                    , ( Highlight.MarkdownLanguage, "# Title\n\n`code`\n" )
                    ]
            in
            samples
                |> List.map (\( lang, source ) -> ( source, Highlight.tokenize lang source |> Highlight.tokenText ))
                |> Expect.equal (samples |> List.map (\( _, source ) -> ( source, source )))
    , test "blocks over 200 KB use one plain token" <|
        \_ ->
            let
                source =
                    String.repeat Highlight.maxPlainSize "x" ++ "const x = 1;"

                tokens =
                    Highlight.tokenize Highlight.JavaScript source
            in
            Expect.all
                [ \_ -> Expect.equal 1 (List.length tokens)
                , \_ -> Expect.equal [ Highlight.PlainText ] (List.map .kind tokens)
                , \_ -> Expect.equal source (Highlight.tokenText tokens)
                ]
                ()
    ]


languageCase : String -> Highlight.Language -> String -> Highlight.TokenKind -> String -> Test
languageCase name lang source kind expected =
    test name <|
        \_ ->
            expectToken kind expected (Highlight.tokenize lang source)


expectToken : Highlight.TokenKind -> String -> List Highlight.Token -> Expect.Expectation
expectToken kind expected tokens =
    if List.any (\token -> token.kind == kind && String.contains expected token.text) tokens then
        Expect.pass

    else
        tokens
            |> List.map (\token -> ( token.kind, token.text ))
            |> Expect.equal []


expectNoToken : Highlight.TokenKind -> String -> List Highlight.Token -> Expect.Expectation
expectNoToken kind unexpected tokens =
    if List.any (\token -> token.kind == kind && String.contains unexpected token.text) tokens then
        tokens
            |> List.map (\token -> ( token.kind, token.text ))
            |> Expect.equal []

    else
        Expect.pass


recoveryTests : List Test
recoveryTests =
    [ ( "shell escaped quote", Highlight.Shell, "echo it\\'s\nif true" )
    , ( "shell quote spliced into a string", Highlight.Shell, "echo 'it'\\''s'\nif true" )
    , ( "shell here-string", Highlight.Shell, "cat <<<word\nif true" )
    , ( "shell shift", Highlight.Shell, "x=$((1 << 2))\nif true" )
    , ( "yaml apostrophe in prose", Highlight.Yaml, "name: it's\nif: true" )
    , ( "nix escaped newline in an indented string", Highlight.Nix, "x = ''a''\\nb''; y = if" )
    ]
        |> List.map
            (\( name, lang, source ) ->
                test name <|
                    \_ ->
                        Highlight.tokenize lang source
                            |> Expect.all
                                [ List.filter (\token -> token.kind == Highlight.KeywordToken)
                                    >> List.isEmpty
                                    >> Expect.equal False
                                , Highlight.tokenText >> Expect.equal source
                                ]
            )
        |> (::)
            (test "html prose apostrophe is not a string" <|
                \_ ->
                    expectNoToken Highlight.StringToken "t stop" (Highlight.tokenize Highlight.HtmlLanguage "<p>don't stop</p>")
            )
        |> (::)
            (test "a very long run of one character does not overflow the stack" <|
                \_ ->
                    let
                        source =
                            String.repeat 100000 "`"
                    in
                    Highlight.tokenize Highlight.MarkdownLanguage source
                        |> Highlight.tokenText
                        |> String.length
                        |> Expect.equal 100000
            )
        |> (::)
            (test "a very long line of many tokens does not overflow the stack" <|
                \_ ->
                    let
                        source =
                            String.repeat 10000 "a=b(c,\"d\");"
                    in
                    Highlight.tokenize Highlight.JavaScript source
                        |> Highlight.tokenText
                        |> Expect.equal source
            )
