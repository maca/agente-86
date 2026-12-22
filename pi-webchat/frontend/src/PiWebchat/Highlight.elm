module PiWebchat.Highlight exposing
    ( block
    )

{-| Render source code with language-aware syntax highlighting.

# Render

@docs block

-}

import Html exposing (Html)
import PiWebchat.Internal.Highlight as Internal


{-| Highlight `code` using the language name or file extension `language`.
-}
block : String -> String -> Html msg
block language code =
    Internal.block language code
