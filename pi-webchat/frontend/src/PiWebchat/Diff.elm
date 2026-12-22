module PiWebchat.Diff exposing
    ( view
    )

{-| Render unified diff text.

# Render

@docs view

-}

import Html exposing (Html)
import PiWebchat.Internal.Diff as Internal


{-| Convert unified diff text to escaped, classified lines.
-}
view : String -> Html msg
view input =
    Internal.view input
