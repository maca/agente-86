module PiWebchat.Internal.Diff exposing
    ( view
    )

{-| Unified diff rendering.

# Render

@docs view

-}

import Html exposing (Html)
import Html.Attributes as Attr


{-| Render unified diff text as escaped, whitespace-preserving lines.
-}
view : String -> Html msg
view input =
    Html.div
        [ Attr.class "diff"
        , Attr.style "white-space" "pre-wrap"
        ]
        (input
            |> String.replace "\r\n" "\n"
            |> String.lines
            |> List.map viewLine
        )


viewLine : String -> Html msg
viewLine line =
    Html.div
        [ Attr.class (lineClass line)
        , Attr.style "white-space" "pre-wrap"
        ]
        [ Html.text line ]


lineClass : String -> String
lineClass line =
    case String.uncons line of
        Just ( '+', _ ) ->
            "line-add"

        Just ( '-', _ ) ->
            "line-del"

        Just ( '@', rest ) ->
            case String.uncons rest of
                Just ( '@', _ ) ->
                    "line-hunk"

                _ ->
                    "line-ctx"

        _ ->
            "line-ctx"
