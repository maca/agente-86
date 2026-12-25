port module PiWebchat.Ports exposing (sessionToken, fileRequest)

{-| Outgoing ports to the HTML shell.

# Ports

@docs sessionToken, fileRequest
-}

import Json.Encode as Encode


{-| Hand the shell a new bearer token to keep and stream with, or none to
forget it and close the stream.
-}
port sessionToken : Maybe String -> Cmd msg


{-| Start or cancel a preview, reset file state, or request a native download
ticket. The token stays in the shell and is never part of this payload.
-}
port fileRequest : Encode.Value -> Cmd msg
