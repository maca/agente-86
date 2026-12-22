module PiWebchat.Markdown exposing
    ( toHtml
    )

{-| Render Markdown as safe HTML.

# Render

@docs toHtml

-}

import Html exposing (Html)
import PiWebchat.Internal.Markdown as Internal


{-| Convert Markdown to HTML, including fenced-code highlighting and safe links.
-}
toHtml : String -> Html msg
toHtml input =
    Internal.toHtml input
