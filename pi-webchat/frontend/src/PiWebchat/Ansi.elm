module PiWebchat.Ansi exposing
    ( toHtml
    )

{-| Render ANSI-styled terminal output.

# Render

@docs toHtml

-}

import Html exposing (Html)
import PiWebchat.Internal.Ansi as Internal


{-| Convert ANSI SGR sequences to escaped, styled HTML.
-}
toHtml : String -> Html msg
toHtml input =
    Internal.toHtml input
