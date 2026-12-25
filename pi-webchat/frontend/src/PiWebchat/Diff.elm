module PiWebchat.Diff exposing (view, viewFor, side, Side(..))

{-| Render unified diff text with language-aware source lines.


# Render

@docs view, viewFor, side, Side

-}

import Html exposing (Html)
import PiWebchat.Internal.Diff as Internal


{-| Convert unified diff text to escaped, highlighted lines.
-}
view : String -> Html msg
view input =
    Internal.view input


{-| Use the tool path when the diff has no usable file header.
-}
viewFor : Maybe String -> String -> Html msg
viewFor path input =
    Internal.viewFor path input


{-| Which source stream a fallback panel contains.
-}
type Side
    = Old
    | New


{-| Render one side of a tool's old/new fallback without adding copyable markers.
-}
side : Side -> String -> String -> Html msg
side whichSide language code =
    Internal.side
        (case whichSide of
            Old ->
                Internal.Old

            New ->
                Internal.New
        )
        language
        code
