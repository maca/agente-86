module PiWebchat.Markdown exposing
    ( toHtml, toSharedHtml
    )

{-| Render Markdown as safe HTML.

# Render

@docs toHtml, toSharedHtml

-}

import Html exposing (Html)
import PiWebchat.Internal.Markdown as Internal


{-| Convert Markdown to HTML, including fenced-code highlighting and safe links.
-}
toHtml : String -> Html msg
toHtml input =
    Internal.toHtml input


{-| Convert an untrusted shared document without raw HTML, remote images, or
unsafe link destinations.
-}
toSharedHtml : String -> Html msg
toSharedHtml input =
    Internal.toSharedHtml input
