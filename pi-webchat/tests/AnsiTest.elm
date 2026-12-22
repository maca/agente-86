module AnsiTest exposing (suite)

import Expect
import PiWebchat.Ansi as Ansi
import Test exposing (Test, describe, test)
import Test.Html.Query as Query
import Test.Html.Selector as Selector


suite : Test
suite =
    describe "Ansi"
        [ test "wraps output in an ansi pre block" <| \_ ->
            Ansi.toHtml "plain"
                |> Query.fromHtml
                |> Query.has [ Selector.tag "pre", Selector.class "ansi", Selector.text "plain" ]
        , test "applies bold italic underline and foreground styles" <| \_ ->
            Ansi.toHtml "\u{001B}[1;3;4;31mX"
                |> Query.fromHtml
                |> Query.find [ Selector.tag "span" ]
                |> Query.has
                    [ Selector.style "font-weight" "bold"
                    , Selector.style "font-style" "italic"
                    , Selector.style "text-decoration" "underline"
                    , Selector.style "color" "var(--ansi-1, rgb(205, 0, 0))"
                    ]
        , test "applies dim and background styles" <| \_ ->
            Ansi.toHtml "\u{001B}[2;44mX"
                |> Query.fromHtml
                |> Query.find [ Selector.tag "span" ]
                |> Query.has
                    [ Selector.style "opacity" "0.5"
                    , Selector.style "background-color" "var(--ansi-4, rgb(0, 0, 238))"
                    ]
        , test "supports bright foreground colors" <| \_ ->
            Ansi.toHtml "\u{001B}[91mX"
                |> Query.fromHtml
                |> Query.find [ Selector.tag "span" ]
                |> Query.has [ Selector.style "color" "var(--ansi-9, rgb(255, 0, 0))" ]
        , test "supports 256-color foregrounds" <| \_ ->
            Ansi.toHtml "\u{001B}[38;5;196mX"
                |> Query.fromHtml
                |> Query.find [ Selector.tag "span" ]
                |> Query.has [ Selector.style "color" "rgb(255, 0, 0)" ]
        , test "supports truecolor foregrounds" <| \_ ->
            Ansi.toHtml "\u{001B}[38;2;10;20;30mX"
                |> Query.fromHtml
                |> Query.find [ Selector.tag "span" ]
                |> Query.has [ Selector.style "color" "rgb(10, 20, 30)" ]
        , test "supports truecolor backgrounds" <| \_ ->
            Ansi.toHtml "\u{001B}[48;2;1;2;3mX"
                |> Query.fromHtml
                |> Query.find [ Selector.tag "span" ]
                |> Query.has [ Selector.style "background-color" "rgb(1, 2, 3)" ]
        , test "resets styles" <| \_ ->
            Ansi.toHtml "\u{001B}[31mred\u{001B}[0m plain"
                |> Query.fromHtml
                |> Query.findAll [ Selector.tag "span" ]
                |> Query.count (Expect.equal 1)
        , test "strips CSI and OSC sequences" <| \_ ->
            Ansi.toHtml "a\u{001B}[2Jb\u{001B}]0;title\u{0007}c"
                |> Query.fromHtml
                |> Query.has [ Selector.tag "pre", Selector.text "abc" ]
        , test "drops carriage returns in CRLF" <| \_ ->
            Ansi.toHtml "a\r\nb"
                |> Query.fromHtml
                |> Query.has [ Selector.tag "pre", Selector.exactText "a\nb" ]
        , test "escapes terminal text" <| \_ ->
            Ansi.toHtml "<script>&"
                |> Query.fromHtml
                |> Query.hasNot [ Selector.tag "script" ]
        ]
