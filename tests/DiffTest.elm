module DiffTest exposing (suite)

import Expect
import PiWebchat.Diff as Diff
import Test exposing (Test, describe, test)
import Test.Html.Query as Query
import Test.Html.Selector as Selector


suite : Test
suite =
    describe "Diff"
        [ test "classifies additions" <| \_ ->
            Diff.view "+added"
                |> Query.fromHtml
                |> Query.findAll [ Selector.class "line-add" ]
                |> Query.count (Expect.equal 1)
        , test "classifies deletions" <| \_ ->
            Diff.view "-removed"
                |> Query.fromHtml
                |> Query.findAll [ Selector.class "line-del" ]
                |> Query.count (Expect.equal 1)
        , test "classifies hunk headers" <| \_ ->
            Diff.view "@@ -1 +1 @@"
                |> Query.fromHtml
                |> Query.findAll [ Selector.class "line-hunk" ]
                |> Query.count (Expect.equal 1)
        , test "classifies context lines" <| \_ ->
            Diff.view " context"
                |> Query.fromHtml
                |> Query.findAll [ Selector.class "line-ctx" ]
                |> Query.count (Expect.equal 1)
        , test "preserves whitespace styling" <| \_ ->
            Diff.view "+  indented"
                |> Query.fromHtml
                |> Query.find [ Selector.class "line-add" ]
                |> Query.has [ Selector.style "white-space" "pre-wrap" ]
        , test "escapes diff text" <| \_ ->
            Diff.view "+<script>"
                |> Query.fromHtml
                |> Query.hasNot [ Selector.tag "script" ]
        , test "preserves diff text" <| \_ ->
            Diff.view "+<b>&"
                |> Query.fromHtml
                |> Query.has [ Selector.text "<b>&" ]
        , test "handles CRLF input" <| \_ ->
            Diff.view "+one\r\n-two"
                |> Query.fromHtml
                |> Query.has
                    [ Selector.class "line-add"
                    , Selector.class "line-del"
                    , Selector.text "+one"
                    , Selector.text "-two"
                    ]
        ]
