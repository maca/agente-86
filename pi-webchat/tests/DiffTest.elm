module DiffTest exposing (suite)

import Expect
import Html.Attributes as Attr
import PiWebchat.Diff as Diff
import PiWebchat.Internal.Diff as Internal
import PiWebchat.Internal.Highlight as Highlight
import Test exposing (Test, describe, test)
import Test.Html.Query as Query
import Test.Html.Selector as Selector


suite : Test
suite =
    describe "Diff"
        [ describe "line rendering" renderingTests
        , describe "parsing" parsingTests
        , describe "lexical streams" streamTests
        , describe "numbered diffs from pi's edit tool" numberedTests
        ]


renderingTests : List Test
renderingTests =
    [ test "classifies additions" <|
        \_ ->
            Diff.view "+added"
                |> Query.fromHtml
                |> Query.findAll [ Selector.class "line-add" ]
                |> Query.count (Expect.equal 1)
    , test "classifies deletions" <|
        \_ ->
            Diff.view "-removed"
                |> Query.fromHtml
                |> Query.findAll [ Selector.class "line-del" ]
                |> Query.count (Expect.equal 1)
    , test "classifies hunk headers" <|
        \_ ->
            Diff.view "@@ -1 +1 @@"
                |> Query.fromHtml
                |> Query.findAll [ Selector.class "line-hunk" ]
                |> Query.count (Expect.equal 1)
    , test "classifies context lines" <|
        \_ ->
            Diff.view " context"
                |> Query.fromHtml
                |> Query.findAll [ Selector.class "line-ctx" ]
                |> Query.count (Expect.equal 1)
    , test "uses nonwrapping preformatted lines for horizontal scrolling" <|
        \_ ->
            Diff.view "+  indented"
                |> Query.fromHtml
                |> Query.find [ Selector.class "line-add" ]
                |> Query.has [ Selector.style "white-space" "pre" ]
    , test "keeps each marker inline with its source for copying" <|
        \_ ->
            Diff.view "+added"
                |> Query.fromHtml
                |> Query.find [ Selector.class "line-add" ]
                |> Query.find [ Selector.tag "code" ]
                |> Query.has [ Selector.class "diff-sign", Selector.text "+", Selector.text "added" ]
    , test "escapes diff text" <|
        \_ ->
            Diff.view "+<script>"
                |> Query.fromHtml
                |> Query.hasNot [ Selector.tag "script" ]
    , test "preserves diff text" <|
        \_ ->
            Diff.view "+<b>&"
                |> Query.fromHtml
                |> Query.find [ Selector.class "line-add" ]
                |> Query.has [ Selector.text "+", Selector.text "<b>&" ]
    , test "handles CRLF input" <|
        \_ ->
            Diff.view "+one\u{000D}\n-two"
                |> Query.fromHtml
                |> Expect.all
                    [ Query.find [ Selector.class "line-add" ] >> Query.has [ Selector.text "+", Selector.text "one" ]
                    , Query.find [ Selector.class "line-del" ] >> Query.has [ Selector.text "-", Selector.text "two" ]
                    ]
    , test "keeps hunk and file headers distinct" <|
        \_ ->
            Diff.view "diff --git a/x.py b/x.py\n--- a/x.py\n+++ b/x.py\n@@ -1 +1 @@\n\\ No newline at end of file"
                |> Query.fromHtml
                |> Expect.all
                    [ Query.findAll [ Selector.class "line-file" ] >> Query.count (Expect.equal 3)
                    , Query.findAll [ Selector.class "line-hunk" ] >> Query.count (Expect.equal 1)
                    , Query.findAll [ Selector.class "line-meta" ] >> Query.count (Expect.equal 1)
                    ]
    , test "old and new fallback sides highlight code without copyable markers" <|
        \_ ->
            Diff.side Diff.Old "python" "def f():\n    return 1"
                |> Query.fromHtml
                |> Expect.all
                    [ Query.findAll [ Selector.class "line-del" ] >> Query.count (Expect.equal 2)
                    , Query.findAll [ Selector.class "diff-sign" ] >> Query.each (Query.hasNot [ Selector.text "+", Selector.text "-" ])
                    , Query.findAll [ Selector.class "diff-content" ] >> Query.index 0 >> Query.has [ Selector.class "hk", Selector.text "def" ]
                    , Query.findAll [ Selector.class "diff-content" ] >> Query.index 1 >> Query.has [ Selector.text "    ", Selector.text "return", Selector.text "1" ]
                    ]
    ]


parsingTests : List Test
parsingTests =
    [ test "takes language from diff headers" <|
        \_ ->
            Internal.parse Nothing "diff --git a/src/view.elm b/src/view.elm\n@@ -1 +1 @@\n+module View exposing (view)"
                |> List.filter (\line -> line.kind == Internal.Addition)
                |> List.map .language
                |> Expect.equal [ Just Highlight.Elm ]
    , test "uses old and new file headers and falls back to the tool path" <|
        \_ ->
            Expect.all
                [ \_ ->
                    Internal.parse Nothing "--- a/input.nix\n+++ b/input.nix\n+let"
                        |> List.filter (\line -> line.kind == Internal.Addition)
                        |> List.map .language
                        |> Expect.equal [ Just Highlight.Nix ]
                , \_ ->
                    Internal.parse (Just "src/server.go") "+package main"
                        |> List.map .language
                        |> Expect.equal [ Just Highlight.Go ]
                ]
                ()
    , test "recognizes a hunk starting mid-file" <|
        \_ ->
            Internal.parse Nothing "diff --git a/x.ts b/x.ts\n@@ -120,4 +120,4 @@ function existing()\n+const value = 1;"
                |> List.filter (\line -> line.kind == Internal.Addition)
                |> List.map .language
                |> Expect.equal [ Just Highlight.TypeScript ]
    , test "marks no-newline notices as metadata" <|
        \_ ->
            Internal.parse Nothing "@@ -1 +1 @@\n-old\n\\ No newline at end of file\n+new\n\\ No newline at end of file"
                |> List.map .kind
                |> Expect.equal [ Internal.HunkHeader, Internal.Deletion, Internal.Meta, Internal.Addition, Internal.Meta ]
    , test "content lines beginning with double markers stay code inside a hunk" <|
        \_ ->
            Internal.parse Nothing "diff --git a/x.md b/x.md\n@@ -1 +1 @@\n--- old heading\n+++ new heading"
                |> List.map .kind
                |> Expect.equal [ Internal.FileHeader, Internal.HunkHeader, Internal.Deletion, Internal.Addition ]
    , test "rename headers supply the new extension" <|
        \_ ->
            Internal.parse Nothing "diff --git a/old.txt b/new.rs\nsimilarity index 80%\nrename from old.txt\nrename to new.rs"
                |> List.map .language
                |> Expect.equal [ Just Highlight.Rust, Just Highlight.Rust, Just Highlight.Rust, Just Highlight.Rust ]
    , test "multi-file diffs switch language at each file header" <|
        \_ ->
            Internal.parse Nothing "diff --git a/a.elm b/a.elm\n@@ -1 +1 @@\n+module A\n@@ -2 +2 @@\ndiff --git a/b.go b/b.go\n@@ -1 +1 @@\n+package b"
                |> List.filter (\line -> line.kind == Internal.Addition)
                |> List.map .language
                |> Expect.equal [ Just Highlight.Elm, Just Highlight.Go ]
    , test "parsing preserves every original line" <|
        \_ ->
            let
                source =
                    "diff --git a/a.py b/a.py\u{000D}\n--- a/a.py\u{000D}\n+++ b/a.py\u{000D}\n@@ -1 +1 @@\u{000D}\n-x = 1\u{000D}\n\\ No newline at end of file\u{000D}\n+x = 2\u{000D}\n"
            in
            Internal.parse Nothing source
                |> List.map .text
                |> String.join "\n"
                |> Expect.equal (String.replace "\u{000D}\n" "\n" source)
    ]


streamTests : List Test
streamTests =
    [ test "a multiline template continues on the next added line" <|
        \_ ->
            Diff.view "diff --git a/x.js b/x.js\n@@ -10 +10 @@\n+const text = `first\n+second`;"
                |> Query.fromHtml
                |> Query.findAll [ Selector.class "line-add" ]
                |> Query.index 1
                |> Query.has [ Selector.class "hs", Selector.text "second`" ]
    , test "an unclosed removed comment does not swallow an added line" <|
        \_ ->
            Diff.view "diff --git a/x.js b/x.js\n@@ -1 +1 @@\n-/* removed comment\n+const added = 1;"
                |> Query.fromHtml
                |> Query.find [ Selector.class "line-add" ]
                |> Query.has [ Selector.class "hk", Selector.text "const" ]
    , test "an added template does not swallow a removed line" <|
        \_ ->
            Diff.view "diff --git a/x.js b/x.js\n@@ -1,2 +1,2 @@\n+const text = `open\n-const removed = 1;"
                |> Query.fromHtml
                |> Query.find [ Selector.class "line-del" ]
                |> Query.has [ Selector.class "hk", Selector.text "const" ]
    , test "a new hunk resets both lexical states" <|
        \_ ->
            Diff.view "diff --git a/x.js b/x.js\n@@ -1 +1 @@\n+const text = `open\n@@ -20 +20 @@\n+const after = 1;"
                |> Query.fromHtml
                |> Query.findAll [ Selector.class "line-add" ]
                |> Query.index 1
                |> Query.has [ Selector.class "hk", Selector.text "const" ]
    , test "language is exposed on highlighted rows" <|
        \_ ->
            Diff.viewFor (Just "x.py") "+def f():"
                |> Query.fromHtml
                |> Query.find [ Selector.class "line-add" ]
                |> Query.has [ Selector.attribute (Attr.attribute "data-language" "python") ]
    ]


numberedTests : List Test
numberedTests =
    [ test "line numbers are split from the code" <|
        \_ ->
            Internal.parse (Just "x.py") "     ...\n   9 a = 1\n- 10 b = 2\n+ 10     b = 3\n+ 11 "
                |> List.map (\line -> ( line.kind, line.number, line.text ))
                |> Expect.equal
                    [ ( Internal.Gap, "", "     ..." )
                    , ( Internal.Context, "  9 ", " a = 1" )
                    , ( Internal.Deletion, " 10 ", "-b = 2" )
                    , ( Internal.Addition, " 10 ", "+    b = 3" )
                    , ( Internal.Addition, " 11 ", "+" )
                    ]
    , test "a comment after a line number is highlighted, the number is not" <|
        \_ ->
            Diff.viewFor (Just "x.sh") "+81 # note"
                |> Query.fromHtml
                |> Expect.all
                    [ Query.find [ Selector.class "hc" ] >> Query.has [ Selector.text "# note" ]
                    , Query.findAll [ Selector.class "hn" ] >> Query.count (Expect.equal 0)
                    ]
    , test "a gap resets multiline state" <|
        \_ ->
            Diff.viewFor (Just "x.js") " 1 const a = `open\n   ...\n 9 const b = 1"
                |> Query.fromHtml
                |> Query.findAll [ Selector.class "line-ctx" ]
                |> Query.index 1
                |> Query.has [ Selector.class "hk", Selector.text "const" ]
    , test "a unified diff whose code starts with digits is not numbered" <|
        \_ ->
            Internal.parse Nothing "@@ -1 +1 @@\n+10 apples"
                |> List.map .number
                |> Expect.equal [ "", "" ]
    ]
