module HighlightTest exposing (suite)

import Expect
import PiWebchat.Highlight as Highlight
import Test exposing (Test, describe, test)
import Test.Html.Query as Query
import Test.Html.Selector as Selector


suite : Test
suite =
    describe "Highlight"
        [ test "wraps source in pre and code" <| \_ ->
            Highlight.block "js" "const x = 1;"
                |> Query.fromHtml
                |> Query.has [ Selector.tag "pre", Selector.tag "code" ]
        , test "marks JavaScript keywords" <| \_ ->
            Highlight.block "js" "const x = 1;"
                |> Query.fromHtml
                |> Query.findAll [ Selector.tag "span", Selector.class "hk" ]
                |> Query.count (Expect.equal 1)
        , test "marks strings" <| \_ ->
            Highlight.block "js" "const x = \"hello\"; const n = 42;"
                |> Query.fromHtml
                |> Query.findAll [ Selector.tag "span", Selector.class "hs" ]
                |> Query.count (Expect.equal 1)
        , test "marks numbers" <| \_ ->
            Highlight.block "js" "const x = \"hello\"; const n = 42;"
                |> Query.fromHtml
                |> Query.findAll [ Selector.tag "span", Selector.class "hn" ]
                |> Query.count (Expect.equal 1)
        , test "marks line comments" <| \_ ->
            Highlight.block "js" "const x = 1; // note"
                |> Query.fromHtml
                |> Query.findAll [ Selector.tag "span", Selector.class "hc" ]
                |> Query.count (Expect.equal 1)
        , test "marks block comments" <| \_ ->
            Highlight.block "c" "/* note */ int x;"
                |> Query.fromHtml
                |> Query.findAll [ Selector.tag "span", Selector.class "hc" ]
                |> Query.count (Expect.equal 1)
        , test "marks hash comments in shell" <| \_ ->
            Highlight.block "bash" "echo hi # note"
                |> Query.fromHtml
                |> Query.findAll [ Selector.tag "span", Selector.class "hc" ]
                |> Query.count (Expect.equal 1)
        , test "marks SQL comments" <| \_ ->
            Highlight.block "sql" "select 1 -- note"
                |> Query.fromHtml
                |> Query.findAll [ Selector.tag "span", Selector.class "hc" ]
                |> Query.count (Expect.equal 1)
        , test "marks Haskell comments" <| \_ ->
            Highlight.block "haskell" "{- note -} x"
                |> Query.fromHtml
                |> Query.findAll [ Selector.tag "span", Selector.class "hc" ]
                |> Query.count (Expect.equal 1)
        , test "marks type names" <| \_ ->
            Highlight.block "c" "int x;"
                |> Query.fromHtml
                |> Query.findAll [ Selector.tag "span", Selector.class "ht" ]
                |> Query.count (Expect.equal 1)
        , test "accepts extension aliases" <| \_ ->
            Highlight.block ".TS" "let x = true;"
                |> Query.fromHtml
                |> Query.findAll [ Selector.tag "span", Selector.class "hk" ]
                |> Query.count (Expect.equal 2)
        , test "leaves unknown languages plain" <| \_ ->
            Highlight.block "unknown" "<b>&"
                |> Query.fromHtml
                |> Query.hasNot [ Selector.tag "span" ]
        , test "escapes source text" <| \_ ->
            Highlight.block "js" "const x = \"<img>\";"
                |> Query.fromHtml
                |> Query.hasNot [ Selector.tag "img" ]
        , test "preserves source text" <| \_ ->
            Highlight.block "js" "const x = \"<img>&\";"
                |> Query.fromHtml
                |> Query.has [ Selector.text "<img>&" ]
        ]
